// Input to a window without bringing it to the front: window messages posted to the control under the point (mouse)
// or to the thread's focus window (keys), modifiers through the shared key state of an attached input queue, and
// `EM_REPLACESEL` for Edit/RichEdit text. `TCU_WINDOWS_INPUT=foreground` switches to SetForegroundWindow + SendInput
// for apps that ignore posted input (some XAML/WinUI surfaces), then hands the foreground back.
use super::apps::{class_name, thread_of};
use crate::keys::{self, Key};
use crate::rpc::DErr;
use crate::tree;
use std::time::Duration;
use windows::core::{BOOL, HSTRING};
use windows::Win32::Foundation::{HWND, LPARAM, POINT, WPARAM};
use windows::Win32::Graphics::Gdi::ScreenToClient;
use windows::Win32::System::Threading::{AttachThreadInput, GetCurrentThreadId};
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;

const MK_LBUTTON: usize = 0x1;
const MK_RBUTTON: usize = 0x2;
const MK_MBUTTON: usize = 0x10;
const EM_REPLACESEL: u32 = 0x00C2;
const PX_PER_NOTCH: f64 = 60.0; // ~3 lines at 100 % scale; TCU_WINDOWS_SCROLL_PX_PER_NOTCH calibrates per app

pub fn foreground_mode() -> bool {
    std::env::var("TCU_WINDOWS_INPUT").as_deref() == Ok("foreground")
}

fn px_per_notch() -> f64 {
    std::env::var("TCU_WINDOWS_SCROLL_PX_PER_NOTCH").ok().and_then(|v| v.parse().ok()).filter(|v: &f64| *v > 0.0).unwrap_or(PX_PER_NOTCH)
}

fn post(h: HWND, msg: u32, w: usize, l: isize) -> Result<(), DErr> {
    unsafe { PostMessageW(Some(h), msg, WPARAM(w), LPARAM(l)) }.map_err(|e| DErr::unknown(format!("Could not deliver input to the window: {e}")))
}

fn xy(x: i32, y: i32) -> isize {
    ((y as u16 as u32) << 16 | x as u16 as u32) as isize // MAKELPARAM: zero-extended
}

/// The deepest visible, enabled child of `top` under the screen point, with the point in its client coordinates.
fn child_at(top: HWND, sx: i32, sy: i32) -> (HWND, i32, i32) {
    let mut h = top;
    loop {
        let mut p = POINT { x: sx, y: sy };
        let _ = unsafe { ScreenToClient(h, &mut p) };
        let c = unsafe { ChildWindowFromPointEx(h, p, CWP_SKIPINVISIBLE | CWP_SKIPDISABLED | CWP_SKIPTRANSPARENT) };
        if c.is_invalid() || c == h {
            return (h, p.x, p.y);
        }
        h = c;
    }
}

/// Where keys go: the focus window of the target's GUI thread, if it lives in that window.
pub fn focus_of(top: HWND) -> HWND {
    let mut gi = GUITHREADINFO { cbSize: std::mem::size_of::<GUITHREADINFO>() as u32, ..Default::default() };
    if unsafe { GetGUIThreadInfo(thread_of(top), &mut gi) }.is_ok() && !gi.hwndFocus.is_invalid() && unsafe { GetAncestor(gi.hwndFocus, GA_ROOT) } == top {
        return gi.hwndFocus;
    }
    top
}

fn buttons(button: u8) -> (u32, u32, u32, usize) {
    match button {
        1 => (WM_RBUTTONDOWN, WM_RBUTTONUP, WM_RBUTTONDBLCLK, MK_RBUTTON),
        2 => (WM_MBUTTONDOWN, WM_MBUTTONUP, WM_MBUTTONDBLCLK, MK_MBUTTON),
        _ => (WM_LBUTTONDOWN, WM_LBUTTONUP, WM_LBUTTONDBLCLK, MK_LBUTTON),
    }
}

