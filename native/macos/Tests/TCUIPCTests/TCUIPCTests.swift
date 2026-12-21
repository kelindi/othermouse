import Darwin
import Foundation
import Testing
@testable import TCUIPC
import TCUProtocol

struct EchoRequest: TCURequest {
    typealias Response = EchoResponse
    var text: String
    var sleepMilliseconds: Int?
}
struct EchoResponse: Codable, Sendable { var text: String }

private func makeServer(auth: PeerAuthenticator = PeerAuthenticator(allowAnySameUID: true)) throws -> IPCServer {
    // Short /tmp path: sun_path is 104 bytes and the chdir fallback is process-wide.
    let dir = "/tmp/tcu-t-\(UUID().uuidString.prefix(8))"
    let router = RequestRouter()
    router.register(EchoRequest.self) { req, _ in
        if let ms = req.sleepMilliseconds { try? await Task.sleep(for: .milliseconds(ms)) }
        return EchoResponse(text: req.text)
    }
    let server = IPCServer(socketPath: dir + "/ipc/tcu.sock", router: router, authenticator: auth)
    #expect(try server.start() == .started)
    return server
}

private func requestParams(_ type: String, _ request: [String: Any], deadlineMs: Int64? = nil) -> [String: Any] {
    var p: [String: Any] = ["clientApiVersion": TCUAPI.version, "requestType": type, "request": request,
                            "turnMetadata": NSNull()]
    if let deadlineMs { p["deadlineUnixMilliseconds"] = Int64(Date().timeIntervalSince1970 * 1000) + deadlineMs }
    return p
}

private func remoteError(_ body: () throws -> Any) -> IPCRemoteError? {
    do { _ = try body(); return nil } catch let e as IPCRemoteError { return e } catch { return nil }
}

@Test func framingRoundTrip() throws {
    var fds: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    defer { close(fds[0]); close(fds[1]) }
    let payload = Data(#"{"héllo":[1,2,3]}"#.utf8)
    #expect(Framing.frame(payload).prefix(4) == Data([UInt8(payload.count), 0, 0, 0]))
    #expect(Framing.write(fd: fds[0], payload))
    #expect(try Framing.read(fd: fds[1]) == payload)
}

@Test func socketAndLockPermissions() throws {
    let server = try makeServer()
    defer { server.stop() }
    var st = stat()
    #expect(lstat(server.socketPath, &st) == 0 && st.st_mode & 0o777 == 0o600)
    #expect(lstat((server.socketPath as NSString).deletingLastPathComponent, &st) == 0 && st.st_mode & 0o777 == 0o700)
    // Second instance on the same path sees the lock and backs off.
    let second = IPCServer(socketPath: server.socketPath, router: RequestRouter())
    #expect(try second.start() == .alreadyRunning)
}

@Test func pingAndVersionMismatch() throws {
    let server = try makeServer()
    defer { server.stop() }
    let client = try #require(IPCClient(path: server.socketPath))
    #expect(try client.ping() == TCUAPI.version)
    let err = remoteError { try client.call("ping", params: ["clientApiVersion": "Old-0"]) }
    #expect(err?.code == -10013)
    #expect(err?.message == "Incompatible client version Old-0; the service speaks TCUComputerUseIPC-1.")
    #expect(err?.name == "incompatibleClientVersion")
    #expect(remoteError { try client.call("nope", params: [:]) }?.code == -32601)
}

@Test func requestRoutingAndErrors() throws {
    let server = try makeServer()
    defer { server.stop() }
    let client = try #require(IPCClient(path: server.socketPath))
    #expect(try client.request(EchoRequest(text: "hi")).text == "hi")

    let unknown = remoteError { try client.call("request", params: requestParams("NoSuchRequest", [:])) }
    #expect(unknown?.code == -10003)
    #expect(unknown?.message == "Could not resolve request type NoSuchRequest")
    #expect(unknown?.name == "couldNotResolveRequestType")

    let invalid = remoteError { try client.call("request", params: requestParams("EchoRequest", ["nope": 1])) }
    #expect(invalid?.code == -10101)
    #expect(invalid?.message.hasPrefix("Invalid EchoRequest: ") == true)
}

@Test func deadlineExceeded() throws {
    let server = try makeServer()
    defer { server.stop() }
    let client = try #require(IPCClient(path: server.socketPath))
    let start = Date()
    let err = remoteError {
        try client.call("request", params: requestParams("EchoRequest", ["text": "slow", "sleepMilliseconds": 3000], deadlineMs: 200))
    }
    #expect(err?.code == -10100)
    #expect(err?.message == "Request deadline exceeded")
    #expect(Date().timeIntervalSince(start) < 2)
}

@Test func pipelinedRequestsAnsweredInOrder() throws {
    let server = try makeServer()
    defer { server.stop() }
    let client = try #require(IPCClient(path: server.socketPath))
    // First request is slow; the second must still come back second.
    for (id, text, ms) in [(1, "first", 300), (2, "second", 0)] {
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "method": "request",
            "params": requestParams("EchoRequest", ["text": text, "sleepMilliseconds": ms])])
        #expect(Framing.write(fd: client.fd, body))
    }
    for (id, text) in [(1, "first"), (2, "second")] {
        let reply = try JSONSerialization.jsonObject(with: Framing.read(fd: client.fd)) as! [String: Any]
        #expect(reply["id"] as? Int == id)
        #expect((reply["result"] as? [String: Any])?["text"] as? String == text)
    }
}

