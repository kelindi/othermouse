// Windows and apps: enumeration (Alt-Tab rules), the app id of a window, launching, the clipboard.
use crate::rpc::DErr;
use serde_json::{json, Value};
use std::ffi::c_void;
use windows::core::{BOOL, HSTRING, PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, HANDLE, HGLOBAL, HWND, LPARAM, RECT};
use windows::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS};
use windows::Win32::Storage::FileSystem::{GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW};
use windows::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, GetClipboardData, OpenClipboard, SetClipboardData};
use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows::Win32::System::Threading::{GetCurrentProcessId, GetProcessId, OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION};
use windows::Win32::UI::Shell::{ShellExecuteExW, SEE_MASK_FLAG_NO_UI, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW};
use windows::Win32::UI::WindowsAndMessaging::*;

const CF_UNICODETEXT: u32 = 13;

pub fn hwnd(id: u32) -> HWND {
    HWND(id as usize as *mut c_void)
}
pub fn id_of(h: HWND) -> u32 {
    h.0 as usize as u32 // HWNDs are 32-bit values on 64-bit Windows too
}

pub struct Win {
    pub hwnd: HWND,
    pub pid: u32,
    pub title: String,
}

fn text(h: HWND) -> String {
    let mut buf = [0u16; 512];
    let n = unsafe { GetWindowTextW(h, &mut buf) }.max(0) as usize;
    String::from_utf16_lossy(&buf[..n])
}

pub fn class_name(h: HWND) -> String {
    let mut buf = [0u16; 256];
    let n = unsafe { GetClassNameW(h, &mut buf) }.max(0) as usize;
    String::from_utf16_lossy(&buf[..n])
}

pub fn pid_of(h: HWND) -> u32 {
    let mut pid = 0;
    unsafe { GetWindowThreadProcessId(h, Some(&mut pid)) };
    pid
}

pub fn thread_of(h: HWND) -> u32 {
    unsafe { GetWindowThreadProcessId(h, None) }
}

fn cloaked(h: HWND) -> bool {
    let mut v = 0u32;
    unsafe { DwmGetWindowAttribute(h, DWMWA_CLOAKED, &mut v as *mut u32 as *mut c_void, 4) }.is_ok() && v != 0
}

/// Every top-level window, topmost first (EnumWindows order is the z-order).
pub fn top_level() -> Vec<HWND> {
    unsafe extern "system" fn push(h: HWND, l: LPARAM) -> BOOL {
        (*(l.0 as *mut Vec<HWND>)).push(h);
        true.into()
    }
    let mut v: Vec<HWND> = Vec::new();
    let _ = unsafe { EnumWindows(Some(push), LPARAM(&mut v as *mut _ as isize)) };
    v
}

fn ex_style(h: HWND) -> u32 {
    unsafe { GetWindowLongPtrW(h, GWL_EXSTYLE) as u32 }
}

pub fn owner(h: HWND) -> Option<HWND> {
    unsafe { GetWindow(h, GW_OWNER) }.ok().filter(|o| !o.is_invalid())
}

/// The Alt-Tab rule: visible, not cloaked, titled, not a tool window, unowned unless it asks for a taskbar button.
fn is_app_window(h: HWND) -> bool {
    let ex = ex_style(h);
    unsafe { IsWindowVisible(h) }.as_bool()
        && !cloaked(h)
        && unsafe { GetWindowTextLengthW(h) } > 0
        && ex & WS_EX_TOOLWINDOW.0 == 0
        && (owner(h).is_none() || ex & WS_EX_APPWINDOW.0 != 0)
}

