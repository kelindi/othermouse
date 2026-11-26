// The Windows driver: `DesktopWindows.<command>` on one worker thread that owns UI Automation (COM MTA);
// pipe threads only frame, authenticate, and apply the Esc stop.
pub mod apps;
mod capture;
mod esc;
mod input;
mod pipe;
mod uia;

use crate::keys;
use crate::rpc::{self, DErr, StopState};
use apps::{id_of, Win};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;
use windows::Win32::Foundation::{HWND, RECT};
use windows::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};

const SETTLE_MS: u64 = 100; // like Linux: posted input is asynchronous, give the app a beat before the next read
const IDLE_EXIT_MS: u64 = 10 * 60_000;
const INPUT: &[&str] = &[
    "click", "scroll", "drag", "drag_handle", "move", "move_relative", "press_key", "key_down", "key_up", "type_text",
    "type_characters", "activate_window", "perform_secondary_action", "set_value",
];
const BAD_REGION: &str = "screenshotId must match a region from the latest screenshot observation.";

fn get<'a>(i: &'a Value, k: &str) -> Option<&'a Value> {
    i.get(k).filter(|v| !v.is_null())
}
fn num(i: &Value, k: &str) -> Option<f64> {
    get(i, k).and_then(Value::as_f64)
}
fn text(i: &Value, k: &str) -> Result<String, DErr> {
    get(i, k).and_then(Value::as_str).map(str::to_string).ok_or_else(|| DErr::invalid(format!("{k} is required.")))
}
fn id_arg(i: &Value, k: &str) -> Result<u32, DErr> {
    get(i, k).and_then(Value::as_u64).filter(|&w| w > 0 && w <= u32::MAX as u64).map(|w| w as u32).ok_or_else(|| DErr::invalid(format!("{k} is required.")))
}
fn element_id(i: &Value) -> Option<String> {
    get(i, "element_id").map(|v| v.as_str().map(str::to_string).unwrap_or_else(|| v.to_string()))
}
fn mouse_button(i: &Value) -> Result<u8, DErr> {
    Ok(match get(i, "mouse_button") {
        None => 0,
        Some(Value::Number(n)) => match n.as_u64() {
            Some(b @ 0..=2) => b as u8,
            _ => return Err(DErr::invalid(format!("Invalid mouse button: {n}"))),
        },
        Some(v) => match v.as_str().unwrap_or("") {
            "left" | "l" => 0,
            "right" | "r" => 1,
            "middle" | "m" => 2,
            b => return Err(DErr::invalid(format!("Invalid mouse button: {b}"))),
        },
    })
}
fn contains(r: &RECT, x: i32, y: i32) -> bool {
    x >= r.left && x < r.right && y >= r.top && y < r.bottom
}

struct Driver {
    uia: Option<uia::Uia>,
    drags: HashMap<String, (HWND, Vec<(i32, i32)>)>,
}

impl Driver {
    fn uia(&mut self) -> Result<&mut uia::Uia, DErr> {
        if self.uia.is_none() {
            self.uia = Some(uia::Uia::new()?);
        }
        Ok(self.uia.as_mut().unwrap())
    }

    fn handle(&mut self, cmd: &str, input: &Value) -> Result<Value, DErr> {
        let out = self.run(cmd, input);
        if INPUT.contains(&cmd) {
            std::thread::sleep(Duration::from_millis(SETTLE_MS));
        }
        out
    }

    /// Screenshot regions of a window: the window itself (z 0) and its open popups above it.
    fn regions(w: &Win) -> Result<Vec<Value>, DErr> {
        let mut hwnds = vec![w.hwnd];
        hwnds.extend(apps::popups(w).into_iter().rev()); // EnumWindows is topmost first
        let mut out = Vec::new();
        for (z, h) in hwnds.into_iter().enumerate() {
            match capture::window(h) {
                Ok(s) => out.push(json!({
                    "id": id_of(h).to_string(), "z_index": z, "data_url": s.data_url, "origin_x": s.rect.left, "origin_y": s.rect.top,
                    "width": s.rect.right - s.rect.left, "height": s.rect.bottom - s.rect.top,
                })),
                Err(e) if z == 0 => return Err(e),
                Err(_) => {} // a popup that closed between enumeration and capture
            }
        }
        Ok(out)
    }

