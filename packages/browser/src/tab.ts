// One controlled tab: CDP plumbing through its backend, observation settle, AX capture → render, JS dialogs, input,
// screenshots, file choosers, downloads and console logs.
import { randomUUID } from "node:crypto";
import type { Backend, SessionParams } from "./backends/types.js";
import { captureEnvelope, type ChildTarget } from "./ax/capture.js";
import type { Envelope, WireNode } from "./ax/envelope.js";
import { createRevision, type Revision } from "./ax/renderer.js";
import { charKey, chordEvents, isClipboardShortcut, parseChord } from "./keys.js";
import { siteInstructionsFor } from "./site-instructions.js";

/** Error whose message the model sees; `recoverable` errors get a fresh AX state appended. */
export class TabError extends Error {
  constructor(message: string, readonly recoverable = false) { super(message); }
}

export type DialogType = "alert" | "beforeunload" | "confirm" | "prompt";
interface Dialog { id: string; type: DialogType; message: string; defaultPrompt: string; url: string; promptText?: string }

interface NavState {
  loading: boolean; committed: boolean; painted: boolean; loaded: boolean; networkIdle: boolean;
  navRevision: number; lastNavAt: number; lastAxEventAt: number; loaderId?: string; mainFrameId?: string; pendingNav: boolean;
}

export interface TabContext {
  backend: Backend;
  browserId: string;
  tabId: string;
  numericId: number;
  params(): SessionParams;
  /** Called before observing/acting on a URL; throws when not allowed. */
  checkOrigin(url: string, ctx: unknown): Promise<void>;
  /** Mirror pointer moves to the backend cursor overlay. */
  moveMouse?(x: number, y: number): void;
}

export interface AxGetResult { state?: string; data?: string; screenshot_unavailable?: string; snapshotId?: string }

