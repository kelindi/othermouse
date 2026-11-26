import Foundation
import TCUProtocol

public enum SendDestination: Sendable, Equatable {
    case chat(guid: String)
    case handle(String)
}

/// The only code that actually sends. Production uses Apple Events to Messages; tests inject a recorder.
public protocol MessagesTransport: Sendable {
    func send(to destination: SendDestination, text: String?, files: [URL]) async throws
}

/// Calls AppleScript handlers with typed Apple Event parameters, so message text is never spliced into script
/// source (no quoting or injection issues). Runs on the main thread because NSAppleScript is not thread-safe.
public struct AppleScriptMessagesTransport: MessagesTransport {
    public init() {}

    private static let source = """
        on send_chat(chatID, body, paths)
            tell application id "com.apple.MobileSMS"
                set target to chat id chatID
                if body is not "" then send body to target
                repeat with p in paths
                    send (POSIX file (contents of p)) to target
                end repeat
            end tell
        end send_chat
        on send_handle(handleID, body, paths)
            tell application id "com.apple.MobileSMS"
                set target to participant handleID of (1st account whose service type = iMessage)
                if body is not "" then send body to target
                repeat with p in paths
                    send (POSIX file (contents of p)) to target
                end repeat
            end tell
        end send_handle
        """

    // Four-char codes from OpenScripting's ASRegistry.h / AEDataModel.h.
    private static let kASAppleScriptSuite: AEEventClass = 0x6173_6372  // 'ascr'
    private static let kASSubroutineEvent: AEEventID = 0x7073_6272     // 'psbr'
    private static let keyASSubroutineName: AEKeyword = 0x736E_616D    // 'snam'
    private static let keyDirectObject: AEKeyword = 0x2D2D_2D2D        // '----'

    public func send(to destination: SendDestination, text: String?, files: [URL]) async throws {
        let (handler, target): (String, String) = switch destination {
        case .chat(let guid): ("send_chat", guid)
        case .handle(let handle): ("send_handle", handle)
        }
        let paths = files.map(\.path)
        let failure: (code: Int, message: String)? = await MainActor.run {
            guard let script = NSAppleScript(source: Self.source) else { return (-1, "could not compile the send script") }
            let params = NSAppleEventDescriptor.list()
            params.insert(NSAppleEventDescriptor(string: target), at: 1)
            params.insert(NSAppleEventDescriptor(string: text ?? ""), at: 2)
            let list = NSAppleEventDescriptor.list()
            for (i, p) in paths.enumerated() { list.insert(NSAppleEventDescriptor(string: p), at: i + 1) }
            params.insert(list, at: 3)
            let event = NSAppleEventDescriptor(eventClass: Self.kASAppleScriptSuite, eventID: Self.kASSubroutineEvent,
                                               targetDescriptor: .currentProcess(), returnID: -1 /* kAutoGenerateReturnID */,
                                               transactionID: 0 /* kAnyTransactionID */)
            event.setDescriptor(NSAppleEventDescriptor(string: handler), forKeyword: Self.keyASSubroutineName)
            event.setParam(params, forKeyword: Self.keyDirectObject)
            var error: NSDictionary?
            script.executeAppleEvent(event, error: &error)
            guard let error else { return nil }
            return ((error[NSAppleScript.errorNumber] as? Int) ?? -1, (error[NSAppleScript.errorMessage] as? String) ?? "unknown error")
        }
        guard let failure else { return }
        if failure.code == -1743 {  // errAEEventNotPermitted: Automation permission for Messages denied
            throw MessagesError.invalid(
                "Other Mouse is not allowed to control Messages. Allow it in System Settings > Privacy & Security > Automation.")
        }
        throw MessagesError.invalid("Messages could not send the message: \(failure.message)")
    }
}
