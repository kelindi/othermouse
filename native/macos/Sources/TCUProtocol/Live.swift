import Foundation

/// Live commands never create an app session. A caller must observe the app in the current turn first.
public struct TCULiveRequest: TCURequest {
    public typealias Response = TCULiveResult
    public enum Operation: String, Codable, Sendable { case begin, observe, changed, press, advance, appleChoice, applePlan }
    public let app: String
    public let session: UUID
    public let operation: Operation
    public let images: Bool?
    public let nativeButtons: Bool?
    public let displayContext: Bool?
    public let previews: Bool?
    public let revision: String?
    public let index: Int?
    public let label: String?
    public let goal: String?
    public let options: [String]?
    public init(app: String, session: UUID, operation: Operation, images: Bool? = nil,
                revision: String? = nil, index: Int? = nil, label: String? = nil, nativeButtons: Bool? = nil,
                goal: String? = nil, options: [String]? = nil, displayContext: Bool? = nil, previews: Bool? = nil) {
        self.previews = previews
        self.displayContext = displayContext
        self.goal = goal; self.options = options
        self.app = app; self.session = session; self.operation = operation; self.images = images
        self.revision = revision; self.index = index; self.label = label; self.nativeButtons = nativeButtons
    }
}

/// Cleanup remains possible when the policy gate has just revoked access.
public struct TCULiveCloseRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public let session: UUID
    public init(session: UUID) { self.session = session }
}

/// Visible part of the authorized window on a display, normalized to window bounds.
public struct LiveDisplay: Codable, Sendable {
    public let id: UInt32
    public let x, y, width, height, scale: Double
    public init?(id: UInt32, window: CGRect, display: CGRect, scale: Double) {
        let clip = window.intersection(display)
        guard !window.isEmpty, !clip.isEmpty, scale.isFinite, scale > 0 else { return nil }
        self.id = id
        self.scale = scale
        x = (clip.minX - window.minX) / window.width
        y = (clip.minY - window.minY) / window.height
        width = clip.width / window.width
        height = clip.height / window.height
    }
}

public struct LivePreview: Codable, Sendable {
    public let display: LiveDisplay
    public let jpeg: String
    public init(display: LiveDisplay, jpeg: String) {
        self.display = display
        self.jpeg = jpeg
    }
}

public struct TCULiveResult: Codable, Sendable {
    public var previews: [LivePreview]?
    public var displays: [LiveDisplay]?
    public var windowID: UInt32?
    public var revision: String?
    public var fingerprint: String?
    public var options: [String]?
    public var image: String?
    public var selected: [String]?
    public var changed: Bool?
    public var rejectedBeforePress: Bool?
    public init() {}
}

/// Ordinary actions may run concurrently as before. A live session needs an exclusive writer.
public final class AppWriters: @unchecked Sendable {
    public static let shared = AppWriters()
    private let lock = NSLock()
    private var ordinary: [Int32: Int] = [:]
    private var live: [Int32: UUID] = [:]
    public init() {}
    public func acquire(_ pid: Int32, session: UUID? = nil) throws {
        try lock.withLock {
            guard live[pid] == nil, session == nil || ordinary[pid] == nil else {
                throw ServiceError(.invalidRequest, "App busy. End the current action or live session first.")
            }
            if let session { live[pid] = session } else { ordinary[pid, default: 0] += 1 }
        }
    }
    public func release(_ pid: Int32, session: UUID? = nil) {
        lock.withLock {
            if let session {
                if live[pid] == session { live[pid] = nil }
            } else if let count = ordinary[pid] {
                ordinary[pid] = count > 1 ? count - 1 : nil
            }
        }
    }
}
