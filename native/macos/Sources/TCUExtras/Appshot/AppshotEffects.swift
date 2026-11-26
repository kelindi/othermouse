import AppKit
import QuartzCore

/// Shutter sound plus a "magic move": the window snapshot lifts off the window and shrinks into the
/// destination (the client's `animationTarget.destinationFrame`, else a thumbnail in the screen's bottom-right
/// corner), lingers, and fades.
@MainActor
enum AppshotEffects {
    /// macOS's own screenshot sound, read from the system (nothing shipped); Tink if it moved.
    static let soundPath = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
    static let thumbnailWidth: CGFloat = 220
    static let inset: CGFloat = 24
    private static var panels: [NSPanel] = []

    static func play(image: CGImage, from windowFrame: CGRect?, to target: ComputerUseIPCAppStartCaptureAnimationTarget?) {
        (NSSound(contentsOfFile: soundPath, byReference: true) ?? NSSound(named: "Tink"))?.play()
        guard let windowFrame, windowFrame.width > 1, windowFrame.height > 1 else { return }
        let start = cocoa(windowFrame)
        let end = target.map { cocoa(CGRect(x: $0.destinationFrame.x, y: $0.destinationFrame.y,
                                            width: $0.destinationFrame.width, height: $0.destinationFrame.height)) }
            ?? corner(for: start)
        let radius = CGFloat(target?.destinationCornerRadius ?? 12)

        let panel = NSPanel(contentRect: start, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        let view = NSImageView(frame: NSRect(origin: .zero, size: start.size))
        view.image = NSImage(cgImage: image, size: start.size)
        view.imageScaling = .scaleAxesIndependently
        view.autoresizingMask = [.width, .height]
        view.wantsLayer = true
        view.layer?.cornerRadius = radius
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.6).cgColor
        panel.contentView = view
        panel.orderFrontRegardless()
        panels.append(panel)

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = ExtrasAppshot.animationDuration
            // A fast start that settles softly, close to a critically damped spring.
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            if reduceMotion { panel.animator().alphaValue = 0.85 } else { panel.animator().setFrame(end, display: true) }
        }, completionHandler: {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.25
                    panel.animator().alphaValue = 0
                }, completionHandler: {
                    MainActor.assumeIsolated {
                        panel.orderOut(nil)
                        panels.removeAll { $0 === panel }
                    }
                })
            }
        })
    }

    /// Global top-left points → Cocoa bottom-left points (primary screen height).
    static func cocoa(_ r: CGRect) -> NSRect {
        let h = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    static func corner(for start: NSRect) -> NSRect {
        let screen = NSScreen.screens.first { $0.frame.intersects(start) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? start
        let w = min(thumbnailWidth, start.width)
        let h = w * start.height / start.width
        return NSRect(x: area.maxX - w - inset, y: area.minY + inset, width: w, height: h)
    }
}
