// Unit checks for browser-service logic that needs no browser: site permissions, docs gating, setup, key chords.
import { mkdtempSync, rmSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, test } from "vitest";
import { SitePermissions } from "../src/permissions.js";
import { createBrowserService, type ExecContext } from "../src/service.js";
import { chordEvents, isClipboardShortcut, parseChord } from "../src/keys.js";
import { memberSupported } from "../src/manifest.js";

const turn = { sessionId: "s1", turnId: "t1" };
const ctx = (): ExecContext => ({
  execId: "x", requestMeta: null, turn, write: () => {}, emitImage: () => {}, setResponseMeta: () => {}, signal: new AbortController().signal,
});

describe("site permissions", () => {
  test("sites need no approval; only the denied list refuses", () => {
    const dir = mkdtempSync(join(tmpdir(), "tcu-perm-"));
    try {
      const p = new SitePermissions(dir);
      p.check("https://anything.example/a"); // no config, nobody asked
      p.check("about:blank");
      mkdirSync(dir, { recursive: true });
      // Old approval keys are ignored; `denied` matches an origin, a host or a hostname.
      writeFileSync(join(dir, "config.json"), JSON.stringify({ approvalMode: "ask", origins: { allowed: ["https://old.example"], denied: ["https://bad.example", "worse.example"] } }));
      expect(() => p.check("https://bad.example/a")).toThrow("Browser use is not allowed on https://bad.example.");
      expect(() => p.check("http://worse.example:8080/")).toThrow("Browser use is not allowed on http://worse.example:8080.");
      p.check("https://good.example/a");
      p.check("http://localhost:3000/x");
      expect(p.config()).toEqual({ origins: { denied: ["https://bad.example", "worse.example"] }, fullCdpAccessEnabled: false });
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });
});

describe("service without browsers", () => {
  const svc = createBrowserService({ homeDir: mkdtempSync(join(tmpdir(), "tcu-svc-")), chromium: false, discoverSockets: false, mcpapps: false });
  test("setup returns a manifest and rejects unknown environments", async () => {
    const r: any = await svc.handleRpc({ method: "setup", params: { environment: "desktop" } }, ctx());
    expect(r.disabledMemberIds).toContain("Tab.requestUserTakeover");
    expect(r.apiManifest.members.some((m: any) => m.id === "Tab.ax")).toBe(true);
    await expect(svc.handleRpc({ method: "setup", params: { environment: "nope" } }, ctx())).rejects.toThrow("Invalid TCU_BROWSER_ENV");
  });
  test("documentation gating", async () => {
    const run = (type: string, p = {}) => svc.handleRpc({ method: "execute", params: { type, ...p } }, ctx());
    await expect(run("tab_cdp_call", { browser_id: "iab", tab_id: "1", method: "DOM.enable" })).rejects.toThrow(
      'Required documentation has not been read: "confirmations". Read the instructions with await agent.documentation.get("confirmations")');
    expect(await run("get_documentation", { name: "confirmations" })).toContain("## Confirmations");
    await expect(run("tab_cdp_call", { browser_id: "iab", tab_id: "1", method: "DOM.enable" })).rejects.toThrow("Browser iab is not available.");
    await expect(run("tab_siwc_detect", { browser_id: "iab", tab_id: "1" })).rejects.toThrow("tab_siwc_detect is not supported by Other Mouse.");
    expect(await run("list_browsers")).toEqual([]);
  });
});

describe("member support", () => {
  test("Tab.ax on for iab/extension, off for mcpapps; user tabs only on extension", () => {
    expect(memberSupported("Tab.ax", { type: "iab" })).toBe(true);
    expect(memberSupported("Tab.ax", { type: "mcpapps", apiSupportOverrides: { "Tab.ax": false } })).toBe(false);
    expect(memberSupported("Browser.user", { type: "iab", apiSupportOverrides: { "Browser.user": false } })).toBe(false);
    expect(memberSupported("Browser.user", { type: "extension" })).toBe(true);
    expect(memberSupported("Tab.cua", { type: "iab" })).toBe(false);
  });
});

describe("key chords", () => {
  test("parse and events", () => {
    const c = parseChord("ctrl+shift+a");
    expect(c.modifiers).toBe(2 | 8);
    expect(c.key?.code).toBe("KeyA");
    const { down, up } = chordEvents(c);
    expect(down.map((e) => e.key)).toEqual(["Control", "Shift", "a"]);
    expect(up.map((e) => e.key)).toEqual(["a", "Shift", "Control"]);
    expect(parseChord("Return").key?.key).toBe("Enter");
    expect(parseChord("plus").key?.text).toBe("+");
    expect(() => parseChord("Nope")).toThrow("Unknown key: Nope");
    expect(isClipboardShortcut(parseChord("super+v"))).toBe(true);
    expect(isClipboardShortcut(parseChord("super+a"))).toBe(false);
  });
});
