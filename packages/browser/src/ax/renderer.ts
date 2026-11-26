// Browser accessibility renderer: envelope → macOS-style AX text with stable IDs, byte-budgeted diffs and a
// focus trailer.

import { buildTree, type AXNode } from "./tree.js";

export class AXRenderError extends Error {
  constructor(readonly status: 1 | 2 | 5, message: string) {
    super(message);
    this.name = "AXRenderError";
  }
}

export interface Revision {
  readonly tabId: number;
  /** What the model sees: the full tree, a diff, or the no-change sentinel (each possibly with the focus trailer). */
  readonly text: string;
  /** The full render of this revision, even when `text` is a diff. */
  readonly fullText: string;
  identity(index: number): string | undefined;
  isValueSettable(index: number): boolean | undefined;
  indexOf(identity: string): number | undefined;
  /** The element's rendered line without indentation, e.g. `7 combo box (collapsed) Country, Secondary Actions: Expand`. */
  line(index: number): string | undefined;
}

export interface RevisionOptions {
  full?: boolean;
  minSavedBytes?: number;
  minSavedRatio?: number;
}

const DIFF_HEADER =
  "The following is a diff from the previous accessibility tree with ~ and + representing changed and added elements, respectively. Removed elements are summarized by ID range.";
const NO_CHANGE = "There has been no change in the accessibility tree.";
const FOCUS = "The focused UI element is ";

function envNumber(name: string, fallback: number): number {
  const raw = process.env[name];
  if (raw === undefined || raw.trim() === "") return fallback;
  const n = Number(raw);
  return Number.isFinite(n) ? n : fallback;
}

/** Diff thresholds: env TCU_AX_DIFF_MIN_SAVED_BYTES / TCU_AX_DIFF_MIN_SAVED_RATIO, else 1000 bytes and 30 %. */
export function diffThresholds(): { minSavedBytes: number; minSavedRatio: number } {
  return {
    minSavedBytes: envNumber("TCU_AX_DIFF_MIN_SAVED_BYTES", 1000),
    minSavedRatio: envNumber("TCU_AX_DIFF_MIN_SAVED_RATIO", 0.3),
  };
}

interface Entry {
  node: AXNode;
  depth: number;
  kids: Entry[];
  parent?: Entry;
  matched: boolean; // kept its ID from the previous revision
  id: number;
  line: string; // without indentation
}

class RevisionImpl implements Revision {
  constructor(
    readonly tabId: number,
    readonly text: string,
    readonly fullText: string,
    readonly entries: Entry[],
    private readonly byId: Map<number, Entry>,
  ) {}
  identity(index: number) {
    return this.byId.get(index)?.node.identity;
  }
  isValueSettable(index: number) {
    const e = this.byId.get(index);
    return e === undefined ? undefined : e.node.settable;
  }
  indexOf(identity: string) {
    for (const e of this.byId.values()) if (e.node.identity === identity) return e.id;
    return undefined;
  }
  line(index: number) {
    return this.byId.get(index)?.line;
  }
}

/** Myers shortest edit script; returns, for each index of `b`, the matched index in `a` (or -1). */
function lcsMatch(a: string[], b: string[]): number[] {
  const n = a.length, m = b.length, max = n + m;
  const match = new Array<number>(m).fill(-1);
  if (max === 0) return match;
  const v = new Map<number, number>([[1, 0]]);
  const trace: Map<number, number>[] = [];
  outer: for (let d = 0; d <= max; d++) {
    trace.push(new Map(v));
    for (let k = -d; k <= d; k += 2) {
      let x: number;
      if (k === -d || (k !== d && (v.get(k - 1) ?? -1) < (v.get(k + 1) ?? -1))) x = v.get(k + 1)!;
      else x = (v.get(k - 1) ?? 0) + 1;
      let y = x - k;
      while (x < n && y < m && a[x] === b[y]) { x++; y++; }
      v.set(k, x);
      if (x >= n && y >= m) break outer;
    }
  }
  // backtrack
  let x = n, y = m;
  for (let d = trace.length - 1; d >= 0 && (x > 0 || y > 0); d--) {
    const vd = trace[d]!;
    const k = x - y;
    let prevK: number;
    if (k === -d || (k !== d && (vd.get(k - 1) ?? -1) < (vd.get(k + 1) ?? -1))) prevK = k + 1;
    else prevK = k - 1;
    const prevX = vd.get(prevK) ?? 0;
    const prevY = prevX - prevK;
    while (x > prevX && y > prevY) { x--; y--; match[y] = x; }
    if (d > 0) { x = prevX; y = prevY; }
  }
  return match;
}

