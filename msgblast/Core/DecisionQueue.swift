import Foundation

public enum DecisionPriority: Int, Comparable, Codable, Sendable {
    case blocking = 0
    case choice = 1
    case question = 2

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum DecisionBlockerKind: Equatable, Hashable, Sendable {
    case incompleteAttempt(attemptID: UUID)
    case uncertainBusinessChoice(memberID: UUID, messageGUID: String)
    case desktopInterstitial(canReconnect: Bool)
    case desktopRecovery(canReconnect: Bool)
    case openDialog
    case signInRequired(cliProvider: PersonalAgentProvider?)

    var dedupeKey: String {
        switch self {
        case .incompleteAttempt(let attemptID): "incomplete:\(attemptID.uuidString)"
        case .uncertainBusinessChoice(let memberID, let guid): "uncertain-business:\(memberID.uuidString):\(guid)"
        case .desktopInterstitial: "desktop-interstitial"
        case .desktopRecovery: "desktop-recovery"
        case .openDialog: "open-dialog"
        case .signInRequired: "sign-in"
        }
    }
}

public enum DecisionKind: Equatable, Sendable {
    case wantsQuestion(
        listID: String,
        listTitle: String,
        itemID: String,
        itemText: String,
        question: WantQuestion
    )
    case shoppingActions(
        comparisonID: UUID,
        comparisonTitle: String,
        agentID: WebAgentID,
        agentName: String,
        actions: WebPageActions,
        replyPreview: String?
    )
    case businessChoice(
        comparisonID: UUID,
        comparisonTitle: String,
        memberID: UUID,
        memberName: String,
        message: Message,
        payload: BusinessMessagePayload,
        questionText: String
    )
    case blockedAgent(
        comparisonID: UUID,
        comparisonTitle: String,
        agentID: WebAgentID?,
        agentName: String,
        blocker: DecisionBlockerKind,
        reason: String
    )
}

public struct DecisionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let priority: DecisionPriority
    public let kind: DecisionKind

    public init(id: String, priority: DecisionPriority, kind: DecisionKind) {
        self.id = id
        self.priority = priority
        self.kind = kind
    }

    public var categoryLabel: String {
        switch kind {
        case .wantsQuestion: "Wants"
        case .shoppingActions, .businessChoice: "Choice"
        case .blockedAgent(_, _, _, _, let blocker, _):
            switch blocker {
            case .incompleteAttempt, .uncertainBusinessChoice: "Needs Review"
            case .desktopInterstitial, .desktopRecovery, .openDialog, .signInRequired: "Blocked"
            }
        }
    }

    public var eyebrow: String {
        switch kind {
        case .wantsQuestion(_, let listTitle, _, _, let question):
            if let asker = question.askedBy?.label { return "\(listTitle) · \(asker)" }
            return listTitle
        case .shoppingActions(_, _, _, let agentName, _, _):
            return "\(agentName) · Suggested choices"
        case .businessChoice(_, _, _, let memberName, _, _, _):
            return "\(memberName) · Messages choice"
        case .blockedAgent(_, _, _, let agentName, _, _):
            return agentName
        }
    }

    public var title: String {
        switch kind {
        case .wantsQuestion(_, _, _, let itemText, _): itemText
        case .shoppingActions(_, let comparisonTitle, _, _, _, _): comparisonTitle
        case .businessChoice(_, let comparisonTitle, _, _, _, _, _): comparisonTitle
        case .blockedAgent(_, let comparisonTitle, _, _, _, _): comparisonTitle
        }
    }

    public var detail: String {
        switch kind {
        case .wantsQuestion(_, _, _, _, let question):
            return question.text
        case .shoppingActions(_, _, _, let agentName, _, let replyPreview):
            return replyPreview ?? "\(agentName) offered choices for the latest reply."
        case .businessChoice(_, _, _, _, _, _, let questionText):
            return questionText
        case .blockedAgent(_, _, _, _, _, let reason):
            return reason
        }
    }

    public var optionTitles: [String] {
        switch kind {
        case .wantsQuestion(_, _, _, _, let question):
            return question.options ?? []
        case .shoppingActions(_, _, _, _, let actions, _):
            return actions.labels
        case .businessChoice(_, _, _, _, _, let payload, _):
            return payload.options.map(\.title)
        case .blockedAgent:
            return []
        }
    }
}

