import Foundation
import Combine
import AppKit
import msgblastCore

@MainActor
final class PersonalAgentController: ObservableObject {
    @Published private(set) var installed: [InstalledPersonalAgent] = []
    @Published private(set) var discovering = false
    @Published private(set) var accounts: [PersonalAgentProvider: PersonalAgentAccountStatus] = [:]
    @Published private(set) var checkingAccounts = false
    @Published private(set) var accountError: String?
    @Published private(set) var detectedLocalAgents: [InstalledLocalAgent] = []
    @Published private(set) var detectingLocalAgents = false
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private var tasks: [UUID: Task<Void, Never>] = [:]
    private var discoveryTask: Task<[InstalledPersonalAgent], Never>?
    private var shuttingDown = false
    var running: Set<UUID> { Set(tasks.keys) }
    let demo: Bool

    init(demo: Bool) {
        self.demo = demo
        if demo { accounts = [.codex: .subscription, .claude: .signedOut] }
    }

    func detectLocalAgents() async {
        guard !shuttingDown, !detectingLocalAgents else { return }
        detectingLocalAgents = true
        defer { detectingLocalAgents = false }
        if demo {
            detectedLocalAgents = LocalAgentRuntime.allCases.map { InstalledLocalAgent(runtime: $0, executableURL: URL(fileURLWithPath: "/dev/null")) }
        } else { detectedLocalAgents = await LocalAgentDetection.detect() }
    }

    func refreshAccounts() async {
        guard !demo, !shuttingDown, !checkingAccounts else { return }
        checkingAccounts = true
        defer { checkingAccounts = false }
        await discover()
        accounts = await withTaskGroup(of: (PersonalAgentProvider, PersonalAgentAccountStatus).self) { group in
            for agent in installed where agent.provider == .codex || agent.provider == .claude {
                group.addTask { (agent.provider, await msgblastCore.LocalPersonalAgent.accountStatus(using: agent)) }
            }
            var refreshed: [PersonalAgentProvider: PersonalAgentAccountStatus] = [:]
            for await (provider, status) in group { refreshed[provider] = status }
            return refreshed
        }
    }

    func signIn(_ provider: PersonalAgentProvider) {
        guard !demo, !shuttingDown, let agent = installed.first(where: { $0.provider == provider }) else { return }
        do { openTerminal(script: try LocalPersonalAgent.loginScript(using: agent), purpose: "sign-in") }
        catch { accountError = "Could not open sign-in. Run \(provider.setup) in Terminal." }
    }

    func setUp(_ runtime: LocalAgentRuntime) {
        guard !demo, !shuttingDown,
              let installation = detectedLocalAgents.first(where: { $0.runtime == runtime }) else { return }
        Task {
            let path = await LocalPersonalAgent.executableSearchPath()
            guard !shuttingDown else { return }
            openTerminal(script: LocalAgentDetection.setupScript(using: installation, path: path), purpose: "setup")
        }
    }

