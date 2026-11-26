import { describe, expect, it } from "vitest";
import { createCua } from "../src/kernel/cua.js";
import { readDoc } from "../src/kernel/emitter.js";
import { parseTabMention } from "../src/kernel/browser.js";
import { fakeNodeRepl } from "./helpers.js";

function fakeBrowsers() {
  const calls: string[] = [];
  const mkTab = (id: string, ax = true): any => ({
    id,
    goto: async (url: string, o?: unknown) => { calls.push(`goto ${id} ${url} ${JSON.stringify(o ?? null)}`); },
    close: async () => { calls.push(`close ${id}`); },
    ...(ax ? {
      ax: {
        get: async (mode: string, o?: any) => (mode === "screenshot" ? new Uint8Array([0xff, 0xd8, 0xff]) : mode === "both" ? { state: `state ${id}`, screenshot: new Uint8Array([1]) } : `state ${id}${o?.disableDiffing ? " full" : ""}`),
        click: async (t: unknown, o: unknown) => { calls.push(`click ${JSON.stringify(t)} ${JSON.stringify(o)}`); },
        typeText: async (i: unknown, text: string) => { calls.push(`type ${i} ${text}`); },
      },
    } : { playwright: { domSnapshot: async () => `dom ${id}` } }),
  });
  const chrome = {
    browserId: "chrome",
    documentation: async () => { calls.push("docs chrome"); return "# Selected Browser\n- ID: chrome"; },
    tabs: { list: async () => [{ id: "t1", title: "Inbox", url: "https://mail.example.com/" }], get: async (id: string) => mkTab(id), new: async () => mkTab("t9") },
    user: {
      openTabs: async () => [
        { id: "t1", providerTabId: "101", title: "Inbox", url: "https://mail.example.com/" },
        { id: "u2", providerTabId: "102", title: "Docs", url: "https://docs.example.com/" },
        { id: "u3", providerTabId: "103", title: "New Tab", url: "chrome://newtab/" },
      ],
      claimTab: async (info: any) => { calls.push(`claim ${info.id}`); return mkTab(info.id); },
    },
    nameSession: async (n: string) => { calls.push(`name ${n}`); },
  };
  const iab = {
    browserId: "iab",
    documentation: async () => "# Selected Browser\n- ID: iab",
    tabs: { list: async () => { throw new Error("iab is down"); }, get: async (id: string) => mkTab(id, false) },
  };
  const infos = [
    { id: "iab", name: "Other Mouse Browser", type: "iab" },
    { id: "chrome", name: "Google Chrome", family: "chrome", type: "extension", metadata: { extensionInstanceId: "ext-1" } },
  ];
  const browsers = {
    list: async () => infos,
    get: async (id: string) => (({ chrome, iab }) as any)[id] ?? Promise.reject(new Error(`Unknown browser ${id}`)),
    getDefault: async () => chrome,
  };
  return { browsers, calls };
}

async function setup() {
  const fb = fakeBrowsers();
  const r = fakeNodeRepl({});
  const { cua } = await createCua(r.nodeRepl as any, { browser: true, computer: false, setupBrowser: async () => ({ browsers: fb.browsers }) });
  return { cua: cua as any, ...r, ...fb };
}

