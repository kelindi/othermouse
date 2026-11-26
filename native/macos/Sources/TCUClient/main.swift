import Foundation
import TCUIPC
import TCUProtocol

// Small CLI over the socket: ping, status, turn-ended, lockscreen install|uninstall|status, desks (DeskText.cliCommand).
let usage = "usage: TCUClient ping | status | turn-ended <json> [--previous-notify <cmd…>] | lockscreen install|uninstall|status"
    + " | \(DeskText.cliCommand) [list | here <app> | back <app>]\n"
let args = Array(CommandLine.arguments.dropFirst())

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func printJSON(_ object: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    print(String(decoding: data, as: UTF8.self))
}

/// Runs a process and returns its exit status, passing stdio through.
@discardableResult
func run(_ path: String, _ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    do { try process.run() } catch { return 127 }
    process.waitUntilExit()
    return process.terminationStatus
}

switch args.first {
case "--version":
    print(TCUAPI.version)

case "ping":
    do {
        let client = try IPCClient.connect(launch: true)
        printJSON(["serverApiVersion": try client.ping()])
    } catch { fail("\(error)") }

case "status":
    // Never launches the driver.
    guard let client = try? IPCClient.connect(launch: false) else {
        printJSON(["running": false])
        exit(1)
    }
    do {
        let version = try client.ping()
        let perms = try client.request(TCUPermissionsStatusRequest(prompt: false), timeout: 5)
        printJSON(["running": true, "serverApiVersion": version,
                   "accessibility": perms.accessibility, "screenRecording": perms.screenRecording])
    } catch { fail("\(error)") }

case "turn-ended":
    // Codex CLI `notify` hook: argv JSON {"type":"agent-turn-complete","thread-id","turn-id",…}. Never launches the
    // driver, prints nothing, always exits 0.
    var rest = Array(args.dropFirst())
    var previousNotify: [String] = []
    if let i = rest.firstIndex(of: "--previous-notify") {
        previousNotify = Array(rest[(i + 1)...])
        rest = Array(rest[..<i])
    }
    let payload = rest.first ?? "{}"
    let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] ?? [:]
    let thread = (json["thread-id"] ?? json["thread_id"] ?? json["session_id"]) as? String
    let turn = (json["turn-id"] ?? json["turn_id"]) as? String
    if let thread, let client = try? IPCClient.connect(launch: false) {
        _ = try? client.request(ComputerUseIPCTurnEndedRequest(threadID: thread, turnID: turn), timeout: 2)
    }
    if let command = previousNotify.first {
        let path = command.contains("/") ? command : "/usr/bin/env"
        let argv = (command.contains("/") ? [] : [command]) + previousNotify.dropFirst() + [payload]
        run(path, argv)
    }
    exit(0)

case "lockscreen":
    let verb = args.dropFirst().first ?? ""
    guard ["install", "uninstall", "status"].contains(verb) else { fail(usage, code: 2) }
    let script = Bundle.main.executableURL!.resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/lockscreen/tcu-lockscreen.sh").path
    guard FileManager.default.isExecutableFile(atPath: script) else {
        if verb == "status" { print("not installed"); exit(0) }
        fail("Lock-screen support is not bundled with this build of Other Mouse.")
    }
    if verb == "status" { exit(run(script, ["status"])) }
    // Install/uninstall rewrite the authorization database, so they need an admin prompt.
    let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    exit(run("/usr/bin/osascript", ["-e", "do shell script quoted form of \"\(escaped)\" & \" \(verb)\" with administrator privileges"]))

case DeskText.cliCommand:
    // The desks and their apps as JSON; `here` / `back` move a desk app (pid, bundle id or name). Never launches the driver.
    let verb = args.dropFirst().first ?? "list"
    guard let client = try? IPCClient.connect(launch: false) else { fail("Other Mouse is not running.") }
    do {
        let status: TCUDeskStatus
        switch verb {
        case "list": status = try client.request(TCUDeskListRequest(), timeout: 5)
        case "here", "back":
            guard let app = args.dropFirst(2).first else { fail(usage, code: 2) }
            status = try client.request(TCUDeskMoveAppRequest(app: app, to: verb == "here" ? .here : .back), timeout: 10)
        default: fail(usage, code: 2)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(status), as: UTF8.self))
    } catch { fail("\(error)") }

default:
    fail(usage, code: 2)
}
