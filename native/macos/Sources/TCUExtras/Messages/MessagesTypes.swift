import Foundation
import TCUProtocol

// Messages and Contacts wire types.
// `service` is a plain string: iMessage|sms|rcs|iMessageLite|satelliteSMS or the raw chat.db value.

public struct MessagesChat: Codable, Sendable, Equatable {
    public var guid: String
    public var displayName: String
    public var service: String
    public var lastMessageDate: Date
    public var participants: [String]
    public var unreadCount: Int?
}

public struct MessagesChatReference: Codable, Sendable, Equatable {
    public var localRef: String
    public var guid: String
    public var displayName: String
}

public struct MessagesChatMetadata: Codable, Sendable, Equatable {
    public var guid: String
    public var displayName: String
}

public struct MessagesParticipant: Codable, Sendable, Equatable {
    public var handle: String
    public var name: String?
    public var service: String?
}

public struct MessagesParticipantReference: Codable, Sendable, Equatable {
    public var localRef: String
    public var handle: String
    public var name: String?
    public var service: String?
}

public struct MessagesMessageAttachment: Codable, Sendable, Equatable {
    public var id: String
    public var filename: String?
    public var mimeType: String?
    public var sizeBytes: Int?
}

public struct MessagesMessage: Codable, Sendable, Equatable {
    public var chat: String
    public var sender: String
    public var body: String?
    public var date: Date
    public var attachments: [MessagesMessageAttachment]?
    public var isUnread: Bool?
}

public struct MessagesChatsPage: Codable, Sendable, Equatable {
    public var chats: [MessagesChat]
    public var participants: [MessagesParticipantReference]
    public var hasMore: Bool
}

public struct MessagesChatSearchPage: Codable, Sendable, Equatable {
    public var chats: [MessagesChatMetadata]
    public var hasMore: Bool
}

public struct MessagesMessagesPage: Codable, Sendable, Equatable {
    public var chats: [MessagesChatReference]
    public var senders: [MessagesParticipantReference]
    public var messages: [MessagesMessage]
    public var nextCursor: String?
}

public struct ComputerUseIPCMessagesFindChatsRequest: TCURequest {
    public typealias Response = MessagesChatsPage
    public var participants: [String]
    public var exactParticipants: Bool
    public var name: String?
    public var fromDate: Date?
    public var toDate: Date?
    public var unreadOnly: Bool
    public var limit: Int
}

public struct ComputerUseIPCMessagesSearchChatsRequest: TCURequest {
    public typealias Response = MessagesChatSearchPage
    public var query: String
    public var limit: Int
}

public struct ComputerUseIPCMessagesReadMessagesRequest: TCURequest {
    public typealias Response = MessagesMessagesPage
    public var chatGUID: String
    public var fromDate: Date?
    public var toDate: Date?
    public var unreadOnly: Bool
    public var limit: Int
    public var cursor: String?
}

public struct ComputerUseIPCMessagesSearchMessagesRequest: TCURequest {
    public typealias Response = MessagesMessagesPage
    public var text: String
    public var chatGUIDs: [String]
    public var participants: [String]
    public var exactParticipants: Bool
    public var fromDate: Date?
    public var toDate: Date?
    public var limit: Int
    public var cursor: String?
}

public struct MessagesSendAttachment: Codable, Sendable, Equatable {
    public var filename: String
}

public enum MessagesSendDestinationKind: String, Codable, Sendable {
    case existingChat = "existing_chat", newDirectMessage = "new_direct_message", newGroupMessage = "new_group_message"
}

public struct ComputerUseIPCMessagesPrepareSendRequest: TCURequest {
    public typealias Response = ComputerUseIPCMessagesPreparedSend
    public var chatGUID: String?
    public var recipients: [String]
    public var text: String?
    public var attachments: [MessagesSendAttachment]
    /// Absolute file paths.
    public var attachmentPaths: [String]?
}

public struct ComputerUseIPCMessagesPreparedSend: Codable, Sendable, Equatable {
    public var planID: String
    public var chatGUID: String?
    public var displayName: String
    public var text: String?
    public var attachments: [MessagesSendAttachment]
}

public struct ComputerUseIPCMessagesCommitSendRequest: TCURequest {
    public typealias Response = ComputerUseIPCMessagesSendResult
    public var planID: String
    public var text: String?
}

