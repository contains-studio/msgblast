import CryptoKit
import Foundation
import XCTest
@testable import msgblastCore
import msgblastRemoteProtocol

/// Shadow client state that applies streamed `RemoteClientDriver.Event`s just like the iOS reducer.
struct SimShadowClient {
    var seq: UInt64?
    var lastStreamSeq: UInt64?
    var macStatus: MacStatus?
    var grid: RemoteGrid?
    var agents: [String: AgentAvailability] = [:]
    var conversations: [UUID: RemoteConversation] = [:]
    var turns: [String: RemoteTurn] = [:]
    var attempts: [String: RemoteAttempt] = [:]
    var pendingSnapshot: RemoteSnapshot?
    var macLocked = false
    var nonMonotonicSeq = false
    var errors: [RemoteErrorMessage] = []
    var commandResults: [UUID: [RemoteCommandResult]] = [:]

    mutating func beginNewConnection() {
        pendingSnapshot = nil
        lastStreamSeq = nil
    }

    mutating func apply(_ event: RemoteClientDriver.Event) {
        switch event {
        case .snapshot(let part):
            applySnapshot(part)
        case .events(let batch, let latest):
            applyEvents(batch, latest: latest)
        case .commandResult(let result):
            commandResults[result.clientCommandID, default: []].append(result)
        case .error(let error):
            errors.append(error)
            if error.code == .macLocked { macLocked = true }
        case .paired, .authenticated, .pong:
            break
        }
    }

    private mutating func applySnapshot(_ part: RemoteSnapshot) {
        if part.partIndex == 0 {
            pendingSnapshot = part
        } else if var pending = pendingSnapshot, pending.seq == part.seq {
            pending.turns += part.turns
            pendingSnapshot = pending
        } else {
            pendingSnapshot = nil
            return
        }
        guard part.partIndex == part.partCount - 1, let full = pendingSnapshot else { return }
        pendingSnapshot = nil
        seq = full.seq
        lastStreamSeq = full.seq
        macStatus = full.macStatus
        grid = full.grid
        agents = Dictionary(uniqueKeysWithValues: full.agents.map { ($0.agentID, $0) })
        conversations = Dictionary(uniqueKeysWithValues: full.conversations.map { ($0.id, $0) })
        turns = Dictionary(uniqueKeysWithValues: full.turns.map { ($0.id, $0) })
        attempts = Dictionary(uniqueKeysWithValues: full.attempts.map { ($0.id, $0) })
        macLocked = full.macStatus.locked
    }

    private mutating func applyEvents(_ batch: [RemoteEvent], latest: UInt64) {
        for item in batch {
            if let prev = lastStreamSeq, item.seq <= prev { nonMonotonicSeq = true }
            if item.seq > latest { nonMonotonicSeq = true }
            lastStreamSeq = item.seq
            if seq.map({ item.seq > $0 }) ?? true {
                applyChange(item.change)
            }
        }
        seq = max(latest, seq ?? 0)
        macLocked = macStatus?.locked ?? false
    }

    private mutating func applyChange(_ change: RemoteChange) {
        switch change {
        case .macStatus(let status): macStatus = status
        case .grid(let value): grid = value
        case .agentUpsert(let agent): agents[agent.agentID] = agent
        case .agentRemove(let id): agents[id] = nil
        case .conversationUpsert(let conv): conversations[conv.id] = conv
        default: applyThreadChange(change)
        }
    }

    private mutating func applyThreadChange(_ change: RemoteChange) {
        switch change {
        case .conversationRemove(let id):
            conversations[id] = nil
            turns = turns.filter { $0.value.conversationID != id }
            attempts = attempts.filter { $0.value.conversationID != id }
        case .turnUpsert(let turn): turns[turn.id] = turn
        case .turnRemove(let id): turns[id] = nil
        case .attemptUpsert(let attempt): attempts[attempt.id] = attempt
        case .attemptRemove(let id): attempts[id] = nil
        default: break
        }
    }

    /// Differential oracle comparing delta-applied client state to a fresh `RemoteProjectionState`.
    func diff(against fresh: RemoteProjectionState) -> String? {
        guard let macStatus, macStatus.sameContent(as: fresh.macStatus) else {
            return "macStatus mismatch: shadow=\(String(describing: macStatus)) fresh=\(fresh.macStatus)"
        }
        guard grid == fresh.grid else { return "grid mismatch: shadow=\(String(describing: grid)) fresh=\(fresh.grid)" }
        if let agentDiff = diffAgents(fresh.agents) { return agentDiff }
        let wireConversations = Self.wireNormalized(fresh.conversations)
        let freshConversations = Dictionary(uniqueKeysWithValues: wireConversations.map { ($0.id, $0) })
        guard conversations == freshConversations else {
            return "conversations mismatch: shadow=\(conversations) fresh=\(freshConversations)"
        }
        let wireTurns = Self.wireNormalized(fresh.turns)
        let freshTurns = Dictionary(uniqueKeysWithValues: wireTurns.map { ($0.id, $0) })
        guard turns == freshTurns else {
            return "turns mismatch: shadow=\(turns.keys.count) fresh=\(freshTurns.keys.count)"
        }
        let wireAttempts = Self.wireNormalized(fresh.attempts)
        let freshAttempts = Dictionary(uniqueKeysWithValues: wireAttempts.map { ($0.id, $0) })
        guard attempts == freshAttempts else {
            return "attempts mismatch: shadow=\(attempts.keys.count) fresh=\(freshAttempts.keys.count)"
        }
        return nil
    }

    private static func wireNormalized<T: Codable>(_ value: T) -> T {
        guard let data = try? RemoteProtocol.encoder().encode(value),
              let decoded = try? RemoteProtocol.decoder().decode(T.self, from: data) else {
            return value
        }
        return decoded
    }

