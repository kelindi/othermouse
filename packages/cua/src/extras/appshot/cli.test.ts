import { mkdtempSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { describe, expect, it } from "vitest";
import type { Driver } from "../../driver.js";
import { captureAppshot, createAppshotServer, PERMISSIONS_NEEDED, run } from "./cli.js";

const app = { pid: 42, bundleIdentifier: "com.apple.TextEdit", appPath: "/System/Applications/TextEdit.app" };

/** A driver that answers StartCapture, then hands out `updates` one long poll at a time. */
function fakeDriver(updates: unknown[], start: unknown = { result: "started" }) {
  const calls: [string, unknown][] = [];
  const queue = [...updates];
  const driver: Driver = {
    async request(type: string, req: unknown) {
      calls.push([type, req]);
      if (type === "ComputerUseIPCAppStartCaptureRequest") return start;
      const next = queue.shift();
      if (next instanceof Error) throw next;
      return next;
    },
  } as Driver;
  return { driver, calls };
}

function shotOnDisk() {
  const dir = mkdtempSync(path.join(os.tmpdir(), "tcu-appshot-"));
  const png = path.join(dir, "screenshot.png");
  writeFileSync(png, Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]));
  return { dir, png, url: pathToFileURL(png).href };
}

const happy = (url: string) => [
  { type: "metadata", app },
  Object.assign(new Error("Request deadline exceeded"), { code: -10100 }), // a long poll that timed out is retried
  { type: "ax_text", app, text: "Computer Use state (CUA App Version: 0.1.0)\n0 standard window Untitled" },
  { type: "screenshot", app, screenshot: { url, mimeType: "image/png" } },
  { type: "completed", app, transitionSnapshotURL: url },
];

describe("tcu appshot", () => {
  it("starts a capture and follows the updates to the saved folder", async () => {
    const { dir, png, url } = shotOnDisk();
    const { driver, calls } = fakeDriver(happy(url));
    const shot = await captureAppshot(driver, "TextEdit");
    expect(shot).toEqual({ dir, screenshotPath: png, bundleIdentifier: "com.apple.TextEdit", text: expect.stringContaining("standard window") });
    const [type, req] = calls[0]!;
    expect(type).toBe("ComputerUseIPCAppStartCaptureRequest");
    expect(req).toMatchObject({ app: "TextEdit", version: 2 });
    const id = (req as { requestID: string }).requestID;
    expect(calls.slice(1).every(([t, r]) => t === "ComputerUseIPCAppNextCaptureUpdateRequest" && (r as { requestID: string }).requestID === id)).toBe(true);
  });

  it("prints the folder, or JSON", async () => {
    const { dir, url } = shotOnDisk();
    let out = "";
    expect(await run([], fakeDriver(happy(url)).driver, (s) => { out += s; })).toBe(0);
    expect(out).toBe(`${dir}\n`);
    out = "";
    expect(await run(["TextEdit", "--json"], fakeDriver(happy(url)).driver, (s) => { out += s; })).toBe(0);
    expect(JSON.parse(out).dir).toBe(dir);
  });

  it("explains missing permissions and policy blocks", async () => {
    await expect(captureAppshot(fakeDriver([], { result: "appshot_permissions_abandoned", permissionGrantState: "none_granted" }).driver))
      .rejects.toThrow(PERMISSIONS_NEEDED);
    const blocked = { type: "failed", app: { ...app, bundleIdentifier: "com.apple.Terminal" }, failureReason: "blocked_by_policy" };
    await expect(captureAppshot(fakeDriver([blocked]).driver, "Terminal")).rejects.toThrow("Appshot is not allowed for 'com.apple.Terminal'.");
  });

  it("serves an MCP tool that returns the text and the image", async () => {
    const { url } = shotOnDisk();
    const server = createAppshotServer(fakeDriver(happy(url)).driver);
    const [a, b] = InMemoryTransport.createLinkedPair();
    const client = new Client({ name: "t", version: "0" });
    await Promise.all([server.connect(a), client.connect(b)]);
    const result = (await client.callTool({ name: "appshot", arguments: { app: "TextEdit" } })) as { content: { type: string; text?: string; mimeType?: string }[] };
    expect(result.content[0]!.text).toMatch(/standard window Untitled\n\nSaved to /);
    expect(result.content[1]).toMatchObject({ type: "image", mimeType: "image/png" });
    await client.close();
  });
});
