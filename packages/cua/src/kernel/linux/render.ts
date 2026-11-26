// Linux accessibility text: condense the structured AT-SPI/X11 tree from `get_window_state` and render one
// line per element: "\t"*depth + "<id> <role> (<states>) <labels>". Separators and label order follow the macOS text.

export interface LinuxNode {
  id: string; role: string; name?: string; description?: string; value?: string;
  states?: string[]; actions?: string[]; children?: LinuxNode[];
}
export interface LinuxWindowState {
  window?: number;
  accessibility_source?: "at_spi" | "x11" | string;
  ax_tree?: LinuxNode | string | null;
  focused_modal?: { id: number; title?: string } | null;
}

const GENERIC = new Set(["group", "grouping", "panel", "filler", "section", "generic", "unknown", "redundant object"]);
const TEXT = new Set(["text", "static", "label"]);
const PRIMARY = new Set(["press", "click", "dodefault", "clickancestor"]);
const INTERACTIVE_STATES = ["focusable", "editable", "selectable", "checkable", "expandable", "focused", "selected"];
const LONG = 100; // labels longer than this sort last

const has = (n: LinuxNode, s: string) => n.states?.includes(s) ?? false;
const interactive = (n: LinuxNode) => (n.actions?.length ?? 0) > 0 || INTERACTIVE_STATES.some((s) => has(n, s));
const textOf = (n: LinuxNode) => n.name || n.value || "";
const isTextLeaf = (n: LinuxNode) => TEXT.has(n.role) && !n.children?.length && !interactive(n);

/** Pruning, single-child collapse, text merging. The root is never removed. */
export function condense(n: LinuxNode, root = true): LinuxNode[] {
  let kids = (n.children ?? []).flatMap((c) => condense(c, false));
  const own = [n.name, n.description, n.value].filter(Boolean).join("\n");
  if (own) kids = kids.filter((k) => !(isTextLeaf(k) && own.includes(textOf(k))));
  const merged: LinuxNode[] = [];
  for (const k of kids) {
    const last = merged[merged.length - 1];
    if (last && isTextLeaf(last) && isTextLeaf(k)) merged[merged.length - 1] = { ...last, name: `${textOf(last)} ${textOf(k)}`, value: undefined };
    else merged.push(k);
  }
  const node: LinuxNode = { ...n, children: merged };
  if (root) return [node];
  const labelled = !!(n.name || n.description || n.value);
  if (GENERIC.has(n.role) && !interactive(n) && !labelled && merged.length <= 1) return merged;
  if (TEXT.has(n.role) && !interactive(n) && !textOf(n) && !merged.length) return [];
  return [node];
}

function states(n: LinuxNode): string[] {
  const out: string[] = [];
  for (const s of ["focused", "selected", "expanded", "indeterminate"]) if (has(n, s)) out.push(s);
  if (has(n, "checkable")) out.push(has(n, "checked") ? "checked" : "unchecked");
  else if (has(n, "checked")) out.push("checked");
  if (has(n, "editable")) out.push("settable");
  if (!has(n, "enabled")) out.push("disabled");
  return out;
}

const escape = (s: string) => s.replace(/\r/g, "\\r").replace(/\n/g, "\\n").replace(/\t/g, "\\t");

function labels(n: LinuxNode): string[] {
  const out: string[] = [];
  if (n.name) out.push(n.name);
  if (n.description && n.description !== n.name) out.push(`Description: ${n.description}`);
  if (n.value && n.value !== n.name && n.value !== n.description) out.push(`Value: ${n.value}`);
  const actions = [...(n.actions ?? [])];
  if (actions.length && PRIMARY.has(actions[0]!.toLowerCase())) actions.shift();
  if (actions.length === 1 && actions[0]!.toLowerCase() === "showcontextmenu") actions.pop();
  if (actions.length) out.push(`Secondary Actions: ${actions.join(", ")}`);
  const late = (l: string) => l.length > LONG || /[\r\n]/.test(l);
  return [...out.filter((l) => !late(l)), ...out.filter(late)].map(escape);
}

function role(r: string): string {
  if (GENERIC.has(r)) return "container";
  if (TEXT.has(r)) return "text";
  return r === "menu item" ? "" : r;
}

export function renderLines(n: LinuxNode, depth = 0, out: string[] = []): string[] {
  const st = states(n);
  const head = [n.id, role(n.role), st.length ? `(${st.join(", ")})` : ""].filter(Boolean).join(" ");
  const ls = labels(n);
  out.push("\t".repeat(depth) + head + (ls.length ? ` ${ls.join(", ")}` : ""));
  for (const c of n.children ?? []) renderLines(c, depth + 1, out);
  return out;
}

/** `ax_tree.to_string()`: the condensed tree, preceded by the focused-modal line when a modal was not followed. */
export function renderLinuxTree(tree: LinuxNode, focusedModal?: { id: number; title?: string } | null): string {
  const lines = condense(tree).flatMap((n) => renderLines(n));
  if (focusedModal) lines.unshift(`Focused modal window ${focusedModal.id}: ${focusedModal.title ?? ""}`);
  return lines.join("\n");
}

/** What `getAXState()` shows on Linux. */
export function linuxStateText(r: LinuxWindowState): string {
  const t = r.ax_tree;
  const body = typeof t === "string" ? t : t ? renderLinuxTree(t, r.focused_modal) : "";
  return `Accessibility source: ${r.accessibility_source ?? "at_spi"}\n${body}`;
}
