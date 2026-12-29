import Foundation
import SQLite3
import XCTest
@testable import msgblastCore
import msgblastRemoteProtocol

final class PerformanceBenchmarkTests: XCTestCase {
    private struct BenchmarkStats {
        let label: String
        let iterations: Int
        let p50Ms: Double
        let p95Ms: Double
        let maxMs: Double
        let meanMs: Double

        var summaryLine: String {
            String(
                format: "[PERF_BENCHMARK] %-44s n=%-3d p50=%7.3fms p95=%7.3fms mean=%7.3fms max=%7.3fms",
                (label as NSString).utf8String ?? "",
                iterations,
                p50Ms,
                p95Ms,
                meanMs,
                maxMs
            )
        }
    }

    private struct FakeWantService: WantService {
        let delay: Duration
        let listIDs: [String]
        let listsByID: [String: WantList]
        let commentsByListID: [String: [WantComment]]
        let suggestionsByListID: [String: [WantEntry]]
        let entriesByItemID: [String: [WantEntry]]

        func writableListIDs() async throws -> [String] {
            try await Task.sleep(for: delay)
            return listIDs
        }

        func list(_ id: String) async throws -> WantList {
            try await Task.sleep(for: delay)
            guard let found = listsByID[id] else { throw WantError.invalidResponse }
            return found
        }

        func entries(itemID: String) async throws -> [WantEntry] {
            try await Task.sleep(for: delay)
            return entriesByItemID[itemID] ?? []
        }

        func answer(questionID: String, text: String) async throws {
            try await Task.sleep(for: delay)
        }

        func comments(listID: String) async throws -> [WantComment] {
            try await Task.sleep(for: delay)
            return commentsByListID[listID] ?? []
        }

        func suggestions(listID: String) async throws -> [WantEntry] {
            try await Task.sleep(for: delay)
            return suggestionsByListID[listID] ?? []
        }

        func addItem(listID: String, text: String) async throws -> WantItem {
            try await Task.sleep(for: delay)
            throw WantError.invalidResponse
        }

        func poll(_ type: String, cursor: String?) async throws -> WantEventPage {
            try await Task.sleep(for: delay)
            return WantEventPage(events: [], cursor: cursor)
        }
    }

    private struct DriverEchoResponse: Decodable, Sendable {
        let ok: Bool
    }

    // MARK: - PerformanceTrace Unit & Privacy Tests

