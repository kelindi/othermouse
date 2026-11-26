import Foundation
import Security
import TCUProtocol

/// Service-owned consents: the forbidden-target override and the Computer History summarizer consent, kept where
/// other processes cannot edit them.
///
/// Release (Developer ID) builds keep it in one Keychain generic-password item whose ACL trusts only this service's
/// code signature, so another process reading or rewriting it gets a Keychain prompt. Dev builds (ad-hoc, Apple
/// Development) keep it in the service's defaults: a rebuild changes an ad-hoc signature and the Keychain would forget.
public final class ApprovalStore: @unchecked Sendable {
    public struct State: Codable, Equatable, Sendable {
        public var version = 1
        public var allowForbiddenTargets = false
        public var summarizer = false
        public init() {}
    }

    /// Where the state lives: `load` returns nil when nothing was ever stored.
    public struct Backend: Sendable {
        public var load: @Sendable () -> Data?
        public var save: @Sendable (Data) throws -> Void
        public init(load: @escaping @Sendable () -> Data?, save: @escaping @Sendable (Data) throws -> Void) {
            self.load = load; self.save = save
        }
    }

    public static let shared = ApprovalStore(backend: BuildIdentity.isRelease ? .keychain() : .defaults())

    private let backend: Backend
    private let lock = NSLock()
    private var cached: State?

    public init(backend: Backend) { self.backend = backend }

    public var state: State {
        lock.withLock {
            if let cached { return cached }
            let s = backend.load().flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
            cached = s
            return s
        }
    }

    public func update(_ change: (inout State) -> Void) throws {
        try lock.withLock {
            var s = cached ?? backend.load().flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
            change(&s)
            try backend.save(try JSONEncoder().encode(s))
            cached = s
        }
    }

}

// MARK: Backends

extension ApprovalStore.Backend {
    /// The service's own defaults domain (dev builds).
    public static func defaults(key: String = "TCUApprovals") -> Self {
        let d: @Sendable () -> UserDefaults = {
            Bundle.main.bundleIdentifier == "com.othermouse.app" ? .standard : UserDefaults(suiteName: "com.othermouse.app") ?? .standard
        }
        return Self(load: { d().data(forKey: key) }, save: { d().set($0, forKey: key) })
    }

    public static func memory(_ initial: Data? = nil) -> Self {
        final class Box: @unchecked Sendable { var data: Data?; init(_ d: Data?) { data = d } }
        let box = Box(initial)
        return Self(load: { box.data }, save: { box.data = $0 })
    }

    /// A login-keychain generic password readable without a prompt only by this process's signature (legacy ACL via
    /// `SecAccess`). Keychain UI is switched off around every call: an item this process is not trusted for (another
    /// process made it, e.g. `security add-generic-password -A`) fails to read instead of prompting, and counts as empty.
    public static func keychain(service: String = "com.othermouse.approvals", account: String = "approvals") -> Self {
        let query: @Sendable () -> [String: Any] = {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        }
        return Self(
            load: {
                var q = query()
                q[kSecReturnData as String] = true
                q[kSecMatchLimit as String] = kSecMatchLimitOne
                var out: CFTypeRef?
                let status = withoutKeychainUI { SecItemCopyMatching(q as CFDictionary, &out) }
                return status == errSecSuccess ? out as? Data : nil
            },
            save: { data in
                let status = withoutKeychainUI { () -> OSStatus in
                    let base = query()
                    let updated = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                    // An item we may not update (another process made it) is left alone; deleting it would
                    // need the user. Saving then fails and approvals stay as they were (the safe direction).
                    guard updated == errSecItemNotFound else { return updated }
                    var add = base
                    add[kSecValueData as String] = data
                    add[kSecAttrLabel as String] = "Other Mouse approvals"
                    if let access = ownAccess() { add[kSecAttrAccess as String] = access }
                    return SecItemAdd(add as CFDictionary, nil)
                }
                guard status == errSecSuccess else {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                                  userInfo: [NSLocalizedDescriptionKey: "Could not save approvals in the Keychain (\(status))."])
                }
            })
    }

    private static let uiLock = NSLock()
    /// `SecKeychainSetUserInteractionAllowed` is process-wide; `kSecUseAuthenticationUIFail` is not honored by the
    /// file-based keychain (a foreign item still prompts), so this is the switch that works.
    static func withoutKeychainUI<T>(_ body: () -> T) -> T {
        uiLock.withLock {
            var was: DarwinBoolean = true
            SecKeychainGetUserInteractionAllowed(&was)
            SecKeychainSetUserInteractionAllowed(false)
            defer { SecKeychainSetUserInteractionAllowed(was.boolValue) }
            return body()
        }
    }

    /// An access object whose only trusted application is the calling process.
    static func ownAccess() -> SecAccess? {
        var me: SecTrustedApplication?, access: SecAccess?
        guard SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me,
              SecAccessCreate("Other Mouse approvals" as CFString, [me] as CFArray, &access) == errSecSuccess else { return nil }
        return access
    }
}
