import Foundation
import os

private enum LinkPreviewDetector {
    private final class Holder: @unchecked Sendable {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    }
    private static let lock = OSAllocatedUnfairLock(initialState: Holder())
    private static let trailingPunct: Set<UInt8> = [0x2E, 0x2C, 0x3B, 0x3A, 0x21, 0x3F, 0x29, 0x5D, 0x7D, 0x22, 0x27, 0x3E]
    private static let disallowedChars: Set<UInt8> = [0x28, 0x29, 0x5B, 0x5D, 0x3C, 0x3E, 0x22, 0x27]

    static func firstWebLink(in text: String) -> (url: URL, range: Range<String.Index>)? {
        switch fastScan(text) {
        case .found(let url, let range): return (url, range)
        case .none: return nil
        case .needsDetector: return detectWithDataDetector(in: text)
        }
    }

    private enum FastScanResult { case found(URL, Range<String.Index>), none, needsDetector }
    private enum TokenScan { case found(URL), needsDetector, skip }

    private static func fastScan(_ text: String) -> FastScanResult {
        let utf8 = text.utf8
        for byte in utf8 where byte >= 0x80 { return .needsDetector }
        var index = utf8.startIndex
        let end = utf8.endIndex
        while index < end {
            while index < end, isASCIIWhitespace(utf8[index]) { utf8.formIndex(after: &index) }
            guard index < end else { break }
            let tokenStart = index
            while index < end, !isASCIIWhitespace(utf8[index]) { utf8.formIndex(after: &index) }
            switch classifyToken(utf8[tokenStart..<index], in: text) {
            case .found(let url): return .found(url, tokenStart..<index)
            case .needsDetector: return .needsDetector
            case .skip: continue
            }
        }
        return .none
    }

    private static func classifyToken(_ slice: String.UTF8View.SubSequence, in text: String) -> TokenScan {
        guard let first = slice.first else { return .skip }
        if (first == 0x68 || first == 0x48), startsWithHTTP(slice) {
            guard isCleanURLSlice(slice),
                  let url = URL(string: String(text[slice.startIndex..<slice.endIndex])),
                  let host = url.host, host.contains(".") else { return .needsDetector }
            return .found(url)
        }
        if (first == 0x6D || first == 0x4D), startsWithMailto(slice) { return .skip }
        var hasAt = false, hasColon = false, hasDot = false
        for byte in slice {
            if byte == 0x40 { hasAt = true }
            else if byte == 0x3A { hasColon = true }
            else if byte == 0x2E { hasDot = true }
        }
        if hasAt && !hasColon { return .skip }
        if hasColon || (hasDot && hasDomainDot(slice)) { return .needsDetector }
        return .skip
    }

    private static func startsWithHTTP(_ slice: String.UTF8View.SubSequence) -> Bool {
        let prefix = slice.prefix(8)
        let lower = prefix.map { ($0 >= 0x41 && $0 <= 0x5A) ? $0 + 32 : $0 }
        return lower.starts(with: [0x68, 0x74, 0x74, 0x70, 0x73, 0x3A, 0x2F, 0x2F]) ||
               lower.starts(with: [0x68, 0x74, 0x74, 0x70, 0x3A, 0x2F, 0x2F])
    }

    private static func startsWithMailto(_ slice: String.UTF8View.SubSequence) -> Bool {
        let lower = slice.prefix(7).map { ($0 >= 0x41 && $0 <= 0x5A) ? $0 + 32 : $0 }
        return lower == [0x6D, 0x61, 0x69, 0x6C, 0x74, 0x6F, 0x3A]
    }

    private static func isCleanURLSlice(_ slice: String.UTF8View.SubSequence) -> Bool {
        guard let last = slice.last, !trailingPunct.contains(last) else { return false }
        for byte in slice where disallowedChars.contains(byte) { return false }
        return true
    }

    private static func hasDomainDot(_ slice: String.UTF8View.SubSequence) -> Bool {
        guard slice.count >= 3 else { return false }
        var prev: UInt8 = 0
        var sawDotAfterAlnum = false
        for byte in slice {
            if sawDotAfterAlnum && isASCIIAlpha(byte) { return true }
            sawDotAfterAlnum = (byte == 0x2E && isASCIIAlphaNum(prev))
            prev = byte
        }
        return false
    }

    private static func isASCIIWhitespace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
    private static func isASCIIAlpha(_ b: UInt8) -> Bool { (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) }
    private static func isASCIIAlphaNum(_ b: UInt8) -> Bool { isASCIIAlpha(b) || (b >= 0x30 && b <= 0x39) }

