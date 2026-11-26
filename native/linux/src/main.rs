// tcu Linux driver: serves `DesktopLinux.<command>` requests over the driver socket.
mod atspi;
mod desktop;
mod ipc;
mod keys;
mod x11;

use ipc::DErr;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const SETTLE_MS: u64 = 100; // every input is followed by a 100 ms settle
const SCROLL_PX_PER_CLICK: f64 = 50.0; // one wheel click ≈ 50 px in GTK/Qt; calibrate per toolkit if needed
const IDLE_EXIT_MS: u64 = 10 * 60_000;
const INPUT: &[&str] = &[
    "click", "scroll", "drag", "drag_handle", "move", "move_relative", "press_key", "key_down", "key_up", "type_text",
    "type_characters", "activate_window", "perform_secondary_action",
];

struct Driver {
    x: Option<x11::X>,
    at: Option<atspi::Atspi>,
    mouse_size_px: Option<u32>,
    drags: HashMap<String, u8>,
}

fn get<'a>(i: &'a Value, k: &str) -> Option<&'a Value> {
    i.get(k).filter(|v| !v.is_null())
}
fn num(i: &Value, k: &str) -> Option<f64> {
    get(i, k).and_then(Value::as_f64)
}
fn text(i: &Value, k: &str) -> Result<String, DErr> {
    get(i, k).and_then(Value::as_str).map(str::to_string).ok_or_else(|| DErr::invalid(format!("{k} is required.")))
}
fn window_id(i: &Value) -> Result<u32, DErr> {
    get(i, "window").and_then(Value::as_u64).filter(|&w| w > 0 && w <= u32::MAX as u64).map(|w| w as u32).ok_or_else(|| DErr::invalid("window is required."))
}
fn element_id(i: &Value) -> Option<String> {
    get(i, "element_id").map(|v| v.as_str().map(str::to_string).unwrap_or_else(|| v.to_string()))
}
fn comm(pid: u32) -> String {
    std::fs::read_to_string(format!("/proc/{pid}/comm")).map(|s| s.trim().to_string()).unwrap_or_default()
}
fn mouse_button(i: &Value) -> Result<u8, DErr> {
    Ok(match get(i, "mouse_button") {
        None => 1,
        Some(Value::Number(n)) => match n.as_u64() { Some(0) => 1, Some(1) => 3, Some(2) => 2, _ => return Err(DErr::invalid(format!("Invalid mouse button: {n}"))) },
        Some(v) => match v.as_str().unwrap_or("") {
            "left" | "l" => 1,
            "middle" | "m" => 2,
            "right" | "r" => 3,
            b => return Err(DErr::invalid(format!("Invalid mouse button: {b}"))),
        },
    })
}

impl Driver {
    fn x(&mut self) -> Result<&x11::X, DErr> {
        if self.x.is_none() {
            let mut x = x11::X::connect()?;
            x.mouse_size_px = self.mouse_size_px;
            self.x = Some(x);
        }
        Ok(self.x.as_ref().unwrap())
    }

    /// AT-SPI is optional: without it every window falls back to `x11`. Reconnects after a failure.
    fn at(&mut self) -> Option<&atspi::Atspi> {
        if self.at.is_none() {
            self.at = atspi::Atspi::connect().map_err(|e| eprintln!("tcu-linux-driver: AT-SPI unavailable: {}", e.message)).ok();
        }
        self.at.as_ref()
    }

    fn at_required(&mut self) -> Result<&atspi::Atspi, DErr> {
        self.at().ok_or_else(|| DErr::unknown("The accessibility bus (AT-SPI) is unavailable; use coordinates."))
    }

    fn app_of(&self, w: &x11::Win, entries: &[desktop::Entry]) -> (String, String) {
        match desktop::for_window(entries, &w.instance, &w.class, &comm(w.pid)) {
            Some(e) => (e.id.clone(), e.name.clone()),
            None => {
                let id = [&w.class, &w.instance].into_iter().find(|s| !s.is_empty()).cloned().unwrap_or_else(|| comm(w.pid));
                (id.clone(), id)
            }
        }
    }

    fn window_json(&self, w: &x11::Win, entries: &[desktop::Entry]) -> Value {
        let mut o = json!({"id": w.id, "app": self.app_of(w, entries).0});
        if !w.title.is_empty() {
            o["title"] = json!(w.title);
        }
        o
    }