    private func openTerminal(script: String, purpose: String) {
        accountError = nil
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("msgblast-Setup-\(UUID()).command")
        do {
            guard FileManager.default.createFile(atPath: url.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]),
                  let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                throw PersonalAgentError.unavailable("Terminal")
            }
            NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: .init()) { [weak self] _, error in
                if error != nil {
                    try? FileManager.default.removeItem(at: url)
                    Task { @MainActor [weak self] in self?.accountError = "Could not open Terminal for \(purpose). Try again." }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            accountError = "Could not open Terminal for \(purpose). Try again."
        }
    }

    func discover() async {
        if let discoveryTask { installed = await discoveryTask.value; return }
        discovering = true
        let task = Task { [demo] in
            if demo {
                return [.codex, .claude].map { InstalledPersonalAgent(provider: $0, executableURL: URL(fileURLWithPath: "/dev/null"), path: "") }
            }
            return await LocalPersonalAgent.discover()
        }
        discoveryTask = task
        installed = await task.value
        discoveryTask = nil; discovering = false
    }

    func selectedProvider(model: AppModel) -> PersonalAgentProvider? {
        if let saved = model.state.personalAgentProvider { return PersonalAgentProvider(rawValue: saved) }
        return installed.first?.provider
    }

    func requestReport(_ id: UUID, model: AppModel) async {
        guard !shuttingDown, !running.contains(id) else { return }
        await discover()
        if let provider = selectedProvider(model: model) { summarize(id, provider: provider, model: model) }
    }

    func requiresMessagesDatabase(for comparison: Comparison) -> Bool {
        !comparison.members.isEmpty
    }

    func input(for id: UUID, model: AppModel) throws -> ComparisonSummaryInput {
        guard let comparison = model.comparison(id) else { throw AppFailure.blocked("This comparison is no longer available.") }
        let webParticipants = Self.webParticipants(for: comparison, webAgents: model.webAgents)
        return try ComparisonSummaryInput(
            comparison: comparison,
            comparisons: model.state.comparisons,
            messages: model.messages,
            webParticipants: webParticipants
        )
    }

    func summarize(_ id: UUID, provider: PersonalAgentProvider, model: AppModel) {
        guard !shuttingDown, !running.contains(id) else { return }
        errors[id] = nil
        do {
            guard let comparison = model.comparison(id) else { throw AppFailure.blocked("This comparison is no longer available.") }
            if requiresMessagesDatabase(for: comparison), !model.databaseAvailable {
                throw AppFailure.blocked("Refresh Messages history before summarizing this comparison.")
            }
            let snapshot = try input(for: id, model: model)
            guard snapshot.responseCount > 0 else { throw AppFailure.blocked("Waiting for the first response. You can summarize as soon as a participant replies.") }
            guard provider.unavailabilityReason == nil else { throw PersonalAgentError.unsupportedProvider(provider) }
            guard let agent = installed.first(where: { $0.provider == provider }) else { throw PersonalAgentError.unavailable(provider.name) }
            // Check storage before starting a provider request that may consume the user's plan.
            try model.save()
            tasks[id] = Task { [weak self, weak model] in
                guard let self, let model else { return }
                defer { self.tasks[id] = nil }
                do {
                    let report = try await self.generateReport(snapshot: snapshot, provider: provider, agent: agent)
                    try Task.checkCancellation()
                    try self.saveReport(report, id: id, provider: provider, snapshot: snapshot, model: model)
                } catch is CancellationError {
                    self.errors[id] = "Report cancelled."
                } catch {
                    self.errors[id] = error.localizedDescription
                }
            }
        } catch { errors[id] = error.localizedDescription }
    }

    private func generateReport(
        snapshot: ComparisonSummaryInput,
        provider: PersonalAgentProvider,
        agent: InstalledPersonalAgent
    ) async throws -> ComparisonReport {
        if demo {
            try await Task.sleep(for: .seconds(1))
            return Self.demoReport(for: snapshot)
        }
        let response = try await LocalPersonalAgent.summarize(snapshot, using: agent)
        guard let parsed = ComparisonReport(response: response) else { throw PersonalAgentError.invalidResponse(provider.name) }
        return parsed
    }

    private func saveReport(
        _ report: ComparisonReport,
        id: UUID,
        provider: PersonalAgentProvider,
        snapshot: ComparisonSummaryInput,
        model: AppModel
    ) throws {
        guard let index = model.index(id) else { return }
        let previous = model.state.comparisons[index].summary
        let name = demo ? "Demo analyst (simulated)" : provider.name
        model.state.comparisons[index].summary = ComparisonSummary(provider: name, report: report, input: snapshot)
        do { try model.save() }
        catch { model.state.comparisons[index].summary = previous; throw error }
    }

    private static func webParticipants(for comparison: Comparison, webAgents: WebAgents) -> [ComparisonWebParticipant] {
        comparison.resolvedWebAgentIDs.map { agentID in
            let session = webAgents.session(for: agentID)
            let name = session?.name ?? webAgents.name(for: agentID)
            let messages = webMessages(for: comparison, agentID: agentID, session: session)
            let status = webStatus(for: comparison, session: session, messages: messages)
            return ComparisonWebParticipant(agentID: agentID, name: name, status: status, messages: messages)
        }
    }

    private static func webMessages(for comparison: Comparison, agentID: WebAgentID, session: WebAgentSession?) -> [WebPageMessage] {
        if comparison.endedAt != nil { return comparison.endedWebHistory?[agentID.id] ?? [] }
        guard let session else { return [] }
        var messages = session.messagesForComparison(comparison.id)
        if session.provider.usesNativeConversation,
           let attempt = session.state.attempts.first(where: { $0.comparisonID == comparison.id }),
           [.preparing, .attempting, .waiting, .uncertain].contains(attempt.status),
           !messages.contains(where: { $0.id == (attempt.messageID ?? attempt.id.uuidString) }) {
            messages.append(WebPageMessage(id: attempt.id.uuidString, role: "user", text: attempt.text))
        }
        return messages
    }

    private static func webStatus(for comparison: Comparison, session: WebAgentSession?, messages: [WebPageMessage]) -> String {
        let hasReply = messages.contains { $0.role != "user" && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if hasReply { return "Responded" }
        if comparison.endedAt != nil { return "No response" }
        guard let latest = session?.state.attempts.first(where: { $0.comparisonID == comparison.id }) else {
            return "No response yet"
        }
        switch latest.status {
        case .preparing, .attempting, .waiting: return "Waiting for reply"
        case .uncertain: return "Submission unconfirmed"
        case .notSent: return "Not sent"
        case .observed, .dismissed: return "No response yet"
        }
    }

    private static func demoReport(for snapshot: ComparisonSummaryInput) -> ComparisonReport {
        let names = snapshot.participants.filter { $0.replyCount > 0 }.map(\.name)
        let sourceList: String
        if names.count >= 3 {
            sourceList = "[1] Demo fixture (\(names[0])): synthetic comparison criteria.\n[2] Demo fixture (\(names[1])): synthetic trial proposal.\n[3] Demo fixture (\(names[2])): synthetic context-gap analysis."
        } else {
            sourceList = "[1] Demo fixture: synthetic comparison criteria.\n[2] Demo fixture: synthetic trial proposal.\n[3] Demo fixture: synthetic context-gap analysis."
        }
        let coverageNote = names.isEmpty ? "" : " Synthesized across \(names.joined(separator: ", "))."
        return ComparisonReport(
            overview: "The conversations examine how to compare approaches using clear goals, consistent criteria, and practical evidence. This is a simulated team synthesis.\(coverageNote)",
            comparison: "**Context**\nThis is a simulated comparison of approaches. The goal and success criteria still need to be confirmed.\n\n**Shared findings**\n- Clarity, cost, and reversibility are proposed comparison criteria. [1]\n\n**Complementary approach**\n- A small trial is proposed as a way to gather practical evidence against consistent criteria. [2]\n\n**Context gaps**\n- The desired outcome and unclear assumptions are identified as context gaps. [3]\n\n**Tradeoffs**\nDefining criteria makes the decision easier to explain; a trial adds practical evidence but takes effort. Clarifying the goal can change which approach fits.\n\n**Sources**\n\(sourceList)",
            uncertainties: ["Which outcome matters most to you: clarity, cost, or reversibility?", "Simulated demo report. No installed agent was contacted."])
    }

    func cancel(_ id: UUID) { tasks[id]?.cancel() }
    func cancelAll() { for task in tasks.values { task.cancel() } }
    func beginShutdown() { shuttingDown = true }
    func cancelAndWait() async {
        beginShutdown()
        let pending = Array(tasks.values)
        for task in pending { task.cancel() }
        for task in pending { await task.value }
    }
}
