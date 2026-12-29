import SwiftUI
import msgblastCore

struct NeedsYouToolbarButton: View {
    @ObservedObject var model: AppModel
    @ObservedObject var web: WebAgents
    @ObservedObject var wants: WantsModel
    let action: () -> Void

    private var count: Int {
        DecisionQueue.liveItems(model: model, web: web, wants: wants).count
    }

    var body: some View {
        if count > 0 {
            Button(action: action) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                    Text("Needs You")
                    Text("\(count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)
            }
            .keyboardShortcut("j", modifiers: .command)
            .help("Review decisions waiting on you (⌘J)")
            .accessibilityIdentifier("Needs You")
            .accessibilityLabel("Needs You, \(count) pending")
        }
    }
}

struct DecisionQueueView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: AppModel
    @ObservedObject var web: WebAgents
    @ObservedObject var wants: WantsModel
    let openWants: () -> Void

    @State private var selectedID: String?
    @State private var replyText = ""
    @State private var working = false
    @State private var actionError: String?
    @FocusState private var replyFocused: Bool
    @FocusState private var surfaceFocused: Bool

    private var items: [DecisionItem] {
        DecisionQueue.liveItems(model: model, web: web, wants: wants)
    }

    private var currentIndex: Int {
        guard !items.isEmpty else { return 0 }
        if let selectedID, let index = items.firstIndex(where: { $0.id == selectedID }) {
            return index
        }
        return 0
    }

    private var currentItem: DecisionItem? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let item = currentItem {
                content(for: item)
                Divider()
                footer(for: item)
            } else {
                emptyState
            }
        }
        .frame(minWidth: 480, idealWidth: 560, minHeight: 320, idealHeight: 390)
        .focusable()
        .focused($surfaceFocused)
        .focusEffectDisabled()
        .onAppear {
            selectedID = items.first?.id
            surfaceFocused = true
        }
        .onChange(of: items.map(\.id)) { _, ids in
            if let selectedID, ids.contains(selectedID) { return }
            self.selectedID = ids.first
            replyText = ""
            actionError = nil
        }
        .onChange(of: selectedID) { _, _ in
            replyText = ""
            actionError = nil
        }
        .onKeyPress(phases: .down) { press in
            handleKeyPress(press)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Needs You").font(.headline)
            if let item = currentItem {
                Text(item.categoryLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
            Spacer()
            if !items.isEmpty {
                Text("\(currentIndex + 1) of \(items.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("Decision queue progress")
                HStack(spacing: 4) {
                    Button { step(-1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.borderless)
                        .disabled(currentIndex == 0)
                        .accessibilityLabel("Previous decision")
                    Button { step(1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless)
                        .disabled(currentIndex >= items.count - 1)
                        .accessibilityLabel("Next decision")
                }
            }
            Button("Done") { dismiss() }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close Needs You")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func content(for item: DecisionItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.eyebrow)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(item.title)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(item.detail)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )

                decisionControls(for: item)

                if let actionError {
                    Label(actionError, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func decisionControls(for item: DecisionItem) -> some View {
        switch item.kind {
        case .wantsQuestion(_, _, _, _, let question):
            wantsControls(question: question)
        case .shoppingActions(let comparisonID, _, let agentID, _, let actions, _):
            optionButtons(actions.labels) { label in
                Task { await chooseShoppingAction(label, offerID: actions.offerID, comparisonID: comparisonID, agentID: agentID) }
            }
        case .businessChoice(let comparisonID, _, let memberID, _, let message, let payload, _):
            optionButtons(payload.options.map(\.title)) { title in
                guard let option = payload.options.first(where: { $0.title == title }) else { return }
                Task { await chooseBusinessOption(option.id, message: message, comparisonID: comparisonID, memberID: memberID) }
            }
        case .blockedAgent(let comparisonID, _, let agentID, _, let blocker, _):
            blockedControls(comparisonID: comparisonID, agentID: agentID, blocker: blocker)
        }
    }

    private func wantsControls(question: WantQuestion) -> some View {
        let busy = working || wants.answering.contains(question.id)
        return VStack(alignment: .leading, spacing: 10) {
            if let options = question.options, !options.isEmpty {
                optionButtons(options) { option in
                    Task { await answerWantsQuestion(question, with: option) }
                }
            }
            HStack(spacing: 8) {
                TextField("Reply…", text: $replyText)
                    .textFieldStyle(.roundedBorder)
                    .focused($replyFocused)
                    .disabled(busy)
                    .accessibilityLabel("Reply to question")
                    .onSubmit {
                        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        Task { await answerWantsQuestion(question, with: trimmed) }
                    }
                Button("Send") {
                    let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    Task { await answerWantsQuestion(question, with: trimmed) }
                }
                .disabled(busy || replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func optionButtons(_ labels: [String], onSelect: @escaping (String) -> Void) -> some View {
        FlowOptions(labels: labels, disabled: working || model.busy || model.webBroadcastBusy, onSelect: onSelect)
    }

    @ViewBuilder
    private func blockedControls(comparisonID: UUID, agentID: WebAgentID?, blocker: DecisionBlockerKind) -> some View {
        switch blocker {
        case .incompleteAttempt(let attemptID):
            if let agentID, let session = web.session(for: agentID) {
                Button("Acknowledge incomplete request") {
                    session.acknowledgeIncompleteRequest(attemptID: attemptID)
                }
                .disabled(working || model.busy || session.isSending)
            }
        case .desktopInterstitial(let canReconnect), .desktopRecovery(let canReconnect):
            if canReconnect, let agentID, let session = web.session(for: agentID) {
                Button("Reconnect \(session.name)") {
                    Task { await reconnectDesktop(session) }
                }
                .disabled(working || model.busy || session.loading || session.isSending)
            }
        case .signInRequired(let cliProvider):
            if let cliProvider,
               model.personalAgent.installed.contains(where: { $0.provider == cliProvider }) {
                Button(cliProvider == .codex ? "Sign in with ChatGPT" : "Sign in with Claude") {
                    model.personalAgent.signIn(cliProvider)
                }
                .disabled(model.demo || working || model.busy)
            }
        case .uncertainBusinessChoice, .openDialog:
            EmptyView()
        }
    }

    private func footer(for item: DecisionItem) -> some View {
        HStack(spacing: 12) {
            Text(footerHints(for: item))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if working {
                ProgressView().controlSize(.small)
            }
            Button(primaryLabel(for: item)) {
                runPrimaryAction(for: item)
            }
            .buttonStyle(.borderedProminent)
            .disabled(working)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            ContentUnavailableView(
                "All caught up",
                systemImage: "checkmark.circle",
                description: Text("No agent decisions are waiting on you.")
            )
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func footerHints(for item: DecisionItem) -> String {
        let count = item.optionTitles.count
        let choiceHint = count > 0 ? "1–\(min(count, 9)) choose · " : ""
        return "↑↓ / j k move · \(choiceHint)↵ \(primaryLabel(for: item).lowercased()) · Esc close"
    }

    private func primaryLabel(for item: DecisionItem) -> String {
        switch item.kind {
        case .wantsQuestion:
            return replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Open Wants" : "Send reply"
        case .shoppingActions, .businessChoice:
            return "Open comparison"
        case .blockedAgent(_, _, _, _, let blocker, _):
            switch blocker {
            case .uncertainBusinessChoice: return "Check in Messages"
            case .desktopInterstitial(true), .desktopRecovery(true): return "Reconnect"
            case .incompleteAttempt, .desktopInterstitial(false), .desktopRecovery(false), .openDialog, .signInRequired:
                return "Open comparison"
            }
        }
    }

    private func runPrimaryAction(for item: DecisionItem) {
        switch item.kind {
        case .wantsQuestion(_, _, _, _, let question):
            let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                Task { await answerWantsQuestion(question, with: trimmed) }
            } else {
                openWants()
                dismiss()
            }
        case .shoppingActions(let comparisonID, _, _, _, _, _),
             .businessChoice(let comparisonID, _, _, _, _, _, _):
            openComparison(comparisonID)
        case .blockedAgent(let comparisonID, _, let agentID, _, let blocker, _):
            runBlockedPrimary(comparisonID: comparisonID, agentID: agentID, blocker: blocker)
        }
    }

    private func runBlockedPrimary(comparisonID: UUID, agentID: WebAgentID?, blocker: DecisionBlockerKind) {
        switch blocker {
        case .uncertainBusinessChoice(let memberID, _):
            if let member = model.comparison(comparisonID)?.members.first(where: { $0.id == memberID }) {
                model.openMessages(member)
                dismiss()
            } else {
                openComparison(comparisonID)
            }
        case .desktopInterstitial(true), .desktopRecovery(true):
            if let agentID, let session = web.session(for: agentID) {
                Task { await reconnectDesktop(session) }
            } else {
                openComparison(comparisonID)
            }
        case .incompleteAttempt, .desktopInterstitial(false), .desktopRecovery(false), .openDialog, .signInRequired:
            openComparison(comparisonID)
        }
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        if press.key == .escape {
            dismiss()
            return .handled
        }
        if press.key == .upArrow { step(-1); return .handled }
        if press.key == .downArrow { step(1); return .handled }
        if press.key == .return, !replyFocused {
            if let item = currentItem { runPrimaryAction(for: item) } else { dismiss() }
            return .handled
        }
        guard !replyFocused else { return .ignored }
        return handleShortcutCharacter(press.characters)
    }

    private func handleShortcutCharacter(_ characters: String) -> KeyPress.Result {
        if characters == "j" { step(1); return .handled }
        if characters == "k" { step(-1); return .handled }
        guard let item = currentItem,
              let digit = Int(characters),
              digit >= 1,
              digit <= item.optionTitles.count else { return .ignored }
        triggerOption(at: digit - 1, for: item)
        return .handled
    }

    private func triggerOption(at index: Int, for item: DecisionItem) {
        switch item.kind {
        case .wantsQuestion(_, _, _, _, let question):
            guard let options = question.options, options.indices.contains(index) else { return }
            Task { await answerWantsQuestion(question, with: options[index]) }
        case .shoppingActions(let comparisonID, _, let agentID, _, let actions, _):
            guard actions.labels.indices.contains(index) else { return }
            Task { await chooseShoppingAction(actions.labels[index], offerID: actions.offerID, comparisonID: comparisonID, agentID: agentID) }
        case .businessChoice(let comparisonID, _, let memberID, _, let message, let payload, _):
            guard payload.options.indices.contains(index) else { return }
            Task { await chooseBusinessOption(payload.options[index].id, message: message, comparisonID: comparisonID, memberID: memberID) }
        case .blockedAgent:
            break
        }
    }

    private func step(_ delta: Int) {
        guard !items.isEmpty else { return }
        let next = min(max(currentIndex + delta, 0), items.count - 1)
        selectedID = items[next].id
    }

    private func openComparison(_ id: UUID) {
        dismiss()
        model.coordinator?.open(id)
    }

    private func answerWantsQuestion(_ question: WantQuestion, with text: String) async {
        guard !working else { return }
        working = true
        actionError = nil
        defer { working = false }
        let ok = await wants.answer(question, with: text)
        if ok {
            replyText = ""
            replyFocused = false
            surfaceFocused = true
        } else {
            actionError = wants.error ?? "Could not send that answer."
        }
    }

    private func chooseShoppingAction(_ label: String, offerID: String, comparisonID: UUID, agentID: WebAgentID) async {
        guard !working, !model.busy, !model.webBroadcastBusy else { return }
        guard let session = web.session(for: agentID),
              let offered = session.actionsForComparison(comparisonID),
              offered.offerID == offerID,
              offered.labels.contains(label) else {
            actionError = "Those choices changed. Review the comparison before choosing."
            return
        }
        working = true
        actionError = nil
        defer { working = false }
        _ = await model.sendDirect(label, to: session, existingID: comparisonID, interactive: false, action: offerID)
    }

    private func chooseBusinessOption(_ optionID: Int, message: Message, comparisonID: UUID, memberID: UUID) async {
        guard !working,
              let member = model.comparison(comparisonID)?.members.first(where: { $0.id == memberID }),
              model.canChooseBusinessOption(message, member: member, optionID: optionID) else {
            actionError = "This choice is no longer available. Open the comparison to review."
            return
        }
        working = true
        actionError = nil
        defer { working = false }
        await model.chooseBusinessOption(message, member: member, optionID: optionID)
    }

    private func reconnectDesktop(_ session: WebAgentSession) async {
        guard !working else { return }
        working = true
        actionError = nil
        defer { working = false }
        if !session.desktopInstallation.isRunning { await session.openDesktopApp() }
        await session.connectDesktopConversation(botName: session.state.desktopConversation?.name)
    }
}

private struct FlowOptions: View {
    let labels: [String]
    let disabled: Bool
    let onSelect: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                Button { onSelect(label) } label: {
                    HStack(spacing: 8) {
                        if index < 9 {
                            Text("\(index + 1)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                        }
                        Text(label)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.bordered)
                .disabled(disabled)
            }
        }
    }
}

extension DecisionQueue {
    @MainActor
    static func liveItems(model: AppModel, web: WebAgents, wants: WantsModel, now: Date = Date()) -> [DecisionItem] {
        var webActions: [UUID: [WebAgentID: WebPageActions]] = [:]
        var webLatestReply: [UUID: [WebAgentID: String]] = [:]
        var snapshots: [WebAgentID: DecisionAgentSnapshot] = [:]

        for session in web.sessions {
            snapshots[session.id] = DecisionAgentSnapshot(session: session)
        }
        for comparison in model.state.comparisons where comparison.endedAt == nil {
            for agentID in comparison.resolvedWebAgentIDs {
                guard let session = web.session(for: agentID) else { continue }
                if let actions = session.actionsForComparison(comparison.id) {
                    webActions[comparison.id, default: [:]][agentID] = actions
                    if let reply = session.messagesForComparison(comparison.id).last(where: { $0.role != "user" })?.text {
                        webLatestReply[comparison.id, default: [:]][agentID] = reply
                    }
                }
            }
        }

        let input = DecisionQueueInput(
            wantsSignedIn: wants.signedIn,
            wantLists: wants.lists,
            comparisons: model.state.comparisons,
            chats: model.chats,
            messages: model.messages,
            businessChoiceAttempts: model.state.businessChoiceAttempts ?? [:],
            webActions: webActions,
            webLatestReply: webLatestReply,
            agentSnapshots: snapshots
        )
        return build(from: input, now: now)
    }
}
