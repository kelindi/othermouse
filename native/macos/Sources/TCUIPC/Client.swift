import Darwin
import Foundation
import TCUProtocol

/// A JSON-RPC error object returned by the driver.
public struct IPCRemoteError: Error, CustomStringConvertible, Sendable {
    public var code: Int
    public var message: String
    public var name: String?
    public var description: String { message }
}

public struct IPCClientError: Error, CustomStringConvertible, Sendable {
    public var description: String
}

/// Small blocking client for TCUClient and tests.
public final class IPCClient {
    public let fd: Int32
    private var nextID = 1

    public init?(path: String = IPCPaths.socketPath) {
        guard let fd = UnixSocket.connect(path: path) else { return nil }
        self.fd = fd
    }

    deinit { Darwin.close(fd) }

    /// Connects and pings for 250 ms; when `launch` is set and that fails, opens the driver app and
    /// retries for 5 s.
    public static func connect(path: String = IPCPaths.socketPath, launch: Bool,
                               ownerPID: Int32 = getpid()) throws -> IPCClient {
        if let client = attempt(path: path, for: 0.25) { return client }
        var tried = path
        if launch {
            tried = launchDriver(ownerPID: ownerPID)
            if let client = attempt(path: path, for: 5) { return client }
        }
        throw IPCClientError(description: "\(unavailable) (Tried \(tried).)")
    }

    /// The error when the driver can't be reached (driver.ts DRIVER_UNAVAILABLE says the same).
    public static let unavailable = "Other Mouse isn't running. Open Other Mouse (in Applications) and finish setup — "
        + "Accessibility and Screen Recording."

    static func attempt(path: String, for seconds: TimeInterval) -> IPCClient? {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if let client = IPCClient(path: path), (try? client.ping(timeout: 1)) == TCUAPI.version { return client }
            usleep(100_000)
        } while Date() < end
        return nil
    }

    /// `open -g -j -a <first existing app>` or `open -g -j -b com.othermouse.app`.
    @discardableResult
    static func launchDriver(ownerPID: Int32) -> String {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [env["TCU_DRIVER_APP"], home + "/Applications/Other Mouse.app", "/Applications/Other Mouse.app"].compactMap { $0 }
        var args = ["-g", "-j"]
        if let app = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            args += ["-a", app]
        } else {
            args += ["-b", "com.othermouse.app"]
        }
        args += ["--args", "--owner-pid", String(ownerPID)]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = args
        try? process.run()
        process.waitUntilExit()
        return args[3]  // the app, or the bundle id
    }

    /// Sends one JSON-RPC call and returns `result`; throws `IPCRemoteError` for an error reply.
    public func call(_ method: String, params: [String: Any], timeout: TimeInterval = 125) throws -> Any {
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let id = nextID
        nextID += 1
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        guard Framing.write(fd: fd, body) else { throw IPCClientError(description: "write failed") }
        let reply: Data
        do { reply = try Framing.read(fd: fd) } catch { throw IPCClientError(description: "connection closed") }
        guard let obj = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw IPCClientError(description: "bad reply")
        }
        if let error = obj["error"] as? [String: Any] {
            throw IPCRemoteError(code: error["code"] as? Int ?? 0, message: error["message"] as? String ?? "",
                                 name: (error["data"] as? [String: Any])?["name"] as? String)
        }
        return obj["result"] ?? NSNull()
    }

    public func ping(timeout: TimeInterval = 5) throws -> String {
        let result = try call("ping", params: ["clientApiVersion": TCUAPI.version], timeout: timeout)
        return (result as? [String: Any])?["serverApiVersion"] as? String ?? ""
    }

    public func request<R: TCURequest>(_ request: R, turn: TurnMetadata? = nil,
                                       timeout: TimeInterval = 120) throws -> R.Response {
        var params: [String: Any] = [
            "clientApiVersion": TCUAPI.version,
            "requestType": R.typeName,
            "request": try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)),
            "deadlineUnixMilliseconds": Int64((Date().timeIntervalSince1970 + timeout) * 1000),
        ]
        params["turnMetadata"] = try turn.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) } ?? NSNull()
        let result = try call("request", params: params, timeout: timeout + 5)
        let data = try JSONSerialization.data(withJSONObject: result, options: .fragmentsAllowed)
        return try JSONDecoder().decode(R.Response.self, from: data)
    }
}
