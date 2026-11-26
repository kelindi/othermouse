// X11: EWMH window enumeration, window-bounded JPEG screenshots with the cursor drawn, XTest input, CLIPBOARD.
use crate::ipc::DErr;
use crate::keys;
use base64::Engine as _;
use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use x11rb::connection::Connection;
use x11rb::protocol::xfixes::ConnectionExt as _;
use x11rb::protocol::xproto::*;
use x11rb::protocol::xtest::ConnectionExt as _;
use x11rb::protocol::Event;
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;
use x11rb::CURRENT_TIME;

#[derive(Clone, Debug)]
pub struct Win {
    pub id: u32,
    pub title: String,
    pub pid: u32,
    pub instance: String,
    pub class: String,
    /// Root-relative client area.
    pub x: i32,
    pub y: i32,
    pub w: u32,
    pub h: u32,
    pub transient_for: u32,
}

pub struct X {
    pub conn: Arc<RustConnection>,
    pub root: u32,
    pub screen_w: u32,
    pub screen_h: u32,
    atoms: Mutex<HashMap<String, u32>>,
    min_keycode: u8,
    max_keycode: u8,
    clip: Clipboard,
    /// Scale the drawn cursor to this height in pixels (`--mouse-size-px`).
    pub mouse_size_px: Option<u32>,
}

fn sleep_ms(ms: u64) {
    std::thread::sleep(Duration::from_millis(ms));
}

impl X {
    pub fn connect() -> Result<X, DErr> {
        let (conn, screen) = RustConnection::connect(None).map_err(|e| DErr::unknown(format!("Cannot open the X display ($DISPLAY): {e}")))?;
        let conn = Arc::new(conn);
        let s = &conn.setup().roots[screen];
        let (root, screen_w, screen_h) = (s.root, s.width_in_pixels as u32, s.height_in_pixels as u32);
        let (min_keycode, max_keycode) = (conn.setup().min_keycode, conn.setup().max_keycode);
        conn.xtest_get_version(2, 2)?.reply().map_err(|_| DErr::unknown("The X server lacks the XTEST extension."))?;
        let _ = conn.xfixes_query_version(5, 0)?.reply();
        let x = X { clip: Clipboard::start(conn.clone(), root)?, conn, root, screen_w, screen_h, atoms: Mutex::new(HashMap::new()), min_keycode, max_keycode, mouse_size_px: None };
        Ok(x)
    }

    pub fn atom(&self, name: &str) -> u32 {
        if let Some(a) = self.atoms.lock().unwrap().get(name) {
            return *a;
        }
        let a = self.conn.intern_atom(false, name.as_bytes()).ok().and_then(|c| c.reply().ok()).map(|r| r.atom).unwrap_or(0);
        self.atoms.lock().unwrap().insert(name.to_string(), a);
        a
    }

    fn prop(&self, win: u32, name: &str) -> Option<GetPropertyReply> {
        let atom = self.atom(name);
        self.conn.get_property(false, win, atom, AtomEnum::ANY, 0, 1 << 20).ok()?.reply().ok().filter(|r| r.format != 0)
    }
    fn prop32(&self, win: u32, name: &str) -> Vec<u32> {
        self.prop(win, name).and_then(|r| r.value32().map(|v| v.collect())).unwrap_or_default()
    }
    fn prop_str(&self, win: u32, name: &str) -> Option<String> {
        self.prop(win, name).map(|r| String::from_utf8_lossy(&r.value).trim_end_matches('\0').to_string())
    }

    fn sync(&self) {
        let _ = self.conn.get_input_focus().ok().and_then(|c| c.reply().ok());
    }

