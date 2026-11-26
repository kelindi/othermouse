// Key chord → CDP Input.dispatchKeyEvent parameters.

export interface KeyDef { key: string; code: string; keyCode: number; text?: string; location?: number }

const MODS: Record<string, { key: string; code: string; keyCode: number; bit: number }> = {
  ctrl: { key: "Control", code: "ControlLeft", keyCode: 17, bit: 2 },
  shift: { key: "Shift", code: "ShiftLeft", keyCode: 16, bit: 8 },
  alt: { key: "Alt", code: "AltLeft", keyCode: 18, bit: 1 },
  super: { key: "Meta", code: "MetaLeft", keyCode: 91, bit: 4 },
};
const MOD_ALIASES: Record<string, keyof typeof MODS> = {
  ctrl: "ctrl", control: "ctrl", Control: "ctrl", Control_L: "ctrl", Control_R: "ctrl", Ctrl: "ctrl",
  shift: "shift", Shift: "shift", Shift_L: "shift", Shift_R: "shift",
  alt: "alt", option: "alt", Alt: "alt", Alt_L: "alt", Alt_R: "alt", Meta_L: "alt",
  super: "super", cmd: "super", command: "super", Super_L: "super", Super_R: "super", Hyper_L: "super", Meta: "super", meta: "super",
};

const NAMED: Record<string, KeyDef> = {
  Return: { key: "Enter", code: "Enter", keyCode: 13, text: "\r" },
  Enter: { key: "Enter", code: "Enter", keyCode: 13, text: "\r" },
  Tab: { key: "Tab", code: "Tab", keyCode: 9 },
  space: { key: " ", code: "Space", keyCode: 32, text: " " },
  BackSpace: { key: "Backspace", code: "Backspace", keyCode: 8 },
  Backspace: { key: "Backspace", code: "Backspace", keyCode: 8 },
  Delete: { key: "Delete", code: "Delete", keyCode: 46 },
  Escape: { key: "Escape", code: "Escape", keyCode: 27 },
  Home: { key: "Home", code: "Home", keyCode: 36 },
  End: { key: "End", code: "End", keyCode: 35 },
  Page_Up: { key: "PageUp", code: "PageUp", keyCode: 33 },
  Prior: { key: "PageUp", code: "PageUp", keyCode: 33 },
  Page_Down: { key: "PageDown", code: "PageDown", keyCode: 34 },
  Next: { key: "PageDown", code: "PageDown", keyCode: 34 },
  Left: { key: "ArrowLeft", code: "ArrowLeft", keyCode: 37 },
  Up: { key: "ArrowUp", code: "ArrowUp", keyCode: 38 },
  Right: { key: "ArrowRight", code: "ArrowRight", keyCode: 39 },
  Down: { key: "ArrowDown", code: "ArrowDown", keyCode: 40 },
  Insert: { key: "Insert", code: "Insert", keyCode: 45 },
  Caps_Lock: { key: "CapsLock", code: "CapsLock", keyCode: 20 },
  KP_Enter: { key: "Enter", code: "NumpadEnter", keyCode: 13, text: "\r", location: 3 },
  KP_Add: { key: "+", code: "NumpadAdd", keyCode: 107, text: "+", location: 3 },
  KP_Subtract: { key: "-", code: "NumpadSubtract", keyCode: 109, text: "-", location: 3 },
  KP_Multiply: { key: "*", code: "NumpadMultiply", keyCode: 106, text: "*", location: 3 },
  KP_Divide: { key: "/", code: "NumpadDivide", keyCode: 111, text: "/", location: 3 },
  KP_Decimal: { key: ".", code: "NumpadDecimal", keyCode: 110, text: ".", location: 3 },
  KP_Equal: { key: "=", code: "NumpadEqual", keyCode: 187, text: "=", location: 3 },
};
for (let i = 1; i <= 20; i++) NAMED[`F${i}`] = { key: `F${i}`, code: `F${i}`, keyCode: 111 + i };
for (let i = 0; i <= 9; i++) NAMED[`KP_${i}`] = { key: String(i), code: `Numpad${i}`, keyCode: 96 + i, text: String(i), location: 3 };

// X11 Latin-1 keysym names → characters.
const LATIN1: Record<string, string> = {
  exclam: "!", quotedbl: '"', numbersign: "#", dollar: "$", percent: "%", ampersand: "&", apostrophe: "'", quoteright: "'",
  parenleft: "(", parenright: ")", asterisk: "*", plus: "+", comma: ",", minus: "-", period: ".", slash: "/", colon: ":",
  semicolon: ";", less: "<", equal: "=", greater: ">", question: "?", at: "@", bracketleft: "[", backslash: "\\",
  bracketright: "]", asciicircum: "^", underscore: "_", grave: "`", quoteleft: "`", braceleft: "{", bar: "|",
  braceright: "}", asciitilde: "~",
};