function ranges(ids: number[]): string {
  const out: string[] = [];
  for (let i = 0; i < ids.length; ) {
    let j = i;
    while (j + 1 < ids.length && ids[j + 1] === ids[j]! + 1) j++;
    out.push(i === j ? `${ids[i]}` : `${ids[i]}-${ids[j]}`);
    i = j + 1;
  }
  return out.join(", ");
}

/** New IDs in document order; an element repeated later in the document reuses the ID it already got. */
function allocate(entries: Entry[], first: number) {
  const fresh = new Map<string, number>(); // identities seen so far in document order
  let next = first;
  for (const e of entries) {
    if (e.matched) {
      fresh.set(e.node.identity, e.id);
      continue;
    }
    const seen = fresh.get(e.node.identity);
    e.id = seen ?? next++;
    if (seen === undefined) fresh.set(e.node.identity, e.id);
  }
}

const bytes = (s: string) => Buffer.byteLength(s, "utf8");

export function createRevision(prev: Revision | null, envelope: unknown, opts: RevisionOptions = {}): Revision {
  const { root, focused, tabId } = buildTree(envelope, (status, msg) => new AXRenderError(status, msg));
  if (prev !== null && prev.tabId !== tabId) throw new AXRenderError(5, "previous revision belongs to another tab");
  const prevImpl = prev as RevisionImpl | null;

  // Pre-order entries mirroring the rendered tree.
  const entries: Entry[] = [];
  const walk = (node: AXNode, depth: number): Entry => {
    const e: Entry = { node, depth, kids: [], matched: false, id: -1, line: "" };
    entries.push(e);
    e.kids = node.children.map((c) => walk(c, depth + 1));
    for (const k of e.kids) k.parent = e;
    return e;
  };
  const rootEntry = root ? walk(root, 0) : undefined;

  // IDs: an element keeps its ID when its parent kept one and it survives the shortest edit script between the
  // old and new child lists (by identity); the roots must match. Everything else gets max(kept ID) + 1 in
  // document order. Without a previous revision numbering starts at 0.
  if (prevImpl) {
    const match = (a: Entry, b: Entry) => {
      b.id = a.id;
      b.matched = true;
      const m = lcsMatch(a.kids.map((k) => k.node.identity), b.kids.map((k) => k.node.identity));
      b.kids.forEach((k, i) => { if (m[i]! >= 0) match(a.kids[m[i]!]!, k); });
    };
    const oldRoot = prevImpl.entries[0];
    if (rootEntry && oldRoot && oldRoot.node.identity === rootEntry.node.identity) match(oldRoot, rootEntry);
    let next = 0;
    for (const e of entries) if (e.matched) next = Math.max(next, e.id);
    allocate(entries, next + 1);
  } else entries.forEach((e, i) => (e.id = i)); // a first revision numbers positions, duplicates included


  const byId = new Map<number, Entry>();
  for (const e of entries) {
    e.line = renderLine(e.id, e.node);
    byId.set(e.id, e);
  }
  // An element rendered twice (a toggle copied into a selectable ancestor) answers only under its last ID.
  const lastIdOf = new Map<string, number>();
  for (const e of entries) {
    const prevId = lastIdOf.get(e.node.identity);
    if (prevId !== undefined && prevId !== e.id) byId.delete(prevId);
    lastIdOf.set(e.node.identity, e.id);
  }

  // Focus trailer: the focused element's own line; an element that is not rendered gets the next free ID.
  let trailer = "";
  if (focused) {
    // The focused element's own line (before any text merging), under the ID of the rendered element with the
    // same identity; an element that is not rendered gets the next free ID.
    let fe = entries.find((e) => e.node.identity === focused.identity);
    if (fe && fe.node !== focused) fe = { ...fe, line: renderLine(fe.id, focused) };
    if (!fe) {
      const id = Math.max(0, ...entries.map((e) => e.id)) + 1;
      fe = { node: focused, depth: 0, kids: [], matched: false, id, line: renderLine(id, focused) };
      byId.set(id, fe);
    }
    trailer = FOCUS + fe.line;
  }

  const tree = entries.map((e) => "\t".repeat(e.depth) + e.line).join("\n") + "\n";
  const fullText = tree + (trailer ? "\n" + trailer : "");
  let text = fullText;

  if (prevImpl && !opts.full) {
    const prevById = new Map(prevImpl.entries.map((e) => [e.id, e] as const));
    // The diff is by ID number: a new element that reuses a freed ID shows as changed ("~"), not added.
    // An element that kept its ID is "~" when its line changed; any other element is "+". Removed IDs are the
    // previous IDs that no longer appear (an ID freed and reused in the same revision is not reported).
    const kept = new Set(entries.map((e) => e.id));
    const removed = [...new Set(prevImpl.entries.map((e) => e.id).filter((id) => !kept.has(id)))].sort((a, b) => a - b);
    const changes: string[] = [];
    for (const e of entries) {
      const p = prevById.get(e.id);
      if (!p || !e.matched) changes.push("+" + "\t".repeat(e.depth) + e.line);
      else if (stripCap(p!.line) !== stripCap(e.line)) changes.push("~" + "\t".repeat(e.depth) + e.line);
    }
    let candidate: string;
    if (changes.length === 0 && removed.length === 0) candidate = NO_CHANGE;
    else {
      const lines = [DIFF_HEADER];
      if (removed.length) lines.push("Removed element IDs: " + ranges(removed));
      candidate = [...lines, ...changes].join("\n");
    }
    if (trailer) candidate += "\n" + trailer;
    const t = diffThresholds();
    const minBytes = opts.minSavedBytes ?? t.minSavedBytes;
    const minRatio = opts.minSavedRatio ?? t.minSavedRatio;
    const f = bytes(fullText);
    const saved = f - bytes(candidate);
    if (saved >= minBytes && f > 0 && saved / f >= minRatio) text = candidate;
  }

  return new RevisionImpl(tabId, text, fullText, entries, byId);
}

/** The "(showing 0-500 of N items)" suffix does not count as a change of the element. */
const stripCap = (line: string) => line.replace(/ \(showing 0-500 of \d+ items\)$/, "");

function renderLine(id: number, n: AXNode): string {
  const states: string[] = [];
  if (n.selected === true) states.push("selected");
  else if (n.selected === false) states.push("selectable");
  if (n.showDisabled) states.push("disabled");
  if (n.expanded === true) states.push("expanded");
  else if (n.expanded === false) states.push("collapsed");
  if (n.settable) {
    states.push("settable");
    if (n.valueType) states.push(n.valueType);
  }
  const labels = n.labels();
  const parts = [String(id)];
  if (n.roleDesc) parts.push(n.roleDesc);
  if (states.length) parts.push(`(${states.join(", ")})`);
  if (labels.length === 1) { if (labels[0]!.bare !== "") parts.push(labels[0]!.bare); }
  else if (labels.length) parts.push(labels.map((l) => l.text).join(", "));
  if (n.capTotal !== undefined) parts.push(`(showing 0-500 of ${n.capTotal} items)`);
  return parts.join(" ");
}