    /// Managed top-level windows in stacking order (bottom first), docks and desktops excluded.
    pub fn windows(&self) -> Vec<Win> {
        let mut ids = self.prop32(self.root, "_NET_CLIENT_LIST_STACKING");
        if ids.is_empty() {
            ids = self.prop32(self.root, "_NET_CLIENT_LIST");
        }
        let skip = [self.atom("_NET_WM_WINDOW_TYPE_DOCK"), self.atom("_NET_WM_WINDOW_TYPE_DESKTOP")];
        ids.into_iter()
            .filter(|&w| !self.prop32(w, "_NET_WM_WINDOW_TYPE").iter().any(|t| skip.contains(t)))
            .filter_map(|w| self.window(w).ok())
            .collect()
    }

    pub fn window(&self, id: u32) -> Result<Win, DErr> {
        let unavailable = || DErr { code: -10007, name: "runningApplicationNotFound", message: format!("Window {id} is unavailable.") };
        let attrs = self.conn.get_window_attributes(id).map_err(|_| unavailable())?.reply().map_err(|_| unavailable())?;
        if attrs.map_state != MapState::VIEWABLE {
            return Err(unavailable());
        }
        let geo = self.conn.get_geometry(id)?.reply().map_err(|_| unavailable())?;
        let pos = self.conn.translate_coordinates(id, self.root, 0, 0)?.reply().map_err(|_| unavailable())?;
        let class = self.prop(id, "WM_CLASS").map(|r| r.value).unwrap_or_default();
        let mut parts = class.split(|b| *b == 0).map(|s| String::from_utf8_lossy(s).to_string());
        Ok(Win {
            id,
            title: self.prop_str(id, "_NET_WM_NAME").or_else(|| self.prop_str(id, "WM_NAME")).unwrap_or_default(),
            pid: self.prop32(id, "_NET_WM_PID").first().copied().unwrap_or(0),
            instance: parts.next().unwrap_or_default(),
            class: parts.next().unwrap_or_default(),
            x: pos.dst_x as i32,
            y: pos.dst_y as i32,
            w: geo.width as u32,
            h: geo.height as u32,
            transient_for: self.prop32(id, "WM_TRANSIENT_FOR").first().copied().unwrap_or(0),
        })
    }

    /// The topmost managed window transient for `id` (a dialog of that window), if any.
    pub fn modal_of(&self, id: u32) -> Option<Win> {
        self.windows().into_iter().rev().find(|w| w.transient_for == id && w.id != id)
    }

    /// Window-bounded JPEG with the pointer drawn; returns (data URL, width, height).
    pub fn screenshot(&self, win: Option<&Win>) -> Result<(String, u32, u32), DErr> {
        let (x0, y0, w0, h0) = win.map(|w| (w.x, w.y, w.w as i32, w.h as i32)).unwrap_or((0, 0, self.screen_w as i32, self.screen_h as i32));
        let (x, y) = (x0.max(0), y0.max(0));
        let w = (x0 + w0).min(self.screen_w as i32) - x;
        let h = (y0 + h0).min(self.screen_h as i32) - y;
        if w <= 0 || h <= 0 {
            return Err(DErr::unknown("The window is off screen; nothing to capture."));
        }
        let img = self.conn.get_image(ImageFormat::Z_PIXMAP, self.root, x as i16, y as i16, w as u16, h as u16, !0)?.reply()?;
        let bpp = img.data.len() / (w as usize * h as usize);
        if bpp != 4 {
            return Err(DErr::unknown(format!("Unsupported X image format ({} bytes per pixel).", bpp)));
        }
        let mut rgb = Vec::with_capacity(w as usize * h as usize * 3);
        for px in img.data.chunks_exact(4) {
            rgb.extend_from_slice(&[px[2], px[1], px[0]]); // BGRX little-endian
        }
        if let Ok(c) = self.conn.xfixes_get_cursor_image().map_err(DErr::from).and_then(|c| c.reply().map_err(DErr::from)) {
            let scale = self.mouse_size_px.map(|px| px as f32 / c.height.max(1) as f32).unwrap_or(1.0);
            let cursor = Cursor { x: c.x as i32, y: c.y as i32, w: c.width as u32, h: c.height as u32, xhot: c.xhot as i32, yhot: c.yhot as i32, argb: &c.cursor_image };
            draw_cursor(&mut rgb, w as u32, h as u32, x, y, &cursor, scale);
        }
        let mut jpeg = Vec::new();
        jpeg_encoder::Encoder::new(&mut jpeg, 80).encode(&rgb, w as u16, h as u16, jpeg_encoder::ColorType::Rgb)?;
        Ok((format!("data:image/jpeg;base64,{}", base64::engine::general_purpose::STANDARD.encode(jpeg)), w as u32, h as u32))
    }

