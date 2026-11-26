import AppKit
import Darwin
import TCUProtocol

/// The service's own yes/no confirmations. Each is a native card the user must click;
/// Esc, the request deadline or closing it mean no.
public enum Consent {
    /// Who is asking, from the sender's process tree ("An agent in Ghostty").
    public static func requester(pid: Int32) -> String {
        AgentHosts.label(agent: nil, host: AgentHosts.apps(of: pid).first)
    }

    /// Computer History is about to start recording because a client asked over IPC.
    public static func recording(_ feature: String, detail: String, pid: Int32, deadline: Date?) async -> Bool {
        let who = requester(pid: pid)
        return await ConsentPanel.confirm(title: feature,
                                          question: "Let \(who.prefix(1).lowercased() + who.dropFirst()) start \(feature)?",
                                          detail: detail, requester: nil, allow: "Start", deadline: deadline)
    }

    /// The History summarizer pipes recorded activity to an agent CLI (`claude -p`, `codex exec`, …): off until the
    /// user turns it on here. Stored in the service-owned store.
    public static func summarizer(enable: Bool?, pid: Int32, store: ApprovalStore = .shared, deadline: Date?) async -> Bool {
        if enable == false { try? store.update { $0.summarizer = false } }
        if store.state.summarizer || enable != true { return store.state.summarizer }
        let ok = await ConsentPanel.confirm(
            title: "Computer History",
            question: "Send your recorded activity to an agent CLI to write memories?",
            detail: "Every few minutes Other Mouse would pass what it recorded (apps, windows, typed and on-screen text) "
                + "to claude, codex or opencode on this Mac, which may send it to its model provider.",
            requester: requester(pid: pid), allow: "Turn on", deadline: deadline)
        if ok { try? store.update { $0.summarizer = true } }
        return ok
    }

    /// `defaults write com.othermouse.app AllowForbiddenTargets -bool YES|NO` asks; the store decides. YES needs the user's
    /// click on a card; NO applies at once. The defaults key is removed either way, so it cannot linger as a lever.
    public static func forbiddenOverrideIfRequested(store: ApprovalStore = .shared, deadline: Date?) async {
        let defaults = Bundle.main.bundleIdentifier == "com.othermouse.app" ? UserDefaults.standard : UserDefaults(suiteName: "com.othermouse.app")
        guard let defaults, let wanted = defaults.object(forKey: "AllowForbiddenTargets") as? Bool else { return }
        defaults.removeObject(forKey: "AllowForbiddenTargets")
        if !wanted || store.state.allowForbiddenTargets {
            try? store.update { $0.allowForbiddenTargets = wanted }
            return
        }
        let ok = await ConsentPanel.confirm(
            title: "Terminals and agent apps",
            question: "Let agents use terminals, code editors and agent apps?",
            detail: "From a terminal or an agent app, an agent can run any command on this Mac. The app hosting the asking "
                + "agent stays off-limits.", allow: "Allow", deadline: deadline)
        if ok { try? store.update { $0.allowForbiddenTargets = true } }
    }
}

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
