import Darwin
import Foundation
import TCUProtocol

/// Socket helpers and the 4-byte little-endian length framing.
public enum Framing {
    public enum ReadError: Error { case closed, oversize(UInt32) }

    public static func frame(_ payload: Data) -> Data {
        var length = UInt32(payload.count).littleEndian
        var out = Data(bytes: &length, count: 4)
        out.append(payload)
        return out
    }

    /// Reads one frame. Throws `.closed` on EOF/error and `.oversize` when the header exceeds the cap
    /// (the caller then closes the connection without reading the body).
    public static func read(fd: Int32, maxBytes: Int = TCUAPI.maxFrameBytes) throws -> Data {
        let header = try readExactly(fd: fd, count: 4)
        let length = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        if Int(length) > maxBytes { throw ReadError.oversize(length) }
        return try readExactly(fd: fd, count: Int(length))
    }

    public static func write(fd: Int32, _ payload: Data) -> Bool {
        let bytes = frame(payload)
        return bytes.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    static func readExactly(fd: Int32, count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + offset, count - offset) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw ReadError.closed }
            offset += n
        }
        return data
    }
}

enum UnixSocket {
    static func make() -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var on: Int32 = 1
        if fd >= 0 { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) }
        return fd
    }

    /// Runs `body` with a sockaddr_un for `path`. sun_path is 104 bytes, so long paths are reached by
    /// chdir-ing to the directory and using the bare file name. chdir is process-wide;
    /// callers are startup/CLI code, fine until something multithreaded binds long paths.
    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var name = path
        var savedCwd: String?
        if path.utf8.count >= 104 {
            savedCwd = FileManager.default.currentDirectoryPath
            chdir((path as NSString).deletingLastPathComponent)
            name = (path as NSString).lastPathComponent
        }
        defer { if let savedCwd { chdir(savedCwd) } }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            let bytes = Array(name.utf8.prefix(103))
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    static func connect(path: String) -> Int32? {
        let fd = make()
        guard fd >= 0 else { return nil }
        let rc = withAddress(path) { Darwin.connect(fd, $0, $1) }
        if rc != 0 { close(fd); return nil }
        return fd
    }
}
