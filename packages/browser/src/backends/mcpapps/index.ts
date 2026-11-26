// mcpapps backend: MCP App pages opened with `tcu mcpapps open`, shown in their own
// Chromium (profile ~/.tcu/browser/profiles/mcpapps) and exposed to the session as document-only tabs.
// Delegates the CDP plumbing to ManagedChromium; this class only shapes getInfo and blocks what an app tab can't do.
import { homedir } from "node:os";
import { join } from "node:path";
import { ManagedChromium, type ManagedChromiumOptions } from "../chromium.js";
import type { Backend, BackendEvent, BackendInfo, CdpTarget, SessionParams } from "../types.js";

/** Every app page belongs to this pseudo-session inside the delegate, so service turn ends never close them. */
const OWNER: SessionParams = { session_id: "mcpapps", turn_id: "mcpapps", session_context: "live" };
const BLOCKED = /^(Page\.(navigate|navigateToHistoryEntry|reload)|Target\.(createTarget|closeTarget|attachToTarget)|Browser\.)/;

export interface McpAppsOptions extends Omit<ManagedChromiumOptions, "type"> {}

export class McpAppsBackend implements Backend {
  readonly key = "mcpapps";
  private readonly browser: ManagedChromium;
  private readonly titles = new Map<string, string>();

  constructor(private readonly opts: McpAppsOptions = {}) {
    // Pages open as tabs of a dedicated Chromium window, not `--app` windows; CDP can't create app windows.
    // --use-mock-keychain: a fresh profile otherwise asks the Keychain for "Safe Storage" and stalls every request.
    this.browser = new ManagedChromium({ userDataDir: join(homedir(), ".tcu", "browser", "profiles", "mcpapps"), ...opts,
      extraArgs: ["--use-mock-keychain", ...(opts.extraArgs ?? [])], type: "iab" });
  }

  async getInfo(): Promise<BackendInfo> {
    return {
      type: "mcpapps", name: "Other Mouse Apps", discoveryScope: "session",
      apiSupportOverrides: { "Tab.ax": false },
      executionPolicy: { documentOnly: true, clickDispatch: "synthetic" },
      capabilities: { browser: [], tab: [] },
      metadata: { sessionId: this.opts.sessionId },
    };
  }

  /** `mcpappsOpen {url, title?}`: load an app page and return its tab id. */
  async open(url: string, title?: string): Promise<{ id: string }> {
    if (!/^(https?|file):/i.test(url)) throw new Error(`MCP App URL must be http(s) or file: ${url}`);
    const { id } = await this.browser.createTab(OWNER);
    const target = { tabId: id };
    await this.browser.executeCdp({ ...OWNER, target, method: "Page.navigate", commandParams: { url } });
    // Page.navigate returns before the document commits: wait (≤ 10 s) until the app page has loaded.
    for (let end = Date.now() + 10_000; Date.now() < end; await new Promise((r) => setTimeout(r, 50))) {
      const r: any = await this.browser.executeCdp({ ...OWNER, target, method: "Runtime.evaluate",
        commandParams: { expression: "location.href !== 'about:blank' && document.readyState === 'complete'", returnByValue: true } }).catch(() => null);
      if (r?.result?.value === true) break;
    }
    if (title) this.titles.set(id, title);
    if (!this.opts.headless)
      await this.browser.executeUnhandledCommand({ ...OWNER, capability: "visibility", command: "set", args: { visible: true } }).catch(() => {});
    return { id };
  }

  async getTabs(_p: SessionParams) {
    const { tabs } = await this.browser.getTabs(OWNER);
    return { tabs: tabs.map((t) => ({ ...t, title: this.titles.get(t.id) ?? t.title })) };
  }

  async getUserTabs() { return { tabs: [] }; }
  async getUserHistory() { return { items: [] }; }
  async createTab(): Promise<{ id: string }> { throw new Error("MCP Apps tabs are opened with `tcu mcpapps open`, not created."); }
  async claimUserTab(): Promise<{ id: string }> { throw new Error("MCP Apps tabs cannot be claimed."); }
  async markTab(): Promise<Record<string, never>> { throw new Error("MCP Apps tabs cannot be marked."); }
  async nameSession() { return {}; }
  async attach(p: SessionParams & { tabId: string }) { return this.browser.attach({ ...OWNER, tabId: p.tabId }); }
  async detach() { return {}; }

  async executeCdp(p: SessionParams & { target: CdpTarget; method: string; commandParams?: Record<string, unknown> }) {
    if (BLOCKED.test(p.method)) throw new Error(`${p.method} is not available in MCP Apps tabs.`);
    return this.browser.executeCdp({ ...p, ...OWNER });
  }

  async getCommittedTabUrl(p: SessionParams & { tabId: string }) { return this.browser.getCommittedTabUrl({ ...OWNER, tabId: p.tabId }); }
  async executeUnhandledCommand(p: { capability: string; command: string }): Promise<unknown> {
    throw new Error(`Unsupported capability command: ${p.capability}.${p.command}`);
  }
  moveMouse() {}
  async allowDownload() { return {}; }
  /** App pages are the user's UI; they outlive turns. */
  async turnEnded() { return {}; }
  async ping() { return "pong" as const; }
  onEvent(listener: (event: BackendEvent) => void) { return this.browser.onEvent(listener); }
  onClose(listener: () => void) { return this.browser.onClose(listener); }
  close() { this.browser.close(); }
}
export { runMcpapps, parseMcpappsArgs, pickHost } from "./cli.js";
