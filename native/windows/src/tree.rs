// The fixed per-element field list the driver sends for every UI Automation element (one `ElementFromHandleBuildCache` fetch,
// see win/uia.rs) and the JSON node the TS host renders (packages/cua/src/kernel/windows/render.ts).
use serde_json::{json, Map, Value};

pub const NODE_BUDGET: usize = 2_000; // same cap as the Linux walk; a bigger tree is cut, not paged
pub const VALUE_CHARS: usize = 2_000; // per-element Value; full text goes to `document_text`
pub const DOCUMENT_CHARS: i32 = 100_000;

/// UIA_ButtonControlTypeId (50000) … UIA_AppBarControlTypeId (50040), programmatic names.
const CONTROL_TYPES: [&str; 41] = [
    "Button", "Calendar", "CheckBox", "ComboBox", "Edit", "Hyperlink", "Image", "ListItem", "List", "Menu", "MenuBar",
    "MenuItem", "ProgressBar", "RadioButton", "ScrollBar", "Slider", "Spinner", "StatusBar", "Tab", "TabItem", "Text",
    "ToolBar", "ToolTip", "Tree", "TreeItem", "Custom", "Group", "Thumb", "DataGrid", "DataItem", "Document",
    "SplitButton", "Window", "Pane", "Header", "HeaderItem", "Table", "TitleBar", "Separator", "SemanticZoom", "AppBar",
];

pub fn control_type_name(id: i32) -> &'static str {
    id.checked_sub(50_000).and_then(|i| CONTROL_TYPES.get(i as usize)).copied().unwrap_or("Custom")
}

/// Pattern availability (the `Is*PatternAvailable` properties in the cache request).
#[derive(Debug, Default, Clone, Copy)]
pub struct Patterns {
    pub invoke: bool,
    pub toggle: bool,
    pub expand_collapse: bool,
    pub selection_item: bool,
    pub scroll_item: bool,
    pub value: bool,
}

/// Everything the driver reads per element. All of it comes from the cache, so building the tree costs one round trip.
#[derive(Debug, Default, Clone)]
pub struct Fields {
    pub id: String, // RuntimeId joined with '.'
    pub control_type: i32,
    pub name: String,
    pub automation_id: String,
    pub class_name: String,
    pub help_text: String,
    pub rect: [i32; 4], // screen pixels: x, y, width, height
    pub enabled: bool,
    pub focused: bool,
    pub focusable: bool,
    pub offscreen: bool,
    pub value: Option<String>,
    pub value_read_only: bool,
    pub toggle: Option<i32>,       // ToggleState: 0 off, 1 on, 2 indeterminate
    pub expand: Option<i32>,       // ExpandCollapseState: 0 collapsed, 1 expanded, 2 partially, 3 leaf
    pub selected: Option<bool>,
    pub patterns: Patterns,
}

impl Fields {
    pub fn settable(&self) -> bool {
        self.patterns.value && !self.value_read_only && self.enabled
    }

    /// Action names as `perform_secondary_action` accepts them; the first one is what a plain click invokes.
    pub fn actions(&self) -> Vec<&'static str> {
        let p = self.patterns;
        let mut out = Vec::new();
        if p.invoke {
            out.push("Invoke");
        }
        if p.toggle {
            out.push("Toggle");
        }
        if p.expand_collapse {
            match self.expand {
                Some(0) => out.push("Expand"),
                Some(1) => out.push("Collapse"),
                Some(2) => out.extend(["Expand", "Collapse"]),
                _ => {}
            }
        }
        if p.selection_item && self.selected != Some(true) {
            out.push("Select");
        }
        if p.scroll_item && self.offscreen {
            out.push("ScrollIntoView");
        }
        out
    }

    pub fn to_json(&self, children: Vec<Value>) -> Value {
        let mut o = Map::new();
        o.insert("id".into(), json!(self.id));
        o.insert("control_type".into(), json!(control_type_name(self.control_type)));
        for (k, v) in [("name", &self.name), ("automation_id", &self.automation_id), ("class_name", &self.class_name), ("help_text", &self.help_text)] {
            if !v.is_empty() {
                o.insert(k.into(), json!(v));
            }
        }
        if let Some(v) = self.value.as_deref().filter(|v| !v.is_empty()) {
            o.insert("value".into(), json!(truncate(v, VALUE_CHARS)));
        }
        o.insert("rect".into(), json!(self.rect));
        o.insert("enabled".into(), json!(self.enabled));
        o.insert("focused".into(), json!(self.focused));
        o.insert("focusable".into(), json!(self.focusable));
        o.insert("settable".into(), json!(self.settable()));
        if let Some(t) = self.toggle.filter(|_| self.patterns.toggle) {
            o.insert("toggle".into(), json!(["off", "on", "indeterminate"].get(t as usize).copied().unwrap_or("indeterminate")));
        }
        if let Some(e) = self.expand.filter(|_| self.patterns.expand_collapse) {
            if let Some(s) = ["collapsed", "expanded", "partially_expanded"].get(e as usize) {
                o.insert("expand".into(), json!(s));
            }
        }
        if let Some(s) = self.selected.filter(|_| self.patterns.selection_item) {
            o.insert("selected".into(), json!(s));
        }
        o.insert("actions".into(), json!(self.actions()));
        if !children.is_empty() {
            o.insert("children".into(), Value::Array(children));
        }
        Value::Object(o)
    }
}

