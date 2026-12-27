import AppKit
import Foundation

/// A configured, exact private Dot recipient. The caller cannot supply a
/// different number at send time. No phone numbers are shipped in source.
struct SpatialDotDestination: Codable, Equatable {
    let recipient:String
    var isValid:Bool { recipient.range(of:"^\\+[1-9][0-9]{7,14}$",options:.regularExpression) != nil }
    var masked:String { "••••" + recipient.suffix(4) }
}
@MainActor public final class SpatialDotRoute: ObservableObject {
    public static let shared=SpatialDotRoute()
    typealias Transport = @Sendable (String,String) async throws -> Void
    private var transport:Transport?
    private var lastAttempt=Date.distantPast
    @Published private(set) var inFlight=false
    @Published private(set) var destination:SpatialDotDestination?
    private let config:URL
    private convenience init() {
        let name = Bundle.main.bundleIdentifier == "local.othermouse.spatial-preview" ? "Spatial Review Preview" : "Spatial Review"
        self.init(config:FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Other Mouse/"+name,isDirectory:true).appendingPathComponent("dot-route.json"))
    }
    init(config:URL) { self.config=config; refresh() }
    public func install(send:@escaping @Sendable (String,String) async throws -> Void) { transport=send; refresh() }
    func refresh() {
        let fm=FileManager.default
        guard let attrs=try? fm.attributesOfItem(atPath:config.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let mode=(attrs[.posixPermissions] as? NSNumber)?.uint16Value,mode & 0o077 == 0,
              let data=try? Data(contentsOf:config),let d=try? JSONDecoder().decode(SpatialDotDestination.self,from:data),d.isValid else {
            destination=nil; return
        }
        if destination != d { destination=d }
    }
    var available:Bool { transport != nil && destination != nil }
    var label:String { "Dot · iMessage" + (destination.map { " " + $0.masked } ?? "") }
    enum Result { case submitted, unavailable, tooLong, unconfirmed }
    func send(prompt:String,id:UUID,completion:@escaping @MainActor @Sendable (Result)->Void) {
        // Refresh private configuration on every user click, but never accept
        // a recipient supplied by the message contents.
        refresh()
        guard let d=destination,let transport,!inFlight,Date().timeIntervalSince(lastAttempt)>3 else { completion(.unavailable); return }
        let body="Other Mouse request "+id.uuidString+"\n"+prompt
        guard !prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,body.count<=8000 else { completion(.tooLong); return }
        inFlight=true;lastAttempt=Date()
        Task { @MainActor in
            do {
                try await transport(d.recipient,body)
                inFlight=false;completion(.submitted)
            } catch {
                // Never auto-retry a possible partial send. No error string or
                // content is printed; the existing Messages permission can be
                // checked by the user without broadening it automatically.
                inFlight=false;completion(.unconfirmed)
            }
        }
    }
}
