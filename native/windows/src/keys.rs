// xdotool-style key chords ("ctrl+shift+Left", "KP_0", "super+c") → Windows virtual-key codes.
// Single characters that are not letters or digits stay `Key::Char`; win/input.rs maps them through the current
// keyboard layout (`VkKeyScanW`), the Windows analogue of macOS `UCKeyTranslate`.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Key {
    Vk(u16),
    Char(char),
}

pub const VK_SHIFT: u16 = 0x10;
pub const VK_CONTROL: u16 = 0x11;
pub const VK_MENU: u16 = 0x12; // Alt
pub const VK_LWIN: u16 = 0x5B;

const NAMED: &[(&str, u16)] = &[
    ("BackSpace", 0x08), ("Tab", 0x09), ("ISO_Left_Tab", 0x09), ("Clear", 0x0C), ("Return", 0x0D), ("Enter", 0x0D),
    ("Linefeed", 0x0D), ("Pause", 0x13), ("Break", 0x13), ("Caps_Lock", 0x14), ("Escape", 0x1B), ("Esc", 0x1B),
    ("space", 0x20), ("Prior", 0x21), ("Page_Up", 0x21), ("Next", 0x22), ("Page_Down", 0x22), ("End", 0x23),
    ("Home", 0x24), ("Left", 0x25), ("Up", 0x26), ("Right", 0x27), ("Down", 0x28), ("Select", 0x29), ("Print", 0x2C),
    ("Execute", 0x2B), ("Insert", 0x2D), ("Delete", 0x2E), ("Help", 0x2F), ("Menu", 0x5D), ("Num_Lock", 0x90),
    ("Scroll_Lock", 0x91), ("Sys_Req", 0x2C), ("Cancel", 0x03),
    ("KP_Enter", 0x0D), ("KP_Space", 0x20), ("KP_Tab", 0x09), ("KP_Home", 0x24), ("KP_Left", 0x25), ("KP_Up", 0x26),
    ("KP_Right", 0x27), ("KP_Down", 0x28), ("KP_Prior", 0x21), ("KP_Page_Up", 0x21), ("KP_Next", 0x22),
    ("KP_Page_Down", 0x22), ("KP_End", 0x23), ("KP_Begin", 0x0C), ("KP_Insert", 0x2D), ("KP_Delete", 0x2E),
    ("KP_Multiply", 0x6A), ("KP_Add", 0x6B), ("KP_Separator", 0x6C), ("KP_Subtract", 0x6D), ("KP_Decimal", 0x6E),
    ("KP_Divide", 0x6F), ("KP_Equal", 0xBB),
    ("Shift_L", 0xA0), ("Shift_R", 0xA1), ("Control_L", 0xA2), ("Control_R", 0xA3), ("Alt_L", 0xA4), ("Alt_R", 0xA5),
    ("Meta_L", 0xA4), ("Meta_R", 0xA5), ("Super_L", 0x5B), ("Super_R", 0x5C), ("Hyper_L", 0x5B), ("Hyper_R", 0x5C),
    ("XF86AudioLowerVolume", 0xAE), ("XF86AudioMute", 0xAD), ("XF86AudioRaiseVolume", 0xAF), ("XF86AudioPlay", 0xB3),
    ("XF86AudioStop", 0xB2), ("XF86AudioPrev", 0xB1), ("XF86AudioNext", 0xB0), ("XF86Back", 0xA6), ("XF86Forward", 0xA7),
];

/// X11 Latin-1 keysym names → the character they type (layout-mapped like any other character).
const LATIN1: &[(&str, char)] = &[
    ("exclam", '!'), ("quotedbl", '"'), ("numbersign", '#'), ("dollar", '$'), ("percent", '%'), ("ampersand", '&'),
    ("apostrophe", '\''), ("quoteright", '\''), ("parenleft", '('), ("parenright", ')'), ("asterisk", '*'),
    ("plus", '+'), ("comma", ','), ("minus", '-'), ("period", '.'), ("slash", '/'), ("colon", ':'),
    ("semicolon", ';'), ("less", '<'), ("equal", '='), ("greater", '>'), ("question", '?'), ("at", '@'),
    ("bracketleft", '['), ("backslash", '\\'), ("bracketright", ']'), ("asciicircum", '^'), ("underscore", '_'),
    ("grave", '`'), ("quoteleft", '`'), ("braceleft", '{'), ("bar", '|'), ("braceright", '}'), ("asciitilde", '~'),
];

/// Modifier aliases (xdotool's plus the mac-ish ones models carry over). `fn` has no Windows key and is ignored.
fn modifier(name: &str) -> Option<Option<u16>> {
    Some(match name.to_ascii_lowercase().as_str() {
        "ctrl" | "control" => Some(VK_CONTROL),
        "shift" => Some(VK_SHIFT),
        "alt" | "option" | "opt" | "meta" => Some(VK_MENU),
        "super" | "win" | "cmd" | "command" | "hyper" => Some(VK_LWIN),
        "fn" => None,
        _ => return None,
    })
}

