import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { DriverClient } from "../../driver.js";
import { checkApp, type ExecContext, type HostService } from "../../desktop.js";
import { createCua } from "../../kernel/cua.js";
import { fakeNodeRepl, startFakeDriver, type Handler } from "../../../test/helpers.js";
import { unknownElement } from "../linux/index.js";
import { createWindowsDesktop, windowsPolicy } from "./index.js";
import { parseSid, privateWindowsDriver, windowsDriverPath, windowsPipePath } from "./launch.js";

// ---- wiring: what desktop.ts does for target "windows", and a fake driver with Notepad + Windows Terminal ----

const METHODS = [
  "get_window_state", "get_screenshot", "list_apps", "list_windows", "click", "scroll", "drag", "drag_handle", "move",
  "move_relative", "press_key", "key_down", "key_up", "type_text", "type_characters", "activate_window", "launch_app",
  "perform_secondary_action", "clipboard_read", "clipboard_write", "clipboard_release", "get_window", "set_value",
];

function service(socketPath: string): HostService {
  const desktop = createWindowsDesktop(new DriverClient({ socketPath, launch: false }), (d, ctx, app) => checkApp(d, ctx as ExecContext, app));
  return {
    async handleRpc(request, ctx) {
      const req = request as { type?: string; method?: string; args?: unknown[] };
      if (req.type === "setup") return { target: "windows", methods: METHODS };
      return desktop.execute(String(req.method), (req.args?.[0] ?? {}) as Record<string, unknown>, ctx);
    },
  };
}

const NOTEPAD = { id: 330482, app: "notepad", title: "Untitled - Notepad" };
const PROMPT = { id: 77, app: "consent", title: "User Account Control" };
const fixture = (name: string) => new URL(`../../kernel/windows/fixtures/${name}`, import.meta.url);
const SHOT = `data:image/jpeg;base64,${Buffer.from([0xff, 0xd8, 0xff, 0xe0]).toString("base64")}`;

function windowsDriver(state: (req: any) => unknown = () => JSON.parse(readFileSync(fixture("notepad-main.json"), "utf8")), extra: Handler = () => null) {
  return startFakeDriver((type, req, params) => {
    switch (type) {
      case "DesktopWindows.list_apps":
        return [
          { id: "notepad", displayName: "Notepad", isRunning: true, windows: [NOTEPAD] },
          { id: "consent", displayName: "User Account Control", isRunning: true, windows: [PROMPT] },
        ];
      case "DesktopWindows.list_windows":
        return [NOTEPAD, PROMPT];
      case "DesktopWindows.get_window":
        if (req.id === NOTEPAD.id) return NOTEPAD;
        if (req.id === PROMPT.id) return PROMPT;
        throw Object.assign(new Error(`Window ${req.id} is unavailable.`), { code: -10101, name: "invalidRequest" });
      case "DesktopWindows.get_window_state":
        return state(req);
      default:
        return extra(type, req, params);
    }
  });
}

async function setup(state?: (req: any) => unknown, extra?: Handler) {
  const d = await windowsDriver(state, extra);
  const { nodeRepl, writes, images } = fakeNodeRepl({ desktop: service(d.socketPath) }, { TCU_PLATFORM: "win32" });
  const { cua } = (await createCua(nodeRepl as never, { browser: false, computer: true, readDoc: () => "docs" })) as { cua: any };
  return { d, cua, writes, images };
}

