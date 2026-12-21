import Darwin
import Foundation
import TCUProtocol

public enum IPCPaths {
    /// `~/Library/Application Support/tcu`.
    public static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/tcu")
    }

    /// `$TCU_DRIVER_SOCKET` or `~/Library/Application Support/tcu/ipc/tcu.sock`.
    public static var socketPath: String {
        if let env = ProcessInfo.processInfo.environment["TCU_DRIVER_SOCKET"], !env.isEmpty { return env }
        return supportDirectory.appendingPathComponent("ipc/tcu.sock").path
    }
}

/// Unix-socket JSON-RPC 2.0 server. One thread per connection; requests on a
/// connection are handled serially in arrival order.
public final class IPCServer: @unchecked Sendable {
    public enum StartResult: Sendable { case started, alreadyRunning }
    public struct StartError: Error, CustomStringConvertible { public var description: String }

    public let socketPath: String
    let router: RequestRouter
    let authenticator: PeerAuthenticator
    /// Called on connect/disconnect with the new client count, and with the same count on each request.
    public var onActivity: (@Sendable (_ clients: Int) -> Void)?

    public var onDisconnect: (@Sendable (UUID) -> Void)?
    private let lock = NSLock()
    private var clients = 0
    private var lockFD: Int32 = -1
    private var listenFD: Int32 = -1

    public init(socketPath: String = IPCPaths.socketPath, router: RequestRouter,
                authenticator: PeerAuthenticator = PeerAuthenticator()) {
        self.socketPath = socketPath; self.router = router; self.authenticator = authenticator
    }

    public var clientCount: Int { lock.withLock { clients } }

    public func start() throws -> StartResult {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: (dir as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        if mkdir(dir, 0o700) != 0 && errno != EEXIST { throw StartError(description: "mkdir \(dir): \(String(cString: strerror(errno)))") }
        var st = stat()
        guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else {
            throw StartError(description: "socket directory has unsafe permissions")
        }

        lockFD = open(socketPath + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw StartError(description: "cannot open lock file: \(String(cString: strerror(errno)))") }
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            close(lockFD); lockFD = -1
            return .alreadyRunning
        }

        if lstat(socketPath, &st) == 0 {
            guard st.st_uid == getuid() else { throw StartError(description: "socket has unexpected owner") }
            unlink(socketPath) // we hold the lock, so whatever is there is stale
        }

        let fd = UnixSocket.make()
        guard fd >= 0 else { throw StartError(description: "socket(): \(String(cString: strerror(errno)))") }
        guard UnixSocket.withAddress(socketPath, { bind(fd, $0, $1) }) == 0 else {
            close(fd); throw StartError(description: "bind \(socketPath): \(String(cString: strerror(errno)))")
        }
        chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else { close(fd); throw StartError(description: "listen: \(String(cString: strerror(errno)))") }
        listenFD = fd

        let thread = Thread { [self] in acceptLoop(fd) }
        thread.name = "tcu.ipc.accept"
        thread.start()
        return .started
    }