    /// Element center (screen) or window-relative `x,y` (pixels of the latest screenshot) → root coordinates.
    fn point(&mut self, win: &x11::Win, input: &Value) -> Result<(i32, i32), DErr> {
        if let Some(id) = element_id(input) {
            return self.at_required()?.center(&id);
        }
        match (num(input, "x"), num(input, "y")) {
            (Some(x), Some(y)) => Ok((win.x + x.round() as i32, win.y + y.round() as i32)),
            _ => Err(DErr::invalid("Provide element_id or both x and y.")),
        }
    }

    fn handle(&mut self, cmd: &str, input: &Value) -> Result<Value, DErr> {
        let out = self.run(cmd, input);
        if INPUT.contains(&cmd) {
            std::thread::sleep(Duration::from_millis(SETTLE_MS));
        }
        out
    }

    fn run(&mut self, cmd: &str, input: &Value) -> Result<Value, DErr> {
        match cmd {
            "list_windows" => {
                let entries = desktop::entries();
                let x = self.x()?;
                let wins = x.windows();
                Ok(Value::Array(wins.iter().map(|w| self.window_json(w, &entries)).collect()))
            }
            "list_apps" => {
                let entries = desktop::entries();
                let wins = self.x()?.windows();
                let mut apps: Vec<(String, String, Vec<Value>)> = Vec::new();
                for w in &wins {
                    let (id, name) = self.app_of(w, &entries);
                    let wj = self.window_json(w, &entries);
                    match apps.iter_mut().find(|a| a.0 == id) {
                        Some(a) => a.2.push(wj),
                        None => apps.push((id, name, vec![wj])),
                    }
                }
                Ok(Value::Array(apps.into_iter().map(|(id, name, windows)| json!({"id": id, "name": name, "windows": windows})).collect()))
            }
            "get_window_state" => self.window_state(input),
            "get_screenshot" => {
                let win = match get(input, "window") { Some(_) => Some(self.x()?.window(window_id(input)?)?), None => None };
                let (data_url, width, height) = self.x()?.screenshot(win.as_ref())?;
                Ok(json!([{"data_url": data_url, "width": width, "height": height}]))
            }
            "click" => {
                let win = self.x()?.window(window_id(input)?)?;
                let button = mouse_button(input)?;
                let count = num(input, "click_count").unwrap_or(1.0).clamp(1.0, 10.0) as u32;
                let key = get(input, "key").and_then(Value::as_str).map(keys::chord).transpose().map_err(DErr::invalid)?;
                let hold = num(input, "duration").unwrap_or(0.0).max(0.0) as u64;
                if let Some(id) = element_id(input) {
                    // Background-friendly: a plain left click on an element is its default accessibility action.
                    if button == 1 && count == 1 && key.is_none() && hold == 0 && self.at_required()?.do_action(&id, &["click", "press", "activate", "jump", "toggle", "open"])? {
                        return Ok(Value::Null);
                    }
                }
                let (px, py) = self.point(&win, input)?;
                let x = self.x()?;
                x.ensure_on_top_at(&win, px, py)?;
                if let Some(k) = &key {
                    x.key_down_up(k, true)?;
                }
                x.move_to(px, py)?;
                let r = (0..count).try_for_each(|_| {
                    x.button(button, true)?;
                    std::thread::sleep(Duration::from_millis(hold));
                    x.button(button, false)
                });
                if let Some(k) = &key {
                    x.key_down_up(k, false)?;
                }
                r.map(|_| Value::Null)
            }
            "scroll" => {
                let win = self.x()?.window(window_id(input)?)?;
                let button = match text(input, "direction")?.as_str() {
                    "up" | "u" => 4,
                    "down" | "d" => 5,
                    "left" | "l" => 6,
                    "right" | "r" => 7,
                    d => return Err(DErr::invalid(format!("Invalid scroll direction: {d}"))),
                };
                let pixels = num(input, "pixels").filter(|p| p.is_finite() && *p > 0.0).ok_or_else(|| DErr::invalid("pixels must be a finite number greater than 0."))?;
                let (px, py) = self.point(&win, input)?;
                let x = self.x()?;
                x.ensure_on_top_at(&win, px, py)?;
                x.move_to(px, py)?;
                for _ in 0..((pixels / SCROLL_PX_PER_CLICK).round() as u32).max(1) {
                    x.button(button, true)?;
                    x.button(button, false)?;
                }
                Ok(Value::Null)
            }
            "drag" => {
                let win = self.x()?.window(window_id(input)?)?;
                let path: Vec<(i32, i32)> = get(input, "path")
                    .and_then(Value::as_array)
                    .map(|a| a.iter().filter_map(|p| Some((win.x + p.get("x")?.as_f64()?.round() as i32, win.y + p.get("y")?.as_f64()?.round() as i32))).collect())
                    .unwrap_or_default();
                if path.len() < 2 {
                    return Err(DErr::invalid("path needs at least two {x, y} points."));
                }
                let x = self.x()?;
                x.ensure_on_top_at(&win, path[0].0, path[0].1)?;
                x.move_to(path[0].0, path[0].1)?;
                x.button(1, true)?;
                for pair in path.windows(2) {
                    let ((ax, ay), (bx, by)) = (pair[0], pair[1]);
                    let steps = (((bx - ax).abs().max((by - ay).abs())) / 10).max(1);
                    for s in 1..=steps {
                        x.move_to(ax + (bx - ax) * s / steps, ay + (by - ay) * s / steps)?;
                        std::thread::sleep(Duration::from_millis(5));
                    }
                }
                x.button(1, false)?;
                Ok(Value::Null)
            }
            "drag_handle" => {
                let win = self.x()?.window(window_id(input)?)?;
                let handle = text(input, "handle_id")?;
                let (px, py) = self.point(&win, input)?;
                let phase = text(input, "phase")?;
                let held = self.drags.get(&handle).copied();
                let x = self.x()?;
                match (phase.as_str(), held) {
                    ("start", _) => {
                        x.ensure_on_top_at(&win, px, py)?;
                        x.move_to(px, py)?;
                        x.button(1, true)?;
                        self.drags.insert(handle, 1);
                    }
                    ("move", Some(_)) => x.move_to(px, py)?,
                    ("end", Some(button)) => {
                        x.move_to(px, py)?;
                        x.button(button, false)?;
                        self.drags.remove(&handle);
                    }
                    ("move" | "end", None) => return Err(DErr::invalid(format!("Unknown drag handle {handle}."))),
                    (p, _) => return Err(DErr::invalid(format!("Invalid drag phase: {p}"))),
                }
                Ok(Value::Null)
            }
            "move" => {
                let (ox, oy) = match get(input, "window") { Some(_) => { let w = self.x()?.window(window_id(input)?)?; (w.x, w.y) } None => (0, 0) };
                let (x, y) = (num(input, "x"), num(input, "y"));
                let (Some(x), Some(y)) = (x, y) else { return Err(DErr::invalid("x and y are required.")) };
                self.x()?.move_to(ox + x.round() as i32, oy + y.round() as i32)?;
                Ok(Value::Null)
            }
            "move_relative" => {
                let x = self.x()?;
                let (cx, cy) = x.pointer();
                x.move_to(cx + num(input, "x").unwrap_or(0.0).round() as i32, cy + num(input, "y").unwrap_or(0.0).round() as i32)?;
                Ok(Value::Null)
            }
            "press_key" | "key_down" | "key_up" => {
                let win = window_id(input)?;
                let syms = keys::chord(&text(input, "key")?).map_err(DErr::invalid)?;
                let x = self.x()?;
                x.window(win)?;
                let prev = x.focus_for_keys(win)?;
                let r = match cmd {
                    "press_key" => x.chord(&syms, num(input, "duration").unwrap_or(0.0).max(0.0) as u64),
                    c => x.key_down_up(&syms, c == "key_down"),
                };
                if cmd == "press_key" {
                    x.restore_focus(prev); // key_down keeps the focus until key_up
                }
                r.map(|_| Value::Null)
            }
            "type_text" => {
                let win = self.x()?.window(window_id(input)?)?;
                let t = text(input, "text")?;
                if let Some(id) = element_id(input) {
                    if !self.at_required()?.grab_focus(&id) {
                        let (px, py) = self.point(&win, input)?;
                        let x = self.x()?;
                        x.ensure_on_top_at(&win, px, py)?;
                        x.move_to(px, py)?;
                        x.button(1, true)?;
                        x.button(1, false)?;
                    }
                }
                self.paste(win.id, &t)?;
                Ok(Value::Null)
            }
            "type_characters" => {
                let win = window_id(input)?;
                let t = text(input, "text")?;
                let x = self.x()?;
                x.window(win)?;
                let prev = x.focus_for_keys(win)?;
                let r = x.type_chars(&t);
                x.restore_focus(prev);
                Ok(json!(r?))
            }
            "activate_window" => {
                let x = self.x()?;
                let w = x.window(window_id(input)?)?;
                x.activate(w.id)?;
                Ok(Value::Null)
            }
            "launch_app" => launch(&text(input, "app")?),
            "perform_secondary_action" => {
                self.x()?.window(window_id(input)?)?;
                let id = element_id(input).ok_or_else(|| DErr::invalid("element_id is required."))?;
                let action = text(input, "action")?;
                let at = self.at_required()?;
                if !at.do_action(&id, &[action.as_str()])? {
                    let names = at.action_names(&id)?;
                    return Err(DErr::invalid(format!("Element {} has no action '{action}'. Available: {}", input["element_id"], if names.is_empty() { "none".into() } else { names.join(", ") })));
                }
                Ok(Value::Null)
            }
            "clipboard_read" => Ok(json!({"text": self.x()?.clipboard().read()?})),
            "clipboard_write" => {
                let t = text(input, "text")?;
                self.x()?.clipboard().write(&t)?;
                Ok(Value::Null)
            }
            "clipboard_release" => {
                self.x()?.clipboard().release()?;
                Ok(Value::Null)
            }
            _ => Err(DErr { code: -10003, name: "couldNotResolveRequestType", message: format!("Could not resolve request type DesktopLinux.{cmd}") }),
        }
    }

