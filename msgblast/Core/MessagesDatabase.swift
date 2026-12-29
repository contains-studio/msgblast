import Foundation
import SQLite3

public final class MessagesDatabase: @unchecked Sendable {
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let businessBundleID = "com.apple.icloud.apps.messages.business.extension"

    private let db: OpaquePointer
    private let columns: Set<String>
    private let hasAttachmentJoin: Bool
    private let hasAttachmentFilename: Bool
    private let hasBusinessPayloads: Bool
    private let chatsSQL: String
    private let messagesSQL: String
    private let attachmentsSQL: String

    private struct ReactionRow {
        let rowID: Int64
        let type: Int
        let target: String
        let emoji: String?
        let outgoing: Bool
        let sender: Int64
        let date: Date
    }

    public init(path: String) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw AppFailure.blocked("Messages history is unavailable. Enable Full Disk Access for msgblast in System Settings, quit and reopen the app, then refresh. The database is only opened read-only.")
        }
        sqlite3_busy_timeout(handle, 1500)
        do {
            let chatCols = try Self.tableColumns(in: handle, table: "chat")
            let msgCols = try Self.tableColumns(in: handle, table: "message")
            let attCols = try Self.tableColumns(in: handle, table: "attachment")
            let joinCols = try Self.tableColumns(in: handle, table: "message_attachment_join")
            let required: Set<String> = ["guid", "text", "date", "is_from_me"]
            guard required.isSubset(of: msgCols) else {
                throw AppFailure.blocked("This Messages database layout is unsupported. No messages were sent or changed.")
            }
            try Self.verifySchema(in: handle)
            self.db = handle
            self.columns = msgCols
            self.hasAttachmentJoin = joinCols.isSuperset(of: ["message_id", "attachment_id"])
            self.hasAttachmentFilename = attCols.contains("filename")
            self.hasBusinessPayloads = msgCols.contains("payload_data") && msgCols.contains("balloon_bundle_id")
            self.chatsSQL = Self.buildChatsSQL(chatColumns: chatCols, messageColumns: msgCols)
            self.messagesSQL = Self.buildMessagesSQL(columns: msgCols, hasBusinessPayloads: self.hasBusinessPayloads)
            self.attachmentsSQL = Self.buildAttachmentsSQL(attachmentColumns: attCols)
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    public func chats() throws -> [Chat] {
        let span = PerformanceTrace.shared.begin(.sqliteChats)
        var itemCount: Int?
        defer { PerformanceTrace.shared.end(span, itemCount: itemCount, succeeded: itemCount != nil) }
        let statement = try prepare(chatsSQL)
        defer { sqlite3_finalize(statement) }
        var chats: [Chat] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw AppFailure.blocked("Messages history is busy or unavailable. Refresh to try again.") }
            guard let guid = Self.columnString(statement, 0), let handle = Self.columnString(statement, 1) else { continue }
            chats.append(Chat(
                id: guid,
                handle: handle,
                lastActivity: sqlite3_column_int64(statement, 3),
                participantCount: Int(sqlite3_column_int(statement, 2)),
                service: Self.columnString(statement, 4) ?? "",
                displayName: Self.columnString(statement, 5),
                businessConversation: sqlite3_column_int(statement, 6) == 1 ? true : nil
            ))
        }
        itemCount = chats.count
        return chats
    }

    public func messages(chatID: String, after: Int64 = 0) throws -> [Message] {
        try PerformanceTrace.shared.measure(.sqliteMessages, itemCount: \.count) {
            try loadMessages(chatID: chatID, after: after)
        }
    }

    private func loadMessages(chatID: String, after: Int64) throws -> [Message] {
        let chatRowIDs = try chatRowIDs(forGUID: chatID)
        guard !chatRowIDs.isEmpty else { return [] }
        let files = try attachments(chatID: chatID, chatRowIDs: chatRowIDs, after: after)
        let statement = try prepare(messagesSQL)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, chatID, -1, Self.sqliteTransient)
        sqlite3_bind_int64(statement, 2, after)

        var messages: [Message] = []
        var reactions: [ReactionRow] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw AppFailure.blocked("Messages history is busy or unavailable. Refresh to try again.") }
            let reactionType = Int(sqlite3_column_int(statement, 6))
            if reactionType >= 2000 && reactionType <= 3999 {
                if let row = decodeReactionRow(statement, type: reactionType) { reactions.append(row) }
                continue
            }
            if let message = decodeMessageRow(statement, chatID: chatID, files: files) {
                messages.append(message)
            }
        }
        if !reactions.isEmpty { applyReactions(reactions, to: &messages) }
        return messages
    }

    private func chatRowIDs(forGUID guid: String) throws -> [Int64] {
        let statement = try prepare("SELECT ROWID FROM chat WHERE guid=?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, guid, -1, Self.sqliteTransient)
        var ids: [Int64] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return ids }
            guard code == SQLITE_ROW else { throw AppFailure.blocked("Messages history is busy or unavailable. Refresh to try again.") }
            ids.append(sqlite3_column_int64(statement, 0))
        }
    }

    private func decodeMessageRow(
        _ stmt: OpaquePointer,
        chatID: String,
        files: [Int64: [MessageAttachment]]
    ) -> Message? {
        guard sqlite3_column_type(stmt, 0) != SQLITE_NULL, let guid = Self.columnString(stmt, 1) else { return nil }
        let id = sqlite3_column_int64(stmt, 0)
        let reply = Self.columnNonEmptyString(stmt, 5)
        let attachments = files.isEmpty ? [] : (files[id] ?? [])
        let payload = hasBusinessPayloads ? Self.decodeBusinessPayload(stmt) : nil
        let text = Self.resolveMessageText(stmt: stmt, attachments: attachments, payload: payload)
        let outgoing = sqlite3_column_int(stmt, 4) == 1
        let delivery = Self.resolveDelivery(stmt, outgoing: outgoing)
        let date = Self.messageDate(sqlite3_column_type(stmt, 3) == SQLITE_NULL ? 0 : sqlite3_column_double(stmt, 3))
        return Message(id: id, guid: guid, chatID: chatID, text: text, outgoing: outgoing, replyTo: reply,
                       date: date, attachments: attachments, delivery: delivery, businessPayload: payload)
    }

    private static func decodeBusinessPayload(_ stmt: OpaquePointer) -> BusinessMessagePayload? {
        guard sqlite3_column_type(stmt, 13) != SQLITE_NULL,
              let bundle = columnString(stmt, 12),
              bundle == businessBundleID || bundle.hasSuffix(":" + businessBundleID) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, 13))
        let fallback = BusinessMessagePayload(kind: .unsupported, title: "Interactive business message", options: [], sourceFingerprint: Data())
        guard count > 0, count <= 1_048_576, let bytes = sqlite3_column_blob(stmt, 13) else { return fallback }
        return BusinessMessagePayload.decode(Data(bytes: bytes, count: count), bundleID: bundle) ?? fallback
    }

    private static func resolveMessageText(stmt: OpaquePointer, attachments: [MessageAttachment], payload: BusinessMessagePayload?) -> String {
        guard let ptr = sqlite3_column_text(stmt, 2) else {
            if let payload { return payload.title }
            return attachments.isEmpty ? "[Message body unavailable · view in Messages]" : ""
        }
        let len = Int(sqlite3_column_bytes(stmt, 2))
        let raw = String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
        let body = (len >= 3 && memchr(ptr, 0xEF, len) != nil) ? raw.replacingOccurrences(of: "\u{FFFC}", with: "") : raw
        if let payload, body.isEmpty { return payload.title }
        return body
    }

    private static func resolveDelivery(_ stmt: OpaquePointer, outgoing: Bool) -> MessageDelivery {
        guard outgoing else { return .unknown }
        if sqlite3_column_type(stmt, 10) != SQLITE_NULL && sqlite3_column_int64(stmt, 10) != 0 { return .failed }
        if sqlite3_column_type(stmt, 11) != SQLITE_NULL && sqlite3_column_int64(stmt, 11) == 1 { return .delivered }
        return .unknown
    }

    private func decodeReactionRow(_ stmt: OpaquePointer, type: Int) -> ReactionRow? {
        guard (type >= 2000 && type <= 2006) || (type >= 3000 && type <= 3006),
              let target = Self.columnString(stmt, 7) else { return nil }
        let date = Self.messageDate(sqlite3_column_type(stmt, 3) == SQLITE_NULL ? 0 : sqlite3_column_double(stmt, 3))
        return ReactionRow(
            rowID: sqlite3_column_int64(stmt, 0), type: type, target: target, emoji: Self.columnString(stmt, 8),
            outgoing: sqlite3_column_int(stmt, 4) == 1, sender: sqlite3_column_int64(stmt, 9), date: date
        )
    }

    private func applyReactions(_ reactions: [ReactionRow], to messages: inout [Message]) {
        var indices: [String: Int] = [:]
        indices.reserveCapacity(messages.count)
        for (offset, message) in messages.enumerated() where indices[message.guid] == nil {
            indices[message.guid] = offset
        }
        let standard = ["❤️", "👍", "👎", "😂", "‼️", "❓"]
        // Sync may insert an older event later. Fold reactions in event order, not insertion order.
        let ordered = reactions.sorted { $0.date == $1.date ? $0.rowID < $1.rowID : $0.date < $1.date }
        for row in ordered {
            let (part, guid) = Self.parseReactionTarget(row.target)
            guard let index = indices[guid] else { continue }
            let actor = row.outgoing ? "me" : "handle-\(row.sender)"
            let key = "\(actor):\(part)"
            let kind = row.type % 1000
            let symbol = kind < standard.count ? standard[kind] : row.emoji
            if row.type >= 3000 {
                messages[index].reactions.removeAll { $0.id == key && (symbol == nil || $0.emoji == symbol) }
            } else if let symbol, !symbol.isEmpty {
                messages[index].reactions.removeAll { $0.id == key }
                messages[index].reactions.append(MessageReaction(id: key, emoji: symbol, outgoing: row.outgoing))
            }
        }
    }

    private static func parseReactionTarget(_ target: String) -> (part: String, guid: String) {
        if target.hasPrefix("p:"), let slash = target.firstIndex(of: "/") {
            let part = String(target[target.index(target.startIndex, offsetBy: 2)..<slash])
            let guid = String(target[target.index(after: slash)...])
            return (part, guid)
        }
        return ("0", target.hasPrefix("bp:") ? String(target.dropFirst(3)) : target)
    }

    private func attachments(chatID: String, chatRowIDs: [Int64], after: Int64) throws -> [Int64: [MessageAttachment]] {
        guard hasAttachmentJoin, hasAttachmentFilename else { return [:] }
        let statement = try prepare(attachmentsSQL)
        defer { sqlite3_finalize(statement) }
        var result: [Int64: [MessageAttachment]] = [:]
        for chatRowID in chatRowIDs {
            sqlite3_reset(statement)
            sqlite3_bind_int64(statement, 1, chatRowID)
            sqlite3_bind_int64(statement, 2, after)
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw AppFailure.blocked("Messages history is busy or unavailable. Refresh to try again.") }
                guard sqlite3_column_type(statement, 0) != SQLITE_NULL,
                      let path = Self.columnNonEmptyString(statement, 2) else { continue }
                let id = sqlite3_column_int64(statement, 0)
                let name = Self.columnNonEmptyString(statement, 4) ?? URL(fileURLWithPath: path).lastPathComponent
                let byteCount = sqlite3_column_type(statement, 6) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 6)
                guard MessageAttachment.isUserFile(filename: name, path: path, uti: Self.columnString(statement, 7), byteCount: byteCount) else { continue }
                let attachmentID = Self.columnString(statement, 3) ?? String(sqlite3_column_int64(statement, 1))
                result[id, default: []].append(MessageAttachment(id: attachmentID, filename: name, path: path, mimeType: Self.columnString(statement, 5), byteCount: byteCount))
            }
        }
        return result
    }

    public func changeVersion() throws -> Int64 {
        let statement = try prepare("PRAGMA data_version")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw AppFailure.blocked("Messages change tracking is unavailable.")
        }
        return sqlite3_column_int64(statement, 0)
    }

    public var supportsReplyRelationships: Bool { columns.contains("thread_originator_guid") }

    private static func buildChatsSQL(chatColumns: Set<String>, messageColumns: Set<String>) -> String {
        let title = chatColumns.contains("display_name") ? "c.display_name" : "NULL"
        let service = chatColumns.contains("service_name")
            ? "COALESCE(NULLIF(c.service_name,''),hc.handle_service,'')"
            : "COALESCE(hc.handle_service,'')"
        // Positive Business evidence only; names and phone numbers are not identities.
        let business = messageColumns.contains("balloon_bundle_id")
            ? "MAX(CASE WHEN m.balloon_bundle_id='\(businessBundleID)' OR m.balloon_bundle_id LIKE '%:\(businessBundleID)' THEN 1 ELSE 0 END)"
            : "0"
        return """
        SELECT c.guid,
               CASE WHEN COALESCE(hc.participants,0)=1 THEN COALESCE(hc.handle,'') ELSE '' END,
               COALESCE(hc.participants,0),COALESCE(mc.activity,0),\(service),\(title),COALESCE(mc.business,0)
        FROM chat c
        JOIN (
            SELECT cm.chat_id,COALESCE(MAX(m.date),0) AS activity,\(business) AS business
            FROM chat_message_join cm LEFT JOIN message m ON m.ROWID=cm.message_id
            GROUP BY cm.chat_id HAVING COUNT(cm.message_id)>0
        ) mc ON mc.chat_id=c.ROWID
        LEFT JOIN (
            SELECT ch.chat_id,COUNT(DISTINCT ch.handle_id) AS participants,MAX(h.id) AS handle,MAX(h.service) AS handle_service
            FROM chat_handle_join ch LEFT JOIN handle h ON h.ROWID=ch.handle_id
            GROUP BY ch.chat_id
        ) hc ON hc.chat_id=c.ROWID
        WHERE (COALESCE(hc.participants,0)=1 AND \(service)='iMessage') OR COALESCE(mc.business,0)=1
        """
    }

    private static func buildMessagesSQL(columns: Set<String>, hasBusinessPayloads: Bool) -> String {
        let threadColumn = columns.contains("thread_originator_guid") ? "m.thread_originator_guid" : "NULL"
        let type = columns.contains("associated_message_type") ? "COALESCE(m.associated_message_type,0)" : "0"
        let target = columns.contains("associated_message_guid") ? "m.associated_message_guid" : "NULL"
        let emoji = columns.contains("associated_message_emoji") ? "m.associated_message_emoji" : "NULL"
        let sender = columns.contains("handle_id") ? "COALESCE(m.handle_id,0)" : "0"
        let error = columns.contains("error") ? "m.error" : "NULL"
        let delivered = columns.contains("is_delivered") ? "m.is_delivered" : "NULL"
        let bundle = hasBusinessPayloads ? "m.balloon_bundle_id" : "NULL"
        let payload = hasBusinessPayloads ? "m.payload_data" : "NULL"
        return """
        SELECT m.ROWID,m.guid,m.text,m.date,m.is_from_me,\(threadColumn),
               \(type),\(target),\(emoji),\(sender),\(error),\(delivered),\(bundle),\(payload)
        FROM message m JOIN chat_message_join cm ON cm.message_id=m.ROWID JOIN chat c ON c.ROWID=cm.chat_id
        WHERE c.guid=? AND m.ROWID>=? ORDER BY m.ROWID
        """
    }

    private static func buildAttachmentsSQL(attachmentColumns: Set<String>) -> String {
        func col(_ name: String) -> String { attachmentColumns.contains(name) ? "a.\(name)" : "NULL" }
        return """
        SELECT ma.message_id,a.ROWID,a.filename,\(col("guid")),
               \(col("transfer_name")),\(col("mime_type")),\(col("total_bytes")),\(col("uti"))
        FROM chat_message_join cm
        JOIN message_attachment_join ma ON ma.message_id=cm.message_id
        JOIN attachment a ON a.ROWID=ma.attachment_id
        WHERE cm.chat_id=? AND cm.message_id>=? ORDER BY ma.message_id,a.ROWID
        """
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        try Self.prepare(sql, in: db)
    }

    private static func prepare(_ sql: String, in handle: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw AppFailure.blocked("Messages history query failed: \(String(cString: sqlite3_errmsg(handle)))")
        }
        return statement
    }

    private static func tableColumns(in handle: OpaquePointer, table: String) throws -> Set<String> {
        let statement = try prepare("PRAGMA table_info(\(table))", in: handle)
        defer { sqlite3_finalize(statement) }
        var names: Set<String> = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return names }
            guard code == SQLITE_ROW else { throw AppFailure.blocked("Messages history is busy or unavailable. Refresh to try again.") }
            if let name = columnString(statement, 1) { names.insert(name) }
        }
    }

    private static func verifySchema(in handle: OpaquePointer) throws {
        let statement = try prepare("SELECT c.guid,h.id FROM chat c JOIN chat_handle_join ch ON ch.chat_id=c.ROWID JOIN handle h ON h.ROWID=ch.handle_id LIMIT 0", in: handle)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else {
            throw AppFailure.blocked("Messages history is busy or unavailable. Refresh to try again.")
        }
    }

    private static func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let text = sqlite3_column_text(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        return String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self)
    }

    private static func columnNonEmptyString(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let text = sqlite3_column_text(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self)
    }

    private static func messageDate(_ raw: Double) -> Date {
        Date(timeIntervalSinceReferenceDate: raw > 1e12 ? raw / 1e9 : raw)
    }
}
