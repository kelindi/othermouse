// AT-SPI over D-Bus: find a window's accessible frame, capture its tree (structured, native ids), act on elements.
// Native element id = "<unique bus name><object path>", e.g. ":1.42/org/a11y/atspi/accessible/17".
use crate::ipc::DErr;
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::Duration;
use zbus::blocking::{connection, Connection};
use zbus::message::Message;
use zbus::zvariant::{DynamicType, OwnedObjectPath, OwnedValue};

const ACC: &str = "org.a11y.atspi.Accessible";
const PROPS: &str = "org.freedesktop.DBus.Properties";
const MAX_NODES: usize = 2000; // bounds capture time on huge trees; raise if a real app needs more
const MAX_DEPTH: usize = 60;
const MAX_TEXT: i32 = 10_000;

/// AT-SPI StateType, in enum order (at-spi2-core atspi-constants.h).
pub const STATES: &[&str] = &[
    "invalid", "active", "armed", "busy", "checked", "collapsed", "defunct", "editable", "enabled", "expandable",
    "expanded", "focusable", "focused", "has_tooltip", "horizontal", "iconified", "modal", "multi_line",
    "multiselectable", "opaque", "pressed", "resizable", "selectable", "selected", "sensitive", "showing",
    "single_line", "stale", "transient", "vertical", "visible", "manages_descendants", "indeterminate", "required",
    "truncated", "animated", "invalid_entry", "supports_autocompletion", "selectable_text", "is_default", "visited",
    "checkable", "has_popup", "read_only",
];

pub fn state_names(bits: &[u32]) -> Vec<&'static str> {
    let mut out = Vec::new();
    for (word, b) in bits.iter().enumerate() {
        for i in 0..32 {
            if b & (1 << i) != 0 {
                if let Some(n) = STATES.get(word * 32 + i) {
                    out.push(*n);
                }
            }
        }
    }
    out
}

pub fn split_id(id: &str) -> Result<(&str, &str), DErr> {
    let i = id.find('/').ok_or_else(|| DErr::invalid(format!("Unknown element ID {id}.")))?;
    Ok((&id[..i], &id[i..]))
}

pub struct Atspi {
    bus: Connection,
    pids: Mutex<HashMap<String, u32>>,
}

impl Atspi {
    pub fn connect() -> Result<Atspi, DErr> {
        let session = Connection::session()?;
        // Ask toolkits to expose their trees (Qt and others check this flag; GTK always does).
        let _ = session.call_method(Some("org.a11y.Bus"), "/org/a11y/bus", Some(PROPS), "Set", &("org.a11y.Status", "IsEnabled", zbus::zvariant::Value::from(true)));
        let addr: String = session.call_method(Some("org.a11y.Bus"), "/org/a11y/bus", Some("org.a11y.Bus"), "GetAddress", &())?.body().deserialize()?;
        let bus = connection::Builder::address(addr.as_str())?.method_timeout(Duration::from_secs(3)).build()?;
        Ok(Atspi { bus, pids: Mutex::default() })
    }

    fn call<B: serde::Serialize + DynamicType>(&self, dest: &str, path: &str, iface: &str, method: &str, body: &B) -> Result<Message, DErr> {
        Ok(self.bus.call_method(Some(dest), path, Some(iface), method, body)?)
    }

    fn children(&self, dest: &str, path: &str) -> Vec<(String, String)> {
        self.call(dest, path, ACC, "GetChildren", &())
            .and_then(|m| Ok(m.body().deserialize::<Vec<(String, OwnedObjectPath)>>()?))
            .map(|v| v.into_iter().map(|(b, p)| (b, p.as_str().to_string())).collect())
            .unwrap_or_default()
    }

    fn props(&self, dest: &str, path: &str) -> HashMap<String, OwnedValue> {
        self.call(dest, path, PROPS, "GetAll", &(ACC,)).and_then(|m| Ok(m.body().deserialize()?)).unwrap_or_default()
    }

    fn prop(&self, dest: &str, path: &str, iface: &str, name: &str) -> Option<OwnedValue> {
        self.call(dest, path, PROPS, "Get", &(iface, name)).ok()?.body().deserialize::<OwnedValue>().ok()
    }