type Waiter<T> = { resolve: (v: T) => void; reject: (e: Error) => void; timer?: NodeJS.Timeout };

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export class TabController {
  private attached?: Promise<void>;
  private nav: NavState = { loading: false, committed: true, painted: false, loaded: false, networkIdle: false, navRevision: 0, lastNavAt: 0, lastAxEventAt: 0, pendingNav: false };
  private navListeners = new Set<() => void>();
  private revision: Revision | null = null;
  private revisionDocKey?: string;
  private shownInstructions = new Set<string>();
  snapshotId?: string;
  private dialog?: Dialog;
  private dialogCounter = 0;
  private dialogListeners = new Set<(d: Dialog) => void>();
  private dialogRevision: Revision | null = null;
  private childTargets = new Map<string, ChildTarget>(); // sessionId → target
  private pendingError?: Error;
  private fileChoosers: { id: string; backendNodeId: number; multiple: boolean; sessionId?: string; at: number }[] = [];
  private fileChooserWaiters: Waiter<{ id: string; multiple: boolean }>[] = [];
  readonly logs: { level: string; message: string; timestamp: string; url?: string }[] = [];
  private eventLog: { sequence: number; method: string; params: unknown; sessionId?: string }[] = [];
  private eventSeq = 0;
  private eventWaiters = new Set<() => void>();
  private screencastFrames = new Set<(f: any) => void>();
  title?: string;
  url?: string;
  closed = false;

  constructor(readonly ctx: TabContext) {}

  // ---- CDP plumbing ----------------------------------------------------------------------------------------------

  cdp(method: string, commandParams: Record<string, unknown> = {}, sessionId?: string): Promise<any> {
    if (this.closed) return Promise.reject(new TabError(`Tab ${this.ctx.tabId} is closed.`));
    return this.ctx.backend.executeCdp({ ...this.ctx.params(), target: { tabId: this.ctx.tabId, ...(sessionId ? { sessionId } : {}) }, method, commandParams });
  }

  attach(): Promise<void> {
    this.attached ??= (async () => {
      await this.ctx.backend.attach({ ...this.ctx.params(), tabId: this.ctx.tabId });
      await Promise.all([
        this.cdp("Page.enable"),
        this.cdp("Page.setLifecycleEventsEnabled", { enabled: true }),
        this.cdp("Runtime.enable"),
        this.cdp("DOM.enable"),
        this.cdp("Accessibility.enable"),
        this.cdp("Emulation.setFocusEmulationEnabled", { enabled: true }).catch(() => {}),
        this.cdp("Page.setInterceptFileChooserDialog", { enabled: true }).catch(() => {}),
      ]);
      await this.cdp("Target.setAutoAttach", { autoAttach: true, flatten: true, waitForDebuggerOnStart: false, filter: [{ type: "iframe" }] })
        .catch(() => this.cdp("Target.setAutoAttach", { autoAttach: true, flatten: true, waitForDebuggerOnStart: false }))
        .catch(() => {});
      const { frameTree } = await this.cdp("Page.getFrameTree");
      this.nav.mainFrameId = frameTree.frame.id;
      this.nav.loaderId = frameTree.frame.loaderId;
      this.url = frameTree.frame.url;
      const ready = await this.cdp("Runtime.evaluate", { expression: "document.readyState", returnByValue: true }).catch(() => null);
      if (ready?.result?.value === "complete") Object.assign(this.nav, { loaded: true, painted: true });
    })();
    this.attached.catch(() => { this.attached = undefined; });
    return this.attached;
  }

  /** Routed from backend `onCDPEvent` for this tab. */
  onEvent(method: string, params: any, sessionId?: string) {
    this.eventLog.push({ sequence: ++this.eventSeq, method, params, sessionId });
    if (this.eventLog.length > 2000) this.eventLog.splice(0, this.eventLog.length - 2000);
    for (const w of this.eventWaiters) w();
    const isMain = (frameId?: string) => !sessionId && (!this.nav.mainFrameId || frameId === this.nav.mainFrameId);
    switch (method) {
      case "Target.attachedToTarget":
        if (params.targetInfo?.type === "iframe") {
          this.childTargets.set(params.sessionId, { sessionId: params.sessionId, targetId: params.targetInfo.targetId });
          const s = params.sessionId;
          void Promise.all([this.cdp("Page.enable", {}, s), this.cdp("Accessibility.enable", {}, s), this.cdp("DOM.enable", {}, s),
            this.cdp("Runtime.enable", {}, s), this.cdp("Page.setInterceptFileChooserDialog", { enabled: true }, s),
            this.cdp("Target.setAutoAttach", { autoAttach: true, flatten: true, waitForDebuggerOnStart: false }, s)].map((p) => p.catch(() => {})));
        }
        break;
      case "Target.detachedFromTarget":
        this.childTargets.delete(params.sessionId);
        break;
      case "Page.frameStartedLoading":
        if (isMain(params.frameId)) { this.nav.loading = true; this.nav.pendingNav = true; }
        break;
      case "Page.frameRequestedNavigation":
        if (isMain(params.frameId)) this.nav.pendingNav = true;
        break;
      case "Page.frameNavigated":
        if (!sessionId && !params.frame.parentId) {
          const newDoc = params.frame.loaderId !== this.nav.loaderId;
          Object.assign(this.nav, { committed: true, pendingNav: false, mainFrameId: params.frame.id, loaderId: params.frame.loaderId, lastNavAt: Date.now() });
          if (newDoc) Object.assign(this.nav, { painted: false, loaded: false, networkIdle: false, navRevision: this.nav.navRevision + 1 });
          this.url = params.frame.url + (params.frame.urlFragment ?? "");
          if (params.type === "BackForwardCacheRestore") Object.assign(this.nav, { painted: true, loaded: true });
        }
        break;
      case "Page.navigatedWithinDocument":
        if (isMain(params.frameId)) { this.nav.pendingNav = false; this.url = params.url; }
        break;
      case "Page.frameStoppedLoading":
        if (isMain(params.frameId)) { this.nav.loading = false; this.nav.pendingNav = false; }
        break;
      case "Page.loadEventFired":
        Object.assign(this.nav, { loaded: true, painted: true, loading: false });
        break;
      case "Page.lifecycleEvent":
        if (isMain(params.frameId)) {
          if (/^first(Paint|ContentfulPaint|ImagePaint|MeaningfulPaint)$/.test(params.name)) this.nav.painted = true;
          if (params.name === "load") Object.assign(this.nav, { loaded: true, painted: true });
          if (params.name === "networkIdle" && params.loaderId === this.nav.loaderId) this.nav.networkIdle = true;
          if (params.name === "init" && params.loaderId !== this.nav.loaderId) this.nav.networkIdle = false;
        }
        break;
      case "Accessibility.nodesUpdated":
      case "Accessibility.loadComplete":
        this.nav.lastAxEventAt = Date.now();
        break;
      case "Page.javascriptDialogOpening": {
        const d: Dialog = { id: String(++this.dialogCounter), type: params.type, message: params.message, defaultPrompt: params.defaultPrompt ?? "", url: params.url };
        this.dialog = d;
        this.dialogRevision = null;
        for (const l of this.dialogListeners) l(d);
        break;
      }
      case "Page.javascriptDialogClosed":
        this.dialog = undefined;
        break;
      case "Page.fileChooserOpened":
        this.fileChoosers.push({ id: randomUUID(), backendNodeId: params.backendNodeId, multiple: params.mode === "selectMultiple", sessionId, at: Date.now() });
        this.flushFileChoosers();
        break;
      case "Page.screencastFrame":
        for (const l of this.screencastFrames) l({ ...params, cdpSession: sessionId });
        break;
      case "Runtime.consoleAPICalled":
        this.pushLog(params.type === "warning" ? "warn" : params.type, (params.args ?? []).map(remoteToString).join(" "),
          params.timestamp, params.stackTrace?.callFrames?.[0]?.url);
        break;
      case "Log.entryAdded":
        this.pushLog(params.entry.level === "verbose" ? "debug" : params.entry.level === "warning" ? "warn" : params.entry.level, params.entry.text,
          params.entry.timestamp, params.entry.url);
        break;
      case "Runtime.exceptionThrown":
        this.pushLog("error", params.exceptionDetails?.exception?.description ?? params.exceptionDetails?.text ?? "Uncaught exception", params.timestamp,
          params.exceptionDetails?.url);
        break;
    }
    for (const l of this.navListeners) l();
  }

  private pushLog(level: string, message: string, ts: number | undefined, url?: string) {
    const lv = ["debug", "info", "log", "warn", "error"].includes(level) ? level : "log";
    this.logs.push({ level: lv, message, timestamp: new Date(ts && ts > 1e12 ? ts : ts ? ts * 1000 : Date.now()).toISOString(), ...(url ? { url } : {}) });
    if (this.logs.length > 1000) this.logs.splice(0, this.logs.length - 1000);
  }

  /** Raw CDP events for `tab_cdp_events` (sequence cursor). */
  async events(after: number, methods: string[] | undefined, limit: number, timeoutMs: number) {
    const pick = () => this.eventLog.filter((e) => e.sequence > after && (!methods || methods.includes(e.method)));
    let got = pick();
    if (!got.length && timeoutMs > 0) {
      await new Promise<void>((resolve) => {
        const t = setTimeout(done, timeoutMs);
        function done() { clearTimeout(t); waiters.delete(check); resolve(); }
        const waiters = this.eventWaiters;
        const check = () => { if (pick().length) done(); };
        waiters.add(check);
      });
      got = pick();
    }
    const truncated = this.eventLog.length > 0 && after < this.eventLog[0]!.sequence - 1;
    const events = got.slice(0, limit);
    return { cursor: events.at(-1)?.sequence ?? Math.max(after, this.eventSeq), events, hasMore: got.length > limit, truncated };
  }

  private waitNav(pred: () => boolean, ms: number): Promise<boolean> {
    if (pred()) return Promise.resolve(true);
    return new Promise((resolve) => {
      const done = (v: boolean) => { clearTimeout(t); this.navListeners.delete(check); resolve(v); };
      const check = () => { if (pred()) done(true); };
      const t = setTimeout(() => done(pred()), ms);
      this.navListeners.add(check);
    });
  }

  /** Rejects when a JS dialog opens, so callers abandon page work. */
  private raceDialog<T>(p: Promise<T>): Promise<T> {
    if (this.dialog) { p.catch(() => {}); return Promise.reject(new DialogOpen()); }
    let off!: () => void;
    const opened = new Promise<never>((_, reject) => {
      const l = () => reject(new DialogOpen());
      this.dialogListeners.add(l);
      off = () => this.dialogListeners.delete(l);
    });
    return Promise.race([p, opened]).finally(off);
  }

  takePendingError() {
    const e = this.pendingError;
    this.pendingError = undefined;
    if (e) throw e;
  }

  // ---- observation -----------------------------------------------------------------------------------------------

  private async settle() {
    const n = this.nav;
    if (!n.loading && !n.pendingNav) await this.waitNav(() => n.loading || n.pendingNav, 25);
    if (n.pendingNav) await this.waitNav(() => !n.pendingNav, 5000);
    await this.waitNav(() => n.painted || n.loaded, 5000);
    const recentNav = Date.now() - n.lastNavAt < 1000;
    const quiet = recentNav ? 50 : 100;
    const cap = Date.now() + 750;
    while (Date.now() < cap) {
      const since = Date.now() - n.lastAxEventAt;
      if (since >= quiet) break;
      await sleep(Math.min(quiet - since, cap - Date.now()));
    }
  }

  private docKey() { return `${this.nav.mainFrameId}:${this.nav.loaderId}`; }

  private async pageInfo(): Promise<{ title: string; url: string }> {
    const h = await this.cdp("Page.getNavigationHistory");
    const e = h.entries[h.currentIndex] ?? {};
    this.title = e.title;
    this.url = e.url;
    return { title: e.title ?? "", url: e.url ?? "" };
  }

  private async captureOnce(): Promise<{ envelope: Envelope; key: string; url: string; axCount: number }> {
    const key = this.docKey();
    const info = await this.pageInfo();
    const cap = await captureEnvelope({
      cdp: (m, p, s) => this.cdp(m, p, s),
      tab: { id: this.ctx.numericId, title: info.title || null, url: info.url || null, active: true },
      childTargets: [...this.childTargets.values()],
    });
    return { envelope: cap.envelope, key, url: info.url, axCount: cap.axCount };
  }

  private async capture(): Promise<{ envelope: Envelope; key: string; url: string }> {
    await this.settle();
    let last: Awaited<ReturnType<TabController["captureOnce"]>> | undefined;
    for (let attempt = 0; attempt < 3; attempt++) {
      const navRev = this.nav.navRevision;
      const c = await this.captureOnce();
      last = c;
      if (c.key !== this.docKey() || navRev !== this.nav.navRevision) { await this.settle(); continue; }
      if (c.axCount < 100 && Date.now() - this.nav.lastNavAt < 3000 && attempt === 0) {
        const probe = await this.cdp("Runtime.evaluate", {
          expression: "({n: document.body ? document.body.querySelectorAll('*').length : 0, t: document.body ? document.body.innerText.length : 0})", returnByValue: true,
        }).catch(() => null);
        const { n = 0, t = 0 } = probe?.result?.value ?? {};
        if ((n >= 3 * c.axCount && n >= 150) || (t >= 4000 && c.axCount < 50)) { await sleep(100); continue; }
      }
      if ((this.nav.painted || this.nav.loaded) && (c.axCount >= 10 || !this.nav.loading)) break;
      if (attempt < 2) await this.waitNav(() => !this.nav.loading, 300);
    }
    return last!;
  }

  private header(title: string, url: string, docKey: string): string {
    let h = `Browser tab: ${this.ctx.tabId}, Title: "${title}", URL: "${url}"`;
    const site = siteInstructionsFor(url);
    if (site && !this.shownInstructions.has(`${docKey}|${url}`)) {
      this.shownInstructions.add(`${docKey}|${url}`);
      h += `, Site Specific Instructions: "${site}"`;
    }
    return h + ".";
  }

  async renderState(disableDiffing: boolean, authCtx: unknown, attempt = 0): Promise<{ state: string; snapshotId: string }> {
    await this.attach();
    this.takePendingError();
    if (this.dialog) return this.renderDialog(disableDiffing);
    let cap;
    try {
      cap = await this.raceDialog(this.capture());
    } catch (e) {
      if (e instanceof DialogOpen) return this.renderDialog(disableDiffing);
      throw e;
    }
    await this.ctx.checkOrigin(cap.url, authCtx); // re-check after capture: the page may have navigated
    if (cap.key !== this.docKey()) {
      if (attempt === 0) return this.renderState(true, authCtx, 1);
      throw new TabError("Accessibility capture belongs to a previous page");
    }
    const sameLineage = this.revision && this.revisionDocKey === cap.key;
    const rev = createRevision(sameLineage ? this.revision : null, cap.envelope, { full: disableDiffing });
    this.revision = rev;
    this.revisionDocKey = cap.key;
    this.snapshotId = randomUUID();
    return { state: `${this.header(cap.envelope.tab.title ?? "", cap.url, cap.key)}\n${rev.text}`, snapshotId: this.snapshotId };
  }

  private renderDialog(disableDiffing: boolean): { state: string; snapshotId: string } {
    const d = this.dialog!;
    const env = dialogEnvelope(this.ctx.numericId, this.title ?? "", this.url ?? d.url, d);
    const rev = createRevision(this.dialogRevision, env, { full: disableDiffing });
    this.dialogRevision = rev;
    this.snapshotId = randomUUID();
    return { state: `${this.header(this.title ?? "", this.url ?? d.url, `dialog:${d.id}`)}\n${rev.text}`, snapshotId: this.snapshotId };
  }

  async axGet(content: "axState" | "screenshot" | "axStateAndScreenshot", disableDiffing: boolean, authCtx: unknown): Promise<AxGetResult> {
    const out: AxGetResult = {};
    if (content !== "screenshot") Object.assign(out, await this.renderState(disableDiffing, authCtx));
    if (content !== "axState") {
      await this.attach();
      if (this.dialog) out.screenshot_unavailable = dialogScreenshotMessage(this.dialog.type);
      else {
        try { out.data = await this.raceDialog(this.viewportScreenshot()); }
        catch (e) {
          if (e instanceof DialogOpen) out.screenshot_unavailable = dialogScreenshotMessage(this.dialog!.type);
          else out.screenshot_unavailable = `Screenshot unavailable: ${(e as Error).message}`;
        }
      }
    }
    return out;
  }

  /** One-frame screencast so hidden tabs capture, falling back to captureScreenshot. */
  async viewportScreenshot(): Promise<string> {
    const metrics = await this.cdp("Page.getLayoutMetrics");
    const vw = Math.round(metrics.cssVisualViewport?.clientWidth ?? 1280), vh = Math.round(metrics.cssVisualViewport?.clientHeight ?? 800);
    const start = Date.now() / 1000;
    let off!: () => void;
    const frame = new Promise<string>((resolve) => {
      const l = (f: any) => {
        if (f.cdpSession) return;
        void this.cdp("Page.screencastFrameAck", { sessionId: f.sessionId }).catch(() => {});
        if ((f.metadata?.timestamp ?? start) >= start - 0.05) resolve(f.data);
      };
      this.screencastFrames.add(l);
      off = () => this.screencastFrames.delete(l);
    });
    try {
      await this.cdp("Page.startScreencast", { format: "jpeg", quality: 80, everyNthFrame: 1, maxWidth: vw, maxHeight: vh });
      const data = await Promise.race([frame, sleep(1500).then(() => undefined)]);
      if (data) return data;
    } catch { /* fall through */ } finally {
      off();
      void this.cdp("Page.stopScreencast").catch(() => {});
    }
    const r = await this.cdp("Page.captureScreenshot", { format: "jpeg", quality: 80, optimizeForSpeed: true });
    return r.data;
  }

  async screenshot(o: { fullPage?: boolean; cropX?: number; cropY?: number; cropWidth?: number; cropHeight?: number }): Promise<string> {
    await this.attach();
    if (this.dialog) throw new TabError(dialogScreenshotMessage(this.dialog.type));
    if (o.fullPage) {
      const m = await this.cdp("Page.getLayoutMetrics");
      const s = m.cssContentSize ?? m.contentSize;
      const r = await this.cdp("Page.captureScreenshot", { format: "jpeg", quality: 80, captureBeyondViewport: true,
        clip: { x: 0, y: 0, width: s.width, height: s.height, scale: 1 } });
      return r.data;
    }
    if (o.cropWidth !== undefined && o.cropHeight !== undefined) {
      const m = await this.cdp("Page.getLayoutMetrics");
      const vv = m.cssVisualViewport;
      const r = await this.cdp("Page.captureScreenshot", { format: "jpeg", quality: 80,
        clip: { x: (o.cropX ?? 0) + (vv?.pageX ?? 0), y: (o.cropY ?? 0) + (vv?.pageY ?? 0), width: o.cropWidth, height: o.cropHeight, scale: 1 } });
      return r.data;
    }
    return this.raceDialog(this.viewportScreenshot());
  }

  // ---- dialogs ---------------------------------------------------------------------------------------------------

  currentDialog() {
    return this.dialog ? { id: this.dialog.id, type: this.dialog.type } : null;
  }

  async handleDialog(dialogId: string, action: "accept" | "dismiss", promptText?: string) {
    await this.attach();
    if (!this.dialog || this.dialog.id !== dialogId) throw new TabError(`JavaScript dialog ${dialogId} is no longer open.`);
    if (this.dialog.type === "alert" && action === "accept") action = "dismiss";
    const accept = action === "accept" || (this.dialog.type === "alert");
    await this.cdp("Page.handleJavaScriptDialog", { accept, ...(promptText !== undefined || this.dialog.promptText !== undefined
      ? { promptText: promptText ?? this.dialog.promptText } : {}) });
    this.dialog = undefined;
  }

  // ---- element resolution ----------------------------------------------------------------------------------------

  private resolveIdentity(index: number): { kind: "dom"; backendNodeId: number; sessionId?: string } | { kind: "dialog"; dialogId: string; control: string } {
    if (this.dialog && this.dialogRevision) {
      const id = this.dialogRevision.identity(index);
      const m = id && /javascript-dialog:([^:|]+):(accept|dismiss|prompt)$/.exec(id);
      if (m) {
        if (m[1] !== this.dialog.id) throw new TabError(`Accessibility element ${index} belongs to a previous page`, true);
        return { kind: "dialog", dialogId: m[1]!, control: m[2]! };
      }
      throw new TabError(`Accessibility element ${index} is stale or missing`, true);
    }
    if (!this.revision) throw new TabError(`Accessibility element ${index} is stale or missing`, true);
    if (this.revisionDocKey !== this.docKey()) throw new TabError(`Accessibility element ${index} belongs to a previous page`, true);
    const identity = this.revision.identity(index);
    if (!identity) throw new TabError(`Accessibility element ${index} is stale or missing`, true);
    const [, target, node] = splitIdentity(identity);
    const backendNodeId = Number(node);
    if (!Number.isInteger(backendNodeId)) throw new TabError(`Accessibility element ${index} is stale or missing`, true);
    let sessionId: string | undefined;
    if (target) {
      sessionId = [...this.childTargets.values()].find((c) => c.targetId === target)?.sessionId;
      if (!sessionId) throw new TabError(`Accessibility element ${index} is stale or missing`, true);
    }
    return { kind: "dom", backendNodeId, sessionId };
  }

  private async objectFor(index: number, el: { backendNodeId: number; sessionId?: string }): Promise<string> {
    try {
      const r = await this.cdp("DOM.resolveNode", { backendNodeId: el.backendNodeId }, el.sessionId);
      return r.object.objectId;
    } catch {
      throw new TabError(`Accessibility element ${index} is stale or missing`, true);
    }
  }

  private async callOn<T = any>(objectId: string, fn: string, args: unknown[] = [], sessionId?: string, opts: Record<string, unknown> = {}): Promise<T> {
    const r = await this.cdp("Runtime.callFunctionOn", { objectId, functionDeclaration: fn, arguments: args.map((value) => ({ value })),
      returnByValue: true, awaitPromise: true, ...opts }, sessionId);
    if (r.exceptionDetails) throw new TabError(r.exceptionDetails.exception?.description?.split("\n")[0] ?? r.exceptionDetails.text);
    return r.result.value as T;
  }

  private async viewport(): Promise<{ w: number; h: number }> {
    const m = await this.cdp("Page.getLayoutMetrics");
    return { w: m.cssVisualViewport?.clientWidth ?? m.layoutViewport.clientWidth, h: m.cssVisualViewport?.clientHeight ?? m.layoutViewport.clientHeight };
  }

  /** Viewport point for an element: center of its first quad clipped to the viewport, mapped through OOPIF owners. */
  private async elementPoint(el: { backendNodeId: number; sessionId?: string }): Promise<{ x: number; y: number; w: number; h: number } | null> {
    let quads: number[][];
    try { ({ quads } = await this.cdp("DOM.getContentQuads", { backendNodeId: el.backendNodeId }, el.sessionId)); } catch { return null; }
    if (!quads?.length) return null;
    let ox = 0, oy = 0;
    if (el.sessionId) {
      const child = this.childTargets.get(el.sessionId);
      try {
        const owner = await this.cdp("DOM.getFrameOwner", { frameId: child!.targetId });
        const box = await this.cdp("DOM.getBoxModel", { backendNodeId: owner.backendNodeId });
        const c = box.model.content;
        if (Math.abs(c[1] - c[3]) > 0.5 || Math.abs(c[0] - c[6]) > 0.5) throw new TabError("Unsupported click target iframe transform");
        ox = c[0]; oy = c[1];
      } catch (e) { if (e instanceof TabError) throw e; return null; }
    }
    const vp = await this.viewport();
    const q = quads[0]!;
    const xs = [q[0]!, q[2]!, q[4]!, q[6]!].map((v) => v + ox), ys = [q[1]!, q[3]!, q[5]!, q[7]!].map((v) => v + oy);
    const l = Math.max(0, Math.min(...xs)), r = Math.min(vp.w, Math.max(...xs)), t = Math.max(0, Math.min(...ys)), b = Math.min(vp.h, Math.max(...ys));
    if (r - l < 1 || b - t < 1) return { x: NaN, y: NaN, w: Math.max(...xs) - Math.min(...xs), h: Math.max(...ys) - Math.min(...ys) };
    return { x: (l + r) / 2, y: (t + b) / 2, w: r - l, h: b - t };
  }

  private async hitTest(index: number, el: { backendNodeId: number; sessionId?: string }, objectId: string, p: { x: number; y: number }): Promise<string | true> {
    let hit: any;
    try { hit = await this.cdp("DOM.getNodeForLocation", { x: Math.round(p.x), y: Math.round(p.y), includeUserAgentShadowDOM: false, ignorePointerEventsNone: false }); }
    catch { return "UNKNOWN"; }
    if (el.sessionId) return true; // OOPIF hit-test trusts the owner frame's box; per-frame re-test is not done
    if (hit.backendNodeId === el.backendNodeId) return true;
    let hitObj: string;
    try { hitObj = (await this.cdp("DOM.resolveNode", { backendNodeId: hit.backendNodeId })).object.objectId; } catch { return "UNKNOWN"; }
    const ok = await this.callOn<string | true>(objectId, HIT_CHECK, [], undefined, { arguments: [{ objectId: hitObj }] });
    void index;
    return ok;
  }

  /** Scrolls an element into a hittable position and returns its click point. */
  private async clickPoint(index: number, el: { backendNodeId: number; sessionId?: string }, objectId: string): Promise<{ x: number; y: number; w: number; h: number }> {
    let p = await this.elementPoint(el);
    let hit: string | true = p && !Number.isNaN(p.x) ? await this.hitTest(index, el, objectId, p) : "UNPOSITIONED";
    if (hit === true) return p!;
    await this.cdp("DOM.scrollIntoViewIfNeeded", { backendNodeId: el.backendNodeId }, el.sessionId).catch(() => {});
    await this.callOn(objectId, `function(){ const e = this.nodeType === 3 ? this.parentElement : this; e && e.scrollIntoView({block:"center", inline:"center", behavior:"instant"}); }`, [], el.sessionId).catch(() => {});
    let prev: typeof p = null;
    const until = Date.now() + 500;
    while (Date.now() < until) {
      p = await this.elementPoint(el);
      if (p && prev && Math.abs(p.x - prev.x) <= 0.5 && Math.abs(p.y - prev.y) <= 0.5) break;
      prev = p;
      await sleep(25);
    }
    if (!p || Number.isNaN(p.x)) throw new TabError(`Element ${index} couldn't be clicked. Try another element.`, true);
    hit = await this.hitTest(index, el, objectId, p);
    if (hit !== true) throw new TabError(`Accessibility element ${index} is covered by ${hit} or otherwise not hittable`, true);
    return p;
  }

  // ---- actions -------------------------------------------------------------------------------------------------

  async action(a: any, authCtx: unknown): Promise<void> {
    await this.attach();
    this.takePendingError();
    try {
      await this.runAction(a);
    } catch (e) {
      if (e instanceof DialogOpen) return; // the action opened a dialog; next observation shows it
      if (e instanceof TabError && e.recoverable) {
        let fresh = "";
        try { fresh = (await this.renderState(false, authCtx)).state; } catch { /* keep message only */ }
        throw new TabError(fresh ? `${e.message}\n\n${fresh}` : e.message);
      }
      throw e;
    }
  }

  private async runAction(a: any) {
    const kind = a.kind as string;
    if (this.dialog && kind !== "click" && kind !== "set_value" && kind !== "type_text" && kind !== "press_key")
      throw new TabError(`A JavaScript ${this.dialog.type} dialog is open. Use tab.ax.get("state") and tab.ax.click(elementIndex) to handle it.`);
    switch (kind) {
      case "click": return this.click(a);
      case "drag": return this.drag(a.from, a.to);
      case "scroll": return this.scroll(a);
      case "type_text": return this.typeText(a.element_index ?? null, a.text);
      case "press_key": return this.pressKey(a.element_index ?? null, a.key, a.duration);
      case "paste": return this.paste(a.element_index ?? null, a.text, a.format ?? "text");
      case "select_text": return this.selectText(a.element_index, a.text, a);
      case "set_value": return this.setValue(a.element_index, String(a.value));
      case "perform_secondary_action": return this.secondaryAction(a.element_index, a.action);
      default: throw new TabError(`Unsupported accessibility action: ${kind}`);
    }
  }

  private async mouse(type: string, x: number, y: number, extra: Record<string, unknown> = {}) {
    await this.raceDialog(this.cdp("Input.dispatchMouseEvent", { type, x, y, ...extra }));
  }

  private async checkPoint(x: number, y: number) {
    const vp = await this.viewport();
    if (!(x >= 0 && y >= 0 && x <= vp.w && y <= vp.h)) throw new TabError("Coordinate is outside the active tab content viewport");
  }

  private async click(a: { target: number | [number, number]; mouse_button?: string; click_count?: number; key?: string; duration?: number }) {
    const button = ({ l: "left", r: "right", m: "middle" } as Record<string, string>)[a.mouse_button ?? "left"] ?? a.mouse_button ?? "left";
    const count = a.click_count ?? 1;
    let x: number, y: number;
    if (typeof a.target === "number") {
      const el = this.resolveIdentity(a.target);
      if (el.kind === "dialog") {
        if (el.control === "prompt") return; // focusing the prompt field is a no-op
        return this.handleDialog(el.dialogId, el.control === "accept" ? "accept" : "dismiss");
      }
      const obj = await this.objectFor(a.target, el);
      ({ x, y } = await this.clickPoint(a.target, el, obj));
    } else {
      [x, y] = a.target;
      await this.checkPoint(x, y);
    }
    const chord = a.key ? parseChord(a.key) : undefined;
    const ev = chord ? chordEvents(chord) : undefined;
    const modifiers = chord?.modifiers ?? 0;
    for (const e of ev?.down ?? []) await this.cdp("Input.dispatchKeyEvent", e);
    this.ctx.moveMouse?.(x, y);
    await this.mouse("mouseMoved", x, y, { modifiers });
    const navBefore = this.nav.navRevision;
    const buttons = button === "left" ? 1 : button === "right" ? 2 : 4;
    for (let i = 1; i <= count; i++) {
      await this.mouse("mousePressed", x, y, { button, buttons, clickCount: i, modifiers });
      if (a.duration) await sleep(Math.min(30, Math.max(0, a.duration)) * 1000);
      await this.mouse("mouseReleased", x, y, { button, buttons: 0, clickCount: i, modifiers });
    }
    for (const e of ev?.up ?? []) await this.cdp("Input.dispatchKeyEvent", e);
    this.armDeferredLoad(navBefore);
  }

  /** A click that may navigate arms a 3 s load wait whose failure is thrown on the next call. */
  private armDeferredLoad(navBefore: number) {
    void (async () => {
      const started = await this.waitNav(() => this.nav.pendingNav || this.nav.loading || this.nav.navRevision !== navBefore, 50);
      if (!started) return;
      const ok = await this.waitNav(() => !this.nav.pendingNav && (this.nav.loaded || !this.nav.loading), 3000);
      if (!ok && !this.dialog) this.pendingError = new TabError("Timed out waiting for the page to load after the click.");
    })();
  }

  private async drag(from: [number, number], to: [number, number]) {
    await this.checkPoint(from[0], from[1]);
    await this.checkPoint(to[0], to[1]);
    this.ctx.moveMouse?.(from[0], from[1]);
    await this.mouse("mouseMoved", from[0], from[1]);
    await this.mouse("mousePressed", from[0], from[1], { button: "left", buttons: 1, clickCount: 1 });
    const steps = 10;
    for (let i = 1; i <= steps; i++) {
      const x = from[0] + ((to[0] - from[0]) * i) / steps, y = from[1] + ((to[1] - from[1]) * i) / steps;
      await this.mouse("mouseMoved", x, y, { button: "left", buttons: 1 });
    }
    this.ctx.moveMouse?.(to[0], to[1]);
    await this.mouse("mouseReleased", to[0], to[1], { button: "left", buttons: 0, clickCount: 1 });
  }

  private async scroll(a: { target: number | [number, number]; direction: string; pages?: number }) {
    const dir = ({ u: "up", d: "down", l: "left", r: "right" } as Record<string, string>)[a.direction] ?? a.direction;
    if (!["up", "down", "left", "right"].includes(dir)) throw new TabError(`Invalid scroll direction: ${a.direction}`);
    const pages = a.pages ?? 1;
    let x: number, y: number, extent: number;
    const vp = await this.viewport();
    const vertical = dir === "up" || dir === "down";
    if (typeof a.target === "number") {
      const el = this.resolveIdentity(a.target);
      if (el.kind === "dialog") throw new TabError(`Accessibility element ${a.target} cannot be scrolled`);
      let p = await this.elementPoint(el);
      if (!p || Number.isNaN(p.x)) {
        await this.cdp("DOM.scrollIntoViewIfNeeded", { backendNodeId: el.backendNodeId }, el.sessionId).catch(() => {});
        p = await this.elementPoint(el);
      }
      if (!p || Number.isNaN(p.x)) throw new TabError(`Element ${a.target} couldn't be scrolled. Try another element.`, true);
      ({ x, y } = p);
      extent = vertical ? p.h : p.w;
    } else {
      [x, y] = a.target;
      await this.checkPoint(x, y);
      extent = vertical ? vp.h : vp.w;
    }
    const delta = Math.max(extent, 100) * pages;
    this.ctx.moveMouse?.(x, y);
    await this.mouse("mouseMoved", x, y);
    await this.mouse("mouseWheel", x, y, { deltaX: dir === "left" ? -delta : dir === "right" ? delta : 0, deltaY: dir === "up" ? -delta : dir === "down" ? delta : 0 });
    await sleep(50);
  }

  /** Focus an element and verify focus within 250 ms (through shadow roots and iframes). */
  private async focusIndex(index: number) {
    const el = this.resolveIdentity(index);
    if (el.kind === "dialog") return el;
    const obj = await this.objectFor(index, el);
    const until = Date.now() + 250;
    let ok = await this.callOn<boolean>(obj, FOCUS, [], el.sessionId);
    while (!ok && Date.now() < until) {
      await sleep(25);
      ok = await this.callOn<boolean>(obj, IS_FOCUSED, [], el.sessionId);
    }
    if (!ok) {
      // Fall back to a real click on the element, then re-verify.
      const p = await this.clickPoint(index, el, obj);
      this.ctx.moveMouse?.(p.x, p.y);
      await this.mouse("mouseMoved", p.x, p.y);
      await this.mouse("mousePressed", p.x, p.y, { button: "left", buttons: 1, clickCount: 1 });
      await this.mouse("mouseReleased", p.x, p.y, { button: "left", buttons: 0, clickCount: 1 });
      ok = await this.callOn<boolean>(obj, IS_FOCUSED, [], el.sessionId);
      if (!ok) throw new TabError(`Accessibility element ${index} could not be focused`, true);
    }
    return el;
  }

  private async typeText(index: number | null, text: string) {
    if (/[\u0000-\u0008\u000b-\u001f\u007f]/.test(text)) throw new TabError("Text contains control characters other than tab and newline.");
    if (this.dialog) {
      if (this.dialog.type !== "prompt") throw new TabError(`A JavaScript ${this.dialog.type} dialog is open. Use tab.ax.get("state") and tab.ax.click(elementIndex) to handle it.`);
      if (index !== null) { const el = this.resolveIdentity(index); if (el.kind !== "dialog" || el.control !== "prompt") throw new TabError(`Accessibility element ${index} is not a text field`); }
      this.dialog.promptText = (this.dialog.promptText ?? this.dialog.defaultPrompt) + text;
      return;
    }
    if (index !== null) await this.focusIndex(index);
    for (const ch of text) {
      if (ch === "\n" || ch === "\r") { await this.pressChord("Return"); continue; }
      if (ch === "\t") { await this.pressChord("Tab"); continue; }
      const k = charKey(ch);
      if (!k.code) { await this.raceDialog(this.cdp("Input.insertText", { text: ch })); continue; }
      const base = { key: k.key, code: k.code, windowsVirtualKeyCode: k.keyCode, modifiers: /[A-Z]/.test(ch) || SHIFTED_CHARS.has(ch) ? 8 : 0 };
      await this.raceDialog(this.cdp("Input.dispatchKeyEvent", { type: "keyDown", ...base, text: ch, unmodifiedText: ch }));
      await this.raceDialog(this.cdp("Input.dispatchKeyEvent", { type: "keyUp", ...base }));
    }
  }

  private async pressChord(key: string, durationS = 0) {
    const chord = parseChord(key);
    if (isClipboardShortcut(chord)) throw new TabError("Native clipboard shortcuts are disabled; use Browser Use virtual clipboard commands instead.");
    const { down, up } = chordEvents(chord);
    for (const e of down) await this.raceDialog(this.cdp("Input.dispatchKeyEvent", e));
    if (durationS > 0) await sleep(Math.min(30, durationS) * 1000);
    for (const e of up) await this.raceDialog(this.cdp("Input.dispatchKeyEvent", e));
  }

  private async pressKey(index: number | null, key: string, duration?: number) {
    if (this.dialog) {
      const k = parseChord(key).key?.key;
      if (k === "Enter") return this.handleDialog(this.dialog.id, "accept");
      if (k === "Escape") return this.handleDialog(this.dialog.id, "dismiss");
      throw new TabError(`A JavaScript ${this.dialog.type} dialog is open. Use tab.ax.get("state") and tab.ax.click(elementIndex) to handle it.`);
    }
    const chord = parseChord(key);
    if (isClipboardShortcut(chord)) throw new TabError("Native clipboard shortcuts are disabled; use Browser Use virtual clipboard commands instead.");
    if (index !== null) await this.focusIndex(index);
    const navBefore = this.nav.navRevision;
    await this.pressChord(key, duration ?? 0);
    this.armDeferredLoad(navBefore);
  }

  private async paste(index: number | null, text: string, format: "text" | "md" | "html") {
    if (index !== null) await this.focusIndex(index);
    const r = await this.cdp("Runtime.evaluate", { expression: `(${PASTE})(${JSON.stringify(text)}, ${JSON.stringify(format)})`, returnByValue: true, userGesture: true });
    if (r.result?.value === "insert") await this.raceDialog(this.cdp("Input.insertText", { text }));
  }

  private async selectText(index: number, text: string, o: { prefix?: string; suffix?: string; selection_type?: string }) {
    const el = this.resolveIdentity(index);
    if (el.kind === "dialog") throw new TabError(`Accessibility element ${index} does not contain selectable text`);
    const obj = await this.objectFor(index, el);
    const res = await this.callOn<string>(obj, SELECT_TEXT, [text, o.prefix ?? "", o.suffix ?? "", o.selection_type ?? "text"], el.sessionId);
    if (res !== "ok") throw new TabError(res, true);
  }

  private async setValue(index: number, value: string) {
    const el = this.resolveIdentity(index);
    if (el.kind === "dialog") {
      if (el.control !== "prompt") throw new TabError(`Accessibility element ${index} is not settable`);
      this.dialog!.promptText = value;
      return;
    }
    if (this.revision && this.revision.isValueSettable(index) === false) throw new TabError(`Accessibility element ${index} is not settable`, true);
    const obj = await this.objectFor(index, el);
    const res = await this.callOn<string>(obj, SET_VALUE, [value], el.sessionId);
    if (res === "needs-click") {
      await this.click({ target: index });
      await sleep(50);
      const sel = await this.callOn<string | null>(obj, "function(){ return this.getAttribute('aria-selected'); }", [], el.sessionId);
      if (sel !== "true") throw new TabError(`Accessibility element ${index} did not become selected`, true);
      return;
    }
    if (res !== "ok") throw new TabError(res);
  }

  private async secondaryAction(index: number, action: string) {
    const line = this.revision?.line?.(index) ?? "";
    const m = /Secondary Actions: (.*)$/.exec(line);
    const available = m ? m[1]!.split(", ") : [];
    if (!available.includes(action)) throw new TabError(`Accessibility element ${index} does not support the secondary action "${action}"`, true);
    const el = this.resolveIdentity(index);
    if (el.kind === "dialog") throw new TabError(`Accessibility element ${index} does not support the secondary action "${action}"`);
    const obj = await this.objectFor(index, el);
    switch (action) {
      case "Expand": case "Collapse": case "Show Menu": case "Pick": case "Confirm": case "Raise":
        return this.click({ target: index });
      case "Scroll to Visible":
        await this.callOn(obj, `function(){ const e = this.nodeType === 3 ? this.parentElement : this; e.scrollIntoView({block:"center", inline:"center", behavior:"instant"}); }`, [], el.sessionId);
        return;
      case "Increment": case "Decrement":
        await this.focusIndex(index);
        return this.pressChord(action === "Increment" ? "Up" : "Down");
      case "Cancel":
        await this.focusIndex(index);
        return this.pressChord("Escape");
      default:
        return this.click({ target: index });
    }
  }

  // ---- file chooser / pixel helpers -------------------------------------------------------------------------------

  private flushFileChoosers() {
    while (this.fileChooserWaiters.length && this.fileChoosers.length) {
      const fc = this.fileChoosers[0]!;
      const w = this.fileChooserWaiters.shift()!;
      clearTimeout(w.timer);
      w.resolve({ id: fc.id, multiple: fc.multiple });
    }
  }

  async waitForFileChooser(timeoutMs: number): Promise<{ file_chooser_id: string; is_multiple: boolean }> {
    await this.attach();
    // Only choosers opened after this wait began (plus a 1 s grace for races) count.
    this.fileChoosers = this.fileChoosers.filter((f) => Date.now() - f.at < 1000);
    const r = await new Promise<{ id: string; multiple: boolean }>((resolve, reject) => {
      const w: Waiter<{ id: string; multiple: boolean }> = { resolve, reject };
      w.timer = setTimeout(() => {
        this.fileChooserWaiters = this.fileChooserWaiters.filter((x) => x !== w);
        reject(new TabError(`Timeout ${timeoutMs}ms exceeded while waiting for event "filechooser"`));
      }, timeoutMs);
      this.fileChooserWaiters.push(w);
      this.flushFileChoosers();
    });
    return { file_chooser_id: r.id, is_multiple: r.multiple };
  }

  async setFiles(id: string, files: string[]) {
    const fc = this.fileChoosers.find((f) => f.id === id);
    if (!fc) throw new TabError(`File chooser ${id} is no longer available.`);
    try {
      await this.cdp("DOM.setFileInputFiles", { files, backendNodeId: fc.backendNodeId }, fc.sessionId);
    } catch (e) {
      if ((e as Error).message === "Not allowed")
        throw new TabError('Setting files was refused by the browser ("Not allowed"). Enable "Allow access to file URLs" for the Other Mouse extension in chrome://extensions, then retry.');
      throw e;
    }
    this.fileChoosers = this.fileChoosers.filter((f) => f !== fc);
  }

  /** Raw pixel input for the `cua_*` commands. */
  async pixel(kind: string, p: any) {
    await this.attach();
    const mods = (keys?: string[]) => (keys ?? []).reduce((m, k) => m | parseChord(k).modifiers, 0);
    switch (kind) {
      case "click": case "double_click": {
        await this.checkPoint(p.x, p.y);
        const button = kind === "double_click" ? "left" : (["left", "left", "middle", "right", "back", "forward"][p.button ?? 1] ?? "left");
        const modifiers = mods(p.keys);
        this.ctx.moveMouse?.(p.x, p.y);
        await this.mouse("mouseMoved", p.x, p.y, { modifiers });
        const n = kind === "double_click" ? 2 : 1;
        for (let i = 1; i <= n; i++) {
          await this.mouse("mousePressed", p.x, p.y, { button, buttons: 1, clickCount: i, modifiers });
          await this.mouse("mouseReleased", p.x, p.y, { button, buttons: 0, clickCount: i, modifiers });
        }
        return;
      }
      case "move":
        await this.checkPoint(p.x, p.y);
        this.ctx.moveMouse?.(p.x, p.y);
        return this.mouse("mouseMoved", p.x, p.y, { modifiers: mods(p.keys) });
      case "scroll":
        await this.checkPoint(p.x, p.y);
        this.ctx.moveMouse?.(p.x, p.y);
        await this.mouse("mouseMoved", p.x, p.y);
        return this.mouse("mouseWheel", p.x, p.y, { deltaX: p.scroll_x, deltaY: p.scroll_y, modifiers: mods(p.keys) });
      case "drag": {
        const path: { x: number; y: number }[] = p.path;
        if (path.length < 2) throw new TabError("Drag path needs at least two points.");
        this.ctx.moveMouse?.(path[0]!.x, path[0]!.y);
        await this.mouse("mouseMoved", path[0]!.x, path[0]!.y);
        await this.mouse("mousePressed", path[0]!.x, path[0]!.y, { button: "left", buttons: 1, clickCount: 1, modifiers: mods(p.keys) });
        for (const pt of path.slice(1)) await this.mouse("mouseMoved", pt.x, pt.y, { button: "left", buttons: 1, modifiers: mods(p.keys) });
        const last = path.at(-1)!;
        this.ctx.moveMouse?.(last.x, last.y);
        return this.mouse("mouseReleased", last.x, last.y, { button: "left", buttons: 0, clickCount: 1, modifiers: mods(p.keys) });
      }
      case "type":
        return this.typeText(null, p.text);
      case "keypress":
        return this.pressChord((p.keys as string[]).join("+"), p.duration ?? 0);
    }
    throw new TabError(`Unsupported input: ${kind}`);
  }

  async waitForLoadState(state: "load" | "domcontentloaded" | "networkidle", timeoutMs: number) {
    await this.attach();
    const pred = state === "networkidle" ? () => this.nav.networkIdle : () => this.nav.loaded || (!this.nav.loading && this.nav.committed && !this.nav.pendingNav);
    if (state === "networkidle" && !this.nav.loading && this.nav.loaded) {
      // A settled page that never reported networkIdle (e.g. about:blank) counts as idle after 500 ms of quiet.
      await this.waitNav(pred, 500);
      return;
    }
    if (!(await this.waitNav(pred, timeoutMs))) throw new TabError(`Timeout ${timeoutMs}ms exceeded while waiting for load state "${state}"`);
  }

  navState() { return this.nav; }

  /** After Page.navigate/reload/history: wait for the new document to commit, then (best effort) load. */
  async waitForNewDocument(navRevisionBefore: number, loaderId: string | undefined, commitMs = 30_000) {
    const committed = await this.waitNav(() => (loaderId ? this.nav.loaderId === loaderId : this.nav.navRevision !== navRevisionBefore), commitMs);
    if (!committed) throw new TabError("Timed out waiting for the navigation to commit.");
    await this.waitNav(() => this.nav.loaded, 10_000);
  }

  sessionForTarget(targetId: string): string | undefined {
    return [...this.childTargets.values()].find((c) => c.targetId === targetId)?.sessionId;
  }
}

