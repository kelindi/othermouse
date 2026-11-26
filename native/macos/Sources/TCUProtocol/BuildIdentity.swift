import Foundation
import Security

/// Who signed the running service. A **release** build is signed with a Developer ID Application
/// certificate (what `make dmg` ships); it ignores every development escape hatch (`TCU_IPC_ALLOW_ANY_SAME_UID`,
/// `trusted-node.json`) and keeps its consents (`ApprovalStore`) in the Keychain. Ad-hoc and Apple Development builds
/// are dev builds.
public enum BuildIdentity {
    /// Team ID of the running code; nil for ad-hoc and unsigned builds.
    public static let team: String? = {
        guard let me = selfStaticCode() else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(me, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }()

    /// Signed with a Developer ID Application certificate (Apple's own requirement for one).
    public static let isRelease: Bool = {
        var me: SecCode?, req: SecRequirement?
        let text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
            + "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        guard team != nil, SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req else { return false }
        return SecCodeCheckValidity(me, [], req) == errSecSuccess
    }()

    static func selfStaticCode() -> SecStaticCode? {
        var me: SecCode?, staticMe: SecStaticCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &staticMe) == errSecSuccess else { return nil }
        return staticMe
    }
}
