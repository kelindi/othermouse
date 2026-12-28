import AppKit
import Darwin
import TCUProtocol

/// Tells every running `tcu mcp` host (run registry: `~/.tcu/run/<pid>.json`) about a user stop or resume
/// over its control socket, so it aborts its running js cell and refuses app and browser commands.
public enum HostNotifier {
    public static func broadcast(_ method: String, runDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".tcu/run")) {
        let files = (try? FileManager.default.contentsOfDirectory(at: runDir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let socket = record["controlSocket"] as? String else { continue }
            DispatchQueue.global().async { send(method, to: socket) }
        }
    }

    /// Only the host that supplied the frame can resolve its opaque tab ticket.
    public static func revealTab(pid: Int32, ticket: UUID) async -> Bool {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tcu/run/\(pid).sock").path
        return await Task.detached {
            send("revealPreview", to: path, params: ["ticket": ticket.uuidString.lowercased()])
        }.value
    }

    /// One framed JSON-RPC call with a 1 s receive timeout.
    @discardableResult
    static func send(_ method: String, to path: String, params: [String: String] = [:]) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < 104 else { return false }  // run sockets live in ~/.tcu/run, well under sun_path
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes + [0]) }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
        guard ok, let body = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]) else {
            return false
        }
        var length = UInt32(body.count).littleEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        let sent = frame.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == frame.count
        guard sent else { return false }
        var size: UInt32 = 0
        guard recv(fd, &size, 4, MSG_WAITALL) == 4 else { return false }
        let count = Int(UInt32(littleEndian: size))
        guard (1...65536).contains(count) else { return false }
        var reply = Data(count: count)
        guard reply.withUnsafeMutableBytes({ recv(fd, $0.baseAddress, count, MSG_WAITALL) }) == count,
              let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return false }
        return object["result"] != nil && object["error"] == nil
    }
}
