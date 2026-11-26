import AppKit
import TCUOverlay
import TCUPolicy

/// Floating Record & Replay controls: a quiet pill with the lime recording dot, the
/// elapsed time in mono, `Discard` and `Stop` (an ink pill, Return). A non-activating panel, so clicking it never
/// steals focus from the app being demonstrated; drag it anywhere. Sized to its content, centered 16 pt under the
/// top of the screen. A saved recording shows a "Take 03 saved" pill.
@MainActor
public final class RecordingControls: NSObject {
    private(set) var panel: NSPanel?
    private var clock: Timer?
    private var row: NSStackView?
    private let elapsed = NSTextField(labelWithString: "0:00")

    public override init() { super.init() }

    func show(startedAt: Date) {
        hide()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 220, height: 34),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true

        let background = CardView(ink: false, alert: false, radius: 17)
        let dot = NSView(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
        dot.wantsLayer = true
        dot.layer?.backgroundColor = Brand.lime.cgColor
        dot.layer?.cornerRadius = 3.5
        dot.setAccessibilityElement(true)
        dot.setAccessibilityRole(.image)
        dot.setAccessibilityLabel("Recording")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let b = CABasicAnimation(keyPath: "opacity")
            b.fromValue = 1; b.toValue = 0.35; b.duration = 1.2; b.autoreverses = true; b.repeatCount = .infinity
            dot.layer?.add(b, forKey: "breathe")
        }
        elapsed.font = Brand.mono(12)
        elapsed.textColor = Brand.inkColor
        elapsed.setAccessibilityLabel("Elapsed")
        let discard = PillButton(title: "Discard", hint: nil, kind: .plain, target: self, action: #selector(discardClicked))
        discard.setAccessibilityLabel("Discard recording")
        let stop = PillButton(title: "Stop", hint: nil, kind: .primary, target: self, action: #selector(stopClicked))
        stop.setAccessibilityLabel("Stop and save recording")
        stop.keyEquivalent = "\r"

        let row = NSStackView(views: [dot, elapsed, discard, stop])
        NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 7), dot.heightAnchor.constraint(equalToConstant: 7)])
        row.spacing = 8
        row.setCustomSpacing(12, after: elapsed)
        row.setCustomSpacing(2, after: discard)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 4)
        row.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: background.centerYAnchor),
        ])
        panel.contentView = background
        self.panel = panel
        self.row = row
        tick(startedAt)
        if let screen = NSScreen.main?.visibleFrame {
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: screen.midX - size.width / 2, y: screen.maxY - 16 - size.height))
        }
        panel.orderFrontRegardless()
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick(startedAt) }
        }
    }

    func hide() {
        clock?.invalidate(); clock = nil
        panel?.orderOut(nil); panel = nil; row = nil
    }

    /// The recording was kept: "Take 03 saved" (its number among the saved recordings).
    func saved(take: Int) {
        TitleCard.shared.show(String(format: "Take %02d saved", take))
    }

    private func tick(_ start: Date) {
        let s = max(0, Int(Date().timeIntervalSince(start)))
        elapsed.stringValue = String(format: "%d:%02d", s / 60, s % 60)
        fit()
    }

    /// Resizes the panel to the row's fitting width (height 34), keeping its center and top edge where they are.
    private func fit() {
        guard let panel, let row else { return }
        let width = ceil(row.fittingSize.width)
        var f = panel.frame
        guard abs(f.width - width) > 0.5 else { return }
        f.origin.x += (f.width - width) / 2
        f.size.width = width
        panel.setFrame(f, display: true)
    }

    @objc private func stopClicked() { RecordReplayService.shared.stop(.recordingControlsStopped) }
    @objc private func discardClicked() { RecordReplayService.shared.stop(.recordingControlsCancelled) }

    /// UI demo: the pill at 1:07, offscreen, as a PNG per appearance.
    public static func demoSnapshot(to out: URL) {
        for (look, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let c = RecordingControls()
            c.show(startedAt: Date().addingTimeInterval(-67))
            guard let panel = c.panel, let view = panel.contentView else { continue }
            panel.alphaValue = 0.01
            panel.appearance = NSAppearance(named: name)
            view.layoutSubtreeIfNeeded()
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("recording-\(look).png"))
            }
            c.hide()
        }
    }
}
