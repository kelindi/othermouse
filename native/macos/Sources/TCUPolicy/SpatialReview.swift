import AppKit
import SwiftUI
import Darwin

/// Session-local annotations. No screen capture, file sync or implicit agent
/// requests. Pins are noninteractive and disappear if the target becomes stale.
@MainActor final class SpatialReviewBoard: ObservableObject {
    static let shared = SpatialReviewBoard()
    @Published private(set) var model = SpatialReviewModel()
    @Published private(set) var receipts:[SpatialReviewReceipt] = []
    private let storage:URL
    private let bootToken:String?
    private static func bootSession() -> String? {
        var len=0
        guard sysctlbyname("kern.bootsessionuuid",nil,&len,nil,0)==0,len>1,len<128 else { return nil }
        var buf=[CChar](repeating:0,count:len)
        guard sysctlbyname("kern.bootsessionuuid",&buf,&len,nil,0)==0 else { return nil }
        return String(decoding:buf.prefix {$0 != 0}.map { UInt8(bitPattern:$0) },as:UTF8.self)
    }
    private var pinAssignment:[UUID:Bool] = [:]
    private init(fixture:SpatialReviewState? = nil) {
        if let fixture {
            storage=FileManager.default.temporaryDirectory.appendingPathComponent("spatial-visual-audit-unused-"+UUID().uuidString)
            bootToken=nil
            model=fixture.review; receipts=fixture.receipts
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let name = Bundle.main.bundleIdentifier == "local.othermouse.spatial-preview" ? "Spatial Review Preview" : "Spatial Review"
        bootToken=Self.bootSession()
        storage = home.appendingPathComponent("Library/Application Support/Other Mouse/"+name,isDirectory:true).appendingPathComponent("review.json")
        if let data=try? Data(contentsOf:storage),let saved=try? JSONDecoder().decode(SpatialReviewState.self,from:data) {
            model=saved.review; receipts=saved.receipts
            if bootToken == nil || saved.bootToken != bootToken { model.invalidateRestoredAnchors() }
        }
        if !model.notes.isEmpty || receipts.contains(where:{ $0.awaitsDotResult }) { startTimer() }
    }
    static func visualFixture(_ state:SpatialReviewState) -> SpatialReviewBoard { SpatialReviewBoard(fixture:state) }
    private func startTimer() {
        guard timer == nil else { return }
        timer=Timer.scheduledTimer(withTimeInterval:0.8,repeats:true) { [weak self] _ in Task { @MainActor in self?.refresh() } }
    }
    private func persist() {
        let dir=storage.deletingLastPathComponent()
        do {
            let fm=FileManager.default
            try fm.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:dir.path)
            let data=try JSONEncoder().encode(SpatialReviewState(review:model,receipts:receipts,bootToken:bootToken))
            try data.write(to:storage,options:.atomic)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:storage.path)
        } catch { message="Review could not be saved locally. Keep the app open." }
    }
    func record(id:UUID=UUID(),destination:String,prompt:String,status:SpatialReviewReceipt.Status,outcome:String?=nil) {
        var state=SpatialReviewState(review:model,receipts:receipts,bootToken:bootToken)
        let date=receipts.first(where:{$0.id==id})?.date ?? Date()
        state.record(SpatialReviewReceipt(id:id,date:date,destination:destination,prompt:prompt,status:status,outcome:outcome))
        receipts=state.receipts; persist(); if status == .localQueued || status == .localReceived { startTimer() }
    }
    func updateReceipt(id:UUID,status:SpatialReviewReceipt.Status,outcome:String?=nil) {
        guard let r=receipts.first(where:{$0.id==id}) else { return }
        record(id:id,destination:r.destination,prompt:r.prompt,status:status,outcome:outcome)
    }
    @Published private(set) var stale = Set<UUID>()
    @Published private(set) var covered = Set<UUID>()
    @Published var message = ""
    @Published var launching = false
    private var pins:[UUID:NSPanel] = [:]
    private var mapPanels:[String:NSPanel]=[:]
    private var mapSummaries:[String:SpatialWindowSummary]=[:]
    @Published var mapVisible=true
    @Published var focusedNoteID:UUID?
    @Published var selectedPage:String?
    var pages:[SpatialReviewPage] { SpatialReviewPage.groups(model.notes) }
    private var rematched:[UUID:SpatialDraft]=[:]
    private var latestDotSubmission:UUID?
    func toggleMap() { mapVisible.toggle(); refresh() }
    var orderedNotes:[SpatialReviewNote] { SpatialReviewPage.selected(model.notes,scope:selectedPage) }
    var scopeLabel:String { pages.first(where:{$0.id==selectedPage})?.label ?? "All tagged windows" }
    func selectPage(_ id:String?) { selectedPage = id }
    func stepPage(_ delta:Int) {
        let values:[String?] = [nil] + pages.map{Optional($0.id)}
        let i=values.firstIndex(of:selectedPage) ?? 0
        selectedPage = values[(i + delta + values.count) % values.count]
    }
    func selectWindow(_ target:TargetWindow?) {
        guard let target else { selectedPage=nil;return }
        let matches = model.notes.filter{$0.draft.target.id==target.id && $0.draft.target.pid==target.pid}
        if target.isMessages,let title=SpatialAnchorReader.conversationTitle(in:target) ?? SpatialDraft.cleanConversation(target.title),
           let n=matches.first(where:{$0.draft.conversation==title}) {
            selectedPage=SpatialReviewPage.key(n)
        } else {
            let keys=Set(matches.map(SpatialReviewPage.key))
            selectedPage=keys.count==1 ? keys.first : nil
        }
    }
    func showFromFrontmost(preferredPID:Int32?=nil) {
        if panel?.isVisible==true { dismiss();return }
        let pid=preferredPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        selectWindow(spatialWindowSnapshot().targets.first(where:{$0.pid==pid}))
        present()
    }
    private func eligibleForScope()->[SpatialReviewNote] {
        SpatialReviewPage.selected(model.eligible(live:spatialWindowSnapshot().targets,rematched:rematched),scope:selectedPage)
    }

    private var panel:NSPanel?
    private var timer:Timer?
    var isOpen:Bool { panel?.isVisible == true || !model.notes.isEmpty }
    var pendingCount:Int { orderedNotes.filter{$0.assignedTo==nil}.count }
    var readyCount:Int { orderedNotes.filter{$0.assignedTo==nil}.filter { $0.draft.hasContext && $0.requiresRetag != true && !stale.contains($0.id) && !$0.draft.goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }.count }
    func add(_ draft:SpatialDraft,anchor:SpatialElementAnchor?=nil) -> Bool {
        guard model.add(draft,anchor:anchor) else { return false }
        startTimer(); persist()
        refresh(); return true
    }
    func edit(_ id:UUID,_ text:String) { model.edit(id,text:text); persist() }
    func remove(_ id:UUID) {
        model.remove(id)
        if let selectedPage,!pages.contains(where:{$0.id==selectedPage}) { self.selectedPage=nil }
        pins.removeValue(forKey:id)?.orderOut(nil); pinAssignment.removeValue(forKey:id); persist()
        if model.notes.isEmpty && !receipts.contains(where:{ $0.awaitsDotResult }) { timer?.invalidate(); timer=nil }
        refresh()
    }
    func refresh() {
        for r in receipts where r.awaitsDotResult {
            if let result=SpatialLocalDot.result(r.id) {
                let status:SpatialReviewReceipt.Status = result.state == "resolved" ? .resolved : result.state == "blocked" ? .blocked : .needsReview
                if r.status != status || r.outcome != result.outcome { updateReceipt(id:r.id,status:status,outcome:result.outcome) }
                if latestDotSubmission == r.id { message="Dot replied · " + status.rawValue }
            } else if r.status == .localQueued && SpatialLocalDot.wasReceived(r.id) {
                updateReceipt(id:r.id,status:.localReceived)
                if latestDotSubmission == r.id { message="Dot received the request. Waiting for its result." }
            }
        }
        if model.notes.isEmpty && !receipts.contains(where:{ $0.awaitsDotResult }) { timer?.invalidate(); timer=nil }
        let snapshot = spatialWindowSnapshot()
        var nextStale = Set<UUID>(), nextCovered = Set<UUID>()
        var nextMatches:[UUID:SpatialDraft]=[:]
        var inventories:[UInt32:[SpatialElementObservation]]=[:]
        var scanned=Set<UInt32>()
        for note in model.notes {
            var d=note.draft
            guard note.requiresRetag != true,let live=snapshot.targets.first(where:{$0.id==d.target.id && $0.pid==d.target.pid}) else {
                nextStale.insert(note.id); pins[note.id]?.orderOut(nil); continue
            }
            if note.anchor != nil {
                if scanned.insert(live.id).inserted { inventories[live.id]=SpatialAnchorReader.elements(in:live) }
                guard let inventory=inventories[live.id],let resolved=SpatialAnchorReader.resolve(note,live:live,inventory:inventory) else {
                    nextStale.insert(note.id); pins[note.id]?.orderOut(nil); continue
                }
                d=resolved;nextMatches[note.id]=d
            } else if !d.target.matchesGeometry(live) {
                nextStale.insert(note.id);pins[note.id]?.orderOut(nil);continue
            }
            guard snapshot.uncovered(d.target,region:d.region) else {
                nextCovered.insert(note.id); pins[note.id]?.orderOut(nil); continue
            }
            let rect = nsRect(d.region.offsetBy(dx:d.target.frame.minX,dy:d.target.frame.minY))
            // Numbered pins remain visually anchored but never intercept ordinary clicks.
            let p:NSPanel
            if let existing = pins[note.id] { p = existing }
            else {
                p = NSPanel(contentRect:rect,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                p.isOpaque=false; p.backgroundColor = .clear; p.hasShadow=false; p.ignoresMouseEvents=true; p.isReleasedWhenClosed=false
                p.level = .normal; p.collectionBehavior = [.fullScreenAuxiliary]
                pins[note.id] = p
            }
            let assigned=note.assignedTo != nil
            if p.contentView == nil || pinAssignment[note.id] != assigned {
                let host=NSHostingView(rootView:SpatialNoteMarker(number:note.number,assigned:assigned))
                host.sizingOptions=[]
                p.contentView=host; pinAssignment[note.id]=assigned
            }
            if p.frame != rect { p.setFrame(rect,display:true) }
            p.order(.above,relativeTo:Int(d.target.id))
        }
        rematched=nextMatches
        if stale != nextStale { stale=nextStale }
        if covered != nextCovered { covered=nextCovered }
        refreshMap(snapshot)
    }
    private func refreshMap(_ snapshot:SpatialWindowSnapshot) {
        var visible=Set<String>()
        if mapVisible {
            for summary in SpatialWindowSummary.summaries(notes:model.notes,receipts:receipts) {
                guard let live=snapshot.targets.first(where:{$0.id==summary.target.id&&$0.pid==summary.target.pid}),live.frame.width>=200 else {continue}
                let local=CGRect(x:live.frame.width-182,y:7,width:175,height:28)
                guard snapshot.uncovered(live,region:local) else {continue}
                let key="\(live.pid):\(live.id)"
                visible.insert(key)
                let frame=nsRect(local.offsetBy(dx:live.frame.minX,dy:live.frame.minY))
                let p:NSPanel
                if let existing=mapPanels[key] { p=existing }
                else {
                    p=NSPanel(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                    p.backgroundColor = .clear;p.isOpaque=false;p.hasShadow=true;p.isReleasedWhenClosed=false;p.level = .normal
                    p.ignoresMouseEvents=false;p.collectionBehavior=[.fullScreenAuxiliary]
                    mapPanels[key]=p
                }
                if mapSummaries[key] != summary || p.contentView==nil {
                    let host=NSHostingView(rootView:SpatialMapBadge(summary:summary,onOpen:{[weak self] in
                        if let n=self?.model.notes.first(where:{$0.id==summary.noteID}) { self?.selectedPage=SpatialReviewPage.key(n) }; self?.present()
                    }).frame(width:175,height:28))
                    host.sizingOptions=[];p.contentView=host;mapSummaries[key]=summary
                }
                if p.frame != frame {p.setFrame(frame,display:true)}
                p.order(.above,relativeTo:Int(live.id))
            }
        }
        for (key,p) in mapPanels where !visible.contains(key) {p.orderOut(nil)}
    }
    func status(_ note:SpatialReviewNote) -> String {
                if let id=note.handoffID,let receipt=receipts.first(where:{$0.id==id}) { return receipt.status.rawValue }
        if !note.draft.hasContext { return "Conversation not captured · reselect" }
        if let agent = note.assignedTo { return "Opened " + agent + " · not yet verified" }
        if note.requiresRetag == true || stale.contains(note.id) { return note.anchor != nil ? "Element unavailable · reselect" : "Window changed · reselect" }
        if covered.contains(note.id) { return "Covered · agent re-observes" }
        if note.copied { return "Copied · not sent" }
        return note.anchor != nil ? "Element matched · follows UI" : "Region only · ready"
    }
    func present() {
        refresh()
        if let panel { panel.makeKeyAndOrderFront(nil); panel.orderFrontRegardless(); return }
        let w=SelectionPanel(contentRect:CGRect(x:0,y:0,width:408,height:536),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        w.title="Other Mouse · Comments"; w.isOpaque=false; w.backgroundColor = .clear; w.hasShadow=true; w.level = .floating; w.isReleasedWhenClosed=false
        let host=NSHostingView(rootView:SpatialReviewView(board:self).frame(width:408,height:536).clipShape(RoundedRectangle(cornerRadius:14)))
        host.sizingOptions=[]; w.contentView=host; w.setContentSize(CGSize(width:408,height:536))
        if let screen=NSScreen.main { w.setFrameTopLeftPoint(CGPoint(x:screen.visibleFrame.maxX-426,y:screen.visibleFrame.maxY-22)) } else { w.center() }
        panel=w; w.makeKeyAndOrderFront(nil); w.orderFrontRegardless()
    }
    func dismiss() { panel?.orderOut(nil); panel=nil }
    func annotateAnother() { dismiss(); SpatialPanelController.shared.beginFromFrontmost() }
    func launch(_ h:Harness) {
        guard !launching else { return }
        let expected=readyCount
        refresh(); let selected=eligibleForScope()
        guard !selected.isEmpty else { refresh(); message="No ready comments. Reselect changed windows."; return }
        guard selected.count == expected else { refresh(); message="Some windows changed. Review the updated ready count and try again."; return }
        let ids=Set(selected.map(\.id)), prompt=SpatialReviewModel.prompt(for:selected), receiptID=UUID()
        launching=true
        SpatialLaunch.open(prompt:prompt,in:h) { [weak self] ok in
            guard let self else { return }; self.launching=false
            if ok {
                self.model.markAssigned(ids,to:h.title,receiptID:receiptID)
                self.record(id:receiptID,destination:h.title,prompt:prompt,status:.opened)
                self.message="Opened task for \(ids.count) comments. Execution not yet verified."
                SpatialPanelController.shared.finishFocusAfterHandoff()
                self.refresh()
            } else {
                self.record(id:receiptID,destination:h.title,prompt:prompt,status:.failed)
                self.message="Could not open \(h.title). Comments are retained."
            }
        }
    }
    func sendToMainDot() {
        let count=readyCount
        refresh(); let selected=eligibleForScope()
        guard !selected.isEmpty,selected.count==count else { refresh(); message="Review the ready comments first."; return }
        let id=UUID(),prompt=SpatialReviewModel.prompt(for:selected)
        if SpatialLocalDot.queue(prompt:prompt,id:id) {
            model.markAssigned(Set(selected.map(\.id)),to:"Dot · local inbox",receiptID:id)
            record(id:id,destination:"Dot · ChatGPT",prompt:prompt,status:.localQueued)
            latestDotSubmission=id
            message="Saved to Dot queue. Checked about every 5 min; not yet received."
            SpatialPanelController.shared.finishFocusAfterHandoff()
            SpatialLocalDot.openApp()
        } else { message="Dot local inbox unavailable. Comments are retained." }
    }
    func sendToDot() {
        guard !launching else { return }
        let expected=readyCount
        refresh(); let selected=eligibleForScope()
        guard !selected.isEmpty,selected.count==expected else { refresh(); message="Some windows changed. Review the ready count."; return }
        let ids=Set(selected.map(\.id)), prompt=SpatialReviewModel.prompt(for:selected), receipt=UUID()
        launching=true
        SpatialDotRoute.shared.send(prompt:prompt,id:receipt) { [weak self] result in
            guard let self else { return }; self.launching=false
            switch result {
            case .submitted:
                self.model.markAssigned(ids,to:"Dot · Messages",receiptID:receipt)
                self.record(id:receipt,destination:"Dot · iMessage",prompt:prompt,status:.submitted)
                self.message="Submitted \(ids.count) comments to Messages. Dot receipt not yet verified."
                SpatialPanelController.shared.finishFocusAfterHandoff()
            case .unconfirmed:
                self.record(id:receipt,destination:"Dot · iMessage",prompt:prompt,status:.unconfirmed)
                self.message="Delivery unconfirmed. Check the Dot conversation before retrying."
            case .tooLong: self.message="Too many comments for one Dot message. Send a smaller batch."
            case .unavailable: self.message="Dot unavailable or already sending."
            }
            self.refresh()
        }
    }
    func copy() {
        refresh(); let selected=eligibleForScope()
        guard !selected.isEmpty else { message="No ready comments."; return }
        let prompt=SpatialReviewModel.prompt(for:selected)
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(prompt,forType:.string)
        model.markCopied(Set(selected.map(\.id))); record(destination:"Clipboard",prompt:prompt,status:.copied)
        message="Copied \(selected.count) comments; nothing sent."
    }
}
struct SpatialMapBadge:View {
    let summary:SpatialWindowSummary
    let onOpen:()->Void
    var color:Color { summary.tone=="done" ? .green : summary.tone=="warning" ? .orange : summary.tone=="active" ? .blue : .cyan }
    var body:some View {
        Button(action:onOpen) {
            HStack(spacing:6) {
                Circle().fill(color).frame(width:7,height:7)
                Text(summary.state).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength:2)
                Text(String(summary.count)).font(.caption.monospacedDigit())
                Image(systemName:"chevron.right").font(.system(size:9,weight:.medium))
            }.padding(.horizontal,8).frame(maxWidth:.infinity,maxHeight:.infinity)
                .background(PolicyStyle.paper,in:RoundedRectangle(cornerRadius:8))
                .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(color.opacity(0.5),lineWidth:1))
        }.buttonStyle(.plain).accessibilityLabel(summary.target.app+" "+summary.state+", "+String(summary.count)+" comments")
    }
}
struct SpatialNoteMarker:View {
    let number:Int
    let assigned:Bool
    var body:some View {
        ZStack(alignment:.topLeading) {
            RoundedRectangle(cornerRadius:5).strokeBorder(assigned ? .secondary : Color.cyan,lineWidth:2)
            Text(String(number)).font(.caption.weight(.bold)).foregroundStyle(.black).frame(width:22,height:22)
                .background(assigned ? Color.gray : .cyan,in:Circle()).padding(3)
        }.allowsHitTesting(false)
    }
}
/// One consistent readout for the receipt, not a second inferred task state.
struct SpatialStatusLabel:View {
    let text:String
    let icon:String
    let color:Color
    var body:some View {
        Label(text,systemImage:icon)
            .font(.caption.weight(.medium)).foregroundStyle(color)
            .lineLimit(1).help(text)
    }
    static func receipt(_ status:SpatialReviewReceipt.Status)->Self {
        switch status {
        case .resolved: return Self(text:"Resolved",icon:"checkmark.circle.fill",color:PolicyStyle.granted)
        case .userResolved: return Self(text:"Marked resolved",icon:"checkmark.circle",color:PolicyStyle.soft)
        case .localQueued,.queued: return Self(text:"Queued",icon:"clock",color:PolicyStyle.soft)
        case .localReceived,.retrieved: return Self(text:"Received",icon:"checkmark.circle",color:PolicyStyle.soft)
        case .needsReview,.blocked,.failed,.expired,.unconfirmed: return Self(text:status.rawValue,icon:"exclamationmark.circle",color:.orange)
        default: return Self(text:status.rawValue,icon:"arrow.up.right",color:PolicyStyle.soft)
        }
    }
}
/// Actual destinations only. A destination click is the explicit send action.
struct SpatialSendActions:View {
    @ObservedObject var board:SpatialReviewBoard
    var onChoose:()->Void = {}
    var audit=false
    var showScope=true
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("Send \(board.readyCount) " + (board.readyCount==1 ? "comment" : "comments")).font(.subheadline.weight(.semibold))
                Spacer()
                Button("Copy",systemImage:"doc.on.doc") { onChoose(); board.copy() }.buttonStyle(.borderless)
            }
            if showScope { Text(board.scopeLabel).font(.caption).foregroundStyle(PolicyStyle.soft).lineLimit(1) }
            if audit || SpatialLocalDot.available {
                Button { onChoose(); board.sendToMainDot() } label: {
                    HStack(spacing:8) {
                        Image(systemName:"message.fill").font(.system(size:14))
                        VStack(alignment:.leading,spacing:2) {
                            Text("Dot · ChatGPT").font(.subheadline.weight(.semibold))
                            Text("Queued · checks about every 5 min").font(.caption)
                        }
                        Spacer()
                        Image(systemName:"arrow.up.right").font(.caption.weight(.semibold))
                    }.frame(maxWidth:.infinity).padding(.vertical,4)
                }.buttonStyle(.borderedProminent)
            }
            HStack(spacing:8) {
                ForEach([Harness.claude,.codex]) { h in
                    if audit || h.spatialCLI() != nil {
                        Button { onChoose(); board.launch(h) } label: {
                            HStack(spacing:5) {
                                if let icon=h.logo() { Image(nsImage:icon).resizable().scaledToFit().frame(width:16,height:16) }
                                Text(h.title).font(.caption.weight(.medium)).lineLimit(1)
                                Spacer(minLength:2)
                                Image(systemName:"arrow.up.right").font(.caption2)
                            }.frame(maxWidth:.infinity).padding(.vertical,4)
                        }.buttonStyle(.bordered).help("Open a new task")
                    }
                }
            }
            if !audit && !SpatialLocalDot.available && [Harness.claude,.codex].allSatisfy({$0.spatialCLI()==nil}) {
                Text("No connected agents. Copy is available.").font(.caption).foregroundStyle(PolicyStyle.soft)
            }
        }.disabled(board.readyCount==0 || board.launching)
    }
}
struct SpatialReviewView:View {
    @ObservedObject var board:SpatialReviewBoard
    @Environment(\.colorScheme) private var colorScheme
    @State var showingLog=false
    var audit=false
    @State private var expandedNotes=Set<UUID>()
    private var waiting:Int { board.pendingCount-board.readyCount }
    private var sent:[SpatialReviewNote] { board.orderedNotes.filter{$0.assignedTo != nil} }
    private var open:[SpatialReviewNote] { board.orderedNotes.filter{$0.assignedTo == nil} }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:8) {
                PolicyStyle.mark(nil,side:19,onDark:colorScheme == .dark)
                Text("Comments").font(.headline)
                Spacer()
                Button("Close",systemImage:"xmark") { board.dismiss() }.labelStyle(.iconOnly).buttonStyle(.borderless).keyboardShortcut(.cancelAction)
            }
            HStack(spacing:8) {
                Picker("View",selection:$showingLog) {
                    Text("Comments \(board.model.notes.count)").tag(false)
                    Text("History \(board.receipts.count)").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                Spacer(minLength:6)
                Button("Add comment",systemImage:"plus") { board.annotateAnother() }
                    .labelStyle(.iconOnly).buttonStyle(.bordered).help("Tag another region")
            }
            if !showingLog && !board.pages.isEmpty {
                HStack(spacing:7) {
                    Button("Previous tagged window",systemImage:"chevron.left") { board.stepPage(-1) }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    Picker("Tagged window",selection:$board.selectedPage) {
                        Text("All tagged windows").tag(String?.none)
                        ForEach(board.pages) { page in Text(page.label+" (\(page.count))").tag(Optional(page.id)) }
                    }.labelsHidden().frame(maxWidth:.infinity)
                    Button("Next tagged window",systemImage:"chevron.right") { board.stepPage(1) }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                .help("Review only the tagged windows and conversations")
            }
            Divider()
            if showingLog { history }
            else {
                if open.isEmpty && sent.isEmpty {
                    VStack(alignment:.leading,spacing:8) {
                        Text("No comments yet").font(.title3.weight(.semibold))
                        Text("Tag a region in any window, then describe what your agent should do.").font(.callout).foregroundStyle(PolicyStyle.soft)
                        Button("Tag a region",systemImage:"plus") { board.annotateAnother() }.buttonStyle(.borderedProminent)
                    }.padding(.vertical,20)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:9) {
                            if !open.isEmpty {
                                HStack(spacing:6) {
                                    Text("To send").font(.caption.weight(.semibold))
                                    Spacer()
                                    if waiting>0 { Text("\(waiting) need review").font(.caption).foregroundStyle(.orange) }
                                    if board.readyCount>0 { Text("\(board.readyCount) ready").font(.caption).foregroundStyle(PolicyStyle.soft) }
                                }
                                ForEach(open) { row($0) }
                            }
                            if !sent.isEmpty {
                                Text("Sent & reviewed").font(.caption.weight(.semibold)).foregroundStyle(PolicyStyle.soft).padding(.top,open.isEmpty ? 0 : 7)
                                ForEach(sent) { row($0) }
                            }
                        }.padding(.trailing,3)
                    }
                    if board.readyCount>0 {
                        Divider()
                        SpatialSendActions(board:board,audit:audit,showScope:false)
                    } else {
                        Divider()
                        HStack {
                            Text(waiting>0 ? "Reselect changed targets to send." : "No comments ready to send.").font(.caption).foregroundStyle(PolicyStyle.soft)
                            Spacer()
                            Button("Add comment",systemImage:"plus") { board.annotateAnother() }.buttonStyle(.bordered)
                        }
                    }
                    if !board.message.isEmpty {
                        Text(board.message).font(.caption).foregroundStyle(PolicyStyle.soft).lineLimit(2)
                    }
                }
            }
        }.padding(16).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            .background(PolicyStyle.paper).foregroundStyle(PolicyStyle.ink)
    }
    @ViewBuilder private func row(_ note:SpatialReviewNote)->some View {
        let receipt=board.receipts.first(where:{$0.id==note.handoffID})
        let sent=note.assignedTo != nil
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing:7) {
                Text(String(note.number)).font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(sent ? PolicyStyle.soft : PolicyStyle.ink)
                    .frame(width:22,height:22).background(PolicyStyle.well,in:Circle())
                Text(note.draft.target.app+(note.draft.conversation.map{" · "+$0} ?? ""))
                    .font(.subheadline.weight(.medium)).lineLimit(1).help(note.draft.target.label)
                Spacer(minLength:2)
                if let receipt { SpatialStatusLabel.receipt(receipt.status) }
                else if !sent && (board.stale.contains(note.id) || !note.draft.hasContext || note.requiresRetag == true) {
                    SpatialStatusLabel(text:"Reselect",icon:"exclamationmark.circle",color:.orange)
                } else if sent {
                    SpatialStatusLabel(text:"Unverified",icon:"arrow.up.right",color:PolicyStyle.soft)
                }
                Button("Remove comment",systemImage:"xmark") { board.remove(note.id) }.labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(PolicyStyle.soft).help("Remove from comments; history is kept")
            }
            if sent {
                Text(note.draft.goal).font(.callout).lineLimit(expandedNotes.contains(note.id) ? 8 : 2)
                if let receipt, let outcome=receipt.outcome {
                    Button {
                        if expandedNotes.contains(note.id) { expandedNotes.remove(note.id) } else { expandedNotes.insert(note.id) }
                    } label: {
                        Label(expandedNotes.contains(note.id) ? "Hide result" : "View result",systemImage:expandedNotes.contains(note.id) ? "chevron.down" : "chevron.right")
                            .font(.caption).foregroundStyle(PolicyStyle.soft)
                    }.buttonStyle(.plain)
                    if expandedNotes.contains(note.id) { Text(outcome).font(.caption).foregroundStyle(PolicyStyle.soft).textSelection(.enabled) }
                }
                if receipt?.status == .localQueued { Text("Awaiting Dot's next check").font(.caption).foregroundStyle(PolicyStyle.soft) }
                if receipt?.status == .opened,let id=receipt?.id {
                    Button("Mark resolved") { board.updateReceipt(id:id,status:.userResolved,outcome:"Marked resolved by you; no agent callback.") }.buttonStyle(.borderless).font(.caption)
                }
            } else {
                TextField("Comment",text:Binding(get:{board.model.notes.first(where:{$0.id==note.id})?.draft.goal ?? ""},set:{board.edit(note.id,$0)}),axis:.vertical)
                    .textFieldStyle(.plain).font(.callout).lineLimit(1...4).disabled(board.launching)
                Text(board.status(note)).font(.caption).foregroundStyle(PolicyStyle.soft).lineLimit(2)
            }
        }.padding(11).background(PolicyStyle.well.opacity(sent ? 0.45 : 0.9),in:RoundedRectangle(cornerRadius:8))
    }
    @ViewBuilder private var history:some View {
        if board.receipts.isEmpty { Text("No handoffs yet.").font(.callout).foregroundStyle(PolicyStyle.soft);Spacer() }
        else {
            ScrollView {
                LazyVStack(alignment:.leading,spacing:10) {
                    ForEach(board.receipts) { r in
                        DisclosureGroup {
                            VStack(alignment:.leading,spacing:8) {
                                if let outcome=r.outcome { Text(outcome).font(.callout).textSelection(.enabled) }
                                ForEach(r.events ?? []) { event in
                                    HStack {
                                        Text(event.date.formatted(date:.omitted,time:.shortened)).font(.caption.monospacedDigit()).foregroundStyle(PolicyStyle.soft)
                                        SpatialStatusLabel.receipt(event.status)
                                    }
                                }
                                Divider()
                                Text(r.prompt).font(.caption).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                                Button("Copy request",systemImage:"doc.on.doc") { NSPasteboard.general.clearContents();NSPasteboard.general.setString(r.prompt,forType:.string) }.buttonStyle(.borderless)
                            }.padding(.top,9)
                        } label: {
                            VStack(alignment:.leading,spacing:4) {
                                HStack { Text(r.destination).font(.subheadline.weight(.semibold)); Spacer();SpatialStatusLabel.receipt(r.status) }
                                Text(r.date.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(PolicyStyle.soft)
                            }
                        }.padding(11).background(PolicyStyle.well,in:RoundedRectangle(cornerRadius:8))
                    }
                }.padding(.trailing,3)
            }
            HStack {
                Text("History stays on this Mac.").font(.caption).foregroundStyle(PolicyStyle.soft)
                Spacer()
                Link("Open Dot",destination:URL(string:"https://chatgpt.com/dots")!).font(.caption)
            }
        }
    }
}

