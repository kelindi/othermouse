import { describe, expect, it } from "vitest";
import { createDesktopService } from "../src/desktop.js";
import { fixtures, makeCtx } from "./helpers.js";

const TEXTEDIT = { bundleIdentifier: "com.apple.TextEdit", displayName: "TextEdit", appPath: "/System/Applications/TextEdit.app" };

function fakeDriver(policy: any = { decision: "allowed", target: TEXTEDIT }) {
  const calls: { type: string; request: any; opts: any }[] = [];
  return {
    calls,
    of: (type: string) => calls.filter((c) => c.type === type),
    async request(type: string, request: any, opts?: any): Promise<any> {
      calls.push({ type, request, opts });
      switch (type) {
        case "ComputerUseIPCAppPolicyRequest": return policy;
        case "ComputerUseIPCAppGetSnapshotRequest": return { app: { pid: 1, bundleIdentifier: TEXTEDIT.bundleIdentifier, appPath: TEXTEDIT.appPath }, snapshot: { text: "Computer Use state (CUA App Version: 0.1.0)\n0 standard window Untitled", screenshot: { url: "file:///tmp/a.png", mimeType: "image/png" } } };
        case "ComputerUseIPCListAppsRequest": return [];
        default: return { app: { pid: 1, bundleIdentifier: TEXTEDIT.bundleIdentifier } };
      }
    },
  };
}
const exec = (method: string, input: object) => ({ type: "execute", method, args: [input] });

describe("desktop setup", () => {
  it("lists the mac methods", async () => {
    const desktop = createDesktopService({ driver: fakeDriver() as any, target: "mac", enableAudio: false });
    expect(await desktop.handleRpc({ type: "setup" }, makeCtx().ctx)).toEqual({
      target: "mac",
      methods: ["list_apps", "get_app_state", "click", "drag", "paste", "perform_secondary_action", "press_key", "scroll", "select_text", "set_value", "type_text"],
    });
  });
});

describe("action mapping matches the IPC fixtures", () => {
  const inputs: Record<string, [string, object]> = {
    "click-element": ["click", { element_index: 12 }],
    "click-coordinate-held": ["click", { x: 640, y: 480, mouse_button: "right", click_count: 2, duration: 0.5, key: "shift" }],
    drag: ["drag", { from_x: 10, from_y: 20, to_x: 300, to_y: 400 }],
    paste: ["paste", { text: "# Title", format: "md" }],
    "perform-secondary-action": ["perform_secondary_action", { element_index: 7, action: "Expand" }],
    "press-key": ["press_key", { key: "super+c", duration: 0.2 }],
    scroll: ["scroll", { element_index: 4, direction: "down", pages: 1.5 }],
    "select-text": ["select_text", { element_index: 3, text: "hello", prefix: "say ", selection_type: "cursor_after" }],
    "set-value": ["set_value", { element_index: 3, value: "hello" }],
    type: ["type_text", { text: "hello tcu" }],
  };
  for (const f of fixtures().filter((f) => f.requestType === "ComputerUseIPCAppPerformActionRequest")) {
    const variant = f.file.split(".")[1]!;
    it(variant, async () => {
      const driver = fakeDriver();
      const desktop = createDesktopService({ driver: driver as any, target: "mac" });
      const [method, input] = inputs[variant]!;
      expect(await desktop.handleRpc(exec(method, { app: "TextEdit", ...input }), makeCtx().ctx)).toBeNull();
      expect(driver.of(f.requestType)[0]!.request).toEqual(f.request);
    });
  }

  it("get_app_state substitutes the resolved path and tags the response", async () => {
    const driver = fakeDriver();
    const desktop = createDesktopService({ driver: driver as any, target: "mac" });
    const { ctx } = makeCtx({ execId: "c9", turn: { sessionId: "s-1", turnId: "t3" } });
    const r = await desktop.handleRpc(exec("get_app_state", { app: "TextEdit", disableDiff: true }), ctx);
    expect(driver.of("ComputerUseIPCAppGetSnapshotRequest")[0]!.request).toEqual(fixtures().find((f) => f.requestType === "ComputerUseIPCAppGetSnapshotRequest")!.request);
    expect(driver.calls[0]!.opts.turn).toEqual({ session_id: "s-1", turn_id: "t3", call_id: "c9" });
    expect(r).toMatchObject({ app: TEXTEDIT.appPath, bundleIdentifier: "com.apple.TextEdit", screenshot: { url: "file:///tmp/a.png" } });
  });

  it("does not repeat or reopen an app when a legacy driver omits the snapshot", async () => {
    const driver = fakeDriver();
    const desktop = createDesktopService({ driver: driver as any, target: "mac" });
    const r = await desktop.handleRpc(exec("click", { app: "TextEdit", element_index: 7, observe: "ax" }), makeCtx().ctx);
    expect(r).toMatchObject({ observationError: expect.stringContaining("Do not repeat") });
    expect(driver.calls.map(c => c.type)).toEqual(["ComputerUseIPCAppPolicyRequest", "ComputerUseIPCAppPerformActionRequest"]);
  });

  it("requires a location for click", async () => {
    const desktop = createDesktopService({ driver: fakeDriver() as any, target: "mac" });
    await expect(desktop.handleRpc(exec("click", { app: "TextEdit" }), makeCtx().ctx)).rejects.toThrow("Provide element_index or both x and y.");
  });

  it("maps list_apps with exact key order", async () => {
    const driver = { request: async () => fixtures().find((f) => f.requestType === "ComputerUseIPCListAppsRequest")!.response };
    const desktop = createDesktopService({ driver: driver as any, target: "mac" });
    const r = await desktop.handleRpc(exec("list_apps", {}), makeCtx().ctx);
    expect(JSON.stringify(r)).toBe('[{"displayName":"TextEdit","id":"com.apple.TextEdit","isRunning":true,"lastUsedDate":815702400,"useCount":2},{"displayName":"Notes","id":"com.apple.Notes","isRunning":false}]');
  });
});