    private static func detectWithDataDetector(in text: String) -> (url: URL, range: Range<String.Index>)? {
        lock.withLock { holder in
            guard let detector = holder.detector else { return nil }
            var found: (URL, Range<String.Index>)?
            detector.enumerateMatches(in: text, options: [], range: NSRange(text.startIndex..., in: text)) { match, _, stop in
                guard let match, let url = match.url,
                      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                      let range = Range(match.range, in: text) else { return }
                found = (url, range)
                stop.pointee = true
            }
            return found
        }
    }
}

public struct Chat: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var handle: String
    public var lastActivity: Int64
    public var participantCount: Int
    public var service: String
    public var displayName: String?
    public var businessConversation: Bool?
    public init(id: String, handle: String, lastActivity: Int64, participantCount: Int = 1, service: String = "iMessage", displayName: String? = nil, businessConversation: Bool? = nil) {
        self.id = id; self.handle = handle; self.lastActivity = lastActivity; self.participantCount = participantCount; self.service = service
        self.displayName = displayName; self.businessConversation = businessConversation
    }
    // Messages scripting uses the existing `any;-;` chat for Business URNs.
    // Database GUIDs may use `iMessage;-;`; accept only this exact, verified alias.
    public var businessScriptingID: String? {
        guard businessConversation == true, service == "iMessage", participantCount == 1,
              handle.hasPrefix("urn:biz:"),
              String(handle.dropFirst(8)).count == 36,
              UUID(uuidString: String(handle.dropFirst(8))) != nil else { return nil }
        let scriptingID = "any;-;" + handle
        guard id == scriptingID || id == "iMessage;-;" + handle else { return nil }
        return scriptingID
    }
    /// Opens this chat in Messages by its address. macOS 27 no longer resolves
    /// `imessage://?chat=<guid>` for `any;-;` guids and shows an empty New Message window.
    public var messagesURL: URL? {
        // Business chats keep the guid link they always used; the address form is unproven for them.
        if businessConversation == true {
            let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+#?="))
            return id.addingPercentEncoding(withAllowedCharacters: allowed).flatMap { URL(string: "imessage://?chat=\($0)") }
        }
        guard !handle.isEmpty else { return nil }
        var parts = URLComponents()
        parts.scheme = "imessage"
        parts.path = handle
        return parts.url
    }
    public var messagesScriptingID: String? {
        if businessConversation == true { return businessScriptingID }
        return eligible ? id : nil
    }
    public var eligible: Bool {
        if businessConversation == true { return businessScriptingID != nil }
        let address = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        let ordinaryAddress = address.contains("@")
            ? !address.contains(":") && !address.contains(where: \.isWhitespace)
            : address.filter(\.isNumber).count >= 5 && address.allSatisfy { $0.isNumber || "+()- .".contains($0) }
        return participantCount == 1 && service == "iMessage" && businessConversation != true && ordinaryAddress
    }
}
public struct MessagesDestination: Codable, Hashable, Sendable {
    public var chatID: String
    public var handle: String
    public var service: String
    public var businessConversation: Bool
    public init(chat: Chat) {
        chatID = chat.id; handle = chat.handle; service = chat.service
        businessConversation = chat.businessConversation == true
    }
    public func matches(_ chat: Chat) -> Bool {
        chatID == chat.id && handle == chat.handle && service == chat.service && businessConversation == (chat.businessConversation == true)
    }
}
public struct Agent: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var destination: MessagesDestination?
    public var contactID: String?
    public var name: String
    public var handles: [String]
    public var avatar: Data?
    public var colorIndex: Int
    public init(contactID: String? = nil, name: String, handles: [String], avatar: Data? = nil, colorIndex: Int = 0) {
        self.contactID = contactID; self.name = name; self.handles = handles; self.avatar = avatar; self.colorIndex = colorIndex
    }
    public static func manualAccount(for query: String) -> Agent? {
        let handle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if handle.contains("@") {
            let parts = handle.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }), !handle.contains(where: \.isWhitespace) else { return nil }
        } else {
            guard handle.filter(\.isNumber).count >= 5,
                  handle.allSatisfy({ $0.isNumber || "+()- .".contains($0) }) else { return nil }
        }
        return Agent(name: handle, handles: [handle])
    }
}
public struct Anchor: Codable, Hashable, Sendable {
    public var rowID: Int64
    public var guid: String
    public init(rowID: Int64, guid: String) { self.rowID = rowID; self.guid = guid }
}
public struct MessageReaction: Identifiable, Hashable, Sendable {
    public var id: String
    public var emoji: String
    public var outgoing: Bool
    public init(id: String, emoji: String, outgoing: Bool) {
        self.id = id; self.emoji = emoji; self.outgoing = outgoing
    }
}
// History delivery is separate from acceptance of the send Apple Event.
public enum MessageDelivery: Sendable, Hashable {
    case unknown, delivered, failed
}
public struct Message: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var guid: String
    public var chatID: String
    public var text: String
    public var outgoing: Bool
    public var replyTo: String?
    public var date: Date
    public var reactions: [MessageReaction]
    public var attachments: [MessageAttachment]
    public var delivery: MessageDelivery
    public var businessPayload: BusinessMessagePayload?
    public var linkPreview: (url: URL, remainingText: String)? {
        guard let (url, range) = LinkPreviewDetector.firstWebLink(in: text) else { return nil }
        var body = text
        body.removeSubrange(range)
        return (url, body.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    public init(id: Int64, guid: String, chatID: String, text: String, outgoing: Bool, replyTo: String? = nil, date: Date = Date(), reactions: [MessageReaction] = [], attachments: [MessageAttachment] = [], delivery: MessageDelivery = .unknown, businessPayload: BusinessMessagePayload? = nil) {
        self.id = id; self.guid = guid; self.chatID = chatID; self.text = text; self.outgoing = outgoing; self.replyTo = replyTo; self.date = date; self.reactions = reactions
        self.attachments = attachments
        self.delivery = delivery
        self.businessPayload = businessPayload
    }
}
public enum Submission: String, Codable, Sendable {
    case ready, sending, submitted, failed, uncertain
    public var canRetry: Bool { self == .failed }
    public var mayHaveBeenSent: Bool { self == .sending || self == .submitted || self == .uncertain }
    public static func failure(afterAttempt: Bool, error: Error) -> Submission {
        if case SendFailure.notSubmitted = error { return .failed }
        return afterAttempt ? .uncertain : .failed
    }
    public var label: String {
        switch self { case .ready: "Ready"; case .sending: "Submitting…"; case .submitted: "Submitted to Messages"; case .failed: "Failed · retry available"; case .uncertain: "Needs reconciliation · no resend" }
    }
}
public enum SendFailure: LocalizedError {
    case notSubmitted(String), ambiguous(String)
    public var errorDescription: String? {
        switch self { case .notSubmitted(let text), .ambiguous(let text): text }
    }
}
public struct Member: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID { agentID }
    public var agentID: UUID
    public var name: String
    public var chat: Chat
    public var submission: Submission = .ready
    public var anchor: Anchor?
    public var error: String?
    public var baseline: Int64?
    public var attemptedAt: Date?
    public var payload: OutgoingPayload?
    public init(agentID: UUID, name: String, chat: Chat) { self.agentID = agentID; self.name = name; self.chat = chat }
    public mutating func apply(_ payload: OutgoingPayload) {
        self.payload = payload; submission = payload.submission; anchor = payload.anchor; error = payload.error
        baseline = payload.parts.first?.baseline; attemptedAt = payload.parts.first?.attemptedAt
    }
}
public struct FollowUp: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var text: String
    public var sharedWithAll: Bool?
    public var memberIDs: [UUID]
    public var states: [String: Submission] = [:]
    public var errors: [String: String] = [:]
    public var created = Date()
    public var payloads: [String: OutgoingPayload]?
    public init(text: String, memberIDs: [UUID]) { self.text = text; self.memberIDs = memberIDs }
    public mutating func apply(_ payload: OutgoingPayload, for key: String) {
        if payloads == nil { payloads = [:] }
        payloads?[key] = payload; states[key] = payload.submission; errors[key] = payload.error
    }
    public func recipientsForRecovery(resumeUnsent: Bool) -> [UUID] {
        memberIDs.filter { states[$0.uuidString] == (resumeUnsent ? .ready : .failed) }
    }
}
public struct ConversationRecipients: Codable, Equatable, Sendable {
    public var selectedConversation: UUID?
    public var excluded: Set<UUID> = []
    public init() {}
    public mutating func selectConversation(_ id: UUID) {
        selectedConversation = id
    }
    public mutating func toggleRecipient(_ id: UUID, in members: [Member]) {
        guard members.contains(where: { $0.id == id }) else { return }
        var recipients = Set(recipientIDs(in: members))
        if recipients.contains(id) { recipients.remove(id) } else { recipients.insert(id) }
        selectedConversation = nil
        excluded = Set(members.map(\.id)).subtracting(recipients)
    }
    public func recipientIDs(in members: [Member]) -> [UUID] {
        members.filter { member in
            selectedConversation.map { $0 == member.id } ?? !excluded.contains(member.id)
        }.map(\.id)
    }
}
public struct ConversationContextMessage: Codable, Equatable, Sendable {
    public var followUpID: UUID?
    public var text: String
    public var attachments: [MessageAttachment]
    public var sharedWithAll: Bool?
    public var created: Date?
    public init(text: String, attachments: [MessageAttachment] = [], followUpID: UUID? = nil, created: Date = Date()) {
        self.followUpID = followUpID; self.text = text; self.attachments = attachments
        sharedWithAll = true; self.created = created
    }
}
public struct Comparison: Codable, Identifiable, Sendable {
    public var id = UUID()
    public var prompt: String
    public var created = Date()
    public var members: [Member]
    public var followUps: [FollowUp] = []
    public var sharedContext: [ConversationContextMessage]?
    public var allDraft: String = ""
    public var privateDrafts: [String: String] = [:]
    public var attachments: [MessageAttachment]?
    public var allAttachmentsDraft: [MessageAttachment]?
    public var privateAttachmentDrafts: [String: [MessageAttachment]]?
    public var recipientSelection: ConversationRecipients?
    // Optional fields keep older saved conversations active without a migration.
    public var endedAt: Date?
    public var endMessageRows: [String: Int64]?
    public var endedWebHistory: [String: [WebPageMessage]]?
    public func includes(_ message: Message) -> Bool {
        guard let endedAt else { return true }
        return message.date <= endedAt && message.id <= (endMessageRows?[message.chatID] ?? 0)
    }
    public var summary: ComparisonSummary?
    public var webProviders: [WebProvider]?
    public var webAgentIDs: [WebAgentID]?
    public var resolvedWebAgentIDs: [WebAgentID] { webAgentIDs ?? (webProviders ?? []).map { WebAgentID(provider: $0) } }
    public mutating func setWebAgents(_ agents: [WebAgentID]) {
        var seen: Set<WebAgentID> = []
        webAgentIDs = agents.filter { seen.insert($0).inserted }
        webProviders = WebProvider.allCases.filter { provider in agents.contains { $0.provider == provider } }
    }
    public var webProviderIdentityVersion: Int?
    public init(prompt: String, members: [Member]) { self.prompt = prompt; self.members = members; webProviderIdentityVersion = 2; sharedContext = [] }
    public mutating func completeSharedBroadcast(followUpID: UUID, recipients: Set<UUID>) {
        guard !recipients.isEmpty, let index = followUps.firstIndex(where: { $0.id == followUpID }),
              Set(followUps[index].memberIDs) == recipients else { return }
        followUps[index].sharedWithAll = true
        recordSharedFollowUp(followUps[index])
    }
    public mutating func recordSharedMessage(_ message: ConversationContextMessage) {
        guard message.sharedWithAll == true else { return }
        var context = Array(joiningContext().dropFirst())
        if message.followUpID == nil || !context.contains(where: { $0.followUpID == message.followUpID }) {
            context.append(message)
        }
        sharedContext = context.sorted { ($0.created ?? .distantPast) < ($1.created ?? .distantPast) }
    }
    public mutating func recordSharedFollowUp(_ followUp: FollowUp) {
        guard followUp.sharedWithAll == true, !followUp.memberIDs.isEmpty,
              followUp.memberIDs.allSatisfy({ followUp.states[$0.uuidString] == .submitted }) else { return }
        let files = followUp.payloads?.values.first?.parts.compactMap(\.attachment) ?? []
        recordSharedMessage(ConversationContextMessage(text: followUp.text, attachments: files, followUpID: followUp.id, created: followUp.created))
    }
    public func joiningContext() -> [ConversationContextMessage] {
        let original = ConversationContextMessage(text: prompt, attachments: attachments ?? [], created: created)
        // Unknown legacy scope is not permission to share a private message.
        var context = (sharedContext ?? []).filter { $0.sharedWithAll == true }
        for followUp in followUps where followUp.sharedWithAll == true && !followUp.memberIDs.isEmpty {
            guard followUp.memberIDs.allSatisfy({ followUp.states[$0.uuidString] == .submitted }),
                  !context.contains(where: { $0.followUpID == followUp.id }) else { continue }
            let files = followUp.payloads?.values.first?.parts.compactMap(\.attachment) ?? []
            context.append(ConversationContextMessage(text: followUp.text, attachments: files, followUpID: followUp.id, created: followUp.created))
        }
        return [original] + context.sorted { ($0.created ?? .distantPast) < ($1.created ?? .distantPast) }
    }
    public func joiningPayload() -> OutgoingPayload {
        var payload = OutgoingPayload(text: "", attachments: [])
        payload.parts = joiningContext().flatMap { OutgoingPayload(text: $0.text, attachments: $0.attachments).parts }
        return payload
    }
    public func joiningPrompt() -> String {
        joiningContext().map(\.text).joined(separator: "\n\n")
    }
    /// A name the user gave the conversation (from the phone's Details); nil uses the prompt.
    /// Optional, so older saved conversations decode unchanged.
    public var customTitle: String?
    public var derivedTitle: String { String((prompt.isEmpty ? attachments?.map(\.filename).joined(separator: ", ") ?? "Attachment" : prompt).prefix(65)) }
    public var title: String { customTitle ?? derivedTitle }
    /// The longest name a conversation can be given.
    public static let maximumTitleLength = 80
}
public struct SavedFrame: Codable, Sendable { public var x: Double; public var y: Double; public var width: Double; public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }
}
public enum ComparisonWindowStyle: String, Codable, CaseIterable, Sendable {
    case connected, separate
}
public struct AppState: Codable, Sendable {
    public var version = 1
    public var agents: [Agent] = []
    public var comparisons: [Comparison] = []
    public var draft: String = ""
    public var workspaceDrafts: [String: String]?
    public var businessChoiceAttempts: [String: BusinessChoiceAttempt]?
    public var attachmentsDraft: [MessageAttachment]?
    public var selection: Set<UUID> = []
    public var frames: [String: SavedFrame] = [:]
    public var windowStyle: ComparisonWindowStyle?
    public var personalAgentProvider: String?
    public var onboarding: OnboardingState?
    public var sharingConsent: SharingConsent?
    public var agentGrid: AgentGridLayout?
    public var effectiveWindowStyle: ComparisonWindowStyle { windowStyle ?? .connected }
    public init() {}
    @discardableResult
    public mutating func pinBusinessDestinations(chats: [Chat]) -> Bool {
        var changed = false
        for index in agents.indices where agents[index].destination == nil {
            guard let chat = ChatResolver.automaticBusinessConversation(agent: agents[index], chats: chats), chat.eligible else { continue }
            agents[index].destination = MessagesDestination(chat: chat)
            changed = true
        }
        return changed
    }
    @discardableResult
    public mutating func retainAvailableSelection(chats: [Chat]) -> Bool {
        let available = Set(agents.filter { ChatResolver.resolve(agent: $0, chats: chats) != nil }.map(\.id))
        let retained = selection.intersection(available)
        guard retained != selection else { return false }
        selection = retained
        return true
    }
    public func recoveringInFlight() -> AppState {
        var result = self
        for (guid, attempt) in result.businessChoiceAttempts ?? [:] where attempt.status == .attempting {
            result.businessChoiceAttempts?[guid]?.status = .uncertain
            result.businessChoiceAttempts?[guid]?.detail = "The app stopped during selection. Check Messages before taking another action."
        }
        for i in result.comparisons.indices {
            for j in result.comparisons[i].members.indices {
                if let payload = result.comparisons[i].members[j].payload {
                    result.comparisons[i].members[j].apply(payload.recoveringInFlight())
                }
            }
            for j in result.comparisons[i].members.indices where result.comparisons[i].members[j].submission == .sending {
                result.comparisons[i].members[j].submission = .uncertain
                result.comparisons[i].members[j].error = "The app stopped during submission. Refresh to reconcile; do not resend blindly."
            }
            for k in result.comparisons[i].followUps.indices {
                if let payloads = result.comparisons[i].followUps[k].payloads {
                    for (key, payload) in payloads {
                        let recovered = payload.recoveringInFlight()
                        result.comparisons[i].followUps[k].apply(recovered, for: key)
                    }
                }
                for (key, value) in result.comparisons[i].followUps[k].states where value == .sending { result.comparisons[i].followUps[k].states[key] = .uncertain }
            }
        }
        return result
    }
}
