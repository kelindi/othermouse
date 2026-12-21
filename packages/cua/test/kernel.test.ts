import { mkdtempSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DriverClient } from "../src/driver.js";
import { createCua } from "../src/kernel/cua.js";
import { readDoc } from "../src/kernel/emitter.js";
import { createDesktopService } from "../src/desktop.js";
import { fakeNodeRepl, startFakeDriver } from "./helpers.js";

const PNG = Buffer.from("89504e470d0a1a0a0000", "hex");
const shotDir = mkdtempSync(path.join(os.tmpdir(), "tcu-shot-"));
const shotUrl = pathToFileURL(path.join(shotDir, "a.png")).href;
writeFileSync(path.join(shotDir, "a.png"), PNG);

const APPS = {
  "TextEdit": { bundleIdentifier: "com.apple.TextEdit", displayName: "TextEdit", appPath: "/System/Applications/TextEdit.app", instr: "Use set_value for long text.", shot: true },
  "Numbers": { bundleIdentifier: "com.apple.iWork.Numbers", displayName: "Numbers", appPath: "/Applications/Numbers.app", instr: "Numbers note.", shot: false },
} as const;
const byAny = (s: string) => Object.values(APPS).find((a) => a.displayName === s || a.appPath === s || a.bundleIdentifier === s)!;
const STATE = "Computer Use state (CUA App Version: 0.1.0)\n0 standard window Untitled";

let fake: Awaited<ReturnType<typeof startFakeDriver>>;
let client: DriverClient;
beforeEach(async () => {
  fake = await startFakeDriver((type, req) => {
    switch (type) {
      case "ComputerUseIPCListAppsRequest":
        return [{ displayName: "Google Chrome", bundleIdentifier: "com.google.Chrome", appPath: "/Applications/Google Chrome.app", lastUsedDate: 815702400, useCount: 12055, isRunning: true, isFrontmost: false }];
      case "ComputerUseIPCAppPolicyRequest": {
        const a = byAny(req.app);
        return { decision: "allowed", target: { bundleIdentifier: a.bundleIdentifier, displayName: a.displayName, appPath: a.appPath } };
      }
      case "ComputerUseIPCAppGetSnapshotRequest": {
        const a = byAny(req.app);
        return { app: { pid: 7, bundleIdentifier: a.bundleIdentifier, appPath: a.appPath }, snapshot: { text: STATE, ...(a.shot ? { screenshot: { url: shotUrl, mimeType: "image/png" } } : {}) }, appSpecificInstructions: a.instr };
      }
      case "ComputerUseIPCAppPerformActionRequest":
        if (req.action.click?.at?.elementID?._0 === "999") throw { code: -10101, message: "999 is an invalid element ID" };
        if (req.observe && req.action.click?.at?.elementID?._0 === "8") {
          return { app: { pid: 7, bundleIdentifier: "com.apple.TextEdit" }, observationError: "Session stopped." };
        }
        return { app: { pid: 7, bundleIdentifier: "com.apple.TextEdit" },
          ...(req.observe ? { snapshot: { text: "Updated", screenshot: { url: req.action.click?.at?.elementID?._0 === "9" ? shotUrl + ".missing" : shotUrl, mimeType: "image/png" } } } : {}) };
    }
    throw { code: -10003, message: `Could not resolve request type ${type}` };
  });
  client = new DriverClient({ socketPath: fake.socketPath, launch: false });
});
afterEach(async () => { client.close(); await fake.close(); });

async function setup(opts: { browser?: boolean; computer?: boolean; setupBrowser?: any; env?: Record<string, string> } = {}) {
  const desktop = createDesktopService({ driver: client, target: "mac", enableAudio: false });
  const r = fakeNodeRepl({ desktop }, opts.env);
  const { cua } = await createCua(r.nodeRepl as any, { browser: opts.browser ?? false, computer: opts.computer ?? true, setupBrowser: opts.setupBrowser });
  return { cua: cua as any, ...r };
}