/// Prompt-free snapshot of one web, app, CLI, or bot session for decision aggregation.
public struct DecisionAgentSnapshot: Equatable, Sendable {
    public var agentID: WebAgentID
    public var name: String
    public var isEnabled: Bool
    public var isAvailableInBuild: Bool
    public var connected: Bool
    public var isSending: Bool
    public var loading: Bool
    public var snapshotReason: String
    public var signedIn: Bool?
    public var signedOut: Bool?
    public var desktopInstalled: Bool
    public var desktopReady: Bool
    public var desktopRecoveryMessage: String?
    public var accountStatus: PersonalAgentAccountStatus
    public var attempts: [WebSendAttempt]
    public var incompleteDesktopAttempt: WebSendAttempt?

    public init(
        agentID: WebAgentID,
        name: String,
        isEnabled: Bool = true,
        isAvailableInBuild: Bool = true,
        connected: Bool = true,
        isSending: Bool = false,
        loading: Bool = false,
        snapshotReason: String = "",
        signedIn: Bool? = true,
        signedOut: Bool? = false,
        desktopInstalled: Bool = false,
        desktopReady: Bool = true,
        desktopRecoveryMessage: String? = nil,
        accountStatus: PersonalAgentAccountStatus = .unknown,
        attempts: [WebSendAttempt] = [],
        incompleteDesktopAttempt: WebSendAttempt? = nil
    ) {
        self.agentID = agentID
        self.name = name
        self.isEnabled = isEnabled
        self.isAvailableInBuild = isAvailableInBuild
        self.connected = connected
        self.isSending = isSending
        self.loading = loading
        self.snapshotReason = snapshotReason
        self.signedIn = signedIn
        self.signedOut = signedOut
        self.desktopInstalled = desktopInstalled
        self.desktopReady = desktopReady
        self.desktopRecoveryMessage = desktopRecoveryMessage
        self.accountStatus = accountStatus
        self.attempts = attempts
        self.incompleteDesktopAttempt = incompleteDesktopAttempt
    }

    @MainActor public init(session: WebAgentSession) {
        self.init(
            agentID: session.id,
            name: session.name,
            isEnabled: session.isEnabled,
            isAvailableInBuild: session.provider.isAvailableInBuild,
            connected: session.connected,
            isSending: session.isSending,
            loading: session.loading,
            snapshotReason: session.snapshot.reason,
            signedIn: session.snapshot.signedIn,
            signedOut: session.snapshot.signedOut,
            desktopInstalled: session.desktopInstallation.isInstalled,
            desktopReady: session.desktopReady,
            desktopRecoveryMessage: session.desktopRecoveryMessage,
            accountStatus: session.accountStatus,
            attempts: session.state.attempts,
            incompleteDesktopAttempt: session.incompleteDesktopAttempt
        )
    }
}

public struct DecisionQueueInput: Sendable {
    public var wantsSignedIn: Bool
    public var wantLists: [WantList]
    public var comparisons: [Comparison]
    public var chats: [Chat]
    public var messages: [String: [Message]]
    public var businessChoiceAttempts: [String: BusinessChoiceAttempt]
    public var webActions: [UUID: [WebAgentID: WebPageActions]]
    public var webLatestReply: [UUID: [WebAgentID: String]]
    public var agentSnapshots: [WebAgentID: DecisionAgentSnapshot]

    public init(
        wantsSignedIn: Bool = false,
        wantLists: [WantList] = [],
        comparisons: [Comparison] = [],
        chats: [Chat] = [],
        messages: [String: [Message]] = [:],
        businessChoiceAttempts: [String: BusinessChoiceAttempt] = [:],
        webActions: [UUID: [WebAgentID: WebPageActions]] = [:],
        webLatestReply: [UUID: [WebAgentID: String]] = [:],
        agentSnapshots: [WebAgentID: DecisionAgentSnapshot] = [:]
    ) {
        self.wantsSignedIn = wantsSignedIn
        self.wantLists = wantLists
        self.comparisons = comparisons
        self.chats = chats
        self.messages = messages
        self.businessChoiceAttempts = businessChoiceAttempts
        self.webActions = webActions
        self.webLatestReply = webLatestReply
        self.agentSnapshots = agentSnapshots
    }
}

public enum DecisionQueue {
    private struct RankedItem {
        let item: DecisionItem
        let comparisonCreated: Date
        let secondaryOrder: Int
    }