/// UWP apps draw inside ApplicationFrameHost; the real process owns a child CoreWindow.
fn real_pid(h: HWND, pid: u32) -> u32 {
    unsafe extern "system" fn find(c: HWND, l: LPARAM) -> BOOL {
        let st = &mut *(l.0 as *mut (u32, u32));
        let p = pid_of(c);
        if p != st.0 {
            st.1 = p;
            return false.into();
        }
        true.into()
    }
    if exe_stem(pid).eq_ignore_ascii_case("applicationframehost") {
        let mut st = (pid, 0u32);
        let _ = unsafe { EnumChildWindows(Some(h), Some(find), LPARAM(&mut st as *mut _ as isize)) };
        if st.1 != 0 {
            return st.1;
        }
    }
    pid
}

pub fn windows() -> Vec<Win> {
    let me = unsafe { GetCurrentProcessId() };
    top_level()
        .into_iter()
        .filter(|&h| is_app_window(h))
        .map(|h| Win { hwnd: h, pid: real_pid(h, pid_of(h)), title: text(h) })
        .filter(|w| w.pid != me)
        .collect()
}

/// A listed window, or the model-visible "unavailable" error.
pub fn window(id: u32) -> Result<Win, DErr> {
    windows().into_iter().find(|w| id_of(w.hwnd) == id).ok_or_else(|| DErr::invalid(format!("Window {id} is unavailable.")))
}

/// Popups that belong to `main` right now: owned dialogs and menus of its process, topmost first.
pub fn popups(main: &Win) -> Vec<HWND> {
    top_level()
        .into_iter()
        .filter(|&h| h != main.hwnd && unsafe { IsWindowVisible(h) }.as_bool() && !cloaked(h) && class_name(h) != "tooltips_class32")
        .filter(|&h| {
            let mut o = owner(h);
            for _ in 0..8 {
                match o {
                    Some(x) if x == main.hwnd => return true,
                    Some(x) => o = owner(x),
                    None => break,
                }
            }
            pid_of(h) == main.pid && class_name(h) == "#32768" // context and drop-down menus are unowned
        })
        .collect()
}

pub fn exe_path(pid: u32) -> Option<String> {
    unsafe {
        let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut buf = [0u16; 1024];
        let mut len = buf.len() as u32;
        let r = QueryFullProcessImageNameW(h, PROCESS_NAME_WIN32, PWSTR(buf.as_mut_ptr()), &mut len);
        let _ = CloseHandle(h);
        r.ok()?;
        Some(String::from_utf16_lossy(&buf[..len as usize]))
    }
}

fn exe_stem(pid: u32) -> String {
    exe_path(pid)
        .and_then(|p| std::path::Path::new(&p).file_stem().map(|s| s.to_string_lossy().into_owned()))
        .unwrap_or_default()
}

/// `FileDescription` from the executable's version resource ("Notepad"), if any.
fn file_description(path: &str) -> Option<String> {
    unsafe {
        let path = HSTRING::from(path);
        let size = GetFileVersionInfoSizeW(&path, None);
        if size == 0 {
            return None;
        }
        let mut data = vec![0u8; size as usize];
        GetFileVersionInfoW(&path, None, size, data.as_mut_ptr() as *mut c_void).ok()?;
        let (mut p, mut len) = (std::ptr::null_mut::<c_void>(), 0u32);
        if !VerQueryValueW(data.as_ptr() as *const c_void, &HSTRING::from("\\VarFileInfo\\Translation"), &mut p, &mut len).as_bool() || len < 4 {
            return None;
        }
        let (lang, cp) = (*(p as *const u16), *(p as *const u16).add(1));
        let key = HSTRING::from(format!("\\StringFileInfo\\{lang:04x}{cp:04x}\\FileDescription"));
        if !VerQueryValueW(data.as_ptr() as *const c_void, &key, &mut p, &mut len).as_bool() || len == 0 {
            return None;
        }
        let s = String::from_utf16_lossy(std::slice::from_raw_parts(p as *const u16, len as usize));
        Some(s.trim_end_matches('\0').trim().to_string()).filter(|s| !s.is_empty())
    }
}

