import Foundation
import TCUProtocol
import SQLite3

/// Read-only access to `~/Library/Messages/chat.db`. Opened in place through a `?mode=ro` URI
/// (no copy), with a busy timeout and a progress-handler deadline so a locked or huge database cannot hang a request.
final class ChatDB {
    enum Value { case int(Int64), text(String), null }

    struct Row {
        let stmt: OpaquePointer
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
        func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
        func blob(_ i: Int32) -> Data? {
            guard let p = sqlite3_column_blob(stmt, i) else { return nil }
            return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, i)))
        }
    }

    private final class Deadline { let at: Date; init(_ at: Date) { self.at = at } }

    static var defaultPath: String { NSHomeDirectory() + "/Library/Messages/chat.db" }

    private var db: OpaquePointer?
    private let deadline: Deadline

    init(path: String, deadline: Date) throws {
        guard FileManager.default.fileExists(atPath: path) else {
            throw MessagesError.invalid("Messages has no chat database on this Mac.")
        }
        self.deadline = Deadline(deadline)
        var uri = URLComponents()
        uri.scheme = "file"
        uri.path = path
        uri.queryItems = [URLQueryItem(name: "mode", value: "ro")]
        let rc = sqlite3_open_v2(uri.string ?? path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK else {
            let error = Self.map(rc, db)
            sqlite3_close(db)
            db = nil
            throw error
        }
        let ms = max(1, min(5_000, Int32(deadline.timeIntervalSinceNow * 1000)))
        sqlite3_busy_timeout(db, ms)
        sqlite3_progress_handler(db, 2_000, { ctx in
            Unmanaged<Deadline>.fromOpaque(ctx!).takeUnretainedValue().at < Date() ? 1 : 0
        }, Unmanaged.passUnretained(self.deadline).toOpaque())
        sqlite3_create_function_v2(db, "tcu_contains", 3, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { ctx, _, argv in
            let text = sqlite3_value_text(argv![0]).map { String(cString: $0) }
            let blob: Data? = sqlite3_value_blob(argv![1]).map { Data(bytes: $0, count: Int(sqlite3_value_bytes(argv![1]))) }
            let needle = sqlite3_value_text(argv![2]).map { String(cString: $0) } ?? ""
            let body = ChatDB.body(text: text, attributedBody: blob) ?? ""
            sqlite3_result_int(ctx, body.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil ? 1 : 0)
        }, nil, nil, nil)
    }

    deinit { sqlite3_close(db) }

    /// TCC blocks chat.db with SQLITE_AUTH ("authorization denied") from Apple's SQLite, or EPERM on open.
    private static func map(_ rc: Int32, _ db: OpaquePointer?) -> ServiceError {
        let primary = rc & 0xff
        if primary == SQLITE_AUTH || primary == SQLITE_PERM { return MessagesError.denied }
        if primary == SQLITE_CANTOPEN, [EPERM, EACCES].contains(sqlite3_system_errno(db)) { return MessagesError.denied }
        if [SQLITE_BUSY, SQLITE_LOCKED, SQLITE_INTERRUPT].contains(primary) { return MessagesError.timedOut }
        let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "error \(rc)"
        return MessagesError.invalid("Could not read Messages: \(message)")
    }

    func rows(_ sql: String, _ args: [Value] = [], _ each: (Row) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Self.map(sqlite3_errcode(db), db)
        }
        defer { sqlite3_finalize(stmt) }
        for (i, arg) in args.enumerated() {
            let index = Int32(i + 1)
            switch arg {
            case .int(let v): sqlite3_bind_int64(stmt, index, v)
            case .text(let v): sqlite3_bind_text(stmt, index, v, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .null: sqlite3_bind_null(stmt, index)
            }
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { try each(Row(stmt: stmt)); continue }
            if rc == SQLITE_DONE { return }
            throw Self.map(rc, db)
        }
    }

    // MARK: - chat.db conventions

    /// `message.date` is nanoseconds since 2001 on every macOS tcu supports; very old rows used seconds.
    static func date(_ raw: Int64) -> Date {
        Date(timeIntervalSinceReferenceDate: raw > 100_000_000_000 ? Double(raw) / 1e9 : Double(raw))
    }
    static func raw(_ date: Date) -> Int64 { Int64((date.timeIntervalSinceReferenceDate * 1e9).rounded()) }

    /// Message text: `text`, or the string inside `attributedBody` (an NSArchiver typedstream of an
    /// NSAttributedString) when `text` is NULL, as it is for most messages since macOS 13.
    static func body(text: String?, attributedBody: Data?) -> String? {
        var s = text
        if s?.isEmpty ?? true, let blob = attributedBody { s = typedStreamString(blob) }
        let cleaned = (s ?? "").replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// After the `NSString` class name come `01 94 84 01 2B`, then the UTF-8 length (one byte below 0x80,
    /// `81` + UInt16 LE, or `82` + UInt32 LE), then the bytes. Verified against NSArchiver output.
    static func typedStreamString(_ data: Data) -> String? {
        let b = [UInt8](data)
        guard let r = data.range(of: Data("NSString".utf8)) else { return nil }
        var i = r.upperBound - data.startIndex + 5
        guard i < b.count, b[i - 1] == 0x2B else { return nil }
        var length = 0
        switch b[i] {
        case 0x81 where i + 2 < b.count:
            length = Int(b[i + 1]) | Int(b[i + 2]) << 8; i += 3
        case 0x82 where i + 4 < b.count:
            length = Int(b[i + 1]) | Int(b[i + 2]) << 8 | Int(b[i + 3]) << 16 | Int(b[i + 4]) << 24; i += 5
        case let n where n < 0x80:
            length = Int(n); i += 1
        default:
            return nil
        }
        guard length >= 0, i + length <= b.count else { return nil }
        return String(bytes: b[i ..< i + length], encoding: .utf8)
    }

    struct ChatInfo {
        var rowid: Int64
        var guid: String
        var rawName: String?
        var identifier: String
        var service: String
        var isGroup: Bool
        var last: Date?
        var unread: Int
        var handles: [(id: String, service: String?)] = []
    }

    /// Every chat with its last message date, unread count and participants. Chat counts are small (hundreds), so
    /// filtering happens in Swift. Full scan per request; add a cache keyed on the WAL mtime if it shows up.
    func chats() throws -> [ChatInfo] {
        var byID: [Int64: ChatInfo] = [:]
        var order: [Int64] = []
        try rows("""
            SELECT c.ROWID, c.guid, c.display_name, c.chat_identifier, c.service_name, c.style,
                   MAX(m.date),
                   SUM(CASE WHEN m.is_from_me = 0 AND m.is_read = 0 THEN 1 ELSE 0 END)
            FROM chat c
            LEFT JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
            LEFT JOIN message m ON m.ROWID = cmj.message_id AND m.associated_message_type = 0 AND m.item_type = 0
            GROUP BY c.ROWID
            """) { r in
            let id = r.int(0)
            byID[id] = ChatInfo(rowid: id, guid: r.text(1) ?? "", rawName: r.text(2), identifier: r.text(3) ?? "",
                                service: Self.service(r.text(4)), isGroup: r.int(5) == 43,
                                last: r.isNull(6) ? nil : Self.date(r.int(6)), unread: Int(r.int(7)))
            order.append(id)
        }
        try rows("""
            SELECT chj.chat_id, h.id, h.service FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id
            ORDER BY chj.chat_id, h.ROWID
            """) { r in
            byID[r.int(0)]?.handles.append((r.text(1) ?? "", r.text(2).map(Self.service)))
        }
        return order.compactMap { byID[$0] }
    }

    /// chat.db `service_name` → protocol service string (iMessage|sms|rcs|iMessageLite|satelliteSMS|raw).
    static func service(_ raw: String?) -> String {
        guard let raw else { return "iMessage" }
        switch raw.lowercased() {
        case "imessage": return "iMessage"
        case "sms": return "sms"
        case "rcs": return "rcs"
        case "imessagelite": return "iMessageLite"
        case "satellitesms": return "satelliteSMS"
        default: return raw
        }
    }
}
