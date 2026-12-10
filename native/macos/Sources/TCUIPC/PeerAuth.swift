import Darwin
import Foundation
import Security
import TCUProtocol

/// Peer authentication for the driver socket.
public struct PeerAuthenticator: Sendable {
    /// `TCU_IPC_ALLOW_ANY_SAME_UID=1` in the driver's environment (development only).
    public var allowAnySameUID: Bool
    /// `~/Library/Application Support/tcu/trusted-node.json`.
    public var trustedNodeFile: URL
    /// Release (Developer ID) builds ignore both escape hatches above: only our own signature or our team's counts.
    public var release: Bool

    public init(allowAnySameUID: Bool = ProcessInfo.processInfo.environment["TCU_IPC_ALLOW_ANY_SAME_UID"] == "1",
                trustedNodeFile: URL = IPCPaths.supportDirectory.appendingPathComponent("trusted-node.json"),
                release: Bool = BuildIdentity.isRelease) {
        self.allowAnySameUID = allowAnySameUID
        self.trustedNodeFile = trustedNodeFile
        self.release = release
    }

    public func authenticate(fd: Int32, pid: Int32) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { return false }
        if allowAnySameUID && !release { return true }
        if let token = PeerAuthenticator.auditToken(fd: fd),
           PeerAuthenticator.signatureMatchesOurs(token) || PeerAuthenticator.signedByOurTeam(token)
            || PeerAuthenticator.kernelSaysOurTeam(token, pid: pid) { return true }
        return !release && hasTrustedNodeAncestor(pid: pid)
    }

    // MARK: 1. code signature

    static func auditToken(fd: Int32) -> Data? {
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) == 0 else { return nil }
        return Data(bytes: &token, count: Int(len))
    }

    /// Designated requirements of our own executables (TCUService and TCUClient beside us). For a real
    /// identity they name the signer; for ad-hoc builds they pin each binary's cdhash, which is why the
    /// sibling's requirement is needed too.
    nonisolated(unsafe) static let ownRequirements: [SecRequirement] = {
        guard let dir = Bundle.main.executableURL?.deletingLastPathComponent() else { return [] }
        return ["TCUService", "TCUClient"].compactMap { name in
            var code: SecStaticCode?, req: SecRequirement?
            let url = dir.appendingPathComponent(name) as CFURL
            guard SecStaticCodeCreateWithPath(url, [], &code) == errSecSuccess, let code,
                  SecCodeCopyDesignatedRequirement(code, [], &req) == errSecSuccess else { return nil }
            return req
        }
    }()

    static func guestCode(_ token: Data) -> SecCode? {
        var code: SecCode?
        let attrs = [kSecGuestAttributeAudit: token] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess else { return nil }
        return code
    }

    static func signatureMatchesOurs(_ token: Data) -> Bool {
        guard let code = guestCode(token) else { return false }
        return ownRequirements.contains { SecCodeCheckValidity(code, [], $0) == errSecSuccess }
    }

    // MARK: 1b. same Team ID (the bundled `othermouse` CLI, other host apps such as Sage)

    /// Team ID this service is signed with; nil for ad-hoc and unsigned builds, which then rely on rules 1 and 2.
    nonisolated(unsafe) static let ownTeam: String? = {
        var me: SecCode?, staticMe: SecStaticCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &staticMe) == errSecSuccess, let staticMe else { return nil }
        return teamIdentifier(of: staticMe)
    }()

    nonisolated(unsafe) static let ownTeamRequirement: SecRequirement? = ownTeam.flatMap(teamRequirement)

    public static func teamIdentifier(of code: SecStaticCode) -> String? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// `anchor apple generic and certificate leaf[subject.OU] = "<team>"`: any code Apple issued `team` a certificate
    /// for (Developer ID, Apple Development, App Store). Nil unless `team` looks like a Team ID (10 of A-Z0-9).
    public static func teamRequirement(_ team: String) -> SecRequirement? {
        guard team.count == 10, team.allSatisfy({ ("A"..."Z").contains($0) || ("0"..."9").contains($0) }) else { return nil }
        var req: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"" as CFString
        guard SecRequirementCreateWithString(text, [], &req) == errSecSuccess else { return nil }
        return req
    }

    static func signedByOurTeam(_ token: Data) -> Bool {
        guard let req = ownTeamRequirement, let code = guestCode(token) else { return false }
        return SecCodeCheckValidity(code, [], req) == errSecSuccess
    }

    // MARK: 1c. our team, as the kernel recorded it at launch

    /// Rules 1 and 1b check the peer against its executable on disk. After an in-place update (Sparkle replaces the
    /// bundle) an agent host started from the old build has no file left, so Security cannot even look it up. The
    /// kernel still holds the signature it validated at exec: valid, not ad-hoc, and our Team ID (which AMFI ties
    /// to the signing certificate) is the same rule as 1b without the disk.
    static func kernelSaysOurTeam(_ token: Data, pid: Int32, team: String? = ownTeam) -> Bool {
        guard let team, teamRequirement(team) != nil, var audit = auditTokenValue(token) else { return false }
        var flags: UInt32 = 0
        guard csops_audittoken(pid, csOpsStatus, &flags, MemoryLayout<UInt32>.size, &audit) == 0,
              flags & csValid != 0, flags & csAdhoc == 0 else { return false }
        // CS_OPS_TEAMID writes an 8-byte blob header (magic, length) and then the NUL-terminated Team ID.
        var buf = [UInt8](repeating: 0, count: 8 + 64)
        guard csops_audittoken(pid, csOpsTeamID, &buf, buf.count, &audit) == 0 else { return false }
        return String(decoding: buf.dropFirst(8).prefix { $0 != 0 }, as: UTF8.self) == team
    }

    static func auditTokenValue(_ token: Data) -> audit_token_t? {
        guard token.count == MemoryLayout<audit_token_t>.size else { return nil }
        return token.withUnsafeBytes { $0.loadUnaligned(as: audit_token_t.self) }
    }

    static let csOpsStatus: UInt32 = 0, csOpsTeamID: UInt32 = 14
    static let csValid: UInt32 = 0x1, csAdhoc: UInt32 = 0x2

    // MARK: 2. trusted node ancestor

    func hasTrustedNodeAncestor(pid: Int32) -> Bool {
        guard let data = try? Data(contentsOf: trustedNodeFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let paths = obj["paths"] as? [String], !paths.isEmpty else { return false }
        let trusted = Set(paths.map { ($0 as NSString).resolvingSymlinksInPath })
        var current = pid
        for _ in 0..<16 {
            guard current > 1 else { return false }
            if let exe = PeerAuthenticator.executablePath(current),
               trusted.contains((exe as NSString).resolvingSymlinksInPath),
               PeerAuthenticator.script(PeerAuthenticator.arguments(current)).map(PeerAuthenticator.isTcuEntryPoint) == true {
                return true
            }
            guard let parent = PeerAuthenticator.parentPID(current), parent != current else { return false }
            current = parent
        }
        return false
    }

    /// The script node runs: the first argument after the executable that is not an option.
    static func script(_ argv: [String]) -> String? {
        argv.dropFirst().first { !$0.hasPrefix("-") }
    }

    /// The tcu CLI itself, after resolving symlinks (an installed `tcu` bin links to it); a file merely named `tcu`
    /// does not count.
    static func isTcuEntryPoint(_ arg: String) -> Bool {
        (arg as NSString).resolvingSymlinksInPath.hasSuffix("packages/repl/dist/cli.js")
    }

    public static func parentPID(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
    }

    public static func executablePath(_ pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// argv via `KERN_PROCARGS2`: int argc, exec path, NUL padding, then argc NUL-terminated strings.
    public static func arguments(_ pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = buf.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }          // exec path
        while i < size && buf[i] == 0 { i += 1 }          // padding
        var args: [String] = []
        while args.count < argc && i < size {
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }
}

/// `<sys/codesign.h>` (libsystem_kernel): code-signing state the kernel keeps for a process, checked against its
/// audit token so a recycled pid cannot answer for it.
@_silgen_name("csops_audittoken")
private func csops_audittoken(_ pid: pid_t, _ ops: UInt32, _ useraddr: UnsafeMutableRawPointer?, _ usersize: Int,
                              _ token: UnsafeMutablePointer<audit_token_t>?) -> Int32
