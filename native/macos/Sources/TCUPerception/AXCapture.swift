import AppKit
import ApplicationServices

/// Live macOS AX → generic nodes: the window subtree prefetched with
/// `AXUIElementCopyHierarchy`, anything it could not inspect fetched with `AXUIElementCopyMultipleAttributeValues`.
enum AX {
    static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func isAlive(_ el: AXUIElement) -> Bool {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &v) != .invalidUIElement
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        rect(position: attr(el, kAXPositionAttribute), size: attr(el, kAXSizeAttribute))
    }

    static func rect(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &pt), AXValueGetValue(size as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    /// `_AXUIElementGetWindow` (HIServices SPI).
    static func windowID(_ el: AXUIElement) -> CGWindowID? {
        guard let f = SPI.axGetWindow else { return nil }
        var wid: CGWindowID = 0
        return f(el, &wid) == .success && wid != 0 ? wid : nil
    }

    /// The key window: focused, else main, else the first window.
    static func keyWindow(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        return element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
            ?? (attr(app, kAXWindowsAttribute) as [AXUIElement]?)?.first
    }

    /// Human names for standard AX actions as rendered after `Secondary Actions:`.
    static let actionNames: [String: String] = [
        "AXShowMenu": "Show Menu", "AXRaise": "Raise", "AXIncrement": "Increment", "AXDecrement": "Decrement",
        "AXCancel": "Cancel", "AXConfirm": "Confirm", "AXPick": "Pick", "AXShowAlternateUI": "Show Alternate UI",
        "AXShowDefaultUI": "Show Default UI", "AXScrollToVisible": "Scroll to Visible",
        "AXScrollUpByPage": "Scroll Up By Page", "AXScrollDownByPage": "Scroll Down By Page",
        "AXScrollLeftByPage": "Scroll Left By Page", "AXScrollRightByPage": "Scroll Right By Page",
        "AXZoomWindow": "Zoom Window", "AXDelete": "Delete",
    ]

    static func actionName(_ raw: String) -> String {
        if let n = actionNames[raw] { return n }
        // Custom actions arrive as "Name:<human>\nTarget:…\nSelector:…".
        if raw.hasPrefix("Name:") { return String(raw.dropFirst(5).prefix { $0 != "\n" }) }
        return raw
    }
}

/// What the store keeps per rendered element to act on it and to refetch it.
struct AXElementRecord: @unchecked Sendable {
    var element: AXUIElement
    var role: String
    var subrole: String?
    var title: String?
    var identifier: String?
    /// Child indices from the capture root.
    var path: [Int]
    var actions: [String]
}

/// One capture: the generic tree plus the live elements behind its keys.
struct AXCaptureResult: @unchecked Sendable {
    var root: AXNode
    var records: [String: AXElementRecord]
    var window: AXUIElement?
    var windowID: CGWindowID?
    var windowTitle: String?
}