const PUNCT_CODES: Record<string, [string, number]> = {
  " ": ["Space", 32], "-": ["Minus", 189], "=": ["Equal", 187], "[": ["BracketLeft", 219], "]": ["BracketRight", 221],
  "\\": ["Backslash", 220], ";": ["Semicolon", 186], "'": ["Quote", 222], ",": ["Comma", 188], ".": ["Period", 190],
  "/": ["Slash", 191], "`": ["Backquote", 192],
};
const SHIFTED: Record<string, string> = {
  "!": "1", "@": "2", "#": "3", $: "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0", _: "-", "+": "=",
  "{": "[", "}": "]", "|": "\\", ":": ";", '"': "'", "<": ",", ">": ".", "?": "/", "~": "`",
};

/** Key definition for one printable character (US layout). */
export function charKey(ch: string): KeyDef {
  if (/^[a-z]$/i.test(ch)) return { key: ch, code: `Key${ch.toUpperCase()}`, keyCode: ch.toUpperCase().charCodeAt(0), text: ch };
  if (/^[0-9]$/.test(ch)) return { key: ch, code: `Digit${ch}`, keyCode: ch.charCodeAt(0), text: ch };
  const base = SHIFTED[ch] ?? ch;
  const p = PUNCT_CODES[base] ?? (/^[0-9]$/.test(base) ? [`Digit${base}`, base.charCodeAt(0)] as [string, number] : undefined);
  if (p) return { key: ch, code: p[0], keyCode: p[1], text: ch };
  return { key: ch, code: "", keyCode: 0, text: ch };
}

export interface Chord { modifiers: number; modKeys: (typeof MODS)[string][]; key?: KeyDef }

export function parseChord(chord: string): Chord {
  const parts = chord === "+" ? ["+"] : chord.split(/\+(?!$)/);
  const out: Chord = { modifiers: 0, modKeys: [] };
  for (const part of parts) {
    const mod = MOD_ALIASES[part];
    if (mod) {
      const m = MODS[mod]!;
      if (!(out.modifiers & m.bit)) { out.modifiers |= m.bit; out.modKeys.push(m); }
      continue;
    }
    if (part === "fn") continue;
    let def = NAMED[part];
    if (!def) {
      const ch = LATIN1[part] ?? ([...part].length === 1 ? part : undefined);
      if (ch === undefined) throw new Error(`Unknown key: ${part}`);
      def = charKey(ch);
    }
    out.key = def;
  }
  return out;
}

/** True for ⌘C/⌘V/⌘X (and ctrl variants): native clipboard shortcuts are refused. */
export function isClipboardShortcut(c: Chord): boolean {
  const k = c.key?.key.toLowerCase();
  return (c.modifiers & (4 | 2)) !== 0 && (k === "c" || k === "v" || k === "x");
}

export type KeyEvent = Record<string, unknown>;

/** CDP events for pressing (and releasing, unless `hold`) a chord. */
export function chordEvents(c: Chord): { down: KeyEvent[]; up: KeyEvent[] } {
  const down: KeyEvent[] = [];
  const up: KeyEvent[] = [];
  let mods = 0;
  for (const m of c.modKeys) {
    mods |= m.bit;
    down.push({ type: "rawKeyDown", modifiers: mods, key: m.key, code: m.code, windowsVirtualKeyCode: m.keyCode });
  }
  if (c.key) {
    const k = c.key;
    // Text is only produced without ctrl/meta (alt may still type on mac, but CDP needs text explicitly).
    const text = (mods & (2 | 4)) === 0 ? (mods & 8 && k.text && /^[a-z]$/.test(k.text) ? k.text.toUpperCase() : k.text) : undefined;
    const base = { modifiers: mods, key: text && text.length === 1 && text !== "\r" ? text : k.key, code: k.code, windowsVirtualKeyCode: k.keyCode,
      ...(k.location ? { location: k.location } : {}) };
    down.push({ type: text ? "keyDown" : "rawKeyDown", ...base, ...(text ? { text, unmodifiedText: text } : {}),
      ...(mods & 4 ? { commands: macCommands(k.key, mods) } : {}) });
    up.push({ type: "keyUp", ...base });
  }
  for (const m of [...c.modKeys].reverse()) {
    mods &= ~m.bit;
    up.push({ type: "keyUp", modifiers: mods, key: m.key, code: m.code, windowsVirtualKeyCode: m.keyCode });
  }
  return { down, up };
}

// Editing commands Chrome on macOS only performs when told (⌘A etc. are not handled by the renderer from raw keys).
function macCommands(key: string, mods: number): string[] {
  if (process.platform !== "darwin") return [];
  const shift = (mods & 8) !== 0;
  const map: Record<string, string> = {
    a: "selectAll", z: shift ? "redo" : "undo", ArrowLeft: shift ? "moveToBeginningOfLineAndModifySelection" : "moveToBeginningOfLine",
    ArrowRight: shift ? "moveToEndOfLineAndModifySelection" : "moveToEndOfLine", ArrowUp: shift ? "moveToBeginningOfDocumentAndModifySelection" : "moveToBeginningOfDocument",
    ArrowDown: shift ? "moveToEndOfDocumentAndModifySelection" : "moveToEndOfDocument", Backspace: "deleteToBeginningOfLine",
  };
  const c = map[key.length === 1 ? key.toLowerCase() : key];
  return c ? [c] : [];
}
