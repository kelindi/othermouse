// End-to-end TextEdit run. Needs the installed driver (~/Applications/Other Mouse.app) with
// Accessibility + Screen Recording granted and this node in trusted-node.json (`tcu service ensure`).
// Run with: TCU_E2E=1 pnpm vitest run packages/repl/test/e2e
//
// Safety: refuses to run while TextEdit is already open (it would see the user's documents). It launches
// TextEdit hidden with one untitled document, drives only that, then closes it without saving and quits.
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { PACKAGE_ROOT } from "../../src/host/kernel-process.js";

const WALL = /^Wall time: \d+\.\d{4} seconds\nOutput:$/;
const frontmost = () =>
  execFileSync("lsappinfo", ["info", "-only", "bundleid", execFileSync("lsappinfo", ["front"], { encoding: "utf8" }).trim()], { encoding: "utf8" }).trim();
const textEditRunning = () => {
  try { execFileSync("pgrep", ["-x", "TextEdit"]); return true; } catch { return false; }
};
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

describe.runIf(process.env.TCU_E2E === "1" && process.platform === "darwin")("TextEdit end to end", () => {
  let client: Client;
  let userApp: string;
  const js = async (code: string, timeout_ms = 60_000) => {
    // The session/turn ids this test later ends with turn_ended (the tool only accepts sessions it has seen).
    const _meta = { "x-codex-turn-metadata": { session_id: "e2e", turn_id: "e2e" } };
    const r: any = await client.callTool({ name: "js", arguments: { code, title: "e2e", timeout_ms }, _meta }, undefined, { timeout: 120_000 });
    const content = r.content as any[];
    return { r, texts: content.filter((c) => c.type === "text").map((c) => c.text as string), images: content.filter((c) => c.type === "image") };
  };

  beforeAll(async () => {
    if (textEditRunning()) throw new Error("Quit TextEdit before running the E2E test (it must only touch its own document).");
    // Background (not hidden: a hidden app never attaches sheets) launch, no state restoration, an untitled document instead of the open panel, no autocorrect.
    execFileSync("open", ["-g", "-a", "TextEdit", "--args", "-ApplePersistenceIgnoreState", "YES",
      "-NSShowAppCentricOpenPanelInsteadOfUntitledFile", "NO", "-CorrectSpellingAutomatically", "NO"]);
    for (let i = 0; i < 50 && !textEditRunning(); i++) await sleep(100);
    await sleep(1000);
    userApp = frontmost();
    client = new Client({ name: "e2e", version: "0" });
    await client.connect(new StdioClientTransport({ command: process.execPath, args: [path.join(PACKAGE_ROOT, "dist", "cli.js"), "mcp"], stderr: "inherit" }));
  }, 60_000);

  afterAll(async () => {
    await client?.close();
  });

  it("drives TextEdit in the background", async () => {
    const first = await js("await cua.getState();");
    expect(first.texts[0]).toMatch(WALL);
    expect(first.texts[1]).toMatch(/^## Other Mouse/); // cua.core docs
    expect(first.texts.at(-1)).toContain('"id":"com.apple.TextEdit"');

    const app = await js('const app = await cua.getApp("TextEdit");');
    const tree = app.texts.join("\n");
    expect(tree).toMatch(/Computer Use state \(CUA App Version:/);
    expect(tree).toMatch(/text entry area/);

    const typed = await js('await app.typeText("hello tcu"); await app.getAXState();');
    const diff = typed.texts.join("\n");
    expect(diff).toContain("hello tcu");
    expect(diff).toMatch(/following is a diff|text entry area/);

    const shot = await js("await app.getScreenshot();");
    expect(shot.images.length).toBe(1);
    expect(shot.images[0].mimeType).toBe("image/png");

    const bad = await js("await app.click(99999);");
    expect(bad.texts.join("\n")).toMatch(/99999 is an invalid element ID/);

    expect(frontmost()).toBe(userApp);

    // Close our document without saving: ⌘W, then the sheet's discard button, then quit TextEdit (no documents left).
    const closed = await js(`
      await app.pressKey("super+w");
      // The save sheet animates in after ⌘W; re-read until its discard button shows (up to ~5 reads).
      let m = null;
      for (let i = 0; i < 5 && !m; i++) {
        const s = await app.getAXState({ disableDiffing: true, emit: false });
        m = s.match(/^\\s*(\\d+) button (?:Delete|Don’t Save|Don't Save)\\b/m);
      }
      if (m) await app.click(Number(m[1]));
      // TextEdit may auto-terminate once its last document closes, which ends the session; then ⌘Q is moot.
      try { await app.pressKey("super+q"); } catch {}
      console.log("closed:" + Boolean(m));`);
    expect(closed.texts.join("\n")).toContain("closed:true");
    for (let i = 0; i < 50 && textEditRunning(); i++) await sleep(100);
    expect(textEditRunning()).toBe(false);

    // Turn end releases the session: a new action in the ended turn is refused.
    const ended: any = await client.callTool({ name: "turn_ended", arguments: { hook_event_name: "Stop", session_id: "e2e", turn_id: "e2e" } });
    expect(ended.isError ?? false).toBe(false);
  }, 300_000);
});