    // ---- input (XTest) ----

    pub fn pointer(&self) -> (i32, i32) {
        self.conn.query_pointer(self.root).ok().and_then(|c| c.reply().ok()).map(|r| (r.root_x as i32, r.root_y as i32)).unwrap_or((0, 0))
    }

    pub fn move_to(&self, x: i32, y: i32) -> Result<(), DErr> {
        self.conn.xtest_fake_input(MOTION_NOTIFY_EVENT, 0, CURRENT_TIME, self.root, x as i16, y as i16, 0)?;
        self.sync();
        Ok(())
    }

    pub fn button(&self, button: u8, down: bool) -> Result<(), DErr> {
        let t = if down { BUTTON_PRESS_EVENT } else { BUTTON_RELEASE_EVENT };
        self.conn.xtest_fake_input(t, button, CURRENT_TIME, self.root, 0, 0, 0)?;
        self.sync();
        Ok(())
    }

    /// Raise `win` without activating it when another window covers the point (pointer input lands on the topmost window).
    pub fn ensure_on_top_at(&self, win: &Win, x: i32, y: i32) -> Result<(), DErr> {
        let covering = self.windows().into_iter().rev().find(|w| x >= w.x && y >= w.y && x < w.x + w.w as i32 && y < w.y + w.h as i32);
        if covering.is_some_and(|c| c.id != win.id) {
            // Restack the WM frame directly (no _NET_ACTIVE_WINDOW, so no focus change);
            // a WM that refuses foreign restacks needs activate_window instead.
            let frame = self.frame_of(win.id);
            self.conn.configure_window(frame, &ConfigureWindowAux::new().stack_mode(StackMode::ABOVE))?;
            self.sync();
            sleep_ms(50);
        }
        Ok(())
    }

    fn frame_of(&self, mut w: u32) -> u32 {
        loop {
            match self.conn.query_tree(w).ok().and_then(|c| c.reply().ok()) {
                Some(t) if t.parent != self.root && t.parent != 0 => w = t.parent,
                _ => return w,
            }
        }
    }

    /// Keyboard input goes to the X focus. Point it at `win` (no WM activation, no raise) and return what to restore.
    pub fn focus_for_keys(&self, win: u32) -> Result<Option<u32>, DErr> {
        let prev = self.conn.get_input_focus()?.reply()?.focus;
        if prev == win {
            return Ok(None);
        }
        self.conn.set_input_focus(InputFocus::PARENT, win, CURRENT_TIME)?;
        self.sync();
        sleep_ms(30);
        Ok(Some(prev))
    }

    pub fn restore_focus(&self, prev: Option<u32>) {
        if let Some(p) = prev {
            sleep_ms(30);
            let _ = self.conn.set_input_focus(InputFocus::PARENT, p, CURRENT_TIME);
            self.sync();
        }
    }

    fn mapping(&self) -> Result<(usize, Vec<u32>), DErr> {
        let count = self.max_keycode - self.min_keycode + 1;
        let r = self.conn.get_keyboard_mapping(self.min_keycode, count)?.reply()?;
        Ok((r.keysyms_per_keycode as usize, r.keysyms))
    }

