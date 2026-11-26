// Envelope → transformed AX tree for the renderer.

import { shortenURL } from "./url.js";

type Fail = (status: 2, message: string) => Error;

export interface Label {
  text: string; // "Prefix: value" (or bare for the title)
  bare: string; // what is printed when it is the only label
}

export interface AXNode {
  identity: string;
  roleKey: string;
  roleDesc: string;
  baseDesc: string; // role description before aria-roledescription
  title?: string;
  description?: string;
  value?: string | number | boolean;
  help?: string;
  details?: string;
  placeholder?: string;
  identifier?: string;
  url?: string;
  selected?: boolean;
  valueType?: "boolean" | "integer" | "float"; // AX value type, fixed at conversion
  tag?: string;
  checkable: boolean; // has a checked/pressed state
  boolValue: boolean; // the wire value was a JSON boolean (printed as text; never starts a text run)
  named: boolean; // the wire node had a (possibly empty) name
  onOff: boolean; // checked/pressed is true/false (a boolean-like value, unlike "mixed")
  disabled: boolean;
  showDisabled: boolean;
  expanded?: boolean;
  settable: boolean;
  focusable: boolean;
  focused: boolean;
  children: AXNode[];
  capTotal?: number;
  labels(): Label[];
}

// Role key: role string lower-cased with everything but letters removed ("Heading1" → "heading").
const roleKeyOf = (s: string) => s.toLowerCase().replace(/[^a-z]/g, "");

const ROLE_DESC: Record<string, string> = {};
const def = (desc: string, keys: string) => keys.split(" ").forEach((k) => (ROLE_DESC[k] = desc));
def("AXWebArea", "rootwebarea webarea");
def("button", "button disclosuretriangle disclosuretrianglegrouped pdfactionablehighlight");
def("checkbox", "checkbox togglebutton");
def("text", "statictext inlinetextbox titlebar");
def("heading", "heading docsubtitle");
def("", "menuitem menuitemcheckbox menuitemradio option listboxoption menulistoption radiogroup");
def("text field", "textfield textbox");
def("search text field", "searchbox");
def("combo box", "combobox comboboxgrouping comboboxmenubutton textfieldwithcombobox");
def("pop up button", "popupbutton comboboxselect");
def("color well", "colorwell");
def("date field", "date datetime");
def("time field", "inputtime");
def("table", "table grid treegrid listgrid");
def("cell", "cell columnheader rowheader gridcell");
def("row", "row treeitem");
def("column", "column");
def("tab", "tab");
def("tab group", "tablist");
def("outline", "tree");
def("slider", "slider");
def("stepper", "spinbutton");
def("switch", "switch");
def("level indicator", "meter");
def("progress indicator", "progressindicator progressbar");
def("splitter", "splitter separator docpagebreak");
def("image", "image canvas svgroot graphicssymbol doccover");
def("link", "link docbacklink docbiblioref docglossref docnoteref");
def("radio button", "radio radiobutton");
def("menu bar", "menubar");
def("menu", "menulistpopup");
def("toolbar", "toolbar");
def("definition list", "descriptionlist");
def("AXListMarker", "listmarker");
def("scroll area", "scrollview");
def("scroll bar", "scrollbar");
def("content list", "list");
def("list", "listbox");

// Elements whose selection is list-like: they keep a checked value and do not absorb their descendants.
const isListItemish = (roleKey: string, roleDesc: string) => ITEM_KEYS.has(roleKey) || roleDesc === "row" || roleDesc === "table";
const ITEM_KEYS = new Set(["menuitem", "menuitemcheckbox", "menuitemradio", "option", "listboxoption", "menulistoption"]);
// Roles whose aria-roledescription is ignored (besides containers and links with a URL).
const NO_ROLEDESC = new Set(["menuitem", "menuitemcheckbox", "menuitemradio", "option", "listboxoption", "menulistoption", "treeitem", "row", "radiogroup", "menu"]);
const CELL = new Set(["cell", "columnheader", "rowheader", "gridcell"]);
const NAME_IS_VALUE = new Set(["statictext", "titlebar", "option", "listboxoption", "menulistoption", "listmarker"]);
const NAME_IS_DESCRIPTION = new Set(["generic", "genericcontainer", "group", "radiogroup", "link", "tabpanel"]);
const LEAF = new Set(["scroll bar", "slider", "stepper", "progress indicator", "splitter", "level indicator", "text"]);
const LEAF_KEYS = new Set(["linebreak"]);
const DROP_TEXT_CHILDREN = new Set(["checkbox", "radio button", "switch", "tab", "", "pop up button"]);

