import AppKit
import CoreGraphics
@main struct SpatialInteractionSmoke {
    @MainActor static func main() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect:CGRect(x:0,y:0,width:500,height:400),styleMask:[.borderless],backing:.buffered,defer:false)
        let view = SelectorView(frame:CGRect(x:0,y:0,width:500,height:400))
        window.contentView = view
        view.allowedRegions = [CGRect(x:0,y:0,width:400,height:300)]
        var selected: CGRect?
        view.onSelect = { selected = $0 }
        view.isRegionAllowed = { r in view.allowedRegions.contains { $0.contains(r) } }
        func event(_ type:NSEvent.EventType,_ p:CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with:type,location:view.convert(p,to:nil),modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
        }
        // Dispatch only inside this isolated in-process view; no CGEvents or app input.
        view.mouseDown(with:event(.leftMouseDown,CGPoint(x:60,y:60)))
        view.mouseDragged(with:event(.leftMouseDragged,CGPoint(x:220,y:160)))
        view.mouseUp(with:event(.leftMouseUp,CGPoint(x:220,y:160)))
        precondition(selected == CGRect(x:60,y:60,width:160,height:100))
        view.start=nil; view.current=nil; selected=nil
        view.mouseDown(with:event(.leftMouseDown,CGPoint(x:450,y:340)))
        view.mouseDragged(with:event(.leftMouseDragged,CGPoint(x:220,y:160)))
        view.mouseUp(with:event(.leftMouseUp,CGPoint(x:220,y:160)))
        precondition(selected == nil)
        view.mouseDown(with:event(.leftMouseDown,CGPoint(x:200,y:150)))
        view.mouseDragged(with:event(.leftMouseDragged,CGPoint(x:450,y:350)))
        view.mouseUp(with:event(.leftMouseUp,CGPoint(x:450,y:350)))
        precondition(selected == nil && view.errorMessage != nil)
        // Point comments use a small bounded region rather than forcing a drag.
        selected=nil; view.start=nil; view.current=nil; view.pointMode=true
        view.mouseDown(with:event(.leftMouseDown,CGPoint(x:10,y:10)))
        view.mouseUp(with:event(.leftMouseUp,CGPoint(x:10,y:10)))
        precondition(selected == CGRect(x:0,y:0,width:32,height:32))
        selected=nil; view.start=nil; view.current=nil
        view.mouseDown(with:event(.leftMouseDown,CGPoint(x:450,y:340)))
        view.mouseUp(with:event(.leftMouseUp,CGPoint(x:450,y:340)))
        precondition(selected == nil)
        view.pointMode=false
        let front = TargetWindow(id:1,pid:10,app:"Front",title:"",frame:CGRect(x:0,y:0,width:300,height:300))
        let back = TargetWindow(id:2,pid:11,app:"Back",title:"",frame:CGRect(x:80,y:80,width:300,height:300))
        let outline = OutlineView(frame:view.bounds)
        window.contentView = outline
        outline.candidates = [
            OutlineCandidate(target:front,globalBounds:front.frame,localBounds:front.frame,localVisibleRegions:[front.frame]),
            OutlineCandidate(target:back,globalBounds:back.frame,localBounds:back.frame,localVisibleRegions:[CGRect(x:300,y:80,width:80,height:300)])
        ]
        var chosen: UInt32?
        outline.onChoose = { chosen = $0.target.id }
        func key(_ code:UInt16,_ flags:NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:window.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:code)!
        }
        let p = outline.convert(CGPoint(x:150,y:150),to:nil)
        let move = NSEvent.mouseEvent(with:.mouseMoved,location:p,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:0,pressure:0)!
        outline.mouseMoved(with:move)
        outline.keyDown(with:key(48))
        outline.keyDown(with:key(36))
        precondition(chosen == 2)
        outline.keyDown(with:key(48,.shift))
        outline.keyDown(with:key(36))
        precondition(chosen == 1)
        print("PASS: local AppKit drag and bounded point-comment callbacks, blocked regions, overlapping window Tab/Shift-Tab and Return")
    }
}
