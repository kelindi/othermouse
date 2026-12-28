// Managed Chromium backend (`iab`): an in-process Backend that launches Chrome for Testing
// (or Chrome) with --remote-debugging-pipe and exposes its tabs through the backend method set.
import { spawn, type ChildProcess } from "node:child_process";
import { EXTENSION_DIR } from "../native-host/install.js";
import { cursorColors } from "../native-host/host.js";
import { existsSync, mkdirSync, readdirSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { Readable, Writable } from "node:stream";
import type { Backend, BackendEvent, BackendInfo, CdpTarget, SessionParams } from "./types.js";

type Listener = (method: string, params: any, sessionId?: string) => void;

/** CDP over the pipe: NUL-delimited JSON on fds 3 (to Chrome) / 4 (from Chrome). */
export class CdpPipe {
  private nextId = 1;
  private pending = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void; method: string }>();
  private listeners = new Set<Listener>();
  private buf = "";
  closed = false;
  private closeListeners = new Set<() => void>();

  constructor(private readonly out: Writable, input: Readable) {
    input.setEncoding("utf8");
    input.on("data", (chunk: string) => {
      this.buf += chunk;
      let i: number;
      while ((i = this.buf.indexOf("\0")) >= 0) {
        const msg = this.buf.slice(0, i);
        this.buf = this.buf.slice(i + 1);
        if (msg) this.dispatch(JSON.parse(msg));
      }
    });
    input.on("close", () => this.close());
    out.on("error", () => this.close());
  }

  private dispatch(msg: any) {
    if (msg.id !== undefined) {
      const p = this.pending.get(msg.id);
      if (!p) return;
      this.pending.delete(msg.id);
      if (msg.error) p.reject(Object.assign(new Error(msg.error.message ?? String(msg.error)), { code: msg.error.code, data: msg.error.data }));
      else p.resolve(msg.result ?? {});
      return;
    }
    for (const l of this.listeners) l(msg.method, msg.params, msg.sessionId);
  }

  send(method: string, params: Record<string, unknown> = {}, sessionId?: string): Promise<any> {
    if (this.closed) return Promise.reject(new Error("Browser connection closed"));
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject, method });
      this.out.write(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }) + "\0");
    });
  }

  on(l: Listener): () => void {
    this.listeners.add(l);
    return () => this.listeners.delete(l);
  }

  onClose(l: () => void) {
    this.closeListeners.add(l);
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    for (const p of this.pending.values()) p.reject(new Error("Browser connection closed"));
    this.pending.clear();
    for (const l of this.closeListeners) l();
  }
}

/** Resolution order: $TCU_CHROMIUM → Chrome for Testing under ~/.tcu/browser/chromium → Google Chrome. */
export function findChromium(home = homedir()): string | undefined {
  if (process.env.TCU_CHROMIUM) return process.env.TCU_CHROMIUM;
  const root = join(home, ".tcu", "browser", "chromium");
  const found = existsSync(root) ? findExecutable(root, 4) : undefined;
  if (found) return found;
  const chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
  return existsSync(chrome) ? chrome : undefined;
}

function findExecutable(dir: string, depth: number): string | undefined {
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    if (name === "Google Chrome for Testing.app") return join(p, "Contents", "MacOS", "Google Chrome for Testing");
    if (name === "chrome" && process.platform === "linux") return p;
    if (depth > 0 && !name.includes(".") && safeIsDir(p)) {
      const r = findExecutable(p, depth - 1);
      if (r) return r;
    }
  }
  return undefined;
}
function safeIsDir(p: string) {
  try { return readdirSync(p) !== undefined; } catch { return false; }
}

export interface ManagedChromiumOptions {
  executable?: string;
  userDataDir?: string;
  /** Tests: run headless so nothing appears on screen. */
  headless?: boolean;
  /** Host session id for `metadata.sessionId`. */
  sessionId?: string;
  downloadDir?: string;
  extraArgs?: string[];
  type?: "iab" | "dot";
}

interface TabRecord {
  id: string;
  targetId: string;
  sessionId: string;
  ownerSession: string;
  pointer?: Promise<void>;
  pointerContext?: number;
  mark?: "handoff" | "deliverable";
  claimedBy?: string; // holder session
  url?: string;
  title?: string;
}

