// Windows accessibility text. The driver sends one node per UI Automation element with a fixed field
// list (native/windows/src/tree.rs); the host compacts ids and renders here into the Windows result shape
// `{tree, focused_element?, selected_text?, document_text?}`, which the kernel binding joins with blank lines.
// Line grammar and condensing follow the Linux renderer: "\t"*depth + "<id> <role> (<states>) <labels>".

export interface WinNode {
  id: string;
  control_type: string; // UIA programmatic name: "Button", "MenuItem", …
  name?: string; automation_id?: string; class_name?: string; help_text?: string; value?: string;
  rect?: number[]; enabled?: boolean; focused?: boolean; focusable?: boolean; settable?: boolean;
  toggle?: "on" | "off" | "indeterminate";
  expand?: "collapsed" | "expanded" | "partially_expanded";
  selected?: boolean;
  actions?: string[];
  children?: WinNode[];
}

/** `DesktopWindows.get_window_state` as the driver returns it (ids already compacted by the host). */
export interface WinRawState {
  window?: number; app?: string; title?: string;
  tree?: WinNode | null; focused_id?: string; selected_text?: string; document_text?: string;
  screenshots?: unknown[];
}

const GENERIC = new Set(["Pane", "Custom"]);
const LONG = 100; // labels longer than this sort last (same as Linux)

const interactive = (n: WinNode) => (n.actions?.length ?? 0) > 0 || !!n.settable || !!n.focusable
  || n.toggle !== undefined || n.expand !== undefined || n.selected !== undefined;
const textOf = (n: WinNode) => n.name || n.value || "";
const isTextLeaf = (n: WinNode) => n.control_type === "Text" && !n.children?.length && !interactive(n);

/** Drop text already said by the parent, merge neighbouring text, collapse unlabelled single-child panes. */
export function condense(n: WinNode, root = true): WinNode[] {
  let kids = (n.children ?? []).flatMap((c) => condense(c, false));
  const own = [n.name, n.help_text, n.value].filter(Boolean).join("\n");
  if (own) kids = kids.filter((k) => !(isTextLeaf(k) && own.includes(textOf(k))));
  const merged: WinNode[] = [];
  for (const k of kids) {
    const last = merged[merged.length - 1];
    if (last && isTextLeaf(last) && isTextLeaf(k)) merged[merged.length - 1] = { ...last, name: `${textOf(last)} ${textOf(k)}`, value: undefined };
    else merged.push(k);
  }
  const node: WinNode = { ...n, children: merged };
  if (root) return [node];
  const labelled = !!(n.name || n.help_text || n.value);
  if ((GENERIC.has(n.control_type) || n.control_type === "Group") && !interactive(n) && !labelled && merged.length <= 1) return merged;
  if (n.control_type === "Text" && !interactive(n) && !textOf(n) && !merged.length) return [];
  return [node];
}

export function role(controlType: string): string {
  if (GENERIC.has(controlType)) return "container";
  return controlType.replace(/([a-z])([A-Z])/g, "$1 $2").toLowerCase(); // MenuItem → menu item
}

function states(n: WinNode): string[] {
  const out: string[] = [];
  if (n.focused) out.push("focused");
  if (n.selected) out.push("selected");
  if (n.expand === "expanded" || n.expand === "partially_expanded") out.push("expanded");
  if (n.expand === "collapsed") out.push("collapsed");
  if (n.toggle) out.push(n.toggle === "on" ? "checked" : n.toggle === "off" ? "unchecked" : "indeterminate");
  if (n.settable) out.push("settable");
  if (n.enabled === false) out.push("disabled");
  return out;
}

const escape = (s: string) => s.replace(/\r/g, "\\r").replace(/\n/g, "\\n").replace(/\t/g, "\\t");

function labels(n: WinNode): string[] {
  const out: string[] = [];
  if (n.name?.trim()) out.push(n.name.trim()); // status bar panes pad their text with spaces
  if (n.help_text && n.help_text !== n.name) out.push(`Description: ${n.help_text}`);
  if (n.value && n.value !== n.name && n.value !== n.help_text) out.push(`Value: ${n.value}`);
  const actions = [...(n.actions ?? [])];
  if (actions[0] === "Invoke") actions.shift(); // what a plain click does
  if (actions.length) out.push(`Secondary Actions: ${actions.join(", ")}`);
  const late = (l: string) => l.length > LONG || /[\r\n]/.test(l);
  return [...out.filter((l) => !late(l)), ...out.filter(late)].map(escape);
}

const head = (n: WinNode) => {
  const st = states(n);
  return [n.id, role(n.control_type), st.length ? `(${st.join(", ")})` : ""].filter(Boolean).join(" ");
};

export function renderLines(n: WinNode, depth = 0, out: string[] = []): string[] {
  const ls = labels(n);
  out.push("\t".repeat(depth) + head(n) + (ls.length ? ` ${ls.join(", ")}` : ""));
  for (const c of n.children ?? []) renderLines(c, depth + 1, out);
  return out;
}

export function renderWindowsTree(tree: WinNode): string {
  return condense(tree).flatMap((n) => renderLines(n)).join("\n");
}

export function findNode(n: WinNode, id: string): WinNode | undefined {
  if (n.id === id) return n;
  for (const c of n.children ?? []) {
    const hit = findNode(c, id);
    if (hit) return hit;
  }
  return undefined;
}

/** Driver result → the Windows result shape. `document_text` is dropped when the focused element already shows it. */
export function windowsResult(r: WinRawState): Record<string, unknown> {
  const { tree, focused_id, selected_text, document_text, ...rest } = r;
  const out: Record<string, unknown> = { ...rest, tree: tree ? renderWindowsTree(tree) : null };
  const focused = tree && focused_id !== undefined ? findNode(tree, focused_id) : undefined;
  if (focused) out.focused_element = [head({ ...focused, focused: false }), focused.name].filter(Boolean).join(" ");
  if (selected_text) out.selected_text = selected_text;
  if (document_text && document_text !== focused?.value) out.document_text = document_text;
  return out;
}
