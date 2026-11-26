// CDP → browser snapshot envelope.
// Per frame: DOMSnapshot (bounds + attributes), Accessibility.getFullAXTree, DOM.getFrameOwner for stitching.
import { KEPT_PROPERTIES, type Envelope, type NameSource, type WireDom, type WireNode, type WireProperty } from "./envelope.js";

export type Cdp = (method: string, params?: Record<string, unknown>, sessionId?: string) => Promise<any>;

export interface ChildTarget { sessionId: string; targetId: string }

export interface CaptureInput {
  cdp: Cdp;
  tab: Envelope["tab"];
  /** OOPIF child sessions attached under this tab (frame id = target id). */
  childTargets?: ChildTarget[];
  deadlineMs?: number;
}

export interface Capture {
  envelope: Envelope;
  mainFrameId: string;
  loaderId: string;
  url: string;
  axCount: number;
}

const CREDENTIAL = /user[-_ ]?name|e[-_ ]?mail|one[-_ ]?time[-_ ]?code|password|passcode|passwd|\botp\b|\b(?:2fa|mfa)\b|phone|mobile|\btel\b/i;
const CRED_ATTRS = ["type", "autocomplete", "id", "name", "placeholder", "aria-label", "title"];

interface DomInfo { tag: string; attrs: Map<string, string>; bounds: [number, number, number, number] | null; closedShadow: boolean }

/** backendNodeId → DOM facts, from one DOMSnapshot.captureSnapshot result (all same-process documents). */
function indexSnapshot(snap: any): Map<number, DomInfo> {
  const out = new Map<number, DomInfo>();
  const s: string[] = snap.strings;
  for (const doc of snap.documents ?? []) {
    const n = doc.nodes;
    const sx = doc.scrollOffsetX ?? 0, sy = doc.scrollOffsetY ?? 0;
    const bounds = new Map<number, [number, number, number, number]>();
    doc.layout?.nodeIndex?.forEach((ni: number, k: number) => {
      const b = doc.layout.bounds[k];
      if (b && !bounds.has(ni)) bounds.set(ni, [b[0] - sx, b[1] - sy, b[2], b[3]]);
    });
    const closed = new Set<number>();
    const sr = n.shadowRootType;
    if (sr) sr.index.forEach((ni: number, k: number) => { if (s[sr.value[k]] === "closed") closed.add(ni); });
    const inClosed = new Array<boolean>(n.backendNodeId.length).fill(false);
    for (let i = 0; i < n.backendNodeId.length; i++) {
      const p = n.parentIndex[i];
      inClosed[i] = closed.has(i) || (p >= 0 && inClosed[p]);
      const attrs = new Map<string, string>();
      const a = n.attributes?.[i] ?? [];
      for (let k = 0; k + 1 < a.length; k += 2) attrs.set(s[a[k]].toLowerCase(), s[a[k + 1]]);
      out.set(n.backendNodeId[i], { tag: (s[n.nodeName[i]] ?? "").toLowerCase(), attrs, bounds: bounds.get(i) ?? null, closedShadow: inClosed[i] });
    }
  }
  return out;
}

function isCredential(d: DomInfo | undefined): boolean {
  if (!d || (d.tag !== "input" && d.tag !== "select")) return false;
  const type = (d.attrs.get("type") ?? "").toLowerCase();
  const ac = (d.attrs.get("autocomplete") ?? "").toLowerCase();
  if (type === "password" || /(^|\s)(\S*-password|one-time-code|cc-\S*)(\s|$)/.test(ac)) return true;
  return CRED_ATTRS.some((k) => CREDENTIAL.test(d.attrs.get(k) ?? ""));
}

function nameSource(name: any): NameSource | null {
  for (const src of name?.sources ?? []) {
    if (src.superseded || !src.value) continue;
    if (src.type === "attribute" && src.attribute === "value") return "value";
    if (src.type === "contents" || src.type === "placeholder" || src.type === "relatedElement" || src.type === "attribute") return src.type;
    return null;
  }
  return null;
}