class DialogOpen extends Error {
  constructor() { super("A JavaScript dialog opened"); }
}

const SHIFTED_CHARS = new Set([..."~!@#$%^&*()_+{}|:\"<>?"]);

function splitIdentity(id: string): string[] {
  const parts: string[] = [];
  let i = 0;
  while (i < id.length) {
    const colon = id.indexOf(":", i);
    const len = Number(id.slice(i, colon));
    const bytes = Buffer.from(id.slice(colon + 1), "utf8").subarray(0, len).toString("utf8");
    parts.push(bytes);
    i = colon + 1 + bytes.length + 1; // skip "|"
  }
  return parts;
}

function remoteToString(o: any): string {
  if (o.type === "string") return o.value;
  if ("value" in o) return typeof o.value === "object" ? JSON.stringify(o.value) : String(o.value);
  if (o.unserializableValue) return o.unserializableValue;
  return o.description ?? o.type;
}

export function dialogScreenshotMessage(type: DialogType) {
  return `Screenshot unavailable while a JavaScript ${type} dialog is open. Use tab.ax.get("state") and tab.ax.click(elementIndex) to handle it.`;
}

/** Synthetic AX tree for an open JS dialog. */
export function dialogEnvelope(tabId: number, title: string, url: string, d: { id: string; type: DialogType; message: string; defaultPrompt: string; promptText?: string; url?: string }): Envelope {
  const P = (value: unknown) => ({ value, relatedNodes: [] });
  const dom = (role: string) => ({ bounds: null, identifier: null, className: null, declaredRole: role, hasAriaDescription: null, tagName: null });
  const node = (parentIndex: number, key: string, role: string, name: string | null, extra: Partial<WireNode> = {}): WireNode => ({
    parentIndex, nodeID: `javascript-dialog:${d.id}:${key}`, role, chromeRole: null, name, nameSource: "attribute", description: null, value: null,
    properties: {}, dom: dom(role), backendDOMNodeID: null, targetID: null, ...extra,
  });
  let host = "";
  try { host = new URL(d.url || url).host; } catch { /* about:blank etc. */ }
  const unload = d.type === "beforeunload";
  const nodes: WireNode[] = [
    node(-1, "root", "RootWebArea", title),
    node(0, "dialog", "alertdialog", `${host || "This page"} says`, { properties: { modal: P(true) } }),
    node(1, "message", "StaticText", d.message, { nameSource: "contents" }),
  ];
  if (d.type === "prompt")
    nodes.push(node(1, "prompt", "textbox", "Response", { value: d.promptText ?? d.defaultPrompt,
      properties: { focusable: P(true), focused: P(true), settable: P(true), editable: P("plaintext") }, dialogTarget: { dialogID: d.id, control: "prompt" } }));
  if (d.type !== "alert")
    nodes.push(node(1, "dismiss", "button", unload ? "Stay" : "Cancel", { properties: { focusable: P(true) }, dialogTarget: { dialogID: d.id, control: "dismiss" } }));
  nodes.push(node(1, "accept", "button", unload ? "Leave" : "OK", { properties: { focusable: P(true), ...(d.type === "prompt" ? {} : { focused: P(true) }) },
    dialogTarget: { dialogID: d.id, control: "accept" } }));
  return { capturedAt: new Date().toISOString(), tab: { id: tabId, title, url, active: true }, nodes, warnings: [] };
}