pub fn is_modifier(vk: u16) -> bool {
    matches!(vk, VK_SHIFT | VK_CONTROL | VK_MENU | VK_LWIN | 0x5C | 0xA0..=0xA5)
}

/// One key name → key. `None` = unknown; `Some(None)` = a key with no Windows equivalent (`fn`).
pub fn key(name: &str) -> Option<Option<Key>> {
    let exact = |n: &str| NAMED.iter().find(|(k, _)| *k == n).map(|&(_, v)| Key::Vk(v));
    if let Some(k) = exact(name).or_else(|| NAMED.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|&(_, v)| Key::Vk(v))) {
        return Some(Some(k));
    }
    if let Some(m) = modifier(name) {
        return Some(m.map(Key::Vk));
    }
    if let Some(&(_, c)) = LATIN1.iter().find(|(k, _)| *k == name) {
        return Some(Some(Key::Char(c)));
    }
    let mut chars = name.chars();
    if let (Some(c), None) = (chars.next(), chars.next()) {
        return Some(Some(char_key(c)));
    }
    if let Some(n) = name.strip_prefix(['F', 'f']).and_then(|n| n.parse::<u16>().ok()) {
        if (1..=24).contains(&n) {
            return Some(Some(Key::Vk(0x70 + n - 1)));
        }
    }
    if let Some(d) = name.strip_prefix("KP_").and_then(|d| d.parse::<u16>().ok()) {
        if d <= 9 {
            return Some(Some(Key::Vk(0x60 + d)));
        }
    }
    None
}

/// Letters and digits have layout-independent virtual keys; everything else goes through the layout.
pub fn char_key(c: char) -> Key {
    match c {
        'a'..='z' => Key::Vk(c.to_ascii_uppercase() as u16),
        'A'..='Z' | '0'..='9' => Key::Vk(c as u16),
        ' ' => Key::Vk(0x20),
        '\n' | '\r' => Key::Vk(0x0D),
        '\t' => Key::Vk(0x09),
        c => Key::Char(c),
    }
}

/// "ctrl+shift+Left" → keys in press order. A literal "+" is written `plus` or as a trailing "+" ("ctrl++").
pub fn chord(spec: &str) -> Result<Vec<Key>, String> {
    let spec = spec.trim();
    if spec.is_empty() {
        return Err("Unknown key: ".into());
    }
    let mut parts: Vec<&str> = spec.split('+').collect();
    if spec.ends_with('+') {
        while parts.last() == Some(&"") {
            parts.pop();
        }
        parts.push("plus");
    }
    let mut out = Vec::new();
    for p in parts {
        match key(p.trim()) {
            Some(Some(k)) => out.push(k),
            Some(None) => {}
            None => return Err(format!("Unknown key: {}", p.trim())),
        }
    }
    if out.is_empty() {
        return Err(format!("Unknown key: {spec}"));
    }
    Ok(out)
}

/// Keys that need the extended-key bit (bit 24 of a key message's lParam, `KEYEVENTF_EXTENDEDKEY` for SendInput).
pub fn is_extended(vk: u16) -> bool {
    matches!(vk, 0x21..=0x28 | 0x2D | 0x2E | 0x5B | 0x5C | 0x5D | 0x6F | 0x90 | 0xA3 | 0xA5 | 0x2C)
}

#[cfg(test)]
mod tests {
    use super::*;
    use Key::*;

    #[test]
    fn chords() {
        assert_eq!(chord("ctrl+shift+Left").unwrap(), vec![Vk(0x11), Vk(0x10), Vk(0x25)]);
        assert_eq!(chord("super+c").unwrap(), vec![Vk(0x5B), Vk(0x43)]);
        assert_eq!(chord("Return").unwrap(), vec![Vk(0x0D)]);
        assert_eq!(chord("KP_0").unwrap(), vec![Vk(0x60)]);
        assert_eq!(chord("F12").unwrap(), vec![Vk(0x7B)]);
        assert_eq!(chord("ctrl++").unwrap(), vec![Vk(0x11), Char('+')]);
        assert_eq!(chord("ctrl+plus").unwrap(), vec![Vk(0x11), Char('+')]);
        assert_eq!(chord("A").unwrap(), vec![Vk(0x41)]);
        assert_eq!(chord("é").unwrap(), vec![Char('é')]);
        assert_eq!(chord("page_down").unwrap(), vec![Vk(0x22)]);
        assert_eq!(chord("fn+Delete").unwrap(), vec![Vk(0x2E)]);
        assert_eq!(chord("alt+F4").unwrap(), vec![Vk(0x12), Vk(0x73)]);
        assert_eq!(chord("ctrl+Nope").unwrap_err(), "Unknown key: Nope");
        assert_eq!(chord("").unwrap_err(), "Unknown key: ");
        assert!(is_modifier(VK_CONTROL) && !is_modifier(0x41));
        assert!(is_extended(0x25) && !is_extended(0x41));
    }
}
