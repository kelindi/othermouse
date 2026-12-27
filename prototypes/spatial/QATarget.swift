import AppKit
import SwiftUI
@MainActor final class QATargetDelegate: NSObject, NSApplicationDelegate {
    private var win: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let screen = NSScreen.main else {return}
        let frame = screen.visibleFrame
        let rect = CGRect(x:min(frame.midX+90,frame.maxX-500),y:frame.midY-110,width:380,height:250)
        let w = NSWindow(contentRect:rect,styleMask:[.titled,.closable],backing:.buffered,defer:false)
        w.title="Spatial QA · test-only"; w.isReleasedWhenClosed=false
        w.contentView=NSHostingView(rootView:VStack(alignment:.leading,spacing:14){
            Text("Sample chart").font(.headline)
            Text("Synthetic design target").foregroundStyle(.secondary)
            HStack(alignment:.bottom,spacing:12) {
                ForEach([32,57,44,90,72],id:\.self){ v in RoundedRectangle(cornerRadius:4).fill(.mint).frame(width:40,height:CGFloat(v)) }
            }.frame(height:100)
            Text("Select only the chart").font(.caption).foregroundStyle(.secondary)
        }.padding(20).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.leading))
        w.orderFrontRegardless();win=w
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {true}
}
@main struct Target { @MainActor static func main(){let app=NSApplication.shared; let d=QATargetDelegate(); app.setActivationPolicy(.regular);app.delegate=d;app.run()} }