    /// Closes the listening socket and releases the single-instance lock.
    public func stop() {
        if listenFD >= 0 { shutdown(listenFD, SHUT_RDWR); close(listenFD); listenFD = -1; unlink(socketPath) }
        if lockFD >= 0 { close(lockFD); lockFD = -1 }
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let thread = Thread { [self] in serve(client) }
            thread.name = "tcu.ipc.conn"
            thread.start()
        }
    }

    private func changeClients(_ delta: Int) {
        let count = lock.withLock { clients += delta; return clients }
        onActivity?(count)
    }

    private func serve(_ fd: Int32) {
        changeClients(1)
        let connection = UUID()
        defer { close(fd); changeClients(-1); onDisconnect?(connection) }
        var pid: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        let gotPID = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0
        let authenticated = gotPID && authenticator.authenticate(fd: fd, pid: pid)
        while true {
            guard let frame = try? Framing.read(fd: fd) else { return } // EOF, error, or oversize: close
            onActivity?(clientCount)
            let (reply, closeAfter) = handle(frame, authenticated: authenticated, senderPID: pid, connectionID: connection)
            guard Framing.write(fd: fd, reply), !closeAfter else { return }
        }
    }

    // MARK: JSON-RPC

    /// Handles one decoded frame and returns the reply bytes. Internal for tests.
    func handle(_ frame: Data, authenticated: Bool, senderPID: Int32, connectionID: UUID? = nil) -> (Data, Bool) {
        guard let message = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
            return (Self.rpcError(id: NSNull(), code: -32700, message: "Parse error"), false)
        }
        guard let id = message["id"], Self.isValidID(id) else {
            return (Self.rpcError(id: NSNull(), code: -32600, message: "Invalid Request"), false)
        }
        guard authenticated else {
            return (Self.error(id: id, ServiceError(.senderProcessNotAuthenticated, "Sender process is not authenticated")), true)
        }
        let params = message["params"] as? [String: Any] ?? [:]
        let method = message["method"] as? String
        if method == "ping" || method == "request" {
            let client = params["clientApiVersion"] as? String ?? ""
            if client != TCUAPI.version {
                return (Self.error(id: id, ServiceError(.incompatibleClientVersion,
                    "Incompatible client version \(client); the service speaks \(TCUAPI.version).")), false)
            }
        }
        switch method {
        case "ping":
            return (Self.result(id: id, Data(#"{"serverApiVersion":"\#(TCUAPI.version)"}"#.utf8)), false)
        case "close":
            return (Self.result(id: id, Data("{}".utf8)), true)
        case "request":
            return (handleRequest(id: id, params: params, senderPID: senderPID, connectionID: connectionID), false)
        default:
            return (Self.rpcError(id: id, code: -32601, message: "Method not found"), false)
        }
    }

    private func handleRequest(id: Any, params: [String: Any], senderPID: Int32, connectionID: UUID?) -> Data {
        guard let typeName = params["requestType"] as? String else {
            return Self.error(id: id, ServiceError(.couldNotGetRequestTypeName, "Could not get request type name"))
        }
        guard let requestObject = params["request"], !(requestObject is NSNull),
              let requestData = try? JSONSerialization.data(withJSONObject: requestObject, options: .fragmentsAllowed) else {
            return Self.error(id: id, ServiceError(.couldNotGetRequestData, "Could not get request data"))
        }
        var turn: TurnMetadata?
        if let meta = params["turnMetadata"], !(meta is NSNull) {
            // Some clients send the metadata as a JSON string.
            let metaData = (meta as? String).map { Data($0.utf8) }
                ?? (try? JSONSerialization.data(withJSONObject: meta, options: .fragmentsAllowed))
            turn = metaData.flatMap { try? JSONDecoder().decode(TurnMetadata.self, from: $0) }
        }
        let deadline = (params["deadlineUnixMilliseconds"] as? NSNumber)
            .map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        var scoped = RequestContext(senderPID: senderPID, turn: turn, deadline: deadline)
        scoped.connectionID = connectionID
        let context = scoped

        let outcome = Self.runWithDeadline(deadline) { [router] in
            try await router.handle(typeName: typeName, request: requestData, context: context)
        }
        switch outcome {
        case .success(let data):
            let reply = Self.result(id: id, data)
            if reply.count > TCUAPI.maxFrameBytes {
                return Self.error(id: id, ServiceError(.unknownError, "Response exceeds maximum frame size"))
            }
            return reply
        case .failure(let error):
            if let serviceError = error as? ServiceError { return Self.error(id: id, serviceError) }
            let text = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            return Self.error(id: id, ServiceError(.unknownError, text))
        }
    }

    /// Runs `work` on the cooperative pool and blocks this connection thread until it finishes or the
    /// deadline passes; on deadline the task is cancelled and left to finish in the background.
    static func runWithDeadline(_ deadline: Date?, _ work: @escaping @Sendable () async throws -> Data) -> Result<Data, Error> {
        final class Box: @unchecked Sendable { var result: Result<Data, Error>?; let done = DispatchSemaphore(value: 0) }
        let box = Box()
        let task = Task {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
            box.done.signal()
        }
        let timeout: DispatchTime = deadline.map { .now() + max(0, $0.timeIntervalSinceNow) } ?? .distantFuture
        if box.done.wait(timeout: timeout) == .timedOut {
            task.cancel()
            return .failure(ServiceError(.requestDeadlineExceeded, "Request deadline exceeded"))
        }
        return box.result!
    }

    static func isValidID(_ id: Any) -> Bool {
        if id is String { return true }
        if let n = id as? NSNumber { return CFGetTypeID(n) != CFBooleanGetTypeID() }
        return false
    }

    static func idJSON(_ id: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed)) ?? Data("null".utf8)
    }

    static func result(id: Any, _ result: Data) -> Data {
        var out = Data(#"{"jsonrpc":"2.0","id":"#.utf8)
        out.append(idJSON(id))
        out.append(Data(#","result":"#.utf8))
        out.append(result)
        out.append(Data("}".utf8))
        return out
    }

    static func error(id: Any, _ error: ServiceError) -> Data {
        errorObject(id: id, ["code": error.code.rawValue, "message": error.message,
                             "data": ["name": String(describing: error.code)]])
    }

    static func rpcError(id: Any, code: Int, message: String) -> Data {
        errorObject(id: id, ["code": code, "message": message])
    }

    private static func errorObject(id: Any, _ error: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "error": error])) ?? Data()
    }
}