const TAGS = new Set(["input", "select", "textarea"]);

async function withTimeout<T>(p: Promise<T>, ms: number, what: string): Promise<T> {
  let t: NodeJS.Timeout | undefined;
  try {
    return await Promise.race([p, new Promise<never>((_, rej) => { t = setTimeout(() => rej(new Error(`${what} timed out`)), ms); })]);
  } finally {
    clearTimeout(t);
  }
}

export async function captureEnvelope(input: CaptureInput): Promise<Capture> {
  const { cdp, tab } = input;
  const started = Date.now();
  const deadline = started + (input.deadlineMs ?? 1000);
  const [{ frameTree }, mainSnap] = await Promise.all([
    cdp("Page.getFrameTree"),
    cdp("DOMSnapshot.captureSnapshot", { computedStyles: [], includePaintOrder: false, includeDOMRects: false }),
  ]);
  const dom = indexSnapshot(mainSnap);
  const nodes: WireNode[] = [];
  const warnings: string[] = [];
  const backendIndex = new Map<string, number>(); // `${targetID}|${backendId}` → node index
  const pendingRelated: { node: WireNode; prop: string; related: any[]; target: string }[] = [];
  let axCount = 0;

  // Frames reachable in this target: id → {children}. Owners are resolved lazily per Iframe node.
  const sameProcessFrames: any[] = [];
  const collect = (ft: any) => { for (const c of ft.childFrames ?? []) { sameProcessFrames.push(c.frame); collect(c); } };
  collect(frameTree);

  async function owners(frames: { id: string }[], sessionId: string | undefined): Promise<Map<number, string>> {
    const m = new Map<number, string>();
    await Promise.all(frames.map(async (f) => {
      try {
        const r = await cdp("DOM.getFrameOwner", { frameId: f.id }, sessionId);
        m.set(r.backendNodeId, f.id);
      } catch { /* detached frame */ }
    }));
    return m;
  }

  const children = input.childTargets ?? [];
  const sameOwners = await owners(sameProcessFrames, undefined);
  const oopifOwners = await owners(children.map((c) => ({ id: c.targetId })), undefined);

  async function addFrame(opts: { frameId?: string; sessionId?: string; targetID: string | null; targetKey: string; parentIndex: number;
    dom: Map<number, DomInfo>; }) {
    const { nodes: ax } = await cdp("Accessibility.getFullAXTree", opts.frameId ? { frameId: opts.frameId } : {}, opts.sessionId);
    const byId = new Map<string, any>(ax.map((n: any) => [n.nodeId, n]));
    const root = ax.find((n: any) => !n.parentId) ?? ax[0];
    if (!root) return;
    const visit = async (n: any, parentIndex: number, redact: boolean) => {
      let here = parentIndex;
      const role = n.role?.value ?? null;
      if (!n.ignored && role !== "InlineTextBox") {
        axCount++;
        const d = n.backendDOMNodeId !== undefined ? opts.dom.get(n.backendDOMNodeId) : undefined;
        const cred = redact || isCredential(d);
        const node = toWire(n, parentIndex, opts, d, cred, tab.id);
        nodes.push(node);
        here = nodes.length - 1;
        if (n.backendDOMNodeId !== undefined) backendIndex.set(`${opts.targetKey}|${n.backendDOMNodeId}`, here);
        for (const p of n.properties ?? []) {
          if (KEPT_PROPERTIES.has(p.name) && p.value?.relatedNodes?.length) pendingRelated.push({ node, prop: p.name, related: p.value.relatedNodes, target: opts.targetKey });
        }
        redact = cred;
        if (role === "Iframe" && n.backendDOMNodeId !== undefined) await spliceFrame(n.backendDOMNodeId, here, opts);
      }
      for (const id of n.childIds ?? []) {
        const c = byId.get(id);
        if (c) await visit(c, here, redact);
      }
    };
    await visit(root, opts.parentIndex, false);
  }

  async function spliceFrame(ownerBackendId: number, parentIndex: number, parent: { sessionId?: string }) {
    if (parent.sessionId) return; // nested OOPIF-in-OOPIF frames are not stitched yet
    const frameId = sameOwners.get(ownerBackendId);
    if (frameId) return addFrame({ frameId, targetID: null, targetKey: "", parentIndex, dom });
    const childId = oopifOwners.get(ownerBackendId);
    const child = children.find((c) => c.targetId === childId);
    if (!child) return;
    const left = deadline - Date.now();
    if (left <= 0) { warnings.push(`Iframe ${child.targetId} accessibility unavailable: capture deadline exceeded`); return; }
    try {
      await withTimeout((async () => {
        const snap = await cdp("DOMSnapshot.captureSnapshot", { computedStyles: [], includePaintOrder: false, includeDOMRects: false }, child.sessionId);
        await addFrame({ sessionId: child.sessionId, targetID: child.targetId, targetKey: child.targetId, parentIndex, dom: indexSnapshot(snap) });
      })(), Math.min(500, left), "frame capture");
    } catch (e) {
      warnings.push(`Iframe ${child.targetId} accessibility unavailable: ${(e as Error).message}`);
    }
  }

  await addFrame({ targetID: null, targetKey: "", parentIndex: -1, dom });

  for (const { node, prop, related, target } of pendingRelated) {
    node.properties[prop]!.relatedNodes = related
      .map((r: any) => ({ targetIndex: backendIndex.get(`${target}|${r.backendDOMNodeId}`) ?? -1, text: r.text ?? null, idref: r.idref ?? null }))
      .filter((r) => r.targetIndex >= 0);
  }
  return {
    envelope: { capturedAt: new Date().toISOString(), tab, nodes, warnings },
    mainFrameId: frameTree.frame.id,
    loaderId: frameTree.frame.loaderId,
    url: frameTree.frame.url + (frameTree.frame.urlFragment ?? ""),
    axCount,
  };
}

