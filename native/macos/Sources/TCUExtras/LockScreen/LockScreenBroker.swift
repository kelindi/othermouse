import Darwin
import Foundation
import Security

/// The socket the SecurityAgent plug-in asks: one `{"type":"authorize"}\n` per connection,
/// answered `{"allow":true|false}\n`. Peers that are not Apple's SecurityAgent/authorizationhost always get false.
final class LockScreenBroker: @unchecked Sendable {
    /// Every process that loads authorization plug-ins on macOS 14–26 (identifiers read with `codesign -dv`).
    static let securityAgentRequirement = "anchor apple and (identifier \"com.apple.SecurityAgent\" or "
        + "identifier \"com.apple.SecurityAgentHelper.arm64\" or identifier \"com.apple.SecurityAgentHelper.x86_64\" or "
        + "identifier \"com.apple.authorizationhost\" or identifier \"com.apple.authorizationhosthelper.arm64\" or "
        + "identifier \"com.apple.authorizationhosthelper.x86_64\")"

    let path: String
    private let verifyPeer: @Sendable (Int32) -> Bool
    private let authorize: @Sendable () -> Bool
    private var fd: Int32 = -1

    init(path: String, verifyPeer: @escaping @Sendable (Int32) -> Bool = LockScreenBroker.isSecurityAgent,
         authorize: @escaping @Sendable () -> Bool) {
        self.path = path; self.verifyPeer = verifyPeer; self.authorize = authorize
    }

    var isRunning: Bool { fd >= 0 }

    /// Binds (replacing a stale socket of ours), makes it connectable by SecurityAgent (0666) and serves on a thread.
    func start() throws {
        guard fd < 0 else { return }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(s); throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        var st = stat()
        if lstat(path, &st) == 0 && st.st_uid == getuid() && (st.st_mode & S_IFMT) == S_IFSOCK { unlink(path) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o666) == 0, listen(s, 8) == 0 else {
            let e = errno
            close(s)
            throw POSIXError(.init(rawValue: e) ?? .EIO)
        }
        fd = s
        Thread.detachNewThread { [self] in serve(s) }
    }

    func stop() {
        guard fd >= 0 else { return }
        shutdown(fd, SHUT_RDWR)   // wakes the blocked accept()
        close(fd)
        unlink(path)
        fd = -1
    }

    private func serve(_ listener: Int32) {
        while true {
            let c = accept(listener, nil, nil)
            if c < 0 { if errno == EINTR { continue } else { return } }
            handle(c)
            close(c)
        }
    }

    private func handle(_ c: Int32) {
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var line: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 256)
        while !line.contains(0x0A) && line.count < 4096 {
            let n = buffer.withUnsafeMutableBytes { recv(c, $0.baseAddress, $0.count, 0) }
            guard n > 0 else { return }
            line += buffer[..<n]
        }
        let request = line.split(separator: 0x0A).first.flatMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        // Peer check first so a stranger never consumes an attempt.
        let allow = request?["type"] as? String == "authorize" && verifyPeer(c) && authorize()
        let reply = Array((allow ? #"{"allow":true}"# : #"{"allow":false}"#).utf8) + [0x0A]
        _ = reply.withUnsafeBytes { send(c, $0.baseAddress, $0.count, 0) }
    }

    static func isSecurityAgent(_ fd: Int32) -> Bool { peer(fd, satisfies: securityAgentRequirement) }

    static func peer(_ fd: Int32, satisfies requirementText: String) -> Bool {
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) == 0 else { return false }
        let attrs = [kSecGuestAttributeAudit: Data(bytes: &token, count: Int(len))] as CFDictionary
        var code: SecCode?, requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
