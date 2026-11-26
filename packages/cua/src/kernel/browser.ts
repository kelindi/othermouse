// Browser selection, tabs, mentions and Tab decoration. Runs inside the kernel.
// The browser client (packages/browser/client) is typed structurally here.
import { durationSeconds, elementIndex, type Vec2 } from "./bindings.js";
import type { Emitter } from "./emitter.js";

export interface BrowserInfo {
  id: string; name?: string; family?: string; type?: "iab" | "extension" | "cdp" | "mcpapps"; profileName?: string;
  metadata?: { extensionInstanceId?: string; sessionId?: string };
}
export interface TabInfoLike { id: string; providerTabId?: string; title?: string; url?: string }
export interface ClientTab { id: string; ax?: any; playwright?: any; screenshot?: (o?: unknown) => Promise<Uint8Array>; goto?: (url: string, o?: unknown) => Promise<void>; close?: () => Promise<void>; [k: string]: any }
export interface ClientBrowser {
  browserId: string;
  documentation(): Promise<string>;
  tabs: { list(): Promise<TabInfoLike[]>; get(id: string): Promise<ClientTab>; new?(): Promise<ClientTab> };
  user?: { openTabs?(): Promise<TabInfoLike[]>; claimTab?(tab: string | TabInfoLike): Promise<ClientTab> };
  nameSession?(name: string): Promise<void>;
  capabilities?: { get(id: string): Promise<any> };
}
export interface Browsers {
  list(): Promise<BrowserInfo[]>;
  get(id: string): Promise<ClientBrowser>;
  getDefault?(): Promise<ClientBrowser>;
  getForUrl?(url: string): Promise<ClientBrowser>;
}

export const BE = {
  bothIds: "Pass either id or extensionInstanceId, not both.",
  chromeUnavailable: "The Chrome instance is unavailable.",
  noBrowser: "No browser is available.",
  createNeedsId: "createBrowserTab requires a browser ID. Select one with cua.getBrowser().",
  getTabEmpty: "getTab requires a tab ID, mention, or URL.",
  absoluteUrl: "getTab requires an absolute URL.",
  urlNeedsBrowser: "getTab({ url }) requires an explicit browser.",
  mentionBrowser: "The requested browser does not match the tab mention's browser/profile.",
  staleMention: "Stale tab mention: the tab's title or URL has changed.",
  mentionUrl: "Invalid tab mention URL.",
  mentionFields: "Invalid tab mention fields.",
  mentionUnavailable: "The browser/profile referenced by the tab mention is unavailable.",
  noAxInput: "This tab does not support accessibility input. Use its Playwright API.",
  browserIndex: "Browser input requires an element index from the latest AX snapshot, or null to use current focus.",
} as const;

const NEW_TAB_URLS = new Set(["chrome://newtab", "chrome://newtab/"]);
const MENTION_USERS = new Set(["browser", "chrome", "chrome-dev", "chrome-internal"]);
const MENTION_HOSTS = new Set(["tcu"]);

export interface TabMention { source: "iab" | "extension"; browserId: string; tabId: string; title: string; url: string }

/** Strict `plugin://…?mention=tab-v1` parser. */
export function parseTabMention(mention: string): TabMention {
  let u: URL;
  try { u = new URL(mention); } catch { throw new Error(BE.mentionUrl); }
  const keys = [...u.searchParams.keys()];
  if (u.protocol !== "plugin:" || !MENTION_USERS.has(u.username) || !MENTION_HOSTS.has(u.hostname) || u.password || u.port
      || (u.pathname !== "" && u.pathname !== "/") || u.hash || new Set(keys).size !== keys.length
      || u.searchParams.get("mention") !== "tab-v1") throw new Error(BE.mentionUrl);
  const q = (k: string) => u.searchParams.get(k);
  const source = q("source") ?? (u.username === "browser" ? "iab" : "extension");
  const [browserId, tabId, title, url] = [q("browserId"), q("tabId"), q("title"), q("url")];
  if ((source !== "iab" && source !== "extension") || !browserId || !tabId || title === null || url === null) throw new Error(BE.mentionFields);
  return { source, browserId, tabId, title, url };
}

