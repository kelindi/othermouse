import Foundation

/// Fetch only the task explicitly addressed to this authenticated host and conversation.
public struct TCUSpatialClaimRequest: TCURequest {
    public typealias Response = TCUSpatialClaimResult
    public init() {}
}
public struct TCUSpatialClaimResult: Codable, Sendable, Equatable {
    public let task: String?
    public let revision: UUID?
    public init(task: String? = nil, revision: UUID? = nil) {
        self.task = task; self.revision = revision
    }
}