/// `button`: 0 left, 1 right, 2 middle. Every second press of a multi-click is a DBLCLK, like the real sequence.
pub fn click(top: HWND, sx: i32, sy: i32, button: u8, count: u32) -> Result<(), DErr> {
    if foreground_mode() {
        return foreground(top, || {
            let (down, up) = match button {
                1 => (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
                2 => (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP),
                _ => (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP),
            };
            with_cursor_at(sx, sy, || (0..count).try_for_each(|_| send(&[mouse(down, 0), mouse(up, 0)])))
        });
    }
    let (h, x, y) = child_at(top, sx, sy);
    let (down, up, dbl, mk) = buttons(button);
    post(h, WM_MOUSEMOVE, 0, xy(x, y))?;
    for i in 0..count {
        post(h, if i % 2 == 1 { dbl } else { down }, mk, xy(x, y))?;
        post(h, up, 0, xy(x, y))?;
    }
    Ok(())
}

/// Pixels → wheel notches at a screen point; positive `dy` scrolls down, positive `dx` right.
pub fn scroll(top: HWND, sx: i32, sy: i32, dx: f64, dy: f64) -> Result<(), DErr> {
    let ppn = px_per_notch();
    let (nx, ny) = (tree::wheel_notches(dx, ppn), tree::wheel_notches(dy, ppn));
    if foreground_mode() {
        return foreground(top, || {
            with_cursor_at(sx, sy, || {
                (0..ny.abs()).try_for_each(|_| send(&[mouse(MOUSEEVENTF_WHEEL, if ny > 0 { -120 } else { 120 })]))?;
                (0..nx.abs()).try_for_each(|_| send(&[mouse(MOUSEEVENTF_HWHEEL, if nx > 0 { 120 } else { -120 })]))
            })
        });
    }
    let (h, _, _) = child_at(top, sx, sy);
    let wheel = |msg: u32, delta: i32| post(h, msg, (delta as i16 as u16 as usize) << 16, xy(sx, sy)); // lParam: screen coords
    (0..ny.abs()).try_for_each(|_| wheel(WM_MOUSEWHEEL, if ny > 0 { -120 } else { 120 }))?;
    (0..nx.abs()).try_for_each(|_| wheel(WM_MOUSEHWHEEL, if nx > 0 { 120 } else { -120 }))
}

/// Press at the first point, move through the rest with the button held, release at the last. Points are screen pixels.
pub fn drag(top: HWND, path: &[(i32, i32)]) -> Result<(), DErr> {
    let (Some(&(fx, fy)), Some(&(tx, ty))) = (path.first(), path.last()) else { return Ok(()) };
    if foreground_mode() {
        return foreground(top, || {
            with_cursor_at(fx, fy, || {
                send(&[mouse(MOUSEEVENTF_LEFTDOWN, 0)])?;
                for &(x, y) in &steps(path) {
                    unsafe { SetCursorPos(x, y) }?;
                    std::thread::sleep(Duration::from_millis(5));
                }
                unsafe { SetCursorPos(tx, ty) }?;
                send(&[mouse(MOUSEEVENTF_LEFTUP, 0)])
            })
        });
    }
    let (h, x, y) = child_at(top, fx, fy);
    let to_client = |sx: i32, sy: i32| xy(x + sx - fx, y + sy - fy); // the pressed control keeps receiving (capture)
    post(h, WM_MOUSEMOVE, 0, xy(x, y))?;
    post(h, WM_LBUTTONDOWN, MK_LBUTTON, xy(x, y))?;
    for (sx, sy) in steps(path) {
        post(h, WM_MOUSEMOVE, MK_LBUTTON, to_client(sx, sy))?;
    }
    post(h, WM_LBUTTONUP, 0, to_client(tx, ty))
}

/// Intermediate points every ~10 px so drag handlers see motion.
fn steps(path: &[(i32, i32)]) -> Vec<(i32, i32)> {
    let mut out = Vec::new();
    for w in path.windows(2) {
        let ((ax, ay), (bx, by)) = (w[0], w[1]);
        let n = ((bx - ax).abs().max((by - ay).abs()) / 10).max(1);
        out.extend((1..=n).map(|s| (ax + (bx - ax) * s / n, ay + (by - ay) * s / n)));
    }
    out
}

/// A key as (virtual key, extra modifiers the layout needs, e.g. shift for '+' on US layouts).
fn resolve(k: Key) -> Result<(u16, Vec<u16>), DErr> {
    match k {
        Key::Vk(vk) => Ok((vk, vec![])),
        Key::Char(c) => {
            let mut buf = [0u16; 2];
            let units = c.encode_utf16(&mut buf);
            let r = if units.len() == 1 { unsafe { VkKeyScanW(units[0]) } } else { -1 };
            if r == -1 {
                return Err(DErr::invalid(format!("Unknown key: {c}")));
            }
            let (vk, shift) = ((r as u16) & 0xff, (r as u16) >> 8);
            let mods = [(1, keys::VK_SHIFT), (2, keys::VK_CONTROL), (4, keys::VK_MENU)].iter().filter(|(b, _)| shift & b != 0).map(|&(_, m)| m).collect();
            Ok((vk, mods))
        }
    }
}

/// Repeat count 1, scan code, extended bit, context (Alt) bit, previous-state and transition bits on key up.
fn key_lparam(vk: u16, up: bool, alt: bool) -> isize {
    let scan = unsafe { MapVirtualKeyW(vk as u32, MAPVK_VK_TO_VSC) } & 0xff;
    let mut l: u32 = 1 | (scan << 16) | if keys::is_extended(vk) { 1 << 24 } else { 0 };
    if alt {
        l |= 1 << 29;
    }
    if up {
        l |= (1 << 30) | (1 << 31);
    }
    l as isize
}

fn post_key(h: HWND, vk: u16, up: bool, alt: bool) -> Result<(), DErr> {
    let sys = alt || vk == keys::VK_MENU;
    let msg = match (sys, up) {
        (true, false) => WM_SYSKEYDOWN,
        (true, true) => WM_SYSKEYUP,
        (false, false) => WM_KEYDOWN,
        (false, true) => WM_KEYUP,
    };
    post(h, msg, vk as usize, key_lparam(vk, up, alt))
}

/// A chord as (modifiers, keys) in press order.
fn split(chord: &[Key]) -> Result<(Vec<u16>, Vec<u16>), DErr> {
    let (mut mods, mut main) = (Vec::new(), Vec::new());
    for &k in chord {
        let (vk, extra) = resolve(k)?;
        for m in extra {
            if !mods.contains(&m) {
                mods.push(m);
            }
        }
        if keys::is_modifier(vk) { mods.push(vk) } else { main.push(vk) }
    }
    Ok((mods, main))
}

/// `phase`: None = press and release, Some(true) = key down only, Some(false) = key up only.
pub fn keys(top: HWND, chord: &[Key], phase: Option<bool>) -> Result<(), DErr> {
    let (mods, main) = split(chord)?;
    let all: Vec<u16> = mods.iter().chain(&main).copied().collect();
    if foreground_mode() {
        return foreground(top, || {
            let mut ev = Vec::new();
            if phase != Some(false) {
                ev.extend(all.iter().map(|&vk| key_event(vk, false)));
            }
            if phase != Some(true) {
                ev.extend(all.iter().rev().map(|&vk| key_event(vk, true)));
            }
            send(&ev)
        });
    }
    let h = focus_of(top);
    let alt = mods.contains(&keys::VK_MENU);
    let send_all = || -> Result<(), DErr> {
        if phase != Some(false) {
            all.iter().try_for_each(|&vk| post_key(h, vk, false, alt && vk != keys::VK_MENU))?;
        }
        if phase != Some(true) {
            all.iter().rev().try_for_each(|&vk| post_key(h, vk, true, alt && vk != keys::VK_MENU))?;
        }
        Ok(())
    };
    if mods.is_empty() { send_all() } else { with_modifiers(h, &mods, send_all) }
}

/// Modifiers for posted keys: apps read them with GetKeyState, which follows the key state of the input queue.
/// Attach to the target thread's queue, mark the modifiers down, post, let the target drain, restore.
/// The drain is three WM_NULL round trips + 45 ms; a slow handler can still see modifiers released.
/// Upgrade path: TCU_WINDOWS_INPUT=foreground for that app.
fn with_modifiers(h: HWND, mods: &[u16], f: impl FnOnce() -> Result<(), DErr>) -> Result<(), DErr> {
    let (me, target) = (unsafe { GetCurrentThreadId() }, thread_of(h));
    let attached = unsafe { AttachThreadInput(me, target, true) }.as_bool();
    let mut old = [0u8; 256];
    let _ = unsafe { GetKeyboardState(&mut old) };
    let mut state = old;
    for &m in mods {
        state[m as usize] |= 0x80;
        let side = match m {
            keys::VK_CONTROL => Some(0xA2),
            keys::VK_SHIFT => Some(0xA0),
            keys::VK_MENU => Some(0xA4),
            _ => None,
        };
        if let Some(s) = side {
            state[s] |= 0x80;
        }
    }
    let _ = unsafe { SetKeyboardState(&state) };
    let r = f();
    for _ in 0..3 {
        unsafe { SendMessageTimeoutW(h, WM_NULL, WPARAM(0), LPARAM(0), SMTO_ABORTIFHUNG, 500, None) };
        std::thread::sleep(Duration::from_millis(15));
    }
    let _ = unsafe { SetKeyboardState(&old) };
    if attached {
        let _ = unsafe { AttachThreadInput(me, target, false) };
    }
    r
}

/// Text at the focus. Edit/RichEdit get one undoable `EM_REPLACESEL` (synchronous, no queue flooding); anything
/// else gets one `WM_CHAR` per UTF-16 unit, paced so the 10,000-message post queue limit is never reached.
pub fn type_text(top: HWND, text: &str) -> Result<usize, DErr> {
    let count = text.chars().count();
    if foreground_mode() {
        return foreground(top, || {
            let ev: Vec<INPUT> = tree::char_units(text).into_iter().flat_map(|u| [unicode(u, false), unicode(u, true)]).collect();
            ev.chunks(200).try_for_each(send)
        })
        .map(|_| count);
    }
    let h = focus_of(top);
    let class = class_name(h).to_ascii_lowercase();
    if class == "edit" || class.contains("richedit") {
        let s = HSTRING::from(tree::crlf(text));
        let mut res = 0usize;
        let ok = unsafe { SendMessageTimeoutW(h, EM_REPLACESEL, WPARAM(1), LPARAM(s.as_ptr() as isize), SMTO_ABORTIFHUNG, 5_000, Some(&mut res)) };
        if ok.0 == 0 {
            return Err(DErr::unknown("The text field did not accept the text."));
        }
        return Ok(count);
    }
    for (i, u) in tree::char_units(text).into_iter().enumerate() {
        post(h, WM_CHAR, u as usize, 1)?;
        if i % 500 == 499 {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    Ok(count)
}

// ---- foreground path ----

fn mouse(flags: MOUSE_EVENT_FLAGS, data: i32) -> INPUT {
    INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dwFlags: flags, mouseData: data as u32, ..Default::default() } } }
}
fn key_event(vk: u16, up: bool) -> INPUT {
    let mut flags = if up { KEYEVENTF_KEYUP } else { KEYBD_EVENT_FLAGS(0) };
    if keys::is_extended(vk) {
        flags |= KEYEVENTF_EXTENDEDKEY;
    }
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VIRTUAL_KEY(vk), dwFlags: flags, ..Default::default() } } }
}
fn unicode(u: u16, up: bool) -> INPUT {
    let flags = if up { KEYEVENTF_UNICODE | KEYEVENTF_KEYUP } else { KEYEVENTF_UNICODE };
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wScan: u, dwFlags: flags, ..Default::default() } } }
}
fn send(ev: &[INPUT]) -> Result<(), DErr> {
    let n = unsafe { SendInput(ev, std::mem::size_of::<INPUT>() as i32) };
    if n as usize != ev.len() {
        return Err(DErr::unknown("Input was blocked (UIPI: the target may run elevated)."));
    }
    Ok(())
}

