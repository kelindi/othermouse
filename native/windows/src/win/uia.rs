// UI Automation: one `ElementFromHandleBuildCache` per window fetches the fixed field list (tree.rs `Fields`) for the whole
// control-view subtree in a single cross-process call; actions run on the live elements kept from the latest read.
use crate::rpc::DErr;
use crate::tree::{self, Fields, Patterns};
use serde_json::Value;
use std::collections::HashMap;
use windows::core::BSTR;
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
use windows::Win32::System::Variant::{VARIANT, VT_ARRAY, VT_I4};
use windows::Win32::UI::Accessibility::*;

const PROPS: &[UIA_PROPERTY_ID] = &[
    UIA_RuntimeIdPropertyId, UIA_ControlTypePropertyId, UIA_NamePropertyId, UIA_AutomationIdPropertyId,
    UIA_ClassNamePropertyId, UIA_HelpTextPropertyId, UIA_BoundingRectanglePropertyId, UIA_IsEnabledPropertyId,
    UIA_HasKeyboardFocusPropertyId, UIA_IsKeyboardFocusablePropertyId, UIA_IsOffscreenPropertyId,
    UIA_ValueValuePropertyId, UIA_ValueIsReadOnlyPropertyId, UIA_ToggleToggleStatePropertyId,
    UIA_ExpandCollapseExpandCollapseStatePropertyId, UIA_SelectionItemIsSelectedPropertyId,
    UIA_IsInvokePatternAvailablePropertyId, UIA_IsTogglePatternAvailablePropertyId,
    UIA_IsExpandCollapsePatternAvailablePropertyId, UIA_IsSelectionItemPatternAvailablePropertyId,
    UIA_IsScrollItemPatternAvailablePropertyId, UIA_IsValuePatternAvailablePropertyId,
];

pub struct Snapshot {
    pub tree: Value,
    pub focused: Option<String>,
    pub selected_text: Option<String>,
    pub document_text: Option<String>,
}

pub struct Uia {
    auto: IUIAutomation,
    req: IUIAutomationCacheRequest,
    /// window id → native id → live element, from the latest read of that window
    elements: HashMap<u32, HashMap<String, IUIAutomationElement>>,
}

fn prop(e: &IUIAutomationElement, p: UIA_PROPERTY_ID) -> Option<VARIANT> {
    unsafe { e.GetCachedPropertyValue(p) }.ok()
}
fn flag(e: &IUIAutomationElement, p: UIA_PROPERTY_ID) -> bool {
    prop(e, p).and_then(|v| bool::try_from(&v).ok()).unwrap_or(false)
}
fn int(e: &IUIAutomationElement, p: UIA_PROPERTY_ID) -> Option<i32> {
    prop(e, p).and_then(|v| i32::try_from(&v).ok())
}
fn string(e: &IUIAutomationElement, p: UIA_PROPERTY_ID) -> String {
    prop(e, p).and_then(|v| BSTR::try_from(&v).ok()).map(|b| b.to_string()).unwrap_or_default()
}

/// RuntimeId (VT_ARRAY | VT_I4) → "42.1.7".
fn runtime_id(v: &VARIANT) -> Option<String> {
    unsafe {
        let inner = &v.Anonymous.Anonymous;
        if inner.vt != VT_ARRAY | VT_I4 {
            return None;
        }
        let sa = inner.Anonymous.parray;
        if sa.is_null() || (*sa).cDims != 1 {
            return None;
        }
        let n = (*sa).rgsabound[0].cElements as usize;
        let ids = std::slice::from_raw_parts((*sa).pvData as *const i32, n);
        Some(ids.iter().map(i32::to_string).collect::<Vec<_>>().join("."))
    }
}

fn fields(e: &IUIAutomationElement) -> Option<Fields> {
    let id = runtime_id(&prop(e, UIA_RuntimeIdPropertyId)?)?;
    let r = unsafe { e.CachedBoundingRectangle() }.unwrap_or_default();
    let patterns = Patterns {
        invoke: flag(e, UIA_IsInvokePatternAvailablePropertyId),
        toggle: flag(e, UIA_IsTogglePatternAvailablePropertyId),
        expand_collapse: flag(e, UIA_IsExpandCollapsePatternAvailablePropertyId),
        selection_item: flag(e, UIA_IsSelectionItemPatternAvailablePropertyId),
        scroll_item: flag(e, UIA_IsScrollItemPatternAvailablePropertyId),
        value: flag(e, UIA_IsValuePatternAvailablePropertyId),
    };
    Some(Fields {
        id,
        control_type: int(e, UIA_ControlTypePropertyId).unwrap_or(0),
        name: string(e, UIA_NamePropertyId),
        automation_id: string(e, UIA_AutomationIdPropertyId),
        class_name: string(e, UIA_ClassNamePropertyId),
        help_text: string(e, UIA_HelpTextPropertyId),
        rect: [r.left, r.top, r.right - r.left, r.bottom - r.top],
        enabled: flag(e, UIA_IsEnabledPropertyId),
        focused: flag(e, UIA_HasKeyboardFocusPropertyId),
        focusable: flag(e, UIA_IsKeyboardFocusablePropertyId),
        offscreen: flag(e, UIA_IsOffscreenPropertyId),
        value: patterns.value.then(|| string(e, UIA_ValueValuePropertyId)),
        value_read_only: patterns.value && flag(e, UIA_ValueIsReadOnlyPropertyId),
        toggle: patterns.toggle.then(|| int(e, UIA_ToggleToggleStatePropertyId)).flatten(),
        expand: patterns.expand_collapse.then(|| int(e, UIA_ExpandCollapseExpandCollapseStatePropertyId)).flatten(),
        selected: patterns.selection_item.then(|| flag(e, UIA_SelectionItemIsSelectedPropertyId)),
        patterns,
    })
}