describe("browser glue", () => {
  it("no-cua core docs; inventory unions tabs and reports per-browser failures", async () => {
    const { cua, writes } = await setup();
    expect(writes[0]!.text).toBe(`${readDoc("core-no-cua")}\n${readDoc("confirmations")}`);
    const state = await cua.getState({ emit: false });
    expect(state.apps).toEqual([]);
    expect(state.browsers[1].tabs).toEqual([
      { id: "t1", title: "Inbox", url: "https://mail.example.com/", providerTabId: "101" },
      { id: "u2", providerTabId: "102", title: "Docs", url: "https://docs.example.com/" },
      { id: "u3", providerTabId: "103", title: "New Tab", url: "chrome://newtab/" },
    ]);
    expect(state.browsers[0]).toEqual({ id: "iab", name: "Other Mouse Browser", type: "iab", tabs: [] });
    expect(state.errors).toEqual(["Browser iab: Error: iab is down"]);
  });

  it("getTab claims a user tab, emits docs once (with other-browser-apis), then state", async () => {
    const { cua, writes, calls } = await setup();
    const tab = await cua.getTab("102");
    expect(calls).toContain("claim u2");
    expect(writes.slice(1)).toEqual([
      { itemId: "cua.browser.chrome", text: `${readDoc("other-browser-apis")}\n\n# Selected Browser\n- ID: chrome` },
      { itemId: "cua.state", text: "state u2 full" },
    ]);
    await tab.getAXState();
    await cua.getBrowser();
    expect(writes.slice(3)).toEqual([{ itemId: "cua.state", text: "state u2" }]);
    expect(calls.filter((c) => c === "docs chrome")).toHaveLength(1);
  });

  it("new-tab pages show metadata only", async () => {
    const { cua, writes } = await setup();
    await cua.getTab("u3", { browser: "chrome" });
    expect(writes.at(-1)!.text).toBe('{"id":"u3","providerTabId":"103","title":"New Tab","url":"chrome://newtab/","browserId":"chrome"}');
  });

  it("mentions: exact match, stale detection, strict parsing", async () => {
    const { cua } = await setup();
    const q = (title: string, url: string) => `plugin://chrome@tcu?mention=tab-v1&browserId=ext-1&tabId=101&title=${encodeURIComponent(title)}&url=${encodeURIComponent(url)}`;
    expect((await cua.getTab({ mention: q("Inbox", "https://mail.example.com/") })).id).toBe("t1");
    await expect(cua.getTab({ mention: q("Inbox (3)", "https://mail.example.com/") })).rejects.toThrow("Stale tab mention: the tab's title or URL has changed.");
    await expect(cua.getTab({ mention: q("Inbox", "https://mail.example.com/") }, { browser: "iab" })).rejects.toThrow("The requested browser does not match the tab mention's browser/profile.");
    expect(() => parseTabMention("https://example.com")).toThrow("Invalid tab mention URL.");
    expect(() => parseTabMention(`${q("a", "b")}&tabId=2`)).toThrow("Invalid tab mention URL.");
    expect(() => parseTabMention("plugin://chrome@tcu?mention=tab-v1&browserId=x&tabId=&title=a&url=b")).toThrow("Invalid tab mention fields.");
    expect(parseTabMention("plugin://browser@tcu?mention=tab-v1&browserId=iab&tabId=3&title=&url=").source).toBe("iab");
    await expect(cua.getTab({ mention: "plugin://chrome@tcu?mention=tab-v1&browserId=ext-9&tabId=1&title=a&url=b" })).rejects.toThrow("The browser/profile referenced by the tab mention is unavailable.");
  });

  it("getTab errors", async () => {
    const { cua } = await setup();
    await expect(cua.getTab("")).rejects.toThrow("getTab requires a tab ID, mention, or URL.");
    await expect(cua.getTab({ url: "mail.example.com" }, { browser: "chrome" })).rejects.toThrow("getTab requires an absolute URL.");
    await expect(cua.getTab({ url: "https://mail.example.com/" })).rejects.toThrow("getTab({ url }) requires an explicit browser.");
    await expect(cua.getTab("nope")).rejects.toThrow("Tab not found in browser chrome.");
    expect((await cua.getTab({ url: "https://mail.example.com/" }, { browser: "chrome" })).id).toBe("t1");
  });

  it("createBrowserTab names the session, navigates with prepareAccessibility, and reads full state", async () => {
    const { cua, calls, writes } = await setup();
    await expect(cua.createBrowserTab("")).rejects.toThrow("createBrowserTab requires a browser ID. Select one with cua.getBrowser().");
    await expect(cua.getBrowser({ id: "chrome", extensionInstanceId: "ext-1" })).rejects.toThrow("Pass either id or extensionInstanceId, not both.");
    await expect(cua.getBrowser({ extensionInstanceId: "nope" })).rejects.toThrow("The Chrome instance is unavailable.");
    const tab = await cua.createBrowserTab("chrome", "https://example.com/", { sessionName: "🔎 Test" });
    expect(calls).toEqual(expect.arrayContaining(["name 🔎 Test", 'goto t9 https://example.com/ {"prepareAccessibility":true}']));
    expect(writes.at(-1)!.text).toBe("state t9 full");
    await expect(cua.createBrowserTab("chrome", undefined, { visible: true })).rejects.toThrow("Browser chrome does not support visibility.");
    expect(tab.goto).toBeTypeOf("function");
  });

  it("tab input validation and DOM-only tabs", async () => {
    const { cua, calls, images } = await setup();
    const tab = await cua.getTab("t1");
    await tab.click(3, { durationMs: 250 });
    await tab.typeText(null, "hi");
    expect(calls).toEqual(expect.arrayContaining(['click 3 {"duration":0.25}', "type null hi"]));
    await expect(tab.typeText("3", "hi")).rejects.toThrow("Browser input requires an element index from the latest AX snapshot, or null to use current focus.");
    await expect(tab.click(1, { durationMs: -1 })).rejects.toThrow("durationMs must be an integer from 0 to 30000 milliseconds.");
    await tab.getScreenshot();
    expect(images).toHaveLength(1);

    const { bindTab } = await import("../src/kernel/browser.js");
    const { Emitter } = await import("../src/kernel/emitter.js");
    const r = fakeNodeRepl({});
    const dom = bindTab({ id: "d1", playwright: { domSnapshot: async () => "dom d1" } }, { browserId: "mcpapps", documentation: async () => "docs" } as any, new Emitter(r.nodeRepl as any, "no-cua"));
    expect(await dom.getAXState()).toBe("dom d1");
    await expect(dom.click(1)).rejects.toThrow("This tab does not support accessibility input. Use its Playwright API.");
    await expect(dom.getScreenshot()).rejects.toThrow("Tab d1 does not support screenshots.");
  });

  it("rewriteDocumentation re-emits shown docs only in a later request", async () => {
    const { cua, writes, nodeRepl } = await setup();
    await cua.getTab("t1");
    const n = writes.length;
    await cua.rewriteDocumentation();
    expect(writes.length).toBe(n);
    nodeRepl.requestMeta = { next: true };
    await cua.rewriteDocumentation();
    expect(writes.slice(n).map((w) => w.itemId)).toEqual(["cua.core", "cua.browser.chrome"]);
  });
});