export class ManagedChromium implements Backend {
  readonly key: string;
  private proc?: ChildProcess;
  private cdp?: CdpPipe;
  private launching?: Promise<CdpPipe>;
  private tabs = new Map<string, TabRecord>();
  private bySession = new Map<string, string>(); // cdp sessionId (incl. child) → tab id
  private byTarget = new Map<string, string>();
  private nextTab = 1;
  private eventListeners = new Set<(e: BackendEvent) => void>();
  private closeListeners = new Set<() => void>();
  private grants = new Map<string, number>(); // tabId → expiry (ms)
  private visible = false;

  constructor(private readonly opts: ManagedChromiumOptions = {}) {
    this.key = opts.type ?? "iab";
  }

  async getInfo(): Promise<BackendInfo> {
    if (this.key === "dot")
      return { type: "dot", name: "Other Mouse Browser (Dot)", discoveryScope: "session", capabilities: { browser: ["visibility", "viewport"], tab: ["cdp"] },
        apiSupportOverrides: { "Browser.user": true, "BrowserUser.claimTab": true, "BrowserUser.openTabs": true } };
    return {
      type: "iab", name: "Other Mouse Browser", discoveryScope: "session",
      capabilities: { browser: ["visibility", "viewport"], tab: ["cdp"] },
      apiSupportOverrides: { "Browser.user": false, "Tab.markDeliverable": true, "Tab.markHandoff": true },
      metadata: { sessionId: this.opts.sessionId },
    };
  }

  private launch(): Promise<CdpPipe> {
    if (this.cdp && !this.cdp.closed) return Promise.resolve(this.cdp);
    if (this.launching) return this.launching;
    this.launching = (async () => {
      const exe = this.opts.executable ?? findChromium();
      if (!exe) throw new Error("No Chromium found. Run `tcu install chromium` or set TCU_CHROMIUM.");
      const userDataDir = this.opts.userDataDir ?? join(homedir(), ".tcu", "browser", "profiles", "iab");
      mkdirSync(userDataDir, { recursive: true, mode: 0o700 });
      const args = [
        "--remote-debugging-pipe", `--user-data-dir=${userDataDir}`, "--no-first-run", "--no-default-browser-check",
        "--disable-features=Translate", "--window-size=1280,860", "--use-mock-keychain", "--password-store=basic",
        ...(this.opts.headless ? ["--headless=new", "--hide-scrollbars", "--mute-audio"] : []),
        ...(this.opts.extraArgs ?? []), "about:blank",
      ];
      const proc = spawn(exe, args, { stdio: ["ignore", "ignore", "ignore", "pipe", "pipe"] });
      this.proc = proc;
      const cdp = new CdpPipe(proc.stdio[3] as Writable, proc.stdio[4] as Readable);
      proc.on("exit", () => cdp.close());
      cdp.onClose(() => {
        this.cdp = undefined;
        this.tabs.clear();
        this.bySession.clear();
        this.byTarget.clear();
        for (const l of this.closeListeners) l();
      });
      cdp.on((method, params, sessionId) => this.onCdp(method, params, sessionId));
      await cdp.send("Target.setDiscoverTargets", { discover: true });
      if (this.opts.downloadDir) mkdirSync(this.opts.downloadDir, { recursive: true });
      await cdp.send("Browser.setDownloadBehavior", {
        behavior: "allowAndName", downloadPath: this.opts.downloadDir ?? join(homedir(), "Downloads"), eventsEnabled: true,
      }).catch(() => {});
      this.cdp = cdp;
      // Hidden by default: minimize the initial window.
      if (!this.opts.headless) await this.setVisible(false).catch(() => {});
      return cdp;
    })().finally(() => { this.launching = undefined; });
    return this.launching;
  }