impl Uia {
    pub fn new() -> Result<Self, DErr> {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED); // S_FALSE when already initialized is fine
            let auto: IUIAutomation = CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER)?;
            let req = auto.CreateCacheRequest()?;
            for &p in PROPS {
                req.AddProperty(p)?;
            }
            req.SetTreeScope(TreeScope_Subtree)?;
            req.SetTreeFilter(&auto.ControlViewCondition()?)?;
            Ok(Uia { auto, req, elements: HashMap::new() })
        }
    }

    /// The tree of `main` with its popups (owned dialogs, open menus) appended under the root unless UIA already
    /// placed them there. Offscreen subtrees are skipped unless they hold the focus.
    pub fn snapshot(&mut self, window: u32, main: HWND, popups: &[HWND], thread_focus: HWND, include_text: bool) -> Result<Snapshot, DErr> {
        let root = unsafe { self.auto.ElementFromHandleBuildCache(main, &self.req) }
            .map_err(|e| DErr::unknown(format!("Accessibility error {} while reading window {window}.", e.code().0)))?;
        let mut map = HashMap::new();
        let mut budget = tree::NODE_BUDGET;
        let mut tree = walk(&root, true, &mut map, &mut budget).unwrap_or(Value::Null);
        for &p in popups {
            let Ok(el) = (unsafe { self.auto.ElementFromHandleBuildCache(p, &self.req) }) else { continue };
            let known = prop(&el, UIA_RuntimeIdPropertyId).and_then(|v| runtime_id(&v)).is_some_and(|id| map.contains_key(&id));
            if !known {
                if let (Some(node), Some(kids)) = (walk(&el, true, &mut map, &mut budget), tree.as_object_mut()) {
                    match kids.get_mut("children").and_then(Value::as_array_mut) {
                        Some(list) => list.push(node),
                        None => {
                            kids.insert("children".into(), Value::Array(vec![node]));
                        }
                    }
                }
            }
        }
        // The system focus is only inside this window while it is in front; in the background the window's own GUI
        // thread still remembers its focus window, which is where keys go (input::focus_of).
        let rid = |e: windows::core::Result<IUIAutomationElement>| e.ok().and_then(|e| unsafe { e.GetCurrentPropertyValue(UIA_RuntimeIdPropertyId) }.ok()).and_then(|v| runtime_id(&v));
        let focused = rid(unsafe { self.auto.GetFocusedElement() })
            .filter(|id| map.contains_key(id))
            .or_else(|| rid(unsafe { self.auto.ElementFromHandle(thread_focus) }).filter(|id| map.contains_key(id)));
        if let Some(id) = &focused {
            mark_focused(&mut tree, id);
        }
        let (mut selected_text, mut document_text) = (None, None);
        if include_text {
            let text_el = focused.as_ref().and_then(|id| map.get(id)).cloned();
            if let Some(tp) = text_el.and_then(|e| unsafe { e.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId) }.ok()) {
                unsafe {
                    selected_text = tp.GetSelection().ok().and_then(|a| a.GetElement(0).ok()).and_then(|r| r.GetText(tree::DOCUMENT_CHARS).ok()).map(|b| b.to_string()).filter(|s| !s.is_empty());
                    document_text = tp.DocumentRange().ok().and_then(|r| r.GetText(tree::DOCUMENT_CHARS).ok()).map(|b| b.to_string()).filter(|s| !s.is_empty());
                }
            }
        }
        self.elements.insert(window, map);
        Ok(Snapshot { tree, focused, selected_text, document_text })
    }

    pub fn element(&self, window: u32, id: &str) -> Result<&IUIAutomationElement, DErr> {
        self.elements.get(&window).and_then(|m| m.get(id)).ok_or_else(|| DErr::invalid(format!("Element {id} no longer exists; call get_window_state again.")))
    }

    /// Center of the element's bounding rectangle, in screen pixels.
    pub fn center(&self, window: u32, id: &str) -> Result<(i32, i32), DErr> {
        let r = unsafe { self.element(window, id)?.CurrentBoundingRectangle() }.map_err(gone(id))?;
        if r.right <= r.left || r.bottom <= r.top {
            return Err(DErr::invalid(format!("Element {id} has no on-screen area; scroll it into view first.")));
        }
        Ok(((r.left + r.right) / 2, (r.top + r.bottom) / 2))
    }

    /// What a plain left click means for an element, without the pointer: Invoke, Toggle, Select, Expand/Collapse,
    /// then the MSAA default action. `false` = none applies (the caller clicks the center instead).
    pub fn default_action(&self, window: u32, id: &str) -> Result<bool, DErr> {
        let e = self.element(window, id)?;
        unsafe {
            if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationInvokePattern>(UIA_InvokePatternId) {
                return p.Invoke().map(|_| true).map_err(gone(id));
            }
            if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationTogglePattern>(UIA_TogglePatternId) {
                return p.Toggle().map(|_| true).map_err(gone(id));
            }
            if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationSelectionItemPattern>(UIA_SelectionItemPatternId) {
                return p.Select().map(|_| true).map_err(gone(id));
            }
            if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId) {
                let r = if p.CurrentExpandCollapseState() == Ok(ExpandCollapseState_Collapsed) { p.Expand() } else { p.Collapse() };
                return r.map(|_| true).map_err(gone(id));
            }
            if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationLegacyIAccessiblePattern>(UIA_LegacyIAccessiblePatternId) {
                if p.CurrentDefaultAction().map(|a| !a.is_empty()).unwrap_or(false) {
                    return p.DoDefaultAction().map(|_| true).map_err(gone(id));
                }
            }
        }
        Ok(false)
    }

    pub fn set_value(&self, window: u32, id: &str, value: &str) -> Result<(), DErr> {
        let e = self.element(window, id)?;
        let not_settable = || DErr::invalid("Cannot set a value for an element that is not settable");
        unsafe {
            let p = e.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).map_err(|_| not_settable())?;
            if p.CurrentIsReadOnly().map(|b| b.as_bool()).unwrap_or(true) {
                return Err(not_settable());
            }
            p.SetValue(&BSTR::from(value)).map_err(gone(id))
        }
    }

    pub fn focus(&self, window: u32, id: &str) -> Result<(), DErr> {
        unsafe { self.element(window, id)?.SetFocus() }.map_err(gone(id))
    }

    /// The action names `tree::Fields::actions` lists.
    pub fn secondary(&self, window: u32, id: &str, action: &str) -> Result<(), DErr> {
        let e = self.element(window, id)?;
        let invalid = || DErr::invalid(format!("{action} is not a valid secondary action for {id}"));
        unsafe {
            let r = match action {
                "Invoke" => e.GetCurrentPatternAs::<IUIAutomationInvokePattern>(UIA_InvokePatternId).map_err(|_| invalid())?.Invoke(),
                "Toggle" => e.GetCurrentPatternAs::<IUIAutomationTogglePattern>(UIA_TogglePatternId).map_err(|_| invalid())?.Toggle(),
                "Expand" => e.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId).map_err(|_| invalid())?.Expand(),
                "Collapse" => e.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId).map_err(|_| invalid())?.Collapse(),
                "Select" => e.GetCurrentPatternAs::<IUIAutomationSelectionItemPattern>(UIA_SelectionItemPatternId).map_err(|_| invalid())?.Select(),
                "ScrollIntoView" => e.GetCurrentPatternAs::<IUIAutomationScrollItemPattern>(UIA_ScrollItemPatternId).map_err(|_| invalid())?.ScrollIntoView(),
                _ => return Err(invalid()),
            };
            r.map_err(gone(id))
        }
    }
}

