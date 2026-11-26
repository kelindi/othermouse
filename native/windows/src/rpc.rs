// Driver IPC framing and JSON-RPC 2.0. Transport-independent; the named pipe is in win/pipe.rs.
// Same contract as native/linux/src/ipc.rs, with `DesktopWindows.` requests.
use serde_json::{json, Value};
use std::io::{self, Read, Write};
use std::time::{SystemTime, UNIX_EPOCH};

pub const API_VERSION: &str = "TCUComputerUseIPC-1";
pub const MAX_FRAME: usize = 8_388_608;
pub const REQUEST_PREFIX: &str = "DesktopWindows.";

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
    pub fn stopped() -> Self {
        DErr {
            code: -10012,
            name: "userStoppedSession",
            message: "The user stopped Computer Use (pressed Esc). It will work again after the next user message.".into(),
        }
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
        Err(e) if matches!(e.kind(), io::ErrorKind::UnexpectedEof | io::ErrorKind::BrokenPipe) => return Ok(None),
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
    let mut buf = Vec::with_capacity(4 + body.len());
    buf.extend_from_slice(&(body.len() as u32).to_le_bytes());
    buf.extend_from_slice(&body);
    w.write_all(&buf)?; // one write: a message-boundary-free byte pipe still prefers fewer WriteFile calls
    w.flush()
}

pub fn error_response(id: &Value, e: &DErr) -> Value {
    let mut err = json!({"code": e.code, "message": e.message});
    if !e.name.is_empty() {
        err["data"] = json!({"name": e.name});
    }
    json!({"jsonrpc": "2.0", "id": id, "error": err})
}

pub fn not_authenticated(id: &Value) -> Value {
    error_response(id, &DErr { code: -10000, name: "senderProcessNotAuthenticated", message: "Sender process is not authenticated".into() })
}

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// `dispatch(command, request, turnMetadata)`; `command` is the part after `DesktopWindows.`.
pub type Dispatch<'a> = dyn FnMut(&str, &Value, &Value) -> Result<Value, DErr> + 'a;

