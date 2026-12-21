import CryptoKit
import Darwin
import Foundation
import os

/// `log stream --predicate 'subsystem == "com.othermouse.app" && category == "chrome"'` follows the Chrome status.
let chromeLog = Logger(subsystem: "com.othermouse.app", category: "chrome")

/// Where the Other Mouse extension is installed, read from Chrome's own files so it works with Chrome closed:
/// `Local State` lists the profiles and their names, each profile's `Secure Preferences` (unpacked extensions) or
/// `Preferences` holds the extension's entry. An entry without a `path` is what Chrome leaves behind after a removal.
/// Chrome writes these files lazily (up to ~10 s after a change), so a just-finished setup can lag here.
enum ChromeProfiles {
    enum State: Equatable, Sendable { case missing, off, on }

    struct Profile: Equatable, Identifiable, Sendable {
        /// The profile's folder in the user data dir ("Default", "Profile 3"): what `--profile-directory` takes.
        let directory: String
        /// The name Chrome shows for it ("Work").
        let name: String
        var state: State
        var id: String { directory }
    }

    /// The user data dir of the Chrome that setup drives (`ChromeSetup.bundleID`), home-relative.
    static func userDataDir(bundleID: String) -> String {
        let folder = [
            "com.google.Chrome.beta": "Google/Chrome Beta", "com.google.Chrome.canary": "Google/Chrome Canary",
            "com.google.chrome.for.testing": "Google/Chrome for Testing", "org.chromium.Chromium": "Chromium",
        ][bundleID] ?? "Google/Chrome"
        return "Library/Application Support/\(folder)"
    }

    /// Chrome's id for an extension with a `key` in its manifest: the first 32 hex digits of sha256(DER public key),
    /// digits 0-f mapped to a-p (extensionIdFromKey in packages/browser/src/native-host/install.ts).
    static func extensionID(extensionDir: URL) -> String? {
        guard let data = try? Data(contentsOf: extensionDir.appendingPathComponent("manifest.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = manifest["key"] as? String, let der = Data(base64Encoded: key) else { return nil }
        let hex = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined().prefix(32)
        return String(hex.map { Character(UnicodeScalar(UInt8(97) + UInt8(Int(String($0), radix: 16)!))) })
    }

    /// The profiles in `Local State` (Default first, then by folder number) with the extension's state in each.
    static func scan(userData: URL, extensionID: String) -> [Profile] {
        guard let state = json(userData.appendingPathComponent("Local State")),
              let cache = (state["profile"] as? [String: Any])?["info_cache"] as? [String: Any] else { return [] }
        return cache.keys.sorted(by: folderOrder).map { dir in
            let name = ((cache[dir] as? [String: Any])?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? dir
            return Profile(directory: dir, name: name, state: extensionState(userData.appendingPathComponent(dir), id: extensionID))
        }
    }

    /// The profile Chrome last had in front (`Local State` profile.last_used), if it still exists.
    static func lastUsed(userData: URL) -> String? {
        guard let p = json(userData.appendingPathComponent("Local State"))?["profile"] as? [String: Any],
              let dir = p["last_used"] as? String, (p["info_cache"] as? [String: Any])?[dir] != nil else { return nil }
        return dir
    }

    static func extensionState(_ profile: URL, id: String) -> State {
        for file in ["Secure Preferences", "Preferences"] {
            guard let root = json(profile.appendingPathComponent(file)),
                  let entry = ((root["extensions"] as? [String: Any])?["settings"] as? [String: Any])?[id] as? [String: Any],
                  entry["path"] != nil else { continue }
            let reasons = entry["disable_reasons"] as? [Any] ?? []
            let legacyOff = (entry["state"] as? Int) == 0  // Chrome before disable_reasons
            return reasons.isEmpty && !legacyOff ? .on : .off
        }
        return .missing
    }

    /// The connector's sockets that accept a connection right now (a file alone can be left by a killed host).
    static func liveHostSockets(dir: String, firefox: Bool = false) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return Set(names.filter { $0.hasPrefix("ff-") == firefox && $0.hasSuffix(".sock") && accepts(dir + "/" + $0) })
    }

    // MARK: helpers

    private static func json(_ url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// "Default", then "Profile 1", "Profile 2", "Profile 10" (numerically), then anything else by name.
    private static func folderOrder(_ a: String, _ b: String) -> Bool {
        func key(_ s: String) -> (Int, Int, String) {
            if s == "Default" { return (0, 0, s) }
            if s.hasPrefix("Profile "), let n = Int(s.dropFirst(8)) { return (1, n, s) }
            return (2, 0, s)
        }
        return key(a) < key(b)
    }

    private static func accepts(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes + [0]) }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }
}

/// Calls `onChange` on the main queue soon after Chrome writes `Local State` or a profile's preferences (a profile
/// added or removed, the extension loaded, removed, turned on or off). Chrome writes them a second or two after the
/// change, atomically (a temp file renamed over), so the folder is watched, not the files.
final class ChromeFilesWatcher {
    private final class Box { let onChange: () -> Void; init(_ f: @escaping () -> Void) { onChange = f } }
    private var stream: FSEventStreamRef?
    private let box: Box

    init(userData: URL, onChange: @escaping () -> Void) {
        box = Box(onChange)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            let relevant = list.prefix(count).contains { path in
                let name = (path as NSString).lastPathComponent
                return name == "Local State" || name.hasSuffix("Preferences")
            }
            guard relevant else { return }
            chromeLog.info("Chrome saved its profile files")
            Unmanaged<Box>.fromOpaque(info).takeUnretainedValue().onChange()
        }
        stream = FSEventStreamCreate(nil, callback, &context, [userData.path] as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes))
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