fn gone(id: &str) -> impl Fn(windows::core::Error) -> DErr + '_ {
    move |e| DErr::invalid(format!("Element {id} no longer exists; call get_window_state again. ({})", e.message()))
}

fn mark_focused(n: &mut Value, id: &str) -> bool {
    if n.get("id").and_then(Value::as_str) == Some(id) {
        n["focused"] = Value::Bool(true);
        return true;
    }
    n.get_mut("children").and_then(Value::as_array_mut).is_some_and(|c| c.iter_mut().any(|c| mark_focused(c, id)))
}

/// Cached subtree → JSON, recording every element under its native id. Offscreen subtrees are dropped unless they
/// contain the focus; the root is always kept.
fn walk(e: &IUIAutomationElement, root: bool, map: &mut HashMap<String, IUIAutomationElement>, budget: &mut usize) -> Option<Value> {
    if *budget == 0 {
        return None;
    }
    let f = fields(e)?;
    *budget -= 1;
    let mut children = Vec::new();
    if let Ok(arr) = unsafe { e.GetCachedChildren() } {
        for i in 0..unsafe { arr.Length() }.unwrap_or(0) {
            if let Ok(c) = unsafe { arr.GetElement(i) } {
                if let Some(node) = walk(&c, false, map, budget) {
                    children.push(node);
                }
            }
        }
    }
    if !root && f.offscreen && !f.focused && children.is_empty() {
        return None;
    }
    map.insert(f.id.clone(), e.clone());
    Some(f.to_json(children))
}