/// App id = lower-case executable stem (`notepad`), which `launch_app` accepts back; name = FileDescription.
pub fn app_of(pid: u32) -> (String, String) {
    let path = exe_path(pid).unwrap_or_default();
    let stem = std::path::Path::new(&path).file_stem().map(|s| s.to_string_lossy().to_lowercase()).unwrap_or_else(|| format!("pid{pid}"));
    let name = file_description(&path).unwrap_or_else(|| stem.clone());
    (stem, name)
}

pub fn window_json(w: &Win, app: &str) -> Value {
    let mut o = json!({"id": id_of(w.hwnd), "app": app});
    if !w.title.is_empty() {
        o["title"] = json!(w.title);
    }
    o
}

/// The visible frame (DWM extended frame bounds, no invisible resize borders), in physical screen pixels.
pub fn frame(h: HWND) -> RECT {
    let mut r = RECT::default();
    let ok = unsafe { DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS, &mut r as *mut RECT as *mut c_void, std::mem::size_of::<RECT>() as u32) }.is_ok();
    if !ok {
        let _ = unsafe { GetWindowRect(h, &mut r) };
    }
    r
}

/// Start an app by executable name, path, `shell:AppsFolder\<AUMID>` or anything ShellExecute accepts, without activating it.
pub fn launch(app: &str) -> Result<Value, DErr> {
    let file = HSTRING::from(app);
    let mut info = SHELLEXECUTEINFOW {
        cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_NOCLOSEPROCESS | SEE_MASK_FLAG_NO_UI,
        lpFile: PCWSTR(file.as_ptr()),
        nShow: SW_SHOWNOACTIVATE.0,
        ..Default::default()
    };
    unsafe { ShellExecuteExW(&mut info) }.map_err(|_| DErr {
        code: -10010,
        name: "invalidApp",
        message: format!("Could not find an app named '{app}'. Use cua.listApps() or an executable name such as notepad."),
    })?;
    let mut out = json!({"app": app});
    if !info.hProcess.is_invalid() {
        out["pid"] = json!(unsafe { GetProcessId(info.hProcess) });
        let _ = unsafe { CloseHandle(info.hProcess) };
    }
    Ok(out)
}

fn open_clipboard() -> Result<(), DErr> {
    for _ in 0..20 {
        if unsafe { OpenClipboard(None) }.is_ok() {
            return Ok(());
        }
        std::thread::sleep(std::time::Duration::from_millis(10)); // another process holds it briefly
    }
    Err(DErr::unknown("The clipboard is busy."))
}

pub fn clipboard_read() -> Result<Option<String>, DErr> {
    open_clipboard()?;
    let out = unsafe {
        GetClipboardData(CF_UNICODETEXT).ok().and_then(|h| {
            let g = HGLOBAL(h.0);
            let p = GlobalLock(g) as *const u16;
            if p.is_null() {
                return None;
            }
            let len = (0..).take_while(|&i| *p.add(i) != 0).count();
            let s = String::from_utf16_lossy(std::slice::from_raw_parts(p, len));
            let _ = GlobalUnlock(g);
            Some(s)
        })
    };
    let _ = unsafe { CloseClipboard() };
    Ok(out)
}

pub fn clipboard_write(t: &str) -> Result<(), DErr> {
    let wide: Vec<u16> = t.encode_utf16().chain([0]).collect();
    open_clipboard()?;
    let r = unsafe {
        (|| -> windows::core::Result<()> {
            EmptyClipboard()?;
            let g = GlobalAlloc(GMEM_MOVEABLE, wide.len() * 2)?;
            let p = GlobalLock(g) as *mut u16;
            std::ptr::copy_nonoverlapping(wide.as_ptr(), p, wide.len());
            let _ = GlobalUnlock(g);
            SetClipboardData(CF_UNICODETEXT, Some(HANDLE(g.0)))?; // the clipboard owns `g` now
            Ok(())
        })()
    };
    let _ = unsafe { CloseClipboard() };
    r.map_err(DErr::from)
}