const NAME_SOURCES = new Set(["contents", "placeholder", "relatedElement", "attribute", "value"]);

interface Raw {
  parentIndex: number;
  nodeID: string;
  role: unknown;
  chromeRole: unknown;
  name: unknown;
  nameSource: unknown;
  description: unknown;
  value: unknown;
  properties: Record<string, { value: unknown }>;
  dom: Record<string, unknown> | null;
  backendDOMNodeID: number | null;
  targetID: string | null;
}

const isObj = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
const str = (v: unknown): string | undefined =>
  typeof v === "string" ? v : typeof v === "number" || typeof v === "boolean" ? String(v) : undefined;

function validate(env: unknown, fail: Fail): { tabId: number; title: string | null; url: string | null; nodes: Raw[] } {
  if (!isObj(env)) throw fail(2, "snapshot is not an object");
  const tab = env.tab;
  const optStr = (v: unknown) => v === undefined || v === null || typeof v === "string";
  if (!isObj(tab) || !Number.isInteger(tab.id) || !optStr(tab.title) || !optStr(tab.url)) throw fail(2, "bad tab");
  const nodes = env.nodes;
  if (!Array.isArray(nodes) || nodes.length === 0) throw fail(2, "nodes must be a non-empty array");
  for (const n of nodes) {
    if (!isObj(n)) throw fail(2, "node is not an object");
    if (!Number.isInteger(n.parentIndex)) throw fail(2, "parentIndex");
    if (typeof n.nodeID !== "string") throw fail(2, "nodeID");
    if (n.nameSource != null && !NAME_SOURCES.has(n.nameSource as string)) throw fail(2, "nameSource");
    if (!isObj(n.properties)) throw fail(2, "properties");
    for (const p of Object.values(n.properties)) {
      if (!isObj(p) || !Array.isArray(p.relatedNodes)) throw fail(2, "property");
      for (const r of p.relatedNodes) if (!isObj(r) || !Number.isInteger(r.targetIndex)) throw fail(2, "relatedNodes");
    }
    if (n.backendDOMNodeID != null && !Number.isInteger(n.backendDOMNodeID)) throw fail(2, "backendDOMNodeID");
    if (n.targetID != null && typeof n.targetID !== "string") throw fail(2, "targetID");
    if (n.dom != null) {
      const d = n.dom;
      if (!isObj(d)) throw fail(2, "dom");
      if (!["identifier", "className", "declaredRole", "tagName"].every((k) => optStr(d[k]))) throw fail(2, "dom strings");
      if (d.hasAriaDescription != null && typeof d.hasAriaDescription !== "boolean") throw fail(2, "hasAriaDescription");
      if (d.bounds != null && (!Array.isArray(d.bounds) || !d.bounds.every((x) => typeof x === "number"))) throw fail(2, "bounds");
    }
    if (n.dialogTarget != null && (!isObj(n.dialogTarget) || typeof n.dialogTarget.dialogID !== "string" || typeof n.dialogTarget.control !== "string"))
      throw fail(2, "dialogTarget");
  }
  return {
    tabId: tab.id as number,
    title: typeof tab.title === "string" ? tab.title : null,
    url: typeof tab.url === "string" ? tab.url : null,
    nodes: nodes as unknown as Raw[],
  };
}

const lenPrefixed = (s: string) => `${Buffer.byteLength(s, "utf8")}:${s}`;

function tristate(v: unknown): number | undefined {
  if (v === true || v === "true") return 1;
  if (v === false || v === "false") return 0;
  if (v === "mixed") return 2;
  return undefined;
}