describe("windows host", () => {
  // Driver-shaped Notepad trees (native/windows/src/tree.rs field list): raw → id compaction → render → binding join.
  // Built by hand from Notepad's UIA structure; replace them with recordings (native/windows/TESTING.md §4).
  for (const name of ["notepad-main", "notepad-dialog"]) {
    it(`renders the ${name} fixture`, async () => {
      const { d, cua, writes } = await setup(() => JSON.parse(readFileSync(fixture(`${name}.json`), "utf8")));
      await cua.getApp({ windowId: NOTEPAD.id });
      const text = `${writes.at(-1)!.text}\n`;
      if (process.env.TCU_WRITE_FIXTURES === "1") writeFileSync(fixture(`${name}.expected.txt`), text);
      expect(text).toBe(readFileSync(fixture(`${name}.expected.txt`), "utf8"));
      await d.close();
    });
  }

  it("classifies apps by executable", () => {
    expect(windowsPolicy("windowsterminal", "Terminal").decision).toBe("allowed");
    expect(windowsPolicy("C:\\Windows\\System32\\cmd.exe").decision).toBe("allowed");
    expect(windowsPolicy("codex").decision).toBe("allowed");
    expect(windowsPolicy("consent").decision).toBe("forbidden");
    expect(windowsPolicy("msedge", "Microsoft Edge")).toMatchObject({ decision: "allowed", target: { bundleIdentifier: "msedge" } });
    expect(windowsPolicy("KeePassXC.exe").decision).toBe("allowed");
    expect(windowsPolicy("notepad", "Notepad")).toMatchObject({ decision: "allowed", target: { displayName: "Notepad" } });
  });

  it("checks policy without asking, maps element indices to native ids and forwards DesktopWindows requests", async () => {
    const { d, cua } = await setup();
    expect(cua.computer.target).toBe("windows");
    const app = await cua.getApp({ windowId: NOTEPAD.id });
    expect(d.requests().find((r) => r.requestType === "DesktopWindows.get_window_state").request).toEqual({ window: NOTEPAD.id, include_text: true, include_screenshot: false });

    await app.click(1);
    expect(d.requests().at(-1)).toMatchObject({ requestType: "DesktopWindows.click", request: { window: NOTEPAD.id, element_id: "42.264040", mouse_button: "left", click_count: 1 } });
    expect(d.requests().at(-1).request.element_index).toBeUndefined();
    await app.setValue(1, "replaced");
    expect(d.requests().at(-1)).toMatchObject({ requestType: "DesktopWindows.set_value", request: { element_id: "42.264040", value: "replaced" } });
    await app.performSecondaryAction(14, "Expand");
    expect(d.requests().at(-1).request).toMatchObject({ element_id: "42.330482.2.-1.1.1", action: "Expand" });
    await app.typeText("hi");
    await app.paste("multi\nline");
    expect(d.requests().slice(-2).map((r) => r.request)).toEqual([{ window: NOTEPAD.id, text: "hi" }, { window: NOTEPAD.id, text: "multi\nline" }]);
    await app.pressKey("ctrl+s");
    expect(d.requests().at(-1)).toMatchObject({ requestType: "DesktopWindows.press_key", request: { window: NOTEPAD.id, key: "ctrl+s" } });
    await expect(app.click(999)).rejects.toThrow(unknownElement("999"));
    await d.close();
  });

  it("keeps the Windows binding errors exact", async () => {
    const { d, cua } = await setup();
    await expect(cua.getApp("notepad")).rejects.toThrow("windows getApp requires { windowId } from listApps() or listWindows().");
    await expect(cua.getApp({ windowId: 5 })).rejects.toThrow("Window 5 is unavailable.");
    await expect(cua.getApp({ windowId: PROMPT.id })).rejects.toThrow("Computer Use is not allowed to use the app 'consent' for safety reasons.");
    const app = await cua.getApp({ windowId: NOTEPAD.id });
    await expect(app.click([5, 5], { key: "ctrl" })).rejects.toThrow("Held clicks are unavailable on Windows.");
    await expect(app.click(1, { durationMs: 100 })).rejects.toThrow("Held clicks are unavailable on Windows.");
    await expect(app.pressKey("a", { durationMs: 10 })).rejects.toThrow("Held clicks are unavailable on Windows.");
    await expect(app.typeText("x", 1)).rejects.toThrow("Typing into a specific element is only supported on Linux.");
    await expect(app.getScreenshot({ emit: false })).rejects.toThrow("Windows screenshots are displayed by Desktop; emit: false is unavailable.");
    await d.close();
  });

  it("returns screenshot regions and routes coordinates through screenshotId", async () => {
    const regions = [
      { id: "330482", z_index: 0, data_url: SHOT, origin_x: 208, origin_y: 108, width: 1004, height: 613 },
      { id: "65890", z_index: 1, data_url: SHOT, origin_x: 216, origin_y: 159, width: 180, height: 240 },
    ];
    let multi = false;
    const state = (req: any) => ({ ...JSON.parse(readFileSync(fixture("notepad-main.json"), "utf8")), ...(req.include_screenshot ? { screenshots: multi ? regions : regions.slice(0, 1) } : {}) });
    const { d, cua, writes, images } = await setup(state);
    const app = await cua.getApp({ windowId: NOTEPAD.id });

    const one = await app.getScreenshot();
    expect([...one]).toEqual([0xff, 0xd8, 0xff, 0xe0]);
    await app.click([10, 20]);
    expect(d.requests().at(-1).request).toEqual({ window: NOTEPAD.id, x: 10, y: 20, screenshotId: "330482", mouse_button: "left", click_count: 1 });
    await app.scroll([400, 300], "up", { pixels: 600 });
    expect(d.requests().at(-1).request).toEqual({ window: NOTEPAD.id, x: 400, y: 300, screenshotId: "330482", scrollX: 0, scrollY: -600 });

    multi = true;
    const list = await app.getScreenshot();
    expect(list.map((r: any) => r.id)).toEqual(["330482", "65890"]);
    expect(writes.at(-1)!.text).toBe('Image 1: screenshotId="330482"\nImage 2: screenshotId="65890"');
    expect(images.length).toBe(3);
    await expect(app.click([10, 20])).rejects.toThrow("Coordinate input requires screenshotId when the window has multiple screenshot regions.");
    await expect(app.click([10, 20], { screenshotId: "1" })).rejects.toThrow("screenshotId must match a region from the latest screenshot observation.");
    await app.drag([1, 2], [3, 4], { screenshotId: "65890" });
    expect(d.requests().at(-1).request).toEqual({ window: NOTEPAD.id, from_x: 1, from_y: 2, to_x: 3, to_y: 4, screenshotId: "65890" });
    await app.getAXState(); // an AX-only read forgets the regions
    await app.click([10, 20]);
    expect(d.requests().at(-1).request.screenshotId).toBeUndefined();
    await d.close();
  });

  it("finds the pipe and the driver binary", () => {
    expect(parseSid('"desktop-1\\user","S-1-5-21-1111111111-2222222222-3333333333-1001"\r\n')).toBe("S-1-5-21-1111111111-2222222222-3333333333-1001");
    expect(windowsPipePath({}, () => "S-1-5-21-1")).toBe("\\\\.\\pipe\\tcu-S-1-5-21-1");
    expect(windowsPipePath({ TCU_DRIVER_SOCKET: "\\\\.\\pipe\\x" }, () => null)).toBe("\\\\.\\pipe\\x");
    expect(() => windowsPipePath({}, () => null)).toThrow("Could not determine the current Windows user's SID (whoami /user).");
    const priv = privateWindowsDriver("\\\\.\\pipe\\tcu-S-1", 42);
    expect(priv.socket).toBe("\\\\.\\pipe\\tcu-S-1-host-42");
    expect(priv.token.length).toBeGreaterThanOrEqual(32);
    const bin = path.join(mkdtempSync(path.join(os.tmpdir(), "tcu-bin-")), "tcu-windows-driver.exe");
    writeFileSync(bin, "");
    expect(windowsDriverPath({ TCU_WINDOWS_DRIVER: bin })).toBe(bin);
    expect(windowsDriverPath({ PATH: path.dirname(bin), TCU_HOME: "/nonexistent" }, (p) => p === bin)).toBe(bin);
  });
});
