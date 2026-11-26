// Driver IPC transport: Unix socket, 4-byte LE length frames, JSON-RPC 2.0 ping/request/close.
use serde_json::{json, Value};
use std::io::{self, Read, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::os::unix::io::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub const API_VERSION: &str = "TCUComputerUseIPC-1";
pub const MAX_FRAME: usize = 8_388_608;
pub const REQUEST_PREFIX: &str = "DesktopLinux.";

/// A JSON-RPC error with tcu's `data.name`.
#[derive(Debug, Clone, PartialEq)]
pub struct DErr {
    pub code: i64,
    pub name: &'static str,
    pub message: String,
}

impl DErr {
    pub fn unknown(message: impl Into<String>) -> Self {
        DErr { code: -10005, name: "unknownError", message: message.into() }
    }
    pub fn invalid(message: impl Into<String>) -> Self {
        DErr { code: -10101, name: "invalidRequest", message: message.into() }
    }
    fn rpc(code: i64, message: &str) -> Self {
        DErr { code, name: "", message: message.into() }
    }
}

impl<E: std::fmt::Display> From<E> for DErr {
    fn from(e: E) -> Self {
        DErr::unknown(e.to_string())
    }
}

pub fn read_frame(r: &mut impl Read) -> io::Result<Option<Value>> {
    let mut len = [0u8; 4];
    match r.read_exact(&mut len) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let len = u32::from_le_bytes(len) as usize;
    if len > MAX_FRAME {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "frame exceeds 8 MiB"));
    }
    let mut body = vec![0u8; len];
    r.read_exact(&mut body)?;
    serde_json::from_slice(&body).map(Some).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
}

pub fn write_frame(w: &mut impl Write, v: &Value) -> io::Result<()> {
    let body = serde_json::to_vec(v)?;
    w.write_all(&(body.len() as u32).to_le_bytes())?;
    w.write_all(&body)?;
    w.flush()
}

fn error_response(id: &Value, e: &DErr) -> Value {
    let mut err = json!({"code": e.code, "message": e.message});
    if !e.name.is_empty() {
        err["data"] = json!({"name": e.name});
    }
    json!({"jsonrpc": "2.0", "id": id, "error": err})
}

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// One JSON-RPC message → (response, close connection afterwards).
pub fn respond(msg: &Value, dispatch: &mut dyn FnMut(&str, &Value) -> Result<Value, DErr>) -> (Value, bool) {
    let id = msg.get("id").cloned().unwrap_or(Value::Null);
    if !(id.is_number() || id.is_string()) {
        return (error_response(&Value::Null, &DErr::rpc(-32600, "Invalid Request")), false);
    }
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let version_ok = || -> Result<(), DErr> {
        let client = params.get("clientApiVersion").and_then(Value::as_str).unwrap_or("");
        if client == API_VERSION {
            Ok(())
        } else {
            Err(DErr {
                code: -10013,
                name: "incompatibleClientVersion",
                message: format!("Incompatible client version {client}; the service speaks {API_VERSION}."),
            })
        }
    };
    let result = match method {
        "ping" => version_ok().map(|_| json!({"serverApiVersion": API_VERSION})),
        "close" => return (json!({"jsonrpc": "2.0", "id": id, "result": {}}), true),
        "request" => version_ok().and_then(|_| {
            let rt = params.get("requestType").and_then(Value::as_str).ok_or(DErr {
                code: -10002, name: "couldNotGetRequestTypeName", message: "Could not get request type name".into(),
            })?;
            if let Some(deadline) = params.get("deadlineUnixMilliseconds").and_then(Value::as_u64) {
                if now_ms() > deadline {
                    return Err(DErr { code: -10100, name: "requestDeadlineExceeded", message: "Request deadline exceeded".into() });
                }
            }
            let command = rt.strip_prefix(REQUEST_PREFIX).ok_or_else(|| DErr {
                code: -10003, name: "couldNotResolveRequestType", message: format!("Could not resolve request type {rt}"),
            })?;
            let request = params.get("request").cloned().unwrap_or(json!({}));
            dispatch(command, &request)
        }),
        _ => Err(DErr::rpc(-32601, "Method not found")),
    };
    match result {
        Ok(v) => {
            let resp = json!({"jsonrpc": "2.0", "id": id, "result": v});
            if serde_json::to_vec(&resp).map(|b| b.len()).unwrap_or(0) > MAX_FRAME {
                return (error_response(&id, &DErr::unknown("Response exceeds maximum frame size")), false);
            }
            (resp, false)
        }
        Err(e) => (error_response(&id, &e), false),
    }
}