pub fn truncate(s: &str, max: usize) -> String {
    match s.char_indices().nth(max) {
        Some((i, _)) => format!("{}…", &s[..i]),
        None => s.to_string(),
    }
}

/// Pixels → wheel deltas (120 per notch), one message per notch; positive pixels scroll down/right.
/// `WM_MOUSEWHEEL` is positive away from the user (up); `WM_MOUSEHWHEEL` is positive to the right.
pub fn wheel_notches(pixels: f64, px_per_notch: f64) -> i32 {
    if pixels == 0.0 {
        return 0;
    }
    let n = (pixels.abs() / px_per_notch).round().max(1.0) as i32;
    if pixels < 0.0 { -n } else { n }
}

/// Text typed through `WM_CHAR`: one UTF-16 unit per message, "\r\n" and "\n" become a single CR (what Return types).
pub fn char_units(text: &str) -> Vec<u16> {
    let normalized = text.replace("\r\n", "\n");
    normalized.encode_utf16().map(|u| if u == b'\n' as u16 { b'\r' as u16 } else { u }).collect()
}

/// Edit controls want CRLF line ends (`EM_REPLACESEL`).
pub fn crlf(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\n', "\r\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn button() -> Fields {
        Fields {
            id: "42.1.7".into(), control_type: 50000, name: "Save".into(), rect: [10, 20, 80, 24], enabled: true,
            focusable: true, patterns: Patterns { invoke: true, ..Default::default() }, ..Default::default()
        }
    }

    #[test]
    fn fixed_fields_to_json() {
        assert_eq!(control_type_name(50030), "Document");
        assert_eq!(control_type_name(50040), "AppBar");
        assert_eq!(control_type_name(1), "Custom");
        assert_eq!(button().to_json(vec![]), json!({
            "id": "42.1.7", "control_type": "Button", "name": "Save", "rect": [10, 20, 80, 24], "enabled": true,
            "focused": false, "focusable": true, "settable": false, "actions": ["Invoke"]
        }));
        let edit = Fields {
            control_type: 50004, value: Some("x".repeat(VALUE_CHARS + 5)), enabled: true,
            patterns: Patterns { value: true, ..Default::default() }, ..button()
        };
        let j = edit.to_json(vec![json!({"id": "c"})]);
        assert_eq!(j["settable"], true);
        assert_eq!(j["value"].as_str().unwrap().chars().count(), VALUE_CHARS + 1);
        assert_eq!(j["children"], json!([{"id": "c"}]));
        let ro = Fields { value_read_only: true, ..edit };
        assert_eq!(ro.to_json(vec![])["settable"], false);
    }

    #[test]
    fn actions_follow_patterns_and_state() {
        let p = Patterns { toggle: true, expand_collapse: true, selection_item: true, scroll_item: true, ..Default::default() };
        let f = Fields { patterns: p, toggle: Some(1), expand: Some(0), selected: Some(false), offscreen: true, ..Default::default() };
        assert_eq!(f.actions(), vec!["Toggle", "Expand", "Select", "ScrollIntoView"]);
        let j = f.to_json(vec![]);
        assert_eq!((j["toggle"].clone(), j["expand"].clone(), j["selected"].clone()), (json!("on"), json!("collapsed"), json!(false)));
        let f = Fields { expand: Some(1), selected: Some(true), offscreen: false, ..f };
        assert_eq!(f.actions(), vec!["Toggle", "Collapse"]);
        let leaf = Fields { patterns: Patterns { expand_collapse: true, ..Default::default() }, expand: Some(3), ..Default::default() };
        assert!(leaf.actions().is_empty() && leaf.to_json(vec![]).get("expand").is_none());
    }

    #[test]
    fn wheel_and_text() {
        assert_eq!(wheel_notches(600.0, 60.0), 10);
        assert_eq!(wheel_notches(-10.0, 60.0), -1, "a small scroll still moves one notch");
        assert_eq!(wheel_notches(0.0, 60.0), 0);
        assert_eq!(char_units("a\r\nb\nc"), vec![97, 13, 98, 13, 99]);
        assert_eq!(char_units("✓😀").len(), 3, "astral characters are a surrogate pair");
        assert_eq!(crlf("a\nb\r\nc"), "a\r\nb\r\nc");
        assert_eq!(truncate("héllo", 2), "hé…");
    }
}
