import AppKit
import TCUPerception
import TCUProtocol

struct InkGeometry {
    let frame: CGRect
    let scale: CGFloat

    /// CG global coordinates are measured down from the main display top.
    func panelFrame(mainHeight: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: mainHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    func validate(_ request: TCUAnnotationRequest) throws {
        guard (250...15000).contains(request.durationMs ?? 5000), request.marks.count <= 24,
              scale.isFinite, scale > 0, frame.width > 0, frame.height > 0 else {
            throw ServiceError(.invalidRequest, "Invalid annotation count, window or duration.")
        }
        for m in request.marks {
            guard [m.x, m.x2].allSatisfy({ (0...frame.width * scale).contains($0) }),
                  [m.y, m.y2].allSatisfy({ (0...frame.height * scale).contains($0) }),
                  m.kind == .arrow ? (m.x != m.x2 || m.y != m.y2) : (m.x < m.x2 && m.y < m.y2),
                  m.kind == .label ? Self.validLabel(m.text) : m.text == nil else {
                throw ServiceError(.invalidRequest, "Check annotation bounds and label text.")
            }
        }
    }

    private static func validLabel(_ text: String?) -> Bool {
        guard let text, !text.trimmingCharacters(in: .whitespaces).isEmpty, text.utf8.count <= 120 else { return false }
        return text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}

@MainActor private final class InkView: NSView {
    var marks: [TCUAnnotationRequest.Mark] = []
    var scale: CGFloat = 1
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        InkRenderer.draw(marks, scale: scale)
    }
}

/// Draws into the current flipped graphics context, in window points.
@MainActor enum InkRenderer {
    static func draw(_ marks: [TCUAnnotationRequest.Mark], scale: CGFloat) {
        for m in marks {
            let color: NSColor = switch m.color ?? .blue {
            case .blue: .systemBlue
            case .red: .systemRed
            case .orange: .systemOrange
            case .green: .systemGreen
            }
            let start = CGPoint(x: m.x / scale, y: m.y / scale)
            let end = CGPoint(x: m.x2 / scale, y: m.y2 / scale)
            let rect = CGRect(origin: start, size: CGSize(width: end.x-start.x, height: end.y-start.y))
            let path = NSBezierPath()
            color.setStroke()
            path.lineWidth = 3
            path.lineCapStyle = .round
            switch m.kind {
            case .box: path.appendRoundedRect(rect, xRadius: 4, yRadius: 4)
            case .ellipse: path.appendOval(in: rect)
            case .underline:
                path.move(to: CGPoint(x: start.x, y: end.y))
                path.line(to: end)
            case .arrow:
                path.move(to: start)
                path.line(to: end)
                let angle = atan2(end.y-start.y, end.x-start.x)
                for offset in [-0.5, 0.5] {
                    path.move(to: end)
                    path.line(to: CGPoint(x: end.x-10*cos(angle+offset), y: end.y-10*sin(angle+offset)))
                }
            case .label:
                (m.text ?? "").draw(in: rect, withAttributes: [
                    .font: NSFont.boldSystemFont(ofSize: 15), .foregroundColor: NSColor.white,
                    .backgroundColor: color.blended(withFraction: 0.4, of: .black) ?? color,
                ])
                continue
            }
            path.stroke()
        }
    }
}

/// One nonactivating, click-through panel per app. Never follow a moved/replaced window.
@MainActor enum WindowInk {
    private static var panels: [Int32: (owner: String, panel: NSPanel)] = [:]

    nonisolated static func register(into router: RequestRouter, valid: @escaping LiveSessions.Valid) {
        router.register(TCUAnnotationRequest.self) { request, ctx in
            guard let app = ctx.app, let session = app.session, let turn = ctx.turn?.turnID else {
                throw ServiceError(.noActiveSession, "Observe the app first.")
            }
            let window = await AXSnapshotStore.shared.annotationWindow(of: app)
            try await MainActor.run {
                try Task.checkCancellation()
                guard valid(app, turn) else { throw ServiceError(.noActiveSession, "App session expired.") }
                if let existing = panels[app.pid], existing.owner != session {
                    throw ServiceError(.invalidRequest, "Another session is annotating this window.")
                }
                if request.marks.isEmpty {
                    panels.removeValue(forKey: app.pid)?.panel.orderOut(nil)
                    return
                }
                guard let window, let main = NSScreen.screens.first, visible(window, app.pid) else {
                    throw ServiceError(.invalidRequest, "Observe the visible target window again.")
                }
                let geometry = InkGeometry(frame: window.frame, scale: window.scale)
                try geometry.validate(request)
                let frame = geometry.panelFrame(mainHeight: main.frame.height)
                let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.hasShadow = false
                panel.ignoresMouseEvents = true
                panel.isExcludedFromWindowsMenu = true
                let view = InkView(frame: CGRect(origin: .zero, size: frame.size))
                view.marks = request.marks
                view.scale = window.scale
                panel.contentView = view
                panels.removeValue(forKey: app.pid)?.panel.orderOut(nil)
                panels[app.pid] = (session, panel)
                panel.order(.above, relativeTo: Int(window.windowID))
                let deadline = ContinuousClock.now + .milliseconds(request.durationMs ?? 5000)
                Task { @MainActor in
                    while panels[app.pid]?.panel === panel {
                        if ContinuousClock.now >= deadline || !valid(app, turn) || !visible(window, app.pid) {
                            panels.removeValue(forKey: app.pid)?.panel.orderOut(nil)
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
            }
            return ComputerUseIPCEmptyResponse()
        }
    }

    private static func visible(_ target: CapturedWindow, _ pid: Int32) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        for item in windows where item[kCGWindowLayer as String] as? Int == 0 {
            guard let owner = item[kCGWindowOwnerPID as String] as? Int32,
                  owner != ProcessInfo.processInfo.processIdentifier,
                  let raw = item[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw), bounds.intersects(target.frame) else { continue }
            return owner == pid && item[kCGWindowNumber as String] as? UInt32 == target.windowID && bounds == target.frame
        }
        return false
    }
}