/// Socket path: `--socket <path>` (private per-host driver, see main), else `$TCU_DRIVER_SOCKET`, else `$XDG_RUNTIME_DIR/tcu/tcu.sock`, else `/tmp/tcu-$UID/tcu.sock`.
pub fn socket_path() -> PathBuf {
    if let Ok(p) = std::env::var("TCU_DRIVER_SOCKET") {
        return PathBuf::from(p);
    }
    match std::env::var("XDG_RUNTIME_DIR") {
        Ok(d) if !d.is_empty() => Path::new(&d).join("tcu").join("tcu.sock"),
        _ => PathBuf::from(format!("/tmp/tcu-{}/tcu.sock", unsafe { libc::getuid() })),
    }
}

/// Creates the 0700 directory, takes the single-instance flock and binds a 0600 socket.
/// `Ok(None)` means another driver holds the lock (caller exits 0).
pub fn bind(path: &Path) -> io::Result<Option<(UnixListener, std::fs::File)>> {
    let dir = path.parent().unwrap_or(Path::new("."));
    std::fs::create_dir_all(dir)?;
    let uid = unsafe { libc::getuid() };
    let meta = std::fs::metadata(dir)?;
    if meta.uid() != uid {
        return Err(io::Error::other("socket directory has unsafe permissions"));
    }
    if meta.mode() & 0o077 != 0 {
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    let lock = std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(path.with_extension("sock.lock"))?;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Ok(None);
    }
    if let Ok(m) = std::fs::symlink_metadata(path) {
        if m.uid() != uid {
            return Err(io::Error::other("socket has unexpected owner"));
        }
        std::fs::remove_file(path)?; // stale: we hold the lock
    }
    let listener = UnixListener::bind(path)?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    Ok(Some((listener, lock)))
}

/// The peer must run as our uid (SO_PEERCRED).
/// Uid only; the macOS signature/ancestry rules have no Linux equivalent yet.
pub fn peer_is_same_uid(s: &UnixStream) -> bool {
    if std::env::var("TCU_IPC_ALLOW_ANY_SAME_UID").as_deref() == Ok("1") {
        return true;
    }
    peer_uid(s) == Some(unsafe { libc::getuid() })
}

#[cfg(target_os = "linux")]
fn peer_uid(s: &UnixStream) -> Option<u32> {
    let mut cred = libc::ucred { pid: 0, uid: 0, gid: 0 };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(s.as_raw_fd(), libc::SOL_SOCKET, libc::SO_PEERCRED, &mut cred as *mut _ as *mut libc::c_void, &mut len)
    };
    (rc == 0).then_some(cred.uid)
}

#[cfg(not(target_os = "linux"))]
fn peer_uid(s: &UnixStream) -> Option<u32> {
    let (mut uid, mut gid) = (0, 0);
    (unsafe { libc::getpeereid(s.as_raw_fd(), &mut uid, &mut gid) } == 0).then_some(uid)
}

/// Constant-time comparison of the connection's `params.authToken` with the launch token.
fn token_matches(msg: &Value, token: &str) -> bool {
    let got = msg.get("params").and_then(|p| p.get("authToken")).and_then(Value::as_str).unwrap_or("").as_bytes();
    got.len() == token.len() && got.iter().zip(token.as_bytes()).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
}

