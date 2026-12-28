import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { runInNewContext } from "node:vm";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, it } from "vitest";
import { installFirefox, uninstallChrome, infoFromHello } from "../src/native-host/index.js";
import { apiSupport } from "../src/manifest.js";

it("registers the Firefox add-on only and prepares a static selector engine", () => {
  const home = mkdtempSync(join(tmpdir(), "om-fx-"));
  try {
    const opts = { home, cliPath: "/tmp/test cli" };
    const plan = installFirefox(opts);
    expect(existsSync(plan.wrapperPath)).toBe(false);
    const r = installFirefox({ ...opts, write: true });
    const manifest = JSON.parse(readFileSync(r.manifests[0]!, "utf8"));
    const extension = JSON.parse(readFileSync(join(r.extensionDir, "manifest.json"), "utf8"));
    expect(manifest.allowed_extensions).toEqual([extension.browser_specific_settings.gecko.id]);
    expect(manifest.allowed_origins).toBeUndefined();
    expect(extension.permissions).not.toContain("debugger");
    uninstallChrome({ home, write: true });
    expect(readFileSync(join(r.extensionDir, "cursor.js"), "utf8")).toContain("otherMousePointer");
    expect(readFileSync(join(r.extensionDir, "selectors.js"), "utf8")).toContain("OtherMouseInjected");
    expect(readFileSync(r.wrapperPath, "utf8")).toContain("'/tmp/test cli'");
  } finally { rmSync(home, { recursive: true, force: true }); }
});

it("advertises Firefox tab claims and DOM actions without CDP or evaluation", () => {
  const info = infoFromHello({ type: "hello", extensionInstanceId: "abc", family: "firefox" });
  expect(info.type).toBe("extension");
  expect(info.capabilities.tab).not.toContain("cdp");
  expect(apiSupport(info)).toMatchObject({
    "Tab.ax": false, "Tab.playwright": true, "BrowserUser.claimTab": true, "PlaywrightAPI.evaluate": false,
    "PlaywrightLocator.fill": true, "Tab.markDeliverable": true,
  });
});

it("Firefox moves the pointer onto the visible target, presses, and clears it at turn end", async () => {
  const calls: unknown[] = [];
  const url = "https://example.test/";
  let receive!: (message: object, sender: object) => Promise<unknown>;
  runInNewContext(readFileSync(new URL("../firefox/content.js", import.meta.url), "utf8"), {
    document: {}, location: { href: url }, innerWidth: 300, innerHeight: 200,
    browser: { runtime: { id: "test", onMessage: { addListener(fn: typeof receive) { receive = fn; } } } },
    otherMousePointer: {
      move: (...args: unknown[]) => calls.push(args), press: () => calls.push("press"), cleanup: () => calls.push("clear"),
    },
    OtherMouseInjected: class {
      parseSelector() {}
      querySelectorAll() {
        return [{ isConnected: true, scrollIntoView() {}, click() { calls.push("click"); },
          getBoundingClientRect: () => ({ left: -20, top: 10, right: 80, bottom: 40 }) }];
      }
      elementState() { return { matches: true }; }
    },
  });
  const sender = { id: "test" };
  const colors = { front: "#ff0000" };
  const p = { expectedURL: url, selector: "button" };
  await receive({ command: "playwright_locator_is_visible", p }, sender);
  expect(calls).toEqual([]);
  await receive({ command: "playwright_locator_click", p, colors }, sender);
  await receive({ command: "clearPointer" }, sender);
  expect(calls).toEqual([[40, 25, colors], "press", "click", "clear"]);
});

it("Firefox reveals only a tab leased to the requesting session and reports a manual close", async () => {
  const sent: any[] = [];
  const focused: number[] = [];
  let receive!: (msg: object) => Promise<void>;
  let removed!: (id: number) => void;
  const connected = Promise.withResolvers<void>();
  const port = {
    onDisconnect: { addListener() {} },
    onMessage: { addListener(fn: typeof receive) { receive = fn; } },
    postMessage(msg: any) { sent.push(msg); if (msg.type === "hello") connected.resolve(); },
  };
  const tab = { id: 17, windowId: 5, url: "https://example.test/" };
  runInNewContext(readFileSync(new URL("../firefox/background.js", import.meta.url), "utf8"), {
    crypto, browser: {
      runtime: { connectNative: () => port, getManifest: () => ({ version: "1" }) },
      storage: { local: { get: () => ({}), set() {} } },
      alarms: { clear() {}, onAlarm: { addListener() {} } },
      tabs: {
        onRemoved: { addListener(fn: typeof removed) { removed = fn; } },
        get: () => tab,
        update(id: number, state: object) {
          expect(id).toBe(tab.id);
          expect(state).toEqual({ active: true });
          return tab;
        },
      },
      windows: { update(id: number) { focused.push(id); } },
    },
  });
  await connected.promise;
  const rpc = (method: string, session_id: string, params: object) =>
    receive({ type: "rpc", message: { id: 1, method, params: { session_id, ...params } } });
  await rpc("claimUserTab", "one", { tabId: "17" });
  const reveal = { capability: "viewer", command: "reveal", args: { tabId: "17" } };
  await rpc("executeUnhandledCommand", "two", reveal);
  expect(sent.at(-1).message.error.message).toMatch(/Claim/);
  expect(focused).toEqual([]);
  await rpc("executeUnhandledCommand", "one", reveal);
  expect(focused).toEqual([5]);
  removed(17);
  expect(sent.at(-1).message.params).toEqual({ tabId: "17", type: "closed" });
});
