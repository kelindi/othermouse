import { chmodSync, mkdtempSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { DriverClient } from "../../driver.js";
import { createDesktopService } from "../../desktop.js";
import { createCua } from "../../kernel/cua.js";
import { fakeNodeRepl, makeCtx, startFakeDriver } from "../../../test/helpers.js";
import { ElementIds, linuxDriverPath, linuxPolicy, privateLinuxDriver, unknownElement } from "./index.js";

const tree = () => ({
  id: ":1.5/root", role: "frame", name: "Doc - gedit", states: ["enabled"],
  children: [{ id: ":1.5/text", role: "text", states: ["enabled", "editable", "focused"], value: "hi" }],
});
const WIN = { app: "org.gnome.gedit", id: 42, title: "Doc - gedit" };

/** A fake Linux driver: gedit window 42 whose dialog 43 is followed when asked. */
async function linuxDriver() {
  return startFakeDriver((type, req) => {
    switch (type) {
      case "DesktopLinux.list_apps": return [{ id: "org.gnome.gedit", name: "Text Editor", windows: [WIN] }, { id: "gcr-prompter", name: "Authentication", windows: [{ app: "gcr-prompter", id: 7 }] }];
      case "DesktopLinux.list_windows": return [WIN];
      case "DesktopLinux.get_window_state": return { window: req.window, app: "org.gnome.gedit", title: WIN.title, accessibility_source: "at_spi", ax_tree: tree() };
      default: return null;
    }
  });
}

describe("linux host", () => {
  it("compacts native ids per window, stably across reads", () => {
    const ids = new ElementIds();
    const a = ids.compact(1, tree());
    expect([a.id, a.children![0]!.id]).toEqual(["0", "1"]);
    const b = ids.compact(1, { ...tree(), children: [{ id: ":1.5/new", role: "button", states: [] }, ...tree().children] });
    expect(b.children!.map((c) => c.id)).toEqual(["2", "1"]);
    expect(ids.native(1, 1)).toBe(":1.5/text");
    expect(() => ids.native(2, 1)).toThrow(unknownElement("1"));
    expect(unknownElement("7")).toBe("Unknown element ID 7 for this window; refresh get_window_state()");
  });

  it("classifies apps", () => {
    expect(linuxPolicy("org.gnome.Console", "Console").decision).toBe("allowed");
    expect(linuxPolicy("kitty").decision).toBe("allowed");
    expect(linuxPolicy("codex").decision).toBe("allowed");
    expect(linuxPolicy("gcr-prompter").decision).toBe("forbidden");
    expect(linuxPolicy("org.mozilla.firefox", "Firefox").decision).toBe("allowed");
    expect(linuxPolicy("org.keepassxc.KeePassXC").decision).toBe("allowed");
    expect(linuxPolicy("org.gnome.gedit", "Text Editor")).toMatchObject({ decision: "allowed", target: { displayName: "Text Editor" } });
  });

  it("checks policy without asking, maps element ids and forwards DesktopLinux requests", async () => {
    const d = await linuxDriver();
    const desktop = createDesktopService({ target: "linux", driver: new DriverClient({ socketPath: d.socketPath, launch: false }) });
    const { ctx } = makeCtx();
    const exec = (method: string, input: object) => desktop.handleRpc({ type: "execute", method, args: [input] }, ctx);
    expect(await desktop.handleRpc({ type: "setup" }, ctx)).toMatchObject({ target: "linux", methods: expect.arrayContaining(["get_window_state", "type_characters", "drag_handle"]) });

    const state = (await exec("get_window_state", { window: 42, include_screenshot: false, follow_focused_modal: true })) as any;
    expect(state.ax_tree.children[0].id).toBe("1");

    await exec("type_text", { window: 42, text: "x", element_id: "1" });
    expect(d.requests().at(-1)).toMatchObject({ requestType: "DesktopLinux.type_text", request: { window: 42, text: "x", element_id: ":1.5/text" } });
    await expect(exec("click", { window: 42, element_id: "9" })).rejects.toThrow(unknownElement("9"));
    await expect(exec("get_window_state", { window: 7 })).rejects.toThrow("Computer Use is not allowed to use the app 'gcr-prompter' for safety reasons.");
    await expect(exec("get_window_state", { window: 99 })).rejects.toThrow("Window 99 is unavailable.");
    expect(await exec("clipboard_read", {})).toBeNull(); // not window-targeting: no gate
    await d.close();
  });

  it("gives every launching client a private, token-gated driver socket", async () => {
    const a = privateLinuxDriver("/run/user/1000/tcu/tcu.sock", 123);
    expect(a.socket).toBe("/run/user/1000/tcu/host-123.sock");
    expect(a.token).toMatch(/^[\w-]{43}$/);
    expect(privateLinuxDriver("/x/tcu.sock").token).not.toBe(a.token);
    const d = await linuxDriver();
    const client = new DriverClient({ socketPath: d.socketPath, launch: false, token: a.token });
    await client.request("DesktopLinux.list_windows", {});
    client.close();
    expect(d.received.every((m) => m.params.authToken === a.token)).toBe(true);
    await d.close();
  });

  it("binds a window through the cua API and keeps Linux errors exact", async () => {
    const d = await linuxDriver();
    const desktop = createDesktopService({ target: "linux", driver: new DriverClient({ socketPath: d.socketPath, launch: false }) });
    const { nodeRepl, writes } = fakeNodeRepl({ desktop }, { TCU_PLATFORM: "linux" });
    const { cua } = (await createCua(nodeRepl as never, { browser: false, computer: true, readDoc: () => "docs" })) as { cua: any };
    await expect(cua.getApp("gedit")).rejects.toThrow("linux getApp requires { windowId } from listApps() or listWindows().");
    await expect(cua.getApp({ windowId: 5 })).rejects.toThrow("Window 5 is unavailable.");
    const app = await cua.getApp({ windowId: 42 });
    expect(writes.at(-1)!.text).toBe("Accessibility source: at_spi\n0 frame Doc - gedit\n\t1 text (focused, settable) Value: hi");
    await expect(app.selectText(1, "hi")).rejects.toThrow("selectText is unavailable on Linux.");
    await expect(app.setValue(1, "x")).rejects.toThrow("setValue is unavailable on Linux; use click, pressKey, and typeText.");
    await app.scroll(1, "down", { pixels: 300 });
    expect(d.requests().at(-1)).toMatchObject({ requestType: "DesktopLinux.scroll", request: { window: 42, direction: "down", element_id: ":1.5/text", pixels: 300 } });
    await d.close();
  });

  it("finds the driver binary", () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "tcu-bin-"));
    const bin = path.join(dir, "tcu-linux-driver");
    writeFileSync(bin, "#!/bin/sh\n");
    chmodSync(bin, 0o755);
    expect(linuxDriverPath({ TCU_LINUX_DRIVER: bin })).toBe(bin);
    expect(linuxDriverPath({ PATH: dir, TCU_HOME: "/nonexistent" })).toMatch(/tcu-linux-driver$/);
  });
});