// ---- in-page functions (run via Runtime.callFunctionOn; `this` is the target node) ----------------------------------

const DEEP_ACTIVE = `function deepActive(d){ let a = d.activeElement; for(;;){ if (a && a.shadowRoot && a.shadowRoot.activeElement) a = a.shadowRoot.activeElement;
  else if (a && (a.tagName === "IFRAME" || a.tagName === "FRAME")) { let cd = null; try { cd = a.contentDocument; } catch (e) {} if (cd && cd.activeElement && cd.activeElement !== cd.body) a = cd.activeElement; else break; } else break; } return a; }`;

const IS_FOCUSED = `function(){ ${DEEP_ACTIVE} const t = this.nodeType === 3 ? this.parentElement : this; const a = deepActive(document);
  return !!a && (a === t || (t.contains && t.contains(a)) || (t.isContentEditable && a.isContentEditable && t.contains(a))); }`;

const FOCUS = `function(){ ${DEEP_ACTIVE} let t = this.nodeType === 3 ? this.parentElement : this;
  if (t.tagName === "LABEL" && t.control) t = t.control;
  if (t.disabled) throw new Error("Element is disabled");
  if (t.readOnly && (t.tagName === "INPUT" || t.tagName === "TEXTAREA")) throw new Error("Element is read-only");
  t.focus({preventScroll: false}); const a = deepActive(document); return !!a && (a === t || t.contains(a)); }`;

