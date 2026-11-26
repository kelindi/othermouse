import ApplicationServices
import CoreGraphics

/// Command-key shortcuts for a background app. AppKit does not match menu key equivalents for keyDown events
/// posted to an app that does not own the menu bar, so `cmd+…` chords press the matching
/// menu item through AX instead, and fall back to key events when no item matches.
enum Menus {
    /// Presses the enabled menu item whose shortcut equals `keys`; false when there is none.
    static func pressShortcut(pid: pid_t, keys: [KeyPress]) -> Bool {
        let mods = keys.filter(\.isModifier).reduce(CGEventFlags()) { $0.union($1.flags) }
        let main = keys.filter { !$0.isModifier }
        guard mods.contains(.maskCommand), main.count == 1, let ch = main[0].string, ch.count == 1,
              let bar = AX.element(AXUIElementCreateApplication(pid), kAXMenuBarAttribute) else { return false }
        // kAXMenuItemModifier*: shift 1, option 2, control 4 (command implied).
        var want = 0
        if mods.union(main[0].flags).contains(.maskShift) { want |= 1 }
        if mods.contains(.maskAlternate) { want |= 2 }
        if mods.contains(.maskControl) { want |= 4 }
        guard let item = find(in: bar, char: ch.uppercased(), modifiers: want, depth: 0) else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    private static func find(in e: AXUIElement, char: String, modifiers: Int, depth: Int) -> AXUIElement? {
        guard depth < 6 else { return nil }
        for c in (AX.attr(e, kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
            if (AX.attr(c, kAXMenuItemCmdCharAttribute) as String?)?.uppercased() == char,
               (AX.attr(c, kAXMenuItemCmdModifiersAttribute) as Int?) ?? 0 == modifiers,
               (AX.attr(c, kAXEnabledAttribute) as Bool?) == true {
                return c
            }
            if let hit = find(in: c, char: char, modifiers: modifiers, depth: depth + 1) { return hit }
        }
        return nil
    }
}
