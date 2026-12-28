// Browser service: runs in the trusted host, answers the kernel client's
// `setup` / `execute` RPCs, owns backends, tabs, permissions, docs gating, after-code hooks and turn end.
import { randomUUID } from "node:crypto";
import { readFileSync, mkdirSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { ManagedChromium, type ManagedChromiumOptions } from "./backends/chromium.js";
import { discoverSockets } from "./backends/socket.js";
import type { Backend, BackendEvent, BackendInfo, SessionParams } from "./backends/types.js";
import { apiReference, apiSupport, DISABLED_MEMBER_IDS, manifest, memberSupported } from "./manifest.js";
import { SitePermissions } from "./permissions.js";
import { TabController, TabError } from "./tab.js";
import { Playwright } from "./playwright.js";
import { McpAppsBackend } from "./backends/mcpapps/index.js";

export interface ExecContext {
  execId: string;
  requestMeta: unknown;
  turn: { sessionId: string; turnId: string };
  write(text: string, itemId?: string): void;
  emitImage(bytes: Uint8Array, mimeType: string): void;
  setResponseMeta(meta: Record<string, unknown>): void;
  signal: AbortSignal;
}


export interface HostService {
  handleRpc(req: any, ctx: ExecContext): Promise<unknown>;
  afterExec?(ctx: ExecContext): Promise<void>;
  turnEnded?(t: { sessionId: string; turnId: string }): Promise<void>;
  classifyError?(err: unknown): string | undefined;
}

interface PreviewTab {
  ticket: string;
  browser: BrowserEntry;
  tabId: string;
  turn: ExecContext["turn"];
}

export interface BrowserServiceOptions {
  /** Local viewer only. Tickets never enter the kernel or tool response. */
  viewer?: {
    enabled(): boolean;
    send(frame: { ticket: string; name: string; data?: string }, turn: ExecContext["turn"]): Promise<void>;
  };
  /** Base for ~/.tcu/browser (tests pass a temp dir). */
  homeDir?: string;
  /** Managed Chromium (`iab`); false disables it. */
  chromium?: Omit<ManagedChromiumOptions, "type"> | false;
  /** Extra in-process backends (mcpapps, tests). */
  backends?: Backend[];
  /** Scan the socket directory for extension backends (default true). */
  discoverSockets?: boolean;
  /** In-process mcpapps backend (default on when listed in TCU_BROWSER_BACKENDS). */
  mcpapps?: false;
}

interface BrowserEntry { id: string; backend: Backend; info: BackendInfo }
interface DownloadRec { id: string; tabKey: string; filename?: string; url: string; status: string; waiters: ((v: string | null) => void)[] }
interface DocEntry { name: string; mode: "included" | "lookup" | "model"; summary?: string;
  when?: { browserTypes?: string[]; requiredApiMembers?: string[]; requiredTabCapabilities?: string[]; requiredBrowserCapabilities?: string[] }; requiredFor?: string[] }

const DOCS_DIR = fileURLToPath(new URL("../docs/", import.meta.url));
const MUTATING = /^(close_tab|create_tab|cua_|dom_cua_(click|double_click|keypress|scroll|type)|navigate_|playwright_locator_(click|dblclick|fill|press|press_sequentially|set_checked|select_option)|playwright_file_chooser_set_files|tab_ax_action|tab_handle_js_dialog)/;
const UNSUPPORTED = new Set(["tab_siwc_detect", "tab_siwc_authenticate", "tab_bot_detection_report", "tab_content_export", "tabs_content",
  "tab_manual_handoff_request", "tab_browser_auth_handoff", "browser_user_get_tab_context"]);
const FAMILIES = new Set(["firefox", "chrome", "chrome-beta", "chrome-canary", "edge", "brave", "chromium", "vivaldi", "opera", "arc"]);
// Raw CDP redirections.
const CDP_REDIRECT: Record<string, string> = {
  "Page.navigate": "Use tab.goto(url) instead.",
  "Page.reload": "Use tab.reload() instead.",
  "Page.navigateToHistoryEntry": "Use tab.back() or tab.forward() instead.",
  "DOM.setFileInputFiles": 'Use tab.playwright.waitForEvent("filechooser") and setFiles() instead.',
  "Input.dispatchKeyEvent": "Use tab.typeText / tab.pressKey (tab.ax input) instead.",
  "Input.insertText": "Use tab.typeText or tab.paste instead.",
  "Input.dispatchMouseEvent": "Use tab.click / tab.drag / tab.scroll (tab.ax input) instead.",
  "Page.handleJavaScriptDialog": "Use tab.getJsDialog() and accept()/dismiss() instead.",
  "Browser.close": "Closing the browser is not allowed.",
  "Target.closeTarget": "Use tab.close() instead.",
  "Target.createTarget": "Use browser.tabs.new() instead.",
  "Target.attachToTarget": "Attaching to other targets is not allowed.",
  "Target.exposeDevToolsProtocol": "Exposing the DevTools protocol is not allowed.",
  "Browser.setDownloadBehavior": 'Use tab.playwright.waitForEvent("download") instead.',
};

export class BrowserService implements HostService {
  private readonly dir: string;
  private readonly permissions: SitePermissions;
  private readonly inProcess: Backend[] = [];
  private browsers = new Map<string, BrowserEntry>();
  private discovered = 0;
  private tabs = new Map<string, TabController>(); // `${browserId}|${tabId}`
  private numericIds = new Map<string, number>();
  private nextNumeric = 1_000_000;
  private turn: { sessionId: string; turnId: string } = { sessionId: "default", turnId: "t0" };
  private touched = new Map<string, Set<string>>(); // `${session}|${turn}` → browser ids
  private docsRead = new Map<string, Set<string>>(); // session → doc names
  private setupParams = new Map<string, { undocumentedApiMembers: string[]; excludedDocumentation: string[] }>();
  private downloads = new Map<string, DownloadRec>();
  private downloadWaiters = new Map<string, ((id: string) => void)[]>(); // tabKey → waiters for next download
  private clipboard: { entries: { mimeType: string; text?: string; base64?: string }[]; presentationStyle?: string }[] = [];
  private notifications: string[] = [];
  private lastMutated?: string;
  private previews = new Map<string, PreviewTab>();
  private dirtyPreviews = new Set<string>();
  private lastUsedBrowser?: string;
  private playwright = new Map<string, Playwright>();

  constructor(private readonly opts: BrowserServiceOptions = {}) {
    this.dir = join(opts.homeDir ?? homedir(), ".tcu", "browser");
    this.permissions = new SitePermissions(this.dir);
    if (opts.chromium !== false) {
      const enabled = (process.env.TCU_BROWSER_BACKENDS ?? "iab,extension,mcpapps").split(",");
      if (enabled.includes("iab")) {
        this.inProcess.push(new ManagedChromium({ userDataDir: join(this.dir, "profiles", "iab"), downloadDir: join(this.dir, "downloads"), ...(opts.chromium ?? {}) }));
        if (process.env.TCU_BROWSER_DOT === "1")
          this.inProcess.push(new ManagedChromium({ userDataDir: join(this.dir, "profiles", "iab"), ...(opts.chromium ?? {}), type: "dot" }));
      }
    }
    if (opts.mcpapps !== false && (process.env.TCU_BROWSER_BACKENDS ?? "iab,extension,mcpapps").split(",").includes("mcpapps")) {
      this.mcpapps = new McpAppsBackend({ userDataDir: join(this.dir, "profiles", "mcpapps"), ...(opts.chromium || {}) });
      this.inProcess.push(this.mcpapps);
    }
    this.inProcess.push(...(opts.backends ?? []));
  }

  private mcpapps?: McpAppsBackend;

  /** `tcu mcpapps open` via the host control socket. */
  async mcpappsOpen(params: { url: string; title?: string }) {
    if (!this.mcpapps) throw new Error("mcpapps is not enabled (TCU_BROWSER_BACKENDS)");
    return this.mcpapps.open(params.url, params.title);
  }

  // ---- HostService ---------------------------------------------------------------------------------------------

  async handleRpc(req: { method: string; params?: any }, ctx: ExecContext): Promise<unknown> {
    this.turn = ctx.turn;
    if (req.method === "setup") return this.setup(req.params ?? {});
    if (req.method === "execute") return this.execute(req.params ?? {}, ctx);
    throw new Error(`Unknown browser method: ${req.method}`);
  }

  classifyError() { return "browser_error"; }

  async afterExec(ctx: ExecContext) {
    if (this.notifications.length) {
      ctx.write(`Browser notifications:\n\n${this.notifications.join("\n")}`, "browser.notifications");
      this.notifications = [];
    }
    const key = this.lastMutated;
    this.lastMutated = undefined;
    const tab = key ? this.tabs.get(key) : undefined;
    const pending = [...this.dirtyPreviews].slice(-12);
    this.dirtyPreviews.clear();
    const viewer = this.opts.viewer;
    const enabled = pending.length > 0 && !ctx.signal.aborted && viewer?.enabled();
    let shot: string | undefined;
    let shotURL: string | undefined;
    if (tab && !tab.closed) {
      try {
        const preview = enabled && key ? this.previews.get(key) : undefined;
        if (preview) {
          const { browser, turn, tabId } = preview;
          const committed = await browser.backend.getCommittedTabUrl({ ...this.params(turn), tabId }).catch(() => undefined);
          shotURL = committed?.url;
        }
        shot = await Promise.race([tab.viewportScreenshot(), new Promise<never>((_, r) => setTimeout(() => r(new Error("timeout")), 10_000))]);
        const tabs = [...this.tabs.entries()].filter(([, t]) => !t.closed).map(([k, t]) => ({ browserId: k.split("|")[0], id: t.ctx.tabId, title: t.title, url: t.url }));
        ctx.setResponseMeta({ "tcu/browser": { tabs, screenshot: { tabId: tab.ctx.tabId, mimeType: "image/jpeg", data: shot } } });
      } catch { /* UI-only; never fails the call */ }
    }
    if (!enabled || !viewer) return;
    // Keep action order so the most recently used tab appears on top.
    for (const id of pending) {
      const preview = this.previews.get(id);
      if (!preview || preview.turn.turnId !== ctx.turn.turnId || preview.turn.sessionId !== ctx.turn.sessionId) continue;
      try {
        const { browser: b, tabId, ticket, turn } = preview;
        const params = this.params(turn);
        const { tabs } = await b.backend.getTabs(params);
        const target = tabs.find((t) => t.id === tabId);
        if (!target?.url || !/^https?:/i.test(target.url)) continue;
        this.permissions.check(target.url);
        let data = id === key && target.url === shotURL ? shot : undefined;
        if (b.info.family === "firefox") {
          const result = await b.backend.executeUnhandledCommand({ ...params, capability: "firefox", command: "tab_screenshot",
            args: { tab_id: tabId, expectedURL: target.url, denied: this.permissions.config().origins.denied } }) as { data: string };
          data = result.data;
        } else if (id !== key) {
          data = await this.tabs.get(id)?.viewportScreenshot();
        }
        if (!data || data.length > 6_500_000 || ctx.signal.aborted || this.previews.get(id) !== preview) continue;
        const { url } = await b.backend.getCommittedTabUrl({ ...params, tabId });
        if (url !== target.url || this.previews.get(id) !== preview || ctx.signal.aborted) continue;
        this.permissions.check(url);
        const browserName = b.info.name.replace(/ \(Default\)$/, "");
        const name = browserName + " · " + (target.title || new URL(url).hostname);
        await viewer.send({ ticket, name, data }, turn);
      } catch { /* A closed tab or unavailable viewer must never fail an action. */ }
    }
  }

  private async retirePreview(key: string) {
    const previous = this.previews.get(key);
    this.dirtyPreviews.delete(key);
    this.previews.delete(key);
    if (!previous || !this.opts.viewer) return;
    await this.opts.viewer.send({ ticket: previous.ticket, name: previous.browser.info.name }, previous.turn).catch(() => {});
  }

  private async trackPreview(b: BrowserEntry, tabId: string, turn: ExecContext["turn"], closed: boolean) {
    const viewer = this.opts.viewer;
    if (!viewer || !["iab", "extension", "dot"].includes(b.info.type)) return;
    const key = this.tabKey(b.id, tabId);
    if (closed) return this.retirePreview(key);
    const previous = this.previews.get(key);
    this.dirtyPreviews.delete(key);
    if (viewer.enabled()) {
      const ticket = previous?.turn.sessionId === turn.sessionId && previous.turn.turnId === turn.turnId ? previous.ticket : randomUUID();
      this.previews.set(key, { ticket, browser: b, tabId, turn });
      this.dirtyPreviews.add(key);
    }
  }

  /** Only the host control socket exposes this action. */
  async revealPreview(ticket: string) {
    const entry = [...this.previews.values()].find((p) => p.ticket === ticket);
    if (!entry) throw new Error("This preview has ended.");
    const { browser: b, tabId, turn } = entry;
    const params = this.params(turn);
    const { tabs } = await b.backend.getTabs(params);
    if (!tabs.some((t) => t.id === tabId) || this.previews.get(this.tabKey(b.id, tabId)) !== entry)
      throw new Error("This tab is no longer available.");
    await b.backend.executeUnhandledCommand({ ...params, capability: "viewer", command: "reveal", args: { tabId } });
    // Preserve a tab the user brought forward through end-of-turn cleanup.
    await b.backend.markTab({ ...params, tabId, status: "deliverable" });
  }

  async turnEnded(t: { sessionId: string; turnId: string }) {
    for (const [id, p] of this.previews) {
      if (p.turn.sessionId === t.sessionId && p.turn.turnId === t.turnId) {
        this.previews.delete(id);
        this.dirtyPreviews.delete(id);
      }
    }
    const key = `${t.sessionId}|${t.turnId}`;
    const browsers = this.touched.get(key) ?? new Set();
    this.touched.delete(key);
    await Promise.all([...browsers].map(async (id) => {
      const b = this.browsers.get(id);
      if (!b) return;
      await Promise.race([b.backend.turnEnded({ session_id: t.sessionId, turn_id: t.turnId }), new Promise((r) => setTimeout(r, 4000))]).catch(() => {});
      // Drop controllers for tabs the backend closed.
      const live = new Set((await b.backend.getTabs(this.params(t)).catch(() => ({ tabs: [] }))).tabs.map((x) => x.id));
      for (const [k, tab] of this.tabs) if (k.startsWith(`${id}|`) && !live.has(tab.ctx.tabId)) { tab.closed = true; this.tabs.delete(k); }
    }));
  }

  close() {
    for (const b of this.inProcess) b.close();
    for (const b of this.browsers.values()) if (!this.inProcess.includes(b.backend)) b.backend.close();
  }

  // ---- setup / docs ---------------------------------------------------------------------------------------------

  private setup(p: { environment?: string; undocumentedApiMembers?: string[]; excludedDocumentation?: string[] }) {
    if (p.environment !== undefined && !["desktop"].includes(p.environment)) throw new Error("Invalid TCU_BROWSER_ENV");
    this.setupParams.set(this.turn.sessionId, { undocumentedApiMembers: p.undocumentedApiMembers ?? [], excludedDocumentation: p.excludedDocumentation ?? [] });
    return { apiManifest: manifest(), disabledMemberIds: DISABLED_MEMBER_IDS };
  }

  private docs(): DocEntry[] {
    return JSON.parse(readFileSync(join(DOCS_DIR, "documents.json"), "utf8"));
  }

  private readDoc(name: string): string {
    if (!/^[\w-]+$/.test(name) || !this.docs().some((d) => d.name === name)) throw new Error(`Documentation not found: ${name}`);
    return readFileSync(join(DOCS_DIR, `${name}.md`), "utf8").trimEnd();
  }

  private browserDocumentation(b: BrowserEntry): string {
    const sp = this.setupParams.get(this.turn.sessionId) ?? { undocumentedApiMembers: [], excludedDocumentation: [] };
    const applies = (d: DocEntry) => {
      if (b.info.family === "firefox" && ["browser-basics", "tab-claiming-chrome", "dialogs-files-downloads", "playwright"].includes(d.name)) return false;
      if (d.name === "firefox" && b.info.family !== "firefox") return false;
      const w = d.when;
      if (!w) return true;
      if (w.browserTypes && !w.browserTypes.includes(b.info.type)) return false;
      if (w.requiredApiMembers && !w.requiredApiMembers.every((m) => memberSupported(m, b.info))) return false;
      if (w.requiredTabCapabilities && !w.requiredTabCapabilities.every((c) => b.info.capabilities.tab.includes(c))) return false;
      if (w.requiredBrowserCapabilities && !w.requiredBrowserCapabilities.every((c) => b.info.capabilities.browser.includes(c))) return false;
      return true;
    };
    const docs = this.docs().filter((d) => applies(d) && !sp.excludedDocumentation.includes(d.name));
    const parts = docs.filter((d) => d.mode === "included").map((d) => this.readDoc(d.name));
    const lookups = docs.filter((d) => d.mode === "lookup");
    if (lookups.length) parts.push(`## More guides\n\nRead with \`await agent.documentation.get(name)\` when relevant:\n${lookups.map((d) => `- \`${d.name}\`: ${d.summary}`).join("\n")}`);
    parts.push(`## API reference (${b.info.name})\n\n\`\`\`ts\n${apiReference(b.info, sp.undocumentedApiMembers)}\n\`\`\``);
    return parts.join("\n\n");
  }

  private assertDocsRead(type: string) {
    const read = this.docsRead.get(this.turn.sessionId) ?? new Set();
    for (const d of this.docs()) {
      if (d.requiredFor?.includes(type) && !read.has(d.name))
        throw new Error(`Required documentation has not been read: "${d.name}". Read the instructions with await agent.documentation.get("${d.name}")`);
    }
  }

  // ---- browsers -------------------------------------------------------------------------------------------------

  private params(t = this.turn): SessionParams {
    return { session_id: t.sessionId, turn_id: t.turnId, session_context: "live" };
  }

  private async refreshBrowsers(force = false) {
    if (!force && Date.now() - this.discovered < 2000 && this.browsers.size) return;
    this.discovered = Date.now();
    const next = new Map<string, BrowserEntry>();
    const allowed = (process.env.TCU_BROWSER_BACKENDS ?? "iab,extension,mcpapps").split(",");
    for (const backend of this.inProcess) {
      const info = await backend.getInfo();
      if (info.type === "iab" && info.metadata) info.metadata.sessionId = this.turn.sessionId;
      next.set(backend.key, this.browsers.get(backend.key) ?? this.wire({ id: backend.key, backend, info }));
      next.get(backend.key)!.info = info;
    }
    if (this.opts.discoverSockets !== false) {
      const paths = process.env.TCU_BROWSER_BACKEND_PATHS?.split(":").filter(Boolean);
      const known = new Map([...this.browsers.values()].map((b) => [b.backend.key, b]));
      const found = await discoverSockets(paths ?? { dir: join(this.dir, "sockets") });
      for (const { backend, info } of found) {
        if (!allowed.includes(info.type)) { backend.close(); continue; }
        const prev = known.get(backend.key);
        if (prev) { backend.close(); next.set(prev.id, prev); continue; }
        const id = info.metadata?.extensionInstanceId ?? backend.key.replace(/^.*\/|\.sock$/g, "");
        next.set(id, this.wire({ id, backend, info }));
      }
    }
    for (const [id, b] of this.browsers) if (!next.has(id) && !this.inProcess.includes(b.backend)) b.backend.close();
    this.browsers = next;
  }

  private wire(b: BrowserEntry): BrowserEntry {
    b.backend.onEvent((e) => this.onBackendEvent(b, e));
    b.backend.onClose(() => {
      for (const [key, entry] of this.previews) if (entry.browser === b) void this.retirePreview(key);
      for (const [k, t] of this.tabs) if (k.startsWith(`${b.id}|`)) { t.closed = true; this.tabs.delete(k); }
      if (!this.inProcess.includes(b.backend)) this.browsers.delete(b.id);
    });
    return b;
  }

  private onBackendEvent(b: BrowserEntry, e: BackendEvent) {
    switch (e.method) {
      case "onCDPEvent": {
        const t = this.tabs.get(`${b.id}|${e.params.source.tabId}`);
        t?.onEvent(e.params.method, e.params.params, e.params.source.sessionId);
        break;
      }
      case "onCDPDetach": {
        const k = `${b.id}|${e.params.tabId}`;
        const t = this.tabs.get(k);
        if (e.params.reason === "target_closed") void this.retirePreview(k);
        if (t && e.params.reason === "target_closed") { t.closed = true; this.tabs.delete(k); }
        break;
      }
      case "onDownloadChange": {
        const p = e.params;
        let rec = this.downloads.get(p.id);
        if (!rec) {
          const tabKey = [...this.downloadWaiters.keys()][0];
          if (!tabKey) return;
          rec = { id: p.id, tabKey, url: p.url, status: p.status, waiters: [] };
          this.downloads.set(p.id, rec);
          const ws = this.downloadWaiters.get(tabKey)!;
          ws.shift()?.(p.id);
          if (!ws.length) this.downloadWaiters.delete(tabKey);
        }
        rec.status = p.status;
        if (p.status === "complete") { rec.filename = p.filename; for (const w of rec.waiters.splice(0)) w(p.filename); }
        else if (p.status === "interrupted" || p.status === "cancelled") for (const w of rec.waiters.splice(0)) w(null);
        break;
      }
      case "onPageEvent": {
        if (e.params.type === "closed") void this.retirePreview(this.tabKey(b.id, e.params.tabId));
        const m = /^popup:(.*)$/.exec(e.params.type);
        if (m) this.notifications.push(`Tab ${e.params.tabId} was opened by tab ${m[1]} and is now controlled by you (browser ${b.id}).`);
        break;
      }
    }
  }

  private async browser(id: string): Promise<BrowserEntry> {
    await this.refreshBrowsers();
    let b = this.resolveBrowser(id);
    if (!b) { await this.refreshBrowsers(true); b = this.resolveBrowser(id); }
    if (!b) throw new Error(`Browser ${id} is not available.`);
    this.lastUsedBrowser = b.id;
    const key = `${this.turn.sessionId}|${this.turn.turnId}`;
    if (!this.touched.has(key)) this.touched.set(key, new Set());
    this.touched.get(key)!.add(b.id);
    return b;
  }

  private resolveBrowser(id: string): BrowserEntry | undefined {
    const all = [...this.browsers.values()];
    if (id === "dot") return all.find((b) => b.info.type === "dot");
    if (["extension", "iab", "cdp", "mcpapps"].includes(id)) return all.find((b) => b.info.type === id);
    if (FAMILIES.has(id)) return all.find((b) => b.info.type === "extension" && b.info.family === id);
    return this.browsers.get(id) ?? all.find((b) => b.info.metadata?.extensionInstanceId === id || b.info.metadata?.sessionId === id);
  }

  private browserInfo(b: BrowserEntry) {
    const i = b.info;
    return { id: b.id, name: i.name, type: i.type === "dot" ? "iab" : i.type, ...(i.family ? { family: i.family } : {}),
      ...(i.profileName ? { profileName: i.profileName } : {}), ...(i.metadata ? { metadata: i.metadata } : {}) };
  }

  private async defaultBrowser(): Promise<BrowserEntry> {
    await this.refreshBrowsers();
    const all = [...this.browsers.values()].filter((b) => b.info.type !== "mcpapps" && b.info.type !== "dot");
    const b = (this.lastUsedBrowser && this.browsers.get(this.lastUsedBrowser)) || all.find((x) => x.info.type === "iab") || all[0];
    if (!b) throw new Error("No browser is available.");
    return this.browser(b.id);
  }

  // ---- tabs -------------------------------------------------------------------------------------------------------

  private tabKey(browserId: string, tabId: string) { return `${browserId}|${tabId}`; }

  private controller(b: BrowserEntry, tabId: string): TabController {
    const key = this.tabKey(b.id, tabId);
    let t = this.tabs.get(key);
    if (!t) {
      let numericId = this.numericIds.get(key);
      if (numericId === undefined) {
        numericId = /^\d{1,9}$/.test(tabId) ? Number(tabId) : this.nextNumeric++;
        this.numericIds.set(key, numericId);
      }
      t = new TabController({
        backend: b.backend, browserId: b.id, tabId, numericId,
        params: () => this.params(),
        checkOrigin: async (url) => this.permissions.check(url),
        moveMouse: (x, y) => b.backend.moveMouse({ ...this.params(), tabId, x, y }),
      });
      this.tabs.set(key, t);
    }
    return t;
  }

  private async tab(p: { browser_id: string; tab_id: string }, opts: { observe?: boolean } = {}): Promise<{ b: BrowserEntry; t: TabController }> {
    const b = await this.browser(p.browser_id);
    const t = this.controller(b, p.tab_id);
    await t.attach().catch((e) => {
      this.tabs.delete(this.tabKey(b.id, p.tab_id));
      throw new Error(`Tab ${p.tab_id} not found in browser ${b.id}: ${(e as Error).message}`);
    });
    if (opts.observe !== false) {
      const url = t.url ?? (await b.backend.getCommittedTabUrl({ ...this.params(), tabId: p.tab_id })).url;
      if (/^chrome:\/\/newtab\/?$/.test(url) || url.startsWith("chrome-search://")) throw new Error("New tab pages cannot be read.");
      this.permissions.check(url);
    }
    return { b, t };
  }

  private pw(t: TabController): Playwright {
    const key = this.tabKey(t.ctx.browserId, t.ctx.tabId);
    let p = this.playwright.get(key);
    if (!p) { p = new Playwright(t); this.playwright.set(key, p); }
    return p;
  }

  // ---- execute ----------------------------------------------------------------------------------------------------

  private async execute(p: any, ctx: ExecContext): Promise<unknown> {
    const type: string = p.type;
    if (typeof type !== "string") throw new Error("Missing command type");
    this.assertDocsRead(type);
    if (UNSUPPORTED.has(type)) throw new Error(`${type} is not supported by Other Mouse.`);
    const result = await this.run(type, p, ctx);
    if (MUTATING.test(type) && p.browser_id && p.tab_id) {
      const b = this.resolveBrowser(p.browser_id);
      if (type !== "close_tab") this.lastMutated = this.tabKey(b?.id ?? p.browser_id, p.tab_id);
      if (b && this.opts.viewer) await this.trackPreview(b, p.tab_id, ctx.turn, type === "close_tab");
    }
    return result ?? {};
  }

  private async run(type: string, p: any, ctx: ExecContext): Promise<unknown> {
    const P = () => this.params();
    if (p.browser_id && p.tab_id && (type.startsWith("playwright_") || type.startsWith("navigate_tab_") ||
      type === "tab_screenshot" || type === "close_tab")) {
      const b = await this.browser(p.browser_id);
      if (b.info.family === "firefox") {
        if (type === "navigate_tab_url") this.permissions.check(p.url);
        const { url } = await b.backend.getCommittedTabUrl({ ...P(), tabId: p.tab_id });
        if (type !== "close_tab") this.permissions.check(url);
        return b.backend.executeUnhandledCommand({ ...P(), capability: "firefox", command: type,
          args: { ...p, expectedURL: url, denied: this.permissions.config().origins.denied } });
      }
    }
    switch (type) {
      // Browsers
      case "list_browsers":
        await this.refreshBrowsers(true);
        return [...this.browsers.values()].map((b) => this.browserInfo(b));
      case "get_browser": {
        const b = await this.browser(p.id);
        return { ...this.browserInfo(b), apiSupport: apiSupport(b.info), capabilities: b.info.capabilities };
      }
      case "get_default_browser":
      case "get_browser_for_url": {
        const b = await this.defaultBrowser();
        return { ...this.browserInfo(b), apiSupport: apiSupport(b.info), capabilities: b.info.capabilities };
      }
      case "get_documentation": {
        const text = this.readDoc(p.name);
        if (!this.docsRead.has(this.turn.sessionId)) this.docsRead.set(this.turn.sessionId, new Set());
        this.docsRead.get(this.turn.sessionId)!.add(p.name);
        return text;
      }
      case "get_browser_documentation":
        return this.browserDocumentation(await this.browser(p.browser_id));
      case "runtime_config":
        await this.browser(p.browser_id);
        return {};
      case "name_session": {
        const b = await this.browser(p.browser_id);
        await b.backend.nameSession({ ...P(), name: p.name });
        return {};
      }

      // Tabs
      case "list_tabs": {
        const b = await this.browser(p.browser_id);
        return { tabs: (await b.backend.getTabs(P())).tabs };
      }
      case "selected_tab": {
        const b = await this.browser(p.browser_id);
        const tabs = (await b.backend.getTabs(P())).tabs;
        return tabs.length ? { id: tabs.at(-1)!.id } : {};
      }
      case "create_tab": {
        const b = await this.browser(p.browser_id);
        const { id } = await b.backend.createTab(P());
        if (b.info.family !== "firefox") this.controller(b, id);
        return { id };
      }
      case "get_tab": {
        const b = await this.browser(p.browser_id);
        const tabs = (await b.backend.getTabs(P())).tabs;
        const info = tabs.find((x) => x.id === p.tab_id || x.providerTabId === p.tab_id);
        if (!info) throw new Error(`Tab ${p.tab_id} not found in browser ${b.id}.`);
        return { id: info.id, ...(info.title !== undefined ? { title: info.title } : {}), ...(info.url !== undefined ? { url: info.url } : {}) };
      }
      case "close_tab": {
        const { b, t } = await this.tab(p, { observe: false });
        await t.cdp("Page.close").catch(() => t.cdp("Target.closeTarget", {}));
        t.closed = true;
        this.tabs.delete(this.tabKey(b.id, p.tab_id));
        return {};
      }
      case "mark_tab": {
        const b = await this.browser(p.browser_id);
        await b.backend.markTab({ ...P(), tabId: p.tab_id, status: p.status });
        return {};
      }
      case "navigate_tab_url": return this.navigate(p);
      case "navigate_tab_back":
      case "navigate_tab_forward": {
        const { t } = await this.tab(p);
        const h = await t.cdp("Page.getNavigationHistory");
        const entry = h.entries[h.currentIndex + (type === "navigate_tab_back" ? -1 : 1)];
        if (!entry) return {};
        this.permissions.check(entry.url);
        const before = t.navState().navRevision;
        await t.cdp("Page.navigateToHistoryEntry", { entryId: entry.id });
        await t.waitForNewDocument(before, undefined, 10_000).catch(() => {}); // same-document history entries never commit a new document
        return {};
      }
      case "navigate_tab_reload": {
        const { t } = await this.tab(p);
        const before = t.navState().navRevision;
        await t.cdp("Page.reload", {});
        await t.waitForNewDocument(before, undefined);
        return {};
      }

      // User tabs / history
      case "browser_user_open_tabs": {
        const b = await this.browser(p.browser_id);
        return { tabs: (await b.backend.getUserTabs(P())).tabs };
      }
      case "browser_user_claim_tab": {
        const b = await this.browser(p.browser_id);
        const r = await b.backend.claimUserTab({ ...P(), tabId: p.tab_id });
        if (b.info.family !== "firefox") this.controller(b, r.id);
        return r;
      }
      case "browser_user_history": {
        const b = await this.browser(p.browser_id);
        return b.backend.getUserHistory({ ...P(), queries: p.queries, limit: p.limit, from: p.from, to: p.to });
      }

      // AX
      case "tab_ax_get_state": {
        const { t } = await this.tab(p);
        return t.axGet(p.content, Boolean(p.disable_diffing), ctx);
      }
      case "tab_ax_action": {
        const { t } = await this.tab(p);
        await t.action(p.action, ctx);
        return {};
      }

      // Misc tab
      case "tab_screenshot": {
        const { t } = await this.tab(p);
        return { data: await t.screenshot(p) };
      }
      case "tab_get_js_dialog": {
        const { t } = await this.tab(p, { observe: false });
        return { dialog: t.currentDialog() };
      }
      case "tab_handle_js_dialog": {
        const { t } = await this.tab(p, { observe: false });
        await t.handleDialog(p.dialog_id, p.action, p.prompt_text);
        return {};
      }
      case "tab_clipboard_read_text": {
        await this.tab(p, { observe: false });
        const item = this.clipboard.find((i) => i.entries.some((e) => e.mimeType === "text/plain"));
        return { text: item?.entries.find((e) => e.mimeType === "text/plain")?.text ?? "" };
      }
      case "tab_clipboard_write_text":
        await this.tab(p, { observe: false });
        this.clipboard = [{ entries: [{ mimeType: "text/plain", text: p.text }] }];
        return {};
      case "tab_clipboard_read":
        await this.tab(p, { observe: false });
        return { items: this.clipboard };
      case "tab_clipboard_write":
        await this.tab(p, { observe: false });
        this.clipboard = p.items;
        return {};
      case "tab_dev_logs": {
        const { t } = await this.tab(p, { observe: false });
        let logs = t.logs.slice();
        if (p.levels) { const lv = (p.levels as string[]).map((l) => (l === "warning" ? "warn" : l)); logs = logs.filter((l) => lv.includes(l.level)); }
        if (p.filter) logs = logs.filter((l) => l.message.includes(p.filter));
        if (p.limit) logs = logs.slice(-p.limit);
        return logs;
      }
      case "tab_content_export_youtube_transcript":
      case "tab_content_export_gsuite":
        return this.exportContent(type, p);

      // Pixel input
      case "cua_click": case "cua_double_click": case "cua_drag": case "cua_keypress": case "cua_move": case "cua_scroll": case "cua_type": {
        const { t } = await this.tab(p);
        await t.pixel(type.slice(4), p);
        return {};
      }
      case "cua_download_media":
      case "dom_cua_download_media":
      case "dom_cua_get_visible_dom": case "dom_cua_click": case "dom_cua_double_click": case "dom_cua_keypress": case "dom_cua_scroll": case "dom_cua_type":
        return this.domCua(type, p);

      // Playwright
      case "playwright_wait_for_timeout":
        await this.tab(p, { observe: false });
        await sleep(p.timeout_ms);
        return {};
      case "playwright_wait_for_load_state": {
        const { t } = await this.tab(p, { observe: false });
        await t.waitForLoadState(p.state ?? "load", p.timeout_ms ?? 30_000);
        return {};
      }
      case "playwright_wait_for_url": {
        const { t } = await this.tab(p, { observe: false });
        return this.pw(t).waitForUrl(p.url, p.wait_until, p.timeout_ms ?? 30_000);
      }
      case "playwright_wait_for_file_chooser": {
        const { t } = await this.tab(p, { observe: false });
        return t.waitForFileChooser(p.timeout_ms ?? 30_000);
      }
      case "playwright_file_chooser_set_files": {
        const { t } = await this.tab(p);
        await t.setFiles(p.file_chooser_id, p.files);
        return {};
      }
      case "playwright_wait_for_download": {
        const { b } = await this.tab(p);
        const key = this.tabKey(b.id, p.tab_id);
        await b.backend.allowDownload({ ...P(), tabId: p.tab_id });
        const id = await new Promise<string>((resolve, reject) => {
          const timer = setTimeout(() => {
            const ws = this.downloadWaiters.get(key) ?? [];
            this.downloadWaiters.set(key, ws.filter((w) => w !== done));
            reject(new Error(`Timeout ${p.timeout_ms ?? 30_000}ms exceeded while waiting for event "download"`));
          }, p.timeout_ms ?? 30_000);
          const done = (v: string) => { clearTimeout(timer); resolve(v); };
          if (!this.downloadWaiters.has(key)) this.downloadWaiters.set(key, []);
          this.downloadWaiters.get(key)!.push(done);
        });
        return { download_id: id };
      }
      case "playwright_download_path": {
        await this.tab(p, { observe: false });
        const rec = this.downloads.get(p.download_id);
        if (!rec) throw new Error(`Download ${p.download_id} not found.`);
        if (rec.status === "complete") return { path: rec.filename ?? null };
        if (rec.status === "interrupted" || rec.status === "cancelled") return { path: null };
        const path = await new Promise<string | null>((resolve) => {
          const t = setTimeout(() => resolve(null), p.timeout_ms ?? 120_000);
          rec.waiters.push((v) => { clearTimeout(t); resolve(v); });
        });
        return { path };
      }
      default:
        if (type.startsWith("playwright_")) {
          const { t } = await this.tab(p);
          return this.pw(t).command(type, p);
        }
    }

    // Capabilities
    switch (type) {
      case "tab_cdp_call": {
        const { t } = await this.tab(p);
        const redirect = CDP_REDIRECT[p.method];
        if (redirect) throw new Error(redirect);
        if (!this.permissions.config().fullCdpAccessEnabled && /^(Browser|Target|SystemInfo|Storage)\./.test(p.method) && p.method !== "Target.setAutoAttach")
          throw new Error(`${p.method} requires full CDP access, which is off. Enable fullCdpAccessEnabled in ~/.tcu/browser/config.json.`);
        const sessionId = p.target?.sessionId;
        return t.cdp(p.method, p.params ?? {}, sessionId);
      }
      case "tab_cdp_events": {
        const { t } = await this.tab(p);
        return t.events(p.after_sequence ?? 0, p.methods, p.limit ?? 100, p.timeout_ms ?? 0);
      }
      case "webmcp_list_tools":
        await this.tab(p);
        return { tools: [] };
      case "webmcp_invoke_tool":
        await this.tab(p);
        throw new Error(`WebMCP tool ${p.tool_name} is not available on this page.`);
      case "tab_page_assets_list": {
        const { t } = await this.tab(p);
        const r = await t.cdp("Page.getResourceTree");
        const assets: { url: string; type: string; mimeType: string }[] = [];
        const walk = (ft: any) => { for (const res of ft.resources ?? []) assets.push({ url: res.url, type: res.type, mimeType: res.mimeType }); for (const c of ft.childFrames ?? []) walk(c); };
        walk(r.frameTree);
        return { assets };
      }
      case "tab_page_assets_bundle":
        throw new Error("tab_page_assets_bundle is not supported by Other Mouse.");
      case "browser_visibility_get": {
        const b = await this.browser(p.browser_id);
        return b.backend.executeUnhandledCommand({ ...P(), capability: "visibility", command: "get", args: {} });
      }
      case "browser_visibility_set": {
        const b = await this.browser(p.browser_id);
        await b.backend.executeUnhandledCommand({ ...P(), capability: "visibility", command: "set", args: { visible: p.visible } });
        return {};
      }
      case "browser_viewport_set": {
        const b = await this.browser(p.browser_id);
        await b.backend.executeUnhandledCommand({ ...P(), capability: "viewport", command: "set", args: { width: p.width, height: p.height } });
        return {};
      }
      case "browser_viewport_reset": {
        const b = await this.browser(p.browser_id);
        await b.backend.executeUnhandledCommand({ ...P(), capability: "viewport", command: "reset", args: {} });
        return {};
      }
      case "browser_management_call": {
        const b = await this.browser(p.browser_id);
        return { value: await b.backend.executeUnhandledCommand({ ...P(), capability: "management", command: `${p.namespace}.${p.method}`, args: p.args }) };
      }
      case "browser_management_get_audit_trail": {
        const b = await this.browser(p.browser_id);
        return b.backend.executeUnhandledCommand({ ...P(), capability: "management", command: "getAuditTrail", args: {} });
      }
    }
    throw new Error(`Unknown browser command: ${type}`);
  }

  private async navigate(p: { browser_id: string; tab_id: string; url: string }) {
    let u: URL;
    try { u = new URL(p.url); } catch { throw new Error(`Invalid URL: ${p.url}`); }
    if (!(u.protocol === "http:" || u.protocol === "https:" || p.url === "about:blank"))
      throw new Error(`Only http:, https: and about:blank URLs can be opened (got ${u.protocol}).`);
    this.permissions.check(p.url);
    const { t } = await this.tab(p, { observe: false });
    const before = t.navState().navRevision;
    const r = await t.cdp("Page.navigate", { url: p.url });
    if (r.errorText) throw new Error(`Navigation to ${p.url} failed: ${r.errorText}`);
    if (r.loaderId) await t.waitForNewDocument(before, r.loaderId); // same-document (fragment) navigations have no loaderId
    return {};
  }

  private async exportContent(type: string, p: any): Promise<unknown> {
    const { t } = await this.tab(p);
    const url = new URL(t.url ?? "about:blank");
    const dir = join(this.dir, "exports");
    mkdirSync(dir, { recursive: true });
    if (type === "tab_content_export_youtube_transcript") {
      if (url.protocol !== "https:" || !/^(www\.)?youtube\.com$/.test(url.hostname) || url.pathname !== "/watch")
        throw new Error("Transcript export needs an https://www.youtube.com/watch page.");
      const r = await t.cdp("Runtime.evaluate", { awaitPromise: true, returnByValue: true, expression: YT_TRANSCRIPT });
      const text = r.result?.value;
      if (typeof text !== "string" || !text) throw new Error("No transcript is available for this video.");
      const path = join(dir, `youtube-${url.searchParams.get("v") ?? "video"}-${Date.now()}.txt`);
      (await import("node:fs")).writeFileSync(path, text, "utf8");
      return { path };
    }
    const m = /^\/(document|spreadsheets|presentation)\/d\/([\w-]+)/.exec(url.pathname);
    if (url.hostname !== "docs.google.com" || !m) throw new Error("This tab is not a Google Docs, Sheets or Slides document.");
    const format = p.export_type ?? p.format ?? p.type_ ?? "pdf";
    const exportUrl = `https://docs.google.com/${m[1]}/d/${m[2]}/export?format=${encodeURIComponent(format)}`;
    const r = await t.cdp("Runtime.evaluate", { awaitPromise: true, returnByValue: true,
      expression: `fetch(${JSON.stringify(exportUrl)}, {credentials: "include"}).then(async r => { if (!r.ok) throw new Error("HTTP " + r.status); const b = new Uint8Array(await r.arrayBuffer()); let s = ""; for (let i = 0; i < b.length; i += 32768) s += String.fromCharCode(...b.subarray(i, i + 32768)); return btoa(s); })` });
    if (r.exceptionDetails) throw new Error(`Export failed: ${r.exceptionDetails.exception?.description ?? r.exceptionDetails.text}`);
    const path = join(dir, `${m[2]}.${format}`);
    (await import("node:fs")).writeFileSync(path, Buffer.from(r.result.value, "base64"));
    return { path };
  }

  private async domCua(type: string, p: any): Promise<unknown> {
    const { t } = await this.tab(p);
    if (type === "dom_cua_get_visible_dom") {
      const r = await t.cdp("Runtime.evaluate", { expression: VISIBLE_DOM, returnByValue: true });
      return r.result.value;
    }
    const nodeCenter = async (id: string) => {
      const r = await t.cdp("Runtime.evaluate", { returnByValue: true, expression: `(() => { const e = document.querySelector('[data-tcu-node-id="${String(id).replace(/[^\w-]/g, "")}"]');
        if (!e) return null; e.scrollIntoView({block: "center", inline: "center", behavior: "instant"}); const r = e.getBoundingClientRect(); return {x: r.left + r.width / 2, y: r.top + r.height / 2}; })()` });
      const pt = r.result.value;
      if (!pt) throw new Error(`DOM node ${id} was not found. Call get_visible_dom() again.`);
      return pt as { x: number; y: number };
    };
    switch (type) {
      case "dom_cua_click": { const pt = await nodeCenter(p.node_id); await t.pixel("click", pt); return {}; }
      case "dom_cua_double_click": { const pt = await nodeCenter(p.node_id); await t.pixel("double_click", pt); return {}; }
      case "dom_cua_type": await t.pixel("type", { text: p.text }); return {};
      case "dom_cua_keypress": await t.pixel("keypress", { keys: p.keys }); return {};
      case "dom_cua_scroll": {
        if (p.node_id) {
          await t.cdp("Runtime.evaluate", { expression: `document.querySelector('[data-tcu-node-id="${String(p.node_id).replace(/[^\w-]/g, "")}"]')?.scrollBy(${Number(p.scroll_x)}, ${Number(p.scroll_y)})` });
        } else await t.cdp("Runtime.evaluate", { expression: `window.scrollBy(${Number(p.scroll_x)}, ${Number(p.scroll_y)})` });
        return {};
      }
      case "cua_download_media": case "dom_cua_download_media": {
        const pt = type === "cua_download_media" ? { x: p.x, y: p.y } : await nodeCenter(p.node_id);
        const r = await t.cdp("Runtime.evaluate", { returnByValue: true, expression: `(() => { let e = document.elementFromPoint(${pt.x}, ${pt.y});
          while (e && !e.currentSrc && !e.src && !e.href) e = e.parentElement; return e ? (e.currentSrc || e.src || e.href) : null; })()` });
        const src = r.result.value;
        if (!src) throw new Error("No media found at that point.");
        return this.run("playwright_locator_download_media", { ...p, selector: `internal:media-url=${src}` }, undefined as never);
      }
    }
    throw new Error(`Unknown browser command: ${type}`);
  }
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

const VISIBLE_DOM = `(() => { let n = 0; const out = [];
  const interactive = (e) => e.matches("a[href],button,input,select,textarea,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=option],[contenteditable=''],[contenteditable=true],[onclick],[tabindex]");
  const visible = (e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth && getComputedStyle(e).visibility !== "hidden"; };
  for (const e of document.querySelectorAll("body *")) { if (!visible(e)) continue;
    const text = [...e.childNodes].filter((c) => c.nodeType === 3).map((c) => c.data.trim()).join(" ").slice(0, 200);
    const inter = interactive(e); if (!inter && !text) continue;
    let id = e.getAttribute("data-tcu-node-id"); if (!id && inter) { id = String(++n + Math.floor(Math.random() * 0)); e.setAttribute("data-tcu-node-id", id); }
    const r = e.getBoundingClientRect();
    out.push({ ...(inter ? { node_id: id } : {}), tag: e.tagName.toLowerCase(), ...(text ? { text } : {}), ...(e.getAttribute("aria-label") ? { label: e.getAttribute("aria-label") } : {}),
      ...(e.value !== undefined && typeof e.value === "string" && e.type !== "password" ? { value: e.value } : {}), bounds: [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)] }); }
  return { url: location.href, title: document.title, nodes: out }; })()`;

const YT_TRANSCRIPT = `(async () => { const html = document.documentElement.innerHTML; const m = html.match(/"captionTracks":(\\[.*?\\])/);
  if (!m) return ""; const tracks = JSON.parse(m[1]); const t = tracks.find((x) => (x.languageCode || "").startsWith("en")) || tracks[0]; if (!t) return "";
  const xml = await (await fetch(t.baseUrl)).text(); const doc = new DOMParser().parseFromString(xml, "text/xml");
  return [...doc.querySelectorAll("text")].map((n) => { const d = document.createElement("textarea"); d.innerHTML = n.textContent; return d.value; }).join("\\n"); })()`;

export function createBrowserService(opts: BrowserServiceOptions = {}): BrowserService {
  return new BrowserService(opts);
}

export { TabError };
