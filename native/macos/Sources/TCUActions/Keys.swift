import Carbon.HIToolbox
import CoreGraphics
import TCUProtocol

/// One key of a chord: either a modifier (adds `flags`) or a key with a virtual key code.
struct KeyPress: Equatable {
    var keyCode: CGKeyCode
    var flags: CGEventFlags
    /// Characters attached with `CGEventKeyboardSetUnicodeString`; nil lets the system derive them.
    var string: String?
    var isModifier = false
}

/// Character -> (virtual key code, modifiers) in the current keyboard layout.
typealias CharMap = [Character: (CGKeyCode, CGEventFlags)]

enum Keys {
    // MARK: Chord grammar

    static let modifiers: [String: (CGKeyCode, CGEventFlags)] = {
        var m: [String: (CGKeyCode, CGEventFlags)] = [:]
        for n in ["ctrl", "control", "Control_L"] { m[n] = (59, .maskControl) }
        m["Control_R"] = (62, .maskControl)
        for n in ["shift", "Shift_L"] { m[n] = (56, .maskShift) }
        m["Shift_R"] = (60, .maskShift)
        for n in ["alt", "option", "Alt_L", "Meta_L"] { m[n] = (58, .maskAlternate) }
        m["Alt_R"] = (61, .maskAlternate)
        for n in ["super", "cmd", "command", "Super_L", "Hyper_L"] { m[n] = (55, .maskCommand) }
        m["Super_R"] = (54, .maskCommand)
        m["fn"] = (63, .maskSecondaryFn)
        return m
    }()

