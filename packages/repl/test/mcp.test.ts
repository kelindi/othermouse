import { afterEach, describe, expect, it } from "vitest";
import { mkdtempSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { callTool, createMcpServer } from "../src/host/mcp.js";
import { PACKAGE_ROOT } from "../src/host/kernel-process.js";
import { makeHost, texts, WALL } from "./helpers.js";

const closers: (() => unknown)[] = [];
afterEach(async () => {
  for (const c of closers.splice(0)) await c();
});

describe("tool surface", () => {
  it("lists js, js_reset, turn_ended with the protocol schemas", async () => {
    const { server, host } = createMcpServer({ turnIdleMs: 0 }, { TCU_COMPLETION_SUMMARY: "1" });
    const client = new Client({ name: "t", version: "0" });
    const [a, b] = InMemoryTransport.createLinkedPair();
    await Promise.all([server.connect(a), client.connect(b)]);
    closers.push(() => client.close(), () => host.close());
    const { tools } = await client.listTools();
    expect(tools.map((t) => t.name)).toEqual(["js", "js_reset", "turn_ended"]);
    expect(tools[0]!.title).toBe("Use the computer");
    expect(tools[0]!.description).toMatch(/^Computer use on the user's Mac/);
    expect(tools[0]!.inputSchema.required).toEqual([]);
    expect(Object.keys(tools[0]!.inputSchema.properties!)).toEqual(["code", "title", "timeout_ms", "completion_summary"]);
    expect(tools[2]!._meta).toEqual({ visibility: "app-only" });
    expect(client.getInstructions()).toMatch(/^Other Mouse: computer use on this Mac\./);
    expect(client.getInstructions()).toContain("`js` tool");
    for (const instructions of [client.getInstructions(), tools[0]!.description]) {
      expect(instructions).toContain("to the front");
      expect(instructions).toContain("without `-g`");
    }
    const r = await client.callTool({ name: "js", arguments: { completion_summary: "Found Chrome blocker" } });
    expect((r.content as any[]).map((c) => c.text)).toEqual([expect.stringMatching(WALL), "Completion summary received."]);
  });

  it("returns the exact validation errors", async () => {
    const host = makeHost();
    closers.push(() => host.close());
    const env = { TCU_COMPLETION_SUMMARY: "1" };
    const call = async (name: string, args: Record<string, unknown>) => {
      const r = await callTool(host, name, args, {}, env);
      return [r.isError, texts(r).join("|")];
    };
    expect(await call("js", { code: "  ", title: "t" })).toEqual([true, "js expects non-empty JavaScript source"]);
    expect(await call("js", { code: "1", title: "" })).toEqual([true, "js: title must be non-empty"]);
    expect(await call("js", { completion_summary: " " })).toEqual([true, "completion_summary must be non-blank and at most 80 characters"]);
    expect(await call("js", { completion_summary: "x".repeat(81) })).toEqual([true, "completion_summary must be non-blank and at most 80 characters"]);
    expect(await call("turn_ended", { hook_event_name: "Stop", session_id: "s" })).toEqual([true, "turn_ended requires non-empty event, session, and turn IDs"]);
    // Only this connection's own conversations; never "*".
    expect(await call("turn_ended", { hook_event_name: "Stop", session_id: "s", turn_id: "t" })).toEqual([true, "turn_ended: session_id is not a conversation of this connection"]);
    expect(await call("turn_ended", { hook_event_name: "Stop", session_id: "*", turn_id: "t" })).toEqual([true, "turn_ended: session_id is not a conversation of this connection"]);
    expect(await call("turn_ended", { hook_event_name: "Stop", session_id: host.sessionId, turn_id: "t" })).toEqual([false, "ok"]);
    await callTool(host, "js", { code: "1", title: "t" }, { meta: { "x-codex-turn-metadata": { session_id: "codex-thread", turn_id: "T1" } } }, env);
    expect(await call("turn_ended", { hook_event_name: "Stop", session_id: "codex-thread", turn_id: "T1" })).toEqual([false, "ok"]);
    expect(await call("js_reset", {})).toEqual([false, "Kernel reset."]);
  });
});

describe("tcu mcp over stdio", () => {
  it("serves js from the built CLI and cleans up its run record", async () => {
    const home = mkdtempSync(path.join(os.tmpdir(), "tcu-home-"));
    const transport = new StdioClientTransport({
      command: process.execPath,
      args: [path.join(PACKAGE_ROOT, "dist", "cli.js"), "mcp"],
      env: { ...(process.env as Record<string, string>), TCU_HOME: home, TCU_KERNEL_BANNER: "", TCU_DRIVER_SOCKET: path.join(home, "none.sock") },
      stderr: "pipe",
    });
    const client = new Client({ name: "t", version: "0" });
    await client.connect(transport);
    const r = await client.callTool({ name: "js", arguments: { code: "let n = 20; console.log(n + 1)", title: "Adding" } });
    expect((r.content as any[]).map((c) => c.text)).toEqual([expect.stringMatching(WALL), "21"]);
    const r2 = await client.callTool({ name: "js", arguments: { code: "console.log(n * 2, nodeRepl.env.TCU_PLATFORM)", title: "Doubling" } });
    expect((r2.content as any[])[1].text).toBe(`40 ${process.platform}`);
    const { readdirSync } = await import("node:fs");
    expect(readdirSync(path.join(home, "run")).sort()).toEqual([`${transport.pid}.json`, `${transport.pid}.sock`]);
    await client.close();
    await new Promise((r) => setTimeout(r, 300));
    expect(readdirSync(path.join(home, "run"))).toEqual([]);
  });
});
