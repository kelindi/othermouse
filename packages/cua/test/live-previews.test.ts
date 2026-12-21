import { it, expect } from "vitest";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { createToolsServer } from "../src/tools.js";
import { createCua } from "../src/kernel/cua.js";
import { createDesktopService } from "../src/desktop.js";
import type { Driver } from "../src/driver.js";
import { fakeNodeRepl, makeCtx } from "./helpers.js";

const app = "org.othermouse.preview";
const liveEnv = { TCU_LIVE_APPS: app, TCU_LIVE_IMAGES: "1", TCU_LIVE_DISPLAYS: "1" };
const previews = [0,1].map(id => ({
  display: { id, x: id / 2, y: 0, width: 0.5, height: 1, scale: id + 1 },
  jpeg: Buffer.from([255,216,255,id]).toString("base64"),
}));

function fixture(settings = liveEnv, reply: object = { previews }) {
  const calls: string[] = [];
  const driver: Driver = {
    async request(type: string, input: any): Promise<any> {
      if (type === "ComputerUseIPCAppPolicyRequest") return {
        decision: "allowed", target: { bundleIdentifier: app, appPath: "/Fixture.app" },
      };
      if (type === "ComputerUseIPCAppGetSnapshotRequest") return { app: { bundleIdentifier: app }, snapshot: { text: "Fixture" } };
      if (type === "TCULiveCloseRequest") { calls.push("close"); return {}; }
      expect(input.app).toBe("/Fixture.app");
      calls.push(input.operation);
      if (input.operation === "begin") { expect(input.images).toBe(true); return {}; }
      expect(input.previews).toBe(true);
      return reply;
    },
  };
  const desktop = createDesktopService({ driver, target: "mac", liveEnv: settings });
  const preview = () => desktop.handleRpc({ type: "execute", method: "preview_displays", args: [{ app }] }, makeCtx().ctx);
  return { driver, calls, preview, desktop };
}

it("requires both image and display opt-ins and an allowlisted app", async () => {
  for (const config of [{ TCU_LIVE_IMAGES: "0" }, { TCU_LIVE_DISPLAYS: "0" }, { TCU_LIVE_APPS: "different" }]) {
    const f = fixture({ ...liveEnv, ...config });
    await expect(f.preview()).rejects.toThrow();
    expect(f.calls).toEqual([]);
  }
});

it("never substitutes a full image from an old driver and releases the lease", async () => {
  const f = fixture(liveEnv, { image: "full window" });
  await expect(f.preview()).rejects.toThrow(/unavailable/);
  expect(f.calls).toEqual(["begin", "observe", "close"]);
});

it("returns ordered JPEG and geometry pairs via MCP", async () => {
  const { driver, calls } = fixture();
  const server = createToolsServer({ liveEnv, driver });
  const client = new Client({ name: "test", version: "1" });
  const [a,b] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(a), client.connect(b)]);
  try {
    const result = await client.callTool({ name: "preview_displays", arguments: { app } });
    expect(result.content).toEqual(previews.flatMap(({display, jpeg}) => [
      { type: "text", text: JSON.stringify(display) }, { type: "image", data: jpeg, mimeType: "image/jpeg" },
    ]));
    expect(calls).toEqual(["begin", "observe", "close"]);
  } finally { await client.close(); }
});

it("decodes the same cropped bytes in the app binding", async () => {
  const { desktop } = fixture();
  const { nodeRepl } = fakeNodeRepl({ desktop });
  const { cua } = await createCua(nodeRepl as any, { computer: true, browser: false });
  const handle = await (cua as any).getApp(app);
  expect(await handle.previewDisplays({ emit: false })).toEqual(previews.map(({display, jpeg}) =>
    ({ display, screenshot: Buffer.from(jpeg, "base64") })));
});