    private func diffAgents(_ freshList: [AgentAvailability]) -> String? {
        let freshMap = Dictionary(uniqueKeysWithValues: freshList.map { ($0.agentID, $0) })
        guard Set(agents.keys) == Set(freshMap.keys) else {
            return "agent keys mismatch: shadow=\(agents.keys.sorted()) fresh=\(freshMap.keys.sorted())"
        }
        for (id, freshAgent) in freshMap {
            guard let local = agents[id], local.sameContent(as: freshAgent) else {
                return "agent \(id) content mismatch"
            }
        }
        return nil
    }

    func finalResult(for commandID: UUID) -> RemoteCommandResult? {
        commandResults[commandID]?.first { $0.outcome != .accepted }
    }
}

/// Paired phone wrapper wired to `RemoteClientDriver` and `FaultInjectingRemoteConnection`.
@MainActor
private final class SimRemotePhone {
    let connection: FaultInjectingRemoteConnection
    let link: SimRemoteLink
    let driver: RemoteClientDriver
    var closed = false
    var driverFailure: Error?
    var paired: (RemotePairComplete, Data)?
    var authenticated: UUID?
    var pongs = 0

    init(
        connection: FaultInjectingRemoteConnection,
        link: SimRemoteLink,
        mode: RemoteClientDriver.Mode,
        since: UInt64?,
        onEvent: @escaping (RemoteClientDriver.Event) -> Void
    ) {
        self.connection = connection
        self.link = link
        driver = RemoteClientDriver(mode: mode, sinceSeq: since)
        connection.onReceive = { [weak self] bytes in
            guard let self else { return }
            do {
                let (outgoing, events) = try self.driver.receive(bytes)
                for event in events {
                    self.note(event)
                    onEvent(event)
                }
                for frame in outgoing { self.connection.send(frame) }
            } catch {
                self.driverFailure = error
            }
        }
        connection.onClose = { [weak self] in self?.closed = true }
        connection.send(try! driver.start())
    }

    private func note(_ event: RemoteClientDriver.Event) {
        switch event {
        case .paired(let complete, let macKey): paired = (complete, macKey)
        case .authenticated(let id): authenticated = id
        case .pong: pongs += 1
        default: break
        }
    }

    func send(_ message: RemoteMessage) {
        guard !closed else { return }
        if let frame = try? driver.frame(message) {
            connection.send(frame)
        }
    }
}

/// Stateful fake `RemoteCommandHost` backed by real `Comparison` / `RemoteProjectionBuilder` data.
@MainActor
private final class SimRemoteMac: RemoteCommandHost {
    let clock: SimClock
    let messagesAgentID: UUID
    let messagesRemoteID: String
    var isLocked = false
    var messagesSendsAllowed = true
    var isBusy = false
    var gridAgentIDs: [String] = ["claude", "codexCLI", "chatgptApp"]
    var agents: [String: AgentAvailability] = [:]
    var comparisons: [Comparison] = []
    var messagesTranscripts: [UUID: [UUID: [Message]]] = [:]
    var webHistories: [UUID: [WebAgentID: [WebPageMessage]]] = [:]
    var webAttempts: [UUID: [WebAgentID: [WebSendAttempt]]] = [:]
    var canEnd: [UUID: Bool] = [:]
    var reports: [UUID: RemoteReport] = [:]

    var holdSends = false
    private var heldContinuations: [CheckedContinuation<Void, Never>] = []
    var forceNextSendFailure: RemoteRejectionCode?
    var runningSends = 0
    var maximumConcurrentSends = 0
    var sendExecutionsByTag: [String: Int] = [:]
    var renameExecutionsByTag: [String: Int] = [:]
    var prepareExecutions: [[String]] = []
    var endExecutions: [UUID: Int] = [:]
    var totalSendExecutions = 0
    private var nextMessageRow: Int64 = 100
    var onMutation: (() -> Void)?

    init(clock: SimClock, rng: inout SimPRNG) {
        self.clock = clock
        messagesAgentID = rng.nextUUID()
        messagesRemoteID = RemoteAgentIDs.messages(messagesAgentID)
        gridAgentIDs.append(messagesRemoteID)
        agents["claude"] = Self.makeAgent("claude", product: .claude, form: .website, now: clock.now)
        agents["codexCLI"] = Self.makeAgent("codexCLI", product: .chatgpt, form: .cli, now: clock.now)
        agents["chatgptApp"] = Self.makeAgent("chatgptApp", product: .chatgpt, form: .macApp, now: clock.now)
        agents[messagesRemoteID] = Self.makeAgent(messagesRemoteID, product: .messages, form: .messages, now: clock.now)
        var hark = Self.makeAgent("hark", product: .hark, form: .website, now: clock.now)
        hark.capabilities.sharedSend = false
        agents["hark"] = hark
    }

    static func makeAgent(
        _ id: String,
        product: AgentProduct,
        form: AgentForm,
        readiness: AgentReadiness = .ready,
        now: Date
    ) -> AgentAvailability {
        AgentAvailability(
            agentID: id, product: product, form: form, displayName: id,
            visibleInGrid: true, selectedForSharedSend: true,
            capabilities: AgentCapabilities(
                sharedSend: true, privateSend: true, attachments: form == .messages,
                namedCopies: false, endConversation: true, sharesOneConversation: false
            ),
            readiness: readiness,
            reasons: readiness.acceptsSend ? [] : [AvailabilityReason(code: .signedOut, userText: "Sign in to \(id)", fixOn: .mac)],
            observedAt: now, source: .live
        )
    }

    func releaseHeldSends() {
        holdSends = false
        let pending = heldContinuations
        heldContinuations.removeAll()
        for continuation in pending { continuation.resume() }
    }

    var hasHeldSend: Bool { !heldContinuations.isEmpty }