struct AXCapturer {
    static let attributes: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXValueAttribute, "AXValueDescription", kAXIdentifierAttribute, kAXHelpAttribute, kAXPlaceholderValueAttribute,
        kAXURLAttribute, kAXSelectedAttribute, kAXEnabledAttribute, "AXDisclosing", kAXExpandedAttribute,
        kAXChildrenAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXTitleUIElementAttribute, "AXBlockQuoteLevel",
    ]
    /// Stop descending past this many elements (a runaway web page should not stall observation).
    static let maxElements = 6000

    let pid: pid_t
    let deadline: Date
    var focused: AXUIElement?
    var records: [String: AXElementRecord] = [:]
    var titleElementKeys: Set<String> = []
    var count = 0
    /// `AXUIElementCopyHierarchy` result for the window; elements missing from it are fetched live.
    var prefetch = AXHierarchy.enabled
    var prefetched: [AXUIElement: AXHierarchy.Entry] = [:]
    var prefetchHits = 0
    /// `AXBlockQuoteLevel` of web static text, applied by the parent (AXWebText.rewrite).
    var quoteLevels: [String: Int] = [:]

    init(pid: pid_t, budget: TimeInterval = 4) {
        self.pid = pid; self.deadline = Date().addingTimeInterval(budget)
    }

    static func key(_ el: AXUIElement) -> String { String(CFHash(el)) }

    /// Window (key window or the app element when there is none) with the menu bar as its last child.
    mutating func capture() -> AXCaptureResult {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        focused = AX.element(app, kAXFocusedUIElementAttribute)
        let window = AX.keyWindow(pid: pid)
        if prefetch, let window, let fetched = AXHierarchy.fetch(window, attributes: Self.attributes) { prefetched = fetched }
        var root = node(window ?? app, path: [], depth: 0)
        if let bar = AX.element(app, kAXMenuBarAttribute) {
            root.children = (root.children ?? []) + [node(bar, path: [root.children?.count ?? 0], depth: 1)]
        }
        if !titleElementKeys.isEmpty { root = Self.dropping(titleElementKeys, from: root) }
        return AXCaptureResult(root: root, records: records, window: window,
                               windowID: window.flatMap(AX.windowID), windowTitle: window.flatMap { AX.attr($0, kAXTitleAttribute) })
    }

    static func dropping(_ keys: Set<String>, from n: AXNode) -> AXNode {
        var n = n
        n.children = n.children?.filter { !keys.contains($0.key) }.map { dropping(keys, from: $0) }
        return n
    }

    private mutating func node(_ el: AXUIElement, path: [Int], depth: Int, inWeb: Bool = false) -> AXNode {
        count += 1
        let pre = prefetched[el]
        if pre != nil { prefetchHits += 1 }
        let raw: [AnyObject?] = pre?.values ?? {
            var values: CFArray?
            AXUIElementCopyMultipleAttributeValues(el, Self.attributes as CFArray, [], &values)
            return (values as? [AnyObject]) ?? []
        }()
        func v(_ i: Int) -> AnyObject? {
            guard i < raw.count, let o = raw[i] else { return nil }
            if CFGetTypeID(o) == AXValueGetTypeID(), AXValueGetType(o as! AXValue) == .axError { return nil }
            if o is NSNull { return nil }
            return o
        }
        let role = (v(0) as? String) ?? "AXUnknown"
        let key = Self.key(el)
        var n = AXNode(key: key, role: role)
        n.subrole = v(1) as? String
        n.roleDescription = v(2) as? String
        if role == "AXGroup" && n.subrole == nil { n.roleDescription = "container" }   // generic groups
        if role == "AXMenuItem" { n.roleDescription = "" }                               // menu items: empty role
        n.title = v(3) as? String
        n.description = v(4) as? String
        n.value = Self.value(v(5))
        n.valueDescription = v(6) as? String
        // AppKit's generated "_NS:<n>" identifiers are unstable noise; dropped.
        n.identifier = (v(7) as? String).flatMap { $0.hasPrefix("_NS:") ? nil : $0 }
        n.help = v(8) as? String
        n.placeholderValue = v(9) as? String
        if let u = v(10) { n.url = (u as? URL)?.absoluteString ?? (u as? String) }
        n.isSelected = (v(11) as? NSNumber)?.boolValue
        if let e = v(12) as? NSNumber, !e.boolValue { n.isEnabled = false }
        let disclosing = (v(13) as? NSNumber)?.boolValue, expanded = (v(14) as? NSNumber)?.boolValue
        if let focused, CFEqual(focused, el) {
            n.isFocused = true
            n.selectedText = AX.attr(el, kAXSelectedTextAttribute)
        }
        var settable = DarwinBoolean(false)
        if n.value != nil || ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role),
           AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
            n.isValueSettable = true
        }
        if role == "AXTextArea", case .string(let s)? = n.value { n.value = .string(Self.visibleText(el, s)) }
        if let fr = AX.rect(position: v(16), size: v(17)) { n.frame = [fr.origin.x, fr.origin.y, fr.width, fr.height] }

        var names: CFArray?
        AXUIElementCopyActionNames(el, &names)
        let actionNames = (names as? [String]) ?? []
        let primaryShowsMenu = ["AXPopUpButton", "AXMenuButton", "AXMenuBarItem", "AXMenuItem"].contains(role)
        let isMenu = ["AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"].contains(role)
        let shown = actionNames.filter {
            $0 != "AXScrollToVisible" && !($0 == "AXShowMenu" && primaryShowsMenu) && !(isMenu && ($0 == "AXCancel" || $0 == "AXPick"))
        }
        if !shown.isEmpty { n.actions = shown.map { AXNodeAction(name: $0, description: AX.actionName($0)) } }

        if let titleEl = v(18), CFGetTypeID(titleEl) == AXUIElementGetTypeID(), n.title?.isEmpty ?? true {
            let t = titleEl as! AXUIElement
            if let text = (AX.attr(t, kAXValueAttribute) as String?) ?? AX.attr(t, kAXTitleAttribute) {
                n.title = text
                titleElementKeys.insert(Self.key(t))
            }
        }
        records[key] = AXElementRecord(element: el, role: role, subrole: n.subrole, title: n.title,
                                       identifier: n.identifier, path: path, actions: actionNames)

        // Closed menus are skipped: a menu bar item's menu is included only while it is open.
        let skipChildren = role == "AXMenuBarItem" && n.isSelected != true
        let web = inWeb || role == "AXWebArea"
        if web, let q = v(19) as? Int, q > 0 { quoteLevels[key] = q }
        if !skipChildren, count < Self.maxElements, Date() < deadline {
            var children: [AXNode] = []
            var kids: [AXUIElement] = [], total = 0
            if let pre {
                kids = pre.children; total = pre.total
            } else {
                total = AXUIElement.childCount(el)
                var arr: CFArray?
                if total > 0, AXUIElementCopyAttributeValues(el, kAXChildrenAttribute as CFString, 0, min(total, AXText.maxChildren), &arr) == .success {
                    kids = (arr as? [AXUIElement]) ?? []
                }
            }
            for (i, c) in kids.enumerated() where count < Self.maxElements {
                children.append(node(c, path: path + [i], depth: depth + 1, inWeb: web))
            }
            if !children.isEmpty { n.children = children }
            if total > AXText.maxChildren { n.totalChildren = total }
        }
        if let d = disclosing {
            let hasTriangle = n.children?.contains { $0.role == "AXDisclosureTriangle" } ?? false
            if d || hasTriangle { n.isDisclosable = true; n.isDisclosing = d }
        } else if let e = expanded {
            n.isDisclosable = true; n.isDisclosing = e
        }
        if web {
            AXWebText.rewrite(&n, quoteLevels: quoteLevels)
            if let t = n.children?.first?.key, t == AXWebText.textKey(key) { records[t] = records[key] }
        }
        return n
    }

    static func value(_ o: AnyObject?) -> AXNodeValue? {
        switch o {
        case let s as String: return .string(s)
        case let a as NSAttributedString: return .string(a.string)
        case let num as NSNumber:
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return .bool(num.boolValue) }
            return CFNumberIsFloatType(num) ? .number(num.doubleValue) : .int(num.intValue)
        case let u as URL: return .string(u.absoluteString)
        default: return nil
        }
    }

    /// A scrolled text area shows only its visible range, prefixed `[truncated to visible range] `.
    static func visibleText(_ el: AXUIElement, _ full: String) -> String {
        guard let rv: AXValue = AX.attr(el, kAXVisibleCharacterRangeAttribute) else { return full }
        var r = CFRange()
        guard AXValueGetValue(rv, .cfRange, &r) else { return full }
        let ns = full as NSString
        guard r.location >= 0, r.length >= 0, r.location + r.length <= ns.length, r.length < ns.length else { return full }
        return "[truncated to visible range] " + ns.substring(with: NSRange(location: r.location, length: r.length))
    }
}