    /// keysym → (keycode, needs shift, temporary remap to undo).
    fn keycode(&self, keysym: u32) -> Result<(u8, bool, bool), DErr> {
        let (per, syms) = self.mapping()?;
        for (i, chunk) in syms.chunks(per).enumerate() {
            let code = self.min_keycode + i as u8;
            if chunk.first() == Some(&keysym) {
                return Ok((code, false, false));
            }
            if chunk.get(1) == Some(&keysym) {
                return Ok((code, true, false));
            }
        }
        // Not on the keyboard: borrow an empty keycode (xdotool's trick), restored after the key is released.
        let spare = syms.chunks(per).position(|c| c.iter().all(|&s| s == 0)).ok_or_else(|| DErr::unknown("No spare keycode to type this character."))?;
        let code = self.min_keycode + spare as u8;
        self.conn.change_keyboard_mapping(1, code, per as u8, &vec![keysym; per])?;
        self.sync();
        sleep_ms(10);
        Ok((code, false, true))
    }

    fn key_event(&self, code: u8, down: bool) -> Result<(), DErr> {
        self.conn.xtest_fake_input(if down { KEY_PRESS_EVENT } else { KEY_RELEASE_EVENT }, code, CURRENT_TIME, self.root, 0, 0, 0)?;
        Ok(())
    }

    fn unmap(&self, code: u8) -> Result<(), DErr> {
        let (per, _) = self.mapping()?;
        sleep_ms(20);
        self.conn.change_keyboard_mapping(1, code, per as u8, &vec![0; per])?;
        self.sync();
        Ok(())
    }

    /// Press a chord: every key down in order, hold, release in reverse.
    pub fn chord(&self, syms: &[u32], hold_ms: u64) -> Result<(), DErr> {
        let shift = keys::keysym("Shift_L").unwrap();
        let mut pressed: Vec<(u8, bool)> = Vec::new();
        let result = (|| {
            for &s in syms {
                let (code, needs_shift, remapped) = self.keycode(s)?;
                if needs_shift && !syms.contains(&shift) {
                    let (sc, _, _) = self.keycode(shift)?;
                    self.key_event(sc, true)?;
                    pressed.push((sc, false));
                }
                self.key_event(code, true)?;
                pressed.push((code, remapped));
            }
            self.sync();
            Ok::<_, DErr>(())
        })();
        if hold_ms > 0 {
            sleep_ms(hold_ms);
        }
        for &(code, remapped) in pressed.iter().rev() {
            self.key_event(code, false)?;
            self.sync();
            if remapped {
                self.unmap(code)?;
            }
        }
        result
    }

    pub fn key_down_up(&self, syms: &[u32], down: bool) -> Result<(), DErr> {
        let list: Vec<u32> = if down { syms.to_vec() } else { syms.iter().rev().copied().collect() };
        for s in list {
            let (code, _, _) = self.keycode(s)?;
            self.key_event(code, down)?;
        }
        self.sync();
        Ok(())
    }

    /// Type text key by key; returns the number of characters sent.
    pub fn type_chars(&self, text: &str) -> Result<usize, DErr> {
        let mut n = 0;
        for c in text.chars() {
            self.chord(&[keys::char_keysym(c)], 0)?;
            n += 1;
        }
        Ok(n)
    }

    // ---- EWMH ----

    pub fn activate(&self, win: u32) -> Result<(), DErr> {
        let ev = ClientMessageEvent::new(32, win, self.atom("_NET_ACTIVE_WINDOW"), [2, CURRENT_TIME, 0, 0, 0]);
        self.conn.send_event(false, self.root, EventMask::SUBSTRUCTURE_REDIRECT | EventMask::SUBSTRUCTURE_NOTIFY, ev)?;
        self.sync();
        Ok(())
    }

    pub fn clipboard(&self) -> &Clipboard {
        &self.clip
    }
}

struct Cursor<'a> {
    x: i32,
    y: i32,
    w: u32,
    h: u32,
    xhot: i32,
    yhot: i32,
    argb: &'a [u32],
}

