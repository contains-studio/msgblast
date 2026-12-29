import Combine
import CryptoKit
import Foundation
import os
import msgblastRemoteProtocol

/// Everything the projection reads, gathered on the main actor from AppModel and
/// WebAgents. Derived state only: nothing here is persisted.
public struct RemoteProjectionInput: Sendable {
    public var macStatus: MacStatus
    public var gridAgentIDs: [String]
    public var agents: [AgentAvailability]
    public var comparisons: [Comparison]
    /// comparison → Messages member → transcript rows in the comparison's range.
    public var messagesTranscripts: [UUID: [UUID: [Message]]]
    /// comparison → agent → transcript read from the session (or `endedWebHistory`).
    public var webHistories: [UUID: [WebAgentID: [WebPageMessage]]]
    public var webAttempts: [UUID: [WebAgentID: [WebSendAttempt]]]
    public var canEnd: [UUID: Bool]
    public var reports: [UUID: RemoteReport]
    /// Product image URL → file already on disk. Missing entries are still downloading.
    public var webImages: [String: MessageAttachment] = [:]
    /// comparison → agent → suggestion buttons under its newest reply (shopping websites).
    public var webActions: [UUID: [WebAgentID: WebPageActions]] = [:]
    public init(macStatus: MacStatus, gridAgentIDs: [String], agents: [AgentAvailability], comparisons: [Comparison], messagesTranscripts: [UUID: [UUID: [Message]]] = [:],
                webHistories: [UUID: [WebAgentID: [WebPageMessage]]] = [:], webAttempts: [UUID: [WebAgentID: [WebSendAttempt]]] = [:], canEnd: [UUID: Bool] = [:], reports: [UUID: RemoteReport] = [:]) {
        self.macStatus = macStatus; self.gridAgentIDs = gridAgentIDs; self.agents = agents; self.comparisons = comparisons
        self.messagesTranscripts = messagesTranscripts; self.webHistories = webHistories; self.webAttempts = webAttempts; self.canEnd = canEnd; self.reports = reports
    }

    /// Reads website/app/CLI/bot histories and attempts without loading pages or sending.
    @MainActor public mutating func gatherWebState(from sessions: [WebAgentSession], imageCache: WebImageCache? = nil) {
        let sessionsByID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var attemptsBySession: [WebAgentID: [UUID: [WebSendAttempt]]] = [:]
        attemptsBySession.reserveCapacity(sessionsByID.count)
        for (id, session) in sessionsByID where !session.state.attempts.isEmpty {
            var grouped: [UUID: [WebSendAttempt]] = [:]
            for attempt in session.state.attempts {
                if let cid = attempt.comparisonID { grouped[cid, default: []].append(attempt) }
            }
            attemptsBySession[id] = grouped
        }
        for comparison in comparisons {
            var histories: [WebAgentID: [WebPageMessage]] = [:], attempts: [WebAgentID: [WebSendAttempt]] = [:]
            var endable = true
            for agent in comparison.resolvedWebAgentIDs {
                let session = sessionsByID[agent]
                if comparison.endedAt == nil, let actions = session?.actionsForComparison(comparison.id) { webActions[comparison.id, default: [:]][agent] = actions }
                if comparison.endedAt != nil { histories[agent] = comparison.endedWebHistory?[agent.id] ?? [] }
                else { histories[agent] = session?.messagesForComparison(comparison.id) ?? [] }
                attempts[agent] = attemptsBySession[agent]?[comparison.id] ?? []
                if session?.canArchiveComparison(comparison.id) != true { endable = false }
            }
            webHistories[comparison.id] = histories
            webAttempts[comparison.id] = attempts
            canEnd[comparison.id] = comparison.endedAt == nil && endable
        }
        let urls = productImageURLs()
        imageCache?.prefetch(urls)
        webImages = imageCache?.attachments(for: urls) ?? [:]
    }