    func availability(for agentID: String) -> AgentAvailability? { agents[agentID] }

    func conversation(_ id: UUID) -> RemoteConversationState? {
        guard let comp = comparisons.first(where: { $0.id == id }) else { return nil }
        if comp.endedAt != nil { return .ended }
        let ids = comp.members.map { RemoteAgentIDs.messages($0.id) } + comp.resolvedWebAgentIDs.map(\.id)
        return .active(members: ids)
    }

    func performSend(_ plan: RemoteSendPlan) async -> RemoteHostResult {
        runningSends += 1
        maximumConcurrentSends = max(maximumConcurrentSends, runningSends)
        defer {
            runningSends -= 1
            onMutation?()
        }
        totalSendExecutions += 1
        if let tag = Self.extractTag(from: plan.text) {
            sendExecutionsByTag[tag, default: 0] += 1
        }
        if holdSends {
            await withCheckedContinuation { heldContinuations.append($0) }
        }
        if let failure = forceNextSendFailure {
            forceNextSendFailure = nil
            return .rejected(failure, "Simulated send failure")
        }
        let cid = applySendToModel(plan)
        onMutation?()
        let statuses = Dictionary(uniqueKeysWithValues: plan.agentIDs.map { ($0, RemoteAttemptStatus.observed) })
        return .applied(conversationID: cid, statuses: statuses)
    }

    func prepareConversation(_ id: UUID?, agentIDs: [String]) async -> RemoteHostResult {
        runningSends += 1
        maximumConcurrentSends = max(maximumConcurrentSends, runningSends)
        defer {
            runningSends -= 1
            onMutation?()
        }
        prepareExecutions.append(agentIDs)
        if holdSends {
            await withCheckedContinuation { heldContinuations.append($0) }
        }
        let blocked = agentIDs.filter { agents[$0]?.readiness.acceptsSend == false }
        if !blocked.isEmpty {
            let reasons = Dictionary(uniqueKeysWithValues: blocked.map { ($0, "Sign in to \($0) on your Mac") })
            return .rejected(.notReady, "Not ready", conversationID: id, reasons: reasons)
        }
        return .applied(conversationID: id)
    }

    func endConversation(_ id: UUID) -> RemoteHostResult {
        endExecutions[id, default: 0] += 1
        guard let index = comparisons.firstIndex(where: { $0.id == id }) else {
            return .rejected(.unknownConversation, "Gone")
        }
        comparisons[index].endedAt = clock.now
        canEnd[id] = false
        onMutation?()
        return .applied(conversationID: id)
    }

    func renameConversation(_ id: UUID, title: String) -> RemoteHostResult {
        if let tag = Self.extractTag(from: title) {
            renameExecutionsByTag[tag, default: 0] += 1
        }
        guard let index = comparisons.firstIndex(where: { $0.id == id }) else {
            return .rejected(.unknownConversation, "Gone")
        }
        comparisons[index].customTitle = title
        onMutation?()
        return .applied(conversationID: id)
    }

    func acknowledgeIncomplete(agentID: String, attemptID: String?) -> RemoteHostResult {
        for cid in webAttempts.keys {
            for (webID, var list) in webAttempts[cid] ?? [:] where webID.id == agentID {
                for index in list.indices where attemptID == nil || "wa:\(list[index].id.uuidString)" == attemptID {
                    if list[index].status.isUnresolved { list[index].status = .dismissed }
                }
                webAttempts[cid]?[webID] = list
            }
        }
        onMutation?()
        return .applied()
    }

    func cancelNative(agentID: String) -> RemoteHostResult { .applied() }
    func setKeepAwake(_ enabled: Bool) -> RemoteHostResult { .applied() }
    func stageAttachment(_ data: Data, filename: String) throws -> String { UUID().uuidString }
    func hasStagedAttachment(_ id: String) -> Bool { false }
    func requestReport(_ id: UUID) async -> RemoteHostResult { .applied(conversationID: id) }

    func projectionInput() -> RemoteProjectionInput {
        let status = MacStatus(
            macName: "SimMac", variant: .demo, locked: isLocked, awake: true,
            databaseAvailable: true, databaseStatus: "ok", messagesBusy: isBusy,
            broadcastBusy: runningSends > 0, sendingAgentIDs: [],
            keepAwakeEnabled: true, keepAwakeHeld: false,
            messagesSendsAllowed: messagesSendsAllowed, observedAt: clock.now
        )
        let orderedAgents = agents.values.sorted { $0.agentID < $1.agentID }
        var input = RemoteProjectionInput(
            macStatus: status, gridAgentIDs: gridAgentIDs, agents: orderedAgents,
            comparisons: comparisons, messagesTranscripts: messagesTranscripts,
            webHistories: webHistories, webAttempts: webAttempts, canEnd: canEnd, reports: reports
        )
        input.webImages = [:]
        return input
    }

    func mutateStreamingReply(rng: inout SimPRNG) {
        guard let comp = comparisons.first(where: { $0.endedAt == nil }) else { return }
        if let webAgent = comp.resolvedWebAgentIDs.first {
            var history = webHistories[comp.id]?[webAgent] ?? []
            if let lastIndex = history.indices.last, history[lastIndex].role == "assistant" {
                history[lastIndex].text += " +\(rng.nextInt(100))"
            } else {
                history.append(WebPageMessage(id: "r-\(history.count)", role: "assistant", text: "Reply \(rng.nextInt(100))"))
            }
            webHistories[comp.id, default: [:]][webAgent] = history
        } else if let member = comp.members.first {
            nextMessageRow += 1
            let reply = Message(id: nextMessageRow, guid: "in-\(nextMessageRow)", chatID: member.chat.id,
                                text: "Msg \(nextMessageRow)", outgoing: false, date: clock.now)
            messagesTranscripts[comp.id, default: [:]][member.id, default: []].append(reply)
        }
        onMutation?()
    }

