import TCUProtocol

/// Registers the Messages and Contacts handlers.
enum ExtrasMessages {
    static func register(into router: RequestRouter, service: MessagesService = MessagesService()) {
        router.register(ComputerUseIPCMessagesFindChatsRequest.self) { try await service.findChats($0, deadline: $1.deadline) }
        router.register(ComputerUseIPCMessagesSearchChatsRequest.self) { try await service.searchChats($0, deadline: $1.deadline) }
        router.register(ComputerUseIPCMessagesReadMessagesRequest.self) { try await service.readMessages($0, deadline: $1.deadline) }
        router.register(ComputerUseIPCMessagesSearchMessagesRequest.self) { try await service.searchMessages($0, deadline: $1.deadline) }
        router.register(ComputerUseIPCMessagesCountActivityRequest.self) { try await service.countActivity($0, deadline: $1.deadline) }
        router.register(ComputerUseIPCMessagesReadImageRequest.self) { try await service.readImage($0, deadline: $1.deadline) }
        router.register(ComputerUseIPCMessagesPrepareSendRequest.self) { try await service.prepareSend($0, deadline: $1.deadline) }
        router.register(ComputerUseIPCMessagesCommitSendRequest.self) { req, _ in try await service.commitSend(req) }
        router.register(TCUContactsSearchRequest.self) { req, _ in try await service.searchContacts(req) }
    }
}
