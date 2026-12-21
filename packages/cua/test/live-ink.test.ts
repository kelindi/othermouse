import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { createToolsServer } from "../src/tools.js";
import { expect, it, vi } from "vitest";
import { createDesktopService } from "../src/desktop.js";
import type { Driver } from "../src/driver.js";
import { makeCtx } from "./helpers.js";

it("only draws valid marks in a policy-resolved allowlisted app when enabled", async () => {
  const draw = vi.fn();
  const app = "org.othermouse.bench.reaction";
  const driver: Driver = {
    async request(type: string, req: unknown): Promise<any> {
      if (type === "ComputerUseIPCAppPolicyRequest") return {
        decision: "allowed", target: { bundleIdentifier: app, displayName: "Fixture", appPath: "/tmp/Fixture.app" },
      };
      if (type === "TCUAnnotationRequest") { draw(req); return {}; }
      throw Error(type);
    },
  };
  const ink = { TCU_LIVE_APPS: app, TCU_LIVE_INK: "1" };
  const mark = { kind: "box", x: 10, y: 20, x2: 30, y2: 40 };
  const send = (marks: unknown[], liveEnv: NodeJS.ProcessEnv = ink) =>
    createDesktopService({ driver, liveEnv, target: "mac" }).handleRpc({
      type: "execute", method: "annotate_window", args: [{ app, marks }],
    }, makeCtx().ctx);
  await expect(send([mark], { TCU_LIVE_APPS: app })).rejects.toThrow(/Unknown desktop method/);
  await expect(send([mark], { ...ink, TCU_LIVE_APPS: "other" })).rejects.toThrow(/disabled/);
  await expect(send([{ ...mark, kind: "label" }])).rejects.toThrow();
  await expect(send([{ ...mark, x: -1 }])).rejects.toThrow();
  await expect(send([{ ...mark, text: "extra" }])).rejects.toThrow();
  expect(draw).not.toHaveBeenCalled();
  await send([mark]);
  await send([]);
  expect(draw.mock.calls).toEqual([[{ app: "/tmp/Fixture.app", marks: [mark] }], [{ app: "/tmp/Fixture.app", marks: [] }]]);
});

it("advertises the MCP annotation schema only when explicitly enabled", async () => {
  for (const enabled of [undefined, "1"]) {
    const server = createToolsServer({ liveEnv: { TCU_LIVE_INK: enabled, TCU_LIVE_APPS: "test.app" },
      driver: { async request(): Promise<any> { return {}; } } });
    const client = new Client({ name: "test", version: "1" });
    const [a, b] = InMemoryTransport.createLinkedPair();
    await Promise.all([server.connect(a), client.connect(b)]);
    try {
      const tools = (await client.listTools()).tools;
      expect(tools.some(tool => tool.name === "annotate_window")).toBe(!!enabled);
    } finally { await client.close(); }
  }
});