    fn states(&self, dest: &str, path: &str) -> Vec<&'static str> {
        self.call(dest, path, ACC, "GetState", &()).and_then(|m| Ok(m.body().deserialize::<Vec<u32>>()?)).map(|b| state_names(&b)).unwrap_or_default()
    }

    fn string(v: Option<&OwnedValue>) -> String {
        v.and_then(|v| String::try_from(v.try_clone().ok()?).ok()).unwrap_or_default()
    }

    fn pid(&self, bus: &str) -> u32 {
        if let Some(p) = self.pids.lock().unwrap().get(bus) {
            return *p;
        }
        let pid = self
            .call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetConnectionUnixProcessID", &(bus,))
            .and_then(|m| Ok(m.body().deserialize::<u32>()?))
            .unwrap_or(0);
        self.pids.lock().unwrap().insert(bus.to_string(), pid);
        pid
    }

    /// The accessible top-level for an X window: the app by pid (or by name ≈ WM_CLASS), then the showing child
    /// whose screen extents best match the window's rectangle, with an exact title match winning ties.
    pub fn find_frame(&self, pid: u32, title: &str, class: &[&str], rect: (i32, i32, i32, i32)) -> Option<String> {
        let apps = self.children("org.a11y.atspi.Registry", "/org/a11y/atspi/accessible/root");
        let app = apps.iter().find(|(b, _)| pid != 0 && self.pid(b) == pid).or_else(|| {
            apps.iter().find(|(b, p)| {
                let n = Self::string(self.props(b, p).get("Name")).to_lowercase();
                !n.is_empty() && class.iter().any(|c| c.to_lowercase() == n)
            })
        })?;
        self.children(&app.0, &app.1)
            .into_iter()
            .filter(|(b, p)| self.states(b, p).contains(&"showing"))
            .min_by_key(|(b, p)| {
                let (x, y, w, h) = self.extents(b, p).unwrap_or((i32::MIN / 4, 0, 0, 0));
                let distance = (x - rect.0).abs() + (y - rect.1).abs() + (w - rect.2).abs() + (h - rect.3).abs();
                let titled = !title.is_empty() && Self::string(self.props(b, p).get("Name")) == title;
                distance as i64 + if titled { 0 } else { 500 }
            })
            .map(|(b, p)| format!("{b}{p}"))
    }

    fn extents(&self, bus: &str, path: &str) -> Option<(i32, i32, i32, i32)> {
        self.call(bus, path, "org.a11y.atspi.Component", "GetExtents", &(0u32,)).ok()?.body().deserialize().ok()
    }

    /// Structured tree rooted at `id`: `{id, role, name?, description?, value?, states, actions?, children?}`.
    pub fn tree(&self, id: &str) -> Result<Value, DErr> {
        let mut budget = MAX_NODES;
        let (b, p) = split_id(id)?;
        self.node(b, p, 0, &mut budget).ok_or_else(|| DErr::unknown("The window's accessible frame is gone."))
    }

    /// `None` for an off-screen (not `showing`) descendant: closed menus, hidden pages, scrolled-away rows.
    fn node(&self, bus: &str, path: &str, depth: usize, budget: &mut usize) -> Option<Value> {
        let states = self.states(bus, path);
        if depth > 0 && !states.contains(&"showing") {
            return None;
        }
        *budget = budget.saturating_sub(1);
        let props = self.props(bus, path);
        let role: String = self.call(bus, path, ACC, "GetRoleName", &()).and_then(|m| Ok(m.body().deserialize()?)).unwrap_or_default();
        let ifaces: Vec<String> = self.call(bus, path, ACC, "GetInterfaces", &()).and_then(|m| Ok(m.body().deserialize()?)).unwrap_or_default();
        let has = |i: &str| ifaces.iter().any(|x| x == i);
        let name = Self::string(props.get("Name"));
        let mut o = Map::new();
        o.insert("id".into(), json!(format!("{bus}{path}")));
        o.insert("role".into(), json!(role));
        if !name.is_empty() {
            o.insert("name".into(), json!(name));
        }
        let desc = Self::string(props.get("Description"));
        if !desc.is_empty() {
            o.insert("description".into(), json!(desc));
        }
        if has("org.a11y.atspi.Text") && (has("org.a11y.atspi.EditableText") || name.is_empty()) {
            let count = self.prop(bus, path, "org.a11y.atspi.Text", "CharacterCount").and_then(|v| i32::try_from(v).ok()).unwrap_or(0);
            if count > 0 {
                if let Ok(t) = self.call(bus, path, "org.a11y.atspi.Text", "GetText", &(0i32, count.min(MAX_TEXT))).and_then(|m| Ok(m.body().deserialize::<String>()?)) {
                    o.insert("value".into(), json!(t));
                }
            }
        } else if has("org.a11y.atspi.Value") {
            if let Some(v) = self.prop(bus, path, "org.a11y.atspi.Value", "CurrentValue").and_then(|v| f64::try_from(v).ok()) {
                o.insert("value".into(), json!(if v.fract() == 0.0 { format!("{}", v as i64) } else { format!("{v}") }));
            }
        }
        o.insert("states".into(), json!(states));
        if has("org.a11y.atspi.Action") {
            let actions: Vec<String> = self.actions(bus, path);
            if !actions.is_empty() {
                o.insert("actions".into(), json!(actions));
            }
        }
        if depth < MAX_DEPTH {
            let mut kids = Vec::new();
            for (cb, cp) in self.children(bus, path) {
                if *budget == 0 {
                    break;
                }
                kids.extend(self.node(&cb, &cp, depth + 1, budget));
            }
            if !kids.is_empty() {
                o.insert("children".into(), Value::Array(kids));
            }
        }
        Some(Value::Object(o))
    }

    fn actions(&self, bus: &str, path: &str) -> Vec<String> {
        self.call(bus, path, "org.a11y.atspi.Action", "GetActions", &())
            .and_then(|m| Ok(m.body().deserialize::<Vec<(String, String, String)>>()?))
            .map(|v| v.into_iter().map(|(n, _, _)| n).collect())
            .unwrap_or_default()
    }

    /// Invoke the first action whose name matches (case-insensitive). Ok(false) when the element has none of them.
    pub fn do_action(&self, id: &str, names: &[&str]) -> Result<bool, DErr> {
        let (b, p) = split_id(id)?;
        let actions = self.actions(b, p);
        for n in names {
            if let Some(i) = actions.iter().position(|a| a.eq_ignore_ascii_case(n)) {
                return Ok(self.call(b, p, "org.a11y.atspi.Action", "DoAction", &(i as i32))?.body().deserialize::<bool>()?);
            }
        }
        Ok(false)
    }

    pub fn action_names(&self, id: &str) -> Result<Vec<String>, DErr> {
        let (b, p) = split_id(id)?;
        Ok(self.actions(b, p))
    }

    /// Screen-space center of the element.
    pub fn center(&self, id: &str) -> Result<(i32, i32), DErr> {
        let (b, p) = split_id(id)?;
        let (x, y, w, h) = self.extents(b, p).ok_or_else(|| DErr::invalid("The element has no on-screen position; refresh get_window_state()."))?;
        if w <= 0 || h <= 0 {
            return Err(DErr::invalid("The element is not on screen; refresh get_window_state()."));
        }
        Ok((x + w / 2, y + h / 2))
    }

    pub fn grab_focus(&self, id: &str) -> bool {
        split_id(id)
            .ok()
            .and_then(|(b, p)| self.call(b, p, "org.a11y.atspi.Component", "GrabFocus", &()).ok())
            .and_then(|m| m.body().deserialize::<bool>().ok())
            .unwrap_or(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn states_and_ids() {
        // enabled(8) | focusable(11) | focused(12) | sensitive(24) | showing(25) ; word 2: checkable(41)
        let bits = [(1 << 8) | (1 << 11) | (1 << 12) | (1 << 24) | (1 << 25), 1 << (41 - 32)];
        assert_eq!(state_names(&bits), vec!["enabled", "focusable", "focused", "sensitive", "showing", "checkable"]);
        assert_eq!(split_id(":1.42/org/a11y/atspi/accessible/17").unwrap(), (":1.42", "/org/a11y/atspi/accessible/17"));
        assert!(split_id("17").is_err());
    }
}