/// Alpha-blend the (premultiplied ARGB) cursor into an RGB buffer whose top-left is (ox, oy) on the root window.
fn draw_cursor(rgb: &mut [u8], w: u32, h: u32, ox: i32, oy: i32, c: &Cursor, scale: f32) {
    let (cw, ch) = (((c.w as f32) * scale).round() as i32, ((c.h as f32) * scale).round() as i32);
    let left = c.x - (c.xhot as f32 * scale).round() as i32 - ox;
    let top = c.y - (c.yhot as f32 * scale).round() as i32 - oy;
    for dy in 0..ch {
        for dx in 0..cw {
            let (px, py) = (left + dx, top + dy);
            if px < 0 || py < 0 || px >= w as i32 || py >= h as i32 {
                continue;
            }
            let sx = ((dx as f32 / scale) as u32).min(c.w - 1);
            let sy = ((dy as f32 / scale) as u32).min(c.h - 1);
            let p = c.argb[(sy * c.w + sx) as usize];
            let a = (p >> 24) & 0xff;
            if a == 0 {
                continue;
            }
            let i = (py as usize * w as usize + px as usize) * 3;
            let src = [(p >> 16) & 0xff, (p >> 8) & 0xff, p & 0xff];
            for k in 0..3 {
                rgb[i + k] = (src[k] + (rgb[i + k] as u32) * (255 - a) / 255).min(255) as u8;
            }
        }
    }
}

/// CLIPBOARD owner/reader on its own window; a thread answers SelectionRequest while we own the selection.
pub struct Clipboard {
    conn: Arc<RustConnection>,
    win: u32,
    owned: Arc<Mutex<Option<String>>>,
    /// Data (non-TARGETS) requests served so far: lets paste wait until the target has read the text.
    served: Arc<AtomicUsize>,
    notify: Mutex<mpsc::Receiver<SelectionNotifyEvent>>,
    atoms: [u32; 5], // CLIPBOARD, UTF8_STRING, TARGETS, TCU_CLIP, TEXT
}

impl Clipboard {
    fn start(conn: Arc<RustConnection>, root: u32) -> Result<Clipboard, DErr> {
        let win = conn.generate_id()?;
        conn.create_window(0, win, root, 0, 0, 1, 1, 0, WindowClass::INPUT_ONLY, 0, &CreateWindowAux::new())?;
        let atom = |n: &str| conn.intern_atom(false, n.as_bytes()).map_err(DErr::from).and_then(|c| c.reply().map_err(DErr::from)).map(|r| r.atom);
        let atoms = [atom("CLIPBOARD")?, atom("UTF8_STRING")?, atom("TARGETS")?, atom("TCU_CLIP")?, atom("TEXT")?];
        let owned: Arc<Mutex<Option<String>>> = Arc::default();
        let served = Arc::new(AtomicUsize::new(0));
        let (tx, rx) = mpsc::channel();
        let (c2, o2, s2) = (conn.clone(), owned.clone(), served.clone());
        std::thread::spawn(move || {
            let [_, utf8, targets, _, text_atom] = atoms;
            while let Ok(ev) = c2.wait_for_event() {
                match ev {
                    Event::SelectionRequest(r) => {
                        let content = o2.lock().unwrap().clone();
                        let mut property = r.property;
                        match (&content, r.target) {
                            (Some(_), t) if t == targets => {
                                let _ = c2.change_property32(PropMode::REPLACE, r.requestor, r.property, AtomEnum::ATOM, &[targets, utf8, u32::from(AtomEnum::STRING), text_atom]);
                            }
                            (Some(s), t) if t == utf8 || t == u32::from(AtomEnum::STRING) || t == text_atom => {
                                let _ = c2.change_property8(PropMode::REPLACE, r.requestor, r.property, if t == text_atom { utf8 } else { t }, s.as_bytes());
                                s2.fetch_add(1, Ordering::SeqCst);
                            }
                            _ => property = 0, // refuse
                        }
                        let ev = SelectionNotifyEvent { response_type: SELECTION_NOTIFY_EVENT, sequence: 0, time: r.time, requestor: r.requestor, selection: r.selection, target: r.target, property };
                        let _ = c2.send_event(false, r.requestor, EventMask::NO_EVENT, ev);
                        let _ = c2.flush();
                    }
                    Event::SelectionClear(_) => *o2.lock().unwrap() = None,
                    Event::SelectionNotify(n) => {
                        let _ = tx.send(n);
                    }
                    _ => {}
                }
            }
        });
        Ok(Clipboard { conn, win, owned, served, notify: Mutex::new(rx), atoms })
    }