    private func applySendToModel(_ plan: RemoteSendPlan) -> UUID {
        clock.advance(milliseconds: 10)
        if plan.kind == .newConversation || plan.conversationID == nil {
            return createComparison(text: plan.text, agentIDs: plan.agentIDs)
        }
        let cid = plan.conversationID!
        guard let index = comparisons.firstIndex(where: { $0.id == cid }) else { return cid }
        let targets = plan.agentIDs.isEmpty
            ? (comparisons[index].members.map { RemoteAgentIDs.messages($0.id) } + comparisons[index].resolvedWebAgentIDs.map(\.id))
            : plan.agentIDs
        appendTargets(targets, text: plan.text, shared: plan.kind == .sharedFollowUp, comparisonIndex: index)
        return cid
    }

    private func createComparison(text: String, agentIDs: [String]) -> UUID {
        var members: [Member] = []
        var webIDs: [WebAgentID] = []
        for id in agentIDs {
            if id == messagesRemoteID {
                var member = Member(agentID: messagesAgentID, name: "Cedar", chat: Chat(id: "sim-chat", handle: "cedar@example.com", lastActivity: 0))
                member.submission = .submitted
                member.attemptedAt = clock.now
                members.append(member)
            } else if let web = Self.webAgentID(for: id) {
                webIDs.append(web)
            }
        }
        var comparison = Comparison(prompt: text, members: members)
        comparison.created = clock.now
        comparison.setWebAgents(webIDs)
        comparisons.append(comparison)
        canEnd[comparison.id] = true
        for web in webIDs {
            var attempt = WebSendAttempt(text: text, status: .observed)
            attempt.created = clock.now
            attempt.comparisonID = comparison.id
            webAttempts[comparison.id, default: [:]][web] = [attempt]
            webHistories[comparison.id, default: [:]][web] = [
                WebPageMessage(id: "u-\(comparison.id.uuidString.prefix(6))-0", role: "user", text: text)
            ]
        }
        return comparison.id
    }

    private func appendTargets(_ targets: [String], text: String, shared: Bool, comparisonIndex: Int) {
        let cid = comparisons[comparisonIndex].id
        let messageTargets = targets.contains(messagesRemoteID) ? [messagesAgentID] : []
        if !messageTargets.isEmpty {
            var followUp = FollowUp(text: text, memberIDs: messageTargets)
            followUp.created = clock.now
            followUp.sharedWithAll = shared
            followUp.states[messagesAgentID.uuidString] = .submitted
            comparisons[comparisonIndex].followUps.append(followUp)
        }
        for id in targets {
            guard let web = Self.webAgentID(for: id) else { continue }
            var attempt = WebSendAttempt(text: text, status: .observed)
            attempt.created = clock.now
            attempt.comparisonID = cid
            webAttempts[cid, default: [:]][web, default: []].append(attempt)
            let count = webHistories[cid]?[web]?.count ?? 0
            webHistories[cid, default: [:]][web, default: []].append(
                WebPageMessage(id: "u-\(cid.uuidString.prefix(6))-\(count)", role: "user", text: text)
            )
        }
    }

    static func webAgentID(for raw: String) -> WebAgentID? {
        WebProvider(rawValue: raw).map { WebAgentID(provider: $0) }
    }

    static func extractTag(from text: String) -> String? {
        guard let start = text.range(of: "[tag:"), let end = text.range(of: "]", range: start.upperBound..<text.endIndex) else {
            return nil
        }
        return String(text[start.upperBound..<end.lowerBound])
    }
}

/// Runs one deterministic end-to-end Remote Control simulation seed.
@MainActor
private final class RemoteControlScenario {
    let seed: UInt64
    var rng: SimPRNG
    let clock = SimClock()
    var trace = SimTrace(limit: 100)
    let directory: URL
    let mac: SimRemoteMac
    let journal: RemoteChangeJournal
    let executor: RemoteCommandExecutor
    let server: RemoteServer
    let phoneKey = P256.Signing.PrivateKey()
    var shadow = SimShadowClient()
    var phone: SimRemotePhone?
    var pairedInfo: (deviceID: UUID, macKey: Data)?
    var completedCommands: [(command: RemoteCommand, result: RemoteCommandResult, tag: String?)] = []
    var preflightRejectedTags: Set<String> = []
    var hostRejectedTags: Set<String> = []

    init(seed: UInt64, identity: RemoteIdentity) throws {
        self.seed = seed
        rng = SimPRNG(seed: seed)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("msgblast-dst-rc-\(seed)-\(UUID().uuidString)")
        let mac = SimRemoteMac(clock: clock, rng: &rng)
        self.mac = mac
        let capacity = rng.nextInt(in: 3...18)
        let startSeq = UInt64(rng.nextInt(in: 100...900))
        let journal = RemoteChangeJournal(capacity: capacity, startingSeq: startSeq)
        self.journal = journal
        let executor = RemoteCommandExecutor(host: mac)
        self.executor = executor
        let pairing = RemotePairing(directory: directory, now: clock.dateProvider())
        server = RemoteServer(
            identity: identity, pairing: pairing, executor: executor, journal: journal,
            variant: .demo, macName: { "SimMac" }, isLocked: { mac.isLocked },
            refreshJournal: {
                _ = journal.apply(RemoteProjectionBuilder.state(from: mac.projectionInput()))
            }
        )
        mac.onMutation = { [weak self] in self?.broadcastProjection() }
    }

    func tearDown() {
        mac.releaseHeldSends()
        server.disconnectAll(.serviceStopped, "simulation ended")
        phone?.link.drop()
        try? FileManager.default.removeItem(at: directory)
    }

    func broadcastProjection() {
        let events = journal.apply(RemoteProjectionBuilder.state(from: mac.projectionInput()))
        server.broadcast(events)
    }