  private onCdp(method: string, params: any, sessionId?: string) {
    if (method === "Target.attachedToTarget" && sessionId) {
      // Flattened child session (OOPIF / worker) under a tab session.
      const tab = this.bySession.get(sessionId);
      if (tab) this.bySession.set(params.sessionId, tab);
    } else if (method === "Target.detachedFromTarget") {
      const tab = this.bySession.get(params.sessionId);
      this.bySession.delete(params.sessionId);
      const rec = tab ? this.tabs.get(tab) : undefined;
      if (rec && rec.sessionId === params.sessionId) {
        this.forgetTab(rec.id);
        this.emit({ method: "onCDPDetach", params: { tabId: rec.id, reason: "target_closed" } });
      }
    } else if (method === "Target.targetInfoChanged") {
      const tab = this.byTarget.get(params.targetInfo.targetId);
      const rec = tab ? this.tabs.get(tab) : undefined;
      if (rec) { rec.url = params.targetInfo.url; rec.title = params.targetInfo.title; }
    } else if (method === "Target.targetCreated" && params.targetInfo.type === "page" && params.targetInfo.openerId) {
      // Popups from session tabs are adopted as background tabs of the same session.
      const opener = this.byTarget.get(params.targetInfo.openerId);
      const rec = opener ? this.tabs.get(opener) : undefined;
      if (rec) void this.adopt(params.targetInfo.targetId, rec.ownerSession).then((id) =>
        this.emit({ method: "onPageEvent", params: { tabId: id, type: `popup:${rec.id}` } }), () => {});
    } else if (method === "Browser.downloadWillBegin") {
      const tab = this.tabForFrame(params.frameId);
      const exp = tab ? this.grants.get(tab) : undefined;
      if (tab && exp !== undefined && exp > Date.now()) this.grants.delete(tab);
      else if (tab) {
        void this.cdp?.send("Browser.cancelDownload", { guid: params.guid }).catch(() => {});
        this.emit({ method: "onDownloadChange", params: { id: params.guid, filename: params.suggestedFilename, url: params.url, status: "interrupted" } });
        return;
      }
      this.downloads.set(params.guid, { url: params.url, filename: params.suggestedFilename });
      this.emit({ method: "onDownloadChange", params: { id: params.guid, filename: params.suggestedFilename, url: params.url, status: "in_progress" } });
    } else if (method === "Browser.downloadProgress") {
      const d = this.downloads.get(params.guid);
      if (d && params.state !== "inProgress") {
        const dir = this.opts.downloadDir ?? join(homedir(), "Downloads");
        this.emit({ method: "onDownloadChange", params: { id: params.guid, filename: params.state === "completed" ? join(dir, params.guid) : d.filename, url: d.url,
          status: params.state === "completed" ? "complete" : "interrupted" } });
      }
    }
    if (sessionId) {
      const tabId = this.bySession.get(sessionId);
      if (!tabId) return;
      const rec = this.tabs.get(tabId);
      if (rec?.sessionId === sessionId && method === "Runtime.executionContextsCleared") rec.pointerContext = undefined;
      this.emit({ method: "onCDPEvent", params: { source: rec && rec.sessionId === sessionId ? { tabId } : { tabId, sessionId }, method, params } });
    }
  }
  private downloads = new Map<string, { url: string; filename: string }>();

  private tabForFrame(frameId: string): string | undefined {
    // Main-frame ids equal target ids for top-level pages; subframe downloads fall back to any granted tab.
    return this.byTarget.get(frameId) ?? [...this.grants.keys()][0] ?? [...this.tabs.values()][0]?.id;
  }

  private emit(e: BackendEvent) {
    for (const l of this.eventListeners) l(e);
  }

  private async adopt(targetId: string, ownerSession: string): Promise<string> {
    const cdp = await this.launch();
    const existing = this.byTarget.get(targetId);
    if (existing) return existing;
    const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
    const id = String(this.nextTab++);
    const rec: TabRecord = { id, targetId, sessionId, ownerSession };
    this.tabs.set(id, rec);
    this.bySession.set(sessionId, id);
    this.byTarget.set(targetId, id);
    return id;
  }

  private forgetTab(id: string) {
    const rec = this.tabs.get(id);
    if (!rec) return;
    this.tabs.delete(id);
    this.byTarget.delete(rec.targetId);
    for (const [s, t] of this.bySession) if (t === id) this.bySession.delete(s);
  }

  private tab(id: string): TabRecord {
    const rec = this.tabs.get(id);
    if (!rec) throw new Error(`Tab ${id} not found`);
    return rec;
  }

  private visibleTabs(p: SessionParams): TabRecord[] {
    return [...this.tabs.values()].filter((t) => this.key === "dot" || t.ownerSession === p.session_id);
  }

  async getTabs(p: SessionParams) {
    if (!this.cdp) return { tabs: [] };
    await this.refreshTargets();
    return { tabs: this.visibleTabs(p).map((t) => ({ id: t.id, url: t.url, title: t.title })) };
  }