    /// `x, y` (pixels of a screenshot region; the window itself when `screenshotId` is absent) → (window to send to,
    /// screen x, screen y). An element id resolves to its center.
    fn point(&mut self, w: &Win, input: &Value) -> Result<(HWND, i32, i32), DErr> {
        if let Some(id) = element_id(input) {
            let (x, y) = self.uia()?.center(id_of(w.hwnd), &id)?;
            let top = apps::popups(w).into_iter().find(|&p| contains(&apps::frame(p), x, y)).unwrap_or(w.hwnd);
            return Ok((top, x, y));
        }
        let (Some(x), Some(y)) = (num(input, "x"), num(input, "y")) else { return Err(DErr::invalid("Provide element_index or both x and y.")) };
        let region = match get(input, "screenshotId") {
            None => w.hwnd,
            Some(v) => {
                let id = v.as_str().and_then(|s| s.parse::<u32>().ok()).ok_or_else(|| DErr::invalid(BAD_REGION))?;
                let h = apps::hwnd(id);
                if h != w.hwnd && !apps::popups(w).contains(&h) {
                    return Err(DErr::invalid(BAD_REGION));
                }
                h
            }
        };
        let f = apps::frame(region);
        Ok((region, f.left + x.round() as i32, f.top + y.round() as i32))
    }