/// Real SwiftUI surfaces rendered with synthetic notes and no active connections or actions.
@MainActor public enum SpatialVisualAudit {
    public static func run(out:URL) -> Never {
        let app=NSApplication.shared;app.setActivationPolicy(.accessory)
        try? FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
        // Validate that real Settings state changes in the preview do not write even to a synthetic config.
        let config=out.appendingPathComponent("settings-isolation-fixture.json")
        let original=Data("{ }".utf8)
        try? original.write(to:config)
        let isolation=SettingsModel();isolation.localPreview=true;isolation.configURL=config
        isolation.overlay.cursor.enabled.toggle();isolation.desks.toggle();isolation.resetToDefaults()
        precondition((try? Data(contentsOf:config))==original,"Preview Settings must not write config")
        print("PASS: Settings preview mutations and reset leave synthetic config byte-for-byte unchanged")
        var state=SpatialReviewState()
        let one=TargetWindow(id:100,pid:100,app:"Messages",title:"",frame:CGRect(x:0,y:0,width:800,height:600))
        let two=TargetWindow(id:101,pid:101,app:"Browser",title:"Project dashboard",frame:one.frame)
        let region=CGRect(x:30,y:40,width:150,height:70)
        let pending=SpatialDraft(target:one,region:region,goal:"Reply with the updated time.",revision:UUID(),conversation:"Example Contact")
        let other=SpatialDraft(target:two,region:region,goal:"Tighten the spacing between the title and the summary.",revision:UUID())
        let delivered=SpatialDraft(target:one,region:region,goal:"Confirm the meeting.",revision:UUID(),conversation:"Example Contact")
        let queued=SpatialDraft(target:two,region:region,goal:"Review this empty state.",revision:UUID())
        for d in [pending,other,delivered,queued] { _=state.review.add(d) }
        let rid=UUID(),qid=UUID()
        state.review.markAssigned([delivered.revision],to:"Dot",receiptID:rid)
        state.review.markAssigned([queued.revision],to:"Dot",receiptID:qid)
        state.record(SpatialReviewReceipt(id:rid,date:Date(),destination:"Dot · ChatGPT",prompt:"Synthetic request",status:.localQueued))
        state.record(SpatialReviewReceipt(id:rid,date:Date(),destination:"Dot · ChatGPT",prompt:"Synthetic request",status:.resolved,outcome:"Example result: confirmed."))
        state.record(SpatialReviewReceipt(id:qid,date:Date(),destination:"Dot · ChatGPT",prompt:"Synthetic request",status:.localQueued))
        var windows:[NSWindow]=[]
        var targets:[(NSWindow,String)]=[]
        func make<V:View>(_ view:V,_ file:String,_ size:CGSize,_ appearance:NSAppearance.Name) {
            let window=NSWindow(contentRect:CGRect(origin:CGPoint(x:20,y:20),size:size),styleMask:[.borderless],backing:.buffered,defer:false)
            window.appearance=NSAppearance(named:appearance)
            let host=NSHostingView(rootView:view.frame(width:size.width,height:size.height))
            host.sizingOptions=[];window.contentView=host;window.setContentSize(size)
            window.alphaValue=0.01;window.orderFrontRegardless()
            windows.append(window);targets.append((window,file))
        }
        for (look,appearance) in [("light",NSAppearance.Name.aqua),("dark",.darkAqua)] {
            let board=SpatialReviewBoard.visualFixture(state)
            make(SpatialReviewView(board:board,audit:true),"comments-"+look,CGSize(width:408,height:536),appearance)
            let filtered=SpatialReviewBoard.visualFixture(state)
            filtered.selectPage(SpatialReviewPage.key(state.review.notes[0]))
            make(SpatialReviewView(board:filtered,audit:true),"window-"+look,CGSize(width:408,height:536),appearance)
            make(SpatialReviewView(board:board,showingLog:true,audit:true),"history-"+look,CGSize(width:408,height:536),appearance)
            let empty=SpatialReviewBoard.visualFixture(SpatialReviewState())
            make(SpatialReviewView(board:empty,audit:true),"empty-"+look,CGSize(width:408,height:536),appearance)
            let c=SpatialController(audit:true)
            c.focusedTarget=one;c.model.begin(one);_=c.model.select(region);c.conversation="Example Contact";c.goal="Reply with the updated time."
            make(SpatialContentView(c:c,board:board),"composer-"+look,c.composerSize,appearance)
            make(SpatialFocusToolbar(c:c,board:board),"toolbar-"+look,CGSize(width:506,height:52),appearance)
            let settings=SettingsModel();settings.localPreview=true;settings.stillStage=true
            make(SettingsView(model:settings),"settings-"+look,CGSize(width:480,height:650),appearance)
            let agents=SettingsModel();agents.localPreview=true;agents.stillStage=true;agents.page = .agents
            make(SettingsView(model:agents),"agents-"+look,CGSize(width:480,height:650),appearance)
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.2) {
            for (window,file) in targets {
                if let view=window.contentView {
                    view.layoutSubtreeIfNeeded()
                    PolicyStyle.snapshot(view,to:out.appendingPathComponent(file+".png"))
                }
            }
            windows.forEach{$0.orderOut(nil)}
            exit(0)
        }
        app.run();exit(0)
    }
}
