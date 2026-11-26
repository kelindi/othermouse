// xdotool-style key chords ("ctrl+shift+Left", "KP_0", "super+c") → X keysyms.
// An embedded table of the keysym names models actually use; any single character maps through
// Latin-1 / Unicode keysyms, so typing never needs the table. Add names here when a model asks for one.

const NAMED: &[(&str, u32)] = &[
    ("BackSpace", 0xff08), ("Tab", 0xff09), ("ISO_Left_Tab", 0xfe20), ("Linefeed", 0xff0a), ("Clear", 0xff0b),
    ("Return", 0xff0d), ("Enter", 0xff0d), ("Pause", 0xff13), ("Scroll_Lock", 0xff14), ("Sys_Req", 0xff15),
    ("Escape", 0xff1b), ("Esc", 0xff1b), ("Delete", 0xffff), ("Home", 0xff50), ("Left", 0xff51), ("Up", 0xff52),
    ("Right", 0xff53), ("Down", 0xff54), ("Prior", 0xff55), ("Page_Up", 0xff55), ("Next", 0xff56),
    ("Page_Down", 0xff56), ("End", 0xff57), ("Begin", 0xff58), ("Select", 0xff60), ("Print", 0xff61),
    ("Execute", 0xff62), ("Insert", 0xff63), ("Undo", 0xff65), ("Redo", 0xff66), ("Menu", 0xff67), ("Find", 0xff68),
    ("Cancel", 0xff69), ("Help", 0xff6a), ("Break", 0xff6b), ("Num_Lock", 0xff7f),
    ("KP_Space", 0xff80), ("KP_Tab", 0xff89), ("KP_Enter", 0xff8d), ("KP_Home", 0xff95), ("KP_Left", 0xff96),
    ("KP_Up", 0xff97), ("KP_Right", 0xff98), ("KP_Down", 0xff99), ("KP_Prior", 0xff9a), ("KP_Page_Up", 0xff9a),
    ("KP_Next", 0xff9b), ("KP_Page_Down", 0xff9b), ("KP_End", 0xff9c), ("KP_Begin", 0xff9d), ("KP_Insert", 0xff9e),
    ("KP_Delete", 0xff9f), ("KP_Equal", 0xffbd), ("KP_Multiply", 0xffaa), ("KP_Add", 0xffab),
    ("KP_Separator", 0xffac), ("KP_Subtract", 0xffad), ("KP_Decimal", 0xffae), ("KP_Divide", 0xffaf),
    ("Shift_L", 0xffe1), ("Shift_R", 0xffe2), ("Control_L", 0xffe3), ("Control_R", 0xffe4), ("Caps_Lock", 0xffe5),
    ("Meta_L", 0xffe7), ("Meta_R", 0xffe8), ("Alt_L", 0xffe9), ("Alt_R", 0xffea), ("Super_L", 0xffeb),
    ("Super_R", 0xffec), ("Hyper_L", 0xffed), ("Hyper_R", 0xffee),
    ("space", 0x20), ("exclam", 0x21), ("quotedbl", 0x22), ("numbersign", 0x23), ("dollar", 0x24),
    ("percent", 0x25), ("ampersand", 0x26), ("apostrophe", 0x27), ("parenleft", 0x28), ("parenright", 0x29),
    ("asterisk", 0x2a), ("plus", 0x2b), ("comma", 0x2c), ("minus", 0x2d), ("period", 0x2e), ("slash", 0x2f),
    ("colon", 0x3a), ("semicolon", 0x3b), ("less", 0x3c), ("equal", 0x3d), ("greater", 0x3e), ("question", 0x3f),
    ("at", 0x40), ("bracketleft", 0x5b), ("backslash", 0x5c), ("bracketright", 0x5d), ("asciicircum", 0x5e),
    ("underscore", 0x5f), ("grave", 0x60), ("braceleft", 0x7b), ("bar", 0x7c), ("braceright", 0x7d),
    ("asciitilde", 0x7e),
    ("XF86AudioLowerVolume", 0x1008ff11), ("XF86AudioMute", 0x1008ff12), ("XF86AudioRaiseVolume", 0x1008ff13),
    ("XF86AudioPlay", 0x1008ff14), ("XF86AudioStop", 0x1008ff15), ("XF86AudioPrev", 0x1008ff16),
    ("XF86AudioNext", 0x1008ff17), ("XF86Back", 0x1008ff26), ("XF86Forward", 0x1008ff27),
];

