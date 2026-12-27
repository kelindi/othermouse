import AppKit
import ApplicationServices
import CryptoKit
import Foundation

/// Read-only AX adapter: scans only the expressly selected ordinary app's
/// exact window, stops on ambiguity or a bounded tree, never requests access,
/// and never persists raw element text, values, screenshots, or pixels.
@MainActor enum SpatialAnchorReader {
    private static let roles:Set<String> = ["AXButton","AXLink","AXTextField","AXStaticText","AXCheckBox","AXMenuItem","AXPopUpButton","AXCell","AXRow","AXImage","AXTextArea","AXSlider","AXSwitch","AXRadioButton","AXComboBox","AXToolbarButton"]
    private static func attr(_ node:AXUIElement,_ name:String)->CFTypeRef? {
        var value:CFTypeRef?
        guard AXUIElementCopyAttributeValue(node,name as CFString,&value) == .success else {return nil};return value
    }
    private static func frame(_ e:AXUIElement)->CGRect? {
        guard let p=attr(e,kAXPositionAttribute),let s=attr(e,kAXSizeAttribute),
              CFGetTypeID(p)==AXValueGetTypeID(),CFGetTypeID(s)==AXValueGetTypeID() else {return nil}
        var point=CGPoint.zero,size=CGSize.zero
        guard AXValueGetValue(p as! AXValue,.cgPoint,&point),AXValueGetValue(s as! AXValue,.cgSize,&size),
              size.width>0,size.height>0 else {return nil}
        return CGRect(origin:point,size:size)
    }
    private static func sameFrame(_ a:CGRect,_ b:CGRect)->Bool {
        abs(a.minX-b.minX)<2 && abs(a.minY-b.minY)<2 && abs(a.width-b.width)<2 && abs(a.height-b.height)<2
    }
    private static func fingerprint(_ role:String,_ value:String)->String {
        SHA256.hash(data:Data((role+"\n"+value).utf8)).map{String(format:"%02x",$0)}.joined()
    }
    static func conversationTitle(in target:TargetWindow)->String? {
        guard target.isMessages, AXIsProcessTrusted(),
              NSRunningApplication(processIdentifier:target.pid)?.bundleIdentifier == "com.apple.MobileSMS" || NSRunningApplication(processIdentifier:target.pid)?.bundleIdentifier == "com.apple.iChat" else {return nil}
        let node=AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(node,0.15)
        guard let windows=attr(node,kAXWindowsAttribute) as? [AXUIElement] else {return nil}
        let exact=windows.filter { frame($0).map { sameFrame($0,target.frame) } ?? false }
        guard exact.count==1, let title=attr(exact[0],kAXTitleAttribute) as? String,
              title != "Messages" else {return nil}
        return SpatialDraft.cleanConversation(title)
    }
    static func elements(in target:TargetWindow)->[SpatialElementObservation]? {
        guard AXIsProcessTrusted(),let app=NSRunningApplication(processIdentifier:target.pid),
              let bundle=app.bundleIdentifier,!bundle.hasPrefix("com.openai"),!bundle.hasPrefix("com.anthropic"),
              !bundle.lowercased().contains("password"),!bundle.lowercased().contains("securityagent"),!bundle.lowercased().contains("keychain") else {return nil}
        let node=AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(node,0.15)
        guard let windows=attr(node,kAXWindowsAttribute) as? [AXUIElement] else {return nil}
        let exact=windows.filter { frame($0).map { sameFrame($0,target.frame) } ?? false }
        guard exact.count==1 else {return nil}
        let deadline=Date().addingTimeInterval(0.35)
        var pending=[exact[0]], visited=0
        var out:[SpatialElementObservation]=[]
        while let item=pending.popLast() {
            visited+=1
            if visited>900 || Date()>deadline {return nil} // cannot prove uniqueness in incomplete tree
            if let role=attr(item,kAXRoleAttribute) as? String,roles.contains(role),
               let rect=frame(item),!rect.intersection(target.frame).isEmpty {
                // An identifier is stronger than a label. We never read AXValue.
                let id=(attr(item,kAXIdentifierAttribute) as? String).flatMap{$0.isEmpty ? nil : $0}
                let label=id == nil ? ((attr(item,kAXTitleAttribute) as? String) ?? (attr(item,kAXDescriptionAttribute) as? String)) : nil
                if let value=id.map({"id:"+$0}) ?? label.flatMap({$0.isEmpty ? nil : "label:"+$0}) {
                    out.append(SpatialElementObservation(role:role,signature:fingerprint(role,value),frame:rect))
                }
            }
            if let children=attr(item,kAXChildrenAttribute) as? [AXUIElement] { pending.append(contentsOf:children.reversed()) }
        }
        return out
    }
    static func capture(_ draft:SpatialDraft)->SpatialElementAnchor? {
        let p=CGPoint(x:draft.target.frame.minX+draft.region.midX,y:draft.target.frame.minY+draft.region.midY)
        guard let elements=elements(in:draft.target) else {return nil}
        return SpatialAnchorMatching.capture(point:p,candidates:elements,original:draft.region)
    }
    static func resolve(_ original:SpatialReviewNote,live:TargetWindow,inventory:[SpatialElementObservation])->SpatialDraft? {
        guard let anchor=original.anchor,let frame=SpatialAnchorMatching.resolve(anchor,in:inventory),
              live.frame.contains(frame),frame.width>=8,frame.height>=8 else {return nil}
        let relative=frame.offsetBy(dx:-live.frame.minX,dy:-live.frame.minY)
        return SpatialDraft(target:live,region:relative,goal:original.draft.goal,revision:original.id,conversation:original.draft.conversation)
    }
}