const HIT_CHECK = `function(hit){ const t = this.nodeType === 3 ? this.parentElement : this; if (!hit || !t) return "UNKNOWN";
  const within = (a, b) => { for (let n = b; n; n = n.parentNode || n.host) if (n === a) return true; return false; };
  if (within(t, hit)) return true;
  if (hit.assignedSlot && within(t, hit.assignedSlot)) return true;
  const lab = hit.closest && hit.closest("label"); if (lab && lab.control && (lab.control === t || within(t, lab.control) || within(lab.control, t))) return true;
  if (t.labels) for (const l of t.labels) if (within(l, hit)) return true;
  const ia = (n) => n && n.closest && n.closest("a,button,label,summary,select,[role=button],[role=link],[role=menuitem],[role=tab],[role=option],[role=checkbox],[role=radio],[role=switch]");
  if (ia(t) && ia(t) === ia(hit)) return true;
  if (getComputedStyle(t).pointerEvents === "none" && within(hit, t)) return true;
  return (hit.tagName || "UNKNOWN").toUpperCase(); }`;

const SET_VALUE = `function(value){ const el = this.nodeType === 3 ? this.parentElement : this;
  const fire = (t) => { t.dispatchEvent(new Event("input", {bubbles: true, composed: true})); t.dispatchEvent(new Event("change", {bubbles: true})); };
  const proto = (t) => t instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : t instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
  if (el instanceof HTMLInputElement && (el.type === "checkbox" || el.type === "radio")) {
    if (!["0","1","true","false"].includes(value)) return "Checkboxes and radio buttons accept only 0, 1, true or false.";
    const want = value === "1" || value === "true";
    if (el.disabled) return "Element is disabled.";
    if (el.checked !== want || el.indeterminate) { Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "checked").set.call(el, want); el.indeterminate = false; fire(el); }
    return el.checked === want ? "ok" : "The element did not keep the requested state.";
  }
  if (el instanceof HTMLSelectElement) {
    if (el.multiple) return "Multi-select elements are not supported by setValue; click the options instead.";
    const opts = [...el.options];
    let o = opts.find((x) => x.value === value);
    if (!o) { const m = opts.filter((x) => (x.label || x.text).trim() === value.trim()); if (m.length > 1) return "Multiple options match " + JSON.stringify(value) + "."; o = m[0]; }
    if (!o) return "No option matches " + JSON.stringify(value) + ".";
    if (o.disabled || (o.parentElement && o.parentElement.disabled)) return "Option " + JSON.stringify(value) + " is disabled.";
    if (!o.selected) { Object.getOwnPropertyDescriptor(HTMLOptionElement.prototype, "selected").set.call(o, true); fire(el); }
    return el.value === o.value ? "ok" : "The element did not keep the requested value.";
  }
  if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
    if (el.type === "file") return "File inputs cannot be set; use tab.playwright.waitForEvent(\\"filechooser\\") instead.";
    if (el.disabled) return "Element is disabled.";
    if (el.readOnly) return "Element is read-only.";
    if (el.type === "color" && !/^#[0-9a-fA-F]{6}$/.test(value)) return "Color inputs need a #rrggbb value.";
    const old = el.value;
    Object.getOwnPropertyDescriptor(proto(el), "value").set.call(el, value);
    if (el.value !== value && !(el.type === "color" && el.value.toLowerCase() === value.toLowerCase())) {
      Object.getOwnPropertyDescriptor(proto(el), "value").set.call(el, old);
      return "The element rejected the value " + JSON.stringify(value) + ".";
    }
    if (old !== el.value) fire(el);
    return "ok";
  }
  const role = el.getAttribute && el.getAttribute("role");
  if (role === "tab") return "needs-click";
  if (el.isContentEditable) { el.focus(); el.textContent = value; el.dispatchEvent(new InputEvent("input", {bubbles: true, composed: true, inputType: "insertText", data: value})); return "ok"; }
  if (role) return "Custom ARIA controls do not expose a standard value setter";
  return "This element does not have a settable value."; }`;