  private async refreshTargets() {
    const { targetInfos } = await this.cdp!.send("Target.getTargets");
    for (const info of targetInfos) {
      const id = this.byTarget.get(info.targetId);
      const rec = id ? this.tabs.get(id) : undefined;
      if (rec) { rec.url = info.url; rec.title = info.title; }
    }
  }

  async getUserTabs(p: SessionParams) {
    if (this.key !== "dot") return { tabs: [] };
    const cdp = await this.launch();
    const { targetInfos } = await cdp.send("Target.getTargets");
    const tabs = [];
    for (const info of targetInfos.filter((t: any) => t.type === "page")) {
      const id = this.byTarget.get(info.targetId) ?? info.targetId;
      tabs.push({ id, providerTabId: info.targetId, title: info.title, url: info.url });
    }
    void p;
    return { tabs };
  }

  async getUserHistory() {
    return { items: [] };
  }

  async createTab(p: SessionParams) {
    const cdp = await this.launch();
    const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank", background: true });
    const id = await this.adopt(targetId, p.session_id);
    return { id };
  }

  async claimUserTab(p: SessionParams & { tabId: string }) {
    if (this.key !== "dot") throw new Error("Tab claiming is not supported by this browser.");
    const byId = this.tabs.get(p.tabId);
    const targetId = byId?.targetId ?? p.tabId;
    const id = await this.adopt(targetId, p.session_id);
    const rec = this.tab(id);
    if (rec.claimedBy && rec.claimedBy !== p.session_id) throw new Error(`Tab ${id} is claimed by another session.`);
    rec.claimedBy = p.session_id;
    rec.ownerSession = p.session_id;
    return { id, title: rec.title, url: rec.url };
  }

  async markTab(p: SessionParams & { tabId: string; status: "handoff" | "deliverable" }) {
    this.tab(p.tabId).mark = p.status;
    return {};
  }

  async nameSession() {
    return {};
  }

  async attach(p: SessionParams & { tabId: string }) {
    this.tab(p.tabId);
    return {};
  }

  async detach() {
    return {};
  }

  async executeCdp(p: SessionParams & { target: CdpTarget; method: string; commandParams?: Record<string, unknown> }) {
    const cdp = await this.launch();
    const rec = this.tab(p.target.tabId);
    if (p.method === "Input.dispatchMouseEvent") {
      await rec.pointer;
      if (p.commandParams?.type === "mousePressed") void this.pointerCommand(rec, "press()");
    }
    if (p.method.startsWith("Input.")) await cdp.send("Emulation.setFocusEmulationEnabled", { enabled: true }, p.target.sessionId ?? rec.sessionId).catch(() => {});
    if (p.method === "Target.closeTarget" || p.method === "Page.close") {
      await cdp.send("Target.closeTarget", { targetId: rec.targetId });
      this.forgetTab(rec.id);
      return {};
    }
    return cdp.send(p.method, p.commandParams ?? {}, p.target.sessionId ?? rec.sessionId);
  }

  async getCommittedTabUrl(p: SessionParams & { tabId: string }) {
    const rec = this.tab(p.tabId);
    const { targetInfo } = await (await this.launch()).send("Target.getTargetInfo", { targetId: rec.targetId });
    return { url: targetInfo.url as string };
  }