@Test func oversizeFrameClosesConnection() throws {
    let server = try makeServer()
    defer { server.stop() }
    let client = try #require(IPCClient(path: server.socketPath))
    var header = UInt32(TCUAPI.maxFrameBytes + 1).littleEndian
    #expect(write(client.fd, &header, 4) == 4)
    var tv = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(client.fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var byte: UInt8 = 0
    #expect(read(client.fd, &byte, 1) == 0) // EOF, not a reply
}

@Test func unauthenticatedPeerRejected() throws {
    // The test runner is neither our signed binary nor a trusted node ancestor.
    let auth = PeerAuthenticator(allowAnySameUID: false, trustedNodeFile: URL(fileURLWithPath: "/nonexistent"))
    let server = try makeServer(auth: auth)
    defer { server.stop() }
    let client = try #require(IPCClient(path: server.socketPath))
    let err = remoteError { try client.ping() }
    #expect(err?.code == -10000)
    #expect(err?.message == "Sender process is not authenticated")
}

@Test func kernelTeamRuleNeedsAValidTeamSignature() throws {
    // A socketpair's peer is this process: the test runner, ad-hoc signed or unsigned, so it has no Team ID.
    var fds: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    defer { close(fds[0]); close(fds[1]) }
    let token = try #require(PeerAuthenticator.auditToken(fd: fds[0]))
    #expect(PeerAuthenticator.auditTokenValue(token) != nil)
    #expect(!PeerAuthenticator.kernelSaysOurTeam(token, pid: getpid(), team: "UK725P3JT3"))
    #expect(!PeerAuthenticator.kernelSaysOurTeam(token, pid: getpid(), team: nil))
    #expect(!PeerAuthenticator.kernelSaysOurTeam(Data([1, 2, 3]), pid: getpid(), team: "UK725P3JT3"))
}

@Test func releaseBuildsIgnoreTheDevEscapeHatch() throws {
    let auth = PeerAuthenticator(allowAnySameUID: true, trustedNodeFile: URL(fileURLWithPath: "/nonexistent"), release: true)
    let server = try makeServer(auth: auth)
    defer { server.stop() }
    let client = try #require(IPCClient(path: server.socketPath))
    #expect(remoteError { try client.ping() }?.code == -10000)
}

@Test func processIntrospection() {
    #expect(PeerAuthenticator.parentPID(getpid()) == getppid())
    #expect(PeerAuthenticator.executablePath(getpid()) != nil)
    #expect(PeerAuthenticator.arguments(getpid()).first == CommandLine.arguments.first)
    #expect(PeerAuthenticator.isTcuEntryPoint("/x/packages/repl/dist/cli.js"))
    #expect(!PeerAuthenticator.isTcuEntryPoint("/usr/local/bin/node"))
    // A file merely named `tcu` is not the CLI; a `tcu` symlink to it is. Only the script argument counts.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-entry-\(UUID())")
    let cli = dir.appendingPathComponent("packages/repl/dist/cli.js")
    try? FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: cli.path, contents: Data())
    try? FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("tcu"), withDestinationURL: cli)
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(PeerAuthenticator.isTcuEntryPoint(dir.appendingPathComponent("tcu").path))
    #expect(!PeerAuthenticator.isTcuEntryPoint("/tmp/anything/tcu"))
    #expect(PeerAuthenticator.script(["node", "--flag", "/x/cli.js", "tcu"]) == "/x/cli.js")
    #expect(PeerAuthenticator.script(["node", "/tmp/evil.js", "tcu"]).map(PeerAuthenticator.isTcuEntryPoint) == false)
}