const SELECT_TEXT = `function(text, prefix, suffix, type){ const el = this.nodeType === 3 ? this.parentElement : this; const needle = prefix + text + suffix;
  const pick = (start) => { const s = start + prefix.length, e = s + text.length; return type === "cursor_before" ? [s, s] : type === "cursor_after" ? [e, e] : [s, e]; };
  if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
    const i = el.value.indexOf(needle); if (i < 0) return "Text " + JSON.stringify(needle) + " was not found in the element.";
    const [s, e] = pick(i); el.focus(); el.setSelectionRange(s, e); return "ok"; }
  const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT); const nodes = []; let full = "";
  for (let n = walker.nextNode(); n; n = walker.nextNode()) { nodes.push([n, full.length]); full += n.data; }
  const i = full.indexOf(needle); if (i < 0) return "Text " + JSON.stringify(needle) + " was not found in the element.";
  const [s, e] = pick(i);
  const at = (off) => { for (let k = nodes.length - 1; k >= 0; k--) if (nodes[k][1] <= off) return [nodes[k][0], off - nodes[k][1]]; return [el, 0]; };
  const r = document.createRange(); const a = at(s), b = at(e); r.setStart(a[0], a[1]); r.setEnd(b[0], b[1]);
  if (el.isContentEditable) el.focus(); const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r); return "ok"; }`;

const PASTE = `function(text, format){ ${DEEP_ACTIVE} const t = deepActive(document) || document.body; const dt = new DataTransfer();
  dt.setData("text/plain", text); if (format === "html") dt.setData("text/html", text);
  const ev = new ClipboardEvent("paste", {clipboardData: dt, bubbles: true, cancelable: true, composed: true});
  if (!t.dispatchEvent(ev)) return "handled";
  if (format === "html" && t.isContentEditable) { document.execCommand("insertHTML", false, text); return "handled"; }
  return "insert"; }`;