    func run() async throws {
        try await pairInitialPhone()
        let steps = rng.nextInt(in: 14...22)
        for step in 0..<steps {
            try await runStep(index: step)
            assertCoreInvariants(label: "step \(step)")
        }
        try await settleAndVerifyFinalOracle()
    }

    private func pairInitialPhone() async throws {
        trace.record("pair initial phone (journal capacity=\(journal.capacity))")
        let offer = try server.pairing.openOffer(
            macName: "SimMac", variant: .demo, endpoints: [], port: 1, identity: server.identity
        )
        connectPhone(mode: .pair(offer: offer, deviceName: "SimPhone", deviceKey: phoneKey), since: nil)
        let ready = await pump { self.phone?.paired != nil && self.shadow.seq != nil }
        XCTAssertTrue(ready, "Initial pair/snapshot did not settle\n\(trace.summary(seed: seed))")
        let pair = try XCTUnwrap(phone?.paired)
        pairedInfo = (pair.0.deviceID, pair.1)
        assertOracle(label: "after initial pair")
    }

    private func connectPhone(mode: RemoteClientDriver.Mode, since: UInt64?) {
        shadow.beginNewConnection()
        let linkRNG = SimPRNG(seed: rng.next())
        let (serverEnd, clientEnd, link) = FaultInjectingRemoteConnection.pair(
            clock: clock, rng: linkRNG, profile: .hostile
        )
        if mac.isLocked { link.setLocked(true) }
        link.onLockChange = { [weak self] locked in
            guard let self else { return }
            self.mac.isLocked = locked
            self.broadcastProjection()
            self.server.lockStateChanged()
        }
        server.accept(serverEnd)
        phone = SimRemotePhone(connection: clientEnd, link: link, mode: mode, since: since) { [weak self] event in
            self?.shadow.apply(event)
        }
    }

    private func pump(until condition: () -> Bool) async -> Bool {
        let links = phone.map { [$0.link] } ?? []
        return await simPump(links: links, maxYields: 320, until: condition)
    }

    private func runStep(index: Int) async throws {
        let roll = rng.nextInt(10)
        switch roll {
        case 0, 1: await stepSendCommand(index: index)
        case 2: await stepManageConversation(index: index)
        case 3: await stepReplayOrQuery()
        case 4: await stepInFlightBurst(index: index)
        case 5, 6: await stepHostMutation()
        case 7: await stepToggleLock()
        case 8: await stepDisconnectAndResume()
        default: await stepToggleEnvironment()
        }
    }

    private func stepSendCommand(index: Int) async {
        guard let phone, !phone.closed else { return }
        let commandID = rng.nextUUID()
        let tag = "s\(index)-\(commandID.uuidString.prefix(8))"
        let action = makeSendAction(tag: tag)
        let command = RemoteCommand(clientCommandID: commandID, action: action)
        let failAtHost = !mac.isLocked && rng.nextBool(probability: 0.15)
        if failAtHost { mac.forceNextSendFailure = .failed }
        trace.record("send \(action.kind) tag=\(tag) locked=\(mac.isLocked) failAtHost=\(failAtHost)")
        phone.send(.command(command))
        let settled = await pump { self.shadow.finalResult(for: commandID) != nil }
        XCTAssertTrue(settled, "Send command did not settle\n\(trace.summary(seed: seed))")
        if let result = shadow.finalResult(for: commandID) {
            if result.outcome == .rejected {
                if failAtHost && mac.sendExecutionsByTag[tag, default: 0] == 1 {
                    hostRejectedTags.insert(tag)
                } else {
                    preflightRejectedTags.insert(tag)
                }
            }
            completedCommands.append((command, result, tag))
        }
        mac.forceNextSendFailure = nil
        if !mac.isLocked {
            _ = await pump { self.shadow.seq == self.journal.seq }
            assertOracle(label: "after send \(tag)")
        }
    }

    private func makeSendAction(tag: String) -> RemoteAction {
        let pool = ["claude", "codexCLI", "chatgptApp", mac.messagesRemoteID]
        let active = mac.comparisons.filter { $0.endedAt == nil }
        let text = "Hello [tag:\(tag)]"
        if !active.isEmpty, rng.nextBool(probability: 0.6) {
            let target = rng.pick(active)
            if rng.nextBool(probability: 0.5) {
                return .sendShared(conversationID: target.id, text: text, agentIDs: [], attachmentIDs: [])
            }
            let agent = rng.pick(pool)
            return .sendPrivate(conversationID: target.id, agentID: agent, text: text, attachmentIDs: [])
        }
        let chosen = Array(rng.shuffled(pool).prefix(rng.nextInt(in: 1...2)))
        return .createConversation(text: text, agentIDs: chosen, attachmentIDs: [])
    }

    private func stepManageConversation(index: Int) async {
        guard let phone, !phone.closed, !mac.comparisons.isEmpty else { return }
        let target = rng.pick(mac.comparisons)
        let commandID = rng.nextUUID()
        let tag = "m\(index)-\(commandID.uuidString.prefix(8))"
        let action: RemoteAction = rng.nextBool(probability: 0.55)
            ? .renameConversation(conversationID: target.id, title: "Title [tag:\(tag)]")
            : .endConversation(conversationID: target.id)
        let command = RemoteCommand(clientCommandID: commandID, action: action)
        trace.record("\(action.kind) conv=\(target.id.uuidString.prefix(6)) locked=\(mac.isLocked)")
        phone.send(.command(command))
        let settled = await pump { self.shadow.finalResult(for: commandID) != nil }
        XCTAssertTrue(settled, "Manage command did not settle\n\(trace.summary(seed: seed))")
        if let result = shadow.finalResult(for: commandID) {
            completedCommands.append((command, result, nil))
        }
        if !mac.isLocked {
            _ = await pump { self.shadow.seq == self.journal.seq }
            assertOracle(label: "after \(action.kind)")
        }
    }