// MARK: Peer rule 1, same Team ID

@Test func teamRequirementOnlyForTeamIDs() {
    #expect(PeerAuthenticator.teamRequirement("UK725P3JT3") != nil)
    for bad in ["", "uk725p3jt3", "UK725P3JT", "UK725P3JT33", "UK725P3J\"3", "A\" or anchor apple generic"] {
        #expect(PeerAuthenticator.teamRequirement(bad) == nil)
    }
}

/// A team-signed app satisfies its own team's requirement and not another's (skipped when /Applications has none).
@Test func teamRequirementMatchesOnlyTheSigner() throws {
    let quick = SecCSFlags(rawValue: kSecCSDoNotValidateResources)
    func signedApp(_ url: URL) -> (SecStaticCode, String)? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code, let team = PeerAuthenticator.teamIdentifier(of: code) else { return nil }
        return (code, team)
    }
    let (code, team): (SecStaticCode, String)
    if let path = ProcessInfo.processInfo.environment["TCU_TEST_SIGNED_APP"] {
        // A release check must fail if its requested candidate cannot be inspected.
        (code, team) = try #require(signedApp(URL(fileURLWithPath: path)))
    } else {
        // Choose a Developer ID Application fixture independently of the team rule.
        var anchor: SecRequirement?
        try #require(SecRequirementCreateWithString("anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" as CFString, [], &anchor) == errSecSuccess)
        let apple = try #require(anchor)
        let apps = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: "/Applications"),
                                                              includingPropertiesForKeys: nil)
        guard let app = apps.lazy.filter({ $0.pathExtension == "app" }).compactMap(signedApp).first(where: {
            SecStaticCodeCheckValidity($0.0, quick, apple) == errSecSuccess
        }) else { return }
        (code, team) = app
    }
    #expect(SecStaticCodeCheckValidity(code, quick, PeerAuthenticator.teamRequirement(team)) == errSecSuccess)
    let other = team == "ABCDE12345" ? "ZYXWV98765" : "ABCDE12345"
    #expect(SecStaticCodeCheckValidity(code, quick, PeerAuthenticator.teamRequirement(other)) != errSecSuccess)
}

/// The live path: the peer's audit token resolves to running code, which another team's requirement rejects.
@Test func peerFromAuditTokenFailsForeignTeam() throws {
    var fds: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    defer { close(fds[0]); close(fds[1]) }
    let token = try #require(PeerAuthenticator.auditToken(fd: fds[0]))
    let code = try #require(PeerAuthenticator.guestCode(token))
    let foreign = try #require(PeerAuthenticator.teamRequirement("ABCDE12345"))
    #expect(SecCodeCheckValidity(code, [], foreign) != errSecSuccess)
}