    fn run(&mut self, cmd: &str, input: &Value) -> Result<Value, DErr> {
        let window = || apps::window(id_arg(input, "window")?);
        match cmd {
            "list_windows" | "list_apps" => {
                let mut names: HashMap<u32, (String, String)> = HashMap::new();
                let mut apps_out: Vec<(String, String, Vec<Value>)> = Vec::new();
                for w in apps::windows() {
                    let (id, name) = names.entry(w.pid).or_insert_with(|| apps::app_of(w.pid)).clone();
                    let wj = apps::window_json(&w, &id);
                    match apps_out.iter_mut().find(|a| a.0 == id) {
                        Some(a) => a.2.push(wj),
                        None => apps_out.push((id, name, vec![wj])),
                    }
                }
                Ok(if cmd == "list_windows" {
                    Value::Array(apps_out.into_iter().flat_map(|a| a.2).collect())
                } else {
                    Value::Array(apps_out.into_iter().map(|(id, name, windows)| json!({"id": id, "displayName": name, "isRunning": true, "windows": windows})).collect())
                })
            }
            "get_window" => {
                let w = apps::window(id_arg(input, "id")?)?;
                Ok(apps::window_json(&w, &apps::app_of(w.pid).0))
            }
            "get_window_state" => {
                let w = window()?;
                let include_text = get(input, "include_text").and_then(Value::as_bool).unwrap_or(false);
                let pops = apps::popups(&w);
                let snap = self.uia()?.snapshot(id_of(w.hwnd), w.hwnd, &pops, input::focus_of(w.hwnd), include_text)?;
                let mut out = json!({"window": id_of(w.hwnd), "app": apps::app_of(w.pid).0, "title": w.title, "tree": snap.tree});
                for (k, v) in [("focused_id", snap.focused), ("selected_text", snap.selected_text), ("document_text", snap.document_text)] {
                    if let Some(v) = v {
                        out[k] = json!(v);
                    }
                }
                if get(input, "include_screenshot").and_then(Value::as_bool).unwrap_or(false) {
                    out["screenshots"] = Value::Array(Self::regions(&w)?);
                }
                Ok(out)
            }
            "get_screenshot" => match get(input, "window") {
                Some(_) => Ok(Value::Array(Self::regions(&window()?)?)),
                None => {
                    let s = capture::desktop()?;
                    let r = s.rect;
                    Ok(json!([{"id": "desktop", "z_index": 0, "data_url": s.data_url, "origin_x": r.left, "origin_y": r.top, "width": r.right - r.left, "height": r.bottom - r.top}]))
                }
            },
            "click" => {
                let w = window()?;
                let button = mouse_button(input)?;
                let count = num(input, "click_count").unwrap_or(1.0).clamp(1.0, 10.0) as u32;
                if let Some(id) = element_id(input) {
                    // Background-friendly: a plain left click on an element is its UIA default action.
                    if button == 0 && count == 1 && self.uia()?.default_action(id_of(w.hwnd), &id)? {
                        return Ok(Value::Null);
                    }
                }
                let (top, x, y) = self.point(&w, input)?;
                input::click(top, x, y, button, count).map(|_| Value::Null)
            }
            "scroll" => {
                let w = window()?;
                let (top, x, y) = self.point(&w, input)?;
                let (mut dx, mut dy) = (num(input, "scrollX").unwrap_or(0.0), num(input, "scrollY").unwrap_or(0.0));
                if let (Some(dir), Some(px)) = (get(input, "direction").and_then(Value::as_str), num(input, "pixels")) {
                    match dir {
                        "up" | "u" => dy = -px,
                        "down" | "d" => dy = px,
                        "left" | "l" => dx = -px,
                        "right" | "r" => dx = px,
                        d => return Err(DErr::invalid(format!("Invalid scroll direction: {d}"))),
                    }
                }
                if !(dx.is_finite() && dy.is_finite()) || (dx == 0.0 && dy == 0.0) {
                    return Err(DErr::invalid("scrollX or scrollY must be a non-zero number of pixels."));
                }
                input::scroll(top, x, y, dx, dy).map(|_| Value::Null)
            }
            "drag" => {
                let w = window()?;
                let at = |x: &str, y: &str| json!({"x": input.get(x), "y": input.get(y), "screenshotId": input.get("screenshotId")});
                let (top, fx, fy) = self.point(&w, &at("from_x", "from_y"))?;
                let (_, tx, ty) = self.point(&w, &at("to_x", "to_y"))?;
                input::drag(top, &[(fx, fy), (tx, ty)]).map(|_| Value::Null)
            }
            "drag_handle" => {
                // Posted input has no timing anyway, so the path is collected and replayed at `end`.
                let w = window()?;
                let handle = text(input, "handle_id")?;
                let (top, x, y) = self.point(&w, input)?;
                match (text(input, "phase")?.as_str(), self.drags.contains_key(&handle)) {
                    ("start", _) => {
                        self.drags.insert(handle, (top, vec![(x, y)]));
                    }
                    ("move", true) => self.drags.get_mut(&handle).unwrap().1.push((x, y)),
                    ("end", true) => {
                        let (top, mut path) = self.drags.remove(&handle).unwrap();
                        path.push((x, y));
                        input::drag(top, &path)?;
                    }
                    ("move" | "end", false) => return Err(DErr::invalid(format!("Unknown drag handle {handle}."))),
                    (p, _) => return Err(DErr::invalid(format!("Invalid drag phase: {p}"))),
                }
                Ok(Value::Null)
            }
            "move" => {
                let (Some(x), Some(y)) = (num(input, "x"), num(input, "y")) else { return Err(DErr::invalid("x and y are required.")) };
                let (ox, oy) = match get(input, "window") {
                    Some(_) => {
                        let f = apps::frame(window()?.hwnd);
                        (f.left, f.top)
                    }
                    None => (0, 0),
                };
                input::move_cursor(ox + x.round() as i32, oy + y.round() as i32).map(|_| Value::Null)
            }
            "move_relative" => {
                let (cx, cy) = input::cursor();
                input::move_cursor(cx + num(input, "x").unwrap_or(0.0).round() as i32, cy + num(input, "y").unwrap_or(0.0).round() as i32).map(|_| Value::Null)
            }
            "press_key" | "key_down" | "key_up" => {
                let w = window()?;
                let chord = keys::chord(&text(input, "key")?).map_err(DErr::invalid)?;
                let phase = match cmd {
                    "key_down" => Some(true),
                    "key_up" => Some(false),
                    _ => None,
                };
                input::keys(w.hwnd, &chord, phase).map(|_| Value::Null)
            }
            "type_text" | "type_characters" => {
                let w = window()?;
                let t = text(input, "text")?;
                if let Some(id) = element_id(input) {
                    self.uia()?.focus(id_of(w.hwnd), &id)?;
                }
                let n = input::type_text(w.hwnd, &t)?;
                Ok(if cmd == "type_characters" { json!(n) } else { Value::Null })
            }
            "activate_window" => {
                let w = window()?;
                if !input::activate(w.hwnd) {
                    return Err(DErr::unknown("Windows refused to bring the window to the front."));
                }
                Ok(Value::Null)
            }
            "launch_app" => apps::launch(&text(input, "app")?),
            "set_value" => {
                let w = window()?;
                let id = element_id(input).ok_or_else(|| DErr::invalid("element_id is required."))?;
                self.uia()?.set_value(id_of(w.hwnd), &id, &text(input, "value")?).map(|_| Value::Null)
            }
            "perform_secondary_action" => {
                let w = window()?;
                let id = element_id(input).ok_or_else(|| DErr::invalid("element_id is required."))?;
                self.uia()?.secondary(id_of(w.hwnd), &id, &text(input, "action")?).map(|_| Value::Null)
            }
            "clipboard_read" => Ok(json!({"text": apps::clipboard_read()?})),
            "clipboard_write" => apps::clipboard_write(&text(input, "text")?).map(|_| Value::Null),
            "clipboard_release" => Ok(Value::Null), // X11 selection ownership has no Windows counterpart
            _ => Err(DErr { code: -10003, name: "couldNotResolveRequestType", message: format!("Could not resolve request type DesktopWindows.{cmd}") }),
        }
    }
}