    public static func build(from input: DecisionQueueInput, now: Date = Date()) -> [DecisionItem] {
        var ranked: [RankedItem] = []
        var seenIDs: Set<String> = []
        let activeComparisons = input.comparisons
            .filter { $0.endedAt == nil }
            .sorted { lhs, rhs in
                if lhs.created != rhs.created { return lhs.created > rhs.created }
                return lhs.id.uuidString < rhs.id.uuidString
            }

        func append(_ item: DecisionItem, created: Date = .distantPast, order: Int) {
            guard seenIDs.insert(item.id).inserted else { return }
            ranked.append(RankedItem(item: item, comparisonCreated: created, secondaryOrder: order))
        }

        var order = 0
        for comparison in activeComparisons {
            for item in blockedAgentItems(for: comparison, input: input, now: now) {
                append(item, created: comparison.created, order: order); order += 1
            }
            for item in businessItems(for: comparison, input: input) {
                append(item, created: comparison.created, order: order); order += 1
            }
            for item in shoppingActionItems(for: comparison, input: input) {
                append(item, created: comparison.created, order: order); order += 1
            }
        }
        if input.wantsSignedIn {
            for item in wantsQuestionItems(from: input.wantLists) {
                append(item, created: .distantPast, order: order); order += 1
            }
        }

        return ranked
            .sorted { lhs, rhs in
                if lhs.item.priority != rhs.item.priority { return lhs.item.priority < rhs.item.priority }
                if lhs.comparisonCreated != rhs.comparisonCreated { return lhs.comparisonCreated > rhs.comparisonCreated }
                return lhs.secondaryOrder < rhs.secondaryOrder
            }
            .map(\.item)
    }

    private static func wantsQuestionItems(from lists: [WantList]) -> [DecisionItem] {
        var items: [DecisionItem] = []
        for list in lists {
            for item in list.items ?? [] {
                guard !item.isFinished,
                      item.status == "waiting_on_owner",
                      let question = item.openQuestion,
                      isUnanswered(question) else { continue }
                let id = "wants:\(list.id):\(item.id):\(question.id)"
                items.append(DecisionItem(
                    id: id,
                    priority: .question,
                    kind: .wantsQuestion(
                        listID: list.id,
                        listTitle: list.title,
                        itemID: item.id,
                        itemText: item.text,
                        question: question
                    )
                ))
            }
        }
        return items
    }

