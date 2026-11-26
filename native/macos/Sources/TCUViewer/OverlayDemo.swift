import AppKit
import TCUProtocol

/// `TCUService --overlay-demo`: shows the banner, glides the agent cursor around the topmost window of
/// a background app (press + lens), opens the live viewer of that window, then ends the "turn".
/// Drawing only: no input is sent to any app. Ends by itself after ~16 s; Esc or Ctrl-C end it early.
enum OverlayDemo {
    @MainActor static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { exit(0) }  // hard stop
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { if $0.keyCode == 53 { exit(0) } }
        Task { @MainActor in
            await script()
            exit(0)
        }
        app.run()
        exit(0)
    }

    @MainActor static func script() async {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let me = ProcessInfo.processInfo.processIdentifier
        let candidates = Windows.list(.optionOnScreenOnly).filter {
            $0.pid != me && $0.bounds.width >= 320 && $0.bounds.height >= 240
                && NSRunningApplication(processIdentifier: $0.pid)?.activationPolicy == .regular
        }
        // `--overlay-demo self` (or no candidate): a window of our own, so the run is self-contained
        // and nothing covers the target. Otherwise prefer a background app's window so level juggling
        // and the viewer's auto mode are visible.
        let own = CommandLine.arguments.contains("self") || candidates.isEmpty
        let ownWindow = own ? demoWindow() : nil
        if ownWindow != nil { try? await Task.sleep(for: .milliseconds(300)) }
        guard let target = ownWindow.flatMap({ Windows.entry(CGWindowID($0.windowNumber)) })
                ?? candidates.first(where: { $0.pid != front }) ?? candidates.first,
              let bundle = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier else {
            print("overlay demo: no suitable on-screen window found"); return
        }
        print("overlay demo: target \(bundle) window \(target.id) \(target.bounds)")
        if !CGPreflightScreenCaptureAccess() {
            print("overlay demo: Screen Recording not granted to this process; the live viewer is skipped. "
                + "Grant it in System Settings > Privacy & Security > Screen Recording.")
        }
        let ref = AppRef(pid: target.pid, bundleIdentifier: bundle, windowID: target.id)
        let hub = AgentActivityHub.shared
        await hub.post(.sessionStarted(ref))
        ViewerController.shared.request(mode: .show, app: ref)
        try? await Task.sleep(for: .milliseconds(700))
        let b = target.bounds
        let stops: [(Double, Double, String, Int)] = [(0.28, 0.3, "click", 1), (0.72, 0.38, "click", 2),
                                                       (0.55, 0.72, "scroll", 1), (0.22, 0.78, "click", 1),
                                                       (0.82, 0.8, "drag", 1), (0.5, 0.5, "click", 1)]
        // Between stops the trailing pointer shows each state in turn: looking, a refused action, Esc.
        let interludes: [[AgentActivityEvent]] = [[.observed(ref)], [.actionFailed(ref, kind: "demo")], [.observed(ref)],
                                                  [.observed(ref)], [.stoppedByUser], [.observed(ref)]]
        for ((fx, fy, kind, clicks), extra) in zip(stops, interludes) {
            let p = CGPoint(x: b.minX + b.width * fx, y: b.minY + b.height * fy)
            await hub.post(.willAct(ref, kind: kind, screenPoint: p, clickCount: clicks))
            await hub.post(.didAct(ref, kind: kind == "drag" ? "click" : kind, screenPoint: p))
            try? await Task.sleep(for: .milliseconds(450))
            for e in extra { await hub.post(e) }
            try? await Task.sleep(for: .milliseconds(1300))
        }
        await hub.post(.turnEnded(conversationID: nil))
        try? await Task.sleep(for: .milliseconds(900))
        ownWindow?.orderOut(nil)
    }

    /// A plain light "app" window with some rows and buttons to act on.
    @MainActor static func demoWindow() -> NSWindow {
        let w = NSWindow(contentRect: CGRect(x: 160, y: 200, width: 900, height: 560), styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "Other Mouse demo"
        w.isReleasedWhenClosed = false
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 560))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(white: 0.98, alpha: 1).cgColor
        let side = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 560))
        side.wantsLayer = true
        side.layer?.backgroundColor = NSColor(white: 0.93, alpha: 1).cgColor
        root.addSubview(side)
        for i in 0..<8 {
            let row = NSTextField(labelWithString: ["Inbox", "Drafts", "Sent", "Archive", "Projects", "Photos", "Music", "Trash"][i])
            row.frame = CGRect(x: 24, y: 500 - CGFloat(i) * 34, width: 160, height: 20)
            side.addSubview(row)
        }
        let colors: [NSColor] = [.systemBlue, .systemOrange, .systemPink, .systemGreen, .systemPurple, .systemTeal]
        for i in 0..<6 {
            let card = NSView(frame: CGRect(x: 230 + CGFloat(i % 3) * 215, y: 300 - CGFloat(i / 3) * 190, width: 195, height: 170))
            card.wantsLayer = true
            card.layer?.cornerRadius = 10
            card.layer?.backgroundColor = colors[i].withAlphaComponent(0.85).cgColor
            root.addSubview(card)
        }
        let button = NSButton(title: "Continue", target: nil, action: nil)
        button.bezelStyle = .push
        button.frame = CGRect(x: 760, y: 24, width: 110, height: 32)
        root.addSubview(button)
        w.contentView = root
        w.orderFrontRegardless()
        return w
    }
}