  async executeUnhandledCommand(p: SessionParams & { capability: string; command: string; args: any }) {
    const cdp = await this.launch();
    if (p.capability === "viewer" && p.command === "reveal") {
      const tab = this.visibleTabs(p).find((t) => t.id === p.args.tabId);
      if (!tab) throw new Error("This tab is no longer available.");
      await this.setVisible(true, tab);
      return {};
    }
    if (p.capability === "visibility") {
      if (p.command === "get") return { visible: this.opts.headless ? false : this.visible };
      if (p.command === "set") { await this.setVisible(Boolean(p.args?.visible)); return {}; }
    }
    if (p.capability === "viewport") {
      const tabs = this.visibleTabs(p);
      if (p.command === "set") {
        // Clamp 240–4096 × 160–4096 at DSF 1.
        const width = Math.min(4096, Math.max(240, Math.round(p.args.width)));
        const height = Math.min(4096, Math.max(160, Math.round(p.args.height)));
        this.viewport = { width, height };
        await Promise.all(tabs.map((t) => cdp.send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false }, t.sessionId)));
        return {};
      }
      if (p.command === "reset") {
        this.viewport = undefined;
        await Promise.all(tabs.map((t) => cdp.send("Emulation.clearDeviceMetricsOverride", {}, t.sessionId)));
        return {};
      }
    }
    throw new Error(`Unsupported capability command: ${p.capability}.${p.command}`);
  }
  viewport?: { width: number; height: number };

  private async setVisible(visible: boolean, selected?: TabRecord) {
    const cdp = this.cdp ?? (await this.launch());
    if (this.opts.headless) return;
    const anyTab = selected ?? [...this.tabs.values()][0];
    const { targetInfos } = await cdp.send("Target.getTargets");
    const targetId = anyTab?.targetId ?? targetInfos.find((t: any) => t.type === "page")?.targetId;
    if (!targetId) return;
    const { windowId } = await cdp.send("Browser.getWindowForTarget", { targetId });
    await cdp.send("Browser.setWindowBounds", { windowId, bounds: { windowState: visible ? "normal" : "minimized" } });
    if (visible && anyTab) await cdp.send("Target.activateTarget", { targetId: anyTab.targetId });
    this.visible = visible;
  }

  private pointerSource?: string;

  private async pointerCommand(rec: TabRecord, command: string) {
    if (!rec.pointerContext || !this.cdp) return;
    await this.cdp.send("Runtime.evaluate", { contextId: rec.pointerContext,
      expression: "globalThis.otherMousePointer?." + command }, rec.sessionId).catch(() => {});
  }

  moveMouse(p: SessionParams & { tabId: string; x: number; y: number }) {
    const rec = this.tab(p.tabId), cdp = this.cdp;
    if (!cdp || !Number.isFinite(p.x) || !Number.isFinite(p.y)) return;
    // Keep the drawing code in a separate world. A navigation destroys the old context.
    rec.pointer = (async () => {
      if (!rec.pointerContext) {
        this.pointerSource ??= readFileSync(join(EXTENSION_DIR, "cursor.js"), "utf8");
        const { executionContextId } = await cdp.send("Page.createIsolatedWorld",
          { frameId: rec.targetId, worldName: "__othermouse_cursor__" }, rec.sessionId);
        await cdp.send("Runtime.evaluate", { contextId: executionContextId, expression: this.pointerSource }, rec.sessionId);
        rec.pointerContext = executionContextId;
      }
      let config = {};
      try { config = JSON.parse(readFileSync(join(homedir(), ".tcu/config.json"), "utf8")); } catch {}
      const colors = cursorColors(config);
      const paint = { front: colors.cursorColor, trail: colors.trailColor, enabled: colors.cursorEnabled };
      await this.pointerCommand(rec, 'move(' + p.x + ',' + p.y + ',' + JSON.stringify(paint) + ',' + this.visible + ')');
    })().catch(() => { rec.pointerContext = undefined; });
  }

  async allowDownload(p: SessionParams & { tabId: string }) {
    this.grants.set(p.tabId, Date.now() + 10_000); // single-use, 10 s
    return {};
  }

  async turnEnded(p: { session_id: string; turn_id: string }) {
    if (!this.cdp) return {};
    for (const rec of [...this.tabs.values()]) {
      if (rec.ownerSession === p.session_id || rec.claimedBy === p.session_id) {
        await rec.pointer;
        await this.pointerCommand(rec, "cleanup()");
      }
      if (this.key === "dot") {
        if (rec.claimedBy === p.session_id) rec.claimedBy = undefined;
        continue;
      }
      if (rec.ownerSession !== p.session_id) continue;
      if (rec.mark === "handoff") { rec.mark = undefined; continue; }
      if (rec.mark === "deliverable") { rec.ownerSession = ""; continue; } // released, stays open
      await this.cdp.send("Target.closeTarget", { targetId: rec.targetId }).catch(() => {});
      this.forgetTab(rec.id);
    }
    this.grants.clear();
    return {};
  }

  async ping() {
    return "pong" as const;
  }

  onEvent(listener: (event: BackendEvent) => void) {
    this.eventListeners.add(listener);
    return () => { this.eventListeners.delete(listener); };
  }

  onClose(listener: () => void) {
    this.closeListeners.add(listener);
    return () => { this.closeListeners.delete(listener); };
  }

  close() {
    this.cdp?.close();
    const proc = this.proc;
    this.proc = undefined;
    if (!proc) return;
    for (const s of proc.stdio) s?.destroy();
    if (proc.exitCode === null) proc.kill("SIGTERM");
    proc.unref();
  }
}