fn with_cursor_at(x: i32, y: i32, f: impl FnOnce() -> Result<(), DErr>) -> Result<(), DErr> {
    let mut prev = POINT::default();
    let _ = unsafe { GetCursorPos(&mut prev) };
    unsafe { SetCursorPos(x, y) }?;
    let r = f();
    let _ = unsafe { SetCursorPos(prev.x, prev.y) };
    r
}

/// SetForegroundWindow is refused to background processes unless their thread shares input with the current
/// foreground thread; attach briefly, switch, act, then give the foreground back the same way.
pub fn activate(h: HWND) -> bool {
    unsafe {
        if IsIconic(h).as_bool() {
            let _ = ShowWindow(h, SW_RESTORE);
        }
        let fg = GetForegroundWindow();
        let (me, other) = (GetCurrentThreadId(), thread_of(fg));
        let attached = !fg.is_invalid() && other != me && AttachThreadInput(me, other, true).as_bool();
        let ok: BOOL = SetForegroundWindow(h);
        if attached {
            let _ = AttachThreadInput(me, other, false);
        }
        ok.as_bool()
    }
}

fn foreground(top: HWND, f: impl FnOnce() -> Result<(), DErr>) -> Result<(), DErr> {
    let prev = unsafe { GetForegroundWindow() };
    if prev != top && !activate(top) {
        return Err(DErr::unknown("Windows refused to bring the window to the front."));
    }
    std::thread::sleep(Duration::from_millis(50));
    let r = f();
    std::thread::sleep(Duration::from_millis(50));
    if prev != top && !prev.is_invalid() {
        activate(prev);
    }
    r
}

pub fn move_cursor(x: i32, y: i32) -> Result<(), DErr> {
    unsafe { SetCursorPos(x, y) }.map_err(DErr::from)
}

pub fn cursor() -> (i32, i32) {
    let mut p = POINT::default();
    let _ = unsafe { GetCursorPos(&mut p) };
    (p.x, p.y)
}