function convert(raw: Raw, tab: { id: number; title: string | null; url: string | null }): AXNode {
  const props = raw.properties;
  const prop = (k: string) => props[k]?.value;
  const roleKey = roleKeyOf(typeof raw.role === "string" ? raw.role : "");
  let roleDesc = ROLE_DESC[roleKey] ?? "container";
  if (roleDesc === "button" && roleKey === "button" && prop("hasPopup") !== undefined)
    roleDesc = "pop up button";
  if ((roleDesc === "text field" || roleDesc === "search text field") && prop("multiline") === true) roleDesc = "text entry area";

  const dom = isObj(raw.dom) ? raw.dom : null;
  const identity = [String(tab.id), raw.targetID ?? "", raw.backendDOMNodeID != null ? String(raw.backendDOMNodeID) : raw.nodeID]
    .map(lenPrefixed)
    .join("|");

  let name = str(raw.name);
  let ns = raw.nameSource as string | null;
  // A web area without a usable name is titled by the tab.
  if (roleKey === "rootwebarea" && (name === undefined || ns === "placeholder") && tab.title !== null) {
    name = tab.title;
    ns = null;
  }
  let title: string | undefined, description: string | undefined;
  let value: string | number | boolean | undefined;
  if (typeof raw.value === "string" || typeof raw.value === "number") value = raw.value;
  else if (typeof raw.value === "boolean") value = String(raw.value);

  if (name !== undefined) {
    if (NAME_IS_VALUE.has(roleKey)) value ??= name;
    else if (ns === "placeholder") {
      /* the placeholder is reported separately; the name is dropped */
    } else if (CELL.has(roleKey) && ns === "contents") {
      /* cell text comes from its children */
    } else if (ns === "attribute" || NAME_IS_DESCRIPTION.has(roleKey)) description = name;
    else {
      title = name;
      // A dialog labelled by another element also carries the label as its description (shown once).
      if (ns === "relatedElement" && (roleKey === "dialog" || roleKey === "alertdialog")) description = name;
    }
  }

  // Value precedence: heading level > checked/pressed (0/1/2) > raw value. A selected/selectable
  // element that is also checked loses its value, except option-like rows; a tab's value is its selection.
  const selected = prop("selected") === true ? true : prop("selected") === false ? false : undefined;
  const checked = tristate(prop("checked")) ?? tristate(prop("pressed"));
  let valueType: "boolean" | "integer" | "float" | undefined;
  if (roleDesc === "heading" && typeof prop("level") === "number") value = prop("level") as number;
  else if (selected !== undefined && roleDesc === "tab") {
    // Tabs report their selection; an on/off checked state hides it ("mixed" does not).
    value = selected;
    valueType = "boolean";
  } else if (checked !== undefined) value = checked;

  let url: string | undefined;
  const rawURL = prop("url") ?? (roleKey === "rootwebarea" ? tab.url : undefined);
  if (typeof rawURL === "string") url = shortenURL(rawURL);
  if (roleKey === "button" && roleDesc === "button") value = undefined;

  let settable = false;
  const tag = dom?.tagName;
  if (roleDesc === "tab") settable = true;
  else if (["text field", "text entry area", "search text field", "combo box", "pop up button", "date field", "time field", "color well"].includes(roleDesc))
    settable = prop("settable") === true;
  else if (["radio button", "switch", "slider", "stepper", "checkbox"].includes(roleDesc)) settable = tag === "input";

  if (roleDesc === "switch") valueType = "boolean";
  else if (valueType === undefined && typeof value === "number") valueType = Number.isInteger(value) ? "integer" : "float";
  else if (valueType === undefined && typeof value === "boolean") valueType = "boolean";
  const rd = prop("roledescription");
  const baseDesc = roleDesc;
  const urlValueLink = roleDesc === "link" && !!url;
  if (typeof rd === "string" && rd !== "" && !NO_ROLEDESC.has(roleKey) && roleDesc !== "container" && !urlValueLink) roleDesc = rd;

  const expanded = prop("expanded") === true ? true : prop("expanded") === false ? false : undefined;
  const disabled = prop("disabled") === true;
  const node: AXNode = {
    identity,
    roleKey,
    roleDesc,
    baseDesc,
    title,
    description,
    value,
    help: dom?.hasAriaDescription === true ? undefined : str(raw.description), // aria-description text is not shown
    details: str(prop("valuetext")),
    placeholder: str(prop("placeholder")),
    identifier: dom && typeof dom.identifier === "string" ? dom.identifier : undefined,
    url: baseDesc === "image" ? undefined : url,
    selected: selected === false && ITEM_KEYS.has(roleKey) ? undefined : selected,
    valueType,
    tag: typeof tag === "string" ? tag : undefined,
    checkable: checked !== undefined,
    onOff: checked === 0 || checked === 1,
    named: name !== undefined,
    boolValue: typeof raw.value === "boolean" && value === String(raw.value),
    disabled,
    showDisabled: disabled && roleDesc !== "container" && roleDesc !== "text" && !(roleKey === "link" && !!url),
    expanded,
    settable,
    focusable: prop("focusable") === true,
    focused: prop("focused") === true,
    children: [],
    labels() {
      return labelsOf(this);
    },
  };
  return node;
}