/// Serve one connection serially until EOF, `close`, or an oversized frame.
/// With a launch `token`, the first message must carry it as `params.authToken`.
pub fn serve_connection(mut s: UnixStream, token: Option<&str>, dispatch: &mut dyn FnMut(&str, &Value) -> Result<Value, DErr>) {
    let mut authed = peer_is_same_uid(&s);
    let mut first = true;
    loop {
        let msg = match read_frame(&mut s) {
            Ok(Some(m)) => m,
            _ => return,
        };
        if first {
            first = false;
            authed = authed && token.map_or(true, |t| token_matches(&msg, t));
        }
        if !authed {
            let id = msg.get("id").cloned().unwrap_or(Value::Null);
            let e = DErr { code: -10000, name: "senderProcessNotAuthenticated", message: "Sender process is not authenticated".into() };
            let _ = write_frame(&mut s, &error_response(&id, &e));
            return;
        }
        let (resp, close) = respond(&msg, dispatch);
        if write_frame(&mut s, &resp).is_err() || close {
            return;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn echo(cmd: &str, req: &Value) -> Result<Value, DErr> {
        if cmd == "fail" {
            return Err(DErr::invalid("bad"));
        }
        Ok(json!({"cmd": cmd, "req": req}))
    }

    #[test]
    fn json_rpc() {
        let mut d = echo;
        let (r, _) = respond(&json!({"id": 1, "method": "ping", "params": {"clientApiVersion": API_VERSION}}), &mut d);
        assert_eq!(r["result"]["serverApiVersion"], API_VERSION);
        let (r, _) = respond(&json!({"id": 1, "method": "ping", "params": {"clientApiVersion": "X-1"}}), &mut d);
        assert_eq!(r["error"]["code"], -10013);
        assert_eq!(r["error"]["message"], "Incompatible client version X-1; the service speaks TCUComputerUseIPC-1.");
        let req = |rt: &str, extra: Value| {
            let mut p = json!({"clientApiVersion": API_VERSION, "requestType": rt, "request": {"window": 7}});
            for (k, v) in extra.as_object().unwrap() { p[k] = v.clone(); }
            json!({"jsonrpc": "2.0", "id": "a", "method": "request", "params": p})
        };
        let (r, _) = respond(&req("DesktopLinux.list_windows", json!({})), &mut d);
        assert_eq!(r["result"], json!({"cmd": "list_windows", "req": {"window": 7}}));
        assert_eq!(r["id"], "a");
        let (r, _) = respond(&req("ComputerUseIPCListAppsRequest", json!({})), &mut d);
        assert_eq!(r["error"], json!({"code": -10003, "message": "Could not resolve request type ComputerUseIPCListAppsRequest", "data": {"name": "couldNotResolveRequestType"}}));
        let (r, _) = respond(&req("DesktopLinux.x", json!({"deadlineUnixMilliseconds": 1})), &mut d);
        assert_eq!(r["error"]["code"], -10100);
        let (r, _) = respond(&req("DesktopLinux.fail", json!({})), &mut d);
        assert_eq!(r["error"]["data"]["name"], "invalidRequest");
        let (r, _) = respond(&json!({"id": 2, "method": "nope"}), &mut d);
        assert_eq!(r["error"]["code"], -32601);
        let (r, _) = respond(&json!({"id": [1], "method": "ping"}), &mut d);
        assert_eq!(r["error"]["code"], -32600);
        let (r, close) = respond(&json!({"id": 3, "method": "close", "params": {}}), &mut d);
        assert_eq!((r["result"].clone(), close), (json!({}), true));
    }

    #[test]
    fn socket_round_trip() {
        let dir = std::env::temp_dir().join(format!("tcu-ipc-test-{}", std::process::id()));
        let path = dir.join("o.sock");
        let (listener, _lock) = bind(&path).unwrap().unwrap();
        assert!(bind(&path).unwrap().is_none(), "second instance must see the lock");
        assert_eq!(std::fs::metadata(&path).unwrap().mode() & 0o777, 0o600);
        let t = std::thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            serve_connection(s, None, &mut echo);
        });
        let mut c = UnixStream::connect(&path).unwrap();
        write_frame(&mut c, &json!({"jsonrpc": "2.0", "id": 1, "method": "ping", "params": {"clientApiVersion": API_VERSION}})).unwrap();
        write_frame(&mut c, &json!({"jsonrpc": "2.0", "id": 2, "method": "request", "params": {"clientApiVersion": API_VERSION, "requestType": "DesktopLinux.a", "request": {}}})).unwrap();
        assert_eq!(read_frame(&mut c).unwrap().unwrap()["id"], 1);
        assert_eq!(read_frame(&mut c).unwrap().unwrap()["result"]["cmd"], "a");
        c.write_all(&(MAX_FRAME as u32 + 1).to_le_bytes()).unwrap();
        assert!(read_frame(&mut c).unwrap().is_none(), "oversized frame closes the connection");
        t.join().unwrap();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn launch_token_gates_the_connection() {
        let ping = |token: Option<&str>| {
            let mut p = json!({"clientApiVersion": API_VERSION});
            if let Some(t) = token { p["authToken"] = json!(t); }
            json!({"jsonrpc": "2.0", "id": 1, "method": "ping", "params": p})
        };
        for (sent, ok) in [(None, false), (Some("wrong"), false), (Some("secret-x"), false), (Some("secret"), true)] {
            let (a, mut b) = UnixStream::pair().unwrap();
            let t = std::thread::spawn(move || serve_connection(a, Some("secret"), &mut echo));
            write_frame(&mut b, &ping(sent)).unwrap();
            let r = read_frame(&mut b).unwrap().unwrap();
            assert_eq!(r["error"]["code"].as_i64() != Some(-10000), ok, "{sent:?} → {r}");
            if ok {
                // later messages on an authenticated connection need no token
                write_frame(&mut b, &ping(None)).unwrap();
                assert_eq!(read_frame(&mut b).unwrap().unwrap()["result"]["serverApiVersion"], API_VERSION);
            }
            drop(b);
            t.join().unwrap();
        }
    }
}