    /// Only the shopping adapters contribute product photos.
    func productImageURLs() -> [String] {
        webHistories.values.flatMap { agents in
            agents.flatMap { agent, messages -> [String] in
                if agent.provider == .sparky {
                    return messages.flatMap { $0.products ?? [] }.compactMap { $0.imageURL.flatMap(WebImageURL.walmart)?.absoluteString }
                }
                guard agent.provider == .alexaShopping else { return [] }
                return messages.flatMap { $0.images ?? [] }
            }
        }.filter { WebImageURL.allowed($0) != nil }
    }
}

/// A normalized projection keyed by stable ids, ready to diff.
public struct RemoteProjectionState: Equatable, Sendable {
    public var macStatus: MacStatus
    public var grid: RemoteGrid
    public var agents: [AgentAvailability]
    public var conversations: [RemoteConversation]
    public var turns: [RemoteTurn]
    public var attempts: [RemoteAttempt]
    public init(macStatus: MacStatus, grid: RemoteGrid, agents: [AgentAvailability], conversations: [RemoteConversation], turns: [RemoteTurn], attempts: [RemoteAttempt]) {
        self.macStatus = macStatus; self.grid = grid; self.agents = agents; self.conversations = conversations; self.turns = turns; self.attempts = attempts
    }
}

public enum RemoteProjectionBuilder {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let cache = OSAllocatedUnfairLock(initialState: [UUID: CachedComparison]())

    private struct ComparisonCacheKey: Sendable {
        let prompt: String
        let customTitle: String?
        let created: Date
        let endedAt: Date?
        let attachments: [MessageAttachment]?
        let members: [Member]
        let followUps: [FollowUp]
        let webAgentIDs: [WebAgentID]
        let transcripts: [UUID: [Message]]
        let webHistories: [WebAgentID: [WebPageMessage]]
        let webAttempts: [WebAgentID: [WebSendAttempt]]
        let webActions: [WebAgentID: WebPageActions]
        let canEnd: Bool?
        let report: RemoteReport?
        let webImages: [String: MessageAttachment]

        func matches(_ other: ComparisonCacheKey) -> Bool {
            guard canEnd == other.canEnd, endedAt == other.endedAt, created == other.created,
                  customTitle == other.customTitle, prompt == other.prompt, report == other.report,
                  attachments == other.attachments, webAgentIDs == other.webAgentIDs,
                  webActions == other.webActions, webImages == other.webImages,
                  Self.sameArray(members, other.members),
                  Self.sameArray(followUps, other.followUps),
                  Self.sameArrayDict(transcripts, other.transcripts),
                  Self.sameArrayDict(webHistories, other.webHistories),
                  Self.sameArrayDict(webAttempts, other.webAttempts) else { return false }
            return true
        }

        private static func sameArray<T: Equatable>(_ lhs: [T], _ rhs: [T]) -> Bool {
            guard lhs.count == rhs.count else { return false }
            if lhs.isEmpty { return true }
            let sameBuffer = lhs.withUnsafeBufferPointer { lBuf in
                rhs.withUnsafeBufferPointer { rBuf in
                    lBuf.baseAddress != nil && lBuf.baseAddress == rBuf.baseAddress
                }
            }
            return sameBuffer || lhs == rhs
        }

        private static func sameArrayDict<K: Hashable, V: Equatable>(_ lhs: [K: [V]], _ rhs: [K: [V]]) -> Bool {
            guard lhs.count == rhs.count else { return false }
            for (key, value) in lhs {
                guard let otherValue = rhs[key], sameArray(value, otherValue) else { return false }
            }
            return true
        }
    }

    private struct CachedComparison: Sendable {
        let key: ComparisonCacheKey
        let conversation: RemoteConversation
        let turns: [RemoteTurn]
        let attempts: [RemoteAttempt]
        let nextIncompleteExpiry: Date?
    }

    static func resetCache() {
        cache.withLock { $0.removeAll() }
    }