    /// Layout-independent keys (ANSI virtual key codes).
    static let named: [String: (CGKeyCode, String?)] = {
        var m: [String: (CGKeyCode, String?)] = [
            "Return": (36, "\r"), "Enter": (36, "\r"), "Tab": (48, "\t"), "space": (49, " "),
            "BackSpace": (51, "\u{8}"), "Delete": (117, "\u{7f}"), "Escape": (53, "\u{1b}"),
            "Home": (115, nil), "End": (119, nil), "Page_Up": (116, nil), "Prior": (116, nil),
            "Page_Down": (121, nil), "Next": (121, nil), "Left": (123, nil), "Right": (124, nil),
            "Up": (126, nil), "Down": (125, nil), "Insert": (114, nil), "Caps_Lock": (57, nil),
            "KP_Enter": (76, "\u{3}"), "KP_Add": (69, "+"), "KP_Subtract": (78, "-"), "KP_Multiply": (67, "*"),
            "KP_Divide": (75, "/"), "KP_Decimal": (65, "."), "KP_Equal": (81, "="),
        ]
        let fkeys: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (i, code) in fkeys.enumerated() { m["F\(i + 1)"] = (code, nil) }
        let keypad: [CGKeyCode] = [82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
        for (i, code) in keypad.enumerated() { m["KP_\(i)"] = (code, "\(i)") }
        return m
    }()

    /// X11 keysym names for printable ASCII punctuation and Latin-1 (keysym value == code point).
    static let keysymChars: [String: Character] = {
        var m: [String: Character] = [:]
        let ascii: [(String, Character)] = [
            ("exclam", "!"), ("quotedbl", "\""), ("numbersign", "#"), ("dollar", "$"), ("percent", "%"),
            ("ampersand", "&"), ("apostrophe", "'"), ("quoteright", "'"), ("parenleft", "("), ("parenright", ")"),
            ("asterisk", "*"), ("plus", "+"), ("comma", ","), ("minus", "-"), ("period", "."), ("slash", "/"),
            ("colon", ":"), ("semicolon", ";"), ("less", "<"), ("equal", "="), ("greater", ">"), ("question", "?"),
            ("at", "@"), ("bracketleft", "["), ("backslash", "\\"), ("bracketright", "]"), ("asciicircum", "^"),
            ("underscore", "_"), ("grave", "`"), ("quoteleft", "`"), ("braceleft", "{"), ("bar", "|"),
            ("braceright", "}"), ("asciitilde", "~"),
        ]
        for (n, c) in ascii { m[n] = c }
        // 0xA0...0xFF in order.
        let latin1 = """
        nobreakspace exclamdown cent sterling currency yen brokenbar section diaeresis copyright ordfeminine \
        guillemotleft notsign hyphen registered macron degree plusminus twosuperior threesuperior acute mu \
        paragraph periodcentered cedilla onesuperior masculine guillemotright onequarter onehalf threequarters \
        questiondown Agrave Aacute Acircumflex Atilde Adiaeresis Aring AE Ccedilla Egrave Eacute Ecircumflex \
        Ediaeresis Igrave Iacute Icircumflex Idiaeresis ETH Ntilde Ograve Oacute Ocircumflex Otilde Odiaeresis \
        multiply Oslash Ugrave Uacute Ucircumflex Udiaeresis Yacute THORN ssharp agrave aacute acircumflex \
        atilde adiaeresis aring ae ccedilla egrave eacute ecircumflex ediaeresis igrave iacute icircumflex \
        idiaeresis eth ntilde ograve oacute ocircumflex otilde odiaeresis division oslash ugrave uacute \
        ucircumflex udiaeresis yacute thorn ydiaeresis
        """.split(separator: " ")
        for (i, n) in latin1.enumerated() { m[String(n)] = Character(Unicode.Scalar(0xA0 + i)!) }
        for (alias, n) in [("guillemetleft", "guillemotleft"), ("guillemetright", "guillemotright"),
                           ("ordmasculine", "masculine"), ("Eth", "ETH"), ("Thorn", "THORN"), ("Ooblique", "Oslash"),
                           ("oslash", "oslash")] { m[alias] = m[n] }
        return m
    }()

    /// Splits `super+c`, `ctrl++` and `+` into key names.
    static func split(_ chord: String) -> [String] {
        if chord == "+" { return ["+"] }
        var parts = chord.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        if chord.hasSuffix("++") { parts.append("+") }
        return parts
    }

    /// Parses an xdotool chord. Throws `Unknown key: <name>`.
    static func parse(_ chord: String, charMap: CharMap) throws -> [KeyPress] {
        let parts = split(chord)
        guard !parts.isEmpty else { throw ServiceError(.invalidRequest, "Unknown key: \(chord)") }
        return try parts.map { try keyPress($0, charMap: charMap) }
    }

    static func keyPress(_ name: String, charMap: CharMap) throws -> KeyPress {
        if let (code, flag) = modifiers[name] { return KeyPress(keyCode: code, flags: flag, string: nil, isModifier: true) }
        if let (code, s) = named[name] { return KeyPress(keyCode: code, flags: [], string: s) }
        let ch: Character
        if let c = keysymChars[name] { ch = c } else if name.count == 1, let c = name.first { ch = c } else {
            throw ServiceError(.invalidRequest, "Unknown key: \(name)")
        }
        guard let p = press(for: ch, charMap: charMap) else { throw ServiceError(.invalidRequest, "Unknown key: \(name)") }
        return p
    }

    /// The key press that produces `ch`; nil when the layout cannot type it.
    static func press(for ch: Character, charMap: CharMap) -> KeyPress? {
        if ch == "\n" || ch == "\r" { return KeyPress(keyCode: 36, flags: [], string: "\r") }
        if ch == "\t" { return KeyPress(keyCode: 48, flags: [], string: "\t") }
        if let (code, flags) = charMap[ch] { return KeyPress(keyCode: code, flags: flags, string: String(ch)) }
        // Letters typed with caps lock / shift in layouts that only map the other case.
        if let lower = ch.lowercased().first, lower != ch, let (code, flags) = charMap[lower] {
            return KeyPress(keyCode: code, flags: flags.union(.maskShift), string: String(ch))
        }
        return nil
    }

    // MARK: Layout map

    /// Reverse-walks the current keyboard layout with `UCKeyTranslate(kUCKeyActionDisplay)`:
    /// key codes 0…127 × the 8 combinations of shift/option/control, fewest modifiers winning.
    /// Must run on the main thread (TIS asserts the main queue on macOS 14+).
    @MainActor
    static func currentLayoutMap() -> CharMap {
        var map: CharMap = [:]
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
                ?? TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return map }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let kbdType = UInt32(LMGetKbdType())
        // Keypad keys produce the same characters as the main row; typing uses the main row.
        let keypadCodes: Set<Int> = [65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
        // Carbon modifier bits (>> 8): shift 0x02, option 0x08, control 0x10.
        let combos: [(UInt32, CGEventFlags)] = [
            (0, []), (0x02, .maskShift), (0x08, .maskAlternate), (0x10, .maskControl),
            (0x0A, [.maskShift, .maskAlternate]), (0x12, [.maskShift, .maskControl]),
            (0x18, [.maskAlternate, .maskControl]), (0x1A, [.maskShift, .maskAlternate, .maskControl]),
        ]
        data.withUnsafeBytes { buf in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for (mods, flags) in combos {
                for code in 0..<128 where !keypadCodes.contains(code) {
                    var dead: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var len = 0
                    let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), mods, kbdType,
                                                OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
                    guard status == noErr, len > 0 else { continue }
                    let s = String(utf16CodeUnits: chars, count: len)
                    guard s.count == 1, let ch = s.first, map[ch] == nil,
                          !(ch.unicodeScalars.first!.properties.generalCategory == .control) else { continue }
                    map[ch] = (CGKeyCode(code), flags)
                }
            }
        }
        return map
    }
}