const segmenter = new Intl.Segmenter();
/** Swift String.count: extended grapheme clusters. */
export function graphemes(s: string): number {
  if (/^[\x00-\x7f]*$/.test(s)) return s.length - (s.match(/\r\n/g)?.length ?? 0);
  let n = 0;
  for (const _ of segmenter.segment(s)) n++;
  return n;
}

function valueText(v: string | number | boolean): string {
  if (typeof v === "boolean") return v ? "1" : "0";
  return String(v);
}

function labelsOf(n: AXNode): Label[] {
  const out: Label[] = [];
  const seen: string[] = [];
  const add = (prefix: string, v: string | undefined, keepEmpty = false) => {
    if (v === undefined || (v === "" && !keepEmpty)) return;
    if (seen.includes(v)) return;
    seen.push(v);
    out.push({ text: prefix ? `${prefix}: ${v}` : v, bare: v });
  };
  add("", n.title);
  add("Description", n.description);
  if (n.roleKey !== "link" || n.value !== n.url || n.url === "") add("URL", n.url, true);
  add("Help", n.help);
  add("Value", n.value === undefined ? undefined : valueText(n.value));
  add("Details", n.details);
  add("Placeholder", n.placeholder);
  add("ID", n.identifier);
  if (n.expanded !== undefined) { const t = `Secondary Actions: ${n.expanded ? "Collapse" : "Expand"}`; out.push({ text: t, bare: t }); }
  // Labels whose value is longer than 100 characters or spans lines are moved after the others (stable).
  const long = (l: Label) => graphemes(l.bare) > 100 || /[\n\r]/.test(l.bare);
  return [...out.filter((l) => !long(l)), ...out.filter(long)];
}

const blank = (s: string | undefined) => s === undefined || s.trim() === "";
const isGroup = (n: AXNode) => n.roleDesc === "container";
const nonEmpty = (s: string | undefined) => s !== undefined && s !== "";
/** Labelled in the structural sense (whitespace counts), as opposed to `hasText` (visible text). */
const hasLabel = (n: AXNode) => nonEmpty(n.title) || nonEmpty(n.description) || (n.value !== undefined && valueText(n.value) !== "") || nonEmpty(n.placeholder);
const isEmptyRole = (n: AXNode) => n.roleDesc === "";
const hasText = (n: AXNode) =>
  !blank(n.title) || !blank(n.description) || (n.value !== undefined && !blank(valueText(n.value))) || !blank(n.placeholder);

/** An unlabeled, unfocused, unselected container: structure only. */
const isPlainGroup = (n: AXNode) => isGroup(n) && !hasLabel(n) && !nonEmpty(n.help) && !nonEmpty(n.details) && !nonEmpty(n.identifier) && n.url === undefined && !n.focused && n.selected === undefined && n.expanded === undefined;
const isRunText = (n: AXNode) => n.baseDesc === "text" && n.children.length === 0 && n.value !== undefined && !n.onOff;

function interesting(n: AXNode): boolean {
  if (n.roleKey === "tab") return true;
  if (hasText(n)) return true;
  if (n.selected !== undefined && !ITEM_KEYS.has(n.roleKey)) return true;
  if (n.settable) return true;
  // Expandable or focusable label-less containers keep their parent alive but are removed later (ghosts).
  if (n.expanded !== undefined) return true;
  if (n.focusable) return true;
  if (n.focused && (n.focusable || n.roleDesc === "text field" || n.roleDesc === "search text field")) return true;
  return false;
}