function toWire(n: any, parentIndex: number, f: { frameId?: string; targetID: string | null; targetKey: string }, d: DomInfo | undefined,
  cred: boolean, tabId: number): WireNode {
  const properties: Record<string, WireProperty> = {};
  for (const p of n.properties ?? []) {
    if (!KEPT_PROPERTIES.has(p.name)) continue;
    if (cred && p.name === "valuetext") continue;
    properties[p.name] = { value: p.value?.value ?? null, relatedNodes: [] };
  }
  let name: string | null = n.name?.value ?? null;
  const src = nameSource(n.name);
  let value: string | number | boolean | null = n.value?.value ?? null;
  let description: string | null = n.description?.value ?? null;
  let wireDom: WireDom | null = d
    ? {
        bounds: d.bounds,
        identifier: d.attrs.get("id") ?? null,
        className: d.attrs.get("class") ?? null,
        declaredRole: d.attrs.get("role") ?? null,
        hasAriaDescription: d.attrs.has("aria-description") ? true : null,
        tagName: TAGS.has(d.tag) ? (d.tag as WireDom["tagName"]) : null,
      }
    : null;
  if (d?.closedShadow && (src === "contents" || src === "value")) name = null;
  if (cred) {
    value = value !== null && value !== "" ? "<redacted>" : null;
    description = null;
    if (src === "contents" || src === "value") name = null;
    if (wireDom) wireDom = { ...wireDom, identifier: null, className: null, declaredRole: null, tagName: null };
  }
  void tabId;
  return {
    parentIndex,
    nodeID: `${f.targetKey || "main"}:${n.frameId ?? f.frameId ?? ""}:${n.nodeId}`,
    role: n.role?.value ?? null,
    chromeRole: null,
    name,
    nameSource: name === null ? null : src,
    description,
    value,
    properties,
    dom: wireDom,
    backendDOMNodeID: n.backendDOMNodeId ?? null,
    targetID: f.targetID,
  };
}