type Job = (String, Value, mpsc::Sender<Result<Value, DErr>>);

/// Whether `pid` is still running (the owner of a private driver).
fn alive(pid: u32) -> bool {
    use windows::Win32::Foundation::{CloseHandle, STILL_ACTIVE};
    use windows::Win32::System::Threading::{GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION};
    unsafe {
        let Ok(h) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else { return false };
        let mut code = 0u32;
        let ok = GetExitCodeProcess(h, &mut code).is_ok();
        let _ = CloseHandle(h);
        ok && code == STILL_ACTIVE.0 as u32
    }
}

pub fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let opt = |name: &str| args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned();
    // Physical pixels everywhere: UIA rectangles, window frames, screenshots and input agree on every monitor.
    let _ = unsafe { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
    let Some(sid) = pipe::user_sid() else {
        eprintln!("tcu-windows-driver: cannot read the current user's SID");
        std::process::exit(1);
    };
    // As on Linux, a host may launch a private driver on its own pipe and hand it a secret on stdin; only clients
    // presenting it in their first message are served, and the driver exits with its owner.
    let token: Option<Arc<str>> = if args.iter().any(|a| a == "--token-stdin") {
        let mut line = String::new();
        let _ = std::io::stdin().read_line(&mut line);
        let t = line.trim().to_string();
        if t.len() < 16 {
            eprintln!("tcu-windows-driver: --token-stdin needs a token of at least 16 characters on stdin");
            std::process::exit(2);
        }
        Some(t.into())
    } else {
        None
    };
    let owner = opt("--owner-pid").and_then(|v| v.parse::<u32>().ok());
    let name = opt("--pipe").unwrap_or_else(|| pipe::pipe_name(&sid));

    let (jobs, rx) = mpsc::channel::<Job>();
    std::thread::spawn(move || {
        let mut d = Driver { uia: None, drags: HashMap::new() };
        for (cmd, input, reply) in rx {
            let _ = reply.send(d.handle(&cmd, &input));
        }
    });
    esc::start_esc_hook();

    let stop = Arc::new(Mutex::new(StopState::default()));
    let clients = Arc::new(AtomicUsize::new(0));
    let last = Arc::new(AtomicU64::new(rpc::now_ms()));
    {
        let (clients, last, private) = (clients.clone(), last.clone(), token.is_some());
        std::thread::spawn(move || loop {
            std::thread::sleep(Duration::from_secs(10));
            if clients.load(Ordering::SeqCst) == 0 && rpc::now_ms() - last.load(Ordering::SeqCst) > IDLE_EXIT_MS {
                std::process::exit(0); // idle exit
            }
            if private && owner.is_some_and(|pid| !alive(pid)) {
                std::process::exit(0); // a private driver serves one host
            }
        });
    }
    let on_client = move |file: std::fs::File, authed: bool| {
        clients.fetch_add(1, Ordering::SeqCst);
        rpc::serve(file, authed, token.as_deref(), &mut |cmd, req, turn| {
            last.store(rpc::now_ms(), Ordering::SeqCst);
            if !matches!(cmd, "list_apps" | "list_windows" | "get_window") {
                stop.lock().unwrap_or_else(|p| p.into_inner()).check(turn, esc::take_esc())?;
            }
            let (tx, rx) = mpsc::channel();
            jobs.send((cmd.to_string(), req.clone(), tx)).map_err(|_| DErr::unknown("The driver worker stopped."))?;
            rx.recv().map_err(|_| DErr::unknown("The driver worker stopped."))?
        });
        last.store(rpc::now_ms(), Ordering::SeqCst);
        clients.fetch_sub(1, Ordering::SeqCst);
    };
    match pipe::serve(&name, &sid, on_client) {
        Ok(_) => {} // Ok(false): another driver already serves this user
        Err(e) => {
            eprintln!("tcu-windows-driver: {e}");
            std::process::exit(1);
        }
    }
}
