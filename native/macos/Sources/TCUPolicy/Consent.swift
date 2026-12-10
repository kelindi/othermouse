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

    /// One framed JSON-RPC call, reply read with a 1 s timeout and ignored.
    @discardableResult
    static func send(_ method: String, to path: String) -> Bool {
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
        guard ok, let body = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": [:]]) else {
            return false
        }
        var length = UInt32(body.count).littleEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        let sent = frame.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == frame.count
        var reply = [UInt8](repeating: 0, count: 256)
        _ = read(fd, &reply, reply.count)
        return sent
    }
}
