import Foundation

/// Wire contract shared by every target.
public enum TCUAPI {
    /// Echoed by `ping`; a mismatch is rejected with `incompatibleClientVersion`.
    public static let version = "TCUComputerUseIPC-1"
    public static let maxFrameBytes = 8 * 1024 * 1024
}

/// A request type. `typeName` is the bare Swift type name and is what travels as `requestType`.
public protocol TCURequest: Codable, Sendable {
    associatedtype Response: Codable & Sendable
}

extension TCURequest {
    public static var typeName: String { String(describing: Self.self) }
}

/// `turnMetadata` in the `request` params. Keys are snake_case on the wire.
public struct TurnMetadata: Codable, Sendable, Equatable {
    public var threadID: String?
    public var sessionID: String?
    public var turnID: String?
    public var callID: String?
    public var model: String?
    public var turnStartedAtUnixMs: Int64?

    public init(threadID: String? = nil, sessionID: String? = nil, turnID: String? = nil,
                callID: String? = nil, model: String? = nil, turnStartedAtUnixMs: Int64? = nil) {
        self.threadID = threadID; self.sessionID = sessionID; self.turnID = turnID
        self.callID = callID; self.model = model; self.turnStartedAtUnixMs = turnStartedAtUnixMs
    }

    /// The conversation key used for sessions, Esc stops and lock-screen leases.
    public var conversationID: String? { threadID ?? sessionID }

    enum CodingKeys: String, CodingKey {
        case threadID = "thread_id", sessionID = "session_id", turnID = "turn_id", callID = "call_id"
        case model, turnStartedAtUnixMs = "turn_started_at_unix_ms"
    }
}

/// The target app after the policy gate resolved (and, for observation requests, launched) it.
public struct ResolvedApp: Sendable, Equatable {
    public var pid: Int32
    public var bundleIdentifier: String
    public var appPath: String
    public var displayName: String
    /// The conversation whose session this is (set by the gate); carried into `ref` for the overlay.
    public var session: String?
    public init(pid: Int32, bundleIdentifier: String, appPath: String, displayName: String, session: String? = nil) {
        self.pid = pid; self.bundleIdentifier = bundleIdentifier; self.appPath = appPath; self.displayName = displayName
        self.session = session
    }
    public var ipcApp: ComputerUseIPCApp { ComputerUseIPCApp(pid: pid, bundleIdentifier: bundleIdentifier, appPath: appPath) }
    public var ref: AppRef { AppRef(pid: pid, bundleIdentifier: bundleIdentifier, session: session) }
}

public struct RequestContext: Sendable {
    public var connectionID: UUID?
    public var senderPID: Int32
    public var turn: TurnMetadata?
    public var deadline: Date?
    /// Set by the gate for app-targeting requests; nil otherwise.
    public var app: ResolvedApp?
    /// Internal-only marker for an observation following an already-dispatched
    /// action. RequestContext is not decoded from the wire.
    public private(set) var isPostActionObservation = false

    public func forPostActionObservation() -> RequestContext {
        var copy = self
        copy.isPostActionObservation = true
        return copy
    }

    public init(senderPID: Int32, turn: TurnMetadata? = nil, deadline: Date? = nil, app: ResolvedApp? = nil) {
        self.senderPID = senderPID; self.turn = turn; self.deadline = deadline; self.app = app
    }
}

/// JSON-RPC `error.code` values.
public enum ServerErrorCode: Int, Sendable, CaseIterable {
    case senderProcessNotAuthenticated = -10000
    case couldNotGetRequestData = -10001
    case couldNotGetRequestTypeName = -10002
    case couldNotResolveRequestType = -10003
    case unknownError = -10005
    case appNotAllowed = -10006
    case runningApplicationNotFound = -10007
    case accessibilityError = -10008
    case permissionsNotGranted = -10009
    case invalidApp = -10010
    case noActiveSession = -10011
    case userStoppedSession = -10012
    case incompatibleClientVersion = -10013
    case permissionsPending = -10014
    case ambiguousApp = -10018
    case screenLocked = -10020
    case turnEnded = -10021
    case messagesPermissionsPending = -10022
    case messagesPermissionsDenied = -10023
    case messagesQueryTimedOut = -10024
    case messagesInvalidRequest = -10025
    case messagesAmbiguousDestination = -10026
    case messagesSendPlanUnavailable = -10027
    case messagesSendOutcomeUncertain = -10028
    case messagesSendRateLimited = -10029
    case calendarPermissionsPending = -10030
    case calendarPermissionsDenied = -10031
    case calendarInvalidRequest = -10032
    case requestDeadlineExceeded = -10100
    case invalidRequest = -10101
}

/// The only error type a handler should throw; the IPC layer maps it to a JSON-RPC error object.
public struct ServiceError: Error, Sendable, Equatable {
    public var code: ServerErrorCode
    public var message: String
    public init(_ code: ServerErrorCode, _ message: String) { self.code = code; self.message = message }
}

public typealias RawHandler = @Sendable (Data, RequestContext) async throws -> Data

/// requestType -> handler table. Each library exposes `register(into:)`; TCUService composes them.
public final class RequestRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [String: RawHandler] = [:]
    /// Runs before every handler: resolves the target app, enforces session/Esc/turn/lock state and
    /// returns the context the handler sees. Set once by TCUService from TCUPolicy.
    public var gate: (@Sendable (String, Data, RequestContext) async throws -> RequestContext)?

    public init() {}

    public func register<R: TCURequest>(_ type: R.Type,
                                        _ handler: @escaping @Sendable (R, RequestContext) async throws -> R.Response) {
        let raw: RawHandler = { data, ctx in
            let request: R
            do { request = try JSONDecoder().decode(R.self, from: data) } catch {
                throw ServiceError(.invalidRequest, "Invalid \(R.typeName): \(error)")
            }
            return try JSONEncoder().encode(try await handler(request, ctx))
        }
        lock.withLock { handlers[R.typeName] = raw }
    }

    public var registeredTypeNames: [String] { lock.withLock { handlers.keys.sorted() } }

    public func handle(typeName: String, request: Data, context: RequestContext) async throws -> Data {
        guard let handler = lock.withLock({ handlers[typeName] }) else {
            throw ServiceError(.couldNotResolveRequestType, "Could not resolve request type \(typeName)")
        }
        let gated = try await gate?(typeName, request, context) ?? context
        return try await handler(request, gated)
    }
}