    func testPerformanceTraceRingBufferPercentilesAndClosedSchema() throws {
        let trace = PerformanceTrace(capacity: 8)
        for index in 1...20 {
            trace.record(.sqliteMessages, durationMs: Double(index), itemCount: index * 10, succeeded: index != 20)
        }
        let snap = trace.snapshot()
        XCTAssertEqual(snap.sampleCapacity, 8)
        XCTAssertEqual(snap.retainedSampleCount, 8)
        XCTAssertEqual(snap.totalRecordedCount, 20)

        let summary = try XCTUnwrap(snap.components.first { $0.component == .sqliteMessages })
        XCTAssertEqual(summary.count, 8)
        XCTAssertEqual(summary.p50Ms, 16.0, accuracy: 0.001)
        XCTAssertEqual(summary.p95Ms, 20.0, accuracy: 0.001)
        XCTAssertEqual(summary.maxMs, 20.0, accuracy: 0.001)
        XCTAssertEqual(summary.meanMs, 16.5, accuracy: 0.001)
        XCTAssertEqual(summary.failureCount, 1)

        #if DEBUG
        let jsonText = try trace.debugJSON(prettyPrinted: false)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["components", "retainedSampleCount", "sampleCapacity", "totalRecordedCount"])
        let components = try XCTUnwrap(object["components"] as? [[String: Any]])
        let allowedKeys: Set<String> = ["component", "count", "failureCount", "maxMs", "meanMs", "p50Ms", "p95Ms"]
        for entry in components {
            XCTAssertEqual(Set(entry.keys), allowedKeys)
        }
        #endif
    }

    func testPerformanceTraceCoversAllTenComponentsConcurrently() async {
        let trace = PerformanceTrace(capacity: 512)
        await withTaskGroup(of: Void.self) { group in
            for component in PerformanceComponent.allCases {
                group.addTask {
                    trace.measure(component, itemCount: 1) { _ = 1 + 1 }
                }
            }
        }
        let expected = Set([
            "sqlite.chats", "sqlite.messages", "store.save", "projection.build", "projection.diff",
            "send.prepare", "send.submit", "send.anchor", "wants.reload", "cua.call",
        ])
        let actual = Set(PerformanceComponent.allCases.map(\.rawValue))
        XCTAssertEqual(actual, expected)

        let snap = trace.snapshot()
        XCTAssertEqual(snap.retainedSampleCount, 10)
        XCTAssertEqual(Set(snap.components.map(\.component)), Set(PerformanceComponent.allCases))
    }

    // MARK: - Benchmark 1: MessagesDatabase (5,000-row fixture)

    func testBenchmarkMessagesDatabase5000Rows() throws {
        let dbURL = try makeSyntheticChatDatabase(messageCount: 5_000)
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        PerformanceTrace.shared.reset()
        let database = try MessagesDatabase(path: dbURL.path)
        let warmChats = try database.chats()
        XCTAssertEqual(warmChats.count, 11)
        let warmMessages = try database.messages(chatID: "iMessage;-;+15550001000", after: 0)
        XCTAssertEqual(warmMessages.count, 4_751)
        XCTAssertGreaterThan(warmMessages.filter { !$0.reactions.isEmpty }.count, 100)
        XCTAssertEqual(warmMessages.filter { !$0.attachments.isEmpty }.count, 50)

        let chatsStats = try measureSync(label: "sqlite.chats (12 chats, 5k+ msgs)", iterations: 20) {
            let chats = try database.chats()
            XCTAssertEqual(chats.count, 11)
        }
        let allMsgsStats = try measureSync(label: "sqlite.messages (5000 rows, after=0)", iterations: 20) {
            let messages = try database.messages(chatID: "iMessage;-;+15550001000", after: 0)
            XCTAssertEqual(messages.count, 4_751)
        }
        let tailMsgsStats = try measureSync(label: "sqlite.messages (tail, after=4500)", iterations: 20) {
            let messages = try database.messages(chatID: "iMessage;-;+15550001000", after: 4_500)
            XCTAssertGreaterThan(messages.count, 400)
        }
        print(chatsStats.summaryLine)
        print(allMsgsStats.summaryLine)
        print(tailMsgsStats.summaryLine)

        let snap = PerformanceTrace.shared.snapshot()
        XCTAssertTrue(snap.components.contains { $0.component == .sqliteChats && $0.count >= 20 })
        XCTAssertTrue(snap.components.contains { $0.component == .sqliteMessages && $0.count >= 40 })
    }

    // MARK: - Benchmark 2: RemoteProjectionBuilder (100 comparisons, 5,000 turns, 1 dirty)

    func testBenchmarkRemoteProjectionIncremental100Comparisons5000Turns() {
        var input = makeProjectionFixture(comparisonCount: 100, turnsPerComparison: 50)
        PerformanceTrace.shared.reset()
        let journal = RemoteChangeJournal(capacity: 5_000)

        let initial = RemoteProjectionBuilder.state(from: input)
        XCTAssertEqual(initial.conversations.count, 100)
        XCTAssertEqual(initial.turns.count, 5_000)
        _ = journal.apply(initial)

        var buildSamples: [Double] = []
        var diffSamples: [Double] = []
        let clock = ContinuousClock()
        for step in 0..<30 {
            let targetIndex = step % input.comparisons.count
            let targetID = input.comparisons[targetIndex].id
            let newMessage = WebPageMessage(
                id: "dirty-\(step)",
                role: "assistant",
                text: "Updated streaming reply step \(step) with benchmark payload content."
            )
            input.webHistories[targetID]?[.claude, default: []].append(newMessage)

            let buildStart = clock.now
            let next = RemoteProjectionBuilder.state(from: input)
            buildSamples.append(milliseconds(buildStart.duration(to: clock.now)))

            let diffStart = clock.now
            let events = journal.apply(next)
            diffSamples.append(milliseconds(diffStart.duration(to: clock.now)))

            XCTAssertEqual(next.turns.count, 5_000 + step + 1)
            XCTAssertFalse(events.isEmpty)
        }

        let buildStats = summarize(label: "projection.build (100cmp/5k turns, 1 dirty)", samples: buildSamples)
        let diffStats = summarize(label: "projection.diff (100cmp/5k turns, 1 dirty)", samples: diffSamples)
        print(buildStats.summaryLine)
        print(diffStats.summaryLine)

        let snap = PerformanceTrace.shared.snapshot()
        XCTAssertTrue(snap.components.contains { $0.component == .projectionBuild && $0.count >= 30 })
        XCTAssertTrue(snap.components.contains { $0.component == .projectionDiff && $0.count >= 30 })
    }

    // MARK: - Benchmark 3: Message.linkPreview (1,000 evaluations)

    func testBenchmarkMessageLinkPreview1000Evaluations() {
        let messages = makeLinkPreviewMessages(count: 1_000)
        let warmupMatches = messages.compactMap(\.linkPreview).count
        XCTAssertEqual(warmupMatches, 500)

        let stats = measureSyncNonThrowing(label: "message.linkPreview (1000 messages)", iterations: 15) {
            var count = 0
            for message in messages where message.linkPreview != nil {
                count += 1
            }
            XCTAssertEqual(count, 500)
        }
        print(stats.summaryLine)
    }

    // MARK: - Benchmark 4: Wants Reload (5 lists + 5 open items @ 50ms simulated RPC)

    func testBenchmarkWantsReload5Lists5OpenItems() async throws {
        let service = makeSimulatedWantService(delay: .milliseconds(50), listCount: 5)
        let openItemIDs = Set((0..<5).map { "itm_\($0)_0" })
        PerformanceTrace.shared.reset()

        var samples: [Double] = []
        let clock = ContinuousClock()
        for _ in 0..<5 {
            let start = clock.now
            let result = try await WantReload.load(
                service: service,
                removedLists: [],
                openItemIDs: openItemIDs
            )
            samples.append(milliseconds(start.duration(to: clock.now)))
            XCTAssertEqual(result.lists.map(\.id), (0..<5).map { "lst_\($0)" })
            XCTAssertEqual(result.comments.count, 5)
            XCTAssertEqual(result.suggestions.count, 5)
            XCTAssertEqual(result.entries.count, 5)
        }

        let stats = summarize(label: "wants.reload (5 lists + 5 items @ 50ms)", samples: samples)
        print(stats.summaryLine)
        let snap = PerformanceTrace.shared.snapshot()
        XCTAssertTrue(snap.components.contains { $0.component == .wantsReload && $0.count >= 5 })
    }

    // MARK: - Benchmark 5: DesktopAppConversation.call (cua.call subprocess spawn overhead)

    func testMeasureDesktopAppCallSubprocessOverhead() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("msgblast-cua-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let executable = directory.appendingPathComponent("echo-driver")
        try "#!/bin/sh\nprintf '{\"ok\":true}\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let conversation = DesktopAppConversation(executable: executable)
        PerformanceTrace.shared.reset()

        var samples: [Double] = []
        let clock = ContinuousClock()
        for _ in 0..<10 {
            let start = clock.now
            let response = try await conversation.call("ping", [:], as: DriverEchoResponse.self)
            samples.append(milliseconds(start.duration(to: clock.now)))
            XCTAssertTrue(response.ok)
        }

        let stats = summarize(label: "cua.call (subprocess spawn overhead)", samples: samples)
        print(stats.summaryLine)
        let snap = PerformanceTrace.shared.snapshot()
        XCTAssertTrue(snap.components.contains { $0.component == .cuaCall && $0.count == 10 })
    }

    // MARK: - Timing Helpers

    private func measureSync(label: String, iterations: Int, _ body: () throws -> Void) throws -> BenchmarkStats {
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        let clock = ContinuousClock()
        for _ in 0..<iterations {
            let start = clock.now
            try body()
            samples.append(milliseconds(start.duration(to: clock.now)))
        }
        return summarize(label: label, samples: samples)
    }

    private func measureSyncNonThrowing(label: String, iterations: Int, _ body: () -> Void) -> BenchmarkStats {
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        let clock = ContinuousClock()
        for _ in 0..<iterations {
            let start = clock.now
            body()
            samples.append(milliseconds(start.duration(to: clock.now)))
        }
        return summarize(label: label, samples: samples)
    }

    private func summarize(label: String, samples: [Double]) -> BenchmarkStats {
        let sorted = samples.sorted()
        let mean = sorted.reduce(0, +) / Double(max(1, sorted.count))
        return BenchmarkStats(
            label: label,
            iterations: sorted.count,
            p50Ms: percentile(0.50, sorted: sorted),
            p95Ms: percentile(0.95, sorted: sorted),
            maxMs: sorted.last ?? 0,
            meanMs: mean
        )
    }

    private func percentile(_ quantile: Double, sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let index = min(max(Int(ceil(quantile * Double(sorted.count))) - 1, 0), sorted.count - 1)
        return sorted[index]
    }

    private func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1000.0 + Double(components.attoseconds) / 1e15
    }

    // MARK: - Synthetic Fixture Builders

    private func makeSyntheticChatDatabase(messageCount: Int) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("msgblast-sqlite-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let dbURL = directory.appendingPathComponent("chat.db")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        try execSQL(db, """
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, service_name TEXT, display_name TEXT);
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
        CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
        CREATE TABLE message (
            ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, date INTEGER, is_from_me INTEGER,
            thread_originator_guid TEXT, associated_message_type INTEGER, associated_message_guid TEXT,
            associated_message_emoji TEXT, handle_id INTEGER, error INTEGER, is_delivered INTEGER,
            balloon_bundle_id TEXT, payload_data BLOB
        );
        CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
        CREATE TABLE attachment (
            ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, transfer_name TEXT,
            mime_type TEXT, total_bytes INTEGER, uti TEXT
        );
        CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
        CREATE INDEX idx_cmj_chat_msg ON chat_message_join(chat_id, message_id);
        CREATE INDEX idx_cmj_msg ON chat_message_join(message_id);
        CREATE INDEX idx_maj_msg ON message_attachment_join(message_id);
        """)

        try execSQL(db, "BEGIN TRANSACTION;")
        try populateChatsAndHandles(db)
        try populateMessages(db, count: messageCount)
        try execSQL(db, "COMMIT;")
        return dbURL
    }

    private func populateChatsAndHandles(_ db: OpaquePointer?) throws {
        for idx in 0..<10 {
            let rowID = idx + 1
            let phone = "+1555000\(1000 + idx)"
            try execSQL(db, "INSERT INTO handle VALUES (\(rowID), '\(phone)', 'iMessage');")
            try execSQL(db, "INSERT INTO chat VALUES (\(rowID), 'iMessage;-;\(phone)', 'iMessage', 'Agent \(idx)');")
            try execSQL(db, "INSERT INTO chat_handle_join VALUES (\(rowID), \(rowID));")
        }
        // Group chat (6 handles) and a Business chat so chats() exercises filtering & joins.
        try execSQL(db, "INSERT INTO chat VALUES (11, 'iMessage;+;group1', 'iMessage', 'Group Chat');")
        for handleID in 1...6 {
            try execSQL(db, "INSERT INTO chat_handle_join VALUES (11, \(handleID));")
        }
        let bizID = "urn:biz:11111111-2222-3333-4444-555555555555"
        try execSQL(db, "INSERT INTO handle VALUES (12, '\(bizID)', 'iMessage');")
        try execSQL(db, "INSERT INTO chat VALUES (12, 'iMessage;-;\(bizID)', 'iMessage', 'Business Agent');")
        try execSQL(db, "INSERT INTO chat_handle_join VALUES (12, 12);")
    }

    private func populateMessages(_ db: OpaquePointer?, count: Int) throws {
        let baseDate: Int64 = 780_000_000_000_000_000
        var nextAttachmentID: Int64 = 1
        var lines: [String] = []
        lines.reserveCapacity(count + 500)

        for idx in 1...count {
            let date = baseDate + Int64(idx) * 1_000_000_000
            let isReaction = idx > 20 && idx % 20 == 0
            if isReaction {
                let targetIdx = idx - 1
                let reactionType = (idx % 40 == 0) ? 2001 : 2000
                lines.append("INSERT INTO message VALUES (\(idx), 'msg-\(idx)', 'Reacted', \(date), 0, NULL, \(reactionType), 'p:0/msg-\(targetIdx)', NULL, 1, 0, 1, NULL, NULL);")
            } else {
                let outgoing = idx % 2 == 0 ? 1 : 0
                let delivered = outgoing == 1 ? 1 : 0
                let body = idx % 50 == 0 ? "Attachment \u{FFFC} report \(idx)" : "Synthetic message body \(idx) with enough text to represent a real reply."
                lines.append("INSERT INTO message VALUES (\(idx), 'msg-\(idx)', '\(body)', \(date), \(outgoing), NULL, 0, NULL, NULL, 1, 0, \(delivered), NULL, NULL);")
                if idx % 50 == 0 {
                    lines.append("INSERT INTO attachment VALUES (\(nextAttachmentID), 'att-\(nextAttachmentID)', '/tmp/report-\(idx).pdf', 'report-\(idx).pdf', 'application/pdf', 4096, 'com.adobe.pdf');")
                    lines.append("INSERT INTO message_attachment_join VALUES (\(idx), \(nextAttachmentID));")
                    nextAttachmentID += 1
                }
            }
            lines.append("INSERT INTO chat_message_join VALUES (1, \(idx));")
        }
        try appendAuxiliaryChatMessages(db, startRow: count + 1, baseDate: baseDate, lines: &lines)
        try execSQL(db, lines.joined(separator: "\n"))
    }

    private func appendAuxiliaryChatMessages(_ db: OpaquePointer?, startRow: Int, baseDate: Int64, lines: inout [String]) throws {
        var row = startRow
        for chatID in 2...10 {
            let date = baseDate + Int64(row) * 1_000_000_000
            lines.append("INSERT INTO message VALUES (\(row), 'aux-\(row)', 'Hello chat \(chatID)', \(date), 0, NULL, 0, NULL, NULL, \(chatID), 0, 1, NULL, NULL);")
            lines.append("INSERT INTO chat_message_join VALUES (\(chatID), \(row));")
            row += 1
        }
        for step in 0..<200 {
            let date = baseDate + Int64(row) * 1_000_000_000
            lines.append("INSERT INTO message VALUES (\(row), 'grp-\(step)', 'Group msg \(step)', \(date), 0, NULL, 0, NULL, NULL, 1, 0, 1, NULL, NULL);")
            lines.append("INSERT INTO chat_message_join VALUES (11, \(row));")
            row += 1
        }
        let bizDate = baseDate + Int64(row) * 1_000_000_000
        lines.append("INSERT INTO message VALUES (\(row), 'biz-1', 'Welcome', \(bizDate), 0, NULL, 0, NULL, NULL, 12, 0, 1, 'com.apple.icloud.apps.messages.business.extension', NULL);")
        lines.append("INSERT INTO chat_message_join VALUES (12, \(row));")
    }

    private func execSQL(_ db: OpaquePointer?, _ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        if status != SQLITE_OK {
            let detail = errorMessage.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errorMessage)
            throw NSError(domain: "PerformanceBenchmarkTests", code: Int(status), userInfo: [NSLocalizedDescriptionKey: detail])
        }
    }

    private func makeProjectionFixture(comparisonCount: Int, turnsPerComparison: Int) -> RemoteProjectionInput {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let memberAgentID = UUID()
        let chat = Chat(id: "iMessage;-;+15559990001", handle: "+15559990001", lastActivity: 1_000)
        let messageReplyCount = max(0, (turnsPerComparison - 1) / 2)
        let webTurnCount = max(0, turnsPerComparison - 1 - messageReplyCount)

        var comparisons: [Comparison] = []
        var transcripts: [UUID: [UUID: [Message]]] = [:]
        var webHistories: [UUID: [WebAgentID: [WebPageMessage]]] = [:]
        var webAttempts: [UUID: [WebAgentID: [WebSendAttempt]]] = [:]
        var canEnd: [UUID: Bool] = [:]

        for idx in 0..<comparisonCount {
            let entry = makeComparisonEntry(
                index: idx,
                baseDate: baseDate,
                memberAgentID: memberAgentID,
                chat: chat,
                messageReplyCount: messageReplyCount,
                webTurnCount: webTurnCount
            )
            comparisons.append(entry.comparison)
            transcripts[entry.comparison.id] = [memberAgentID: entry.messages]
            webHistories[entry.comparison.id] = [.claude: entry.webMessages]
            webAttempts[entry.comparison.id] = [.claude: [entry.attempt]]
            canEnd[entry.comparison.id] = true
        }

        let capabilities = AgentCapabilities(sharedSend: true, privateSend: true, attachments: false, namedCopies: false, endConversation: true, sharesOneConversation: false)
        let availability = [
            AgentAvailability(agentID: RemoteAgentIDs.messages(memberAgentID), product: .messages, form: .messages, displayName: "Messages Agent", visibleInGrid: true, selectedForSharedSend: true, capabilities: capabilities, readiness: .ready, reasons: [], observedAt: baseDate, source: .live),
            AgentAvailability(agentID: WebAgentID.claude.id, product: .claude, form: .website, displayName: "Claude", visibleInGrid: true, selectedForSharedSend: true, capabilities: capabilities, readiness: .ready, reasons: [], observedAt: baseDate, source: .live),
        ]
        let status = MacStatus(
            macName: "Benchmark Mac", variant: .demo, locked: false, awake: true,
            databaseAvailable: true, databaseStatus: "ok", messagesBusy: false, broadcastBusy: false,
            sendingAgentIDs: [], keepAwakeEnabled: false, keepAwakeHeld: false,
            messagesSendsAllowed: false, observedAt: baseDate
        )
        return RemoteProjectionInput(
            macStatus: status,
            gridAgentIDs: availability.map(\.agentID),
            agents: availability,
            comparisons: comparisons,
            messagesTranscripts: transcripts,
            webHistories: webHistories,
            webAttempts: webAttempts,
            canEnd: canEnd
        )
    }

    private func makeComparisonEntry(
        index idx: Int,
        baseDate: Date,
        memberAgentID: UUID,
        chat: Chat,
        messageReplyCount: Int,
        webTurnCount: Int
    ) -> (comparison: Comparison, messages: [Message], webMessages: [WebPageMessage], attempt: WebSendAttempt) {
        let created = baseDate.addingTimeInterval(Double(idx * 60))
        var member = Member(agentID: memberAgentID, name: "Messages Agent", chat: chat)
        member.submission = .submitted
        member.attemptedAt = created
        var comparison = Comparison(prompt: "Benchmark prompt #\(idx): compare options cleanly.", members: [member])
        comparison.created = created
        comparison.setWebAgents([.claude])

        let messages = (0..<messageReplyCount).map { turnIdx in
            Message(
                id: Int64(idx * 100 + turnIdx + 1),
                guid: "m-\(idx)-\(turnIdx)",
                chatID: chat.id,
                text: "Messages reply \(idx).\(turnIdx) with steady text for hashing and projection.",
                outgoing: false,
                date: created.addingTimeInterval(Double(turnIdx + 1))
            )
        }
        let webMessages = (0..<webTurnCount).map { turnIdx in
            WebPageMessage(
                id: "w-\(idx)-\(turnIdx)",
                role: turnIdx.isMultiple(of: 2) ? "user" : "assistant",
                text: "Claude web transcript turn \(idx).\(turnIdx) carrying benchmark markdown text."
            )
        }
        var attempt = WebSendAttempt(text: comparison.prompt, status: .observed)
        attempt.comparisonID = comparison.id
        attempt.created = created
        return (comparison, messages, webMessages, attempt)
    }

    private func makeLinkPreviewMessages(count: Int) -> [Message] {
        (0..<count).map { idx in
            let text: String
            switch idx % 4 {
            case 0:
                text = "Take a look at https://example.com/items/\(idx)?ref=bench for full pricing details."
            case 1:
                text = "Plain status update number \(idx) without any links or punctuation shortcuts"
            case 2:
                text = "Reach us at mailto:support@example.com or check http://docs.example.org/guide/\(idx)"
            default:
                text = "Only an email address contact\(idx)@example.com and no web address here."
            }
            return Message(id: Int64(idx + 1), guid: "lp-\(idx)", chatID: "chat-1", text: text, outgoing: false)
        }
    }

    private func makeSimulatedWantService(delay: Duration, listCount: Int) -> FakeWantService {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let actor = WantActor.user(handle: "alice")
        var listIDs: [String] = []
        var listsByID: [String: WantList] = [:]
        var commentsByListID: [String: [WantComment]] = [:]
        var suggestionsByListID: [String: [WantEntry]] = [:]
        var entriesByItemID: [String: [WantEntry]] = [:]

        for idx in 0..<listCount {
            let listID = "lst_\(idx)"
            let itemID = "itm_\(idx)_0"
            listIDs.append(listID)
            let fixture = makeWantFixtureRow(index: idx, listID: listID, itemID: itemID, actor: actor, now: now)
            listsByID[listID] = fixture.list
            commentsByListID[listID] = [fixture.comment]
            suggestionsByListID[listID] = [fixture.entry]
            entriesByItemID[itemID] = [fixture.entry]
        }

        return FakeWantService(
            delay: delay,
            listIDs: listIDs,
            listsByID: listsByID,
            commentsByListID: commentsByListID,
            suggestionsByListID: suggestionsByListID,
            entriesByItemID: entriesByItemID
        )
    }

    private func makeWantFixtureRow(
        index idx: Int,
        listID: String,
        itemID: String,
        actor: WantActor,
        now: Date
    ) -> (list: WantList, comment: WantComment, entry: WantEntry) {
        let item = WantItem(
            id: itemID,
            text: "Benchmark want item \(idx)",
            url: "https://wantmcp.com/l/\(listID)#\(itemID)",
            entryCounts: .init(listed: 1, suggested: 1),
            commentCount: 1
        )
        let list = WantList(
            id: listID,
            url: "https://wantmcp.com/l/\(listID)",
            title: "List \(idx)",
            ownerHandle: "alice",
            itemCount: 1,
            items: [item]
        )
        let comment = WantComment(
            id: "cmt_\(idx)",
            listId: listID,
            targetType: "item",
            targetId: itemID,
            url: "https://wantmcp.com/l/\(listID)#cmt_\(idx)",
            author: actor,
            body: "Comment \(idx)",
            createdAt: now
        )
        let entry = WantEntry(
            id: "ent_\(idx)",
            itemId: itemID,
            listId: listID,
            url: "https://wantmcp.com/l/\(listID)#ent_\(idx)",
            status: "listed",
            author: actor,
            title: "Offer \(idx)",
            productUrl: "https://example.com/p/\(idx)",
            imageUrl: nil,
            retailer: "Shop",
            currentPrice: nil,
            createdAt: now
        )
        return (list, comment, entry)
    }
}