export interface BuiltTree {
  tabId: number;
  root: AXNode | undefined;
  focused: AXNode | undefined;
}

export function buildTree(envelope: unknown, fail: Fail): BuiltTree {
  const env = validate(envelope, fail);
  const tab = { id: env.tabId, title: env.title, url: env.url };
  const nodes = env.nodes.map((r) => convert(r, tab));
  const rawKids: AXNode[][] = nodes.map(() => []);
  env.nodes.forEach((r, i) => {
    if (i > 0 && r.parentIndex >= 0 && r.parentIndex < i) rawKids[r.parentIndex]!.push(nodes[i]!);
  });
  let root = nodes[0]!;

  // A menu is only a "menu" when it contains menu items; otherwise it is a plain container.
  const hasMenuItem = (i: number): boolean => rawKids[i]!.some((k) => k.roleKey.startsWith("menuitem") || hasMenuItem(nodes.indexOf(k)));
  nodes.forEach((n, i) => {
    if (n.roleKey === "menu" && n.roleDesc === "container" && hasMenuItem(i)) n.roleDesc = "menu";
  });

  // 1. Children that a control presents itself are dropped (they never become focusable either).
  const alive = new Set<AXNode>();
  const attach = (n: AXNode, idx: number) => {
    alive.add(n);
    let kids = rawKids[idx]!;
    const allText = kids.length > 0 && kids.every((k) => k.baseDesc === "text" || k.roleKey === "linebreak");
    if (LEAF.has(n.baseDesc) || LEAF_KEYS.has(n.roleKey)) kids = [];
    else if ((n.roleKey === "textbox" || n.roleKey === "searchbox" || n.roleKey === "textfield") && (n.tag === "input" || n.tag === "textarea")) kids = [];
    else if (DROP_TEXT_CHILDREN.has(n.baseDesc) && n.roleKey !== "radiogroup" && allText && kids.length <= 2) kids = [];
    else if (n.roleKey === "button" && kids.length === 1 && kids[0]!.baseDesc === "text") kids = [];
    else if (n.baseDesc === "AXListMarker" && kids.length === 1 && kids[0]!.roleKey === "statictext" && valueText(kids[0]!.value ?? "") === valueText(n.value ?? "")) kids = [];
    if (n.roleDesc === "image" && rawKids[idx]!.length > 0 && n.roleKey === "image") n.roleDesc = "container";
    if (kids.length > 500) {
      n.capTotal = kids.length;
      kids = kids.slice(0, 500);
    }
    n.children = kids;
    for (const k of kids) attach(k, nodes.indexOf(k));
  };
  attach(root, 0);

  let focused: AXNode | undefined;
  for (const n of nodes) if (alive.has(n) && n.focused) focused = n;

  // 1b. flattenIntoSelectableAncestor: an element with a selection state (not rows, tables, menu items or
  //     options) absorbs its descendants' title/description/value, joined by newlines; a settable or
  //     selectable descendant cancels it. Elsewhere (1c), when all children are childless text/container leaves,
  //     those whose value is already part of the parent's value add nothing.
  const join = (a: string | undefined, b: string | undefined) => (blank(b) ? a : a ? a + "\n" + b!.trim() : b!.trim());
  const absorb = (n: AXNode) => {
    const hasSelectable = (m: AXNode): boolean => m.children.some((c) => (c.selected !== undefined && !isEmptyRole(c)) || c.settable || hasSelectable(c));
    if (n.selected !== undefined && !n.focused && !isListItemish(n.roleKey, n.roleDesc) && !hasSelectable(n)) {
      // The selection state makes an on/off checked value redundant ("mixed" survives).
      if (n.onOff && (n.value === 0 || n.value === 1 || typeof n.value === "boolean")) n.value = undefined;
      // The element's own text is rebuilt from scratch, so its blank parts disappear.
      n.title = join(undefined, n.title);
      n.description = join(undefined, n.description);
      if (typeof n.value === "string") n.value = n.value.trim();
      const kept: AXNode[] = [];
      // copyOnly: inside a kept toggle the text is still copied but nothing is removed.
      const visit = (c: AXNode, copyOnly = false) => {
        n.title = join(n.title, c.title);
        n.description = join(n.description, c.description);
        // On/off toggles stay (their title is still copied); everything else is absorbed, value included.
        const toggle = c.onOff && (c.value === 0 || c.value === 1); // (also inside a kept toggle: then it appears twice)
        if (toggle) kept.push(c);
        else if (c.value !== undefined) n.value = join(n.value === undefined ? undefined : valueText(n.value), valueText(c.value));
        c.children.forEach((k) => visit(k, copyOnly || toggle));
      };
      n.children.forEach((c) => visit(c));
      n.children = kept;
    } else if (n.value !== undefined && !n.onOff && valueText(n.value) !== "" && n.children.every((c) => !c.children.length && !c.focusable && (c.selected === undefined || isGroup(c)) && (isGroup(c) || c.baseDesc === "text")))
      n.children = n.children.filter(
        (c) =>
          !((isGroup(c) || c.baseDesc === "text") && !c.focusable && (c.selected === undefined || isGroup(c)) && (c.expanded === undefined || isGroup(c)) && !c.children.length && c.value !== undefined &&
            valueText(c.value) !== "" && valueText(n.value!).includes(valueText(c.value))),
      );
    n.children.forEach(absorb);
  };
  absorb(root);

  // 2. adjacent static texts (with a value) merge into the first; non-blank values are joined by one space.
  //    Pass A runs on the raw children everywhere; pass B runs after pruning, only inside unlabeled containers,
  //    where a blank line break still separates runs.
  const mergeRuns = (kids: AXNode[], skip?: Set<AXNode>): AXNode[] => {
    const out: AXNode[] = [];
    for (const c of kids) {
      const last = out[out.length - 1];
      if (last && isRunText(last) && isRunText(c) && !skip?.has(last) && !skip?.has(c)) {
        const merged = Object.create(last) as AXNode;
        const vals = [last.value, c.value].map((v) => valueText(v!)).filter((v) => v.trim() !== "");
        Object.assign(merged, last, { value: vals.join(" "), focusable: last.focusable || c.focusable, roleDesc: last.baseDesc });
        mergedTexts.add(merged);
        out[out.length - 1] = merged;
        continue;
      }
      out.push(c);
    }
    return out;
  };
  const rawCount = new Map<AXNode, number>();
  const mergedTexts = new Set<AXNode>();
  const passA = (n: AXNode) => {
    rawCount.set(n, n.children.length);
    n.children.forEach(passA);
    if (!n.focusable && (n.selected === undefined || ITEM_KEYS.has(n.roleKey))) n.children = mergeRuns(n.children);
  };
  passA(root);

  // 3. prune subtrees without anything worth showing. A label-less image is "weak": it stays when its parent
  //    stays for another reason but does not keep the parent alive.
  const barriers = new Set<AXNode>();
  const weakTexts = new Set<AXNode>();
  const prune = (n: AXNode): "strong" | "weak" | "drop" => {
    const kids = n.children.map((c) => [c, prune(c)] as const);
    n.children = kids.filter(([, k]) => k !== "drop").map(([c]) => c);
    const strongKid = kids.some(([, k]) => k === "strong");
    // When every child is a childless text/container leaf, leaves that only repeat the parent's description go.
    if (n.description !== undefined && n.children.every((c) => !c.children.length && (isGroup(c) || c.baseDesc === "text")))
      n.children = n.children.filter(
        (c) => !(isGroup(c) && !c.focusable && c.description === n.description && blank(c.title) && c.value === undefined && blank(c.placeholder)),
      );
    if ((strongKid && n.children.length > 0) || interesting(n)) return "strong";
    n.children = [];
    if (n.baseDesc === "image") return "weak";
    // A blank text still takes part in pass-B run merging, then goes if it stayed blank.
    if (n.baseDesc === "text" && n.value !== undefined) {
      weakTexts.add(n);
      return "weak";
    }
    // A pruned control or line break still separates text runs for pass B, then disappears.
    if (n.roleKey === "linebreak" || (!isGroup(n) && n.roleDesc !== "text")) {
      barriers.add(n);
      return "weak";
    }
    return "drop";
  };
  const rootState = prune(root);
  const rootKept = rootState === "strong" || (rootState === "weak" && root.baseDesc === "image");

  // 4. mergeSingleItemGroups: an unlabeled container that had exactly one child before text merging and
  //    pruning is replaced by that child.
  const replacements = new Set<AXNode>();
  const helpReplaced = new Set<AXNode>();
  const mergeSingle = (n: AXNode): AXNode => {
    n.children = n.children.map(mergeSingle);
    if (isGroup(n) && !hasLabel(n) && !n.focused && n.selected === undefined && n.children.length === 1 && rawCount.get(n) === 1) {
      replacements.add(n.children[0]!);
      // The wrapper's other labels stay attached to the child, which then no longer merges into text runs.
      if (nonEmpty(n.help) || n.url !== undefined || nonEmpty(n.details) || nonEmpty(n.identifier)) helpReplaced.add(n.children[0]!);
      return n.children[0]!;
    }
    return n;
  };
  root = mergeSingle(root);


  // The focus trailer shows the focused element as it was before links take their URL as value.
  if (focused) focused = { ...focused };

  // Links with a non-empty URL show it as their value and present their content themselves (the children
  // are dropped only now, after pruning, so they still counted).
  const urlOnly = new Set<AXNode>(); // links whose only value is their URL
  const applyLinks = (n: AXNode) => {
    if (n.baseDesc === "link" && n.url) {
      if (n.value === undefined) urlOnly.add(n);
      n.value = n.url;
    }
    if (n.roleKey === "link" && n.url) n.children = [];
    n.children.forEach(applyLinks);
  };
  applyLinks(root);

  // 5. flatten redundant hierarchy: label-less empty-role nodes are spliced; an unlabeled container whose only
  //    child is an unlabeled container absorbs it.
  const flatten = (n: AXNode): AXNode[] => {
    const kids: AXNode[] = [];
    for (const c of n.children) kids.push(...flatten(c));
    n.children = kids;
    if (n !== root && isEmptyRole(n) && n.labels().length === 0 && n.selected === undefined && !n.showDisabled) {
      if (focused?.identity === n.identity) focused = undefined;
      return kids;
    }
    return [n];
  };
  flatten(root);

  // A plain group inside a plain group is spliced into it (one level, top-down), unless it got there by
  // replacing its own parent in step 4.
  const splice = (n: AXNode) => {
    if (isPlainGroup(n)) n.children = n.children.flatMap((k) => (isPlainGroup(k) && !replacements.has(k) ? k.children : [k]));
    // Likewise an untitled document inside an untitled document (their URLs do not count).
    const untitledWeb = (m: AXNode) => m.baseDesc === "AXWebArea" && !hasLabel(m) && m.selected === undefined && !m.focused;
    if (untitledWeb(n)) n.children = n.children.flatMap((k) => (untitledWeb(k) ? k.children : [k]));
    n.children.forEach(splice);
  };
  splice(root);

  const passB = (n: AXNode) => {
    n.children.forEach(passB);
    if (isGroup(n) && !hasText(n) && !n.help && !n.focused && !n.focusable) n.children = mergeRuns(n.children, helpReplaced);
    // Barriers go, and so do ghosts: merged runs that ended up blank and childless containers without any
    // label or selection (both still kept their parent alive).
    n.children = n.children.filter(
      (c) =>
        !barriers.has(c) &&
        !((mergedTexts.has(c) || weakTexts.has(c)) && !hasText(c) && !c.children.length) &&
        !(isGroup(c) && !c.children.length && !hasLabel(c) && c.selected === undefined && !c.focused) &&
        // pruneEmptyDisabledElements (after pruning, so they still kept their parent alive)
        !(c.disabled && c.baseDesc !== "image" && !hasText(urlOnly.has(c) ? { ...c, value: undefined } : c) && !rawCount.get(c)),
    );
  };
  passB(root);

  const rootGhost = isGroup(root) && !root.children.length && !hasLabel(root) && root.selected === undefined && !root.focused;
  return { tabId: env.tabId, root: rootKept && !rootGhost ? root : undefined, focused };
}