    static func hash(_ text: String) -> String {
        let digest: SHA256.Digest = text.utf8.withContiguousStorageIfAvailable { buffer in
            SHA256.hash(data: buffer)
        } ?? SHA256.hash(data: Data(text.utf8))
        var bytes = [UInt8](repeating: 0, count: 16)
        var offset = 0
        for byte in digest.prefix(8) {
            bytes[offset] = hexDigits[Int(byte >> 4)]
            bytes[offset + 1] = hexDigits[Int(byte & 0x0F)]
            offset += 2
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func refs(_ files: [MessageAttachment]) -> [RemoteAttachmentRef] {
        files.map { RemoteAttachmentRef(id: $0.id, filename: $0.filename, mimeType: $0.mimeType, byteCount: $0.byteCount) }
    }
    static func status(_ submission: Submission) -> RemoteAttemptStatus { RemoteAttemptStatus(rawValue: submission.rawValue) ?? .uncertain }
    static func status(_ web: WebSendStatus) -> RemoteAttemptStatus { RemoteAttemptStatus(rawValue: web.rawValue) ?? .uncertain }
    /// A Messages reaction made by you (outgoing) or by the contact.
    static func reactions(_ reactions: [MessageReaction], contact: String) -> [RemoteReaction]? {
        let mapped = reactions.map { RemoteReaction(emoji: $0.emoji, agentID: $0.outgoing ? nil : contact) }
        return mapped.isEmpty ? nil : mapped
    }
    static func role(_ role: String) -> RemoteTurnRole { role == "user" ? .user : role == "assistant" ? .assistant : .system }

    /// The files recorded on each projected turn, by the same turn ids `state(from:)` uses.
    /// `fetchAttachment` reads only these.
    public static func attachmentFiles(from input: RemoteProjectionInput) -> [String: [MessageAttachment]] {
        var files: [String: [MessageAttachment]] = [:]
        for comparison in input.comparisons {
            let cid = comparison.id
            if let prompt = comparison.attachments, !prompt.isEmpty { files["p:\(cid.uuidString)"] = prompt }
            for member in comparison.members {
                for message in input.messagesTranscripts[cid]?[member.id] ?? [] where !message.outgoing && !message.attachments.isEmpty {
                    files["m:\(message.guid)"] = message.attachments
                }
            }
            for followUp in comparison.followUps {
                let attached = followUp.payloads?.values.first?.parts.compactMap(\.attachment) ?? []
                if !attached.isEmpty { files["f:\(followUp.id.uuidString)"] = attached }
            }
            recordWebImages(input, comparison: cid, into: &files)
        }
        return files
    }

    public static func state(from input: RemoteProjectionInput) -> RemoteProjectionState {
        PerformanceTrace.shared.measure(.projectionBuild, itemCount: { $0.turns.count }) {
            let now = Date()
            let projected = projectComparisons(from: input, now: now)
            return assembleSnapshot(from: input, entries: projected)
        }
    }

    private static func projectComparisons(from input: RemoteProjectionInput, now: Date) -> [CachedComparison] {
        var projected: [CachedComparison] = []
        projected.reserveCapacity(input.comparisons.count)
        let snapshotCache = cache.withLock { $0 }
        var updates: [UUID: CachedComparison] = [:]

        for comparison in input.comparisons {
            let key = cacheKey(for: comparison, input: input)
            if let existing = snapshotCache[comparison.id],
               existing.key.matches(key),
               existing.nextIncompleteExpiry == nil || now < existing.nextIncompleteExpiry! {
                projected.append(existing)
                continue
            }
            let built = buildComparison(comparison, key: key, input: input, now: now)
            projected.append(built)
            updates[comparison.id] = built
        }

        if !updates.isEmpty || snapshotCache.count > max(256, input.comparisons.count * 2) {
            let activeIDs = Set(input.comparisons.map(\.id))
            let updatedEntries = updates
            cache.withLock { store in
                for (id, entry) in updatedEntries { store[id] = entry }
                if store.count > max(256, activeIDs.count * 2) {
                    store = store.filter { activeIDs.contains($0.key) }
                }
            }
        }
        return projected
    }

    private static func assembleSnapshot(from input: RemoteProjectionInput, entries: [CachedComparison]) -> RemoteProjectionState {
        var conversations: [RemoteConversation] = []
        var turns: [RemoteTurn] = []
        var attempts: [RemoteAttempt] = []
        conversations.reserveCapacity(entries.count)
        turns.reserveCapacity(entries.reduce(0) { $0 + $1.turns.count })
        attempts.reserveCapacity(entries.reduce(0) { $0 + $1.attempts.count })
        for entry in entries {
            conversations.append(entry.conversation)
            turns.append(contentsOf: entry.turns)
            attempts.append(contentsOf: entry.attempts)
        }
        return RemoteProjectionState(macStatus: input.macStatus, grid: RemoteGrid(visibleAgentIDs: input.gridAgentIDs),
                                     agents: input.agents, conversations: conversations, turns: turns, attempts: attempts)
    }

    private static func cacheKey(for comparison: Comparison, input: RemoteProjectionInput) -> ComparisonCacheKey {
        let cid = comparison.id
        let histories = input.webHistories[cid] ?? [:]
        let relevantImages = relevantWebImages(for: histories, allImages: input.webImages)
        return ComparisonCacheKey(
            prompt: comparison.prompt,
            customTitle: comparison.customTitle,
            created: comparison.created,
            endedAt: comparison.endedAt,
            attachments: comparison.attachments,
            members: comparison.members,
            followUps: comparison.followUps,
            webAgentIDs: comparison.resolvedWebAgentIDs,
            transcripts: input.messagesTranscripts[cid] ?? [:],
            webHistories: histories,
            webAttempts: input.webAttempts[cid] ?? [:],
            webActions: input.webActions[cid] ?? [:],
            canEnd: input.canEnd[cid],
            report: input.reports[cid],
            webImages: relevantImages
        )
    }

    private static func relevantWebImages(
        for histories: [WebAgentID: [WebPageMessage]],
        allImages: [String: MessageAttachment]
    ) -> [String: MessageAttachment] {
        guard !allImages.isEmpty else { return [:] }
        var relevant: [String: MessageAttachment] = [:]
        for (agent, messages) in histories {
            if agent.provider == .sparky {
                for message in messages {
                    for product in message.products ?? [] {
                        if let url = product.imageURL, let file = allImages[url] { relevant[url] = file }
                    }
                }
            } else if agent.provider == .alexaShopping {
                for message in messages {
                    for url in message.images ?? [] {
                        if let file = allImages[url] { relevant[url] = file }
                    }
                }
            }
        }
        return relevant
    }

    /// Projects one comparison into a cacheable entry.
    private static func buildComparison(
        _ comparison: Comparison,
        key: ComparisonCacheKey,
        input: RemoteProjectionInput,
        now: Date
    ) -> CachedComparison {
        let cid = comparison.id
        var activity = comparison.created
        var localTurns: [RemoteTurn] = []
        var conversationAttempts: [RemoteAttempt] = []
        localTurns.append(RemoteTurn(id: "p:\(cid.uuidString)", conversationID: cid, agentID: nil, role: .user, origin: .sharedPrompt, text: comparison.prompt,
                                     created: comparison.created, ordinal: 0, attachments: refs(comparison.attachments ?? []), contentHash: hash(comparison.prompt)))
        appendMessagesMembers(comparison, input: input, turns: &localTurns, attempts: &conversationAttempts, activity: &activity)
        appendFollowUps(comparison, turns: &localTurns, attempts: &conversationAttempts, activity: &activity)
        appendWebAgents(comparison, input: input, turns: &localTurns, attempts: &conversationAttempts, activity: &activity)
        attachReactionsOnYours(comparison, input: input, turns: &localTurns)
        let (incomplete, nextExpiry) = incompleteNativeAttempts(comparison, input: input, now: now)
        let conversation = RemoteConversation(
            id: cid, title: comparison.title, prompt: comparison.prompt, created: comparison.created, endedAt: comparison.endedAt,
            agentIDs: comparison.members.map { RemoteAgentIDs.messages($0.id) } + comparison.resolvedWebAgentIDs.map(\.id),
            canEnd: input.canEnd[cid] ?? (comparison.endedAt == nil),
            unresolvedAttemptCount: conversationAttempts.filter(\.status.isUnresolved).count,
            lastActivity: activity, report: input.reports[cid], incompleteAttempts: incomplete
        )
        return CachedComparison(key: key, conversation: conversation, turns: localTurns, attempts: conversationAttempts, nextIncompleteExpiry: nextExpiry)
    }

    private static func incompleteNativeAttempts(
        _ comparison: Comparison,
        input: RemoteProjectionInput,
        now: Date
    ) -> ([RemoteIncompleteAttempt], Date?) {
        let cid = comparison.id
        var incomplete: [RemoteIncompleteAttempt] = []
        var nextExpiry: Date?
        // Native requests (Mac apps, CLIs, bots) that never completed block that agent here.
        for agent in comparison.resolvedWebAgentIDs where agent.provider.usesNativeConversation {
            for attempt in input.webAttempts[cid]?[agent] ?? [] {
                if attempt.blocksAsIncomplete(now: now) {
                    incomplete.append(RemoteIncompleteAttempt(agentID: agent.id, attemptID: "wa:\(attempt.id.uuidString)", reasonCode: .incompleteRequestBlocking))
                } else if attempt.isAwaitingReply(now: now) {
                    let expiry = attempt.created.addingTimeInterval(WebSendAttempt.replyWindow)
                    nextExpiry = nextExpiry.map { min($0, expiry) } ?? expiry
                }
            }
        }
        return (incomplete, nextExpiry)
    }

    private static func appendMessagesMembers(_ comparison: Comparison, input: RemoteProjectionInput, turns: inout [RemoteTurn],
                                              attempts conversationAttempts: inout [RemoteAttempt], activity: inout Date) {
        let cid = comparison.id
        for member in comparison.members {
            let agentID = RemoteAgentIDs.messages(member.id)
            conversationAttempts.append(RemoteAttempt(id: "ma:\(cid.uuidString):\(member.id.uuidString)", conversationID: cid, agentID: agentID, text: comparison.prompt,
                                                      status: status(member.submission), detail: member.error, created: member.attemptedAt))
            for (index, message) in (input.messagesTranscripts[cid]?[member.id] ?? []).enumerated() where !message.outgoing {
                turns.append(RemoteTurn(id: "m:\(message.guid)", conversationID: cid, agentID: agentID, role: .assistant, origin: .messagesHistory, text: message.text,
                                        created: message.date, ordinal: index, attachments: refs(message.attachments), contentHash: hash(message.text),
                                        reactions: reactions(message.reactions, contact: agentID)))
                activity = max(activity, message.date)
            }
        }
    }

    private static func appendFollowUps(_ comparison: Comparison, turns: inout [RemoteTurn], attempts conversationAttempts: inout [RemoteAttempt], activity: inout Date) {
        let cid = comparison.id
        for (index, followUp) in comparison.followUps.enumerated() {
            let privateMember = followUp.sharedWithAll != true && followUp.memberIDs.count == 1 ? followUp.memberIDs.first : nil
            let files = followUp.payloads?.values.first?.parts.compactMap(\.attachment) ?? []
            turns.append(RemoteTurn(id: "f:\(followUp.id.uuidString)", conversationID: cid, agentID: privateMember.map(RemoteAgentIDs.messages), role: .user, origin: .followUp,
                                    text: followUp.text, created: followUp.created, ordinal: index + 1, attachments: refs(files), contentHash: hash(followUp.text)))
            activity = max(activity, followUp.created)
            for member in followUp.memberIDs {
                let key = member.uuidString
                conversationAttempts.append(RemoteAttempt(id: "fa:\(followUp.id.uuidString):\(key)", conversationID: cid, agentID: RemoteAgentIDs.messages(member),
                    text: followUp.text, status: followUp.states[key].map(status) ?? .ready, detail: followUp.errors[key], created: followUp.created))
            }
        }
    }

    private static func appendWebAgents(_ comparison: Comparison, input: RemoteProjectionInput, turns: inout [RemoteTurn],
                                        attempts conversationAttempts: inout [RemoteAttempt], activity: inout Date) {
        let cid = comparison.id
        for agent in comparison.resolvedWebAgentIDs {
            // Native transcripts carry stable ids. Website DOM ids may be synthetic, so a
            // website turn is keyed by its position; a re-render or a growing reply is an update.
            for (ordinal, row) in webRows(input, comparison: cid, agent: agent).enumerated() {
                let offered = input.webActions[cid]?[agent]
                let choices: [String]?
                if let product = row.product {
                    choices = offered?.label(for: product, in: row.message.id).map { [$0] }
                } else {
                    choices = row.isProse ? nil : offered?.labels(for: row.message.id)
                }
                turns.append(RemoteTurn(id: row.id, conversationID: cid, agentID: agent.id, role: role(row.message.role), origin: .agentTranscript,
                                        text: row.text, created: nil, ordinal: ordinal, attachments: refs(row.files), contentHash: hash(row.text),
                                        actions: choices, actionsID: choices == nil ? nil : offered?.offerID))
            }
            for attempt in input.webAttempts[cid]?[agent] ?? [] {
                conversationAttempts.append(RemoteAttempt(id: "wa:\(attempt.id.uuidString)", conversationID: cid, agentID: agent.id, text: attempt.text,
                                                          status: status(attempt.status), detail: attempt.detail, created: attempt.created))
                activity = max(activity, attempt.created)
            }
        }
    }

    private struct WebRow {
        let id: String
        let message: WebPageMessage
        let text: String
        var files: [MessageAttachment] = []
        var product: WebShoppingProduct?
        var isProse = false
    }

    private static func webRows(_ input: RemoteProjectionInput, comparison: UUID, agent: WebAgentID) -> [WebRow] {
        (input.webHistories[comparison]?[agent] ?? []).enumerated().flatMap { ordinal, message -> [WebRow] in
            let key = agent.provider.usesNativeConversation ? message.id : String(ordinal)
            let id = "w:\(agent.id):\(comparison.uuidString):\(key)"
            if agent.provider == .sparky, let products = message.products, !products.isEmpty {
                var rows: [WebRow] = []
                var remaining = message.text[...]
                for product in products {
                    guard let match = remaining.range(of: product.text), !product.text.isEmpty else { break }
                    let prose = remaining[..<match.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !prose.isEmpty { rows.append(WebRow(id: "\(id):before:\(product.url)", message: message, text: prose, isProse: true)) }
                    let file = product.imageURL.flatMap { WebImageURL.walmart($0) == nil ? nil : input.webImages[$0] }
                    rows.append(WebRow(id: "\(id):product:\(product.url)", message: message, text: product.text, files: file.map { [$0] } ?? [], product: product))
                    remaining = remaining[match.upperBound...]
                }
                if rows.compactMap(\.product).count == products.count, Set(rows.map(\.id)).count == rows.count {
                    let tail = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !tail.isEmpty { rows.append(WebRow(id: id + ":tail", message: message, text: tail, isProse: true)) }
                    return rows
                }
            }
            return [WebRow(id: id, message: message, text: message.text, files: downloadedImages(message, input: input))]
        }
    }

    /// All of a message's photos or none, so an attachment index never points at a different file later.
    private static func downloadedImages(_ message: WebPageMessage, input: RemoteProjectionInput) -> [MessageAttachment] {
        let files = (message.images ?? []).filter { WebImageURL.allowed($0) != nil }.map { input.webImages[$0] }
        return files.contains { $0 == nil } ? [] : files.compactMap { $0 }
    }

    /// Same turn ids as `appendWebAgents`, and only files that have finished downloading.
    private static func recordWebImages(_ input: RemoteProjectionInput, comparison: UUID, into files: inout [String: [MessageAttachment]]) {
        for agent in input.webHistories[comparison]?.keys ?? [:].keys {
            for row in webRows(input, comparison: comparison, agent: agent) where !row.files.isEmpty { files[row.id] = row.files }
        }
    }

    /// Tapbacks on your own messages: the contact reacted to the prompt or a follow-up
    /// you sent; attach them to that turn rather than showing them as messages.
    private static func attachReactionsOnYours(_ comparison: Comparison, input: RemoteProjectionInput, turns: inout [RemoteTurn]) {
        let cid = comparison.id
        var onYours: [String: [RemoteReaction]] = [:]
        for member in comparison.members {
            let agentID = RemoteAgentIDs.messages(member.id)
            for message in input.messagesTranscripts[cid]?[member.id] ?? [] where message.outgoing && !message.reactions.isEmpty {
                let target = message.text == comparison.prompt ? "p:\(cid.uuidString)"
                    : comparison.followUps.last { $0.text == message.text && $0.memberIDs.contains(member.id) }.map { "f:\($0.id.uuidString)" }
                guard let target else { continue }
                onYours[target, default: []] += reactions(message.reactions, contact: agentID) ?? []
            }
        }
        guard !onYours.isEmpty else { return }
        for index in turns.indices where turns[index].conversationID == cid {
            if let added = onYours[turns[index].id], !added.isEmpty { turns[index].reactions = (turns[index].reactions ?? []) + added }
        }
    }
}

/// Diffs successive projections by stable id into seq-numbered events and keeps
/// a bounded history for `sinceSeq` resume. Older cursors get a full snapshot.
public final class RemoteChangeJournal {
    public let capacity: Int
    public private(set) var seq: UInt64
    public private(set) var state: RemoteProjectionState?
    private var history: [RemoteEvent] = []

    /// Starting from wall-clock milliseconds keeps seq increasing across Mac restarts,
    /// so a cursor from a previous run is always older than this journal and gets a snapshot.
    public init(capacity: Int = 5000, startingSeq: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000) * 1024) {
        self.capacity = capacity
        seq = startingSeq
    }

    public var oldestResumableSeq: UInt64 { history.first.map { $0.seq - 1 } ?? seq }

    @discardableResult
    public func apply(_ next: RemoteProjectionState) -> [RemoteEvent] {
        let changes = PerformanceTrace.shared.measure(.projectionDiff, itemCount: next.turns.count) {
            Self.diff(from: state, to: next)
        }
        state = next
        let events = changes.map { change -> RemoteEvent in seq += 1; return RemoteEvent(seq: seq, change: change) }
        history += events
        if history.count > capacity { history.removeFirst(history.count - capacity) }
        return events
    }

    /// Events after `cursor`, or nil when the cursor is unknown or older than the history.
    public func events(since cursor: UInt64) -> [RemoteEvent]? {
        guard cursor <= seq, cursor >= oldestResumableSeq else { return nil }
        return history.filter { $0.seq > cursor }
    }

    public func snapshot() -> RemoteSnapshot? {
        guard let state else { return nil }
        return RemoteSnapshot(seq: seq, macStatus: state.macStatus, grid: state.grid, agents: state.agents, conversations: state.conversations,
                              turns: state.turns, attempts: state.attempts)
    }

    static func diff(from old: RemoteProjectionState?, to new: RemoteProjectionState) -> [RemoteChange] {
        var upserts: [RemoteChange] = []
        var removalGroups: [[RemoteChange]] = []
        if old.map({ !$0.macStatus.sameContent(as: new.macStatus) }) ?? true { upserts.append(.macStatus(new.macStatus)) }
        if old?.grid != new.grid { upserts.append(.grid(new.grid)) }
        removalGroups.append(diffCollection(old?.agents ?? [], new.agents, id: \.agentID, same: { $0.sameContent(as: $1) },
                                            upsert: RemoteChange.agentUpsert, remove: { .agentRemove(id: $0) }, upserts: &upserts))
        removalGroups.append(diffCollection(old?.conversations ?? [], new.conversations, id: \.id.uuidString, same: ==,
                                            upsert: RemoteChange.conversationUpsert, remove: { .conversationRemove(id: UUID(uuidString: $0)!) }, upserts: &upserts))
        removalGroups.append(diffCollection(old?.attempts ?? [], new.attempts, id: \.id, same: ==,
                                            upsert: RemoteChange.attemptUpsert, remove: { .attemptRemove(id: $0) }, upserts: &upserts))
        removalGroups.append(diffCollection(old?.turns ?? [], new.turns, id: \.id, same: ==,
                                            upsert: RemoteChange.turnUpsert, remove: { .turnRemove(id: $0) }, upserts: &upserts))
        for group in removalGroups.reversed() { upserts.append(contentsOf: group) }
        return upserts
    }

    private static func diffCollection<T>(
        _ before: [T],
        _ after: [T],
        id: (T) -> String,
        same: (T, T) -> Bool,
        upsert: (T) -> RemoteChange,
        remove: (String) -> RemoteChange,
        upserts: inout [RemoteChange]
    ) -> [RemoteChange] {
        var previous: [String: Int] = [:]
        previous.reserveCapacity(before.count)
        for (idx, value) in before.enumerated() { previous[id(value)] = idx }
        var seenFromBefore = [Bool](repeating: false, count: before.count)
        var seenNew: Set<String> = []
        for value in after {
            let key = id(value)
            if let oldIdx = previous[key] {
                if seenFromBefore[oldIdx] { continue }
                seenFromBefore[oldIdx] = true
                if same(before[oldIdx], value) { continue }
                upserts.append(upsert(value))
            } else if seenNew.insert(key).inserted {
                upserts.append(upsert(value))
            }
        }
        let hasDuplicates = previous.count < before.count
        var removals: [RemoteChange] = []
        for idx in before.indices.reversed() {
            let key = id(before[idx])
            let matched = hasDuplicates ? seenFromBefore[previous[key]!] : seenFromBefore[idx]
            if !matched { removals.append(remove(key)) }
        }
        return removals
    }
}

/// Watches AppModel/WebAgents `objectWillChange`, debounces, rebuilds the projection,
/// and emits the journal's events. One reader: the connected remote client.
@MainActor
public final class RemoteProjection {
    public let journal: RemoteChangeJournal
    public var onEvents: (([RemoteEvent]) -> Void)?
    public var debounce: Duration
    private let build: @MainActor () -> RemoteProjectionState
    private let triggers: [AnyPublisher<Void, Never>]
    private var subscriptions: Set<AnyCancellable> = []
    private var pending: Task<Void, Never>?

    public init(journal: RemoteChangeJournal = RemoteChangeJournal(), debounce: Duration = .milliseconds(100), triggers: [AnyPublisher<Void, Never>], build: @escaping @MainActor () -> RemoteProjectionState) {
        self.journal = journal; self.debounce = debounce; self.triggers = triggers; self.build = build
    }

    public var isObserving: Bool { !subscriptions.isEmpty }

    public func start() {
        guard subscriptions.isEmpty else { return }
        for trigger in triggers {
            trigger.sink { [weak self] in MainActor.assumeIsolated { self?.schedule() } }.store(in: &subscriptions)
        }
        refreshNow()
    }

    public func stop() {
        subscriptions.removeAll()
        pending?.cancel(); pending = nil
    }

    public func schedule() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            guard let delay = self?.debounce else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.refreshNow()
        }
    }

    @discardableResult
    public func refreshNow() -> [RemoteEvent] {
        let events = journal.apply(build())
        if !events.isEmpty { onEvents?(events) }
        return events
    }
}