/// One JSON-RPC message → (response, close connection afterwards).
pub fn respond(msg: &Value, dispatch: &mut Dispatch) -> (Value, bool) {
    let id = msg.get("id").cloned().unwrap_or(Value::Null);
    if !(id.is_number() || id.is_string()) {
        return (error_response(&Value::Null, &DErr::rpc(-32600, "Invalid Request")), false);
    }
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let version_ok = || -> Result<(), DErr> {
        let client = params.get("clientApiVersion").and_then(Value::as_str).unwrap_or("");
        if client == API_VERSION {
            return Ok(());
        }
        Err(DErr { code: -10013, name: "incompatibleClientVersion", message: format!("Incompatible client version {client}; the service speaks {API_VERSION}.") })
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
            let turn = params.get("turnMetadata").cloned().unwrap_or(Value::Null);
            dispatch(command, &request, &turn)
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

/// Constant-time comparison of the connection's `params.authToken` with the launch token.
fn token_matches(msg: &Value, token: &str) -> bool {
    let got = msg.get("params").and_then(|p| p.get("authToken")).and_then(Value::as_str).unwrap_or("").as_bytes();
    got.len() == token.len() && got.iter().zip(token.as_bytes()).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
}

/// Serve one connection serially until EOF, `close`, or an oversized frame. `authed` is the transport's peer check;
/// with a launch `token` (private driver) the first message must also carry it as `params.authToken`.
pub fn serve<S: Read + Write>(mut s: S, mut authed: bool, token: Option<&str>, dispatch: &mut Dispatch) {
    let mut first = true;
    loop {
        let msg = match read_frame(&mut s) {
            Ok(Some(m)) => m,
            _ => return,
        };
        if first {
            first = false;
            authed = authed && token.is_none_or(|t| token_matches(&msg, t));
        }
        if !authed {
            let _ = write_frame(&mut s, &not_authenticated(&msg.get("id").cloned().unwrap_or(Value::Null)));
            return;
        }
        let (resp, close) = respond(&msg, dispatch);
        if write_frame(&mut s, &resp).is_err() || close {
            return;
        }
    }
}

/// Esc kill switch bookkeeping: a physical Esc stops the turn of the latest request; a new turn id clears it.
#[derive(Default)]
pub struct StopState {
    last_turn: Option<String>,
    stopped_turn: Option<String>,
}

impl StopState {
    fn key(turn: &Value) -> Option<String> {
        let conv = turn.get("thread_id").or_else(|| turn.get("session_id")).and_then(Value::as_str).unwrap_or("");
        turn.get("turn_id").and_then(Value::as_str).map(|t| format!("{conv}\0{t}"))
    }
    /// Call on every request with `esc` = "a physical Esc was seen since the last call".
    pub fn check(&mut self, turn: &Value, esc: bool) -> Result<(), DErr> {
        if esc {
            self.stopped_turn = self.last_turn.clone();
        }
        let Some(key) = Self::key(turn) else { return Ok(()) };
        self.last_turn = Some(key.clone());
        match &self.stopped_turn {
            Some(s) if *s == key => Err(DErr::stopped()),
            Some(_) => {
                self.stopped_turn = None;
                Ok(())
            }
            None => Ok(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn echo(cmd: &str, req: &Value, turn: &Value) -> Result<Value, DErr> {
        if cmd == "fail" {
            return Err(DErr::invalid("bad"));
        }
        Ok(json!({"cmd": cmd, "req": req, "turn": turn}))
    }

    fn req(rt: &str, extra: Value) -> Value {
        let mut p = json!({"clientApiVersion": API_VERSION, "requestType": rt, "request": {"window": 7}});
        for (k, v) in extra.as_object().unwrap() {
            p[k] = v.clone();
        }
        json!({"jsonrpc": "2.0", "id": "a", "method": "request", "params": p})
    }

    #[test]
    fn json_rpc() {
        let mut d = echo;
        let (r, _) = respond(&json!({"id": 1, "method": "ping", "params": {"clientApiVersion": API_VERSION}}), &mut d);
        assert_eq!(r["result"]["serverApiVersion"], API_VERSION);
        let (r, _) = respond(&json!({"id": 1, "method": "ping", "params": {"clientApiVersion": "X-1"}}), &mut d);
        assert_eq!(r["error"]["message"], "Incompatible client version X-1; the service speaks TCUComputerUseIPC-1.");
        let (r, _) = respond(&req("DesktopWindows.list_windows", json!({"turnMetadata": {"turn_id": "t"}})), &mut d);
        assert_eq!(r["result"], json!({"cmd": "list_windows", "req": {"window": 7}, "turn": {"turn_id": "t"}}));
        let (r, _) = respond(&req("DesktopLinux.list_windows", json!({})), &mut d);
        assert_eq!(r["error"], json!({"code": -10003, "message": "Could not resolve request type DesktopLinux.list_windows", "data": {"name": "couldNotResolveRequestType"}}));
        let (r, _) = respond(&req("DesktopWindows.x", json!({"deadlineUnixMilliseconds": 1})), &mut d);
        assert_eq!(r["error"]["code"], -10100);
        let (r, _) = respond(&req("DesktopWindows.fail", json!({})), &mut d);
        assert_eq!(r["error"]["data"]["name"], "invalidRequest");
        let (r, _) = respond(&json!({"id": 2, "method": "nope"}), &mut d);
        assert_eq!(r["error"]["code"], -32601);
        let (r, _) = respond(&json!({"id": [1], "method": "ping"}), &mut d);
        assert_eq!(r["error"]["code"], -32600);
        let (r, close) = respond(&json!({"id": 3, "method": "close", "params": {}}), &mut d);
        assert_eq!((r["result"].clone(), close), (json!({}), true));
    }

    /// An in-memory duplex: reads from `input`, collects writes.
    struct Duplex(io::Cursor<Vec<u8>>, Vec<u8>);
    impl Read for Duplex {
        fn read(&mut self, b: &mut [u8]) -> io::Result<usize> {
            self.0.read(b)
        }
    }
    impl Write for Duplex {
        fn write(&mut self, b: &[u8]) -> io::Result<usize> {
            self.1.write(b)
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    fn frames(msgs: &[Value]) -> Vec<u8> {
        let mut out = Vec::new();
        for m in msgs {
            write_frame(&mut out, m).unwrap();
        }
        out
    }

    #[test]
    fn serves_pipelined_and_refuses_unauthenticated() {
        let ping = json!({"jsonrpc": "2.0", "id": 1, "method": "ping", "params": {"clientApiVersion": API_VERSION}});
        let mut input = frames(&[ping.clone(), req("DesktopWindows.a", json!({}))]);
        input.extend_from_slice(&(MAX_FRAME as u32 + 1).to_le_bytes());
        let mut s = Duplex(io::Cursor::new(input), Vec::new());
        serve(&mut s, true, None, &mut echo);
        let mut out = io::Cursor::new(s.1);
        assert_eq!(read_frame(&mut out).unwrap().unwrap()["id"], 1);
        assert_eq!(read_frame(&mut out).unwrap().unwrap()["result"]["cmd"], "a");
        assert!(read_frame(&mut out).unwrap().is_none(), "oversized frame closes without a reply");

        let mut s = Duplex(io::Cursor::new(frames(std::slice::from_ref(&ping))), Vec::new());
        serve(&mut s, false, None, &mut echo);
        let r = read_frame(&mut io::Cursor::new(s.1)).unwrap().unwrap();
        assert_eq!(r["error"], json!({"code": -10000, "message": "Sender process is not authenticated", "data": {"name": "senderProcessNotAuthenticated"}}));
    }

    #[test]
    fn launch_token_gates_the_first_message() {
        let with = |t: &str| json!({"jsonrpc": "2.0", "id": 1, "method": "ping", "params": {"clientApiVersion": API_VERSION, "authToken": t}});
        let run = |msgs: &[Value]| {
            let mut s = Duplex(io::Cursor::new(frames(msgs)), Vec::new());
            serve(&mut s, true, Some("0123456789abcdef"), &mut echo);
            let mut out = io::Cursor::new(s.1);
            std::iter::from_fn(|| read_frame(&mut out).ok().flatten()).collect::<Vec<_>>()
        };
        let ok = run(&[with("0123456789abcdef"), req("DesktopWindows.a", json!({}))]);
        assert_eq!((ok[0]["result"]["serverApiVersion"].clone(), ok[1]["result"]["cmd"].clone()), (json!(API_VERSION), json!("a")), "later messages need no token");
        let bad = run(&[with("0123456789abcdeX"), req("DesktopWindows.a", json!({}))]);
        assert_eq!((bad.len(), bad[0]["error"]["code"].clone()), (1, json!(-10000)));
    }

    #[test]
    fn esc_stops_the_current_turn_until_the_next() {
        let t1 = json!({"session_id": "s", "turn_id": "1"});
        let t2 = json!({"session_id": "s", "turn_id": "2"});
        let mut s = StopState::default();
        assert!(s.check(&t1, false).is_ok());
        assert_eq!(s.check(&t1, true).unwrap_err().code, -10012);
        assert_eq!(s.check(&t1, false).unwrap_err().message, DErr::stopped().message);
        assert!(s.check(&Value::Null, false).is_ok(), "requests without turn metadata are not turn-scoped");
        assert!(s.check(&t2, false).is_ok());
        assert!(s.check(&t1, false).is_ok(), "cleared once a new turn arrived");
        let mut fresh = StopState::default();
        assert!(fresh.check(&t1, true).is_ok(), "Esc before any turn stops nothing");
    }
}