describe("inventory", () => {
  it("getState emits the exact JSON; core docs go out once first", async () => {
    const { cua, writes } = await setup();
    const state = await cua.getState();
    expect(writes.map((w) => w.itemId)).toEqual(["cua.core", "cua.state"]);
    expect(writes[0]!.text).toBe(`${readDoc("core-mac")}\n${readDoc("confirmations")}`);
    expect(writes[1]!.text).toBe('{"apps":[{"displayName":"Google Chrome","id":"com.google.Chrome","isRunning":true,"lastUsedDate":815702400,"useCount":12055}],"browsers":[]}');
    expect(state.errors).toBeUndefined();
    await cua.getState({ emit: false });
    await cua.listApps();
    expect(writes.map((w) => w.itemId)).toEqual(["cua.core", "cua.state", "cua.state"]);
    expect(writes[2]!.text).toBe('[{"displayName":"Google Chrome","id":"com.google.Chrome","isRunning":true,"lastUsedDate":815702400,"useCount":12055}]');
  });

  it("a failing browser provider becomes Browsers: Error: …", async () => {
    const { cua, writes } = await setup({ browser: true, setupBrowser: async () => { throw new Error("The browser access host is unavailable"); } });
    await cua.getState();
    expect(writes.at(-1)!.text).toBe('{"apps":[{"displayName":"Google Chrome","id":"com.google.Chrome","isRunning":true,"lastUsedDate":815702400,"useCount":12055}],"browsers":[],"errors":["Browsers: Error: The browser access host is unavailable"]}');
  });

});