/** user.openTabs() ∪ tabs.list(), keyed by id; managed entries win and inherit a missing providerTabId. */
async function tabUnion(browser: ClientBrowser): Promise<{ tabs: TabInfoLike[]; managed: Set<string> }> {
  const open = await Promise.resolve().then(() => browser.user?.openTabs?.() ?? []).catch(() => [] as TabInfoLike[]);
  const managedList = await browser.tabs.list();
  const byId = new Map<string, TabInfoLike>(open.map((t) => [t.id, t]));
  for (const t of managedList) {
    const user = byId.get(t.id);
    byId.set(t.id, t.providerTabId === undefined && user?.providerTabId !== undefined ? { ...t, providerTabId: user.providerTabId } : t);
  }
  return { tabs: [...byId.values()], managed: new Set(managedList.map((t) => t.id)) };
}

function hasScheme(url: string): boolean {
  return /^[a-z][a-z0-9+.-]*:/i.test(url);
}

export function createBrowserApi(browsers: Browsers, emitter: Emitter) {
  const docs = (browser: ClientBrowser) => emitter.emit({ browser });

  async function select(o: { id?: string; extensionInstanceId?: string; url?: string } = {}): Promise<ClientBrowser> {
    if (o.id !== undefined && o.extensionInstanceId !== undefined) throw new Error(BE.bothIds);
    if (o.extensionInstanceId !== undefined) {
      const matches = (await browsers.list()).filter((b) => b.type === "extension" && b.metadata?.extensionInstanceId === o.extensionInstanceId);
      if (matches.length === 0) throw new Error(BE.chromeUnavailable);
      if (matches.length > 1) throw new Error(`Multiple browsers match the Chrome instance: ${JSON.stringify(matches)}`);
      return browsers.get(matches[0]!.id);
    }
    if (o.id) return browsers.get(o.id);
    if (o.url && browsers.getForUrl) return browsers.getForUrl(hasScheme(o.url) ? o.url : `https://${o.url}`);
    if (browsers.getDefault) return browsers.getDefault();
    const first = (await browsers.list())[0];
    if (!first) throw new Error(BE.noBrowser);
    return browsers.get(first.id);
  }

  async function mentionBrowser(m: TabMention): Promise<ClientBrowser> {
    const matches = (await browsers.list()).filter((b) => b.type === m.source && (m.source === "iab" || b.metadata?.extensionInstanceId === m.browserId));
    if (matches.length === 0) throw new Error(BE.mentionUnavailable);
    if (matches.length > 1) throw new Error(`Multiple browsers match the tab mention: ${JSON.stringify(matches)}`);
    return browsers.get(matches[0]!.id);
  }

  /** Full AX read emitted (docs first), or metadata only for new-tab pages. */
  async function show(browser: ClientBrowser, tab: ClientTab, info?: TabInfoLike): Promise<void> {
    const decorated = bindTab(tab, browser, emitter);
    if (info?.url && NEW_TAB_URLS.has(info.url)) {
      await emitter.emit({ browser, state: JSON.stringify({ ...info, browserId: browser.browserId }) });
      return;
    }
    await decorated.getAXState({ disableDiffing: true });
  }

  return {
    async getBrowser(o: { id?: string; extensionInstanceId?: string; url?: string } = {}) {
      const browser = await select(o);
      await docs(browser);
      return browser;
    },

    async createBrowserTab(browserId: string, url?: string, o: { visible?: boolean; sessionName?: string } = {}) {
      if (typeof browserId !== "string" || !browserId) throw new Error(BE.createNeedsId);
      const browser = await select({ id: browserId });
      await docs(browser);
      if (typeof browser.tabs.new !== "function") throw new Error(`Browser ${browser.browserId} does not support creating tabs.`);
      if (o.sessionName !== undefined) {
        if (typeof browser.nameSession !== "function") throw new Error(`Browser ${browser.browserId} does not support session names.`);
        await browser.nameSession(o.sessionName);
      }
      if (o.visible !== undefined) {
        const cap = await browser.capabilities?.get("visibility").catch(() => undefined);
        if (!cap || typeof cap.set !== "function") throw new Error(`Browser ${browser.browserId} does not support visibility.`);
        await cap.set(o.visible);
      }
      const tab = await browser.tabs.new();
      if (typeof tab.goto === "function") {
        const target = url ?? "about:blank";
        await (/^https?:/i.test(target) && tab.ax ? tab.goto(target, { prepareAccessibility: true }) : tab.goto(target));
      } else if (url !== undefined) {
        await tab.close?.();
        throw new Error(`Tab ${tab.id} cannot navigate.`);
      }
      await show(browser, tab);
      return bindTab(tab, browser, emitter);
    },

    async getTab(ref: string | { mention: string } | { url: string }, o: { browser?: string } = {}) {
      let browser: ClientBrowser;
      let match: (t: TabInfoLike) => boolean;
      let mention: TabMention | undefined;
      if (typeof ref === "string") {
        if (!ref) throw new Error(BE.getTabEmpty);
        browser = await select({ id: o.browser });
        match = (t) => t.id === ref || t.providerTabId === ref;
      } else if (ref && typeof (ref as { mention?: unknown }).mention === "string") {
        mention = parseTabMention((ref as { mention: string }).mention);
        browser = await mentionBrowser(mention);
        if (o.browser !== undefined && (await select({ id: o.browser })).browserId !== browser.browserId) throw new Error(BE.mentionBrowser);
        const tabId = mention.tabId;
        match = (t) => t.providerTabId === tabId;
      } else if (ref && typeof (ref as { url?: unknown }).url === "string") {
        const url = (ref as { url: string }).url;
        if (!hasScheme(url) || !URL.canParse(url)) throw new Error(BE.absoluteUrl);
        if (o.browser === undefined) throw new Error(BE.urlNeedsBrowser);
        browser = await select({ id: o.browser });
        match = (t) => t.url === url;
      } else {
        throw new Error(BE.getTabEmpty);
      }
      const { tabs, managed } = await tabUnion(browser);
      const found = tabs.filter(match);
      if (found.length === 0) throw new Error(`Tab not found in browser ${browser.browserId}.`);
      if (found.length > 1) throw new Error(`Multiple tabs match the reference in browser ${browser.browserId}: ${JSON.stringify(found)}`);
      const info = found[0]!;
      if (mention && (info.title !== mention.title || info.url !== mention.url)) throw new Error(BE.staleMention);
      let tab: ClientTab;
      if (managed.has(info.id)) tab = await browser.tabs.get(info.id);
      else if (typeof browser.user?.claimTab === "function") tab = await browser.user.claimTab(info);
      else throw new Error(`Tab ${info.id} cannot be claimed in browser ${browser.browserId}.`);
      await show(browser, tab, info);
      return bindTab(tab, browser, emitter);
    },

    async listBrowsers(o: { emit?: boolean } = {}) {
      const list = await browsers.list();
      await emitter.emit({ state: list, emit: o.emit });
      return list;
    },

    async listTabs(o: { browser?: string; emit?: boolean } = {}) {
      const ids = o.browser !== undefined ? [o.browser] : (await browsers.list()).map((b) => b.id);
      const out: (TabInfoLike & { browserId: string })[] = [];
      for (const id of ids) {
        const browser = await browsers.get(id);
        for (const t of (await tabUnion(browser)).tabs) out.push({ ...t, browserId: browser.browserId });
        if (o.browser !== undefined) await docs(browser);
      }
      await emitter.emit({ state: out, emit: o.emit });
      return out;
    },

    /** Browser half of getState. */
    async inventory(errors: string[]) {
      const list = await browsers.list();
      return Promise.all(list.map(async (info) => {
        try {
          return { ...info, tabs: (await tabUnion(await browsers.get(info.id))).tabs };
        } catch (err) {
          errors.push(`Browser ${info.id}: ${String(err)}`);
          return { ...info, tabs: [] };
        }
      }));
    },
  };
}