    private func stepReplayOrQuery() async {
        guard let phone, !phone.closed, !completedCommands.isEmpty else { return }
        let prior = rng.pick(completedCommands)
        let sendsBefore = mac.totalSendExecutions
        let countBefore = shadow.commandResults[prior.command.clientCommandID]?.count ?? 0
        if rng.nextBool(probability: 0.7) {
            trace.record("replay command \(prior.command.clientCommandID.uuidString.prefix(6))")
            phone.send(.command(prior.command))
            let got = await pump { (self.shadow.commandResults[prior.command.clientCommandID]?.count ?? 0) > countBefore }
            XCTAssertTrue(got, "Replay reply missing\n\(trace.summary(seed: seed))")
            let replayed = shadow.commandResults[prior.command.clientCommandID]?.last
            XCTAssertEqual(replayed?.replayed, true, trace.summary(seed: seed))
            XCTAssertEqual(replayed?.outcome, prior.result.outcome, trace.summary(seed: seed))
            XCTAssertEqual(replayed?.code, prior.result.code, trace.summary(seed: seed))
            XCTAssertEqual(replayed?.conversationID, prior.result.conversationID, trace.summary(seed: seed))
        } else {
            let queryID = rng.nextUUID()
            let targetID = rng.nextBool(probability: 0.7) ? prior.command.clientCommandID : rng.nextUUID()
            let targetCountBefore = shadow.commandResults[targetID]?.count ?? 0
            trace.record("queryCommand \(targetID.uuidString.prefix(6))")
            phone.send(.command(RemoteCommand(clientCommandID: queryID, action: .queryCommand(clientCommandID: targetID))))
            let got = await pump { (self.shadow.commandResults[targetID]?.count ?? 0) > targetCountBefore }
            XCTAssertTrue(got, "queryCommand reply missing\n\(trace.summary(seed: seed))")
            let answer = shadow.commandResults[targetID]?.last
            if targetID == prior.command.clientCommandID {
                XCTAssertEqual(answer?.replayed, true, trace.summary(seed: seed))
                XCTAssertEqual(answer?.outcome, prior.result.outcome, trace.summary(seed: seed))
            } else {
                XCTAssertEqual(answer?.code, .unknownCommand, trace.summary(seed: seed))
            }
        }
        XCTAssertEqual(mac.totalSendExecutions, sendsBefore, "Replay/query must never execute a send\n\(trace.summary(seed: seed))")
    }

    private func stepInFlightBurst(index: Int) async {
        guard let phone, !phone.closed, !mac.isLocked, !mac.isBusy else { return }
        let readyAgent = ["claude", "codexCLI", "chatgptApp"].first { mac.agents[$0]?.readiness.acceptsSend == true }
        guard let agent = readyAgent else { return }

        let headID = rng.nextUUID()
        let headTag = "burst-\(index)"
        let headCmd = RemoteCommand(clientCommandID: headID, action: .createConversation(text: "Burst [tag:\(headTag)]", agentIDs: [agent], attachmentIDs: []))
        let prep1 = RemoteCommand(clientCommandID: rng.nextUUID(), action: .prepareConversation(conversationID: nil, agentIDs: [agent]))
        let prep2 = RemoteCommand(clientCommandID: rng.nextUUID(), action: .prepareConversation(conversationID: nil, agentIDs: [agent]))

        mac.holdSends = true
        trace.record("in-flight burst tag=\(headTag) with replay + prepare replacement")
        phone.send(.command(headCmd))
        let held = await pump { self.mac.hasHeldSend }
        XCTAssertTrue(held, "Head send did not enter host\n\(trace.summary(seed: seed))")

        let preparesBefore = mac.prepareExecutions.count
        phone.send(.command(headCmd))
        phone.send(.command(prep1))
        phone.send(.command(prep2))
        let queued = await pump {
            self.shadow.finalResult(for: prep1.clientCommandID) != nil
                && (self.shadow.commandResults[headID]?.contains { $0.outcome == .accepted && $0.replayed } == true)
        }
        XCTAssertTrue(queued, "In-flight replay/replacement did not report\n\(trace.summary(seed: seed))")
        XCTAssertEqual(shadow.finalResult(for: prep1.clientCommandID)?.message, "Replaced by a newer request", trace.summary(seed: seed))

        mac.releaseHeldSends()
        let done = await pump {
            self.shadow.finalResult(for: headID) != nil && self.shadow.finalResult(for: prep2.clientCommandID) != nil
        }
        XCTAssertTrue(done, "Burst did not finish\n\(trace.summary(seed: seed))")
        XCTAssertEqual(mac.sendExecutionsByTag[headTag], 1, "In-flight replay executed twice\n\(trace.summary(seed: seed))")
        XCTAssertEqual(mac.prepareExecutions.count, preparesBefore + 1, "Replaced prepare must not execute\n\(trace.summary(seed: seed))")
        if let res = shadow.finalResult(for: headID) { completedCommands.append((headCmd, res, headTag)) }
        _ = await pump { self.shadow.seq == self.journal.seq }
        assertOracle(label: "after in-flight burst")
    }