describe("macOS App binding", () => {
  it("observes after a click without a second driver read and honors emit", async () => {
    const { cua, writes, images } = await setup();
    const app = await cua.getApp("TextEdit");
    expect(await app.click(4, { observe: "ax" })).toEqual({ state: "Updated" });
    expect(writes.at(-1)?.text).toBe("Updated");
    expect(images).toHaveLength(0);
    const count = writes.length;
    const both = await app.click([1, 2], { observe: "both", emit: false });
    expect(both.state).toBe("Updated");
    expect(Buffer.from(both.screenshot)).toEqual(PNG);
    expect(images).toHaveLength(0);
    expect(writes).toHaveLength(count);
    expect(fake.requests().filter(p => p.requestType === "ComputerUseIPCAppGetSnapshotRequest")).toHaveLength(1);
    expect(fake.requests().filter(p => p.requestType === "ComputerUseIPCAppPerformActionRequest").map(p => p.request.observe)).toEqual(["ax", "both"]);
  });

  it("keeps the text when the post-click screenshot is unavailable", async () => {
    const { cua, images } = await setup();
    const app = await cua.getApp("TextEdit");
    expect(await app.click(9, { observe: "both" })).toEqual({ state: "Updated" });
    expect(images).toHaveLength(0);
  });

  it("distinguishes post-click stop from a failed action and rejects bad options before dispatch", async () => {
    const { cua, writes } = await setup();
    const app = await cua.getApp("TextEdit");
    await expect(app.click(4, { observe: "invalid" })).rejects.toThrow("observe");
    const r = await app.click(8, { observe: "both" });
    expect(r.observationError).toContain("Session stopped.");
    expect(writes.at(-1)?.text).toContain("Do not repeat");
    expect(fake.requests().filter(p => p.requestType === "ComputerUseIPCAppPerformActionRequest")).toHaveLength(1);
    await expect(app.click(999, { observe: "ax" })).rejects.toThrow("invalid element ID");
  });

  it("getApp emits the state with app-specific instructions on the first state only", async () => {
    const { cua, writes } = await setup();
    const app = await cua.getApp("TextEdit");
    expect(writes.at(-1)).toEqual({ itemId: "cua.state", text: `<app_specific_instructions>\nUse set_value for long text.\n</app_specific_instructions>\n${STATE}` });
    expect(fake.requests().find((p) => p.requestType === "ComputerUseIPCAppGetSnapshotRequest").request).toEqual({ app: "/System/Applications/TextEdit.app", disableDiff: true });
    expect(await app.getAXState()).toBe(STATE);
    expect(fake.requests().at(-1).request).toEqual({ app: "/System/Applications/TextEdit.app", disableDiff: false });
    expect(await (await cua.getApp("Numbers")).getAXState({ emit: false })).toBe(STATE);
    expect(writes.filter((w) => w.text.includes("Numbers note."))).toHaveLength(0);
  });

  it("getScreenshot reads the file and emits the image; missing screenshot throws", async () => {
    const { cua, images } = await setup();
    const app = await cua.getApp("TextEdit");
    const bytes = await app.getScreenshot();
    expect(Buffer.from(bytes)).toEqual(PNG);
    expect(images).toHaveLength(1);
    const both = await app.getAXStateAndScreenshot({ emit: false });
    expect(both.state).toBe(STATE);
    expect(images).toHaveLength(1);
    const numbers = await cua.getApp("Numbers");
    await expect(numbers.getScreenshot()).rejects.toThrow("Screenshot unavailable for /Applications/Numbers.app.");
  });

  it("actions map to driver requests and return undefined without emitting", async () => {
    const { cua, writes } = await setup();
    const app = await cua.getApp("TextEdit");
    const n = writes.length;
    expect(await app.click(12)).toBeUndefined();
    await app.click([640, 480], { mouseButton: "r", clickCount: 2, durationMs: 500, key: "shift" });
    await app.scroll(4, "d", 1.5);
    await app.selectText(3, "hello", { prefix: "say ", selectionType: "cursor_after" });
    await app.pressKey("super+c", { durationMs: 200 });
    await app.typeText("hello tcu");
    await app.paste("# Title", { format: "md" });
    await app.drag([10, 20], [300, 400]);
    expect(writes.length).toBe(n);
    const actions = fake.requests().filter((p) => p.requestType === "ComputerUseIPCAppPerformActionRequest").map((p) => p.request.action);
    expect(actions).toEqual([
      { click: { at: { elementID: { _0: "12" } }, mouseButton: 0, clickCount: 1 } },
      { click: { at: { coordinate: { _0: [640, 480] } }, mouseButton: 1, clickCount: 2, duration: 0.5, key: "shift" } },
      { scroll: { at: { elementID: { _0: "4" } }, direction: "down", pages: 1.5 } },
      { selectText: { elementID: "3", text: "hello", prefix: "say ", selection: "cursor_after" } },
      { pressKey: { _0: "super+c", duration: 0.2 } },
      { type: { _0: "hello tcu" } },
      { paste: { text: "# Title", format: "md" } },
      { drag: { from: [10, 20], to: [300, 400] } },
    ]);
  });

  it("validation strings are exact and nothing reaches the driver", async () => {
    const { cua } = await setup();
    await expect(cua.getApp(42)).rejects.toThrow(/^macOS getApp requires an app name, path, or bundle ID\.$/);
    const app = await cua.getApp("TextEdit");
    const before = fake.requests().length;
    const cases: [() => Promise<unknown>, string][] = [
      [() => app.click(-1), "Element index must be a non-negative integer."],
      [() => app.setValue(1.5, "x"), "Element index must be a non-negative integer."],
      [() => app.click(1, { durationMs: 1.5 }), "durationMs must be an integer from 0 to 30000 milliseconds."],
      [() => app.pressKey("a", { durationMs: 30001 }), "durationMs must be an integer from 0 to 30000 milliseconds."],
      [() => app.click(1, { mouseButton: "x" }), "Invalid mouse button: x"],
      [() => app.scroll(1, "sideways"), "Invalid scroll direction: sideways"],
      [() => app.scroll(1, "down", { pixels: 300 }), "macOS scroll accepts pages, not pixels."],
      [() => app.scroll(1, "down", 0), "pages must be greater than 0"],
      [() => app.scroll(1, "down", -2), "pages must be greater than 0"],
      [() => app.typeText("hi", 3), "Typing into a specific element is only supported on Linux."],
    ];
    for (const [fn, message] of cases) await expect(fn()).rejects.toThrow(new RegExp(`^${message.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}$`));
    expect(fake.requests().length).toBe(before);
  });

  it("driver errors surface as Error(message)", async () => {
    const { cua } = await setup();
    const app = await cua.getApp("TextEdit");
    await expect(app.click(999)).rejects.toThrow(/^999 is an invalid element ID$/);
  });

  it("only enabled surfaces get methods", async () => {
    const { cua } = await setup({ computer: false, browser: false });
    expect(cua.getApp).toBeUndefined();
    expect(typeof cua.getState).toBe("function");
  });
});

describe("globals entry", () => {
  afterEach(() => { delete (globalThis as any).nodeRepl; delete (globalThis as any).cua; vi.resetModules(); });
  const load = () => import("../src/kernel/globals.js");
  it("requires TCU_ENABLED_SURFACES", async () => {
    (globalThis as any).nodeRepl = { env: {} };
    await expect(load()).rejects.toThrow("TCU_ENABLED_SURFACES is required");
  });
  it("rejects unknown surfaces", async () => {
    vi.resetModules();
    (globalThis as any).nodeRepl = { env: { TCU_ENABLED_SURFACES: "computer,phone" } };
    await expect(load()).rejects.toThrow("unknown TCU_ENABLED_SURFACES surface=phone");
  });
  it("installs cua with initialize = getState", async () => {
    vi.resetModules();
    const desktop = createDesktopService({ driver: client, target: "mac" });
    (globalThis as any).nodeRepl = fakeNodeRepl({ desktop }, { TCU_ENABLED_SURFACES: "computer" }).nodeRepl;
    await load();
    const cua = (globalThis as any).cua;
    expect(cua.initialize).toBe(cua.getState);
    expect(cua.computer.target).toBe("mac");
    expect(cua.getBrowser).toBeUndefined();
  });
});