    private static func isUnanswered(_ question: WantQuestion) -> Bool {
        guard let text = question.answer?.text else { return true }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func shoppingActionItems(for comparison: Comparison, input: DecisionQueueInput) -> [DecisionItem] {
        guard let perAgent = input.webActions[comparison.id] else { return [] }
        var items: [DecisionItem] = []
        for agentID in comparison.resolvedWebAgentIDs {
            guard let actions = perAgent[agentID], !actions.labels.isEmpty else { continue }
            let agentName = input.agentSnapshots[agentID]?.name ?? agentID.provider.name
            let preview = input.webLatestReply[comparison.id]?[agentID]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedPreview = preview?.isEmpty == false ? preview : nil
            let id = "shopping:\(comparison.id.uuidString):\(agentID.id):\(actions.offerID)"
            items.append(DecisionItem(
                id: id,
                priority: .choice,
                kind: .shoppingActions(
                    comparisonID: comparison.id,
                    comparisonTitle: comparison.title,
                    agentID: agentID,
                    agentName: agentName,
                    actions: actions,
                    replyPreview: normalizedPreview
                )
            ))
        }
        return items
    }

    private static func businessItems(for comparison: Comparison, input: DecisionQueueInput) -> [DecisionItem] {
        var items: [DecisionItem] = []
        for member in comparison.members {
            let history = input.messages[member.chat.id] ?? []
            let transcript = member.anchor.map {
                ComparisonRange.messages(
                    history,
                    anchor: $0,
                    next: ComparisonRange.nextAnchor(for: comparison, member: member, comparisons: input.comparisons)
                ).filter(comparison.includes)
            } ?? []
            guard let message = transcript.last(where: { !$0.outgoing && $0.businessPayload?.kind == .quickReply }),
                  let payload = message.businessPayload,
                  let firstOption = payload.options.first else { continue }
            let attempt = input.businessChoiceAttempts[message.guid]
            if attempt?.status == .uncertain {
                let id = "blocked-business:\(comparison.id.uuidString):\(member.id.uuidString):\(message.guid)"
                let reason = attempt?.detail ?? "The choice in \(member.name) could not be confirmed. Check Messages before acting again."
                items.append(DecisionItem(
                    id: id,
                    priority: .blocking,
                    kind: .blockedAgent(
                        comparisonID: comparison.id,
                        comparisonTitle: comparison.title,
                        agentID: nil,
                        agentName: member.name,
                        blocker: .uncertainBusinessChoice(memberID: member.id, messageGUID: message.guid),
                        reason: reason
                    )
                ))
            } else if let request = try? BusinessChoiceRequest(
                chat: member.chat,
                message: message,
                optionID: firstOption.id,
                history: history,
                chats: input.chats,
                attempt: attempt
            ) {
                let id = "business:\(comparison.id.uuidString):\(member.id.uuidString):\(message.guid)"
                items.append(DecisionItem(
                    id: id,
                    priority: .choice,
                    kind: .businessChoice(
                        comparisonID: comparison.id,
                        comparisonTitle: comparison.title,
                        memberID: member.id,
                        memberName: member.name,
                        message: message,
                        payload: payload,
                        questionText: request.context
                    )
                ))
            }
        }
        return items
    }

    private static func blockedAgentItems(
        for comparison: Comparison,
        input: DecisionQueueInput,
        now: Date
    ) -> [DecisionItem] {
        var items: [DecisionItem] = []
        for agentID in comparison.resolvedWebAgentIDs {
            guard let snapshot = input.agentSnapshots[agentID],
                  snapshot.isEnabled,
                  snapshot.isAvailableInBuild,
                  !snapshot.isSending,
                  !snapshot.loading else { continue }
            guard let match = detectBlocker(for: comparison, snapshot: snapshot, now: now) else { continue }
            let id = "blocked:\(comparison.id.uuidString):\(agentID.id):\(match.blocker.dedupeKey)"
            items.append(DecisionItem(
                id: id,
                priority: .blocking,
                kind: .blockedAgent(
                    comparisonID: comparison.id,
                    comparisonTitle: comparison.title,
                    agentID: agentID,
                    agentName: snapshot.name,
                    blocker: match.blocker,
                    reason: match.reason
                )
            ))
        }
        return items
    }

    private static func detectBlocker(
        for comparison: Comparison,
        snapshot: DecisionAgentSnapshot,
        now: Date
    ) -> (blocker: DecisionBlockerKind, reason: String)? {
        let comparisonAttempts = snapshot.attempts.filter { $0.comparisonID == comparison.id }
        if comparisonAttempts.contains(where: { $0.isAwaitingReply(now: now) }) {
            return nil
        }
        if let attempt = comparisonAttempts.last(where: { $0.blocksAsIncomplete(now: now) }) {
            let reason = attempt.detail ?? "The last request to \(snapshot.name) was incomplete. Review it and acknowledge before sending again."
            return (.incompleteAttempt(attemptID: attempt.id), reason)
        }
        if let blocking = snapshot.incompleteDesktopAttempt,
           blocking.comparisonID != comparison.id,
           blocking.blocksAsIncomplete(now: now) {
            let reason = "An earlier incomplete request is blocking \(snapshot.name). Review it in the app and acknowledge before continuing."
            return (.incompleteAttempt(attemptID: blocking.id), reason)
        }
        if let desktop = desktopBlocker(snapshot: snapshot, attempts: comparisonAttempts) {
            return desktop
        }
        return webOrCLIBlocker(snapshot: snapshot)
    }

    private static func desktopBlocker(
        snapshot: DecisionAgentSnapshot,
        attempts: [WebSendAttempt]
    ) -> (blocker: DecisionBlockerKind, reason: String)? {
        guard snapshot.agentID.provider.desktopApp != nil else { return nil }
        if !snapshot.desktopReady, let recovery = snapshot.desktopRecoveryMessage {
            let isInterstitial = Self.isInterstitialMessage(recovery)
            let kind: DecisionBlockerKind = isInterstitial
                ? .desktopInterstitial(canReconnect: snapshot.desktopInstalled)
                : .desktopRecovery(canReconnect: snapshot.desktopInstalled)
            return (kind, recovery)
        }
        if let latest = attempts.last,
           latest.status == .notSent,
           let detail = latest.detail,
           Self.isInterstitialMessage(detail) {
            return (.desktopInterstitial(canReconnect: snapshot.desktopInstalled), detail)
        }
        return nil
    }

    private static func webOrCLIBlocker(
        snapshot: DecisionAgentSnapshot
    ) -> (blocker: DecisionBlockerKind, reason: String)? {
        let provider = snapshot.agentID.provider
        if let cliProvider = provider.personalAgentProvider {
            guard snapshot.accountStatus == .signedOut else { return nil }
            return (.signInRequired(cliProvider: cliProvider), "\(snapshot.name) is signed out. Sign in before sending follow-ups.")
        }
        guard provider.desktopApp == nil, provider != .grokbot, snapshot.connected else { return nil }
        if snapshot.snapshotReason.hasPrefix("Finish the open dialog") {
            return (.openDialog, snapshot.snapshotReason)
        }
        if snapshot.signedIn == false || snapshot.signedOut == true {
            let reason = snapshot.snapshotReason.isEmpty
                ? "Sign in to \(snapshot.name) to continue this comparison."
                : snapshot.snapshotReason
            return (.signInRequired(cliProvider: nil), reason)
        }
        return nil
    }

    private static func isInterstitialMessage(_ text: String) -> Bool {
        text.contains("needs you:") || text.contains("dialog before continuing")
    }
}