    private func stepHostMutation() async {
        let burstCount = rng.nextInt(in: 1...5)
        trace.record("host mutations count=\(burstCount) locked=\(mac.isLocked)")
        for _ in 0..<burstCount {
            switch rng.nextInt(4) {
            case 0:
                mac.mutateStreamingReply(rng: &rng)
            case 1:
                mac.gridAgentIDs = rng.shuffled(["claude", "codexCLI", "chatgptApp", mac.messagesRemoteID])
                broadcastProjection()
            case 2:
                if mac.comparisons.count > 3 {
                    let removed = mac.comparisons.removeFirst()
                    mac.webHistories[removed.id] = nil
                    mac.webAttempts[removed.id] = nil
                    mac.messagesTranscripts[removed.id] = nil
                    broadcastProjection()
                } else {
                    mac.mutateStreamingReply(rng: &rng)
                }
            default:
                let target = rng.pick(["claude", "codexCLI", "chatgptApp"])
                let nextReady: AgentReadiness = mac.agents[target]?.readiness == .ready ? .blocked : .ready
                mac.agents[target]?.readiness = nextReady
                broadcastProjection()
            }
        }
        if !mac.isLocked, let phone, !phone.closed {
            _ = await pump { self.shadow.seq == self.journal.seq }
            assertOracle(label: "after host mutation")
        }
    }

    private func stepToggleLock() async {
        let next = !mac.isLocked
        trace.record("toggle lock -> \(next)")
        if let phone, !phone.closed {
            phone.link.setLocked(next)
        } else {
            mac.isLocked = next
            broadcastProjection()
            server.lockStateChanged()
        }
        if !next, let phone, !phone.closed {
            let synced = await pump { self.shadow.seq == self.journal.seq && !self.shadow.macLocked }
            XCTAssertTrue(synced, "Unlock did not resync client\n\(trace.summary(seed: seed))")
            assertOracle(label: "after unlock")
        }
    }

    private func stepDisconnectAndResume() async {
        guard let info = pairedInfo else { return }
        let partial = rng.nextBool(probability: 0.5) ? rng.nextInt(in: 1...7) : nil
        trace.record("disconnect partial=\(String(describing: partial))")
        phone?.link.drop(partialPrefixBytes: partial)
        _ = await pump { self.server.connectedDeviceID == nil }

        // Apply offline mutations so reconnect exercises both cursor resume and snapshot fallback.
        let offlineEvents = rng.nextInt(in: 0...(journal.capacity + 3))
        for _ in 0..<offlineEvents {
            mac.gridAgentIDs = rng.shuffled(mac.gridAgentIDs)
            broadcastProjection()
            mac.mutateStreamingReply(rng: &rng)
        }
        let cursor: UInt64? = rng.nextBool(probability: 0.15) ? 1 : phone?.driver.sinceSeq
        trace.record("resume since=\(String(describing: cursor)) offlineEvents=\(offlineEvents)")
        connectPhone(mode: .resume(deviceID: info.deviceID, deviceKey: phoneKey, macIdentityKey: info.macKey), since: cursor)
        let resumed = await pump {
            self.phone?.authenticated == info.deviceID && (self.mac.isLocked || self.shadow.seq == self.journal.seq)
        }
        XCTAssertTrue(resumed, "Resume did not converge\n\(trace.summary(seed: seed))")
        if !mac.isLocked { assertOracle(label: "after resume") }
    }

    private func stepToggleEnvironment() async {
        if rng.nextBool() {
            mac.isBusy.toggle()
            trace.record("toggle isBusy -> \(mac.isBusy)")
        } else {
            mac.messagesSendsAllowed.toggle()
            trace.record("toggle messagesSendsAllowed -> \(mac.messagesSendsAllowed)")
        }
        broadcastProjection()
        if !mac.isLocked, let phone, !phone.closed {
            _ = await pump { self.shadow.seq == self.journal.seq }
            assertOracle(label: "after environment toggle")
        }
    }

    private func settleAndVerifyFinalOracle() async throws {
        mac.releaseHeldSends()
        mac.isBusy = false
        if mac.isLocked {
            trace.record("final unlock")
            mac.isLocked = false
            broadcastProjection()
            server.lockStateChanged()
        } else {
            broadcastProjection()
        }
        if phone == nil || phone?.closed == true, let info = pairedInfo {
            connectPhone(mode: .resume(deviceID: info.deviceID, deviceKey: phoneKey, macIdentityKey: info.macKey), since: phone?.driver.sinceSeq)
        }
        let converged = await pump { self.shadow.seq == self.journal.seq && !self.shadow.macLocked }
        XCTAssertTrue(converged, "Final convergence timed out\n\(trace.summary(seed: seed))")
        assertCoreInvariants(label: "final")
        assertOracle(label: "final")
    }

    private func assertCoreInvariants(label: String) {
        XCTAssertNil(phone?.driverFailure, "Driver failed (\(label))\n\(trace.summary(seed: seed))")
        XCTAssertFalse(shadow.nonMonotonicSeq, "Non-monotonic seq (\(label))\n\(trace.summary(seed: seed))")
        XCTAssertLessThanOrEqual(mac.maximumConcurrentSends, 1, "Concurrent sends exceeded 1 (\(label))\n\(trace.summary(seed: seed))")
        for (tag, count) in mac.sendExecutionsByTag {
            XCTAssertLessThanOrEqual(count, 1, "Send tag \(tag) executed \(count) times (\(label))\n\(trace.summary(seed: seed))")
        }
        for (tag, count) in mac.renameExecutionsByTag {
            XCTAssertLessThanOrEqual(count, 1, "Rename tag \(tag) executed \(count) times (\(label))\n\(trace.summary(seed: seed))")
        }
        for tag in preflightRejectedTags {
            XCTAssertEqual(mac.sendExecutionsByTag[tag, default: 0], 0, "Preflight-rejected \(tag) ran on host\n\(trace.summary(seed: seed))")
        }
        for tag in hostRejectedTags {
            XCTAssertEqual(mac.sendExecutionsByTag[tag, default: 0], 1, "Host-rejected \(tag) was retried\n\(trace.summary(seed: seed))")
        }
    }

    private func assertOracle(label: String) {
        let fresh = RemoteProjectionBuilder.state(from: mac.projectionInput())
        if let mismatch = shadow.diff(against: fresh) {
            XCTFail("Differential oracle failed (\(label)): \(mismatch)\n\(trace.summary(seed: seed))")
        }
    }
}