/// `AXUIElementCopyHierarchy` (HIServices SPI): the window subtree in one IPC. Measured shape:
/// a dictionary keyed by AXUIElement; per element `{attribute: {value, count?}}`, missing
/// attributes left out; elements it could not inspect (remote WebKit content) carry only `incmplt` and are
/// fetched live by the caller.
enum AXHierarchy {
    /// Off unless `TCU_AX_PREFETCH=1`: same output as the recursive walk, but measured no faster on native apps
    /// and 4× slower under a 3,000-child node, because MaxArrayCount trims the returned arrays only and every
    /// element is still inspected. Worth re-measuring on slow-IPC (Electron) apps.
    static var enabled: Bool { ProcessInfo.processInfo.environment["TCU_AX_PREFETCH"] == "1" }

    struct Keys: @unchecked Sendable { let arrays, maxCount, value, count, incomplete: CFString }
    static let keys: Keys? = {
        func k(_ n: String) -> CFString? { SPI.string(SPI.hiServices, "kAXUIElementCopyHierarchy\(n)Key") }
        guard let a = k("ArrayAttributes"), let m = k("MaxArrayCount"), let v = k("ResultValue"),
              let c = k("ResultCount"), let i = k("IncompleteResult") else { return nil }
        return Keys(arrays: a, maxCount: m, value: v, count: c, incomplete: i)
    }()

    /// One element: values in attribute order, its first 500 children and the real child count.
    struct Entry { var values: [AnyObject?]; var children: [AXUIElement]; var total: Int }

    /// nil when the SPI is missing, fails, or returns something other than the measured shape.
    static func fetch(_ root: AXUIElement, attributes: [String]) -> [AXUIElement: Entry]? {
        guard let copy = SPI.axCopyHierarchy, let k = keys else { return nil }
        let options: [CFString: Any] = [k.arrays: [kAXChildrenAttribute], k.maxCount: AXText.maxChildren]
        var out: Unmanaged<CFTypeRef>?
        guard copy(root, attributes as CFArray, options as CFDictionary, &out) == .success,
              let dict = out?.takeRetainedValue() as? [AXUIElement: [String: Any]] else { return nil }
        let value = k.value as String, count = k.count as String, incomplete = k.incomplete as String
        var result: [AXUIElement: Entry] = [:]
        for (el, attrs) in dict where attrs[incomplete] == nil && !attrs.isEmpty {
            let kids = attrs[kAXChildrenAttribute] as? [String: Any]
            let children = (kids?[value] as? [AXUIElement]) ?? []
            result[el] = Entry(values: attributes.map { ((attrs[$0] as? [String: Any])?[value]).map { $0 as AnyObject } },
                               children: children, total: (kids?[count] as? Int) ?? children.count)
        }
        return result
    }
}

extension AXUIElement {
    static func childCount(_ el: AXUIElement) -> Int {
        var n: CFIndex = 0
        return AXUIElementGetAttributeValueCount(el, kAXChildrenAttribute as CFString, &n) == .success ? n : 0
    }
}