    pub fn read(&self) -> Result<Option<String>, DErr> {
        if let Some(s) = self.owned.lock().unwrap().clone() {
            return Ok(Some(s));
        }
        let [clipboard, utf8, _, prop, _] = self.atoms;
        if self.conn.get_selection_owner(clipboard)?.reply()?.owner == 0 {
            return Ok(None);
        }
        let rx = self.notify.lock().unwrap();
        while rx.try_recv().is_ok() {}
        self.conn.convert_selection(self.win, clipboard, utf8, prop, CURRENT_TIME)?;
        self.conn.flush()?;
        let n = rx.recv_timeout(Duration::from_secs(1)).map_err(|_| DErr::unknown("The clipboard owner did not answer."))?;
        if n.property == 0 {
            return Ok(None);
        }
        // No INCR transfers; clipboard texts over the server's max request size come back empty.
        let r = self.conn.get_property(true, self.win, prop, AtomEnum::ANY, 0, 1 << 22)?.reply()?;
        Ok(Some(String::from_utf8_lossy(&r.value).to_string()))
    }

    pub fn write(&self, text: &str) -> Result<(), DErr> {
        *self.owned.lock().unwrap() = Some(text.to_string());
        self.conn.set_selection_owner(self.win, self.atoms[0], CURRENT_TIME)?;
        self.conn.flush()?;
        Ok(())
    }

    pub fn release(&self) -> Result<(), DErr> {
        if self.owned.lock().unwrap().take().is_some() {
            self.conn.set_selection_owner(0u32, self.atoms[0], CURRENT_TIME)?;
            self.conn.flush()?;
        }
        Ok(())
    }

    pub fn served(&self) -> usize {
        self.served.load(Ordering::SeqCst)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursor_blend_clips_and_scales() {
        let mut rgb = vec![0u8; 4 * 4 * 3];
        let argb = [0xff_ff_00_00u32, 0x00_00_00_00, 0x80_00_80_00, 0xff_00_00_ff];
        // 2x2 cursor at root (11,11) with hotspot (0,0); the image's origin is (10,10).
        let c = Cursor { x: 11, y: 11, w: 2, h: 2, xhot: 0, yhot: 0, argb: &argb };
        draw_cursor(&mut rgb, 4, 4, 10, 10, &c, 1.0);
        let px = |x: usize, y: usize| &rgb[(y * 4 + x) * 3..(y * 4 + x) * 3 + 3];
        assert_eq!(px(1, 1), &[255, 0, 0]);
        assert_eq!(px(2, 1), &[0, 0, 0]);
        assert_eq!(px(1, 2), &[0, 128, 0]);
        assert_eq!(px(2, 2), &[0, 0, 255]);
        let mut big = vec![0u8; 8 * 8 * 3];
        draw_cursor(&mut big, 8, 8, 0, 0, &Cursor { x: 0, y: 0, ..c }, 2.0);
        assert_eq!(&big[(3 * 8 + 3) * 3..(3 * 8 + 3) * 3 + 3], &[0, 0, 255], "scaled 2x: source (1,1) covers (2..4, 2..4)");
    }
}