    /// Paste through CLIPBOARD + ctrl+v, waiting until the target has read it, then restore the previous clipboard.
    fn paste(&mut self, win: u32, t: &str) -> Result<(), DErr> {
        let x = self.x()?;
        let clip = x.clipboard();
        let previous = clip.read().ok().flatten();
        clip.write(t)?;
        let before = clip.served();
        let prev_focus = x.focus_for_keys(win)?;
        let r = x.chord(&keys::chord("ctrl+v").unwrap(), 0);
        for _ in 0..100 {
            if clip.served() > before {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        x.restore_focus(prev_focus);
        match previous {
            Some(p) => clip.write(&p)?,
            None => clip.release()?,
        }
        r
    }

    fn window_state(&mut self, input: &Value) -> Result<Value, DErr> {
        let id = window_id(input)?;
        let follow = get(input, "follow_focused_modal").and_then(Value::as_bool).unwrap_or(false);
        let x = self.x()?;
        let mut win = x.window(id)?;
        let mut focused_modal = None;
        if let Some(m) = x.modal_of(id) {
            if follow {
                win = m;
            } else {
                focused_modal = Some(json!({"id": m.id, "title": m.title}));
            }
        }
        let entries = desktop::entries();
        let app = self.app_of(&win, &entries).0;
        let (class, instance) = (win.class.clone(), win.instance.clone());
        let at_tree = self.at().and_then(|at| {
            let frame = at.find_frame(win.pid, &win.title, &[&class, &instance], (win.x, win.y, win.w as i32, win.h as i32))?;
            at.tree(&frame).ok()
        });
        let (source, tree) = match at_tree {
            Some(t) => ("at_spi", t),
            None => ("x11", json!({"id": format!("x11:{}", win.id), "role": "window", "name": win.title, "states": ["enabled"]})),
        };
        let mut out = json!({"window": win.id, "app": app, "title": win.title, "accessibility_source": source, "ax_tree": tree});
        if let Some(m) = focused_modal {
            out["focused_modal"] = m;
        }
        if get(input, "include_screenshot").and_then(Value::as_bool).unwrap_or(false) {
            let (data_url, width, height) = self.x()?.screenshot(Some(&win))?;
            out["screenshot"] = json!({"data_url": data_url, "width": width, "height": height});
        }
        Ok(out)
    }
}

/// Start an app from its desktop entry (or a command on PATH), detached in its own session.
fn launch(app: &str) -> Result<Value, DErr> {
    let entries = desktop::entries();
    let (id, argv) = match desktop::find(&entries, app) {
        Some(e) => (e.id.clone(), desktop::exec_argv(&e.exec)),
        None if !app.contains('/') && std::env::var("PATH").unwrap_or_default().split(':').any(|d| std::path::Path::new(d).join(app).is_file()) => (app.to_string(), vec![app.to_string()]),
        None => return Err(DErr { code: -10010, name: "invalidApp", message: format!("Could not find an app named '{app}'. Use cua.listApps() or a desktop entry ID such as org.gnome.gedit.") }),
    };
    let (prog, args) = argv.split_first().ok_or_else(|| DErr::unknown(format!("The desktop entry {id} has no Exec line.")))?;
    let mut cmd = std::process::Command::new(prog);
    cmd.args(args).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
    use std::os::unix::process::CommandExt;
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
    let mut child = cmd.spawn().map_err(|e| DErr::unknown(format!("Could not start {id}: {e}")))?;
    let pid = child.id();
    std::thread::spawn(move || child.wait()); // reap
    Ok(json!({"app": id, "pid": pid}))
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let flag = |name: &str| args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).and_then(|v| v.parse::<u32>().ok());
    if args.iter().any(|a| a == "--version") {
        println!("tcu-linux-driver {} ({})", env!("CARGO_PKG_VERSION"), ipc::API_VERSION);
        return;
    }
    let opt = |name: &str| args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned();
    // A host launches a private driver and hands it a secret on stdin; only clients that present it
    // (in their first message) are served. The secret never touches argv, the environment or the disk.
    let token: Option<Arc<str>> = if args.iter().any(|a| a == "--token-stdin") {
        let mut line = String::new();
        let _ = std::io::stdin().read_line(&mut line);
        let t = line.trim().to_string();
        if t.len() < 16 {
            eprintln!("tcu-linux-driver: --token-stdin needs a token of at least 16 characters on stdin");
            std::process::exit(2);
        }
        #[cfg(target_os = "linux")]
        unsafe {
            libc::prctl(libc::PR_SET_DUMPABLE, 0); // keeps same-uid processes out of /proc/<pid>/mem
        }
        Some(t.into())
    } else {
        None
    };
    let owner = flag("--owner-pid");
    let path = opt("--socket").map(std::path::PathBuf::from).unwrap_or_else(ipc::socket_path);
    let (listener, _lock) = match ipc::bind(&path) {
        Ok(Some(l)) => l,
        Ok(None) => return, // another driver is serving
        Err(e) => {
            eprintln!("tcu-linux-driver: {}: {e}", path.display());
            std::process::exit(1);
        }
    };
    let driver = Arc::new(Mutex::new(Driver { x: None, at: None, mouse_size_px: flag("--mouse-size-px"), drags: HashMap::new() }));
    let clients = Arc::new(AtomicUsize::new(0));
    let last = Arc::new(AtomicU64::new(ipc::now_ms()));
    {
        let (clients, last) = (clients.clone(), last.clone());
        let (token_for_idle, path_for_idle) = (token.clone(), path.clone());
        std::thread::spawn(move || loop {
            std::thread::sleep(Duration::from_secs(10));
            if clients.load(Ordering::SeqCst) == 0 && ipc::now_ms() - last.load(Ordering::SeqCst) > IDLE_EXIT_MS {
                std::process::exit(0); // idle exit
            }
            // A private (token) driver serves one host; it goes when that host does.
            if let (Some(_), Some(pid)) = (&token_for_idle, owner) {
                if unsafe { libc::kill(pid as i32, 0) } != 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH) {
                    let _ = std::fs::remove_file(&path_for_idle);
                    let _ = std::fs::remove_file(path_for_idle.with_extension("sock.lock"));
                    std::process::exit(0);
                }
            }
        });
    }
    for stream in listener.incoming().flatten() {
        let (driver, clients, last, token) = (driver.clone(), clients.clone(), last.clone(), token.clone());
        clients.fetch_add(1, Ordering::SeqCst);
        std::thread::spawn(move || {
            ipc::serve_connection(stream, token.as_deref(), &mut |cmd, input| {
                last.store(ipc::now_ms(), Ordering::SeqCst);
                let mut d = driver.lock().unwrap_or_else(|p| p.into_inner());
                d.handle(cmd, input)
            });
            last.store(ipc::now_ms(), Ordering::SeqCst);
            clients.fetch_sub(1, Ordering::SeqCst);
        });
    }
}
