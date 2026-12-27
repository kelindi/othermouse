import AppKit
import Foundation
import CryptoKit

struct SpatialLocalDotPayload: Codable {
    let id: UUID
    let createdAt: Date
    let prompt: String
}
struct SpatialLocalDotResult:Codable {
    let id:UUID
    let state:String
    let outcome:String
}
struct SpatialLocalDotEnvelope: Codable {
    let payload: Data
    let signature: String
    static func make(_ payload:SpatialLocalDotPayload,key:Data) throws -> Self {
        let encoder=JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data=try encoder.encode(payload)
        let code=HMAC<SHA256>.authenticationCode(for:data,using:SymmetricKey(data:key))
        return Self(payload:data,signature:code.map{String(format:"%02x",$0)}.joined())
    }
}
/// A private local outbox for a user's main Dot. No Messages, clipboard or
/// private ChatGPT API. A connected Dot explicitly watches this folder and
/// posts the result to its main ChatGPT conversation.
@MainActor enum SpatialLocalDot {
    static var root:URL {
        let name=Bundle.main.bundleIdentifier=="local.othermouse.spatial-preview" ? "Spatial Review Preview" : "Spatial Review"
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Other Mouse/"+name+"/Dot Inbox",isDirectory:true)
    }
    static func key(at root:URL)->Data? {
        let u=root.appendingPathComponent("bridge.key"),fm=FileManager.default
        guard let attrs=try? fm.attributesOfItem(atPath:u.path),attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value==geteuid(),
              let mode=(attrs[.posixPermissions] as? NSNumber)?.uint16Value,mode & 0o077 == 0,
              let data=try? Data(contentsOf:u),data.count==32 else { return nil }
        return data
    }
    static var app:URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.openai.codex") }
    static var available:Bool { key(at:root) != nil && app != nil }
    static func queue(prompt:String,id:UUID) -> Bool {
        guard let key=key(at:root),!prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,prompt.utf8.count<=48_000 else {return false}
        let fm=FileManager.default
        let pending=root.appendingPathComponent("pending",isDirectory:true)
        let file=pending.appendingPathComponent(id.uuidString+".json")
        do {
            try fm.createDirectory(at:pending,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            guard !fm.fileExists(atPath:file.path) else { return false }
            let env=try SpatialLocalDotEnvelope.make(SpatialLocalDotPayload(id:id,createdAt:Date(),prompt:prompt),key:key)
            try JSONEncoder().encode(env).write(to:file,options:[.withoutOverwriting])
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
            return true
        } catch { return false }
    }
    static func openApp() {
        guard let app else { return }
        let config=NSWorkspace.OpenConfiguration();config.activates=true
        NSWorkspace.shared.openApplication(at:app,configuration:config) { _,_ in }
    }
    static func result(_ id:UUID)->SpatialLocalDotResult? {
        guard let secret=key(at:root) else {return nil}
        let file=root.appendingPathComponent("results").appendingPathComponent(id.uuidString+".json")
        guard let attrs=try? FileManager.default.attributesOfItem(atPath:file.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value==geteuid(),
              let mode=(attrs[.posixPermissions] as? NSNumber)?.uint16Value,mode & 0o077 == 0,
              let data=try? Data(contentsOf:file),data.count<100000,
              let env=try? JSONDecoder().decode(SpatialLocalDotEnvelope.self,from:data) else {return nil}
        let auth=HMAC<SHA256>.authenticationCode(for:env.payload,using:SymmetricKey(data:secret)).map{String(format:"%02x",$0)}.joined()
        guard auth==env.signature,let r=try? JSONDecoder().decode(SpatialLocalDotResult.self,from:env.payload),r.id==id else {return nil}
        return r
    }
    static func wasReceived(_ id:UUID)->Bool {
        FileManager.default.fileExists(atPath:root.appendingPathComponent("received").appendingPathComponent(id.uuidString+".json").path)
    }
}
