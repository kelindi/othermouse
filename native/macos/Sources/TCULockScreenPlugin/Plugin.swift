// SecurityAgent authorization mechanism "TCULockScreen:allow".
//
// The installer adds a right `com.othermouse.lockscreen.allow` (class evaluate-mechanisms, this one mechanism) as the
// first of two alternatives (k-of-n 1) of `system.login.screensaver`; the stock `use-login-window-ui` stays second.
// So this mechanism can only ever ADD a way in: when it answers Deny, the normal password path still runs.
//
// Allow iff the TCU driver, verified by the cdhash recorded at install time, says an unlock attempt it started
// is pending. Every error, timeout or surprise is Deny.
import Darwin
import Foundation
import Security

/// Written by `tcu-lockscreen.sh install` (root:wheel 0644): `{cdhash: <hex>, socketPath: <path>}`.
let configPath = "/Library/Application Support/TCU/driver.plist"
let timeoutSeconds = 2

// AuthorizationPlugin.h is not imported into Swift, so its two structs are read and written by offset
// (64-bit layout: UInt32 version, 4 bytes padding, then function pointers).
typealias SetResultFn = @convention(c) (OpaquePointer?, UInt32) -> OSStatus
typealias PluginDestroyFn = @convention(c) (OpaquePointer?) -> OSStatus
typealias MechanismCreateFn = @convention(c) (OpaquePointer?, OpaquePointer?, UnsafePointer<CChar>?,
                                              UnsafeMutablePointer<OpaquePointer?>?) -> OSStatus
typealias MechanismFn = @convention(c) (OpaquePointer?) -> OSStatus

let resultAllow: UInt32 = 0   // kAuthorizationResultAllow
let resultDeny: UInt32 = 1    // kAuthorizationResultDeny

nonisolated(unsafe) var setResult: SetResultFn?

/// The interface table handed to SecurityAgent; lives for the life of the process.
nonisolated(unsafe) let interface: UnsafeMutableRawPointer = {
    let p = UnsafeMutableRawPointer.allocate(byteCount: 48, alignment: 8)
    p.storeBytes(of: UInt32(0), as: UInt32.self)   // kAuthorizationPluginInterfaceVersion
    p.storeBytes(of: pluginDestroy, toByteOffset: 8, as: PluginDestroyFn.self)
    p.storeBytes(of: mechanismCreate, toByteOffset: 16, as: MechanismCreateFn.self)
    p.storeBytes(of: mechanismInvoke, toByteOffset: 24, as: MechanismFn.self)
    p.storeBytes(of: mechanismNoop, toByteOffset: 32, as: MechanismFn.self)   // MechanismDeactivate
    p.storeBytes(of: mechanismNoop, toByteOffset: 40, as: MechanismFn.self)   // MechanismDestroy
    return p
}()

let pluginDestroy: PluginDestroyFn = { _ in noErr }
// The mechanism ref IS the engine ref; the mechanism has no other state.
let mechanismCreate: MechanismCreateFn = { _, engine, _, out in
    out?.pointee = engine
    return noErr
}
let mechanismInvoke: MechanismFn = { engine in
    let allowed = authorize(configPath: configPath)
    return setResult?(engine, allowed ? resultAllow : resultDeny) ?? OSStatus(errAuthorizationInternal)
}
let mechanismNoop: MechanismFn = { _ in noErr }

@_cdecl("AuthorizationPluginCreate")
public func AuthorizationPluginCreate(_ callbacks: UnsafeRawPointer?, _ outPlugin: UnsafeMutablePointer<OpaquePointer?>?,
                                      _ outInterface: UnsafeMutablePointer<UnsafeRawPointer?>?) -> OSStatus {
    guard let callbacks, let outPlugin, let outInterface else { return OSStatus(errAuthorizationInternal) }
    setResult = callbacks.load(fromByteOffset: 8, as: SetResultFn.self)
    outPlugin.pointee = OpaquePointer(interface)   // any non-null token; we keep no per-plugin state
    outInterface.pointee = UnsafeRawPointer(interface)
    return noErr
}

/// One broker round trip. Exported so tests can drive it with their own config (the mechanism always uses
/// `configPath`). True only on `{"allow":true}` from a peer whose code has the recorded cdhash.
@_cdecl("tcu_lockscreen_authorize")
public func authorize(configPath: UnsafePointer<CChar>) -> Bool { authorize(configPath: String(cString: configPath)) }

func authorize(configPath: String) -> Bool {
    guard let config = NSDictionary(contentsOfFile: configPath),
          let cdhash = config["cdhash"] as? String, cdhash.count == 40 || cdhash.count == 64,
          cdhash.allSatisfy(\.isHexDigit),
          let socketPath = config["socketPath"] as? String else { return false }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: pathBytes) }
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0, peerHasCDHash(fd: fd, cdhash: cdhash) else { return false }

    let request = Array(#"{"type":"authorize"}"#.utf8) + [0x0A]
    guard request.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == request.count else { return false }
    var reply: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 256)
    while !reply.contains(0x0A) && reply.count < 4096 {
        let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        guard n > 0 else { return false }
        reply += buffer[..<n]
    }
    guard let line = reply.split(separator: 0x0A).first,
          let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { return false }
    return object["allow"] as? Bool == true
}

/// The socket's peer (the process that bound it) must be running code with exactly this cdhash.
func peerHasCDHash(fd: Int32, cdhash: String) -> Bool {
    var token = audit_token_t()
    var len = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) == 0 else { return false }
    let attrs = [kSecGuestAttributeAudit: Data(bytes: &token, count: Int(len))] as CFDictionary
    var code: SecCode?, requirement: SecRequirement?
    guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code,
          SecRequirementCreateWithString("cdhash H\"\(cdhash.lowercased())\"" as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return false }
    return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
}