public struct ComputerUseIPCMessagesSendResult: Codable, Sendable, Equatable {
    public var destinationKind: MessagesSendDestinationKind
    public var chatGUID: String?
    public var displayName: String
    public var participants: [MessagesParticipant]
    public var service: String?
    public var text: String?
    public var attachments: [MessagesSendAttachment]
    public var sentAt: Date
}

public enum MessagesActivityInterval: String, Codable, Sendable { case total, day, week, month, year }
public enum MessagesActivityChatType: String, Codable, Sendable { case direct, group }
public enum MessagesActivityBreakdown: String, Codable, Sendable { case overall, chat }
public enum MessagesActivityRank: String, Codable, Sendable { case total, sent, received }

public struct MessagesActivityRange: Codable, Sendable, Equatable {
    public var from: Date
    public var to: Date
}

public struct MessagesActivityCount: Codable, Sendable, Equatable {
    public var total: Int
    public var sent: Int
    public var received: Int
}

public struct MessagesOverallActivity: Codable, Sendable, Equatable {
    public var total: Int
    public var sent: Int
    public var received: Int
    public var countsByBucket: [MessagesActivityCount]
}

public struct MessagesChatActivity: Codable, Sendable, Equatable {
    public var guid: String
    public var displayName: String
    public var service: String
    public var type: MessagesActivityChatType
    public var participants: [String]
    public var total: Int
    public var sent: Int
    public var received: Int
    public var countsByBucket: [MessagesActivityCount]
}

public struct MessagesActivityResult: Codable, Sendable, Equatable {
    public var breakdown: MessagesActivityBreakdown
    public var range: MessagesActivityRange
    public var interval: MessagesActivityInterval
    public var timeZoneIdentifier: String
    public var buckets: [MessagesActivityRange]
    public var matchingChatCount: Int
    public var overallActivity: MessagesOverallActivity?
    public var chats: [MessagesChatActivity]?
    public var participants: [MessagesParticipantReference]?
    public var nextCursor: String?
}

public struct ComputerUseIPCMessagesCountActivityRequest: TCURequest {
    public typealias Response = MessagesActivityResult
    public var fromDate: Date?
    public var toDate: Date?
    public var interval: MessagesActivityInterval
    public var chatType: MessagesActivityChatType?
    public var chatGUIDs: [String]
    public var breakdown: MessagesActivityBreakdown
    public var rankBy: MessagesActivityRank
    public var chatLimit: Int
    public var cursor: String?
}

public struct MessagesImage: Codable, Sendable, Equatable {
    public var data: Data
    public var mimeType: String
    public var chatGUID: String
    public var chatDisplayName: String
}

public struct ComputerUseIPCMessagesReadImageRequest: TCURequest {
    public typealias Response = MessagesImage
    public var id: String
}

public struct ContactMatch: Codable, Sendable, Equatable {
    public var name: String
    public var handles: [String]
}

/// Contacts.framework lookup by name, phone or e-mail.
public struct TCUContactsSearchRequest: TCURequest {
    public typealias Response = [ContactMatch]
    public var query: String
    public var limit: Int
}

enum MessagesError {
    static let pending = ServiceError(.messagesPermissionsPending, "Waiting for permission to read Messages; call this tool again.")
    static let denied = ServiceError(.messagesPermissionsDenied,
                                     "Messages access was denied. Grant Full Disk Access to Other Mouse in System Settings.")
    static let timedOut = ServiceError(.messagesQueryTimedOut, "Messages query timed out.")
    static let ambiguous = ServiceError(.messagesAmbiguousDestination, "More than one chat matches; pass chat_guid.")
    static let planExpired = ServiceError(.messagesSendPlanUnavailable, "That send plan expired; prepare the message again.")
    static let unconfirmed = ServiceError(.messagesSendOutcomeUncertain,
                                          "Messages did not confirm the send; check the chat before retrying.")
    static func rateLimited(_ seconds: Int) -> ServiceError {
        ServiceError(.messagesSendRateLimited, "Sending is rate limited; retry after \(seconds) seconds.")
    }
    static func invalid(_ message: String) -> ServiceError { ServiceError(.messagesInvalidRequest, message) }
}
