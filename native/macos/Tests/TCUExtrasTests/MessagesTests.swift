import Foundation
import ImageIO
import TCUProtocol
import SQLite3
import Testing
import UniformTypeIdentifiers
@testable import TCUExtras

// Every test runs against a synthetic chat.db built here: no real messages, contacts or sends are touched.

private let base = Date(timeIntervalSinceReferenceDate: 784_166_400)  // 2025-11-07T00:00:00Z, safely in the past

final class FixtureDB: @unchecked Sendable {
    let dir: URL
    let path: String
    private var db: OpaquePointer?

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-chatdb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("chat.db").path
        sqlite3_open(path, &db)
        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL, style INTEGER,
              chat_identifier TEXT, service_name TEXT, display_name TEXT);
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL, service TEXT NOT NULL);
            CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT, text TEXT, attributedBody BLOB,
              handle_id INTEGER DEFAULT 0, date INTEGER, is_from_me INTEGER DEFAULT 0, is_read INTEGER DEFAULT 1,
              error INTEGER DEFAULT 0, cache_has_attachments INTEGER DEFAULT 0,
              associated_message_type INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0);
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER DEFAULT 0);
            CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT, filename TEXT, mime_type TEXT,
              transfer_name TEXT, total_bytes INTEGER);
            CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
            INSERT INTO handle (id, service) VALUES ('+15550000001','iMessage'), ('bob@example.com','iMessage'),
              ('+15550000003','SMS'), ('+15550000099','iMessage');
            INSERT INTO chat (guid, style, chat_identifier, service_name, display_name) VALUES
              ('iMessage;-;+15550000001', 45, '+15550000001', 'iMessage', ''),
              ('iMessage;+;chat100', 43, 'chat100', 'iMessage', 'Weekend Plans'),
              ('SMS;-;+15550000003', 45, '+15550000003', 'SMS', NULL),
              ('iMessage;-;+15550000099', 45, '+15550000099', 'iMessage', NULL);
            INSERT INTO chat_handle_join VALUES (1,1), (2,1), (2,2), (3,3), (4,4);
            """)
        // Chat 1: 30 messages an hour apart, alternating, the last two unread; one tapback that must be hidden.
        for i in 0 ..< 30 {
            let fromMe = i % 2 == 0
            let unread = !fromMe && i >= 27
            if i == 5 {
                try message(chat: 1, handle: 1, at: hours(Double(i)), fromMe: false, attributed: "archived hello \(i)")
            } else {
                try message(chat: 1, handle: fromMe ? 0 : 1, at: hours(Double(i)), fromMe: fromMe, text: "message \(i)", read: !unread)
            }
        }
        try exec("INSERT INTO message (guid, text, handle_id, date, associated_message_type) VALUES ('tb', 'Loved “message 3”', 1, \(ChatDB.raw(hours(3.5))), 2000); INSERT INTO chat_message_join (chat_id, message_id) VALUES (1, last_insert_rowid());")
        // Chat 2 (group): three messages, one with an image and one with a TIFF.
        try message(chat: 2, handle: 2, at: hours(40), fromMe: false, text: "Who's in?")
        try message(chat: 2, handle: 0, at: hours(41), fromMe: true, text: "Me")
        let png = try image(type: .png, name: "photo.png")
        let tiff = try image(type: .tiff, name: "scan.tiff")
        let m = try message(chat: 2, handle: 1, at: hours(42), fromMe: false, text: "\u{FFFC}")
        try exec("""
            UPDATE message SET cache_has_attachments = 1 WHERE ROWID = \(m);
            INSERT INTO attachment (guid, filename, mime_type, transfer_name, total_bytes) VALUES
              ('att-png', '\(png)', 'image/png', 'photo.png', 100), ('att-tiff', '\(tiff)', 'image/tiff', 'scan.tiff', 100),
              ('att-txt', '\(png)', 'text/plain', 'notes.txt', 3);
            INSERT INTO message_attachment_join VALUES (\(m), 1), (\(m), 2), (\(m), 3);
            """)
        // Chat 3 (SMS) and chat 4 (my own number, for send-to-self).
        try message(chat: 3, handle: 3, at: hours(50), fromMe: false, text: "Lunch tomorrow?")
        try message(chat: 4, handle: 0, at: hours(51), fromMe: true, text: "note to self")
    }

    deinit {
        sqlite3_close(db)
        try? FileManager.default.removeItem(at: dir)
    }

    func hours(_ h: Double) -> Date { base.addingTimeInterval(h * 3600) }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: err.map { String(cString: $0) } ?? "?"])
        }
    }

    @discardableResult
    func message(chat: Int, handle: Int, at date: Date, fromMe: Bool, text: String? = nil, attributed: String? = nil,
                 read: Bool = true) throws -> Int64 {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO message (guid, text, attributedBody, handle_id, date, is_from_me, is_read) VALUES (?,?,?,?,?,?,?)", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, UUID().uuidString, -1, transient)
        if let text { sqlite3_bind_text(stmt, 2, text, -1, transient) } else { sqlite3_bind_null(stmt, 2) }
        if let attributed {
            let blob = NSArchiver.archivedData(withRootObject: NSAttributedString(string: attributed))
            _ = blob.withUnsafeBytes { sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32(blob.count), transient) }
        } else { sqlite3_bind_null(stmt, 3) }
        sqlite3_bind_int64(stmt, 4, Int64(handle))
        sqlite3_bind_int64(stmt, 5, ChatDB.raw(date))
        sqlite3_bind_int(stmt, 6, fromMe ? 1 : 0)
        sqlite3_bind_int(stmt, 7, read ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw NSError(domain: "fixture", code: 2) }
        let id = sqlite3_last_insert_rowid(db)
        try exec("INSERT INTO chat_message_join (chat_id, message_id) VALUES (\(chat), \(id))")
        return id
    }

    func image(type: UTType, name: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        let ctx = CGContext(data: nil, width: 4, height: 3, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 3))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return url.path
    }
}

struct StaticContacts: ContactDirectory {
    var entries = [
        ContactMatch(name: "Alice Example", handles: ["(555) 000-0001"]),
        ContactMatch(name: "Bob Sample", handles: ["Bob@Example.com"]),
        ContactMatch(name: "Me Myself", handles: ["+1 555 000 0099"]),
        ContactMatch(name: "Twin One", handles: ["+15550000201"]),
        ContactMatch(name: "Twin Two", handles: ["+15550000202"]),
    ]
    func name(for handle: String) -> String? {
        entries.first { $0.handles.contains { Handles.key($0) == Handles.key(handle) } }?.name
    }
    func search(_ query: String, limit: Int) throws -> [ContactMatch] {
        Array(entries.filter { $0.name.localizedCaseInsensitiveContains(query) }.prefix(limit))
    }
}

/// Records sends instead of sending; optionally writes the outgoing row Messages would have written.
final class RecordingTransport: MessagesTransport, @unchecked Sendable {
    let fixture: FixtureDB?
    private(set) var sent: [(SendDestination, String?, [URL])] = []
    init(writingTo fixture: FixtureDB?) { self.fixture = fixture }
    func send(to destination: SendDestination, text: String?, files: [URL]) async throws {
        sent.append((destination, text, files))
        guard let fixture, case .chat(let guid) = destination else { return }
        let chat = guid == "iMessage;-;+15550000099" ? 4 : 1
        try fixture.message(chat: chat, handle: 0, at: Date(), fromMe: true, text: text)
    }
}

private func service(_ f: FixtureDB, transport: MessagesTransport? = nil, confirm: TimeInterval = 2) -> MessagesService {
    MessagesService(dbPath: f.path, contacts: StaticContacts(), transport: transport ?? RecordingTransport(writingTo: f),
                    confirmTimeout: confirm)
}

private func code(_ body: () async throws -> Void) async -> ServerErrorCode? {
    do { try await body(); return nil } catch let e as ServiceError { return e.code } catch { return .unknownError }
}

@Test func typedStreamStringsOfEveryLengthEncoding() {
    for s in ["hi", String(repeating: "é", count: 100), String(repeating: "x", count: 70_000)] {
        let blob = NSArchiver.archivedData(withRootObject: NSAttributedString(string: s))
        #expect(ChatDB.typedStreamString(blob) == s)
    }
    #expect(ChatDB.body(text: nil, attributedBody: Data("garbage".utf8)) == nil)
    #expect(ChatDB.body(text: " \u{FFFC} ", attributedBody: nil) == nil)
}

@Test func handleKeysMatchAcrossFormats() {
    #expect(Handles.key("+1 (555) 000-0001") == Handles.key("5550000001"))
    #expect(Handles.key("Bob@Example.com") == "bob@example.com")
    #expect(Handles.literal("+1 555 000 0099") == "+15550000099")
    #expect(Handles.literal("Alice") == nil)
}

@Test func findChatsByParticipantName() async throws {
    let f = try FixtureDB()
    let s = service(f)
    var r = ComputerUseIPCMessagesFindChatsRequest(participants: ["alice"], exactParticipants: false, unreadOnly: false, limit: 10)
    var page = try await s.findChats(r, deadline: nil)
    #expect(page.chats.map(\.guid) == ["iMessage;+;chat100", "iMessage;-;+15550000001"])  // most recent first
    #expect(page.chats[1].displayName == "Alice Example")
    #expect(page.chats[0].displayName == "Weekend Plans")
    #expect(page.participants.first { $0.handle == "+15550000001" }?.name == "Alice Example")
    #expect(page.chats[1].unreadCount == 2)

    r.exactParticipants = true
    page = try await s.findChats(r, deadline: nil)
    #expect(page.chats.map(\.guid) == ["iMessage;-;+15550000001"])

    r = ComputerUseIPCMessagesFindChatsRequest(participants: [], exactParticipants: false, name: "weekend", unreadOnly: false, limit: 10)
    #expect(try await s.findChats(r, deadline: nil).chats.map(\.guid) == ["iMessage;+;chat100"])

    r = ComputerUseIPCMessagesFindChatsRequest(participants: [], exactParticipants: false, unreadOnly: false, limit: 2)
    page = try await s.findChats(r, deadline: nil)
    #expect(page.chats.count == 2 && page.hasMore)

    r = ComputerUseIPCMessagesFindChatsRequest(participants: [], exactParticipants: false, unreadOnly: true, limit: 10)
    #expect(try await s.findChats(r, deadline: nil).chats.map(\.guid) == ["iMessage;-;+15550000001"])

    let search = try await s.searchChats(ComputerUseIPCMessagesSearchChatsRequest(query: "bob", limit: 5), deadline: nil)
    #expect(search.chats == [MessagesChatMetadata(guid: "iMessage;+;chat100", displayName: "Weekend Plans")])
}

@Test func readLastTwentyThenPageWithCursor() async throws {
    let f = try FixtureDB()
    let s = service(f)
    let first = try await s.readMessages(ComputerUseIPCMessagesReadMessagesRequest(
        chatGUID: "iMessage;-;+15550000001", unreadOnly: false, limit: 20), deadline: nil)
    #expect(first.messages.count == 20)
    #expect(first.messages.last?.body == "message 29")          // newest last
    #expect(first.messages.first?.body == "message 10")
    #expect(first.messages.allSatisfy { $0.chat == "c1" })
    #expect(first.chats == [MessagesChatReference(localRef: "c1", guid: "iMessage;-;+15550000001", displayName: "Alice Example")])
    #expect(first.senders.map(\.handle) == ["+15550000001"])
    #expect(first.messages.last?.sender == "p1" && first.messages[first.messages.count - 2].sender == "me")
    #expect(first.messages.filter { $0.isUnread == true }.count == 2)
    let cursor = try #require(first.nextCursor)

    let second = try await s.readMessages(ComputerUseIPCMessagesReadMessagesRequest(
        chatGUID: "iMessage;-;+15550000001", unreadOnly: false, limit: 20, cursor: cursor), deadline: nil)
    #expect(second.messages.count == 10)
    #expect(second.nextCursor == nil)
    #expect(second.messages.contains { $0.body == "archived hello 5" })   // attributedBody-only row
    #expect(!second.messages.contains { $0.body?.hasPrefix("Loved") ?? false }) // tapbacks are hidden
    #expect(Set(first.messages.map(\.date)).isDisjoint(with: second.messages.map(\.date)))

    let unread = try await s.readMessages(ComputerUseIPCMessagesReadMessagesRequest(
        chatGUID: "iMessage;-;+15550000001", unreadOnly: true, limit: 20), deadline: nil)
    #expect(unread.messages.map(\.body) == ["message 27", "message 29"])
    #expect(unread.messages.allSatisfy { $0.isUnread == true })

    #expect(await code { _ = try await s.readMessages(ComputerUseIPCMessagesReadMessagesRequest(
        chatGUID: "nope", unreadOnly: false, limit: 20), deadline: nil) } == .messagesInvalidRequest)
    #expect(await code { _ = try await s.readMessages(ComputerUseIPCMessagesReadMessagesRequest(
        chatGUID: "iMessage;-;+15550000001", unreadOnly: false, limit: 20, cursor: "x"), deadline: nil) } == .messagesInvalidRequest)
}

@Test func searchTextIsCaseAndDiacriticInsensitiveAndReadsAttributedBodies() async throws {
    let f = try FixtureDB()
    let s = service(f)
    var r = ComputerUseIPCMessagesSearchMessagesRequest(text: "LUNCH", chatGUIDs: [], participants: [], exactParticipants: false, limit: 10)
    var page = try await s.searchMessages(r, deadline: nil)
    #expect(page.messages.map(\.body) == ["Lunch tomorrow?"])
    #expect(page.chats.map(\.guid) == ["SMS;-;+15550000003"])
    #expect(page.senders.first?.service == "sms")

    r.text = "ARCHIVÉD"
    page = try await s.searchMessages(r, deadline: nil)
    #expect(page.messages.map(\.body) == ["archived hello 5"])

    r = ComputerUseIPCMessagesSearchMessagesRequest(text: "message", chatGUIDs: [], participants: ["Bob"], exactParticipants: false, limit: 10)
    #expect(try await s.searchMessages(r, deadline: nil).messages.isEmpty)  // Bob's only chat has no "message" text
}

@Test func countActivityPerWeekAndPerChat() async throws {
    let f = try FixtureDB()
    let s = service(f)
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    var r = ComputerUseIPCMessagesCountActivityRequest(fromDate: base, toDate: f.hours(24 * 21), interval: .week, chatGUIDs: [],
                                                       breakdown: .overall, rankBy: .total, chatLimit: 10)
    let overall = try await s.countActivity(r, deadline: nil, calendar: utc)
    let o = try #require(overall.overallActivity)
    #expect(o.total == 30 + 3 + 1 + 1)
    #expect(o.sent == 15 + 1 + 1)
    #expect(o.countsByBucket.map(\.total).reduce(0, +) == o.total)
    #expect(overall.buckets.count == o.countsByBucket.count)
    #expect(overall.buckets.first?.from == base && overall.buckets.last?.to == f.hours(24 * 21))
    #expect(zip(overall.buckets, overall.buckets.dropFirst()).allSatisfy { $0.to == $1.from })
    #expect(overall.matchingChatCount == 4)
    #expect(overall.timeZoneIdentifier == utc.timeZone.identifier)

    r.breakdown = .chat
    r.chatLimit = 1
    r.rankBy = .received
    let ranked = try await s.countActivity(r, deadline: nil, calendar: utc)
    #expect(ranked.chats?.map(\.guid) == ["iMessage;-;+15550000001"])
    #expect(ranked.chats?.first?.received == 15)
    #expect(ranked.nextCursor == "1")
    #expect(ranked.participants?.first?.name == "Alice Example")
    r.cursor = ranked.nextCursor
    r.chatType = .group
    let groups = try await s.countActivity(r, deadline: nil, calendar: utc)
    #expect(groups.chats?.isEmpty == true && groups.matchingChatCount == 1)  // offset 1 past the only group
}

@Test func readImagePassesPNGThroughAndConvertsTIFF() async throws {
    let f = try FixtureDB()
    let s = service(f)
    let png = try await s.readImage(ComputerUseIPCMessagesReadImageRequest(id: "att-png"), deadline: nil)
    #expect(png.mimeType == "image/png")
    #expect(png.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    #expect(png.chatGUID == "iMessage;+;chat100" && png.chatDisplayName == "Weekend Plans")
    let tiff = try await s.readImage(ComputerUseIPCMessagesReadImageRequest(id: "att-tiff"), deadline: nil)
    #expect(tiff.mimeType == "image/jpeg" && tiff.data.starts(with: [0xFF, 0xD8]))
    #expect(await code { _ = try await s.readImage(ComputerUseIPCMessagesReadImageRequest(id: "att-txt"), deadline: nil) } == .messagesInvalidRequest)

    let page = try await s.readMessages(ComputerUseIPCMessagesReadMessagesRequest(chatGUID: "iMessage;+;chat100", unreadOnly: false, limit: 5), deadline: nil)
    let withFiles = try #require(page.messages.last)
    #expect(withFiles.body == nil)
    #expect(withFiles.attachments?.map(\.id) == ["att-png", "att-tiff", "att-txt"])
    #expect(withFiles.attachments?.first?.filename == "photo.png")
}

@Test func sendToSelfGoesThroughPrepareThenCommit() async throws {
    let f = try FixtureDB()
    let transport = RecordingTransport(writingTo: f)
    let s = service(f, transport: transport)
    let plan = try await s.prepareSend(ComputerUseIPCMessagesPrepareSendRequest(recipients: ["Me Myself"], text: "hi me", attachments: []), deadline: nil)
    #expect(plan.chatGUID == "iMessage;-;+15550000099" && plan.displayName == "Me Myself" && plan.text == "hi me")
    #expect(transport.sent.isEmpty)  // preparing never sends

    let result = try await s.commitSend(ComputerUseIPCMessagesCommitSendRequest(planID: plan.planID))
    #expect(result.destinationKind == .existingChat && result.chatGUID == "iMessage;-;+15550000099")
    #expect(result.participants == [MessagesParticipant(handle: "+15550000099", name: "Me Myself", service: "iMessage")])
    #expect(transport.sent.count == 1 && transport.sent[0].0 == .chat(guid: "iMessage;-;+15550000099"))

    // Plans are single-use.
    #expect(await code { _ = try await s.commitSend(ComputerUseIPCMessagesCommitSendRequest(planID: plan.planID)) } == .messagesSendPlanUnavailable)
    #expect(await code { _ = try await s.commitSend(ComputerUseIPCMessagesCommitSendRequest(planID: UUID().uuidString)) } == .messagesSendPlanUnavailable)
}

@Test func prepareResolvesDestinations() async throws {
    let f = try FixtureDB()
    let s = service(f)
    let direct = try await s.prepareSend(ComputerUseIPCMessagesPrepareSendRequest(recipients: ["+1 555 000 0001"], text: "x", attachments: []), deadline: nil)
    #expect(direct.chatGUID == "iMessage;-;+15550000001" && direct.displayName == "Alice Example")
    let group = try await s.prepareSend(ComputerUseIPCMessagesPrepareSendRequest(recipients: ["Alice", "bob@example.com"], text: "x", attachments: []), deadline: nil)
    #expect(group.chatGUID == "iMessage;+;chat100")
    let fresh = try await s.prepareSend(ComputerUseIPCMessagesPrepareSendRequest(recipients: ["+15550000777"], text: "x", attachments: []), deadline: nil)
    #expect(fresh.chatGUID == nil && fresh.displayName == "+15550000777")
    let byChat = try await s.prepareSend(ComputerUseIPCMessagesPrepareSendRequest(chatGUID: "SMS;-;+15550000003", recipients: [], text: nil,
        attachments: [], attachmentPaths: [try f.image(type: .png, name: "send.png")]), deadline: nil)
    #expect(byChat.attachments == [MessagesSendAttachment(filename: "send.png")])

    for bad in [
        ComputerUseIPCMessagesPrepareSendRequest(recipients: ["Twin"], text: "x", attachments: []),           // two contacts
        ComputerUseIPCMessagesPrepareSendRequest(recipients: ["Nobody"], text: "x", attachments: []),         // no contact
        ComputerUseIPCMessagesPrepareSendRequest(recipients: ["+15550000001"], text: nil, attachments: []),   // nothing to send
        ComputerUseIPCMessagesPrepareSendRequest(chatGUID: "nope", recipients: [], text: "x", attachments: []),
        ComputerUseIPCMessagesPrepareSendRequest(recipients: ["+15550000777", "+15550000778"], text: "x", attachments: []), // new group
        ComputerUseIPCMessagesPrepareSendRequest(recipients: ["+15550000001"], text: "x", attachments: [], attachmentPaths: ["relative.png"]),
    ] {
        #expect(await code { _ = try await s.prepareSend(bad, deadline: nil) } == .messagesInvalidRequest)
    }
}

@Test func unconfirmedSendAndRateLimit() async throws {
    let f = try FixtureDB()
    let silent = MessagesService(dbPath: f.path, contacts: StaticContacts(), transport: RecordingTransport(writingTo: nil), confirmTimeout: 0.3)
    let plan = try await silent.prepareSend(ComputerUseIPCMessagesPrepareSendRequest(chatGUID: "iMessage;-;+15550000099", recipients: [], text: "x", attachments: []), deadline: nil)
    #expect(await code { _ = try await silent.commitSend(ComputerUseIPCMessagesCommitSendRequest(planID: plan.planID)) } == .messagesSendOutcomeUncertain)

    let s = service(f)
    for _ in 0 ..< MessagesService.sendsPerWindow {
        let p = try await s.prepareSend(ComputerUseIPCMessagesPrepareSendRequest(chatGUID: "iMessage;-;+15550000099", recipients: [], text: "y", attachments: []), deadline: nil)
        _ = try await s.commitSend(ComputerUseIPCMessagesCommitSendRequest(planID: p.planID))
    }
    let p = try await s.prepareSend(ComputerUseIPCMessagesPrepareSendRequest(chatGUID: "iMessage;-;+15550000099", recipients: [], text: "z", attachments: []), deadline: nil)
    do {
        _ = try await s.commitSend(ComputerUseIPCMessagesCommitSendRequest(planID: p.planID))
        Issue.record("expected rate limit")
    } catch let e as ServiceError {
        #expect(e.code == .messagesSendRateLimited)
        #expect(e.message.hasPrefix("Sending is rate limited; retry after ") && e.message.hasSuffix(" seconds."))
    }
}

@Test func unreadableDatabaseIsPermissionDenied() async throws {
    let f = try FixtureDB()
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path) }
    let s = service(f)
    #expect(await code { _ = try await s.findChats(ComputerUseIPCMessagesFindChatsRequest(participants: [], exactParticipants: false, unreadOnly: false, limit: 1), deadline: nil) } == .messagesPermissionsDenied)
    #expect(MessagesError.denied.message == "Messages access was denied. Grant Full Disk Access to Other Mouse in System Settings.")
}

@Test func handlersAreRegisteredUnderWireTypeNames() async throws {
    let f = try FixtureDB()
    let router = RequestRouter()
    ExtrasMessages.register(into: router, service: service(f))
    ExtrasCalendar.register(into: router)
    for name in ["ComputerUseIPCMessagesFindChatsRequest", "ComputerUseIPCMessagesSearchChatsRequest",
                 "ComputerUseIPCMessagesReadMessagesRequest", "ComputerUseIPCMessagesSearchMessagesRequest",
                 "ComputerUseIPCMessagesPrepareSendRequest", "ComputerUseIPCMessagesCommitSendRequest",
                 "ComputerUseIPCMessagesCountActivityRequest", "ComputerUseIPCMessagesReadImageRequest", "TCUContactsSearchRequest",
                 "ComputerUseIPCCalendarListCalendarsRequest", "ComputerUseIPCCalendarListEventsRequest",
                 "ComputerUseIPCCalendarGetEventRequest", "ComputerUseIPCCalendarCreateEventRequest",
                 "ComputerUseIPCCalendarUpdateEventRequest", "ComputerUseIPCCalendarDeleteEventRequest"] {
        #expect(router.registeredTypeNames.contains(name), "\(name)")
    }
    let json = #"{"participants":["Bob"],"exactParticipants":false,"unreadOnly":false,"limit":5}"#
    let out = try await router.handle(typeName: "ComputerUseIPCMessagesFindChatsRequest", request: Data(json.utf8),
                                      context: RequestContext(senderPID: 1))
    let page = try JSONDecoder().decode(MessagesChatsPage.self, from: out)
    #expect(page.chats.map(\.guid) == ["iMessage;+;chat100"])
}

/// Opt-in, read-only check against the real chat.db (needs Full Disk Access for the test runner). Prints nothing.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TCU_LIVE_MESSAGES"] == "1"))
func liveReadOnlyShapes() async throws {
    let s = MessagesService()
    let chats = try await s.findChats(ComputerUseIPCMessagesFindChatsRequest(participants: [], exactParticipants: false, unreadOnly: false, limit: 1), deadline: nil)
    guard let chat = chats.chats.first else { return }
    let page = try await s.readMessages(ComputerUseIPCMessagesReadMessagesRequest(chatGUID: chat.guid, unreadOnly: false, limit: 20), deadline: nil)
    #expect(page.messages.count <= 20)
    if let cursor = page.nextCursor {
        let older = try await s.readMessages(ComputerUseIPCMessagesReadMessagesRequest(chatGUID: chat.guid, unreadOnly: false, limit: 20, cursor: cursor), deadline: nil)
        #expect(older.messages.allSatisfy { m in page.messages.allSatisfy { m.date <= $0.date } })
    }
    _ = try await s.countActivity(ComputerUseIPCMessagesCountActivityRequest(interval: .week, chatGUIDs: [], breakdown: .overall, rankBy: .total, chatLimit: 5), deadline: nil)
}
