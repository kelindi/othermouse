// The physical-Esc kill switch.
use std::sync::atomic::{AtomicBool, Ordering};
use windows::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::VK_ESCAPE;
use windows::Win32::UI::WindowsAndMessaging::*;

static ESC: AtomicBool = AtomicBool::new(false);

unsafe extern "system" fn keyboard(code: i32, w: WPARAM, l: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 && (w.0 as u32 == WM_KEYDOWN || w.0 as u32 == WM_SYSKEYDOWN) {
        let k = &*(l.0 as *const KBDLLHOOKSTRUCT);
        if k.vkCode == VK_ESCAPE.0 as u32 && k.flags.0 & LLKHF_INJECTED.0 == 0 {
            ESC.store(true, Ordering::SeqCst); // physical only: SendInput (ours or anyone's) carries LLKHF_INJECTED
        }
    }
    CallNextHookEx(None, code, w, l)
}

/// A low-level keyboard hook on its own message loop. Listen-only: it never swallows the key.
pub fn start_esc_hook() {
    std::thread::spawn(|| unsafe {
        let module = GetModuleHandleW(None).ok().map(|m| m.into());
        if SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard), module, 0).is_err() {
            eprintln!("tcu-windows-driver: Esc hook unavailable; the Esc kill switch is off");
            return;
        }
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {}
    });
}

/// Whether a physical Esc was pressed since the last call.
pub fn take_esc() -> bool {
    ESC.swap(false, Ordering::SeqCst)
}
