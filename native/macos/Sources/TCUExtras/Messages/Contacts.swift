import Contacts
import Foundation
import TCUProtocol

/// Names for Messages handles, and contact search (`TCUContactsSearchRequest`).
public protocol ContactDirectory: Sendable {
    /// The contact name for a phone number or e-mail handle, or nil (also when Contacts access is missing).
    func name(for handle: String) -> String?
    func search(_ query: String, limit: Int) throws -> [ContactMatch]
}

enum Handles {
    /// Comparison key: e-mails lowercased; phone numbers by their last 10 digits (so +1 555… matches (555) …).
    static func key(_ handle: String) -> String {
        let h = handle.trimmingCharacters(in: .whitespaces)
        if h.contains("@") { return h.lowercased() }
        let digits = h.filter(\.isASCIIDigit)
        return digits.count >= 7 ? String(digits.suffix(10)) : h.lowercased()
    }

    /// A string the user typed that is already a phone number or e-mail, normalized for Messages.
    static func literal(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.contains("@"), !t.contains(" ") { return t.lowercased() }
        let allowed = Set("+0123456789 ()-.")
        guard !t.isEmpty, t.allSatisfy(allowed.contains), t.filter(\.isASCIIDigit).count >= 3 else { return nil }
        return (t.hasPrefix("+") ? "+" : "") + t.filter(\.isASCIIDigit)
    }
}

private extension Character { var isASCIIDigit: Bool { isASCII && isNumber } }

/// Contacts.framework. Reads never block on permission: without access, handles simply have no names.
public final class SystemContacts: ContactDirectory, @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String: String] = [:]
    private var loadedAt: Date?
    private static var keys: [CNKeyDescriptor] { [
        CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor,
    ] }

    public init() {}

    public func name(for handle: String) -> String? {
        lock.withLock {
            if loadedAt.map({ -$0.timeIntervalSinceNow > 300 }) ?? true { reload() }
            return names[Handles.key(handle)]
        }
    }

    private func reload() {
        loadedAt = Date()
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return }
        var map: [String: String] = [:]
        let request = CNContactFetchRequest(keysToFetch: Self.keys)
        try? CNContactStore().enumerateContacts(with: request) { contact, _ in
            guard let name = Self.displayName(contact) else { return }
            for handle in Self.handles(contact) { map[Handles.key(handle)] = map[Handles.key(handle)] ?? name }
        }
        names = map
    }

    public func search(_ query: String, limit: Int) throws -> [ContactMatch] {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: break
        case .notDetermined:
            CNContactStore().requestAccess(for: .contacts) { _, _ in }
            throw MessagesError.pending
        default:
            throw MessagesError.invalid(
                "Contacts access was denied. Allow Other Mouse in System Settings > Privacy & Security > Contacts.")
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        let predicate: NSPredicate
        if q.contains("@") {
            predicate = CNContact.predicateForContacts(matchingEmailAddress: q)
        } else if Handles.literal(q) != nil {
            predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: q))
        } else {
            predicate = CNContact.predicateForContacts(matchingName: q)
        }
        let contacts = try CNContactStore().unifiedContacts(matching: predicate, keysToFetch: Self.keys)
        return contacts.prefix(max(0, limit)).compactMap { c in
            Self.displayName(c).map { ContactMatch(name: $0, handles: Self.handles(c)) }
        }
    }

    private static func displayName(_ c: CNContact) -> String? {
        let full = CNContactFormatter.string(from: c, style: .fullName) ?? ""
        let name = full.isEmpty ? c.organizationName : full
        return name.isEmpty ? nil : name
    }

    private static func handles(_ c: CNContact) -> [String] {
        c.phoneNumbers.map(\.value.stringValue) + c.emailAddresses.map { $0.value as String }
    }
}