/** Decorate the client's Tab in place; every client member stays reachable. Idempotent. */
export function bindTab<T extends ClientTab>(tab: T, browser: ClientBrowser, emitter: Emitter): T & Record<string, any> {
  const ax = () => {
    if (!tab.ax) throw new Error(BE.noAxInput);
    return tab.ax;
  };
  const focusIndex = (i: unknown) => {
    if (i !== null && (typeof i !== "number" || !Number.isSafeInteger(i) || i < 0)) throw new Error(BE.browserIndex);
    return i as number | null;
  };
  const domState = async () => {
    if (typeof tab.playwright?.domSnapshot !== "function") throw new Error(`Tab ${tab.id} does not support DOM snapshots.`);
    return String(await tab.playwright.domSnapshot());
  };
  const domShot = async () => {
    if (typeof tab.screenshot !== "function") throw new Error(`Tab ${tab.id} does not support screenshots.`);
    return tab.screenshot();
  };
  return Object.assign(tab, {
    async getAXState(o: { emit?: boolean; disableDiffing?: boolean } = {}) {
      const state = tab.ax ? String(await tab.ax.get("state", o.disableDiffing === undefined ? undefined : { disableDiffing: o.disableDiffing })) : await domState();
      await emitter.emit({ browser, state, emit: o.emit });
      return state;
    },
    async getScreenshot(o: { emit?: boolean } = {}) {
      const image: Uint8Array = tab.ax ? await tab.ax.get("screenshot") : await domShot();
      await emitter.emit({ browser, image, emit: o.emit });
      return image;
    },
    async getAXStateAndScreenshot(o: { emit?: boolean; disableDiffing?: boolean } = {}) {
      const r: { state: string; screenshot?: Uint8Array } = tab.ax
        ? await tab.ax.get("both", o.disableDiffing === undefined ? undefined : { disableDiffing: o.disableDiffing })
        : await Promise.all([domState(), domShot()]).then(([state, screenshot]) => ({ state, screenshot }));
      await emitter.emit({ browser, state: r.state, image: r.screenshot, emit: o.emit });
      return r;
    },
    async click(target: number | Vec2, o: { mouseButton?: string; clickCount?: number; key?: string; durationMs?: number } = {}) {
      const { durationMs, ...rest } = o;
      const duration = durationSeconds(durationMs);
      await ax().click(target, duration === undefined ? rest : { ...rest, duration });
    },
    async drag(from: Vec2, to: Vec2) { await ax().drag(from, to); },
    async scroll(target: number | Vec2, direction: string, pages?: number) { await ax().scroll(target, direction, pages); },
    async selectText(i: number, text: string, o?: unknown) { await ax().selectText(elementIndex(i), text, o); },
    async setValue(i: number, value: string) { await ax().setValue(elementIndex(i), value); },
    async performSecondaryAction(i: number, action: string) { await ax().performSecondaryAction(elementIndex(i), action); },
    async paste(i: number | null, text: string, o?: unknown) { const a = ax(); await a.paste(focusIndex(i), text, o); },
    async pressKey(i: number | null, key: string, o?: { durationMs?: number }) {
      const a = ax();
      durationSeconds(o?.durationMs);
      await a.pressKey(focusIndex(i), key, o);
    },
    async typeText(i: number | null, text: string) { const a = ax(); await a.typeText(focusIndex(i), text); },
  });
}
