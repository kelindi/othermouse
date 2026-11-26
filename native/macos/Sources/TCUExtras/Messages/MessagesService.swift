import Foundation
import ImageIO
import TCUProtocol
import UniformTypeIdentifiers

/// Messages feature logic: chat.db reads, activity counts, images, and the two-phase send.
/// The host runs prepare, then commit (nothing asks the user; the agent is told to confirm a send with them first);
/// this actor only enforces that a commit names a live plan, rate-limits, and confirms the send in chat.db.
actor MessagesService {
    static let planLifetime: TimeInterval = 300
    static let sendWindow: TimeInterval = 60
    static let sendsPerWindow = 5
    static let maxQuerySeconds: TimeInterval = 15

    let dbPath: String
    let contacts: ContactDirectory
    let transport: MessagesTransport
    let confirmTimeout: TimeInterval
    private var plans: [String: Plan] = [:]
    private var recentSends: [Date] = []

    struct Plan {
        var kind: MessagesSendDestinationKind
        var destination: SendDestination
        var chatGUID: String?
        var displayName: String
        var participants: [MessagesParticipant]
        var text: String?
        var files: [URL]
        var created: Date
    }

    init(dbPath: String = ChatDB.defaultPath, contacts: ContactDirectory = SystemContacts(),
         transport: MessagesTransport = AppleScriptMessagesTransport(), confirmTimeout: TimeInterval = 10) {
        self.dbPath = dbPath; self.contacts = contacts; self.transport = transport; self.confirmTimeout = confirmTimeout
    }

    private func open(_ deadline: Date?) throws -> ChatDB {
        try ChatDB(path: dbPath, deadline: min(deadline ?? .distantFuture, Date().addingTimeInterval(Self.maxQuerySeconds)))
    }

    private func checkLimit(_ limit: Int, max: Int = 200) throws {
        guard (1 ... max).contains(limit) else { throw MessagesError.invalid("limit must be between 1 and \(max).") }
    }

    // MARK: - naming and matching

    private func displayName(_ chat: ChatDB.ChatInfo) -> String {
        if let raw = chat.rawName, !raw.isEmpty { return raw }
        let names = chat.handles.map { contacts.name(for: $0.id) ?? $0.id }
        return names.isEmpty ? chat.identifier : names.joined(separator: ", ")
    }

    private func matches(_ query: String, handle: String) -> Bool {
        if let literal = Handles.literal(query) { return Handles.key(literal) == Handles.key(handle) }
        if handle.localizedCaseInsensitiveContains(query) { return true }
        return contacts.name(for: handle)?.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Every query names some participant; with `exact`, every participant is also named by some query.
    private func chat(_ chat: ChatDB.ChatInfo, hasParticipants queries: [String], exact: Bool) -> Bool {
        let queries = queries.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !queries.isEmpty else { return true }
        guard queries.allSatisfy({ q in chat.handles.contains { matches(q, handle: $0.id) } }) else { return false }
        return !exact || chat.handles.allSatisfy { h in queries.contains { matches($0, handle: h.id) } }
    }

    /// Token-efficient references: each participant is spelled out once per page (`p1`, `p2`, …).
    private struct Refs {
        var list: [MessagesParticipantReference] = []
        var byHandle: [String: String] = [:]
        mutating func ref(_ handle: String, _ service: String?, _ name: String?) -> String {
            if let r = byHandle[handle] { return r }
            let r = "p\(list.count + 1)"
            byHandle[handle] = r
            list.append(MessagesParticipantReference(localRef: r, handle: handle, name: name, service: service))
            return r
        }
    }

    private func inRange(_ date: Date?, _ from: Date?, _ to: Date?) -> Bool {
        guard let date else { return false }
        return (from.map { date >= $0 } ?? true) && (to.map { date <= $0 } ?? true)
    }

    // MARK: - chats

    func findChats(_ r: ComputerUseIPCMessagesFindChatsRequest, deadline: Date?) throws -> MessagesChatsPage {
        try checkLimit(r.limit)
        let name = r.name?.trimmingCharacters(in: .whitespaces) ?? ""
        let matching = try open(deadline).chats()
            .filter { inRange($0.last, r.fromDate, r.toDate) && (!r.unreadOnly || $0.unread > 0) }
            .filter { chat($0, hasParticipants: r.participants, exact: r.exactParticipants) }
            .filter { name.isEmpty || displayName($0).range(of: name, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            .sorted { ($0.last!, $0.rowid) > ($1.last!, $1.rowid) }
        var refs = Refs()
        let chats = matching.prefix(r.limit).map { c in
            MessagesChat(guid: c.guid, displayName: displayName(c), service: c.service, lastMessageDate: c.last!,
                         participants: c.handles.map { refs.ref($0.id, $0.service, contacts.name(for: $0.id)) },
                         unreadCount: c.unread > 0 ? c.unread : nil)
        }
        return MessagesChatsPage(chats: chats, participants: refs.list, hasMore: matching.count > r.limit)
    }

    func searchChats(_ r: ComputerUseIPCMessagesSearchChatsRequest, deadline: Date?) throws -> MessagesChatSearchPage {
        try checkLimit(r.limit)
        let q = r.query.trimmingCharacters(in: .whitespaces)
        let matching = try open(deadline).chats()
            .filter { $0.last != nil }
            .filter { c in
                q.isEmpty || displayName(c).range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    || c.handles.contains { matches(q, handle: $0.id) }
            }
            .sorted { ($0.last!, $0.rowid) > ($1.last!, $1.rowid) }
        return MessagesChatSearchPage(chats: matching.prefix(r.limit).map { MessagesChatMetadata(guid: $0.guid, displayName: displayName($0)) },
                                      hasMore: matching.count > r.limit)
    }

    // MARK: - messages

    func readMessages(_ r: ComputerUseIPCMessagesReadMessagesRequest, deadline: Date?) throws -> MessagesMessagesPage {
        try checkLimit(r.limit)
        let db = try open(deadline)
        guard let chat = try db.chats().first(where: { $0.guid == r.chatGUID }) else {
            throw MessagesError.invalid("No chat has GUID '\(r.chatGUID)'.")
        }
        return try page(db, chats: [chat], from: r.fromDate, to: r.toDate, unreadOnly: r.unreadOnly, text: nil,
                        limit: r.limit, cursor: r.cursor)
    }

    func searchMessages(_ r: ComputerUseIPCMessagesSearchMessagesRequest, deadline: Date?) throws -> MessagesMessagesPage {
        try checkLimit(r.limit)
        guard !r.text.trimmingCharacters(in: .whitespaces).isEmpty else { throw MessagesError.invalid("text must not be empty.") }
        let db = try open(deadline)
        let chats = try db.chats()
            .filter { r.chatGUIDs.isEmpty || r.chatGUIDs.contains($0.guid) }
            .filter { chat($0, hasParticipants: r.participants, exact: r.exactParticipants) }
        return try page(db, chats: chats, from: r.fromDate, to: r.toDate, unreadOnly: false, text: r.text,
                        limit: r.limit, cursor: r.cursor)
    }

    /// The newest `limit` messages before `cursor`, returned oldest-first; `nextCursor` continues to older ones.
    private func page(_ db: ChatDB, chats: [ChatDB.ChatInfo], from: Date?, to: Date?, unreadOnly: Bool, text: String?,
                      limit: Int, cursor: String?) throws -> MessagesMessagesPage {
        var before: (date: Int64, rowid: Int64)?
        if let cursor {
            let parts = cursor.split(separator: ":").compactMap { Int64($0) }
            guard parts.count == 2 else { throw MessagesError.invalid("Invalid cursor.") }
            before = (parts[0], parts[1])
        }
        guard !chats.isEmpty else { return MessagesMessagesPage(chats: [], senders: [], messages: [], nextCursor: nil) }
        let byID = Dictionary(uniqueKeysWithValues: chats.map { ($0.rowid, $0) })
        struct Raw { var rowid, date, chat: Int64; var fromMe, unread, hasAttachments: Bool; var handle, service, body: String? }
        var raws: [Raw] = []
        try db.rows("""
            SELECT m.ROWID, m.date, cmj.chat_id, m.is_from_me, m.is_read, m.cache_has_attachments,
                   h.id, h.service, m.text, m.attributedBody
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE m.associated_message_type = 0 AND m.item_type = 0
              AND cmj.chat_id IN (\(chats.map { String($0.rowid) }.joined(separator: ",")))
              AND (?1 IS NULL OR m.date >= ?1) AND (?2 IS NULL OR m.date <= ?2)
              AND (?3 = 0 OR (m.is_from_me = 0 AND m.is_read = 0))
              AND (?4 IS NULL OR m.date < ?4 OR (m.date = ?4 AND m.ROWID < ?5))
              AND (?6 IS NULL OR tcu_contains(m.text, m.attributedBody, ?6))
            ORDER BY m.date DESC, m.ROWID DESC
            LIMIT ?7
            """, [from.map { .int(ChatDB.raw($0)) } ?? .null, to.map { .int(ChatDB.raw($0)) } ?? .null,
                  .int(unreadOnly ? 1 : 0), before.map { .int($0.date) } ?? .null, .int(before?.rowid ?? 0),
                  text.map { .text($0) } ?? .null, .int(Int64(limit + 1))]) { row in
            raws.append(Raw(rowid: row.int(0), date: row.int(1), chat: row.int(2), fromMe: row.int(3) != 0,
                            unread: row.int(3) == 0 && row.int(4) == 0, hasAttachments: row.int(5) != 0,
                            handle: row.text(6), service: row.text(7).map(ChatDB.service),
                            body: ChatDB.body(text: row.text(8), attributedBody: row.blob(9))))
        }
        let more = raws.count > limit
        raws = Array(raws.prefix(limit))
        let nextCursor = more ? raws.last.map { "\($0.date):\($0.rowid)" } : nil

        var attachments: [Int64: [MessagesMessageAttachment]] = [:]
        let withFiles = raws.filter(\.hasAttachments).map { String($0.rowid) }
        if !withFiles.isEmpty {
            try db.rows("""
                SELECT maj.message_id, a.guid, a.transfer_name, a.filename, a.mime_type, a.total_bytes
                FROM message_attachment_join maj JOIN attachment a ON a.ROWID = maj.attachment_id
                WHERE maj.message_id IN (\(withFiles.joined(separator: ","))) ORDER BY a.ROWID
                """) { row in
                let name = row.text(2) ?? row.text(3).map { ($0 as NSString).lastPathComponent }
                attachments[row.int(0), default: []].append(MessagesMessageAttachment(
                    id: row.text(1) ?? "", filename: name, mimeType: row.text(4),
                    sizeBytes: row.isNull(5) ? nil : Int(row.int(5))))
            }
        }

        var refs = Refs()
        var chatRefs: [MessagesChatReference] = []
        var chatRefByID: [Int64: String] = [:]
        let messages = raws.reversed().map { m -> MessagesMessage in
            let chat = byID[m.chat]!
            let chatRef = chatRefByID[m.chat] ?? {
                let r = "c\(chatRefs.count + 1)"
                chatRefByID[m.chat] = r
                chatRefs.append(MessagesChatReference(localRef: r, guid: chat.guid, displayName: displayName(chat)))
                return r
            }()
            var sender = "me"
            if !m.fromMe {
                let handle = m.handle ?? chat.handles.first?.id ?? chat.identifier
                sender = refs.ref(handle, m.service, contacts.name(for: handle))
            }
            return MessagesMessage(chat: chatRef, sender: sender, body: m.body, date: ChatDB.date(m.date),
                                   attachments: attachments[m.rowid], isUnread: m.unread ? true : nil)
        }
        return MessagesMessagesPage(chats: chatRefs, senders: refs.list, messages: messages, nextCursor: nextCursor)
    }

    // MARK: - activity

    func countActivity(_ r: ComputerUseIPCMessagesCountActivityRequest, deadline: Date?,
                       calendar: Calendar = .current) throws -> MessagesActivityResult {
        try checkLimit(r.chatLimit)
        let db = try open(deadline)
        let chats = try db.chats()
            .filter { r.chatGUIDs.isEmpty || r.chatGUIDs.contains($0.guid) }
            .filter { r.chatType == nil || ($0.isGroup ? MessagesActivityChatType.group : .direct) == r.chatType }
        let byID = Dictionary(uniqueKeysWithValues: chats.map { ($0.rowid, $0) })
        var rows: [(chat: Int64, date: Date, sent: Bool)] = []
        if !chats.isEmpty {
            try db.rows("""
                SELECT cmj.chat_id, m.date, m.is_from_me FROM message m
                JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                WHERE m.associated_message_type = 0 AND m.item_type = 0
                  AND cmj.chat_id IN (\(chats.map { String($0.rowid) }.joined(separator: ",")))
                  AND (?1 IS NULL OR m.date >= ?1) AND (?2 IS NULL OR m.date <= ?2)
                """, [r.fromDate.map { .int(ChatDB.raw($0)) } ?? .null, r.toDate.map { .int(ChatDB.raw($0)) } ?? .null]) { row in
                rows.append((row.int(0), ChatDB.date(row.int(1)), row.int(2) != 0))
            }
        }
        let to = r.toDate ?? Date()
        let from = r.fromDate ?? rows.map(\.date).min() ?? to
        guard from <= to else { throw MessagesError.invalid("fromDate must be before toDate.") }
        let buckets = Self.buckets(from: from, to: to, interval: r.interval, calendar: calendar)
        let bucketIndex = { (d: Date) -> Int in
            // Buckets are sorted and contiguous: the last one starting at or before d.
            (buckets.lastIndex { $0.from <= d } ?? 0)
        }

        var overall = Array(repeating: MessagesActivityCount(total: 0, sent: 0, received: 0), count: buckets.count)
        var perChat: [Int64: [MessagesActivityCount]] = [:]
        for row in rows {
            let i = bucketIndex(row.date)
            overall[i].total += 1
            if row.sent { overall[i].sent += 1 } else { overall[i].received += 1 }
            var counts = perChat[row.chat] ?? Array(repeating: MessagesActivityCount(total: 0, sent: 0, received: 0), count: buckets.count)
            counts[i].total += 1
            if row.sent { counts[i].sent += 1 } else { counts[i].received += 1 }
            perChat[row.chat] = counts
        }
        func sum(_ c: [MessagesActivityCount]) -> MessagesActivityCount {
            c.reduce(MessagesActivityCount(total: 0, sent: 0, received: 0)) {
                MessagesActivityCount(total: $0.total + $1.total, sent: $0.sent + $1.sent, received: $0.received + $1.received)
            }
        }
        var result = MessagesActivityResult(breakdown: r.breakdown, range: MessagesActivityRange(from: from, to: to),
                                            interval: r.interval, timeZoneIdentifier: calendar.timeZone.identifier,
                                            buckets: buckets, matchingChatCount: perChat.count)
        switch r.breakdown {
        case .overall:
            let t = sum(overall)
            result.overallActivity = MessagesOverallActivity(total: t.total, sent: t.sent, received: t.received, countsByBucket: overall)
        case .chat:
            let offset = try r.cursor.map { c -> Int in
                guard let n = Int(c), n >= 0 else { throw MessagesError.invalid("Invalid cursor.") }
                return n
            } ?? 0
            let key: (MessagesActivityCount) -> Int = switch r.rankBy {
            case .total: { $0.total }
            case .sent: { $0.sent }
            case .received: { $0.received }
            }
            let ranked = perChat.map { (id: $0.key, counts: $0.value, total: sum($0.value)) }
                .sorted { (key($0.total), byID[$0.id]!.guid) > (key($1.total), byID[$1.id]!.guid) }
            let slice = ranked.dropFirst(offset).prefix(r.chatLimit)
            var refs = Refs()
            result.chats = slice.map { entry in
                let c = byID[entry.id]!
                return MessagesChatActivity(
                    guid: c.guid, displayName: displayName(c), service: c.service, type: c.isGroup ? .group : .direct,
                    participants: c.handles.map { refs.ref($0.id, $0.service, contacts.name(for: $0.id)) },
                    total: entry.total.total, sent: entry.total.sent, received: entry.total.received, countsByBucket: entry.counts)
            }
            result.participants = refs.list
            result.nextCursor = offset + slice.count < ranked.count ? String(offset + slice.count) : nil
        }
        return result
    }

    /// Calendar-aligned buckets (local time zone, locale's first weekday) clipped to [from, to].
    static func buckets(from: Date, to: Date, interval: MessagesActivityInterval, calendar: Calendar) -> [MessagesActivityRange] {
        let component: Calendar.Component
        switch interval {
        case .total: return [MessagesActivityRange(from: from, to: to)]
        case .day: component = .day
        case .week: component = .weekOfYear
        case .month: component = .month
        case .year: component = .year
        }
        var start = calendar.dateInterval(of: component, for: from)?.start ?? from
        var out: [MessagesActivityRange] = []
        repeat {
            let next = calendar.date(byAdding: component, value: 1, to: start)!
            out.append(MessagesActivityRange(from: max(start, from), to: min(next, to)))
            start = next
        } while start < to && out.count < 10_000
        return out
    }

    // MARK: - images

    static let modelImageTypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]
    static let maxImageBytes = 4 * 1024 * 1024

    func readImage(_ r: ComputerUseIPCMessagesReadImageRequest, deadline: Date?) throws -> MessagesImage {
        let db = try open(deadline)
        var found: (path: String, mime: String?, chat: Int64)?
        try db.rows("""
            SELECT a.filename, a.mime_type, cmj.chat_id FROM attachment a
            JOIN message_attachment_join maj ON maj.attachment_id = a.ROWID
            JOIN chat_message_join cmj ON cmj.message_id = maj.message_id
            WHERE a.guid = ?1 LIMIT 1
            """, [.text(r.id)]) { row in found = (row.text(0) ?? "", row.text(1), row.int(2)) }
        guard let found else { throw MessagesError.invalid("No attachment has id '\(r.id)'.") }
        let path = (found.path as NSString).expandingTildeInPath
        let mime = found.mime ?? UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType ?? ""
        guard mime.hasPrefix("image/") else { throw MessagesError.invalid("Attachment '\(r.id)' is not an image.") }
        guard let data = FileManager.default.contents(atPath: path) else {
            throw MessagesError.invalid("The image is not on this Mac (it may still be in iCloud).")
        }
        guard let chat = try db.chats().first(where: { $0.rowid == found.chat }) else {
            throw MessagesError.invalid("No attachment has id '\(r.id)'.")
        }
        let (bytes, type) = try Self.modelImage(data, mime: mime)
        return MessagesImage(data: bytes, mimeType: type, chatGUID: chat.guid, chatDisplayName: displayName(chat))
    }

    /// Models take PNG/JPEG/GIF/WebP; HEIC and oversized images are re-encoded as JPEG, longest side ≤ 2048 px.
    static func modelImage(_ data: Data, mime: String) throws -> (Data, String) {
        if modelImageTypes.contains(mime), data.count <= maxImageBytes { return (data, mime) }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 2048]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw MessagesError.invalid("Could not decode the image.")
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw MessagesError.invalid("Could not encode the image.")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw MessagesError.invalid("Could not encode the image.") }
        return (out as Data, "image/jpeg")
    }

    // MARK: - contacts

    func searchContacts(_ r: TCUContactsSearchRequest) throws -> [ContactMatch] {
        try checkLimit(r.limit)
        return try contacts.search(r.query, limit: r.limit)
    }

    // MARK: - send

    func prepareSend(_ r: ComputerUseIPCMessagesPrepareSendRequest, deadline: Date?) throws -> ComputerUseIPCMessagesPreparedSend {
        let text = r.text.flatMap { $0.isEmpty ? nil : $0 }
        let paths = r.attachmentPaths ?? []
        if paths.isEmpty, !r.attachments.isEmpty { throw MessagesError.invalid("Attachments need attachmentPaths.") }
        let files = try paths.map { p -> URL in
            var isDir: ObjCBool = false
            guard p.hasPrefix("/"), FileManager.default.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue else {
                throw MessagesError.invalid("Attachment '\(p)' is not a file (pass an absolute path).")
            }
            return URL(fileURLWithPath: p)
        }
        guard text != nil || !files.isEmpty else { throw MessagesError.invalid("Provide text or attachments.") }
        let recipients = r.recipients.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if r.chatGUID != nil, !recipients.isEmpty { throw MessagesError.invalid("Pass chat_guid or recipients, not both.") }
        let chats = try open(deadline).chats()

        var plan: Plan
        func participants(_ c: ChatDB.ChatInfo) -> [MessagesParticipant] {
            c.handles.map { MessagesParticipant(handle: $0.id, name: contacts.name(for: $0.id), service: $0.service) }
        }
        if let guid = r.chatGUID {
            guard let chat = chats.first(where: { $0.guid == guid }) else { throw MessagesError.invalid("No chat has GUID '\(guid)'.") }
            plan = Plan(kind: .existingChat, destination: .chat(guid: guid), chatGUID: guid, displayName: displayName(chat),
                        participants: participants(chat), text: text, files: files, created: Date())
        } else {
            guard !recipients.isEmpty else { throw MessagesError.invalid("Provide chat_guid or recipients.") }
            let known = chats.flatMap { $0.handles.map(\.id) }
            let handles = try recipients.map { try resolve($0, known: known) }
            let keys = Set(handles.map(Handles.key))
            let existing = chats.filter { $0.last != nil && Set($0.handles.map { Handles.key($0.id) }) == keys }
                .sorted { $0.last! > $1.last! }
            if let chat = existing.first {
                // Direct chats often exist once per service (iMessage and SMS); the most recent wins. Groups must be unique.
                if keys.count > 1, existing.count > 1 { throw MessagesError.ambiguous }
                plan = Plan(kind: .existingChat, destination: .chat(guid: chat.guid), chatGUID: chat.guid,
                            displayName: displayName(chat), participants: participants(chat), text: text, files: files, created: Date())
            } else if handles.count == 1 {
                let p = MessagesParticipant(handle: handles[0], name: contacts.name(for: handles[0]), service: nil)
                plan = Plan(kind: .newDirectMessage, destination: .handle(handles[0]), chatGUID: nil,
                            displayName: p.name ?? p.handle, participants: [p], text: text, files: files, created: Date())
            } else {
                // Messages' scripting dictionary cannot create group chats on current macOS.
                throw MessagesError.invalid("Messages cannot start a new group conversation from Other Mouse. Start it in Messages, then pass its chat_guid.")
            }
        }
        purgeExpiredPlans()
        let id = UUID().uuidString
        plans[id] = plan
        return ComputerUseIPCMessagesPreparedSend(planID: id, chatGUID: plan.chatGUID, displayName: plan.displayName,
                                                  text: plan.text, attachments: plan.files.map { MessagesSendAttachment(filename: $0.lastPathComponent) })
    }

    /// A phone number or e-mail as given, or the single handle of the single contact matching a name.
    private func resolve(_ recipient: String, known: [String]) throws -> String {
        if let literal = Handles.literal(recipient) { return literal }
        let matches = try contacts.search(recipient, limit: 5)
        guard !matches.isEmpty else { throw MessagesError.invalid("No contact matches '\(recipient)'.") }
        guard matches.count == 1, let contact = matches.first else {
            throw MessagesError.invalid("More than one contact matches '\(recipient)': \(matches.map(\.name).joined(separator: ", ")).")
        }
        let knownKeys = Set(known.map(Handles.key))
        let used = contact.handles.filter { knownKeys.contains(Handles.key($0)) }
        let candidates = used.isEmpty ? contact.handles : used
        guard candidates.count == 1 else {
            throw MessagesError.invalid(candidates.isEmpty
                ? "\(contact.name) has no phone number or e-mail address."
                : "\(contact.name) has several phone numbers and e-mail addresses (\(candidates.joined(separator: ", "))); pass one of them.")
        }
        return Handles.literal(candidates[0]) ?? candidates[0]
    }

    private func purgeExpiredPlans() {
        plans = plans.filter { -$0.value.created.timeIntervalSinceNow < Self.planLifetime }
    }

    func commitSend(_ r: ComputerUseIPCMessagesCommitSendRequest) async throws -> ComputerUseIPCMessagesSendResult {
        purgeExpiredPlans()
        guard var plan = plans.removeValue(forKey: r.planID) else { throw MessagesError.planExpired }
        if let text = r.text { plan.text = text.isEmpty ? nil : text }
        let now = Date()
        recentSends = recentSends.filter { now.timeIntervalSince($0) < Self.sendWindow }
        if recentSends.count >= Self.sendsPerWindow, let oldest = recentSends.first {
            plans[r.planID] = plan  // a rate-limited commit keeps its plan
            throw MessagesError.rateLimited(max(1, Int((Self.sendWindow - now.timeIntervalSince(oldest)).rounded(.up))))
        }
        recentSends.append(now)
        try await transport.send(to: plan.destination, text: plan.text, files: plan.files)
        let chat = try await confirm(plan, since: now.addingTimeInterval(-2))
        return ComputerUseIPCMessagesSendResult(
            destinationKind: plan.kind, chatGUID: chat.guid, displayName: plan.displayName, participants: plan.participants,
            service: chat.service, text: plan.text, attachments: plan.files.map { MessagesSendAttachment(filename: $0.lastPathComponent) },
            sentAt: now)
    }

    /// The send counts as confirmed once chat.db holds an outgoing, error-free message in the destination chat.
    private func confirm(_ plan: Plan, since: Date) async throws -> ChatDB.ChatInfo {
        let until = Date().addingTimeInterval(confirmTimeout)
        let keys = Set(plan.participants.map { Handles.key($0.handle) })
        while true {
            let db = try open(nil)
            let candidates = try db.chats().filter { chat in
                if let guid = plan.chatGUID { return chat.guid == guid }
                return Set(chat.handles.map { Handles.key($0.id) }) == keys
            }
            if !candidates.isEmpty {
                var hit: Int64?
                try db.rows("""
                    SELECT cmj.chat_id FROM message m JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                    WHERE m.is_from_me = 1 AND m.error = 0 AND m.date >= ?1
                      AND cmj.chat_id IN (\(candidates.map { String($0.rowid) }.joined(separator: ",")))
                    ORDER BY m.date DESC LIMIT 1
                    """, [.int(ChatDB.raw(since))]) { hit = $0.int(0) }
                if let hit, let chat = candidates.first(where: { $0.rowid == hit }) { return chat }
            }
            if Date() >= until { throw MessagesError.unconfirmed }
            try await Task.sleep(for: .milliseconds(250))
        }
    }
}