@MainActor
final class RemoteControlSimulationTests: XCTestCase {
    private static let sharedIdentity: RemoteIdentity = {
        try! RemoteIdentity(signingKey: P256.Signing.PrivateKey(), storage: .sessionOnly)
    }()

    func testSeededRemoteControlProtocolAndDifferentialOracle() async throws {
        for seed in SimSeedConfig.seeds(defaultCount: 250, salt: 0x5245_4D4F_5445) {
            let scenario = try RemoteControlScenario(seed: seed, identity: Self.sharedIdentity)
            defer { scenario.tearDown() }
            try await scenario.run()
        }
    }

    func testSeededExecutorQueueSaturationAndReplayLedger() async {
        for seed in SimSeedConfig.seeds(defaultCount: 100, salt: 0x4558_4543) {
            await runExecutorSaturationSeed(seed: seed)
        }
    }

    private func runExecutorSaturationSeed(seed: UInt64) async {
        var rng = SimPRNG(seed: seed)
        let mac = SimRemoteMac(clock: SimClock(), rng: &rng)
        let executor = RemoteCommandExecutor(host: mac)
        var trace = SimTrace()
        var results: [UUID: [RemoteCommandResult]] = [:]

        mac.holdSends = true
        let headID = rng.nextUUID()
        let head = RemoteCommand(clientCommandID: headID, action: .createConversation(text: "Head [tag:q-head]", agentIDs: ["claude"], attachmentIDs: []))
        executor.submit(head) { results[headID, default: []].append($0) }
        _ = await simPump { mac.hasHeldSend }

        let (queuedSends, queuedPreps) = enqueueSaturationBatch(executor: executor, rng: &rng, trace: &trace) { id, res in
            results[id, default: []].append(res)
        }
        let lockAtHead = rng.nextBool(probability: 0.3)
        let busyAtHead = !lockAtHead && rng.nextBool(probability: 0.3)
        if lockAtHead { mac.isLocked = true; trace.record("lock before drain") }
        if busyAtHead { mac.isBusy = true; trace.record("busy before drain") }

        mac.releaseHeldSends()
        let allIDs = [headID] + queuedSends.map(\.0) + queuedPreps
        let finished = await simPump(maxYields: 400) {
            !executor.isSending && allIDs.allSatisfy { id in results[id]?.contains(where: { $0.outcome != .accepted }) == true }
        }
        XCTAssertTrue(finished, "Queue drain did not finish\n\(trace.summary(seed: seed))")
        verifySaturationOutcome(
            mac: mac, results: results, queuedSends: queuedSends, queuedPreps: queuedPreps,
            lockAtHead: lockAtHead, busyAtHead: busyAtHead, seed: seed, trace: trace
        )
    }

    private func enqueueSaturationBatch(
        executor: RemoteCommandExecutor,
        rng: inout SimPRNG,
        trace: inout SimTrace,
        onResult: @escaping (UUID, RemoteCommandResult) -> Void
    ) -> ([(UUID, String)], [UUID]) {
        var queuedSends: [(UUID, String)] = []
        var queuedPreps: [UUID] = []
        for idx in 0..<rng.nextInt(in: 4...9) {
            let id = rng.nextUUID()
            if rng.nextBool(probability: 0.45) {
                trace.record("enqueue prepare \(idx)")
                queuedPreps.append(id)
                let cmd = RemoteCommand(clientCommandID: id, action: .prepareConversation(conversationID: nil, agentIDs: ["claude"]))
                executor.submit(cmd) { onResult(id, $0) }
            } else {
                let tag = "q-\(idx)"
                trace.record("enqueue send \(tag)")
                queuedSends.append((id, tag))
                let cmd = RemoteCommand(clientCommandID: id, action: .createConversation(text: "Q [tag:\(tag)]", agentIDs: ["claude"], attachmentIDs: []))
                executor.submit(cmd) { onResult(id, $0) }
                if rng.nextBool(probability: 0.5) { executor.submit(cmd) { onResult(id, $0) } }
            }
        }
        return (queuedSends, queuedPreps)
    }

    private func verifySaturationOutcome(
        mac: SimRemoteMac,
        results: [UUID: [RemoteCommandResult]],
        queuedSends: [(UUID, String)],
        queuedPreps: [UUID],
        lockAtHead: Bool,
        busyAtHead: Bool,
        seed: UInt64,
        trace: SimTrace
    ) {
        let ctx = trace.summary(seed: seed)
        XCTAssertLessThanOrEqual(mac.maximumConcurrentSends, 1, ctx)
        XCTAssertEqual(mac.sendExecutionsByTag["q-head"], 1, ctx)
        for (id, tag) in queuedSends {
            let final = results[id]?.first { $0.outcome != .accepted }
            if lockAtHead {
                XCTAssertEqual(final?.code, .macLocked, ctx)
                XCTAssertEqual(mac.sendExecutionsByTag[tag, default: 0], 0, ctx)
            } else if busyAtHead {
                XCTAssertEqual(final?.code, .macBusy, ctx)
                XCTAssertEqual(mac.sendExecutionsByTag[tag, default: 0], 0, ctx)
            } else {
                XCTAssertEqual(final?.outcome, .applied, ctx)
                XCTAssertEqual(mac.sendExecutionsByTag[tag], 1, ctx)
            }
        }
        for replaced in queuedPreps.dropLast() {
            XCTAssertEqual(results[replaced]?.first { $0.outcome != .accepted }?.message, "Replaced by a newer request", ctx)
        }
        let expectedPrepRuns = queuedPreps.isEmpty || lockAtHead || busyAtHead ? 0 : 1
        XCTAssertEqual(mac.prepareExecutions.count, expectedPrepRuns, ctx)
    }
}