/// Modifier aliases accepted in chords (xdotool's names plus the mac-ish ones models carry over).
fn modifier(name: &str) -> Option<u32> {
    Some(match name.to_ascii_lowercase().as_str() {
        "ctrl" | "control" => 0xffe3,
        "shift" => 0xffe1,
        "alt" | "option" | "opt" => 0xffe9,
        "super" | "win" | "cmd" | "command" | "meta" => 0xffeb,
        "hyper" => 0xffed,
        _ => return None,
    })
}

/// Keysym for one character (X11 keysym encoding: Latin-1 is identity, the rest is 0x01000000 + code point).
pub fn char_keysym(c: char) -> u32 {
    match c {
        '\n' | '\r' => 0xff0d,
        '\t' => 0xff09,
        '\u{8}' => 0xff08,
        c if (c as u32) < 0x100 => c as u32,
        c => 0x0100_0000 + c as u32,
    }
}

/// One key name → keysym.
pub fn keysym(name: &str) -> Option<u32> {
    if let Some(&(_, k)) = NAMED.iter().find(|(n, _)| *n == name) {
        return Some(k);
    }
    if let Some(&(_, k)) = NAMED.iter().find(|(n, _)| n.eq_ignore_ascii_case(name)) {
        return Some(k);
    }
    if let Some(m) = modifier(name) {
        return Some(m);
    }
    let mut chars = name.chars();
    if let (Some(c), None) = (chars.next(), chars.next()) {
        return Some(char_keysym(c));
    }
    if let Some(n) = name.strip_prefix('F').or_else(|| name.strip_prefix('f')).and_then(|n| n.parse::<u32>().ok()) {
        if (1..=35).contains(&n) {
            return Some(0xffbe + n - 1);
        }
    }
    if let Some(d) = name.strip_prefix("KP_").and_then(|d| d.parse::<u32>().ok()) {
        if d <= 9 {
            return Some(0xffb0 + d);
        }
    }
    if let Some(hex) = name.strip_prefix("0x").and_then(|h| u32::from_str_radix(h, 16).ok()) {
        return Some(hex);
    }
    if let Some(hex) = name.strip_prefix('U').and_then(|h| u32::from_str_radix(h, 16).ok()) {
        return Some(0x0100_0000 + hex);
    }
    None
}

/// "ctrl+shift+Left" → keysyms in press order. A literal "+" key is written `plus` (xdotool) or as a trailing "+".
pub fn chord(spec: &str) -> Result<Vec<u32>, String> {
    let spec = spec.trim();
    if spec.is_empty() {
        return Err("Key must not be empty.".into());
    }
    let mut parts: Vec<&str> = spec.split('+').collect();
    if spec.ends_with('+') {
        // "ctrl++" or "+": the last key is the plus sign itself
        while parts.last() == Some(&"") {
            parts.pop();
        }
        parts.push("plus");
    }
    parts
        .iter()
        .map(|p| keysym(p.trim()).ok_or_else(|| format!("Unknown key '{}' in '{}'.", p.trim(), spec)))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chords() {
        assert_eq!(chord("ctrl+shift+Left").unwrap(), vec![0xffe3, 0xffe1, 0xff51]);
        assert_eq!(chord("super+c").unwrap(), vec![0xffeb, 0x63]);
        assert_eq!(chord("Return").unwrap(), vec![0xff0d]);
        assert_eq!(chord("KP_0").unwrap(), vec![0xffb0]);
        assert_eq!(chord("F12").unwrap(), vec![0xffc9]);
        assert_eq!(chord("ctrl++").unwrap(), vec![0xffe3, 0x2b]);
        assert_eq!(chord("A").unwrap(), vec![0x41]);
        assert_eq!(chord("é").unwrap(), vec![0xe9]);
        assert_eq!(chord("€").unwrap(), vec![0x0100_20ac]);
        assert_eq!(chord("page_down").unwrap(), vec![0xff56]);
        assert!(chord("ctrl+Nope").unwrap_err().contains("Unknown key 'Nope'"));
        assert!(chord("").is_err());
    }
}
