// Pipe name and peer rules on Windows: `\\.\pipe\tcu-<user SID>`, a DACL that admits only that SID, local clients only, the first
// instance wins (FILE_FLAG_FIRST_PIPE_INSTANCE is the single-instance lock), and each client's token user must be ours.
use std::ffi::c_void;
use std::fs::File;
use std::os::windows::io::FromRawHandle;
use windows::core::{HSTRING, PWSTR};
use windows::Win32::Foundation::{CloseHandle, LocalFree, ERROR_ACCESS_DENIED, ERROR_PIPE_BUSY, ERROR_PIPE_CONNECTED, HANDLE, HLOCAL};
use windows::Win32::Security::Authorization::{ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1};
use windows::Win32::Security::{GetTokenInformation, TokenUser, PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER};
use windows::Win32::Storage::FileSystem::{FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_ACCESS_DUPLEX};
use windows::Win32::System::Pipes::{ConnectNamedPipe, CreateNamedPipeW, GetNamedPipeClientProcessId, PIPE_READMODE_BYTE, PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE, PIPE_UNLIMITED_INSTANCES, PIPE_WAIT};
use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION};

const BUFFER: u32 = 1 << 16;

/// The token user of a process as an `S-1-5-…` string.
fn process_sid(process: HANDLE) -> Option<String> {
    unsafe {
        let mut token = HANDLE::default();
        OpenProcessToken(process, TOKEN_QUERY, &mut token).ok()?;
        let mut len = 0u32;
        let _ = GetTokenInformation(token, TokenUser, None, 0, &mut len);
        let mut buf = vec![0u8; len as usize];
        let r = GetTokenInformation(token, TokenUser, Some(buf.as_mut_ptr() as *mut c_void), len, &mut len);
        let _ = CloseHandle(token);
        r.ok()?;
        let user = &*(buf.as_ptr() as *const TOKEN_USER);
        let mut s = PWSTR::null();
        ConvertSidToStringSidW(user.User.Sid, &mut s).ok()?;
        let out = s.to_string().ok();
        let _ = LocalFree(Some(HLOCAL(s.0 as *mut c_void)));
        out
    }
}

pub fn user_sid() -> Option<String> {
    process_sid(unsafe { GetCurrentProcess() })
}

/// Pipe path: `$TCU_DRIVER_SOCKET`, else `\\.\pipe\tcu-<user SID>`.
pub fn pipe_name(sid: &str) -> String {
    std::env::var("TCU_DRIVER_SOCKET").unwrap_or_else(|_| format!(r"\\.\pipe\tcu-{sid}"))
}

/// The client's token user equals ours. `TCU_IPC_ALLOW_ANY_SAME_UID=1` is accepted for parity but changes nothing:
/// the DACL already limits connections to our SID.
/// SID only, like Linux's uid check; the macOS ancestry rule (trusted node) has no Windows port yet.
fn peer_ok(pipe: HANDLE, sid: &str) -> bool {
    unsafe {
        let mut pid = 0u32;
        if GetNamedPipeClientProcessId(pipe, &mut pid).is_err() {
            return false;
        }
        let Ok(p) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else { return false };
        let same = process_sid(p).as_deref() == Some(sid);
        let _ = CloseHandle(p);
        same
    }
}

/// Accept clients forever, one thread each. Returns `Ok(false)` when another driver already owns the pipe.
pub fn serve(name: &str, sid: &str, on_client: impl Fn(File, bool) + Send + Sync + Clone + 'static) -> Result<bool, String> {
    let wide = HSTRING::from(name);
    let sddl = HSTRING::from(format!("D:P(A;;GA;;;{sid})"));
    let mut sd = PSECURITY_DESCRIPTOR::default();
    unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(&sddl, SDDL_REVISION_1, &mut sd, None) }.map_err(|e| format!("security descriptor: {e}"))?;
    let sa = SECURITY_ATTRIBUTES { nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: sd.0, bInheritHandle: false.into() };
    let mut first = true;
    loop {
        let mode = if first { PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE } else { PIPE_ACCESS_DUPLEX };
        let h = unsafe {
            CreateNamedPipeW(&wide, mode, PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, PIPE_UNLIMITED_INSTANCES, BUFFER, BUFFER, 0, Some(&sa))
        };
        if h.is_invalid() {
            let err = windows::core::Error::from_win32();
            if first && (err.code() == ERROR_ACCESS_DENIED.to_hresult() || err.code() == ERROR_PIPE_BUSY.to_hresult()) {
                return Ok(false);
            }
            return Err(format!("CreateNamedPipe {name}: {err}"));
        }
        first = false;
        match unsafe { ConnectNamedPipe(h, None) } {
            Ok(()) => {}
            Err(e) if windows::core::Error::code(&e) == ERROR_PIPE_CONNECTED.to_hresult() => {}
            Err(_) => {
                let _ = unsafe { CloseHandle(h) };
                continue;
            }
        }
        let authed = peer_ok(h, sid);
        let on_client = on_client.clone();
        let file = unsafe { File::from_raw_handle(h.0) };
        std::thread::spawn(move || on_client(file, authed));
    }
}