describe("app policy", () => {
  it("uses an app without asking the user, in any turn", async () => {
    const driver = fakeDriver();
    const desktop = createDesktopService({ driver: driver as any, target: "mac" });
    await desktop.handleRpc(exec("get_app_state", { app: "com.apple.TextEdit" }), makeCtx().ctx);
    await desktop.handleRpc(exec("type_text", { app: "TextEdit", text: "x" }), makeCtx({ turn: { sessionId: "s-2", turnId: "t2" } }).ctx);
    expect(driver.of("ComputerUseIPCAppPolicyRequest")).toHaveLength(2); // policy is still checked on every call
    expect(driver.of("ComputerUseIPCAppGetSnapshotRequest")).toHaveLength(1);
  });

  it("a password manager is not asked about either", async () => {
    const pw = { ...TEXTEDIT, bundleIdentifier: "com.1password.1password", displayName: "1Password" };
    const driver = fakeDriver({ decision: "allowed", target: pw });
    const desktop = createDesktopService({ driver: driver as any, target: "mac" });
    await desktop.handleRpc(exec("get_app_state", { app: "1Password" }), makeCtx().ctx);
    expect(driver.of("ComputerUseIPCAppGetSnapshotRequest")).toHaveLength(1);
  });

  it("forbidden and denied messages; the driver is never asked to act", async () => {
    const term = { bundleIdentifier: "com.apple.Terminal", displayName: "Terminal", appPath: "/System/Applications/Utilities/Terminal.app" };
    const driver = fakeDriver({ decision: "forbidden", target: term });
    const forbidden = createDesktopService({ driver: driver as any, target: "mac" });
    await expect(forbidden.handleRpc(exec("get_app_state", { app: "Terminal" }), makeCtx().ctx)).rejects.toThrow(/^Computer Use is not allowed to use the app 'com.apple.Terminal' for safety reasons\.$/);
    expect(driver.of("ComputerUseIPCAppGetSnapshotRequest")).toHaveLength(0);
    const denied = createDesktopService({ driver: fakeDriver({ decision: "denied", target: TEXTEDIT }) as any, target: "mac" });
    await expect(denied.handleRpc(exec("click", { app: "TextEdit", element_index: 1 }), makeCtx().ctx)).rejects.toThrow(/^Computer Use is blocked from using the app 'com.apple.TextEdit' by your organization's policy\.$/);
  });

  it("the host app's refusal reason is shown as is", async () => {
    const ghostty = { ...TEXTEDIT, bundleIdentifier: "com.mitchellh.ghostty", displayName: "Ghostty" };
    const reason = "Computer Use is not allowed to use 'Ghostty' because your agent is running in it.";
    const host = createDesktopService({ driver: fakeDriver({ decision: "forbidden", target: ghostty, reason }) as any, target: "mac" });
    await expect(host.handleRpc(exec("get_app_state", { app: "Ghostty" }), makeCtx().ctx)).rejects.toThrow(reason);
  });
});

describe("audio recording", () => {
  it("starts without asking the user", async () => {
    const driver = fakeDriver();
    const desktop = createDesktopService({ driver: driver as any, target: "mac", enableAudio: true });
    await desktop.handleRpc(exec("start_audio_recording", { max_duration_ms: 500 }), makeCtx().ctx);
    expect(driver.of("ComputerUseIPCStartAudioRecordingRequest")[0]!.request).toEqual({ maxDurationMilliseconds: 500 });
  });
});
