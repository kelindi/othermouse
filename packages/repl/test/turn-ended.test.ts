import { afterEach, describe, expect, it } from "vitest";
import { spawn, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { encodeFrame, FrameReader } from "../src/framing.js";
import { PACKAGE_ROOT } from "../src/host/kernel-process.js";
import { parseTurnEndedArgs, pickTargets } from "../src/turn-ended.js";

const CLI = path.join(PACKAGE_ROOT, "dist", "cli.js");
const cleanup: (() => unknown)[] = [];
afterEach(async () => {
  for (const c of cleanup.splice(0)) await c();
});

/** A framed JSON-RPC server that records every request and answers {}. */
function recorder(p: string): Promise<any[]> & { seen: any[] } {
  const seen: any[] = [];
  const server = net.createServer((c) => {
    const reader = new FrameReader();
    c.on("data", (d) => {
      for (const m of reader.push(d) as any[]) {
        seen.push(m);
        c.write(encodeFrame({ jsonrpc: "2.0", id: m.id, result: {} }));
      }
    });
  });
  cleanup.push(() => server.close());
  return Object.assign(new Promise<any[]>((r) => server.listen(p, () => r(seen))), { seen });
}

describe("argument parsing", () => {
  it("finds the Codex payload after --previous-notify", () => {
    expect(parseTurnEndedArgs(["--previous-notify", "notify-send", "-a", '{"type":"agent-turn-complete"}'])).toEqual({
      payloadText: '{"type":"agent-turn-complete"}',
      previous: ["notify-send", "-a"],
    });
    expect(parseTurnEndedArgs(['{"a":1}'])).toEqual({ payloadText: '{"a":1}', previous: [] });
  });

  it("targets only hosts under the nearest shared ancestor", () => {
    const hosts = [
      { pid: 10, sessionId: "a", controlSocket: "a", ancestors: [5, 4, 1], startedAt: "" },
      { pid: 11, sessionId: "b", controlSocket: "b", ancestors: [6, 4, 1], startedAt: "" },
    ];
    expect(pickTargets([{ pid: 7, comm: "sh" }, { pid: 5, comm: "claude" }, { pid: 4, comm: "zsh" }, { pid: 1, comm: "/sbin/launchd" }], hosts).map((h) => h.sessionId)).toEqual(["a"]);
    expect(pickTargets([{ pid: 9, comm: "sh" }, { pid: 1, comm: "/sbin/launchd" }], hosts)).toEqual([]);
  });
});

describe("tcu turn-ended", () => {
  it("notifies the sibling host and the driver once per turn, leaves unrelated hosts alone, prints nothing", async () => {
    const home = mkdtempSync(path.join(os.tmpdir(), "tcu-te-"));
    const driver = recorder(path.join(home, "driver.sock"));
    await driver;
    // An unrelated host: alive pid, but no ancestor in common with us.
    mkdirSync(path.join(home, "run"), { recursive: true });
    const stranger = recorder(path.join(home, "stranger.sock"));
    await stranger;
    writeFileSync(path.join(home, "run", "stranger.json"), JSON.stringify({ pid: process.pid, sessionId: "x", controlSocket: path.join(home, "stranger.sock"), ancestors: [999999, 1], startedAt: "" }));

    const env = { ...(process.env as Record<string, string>), TCU_HOME: home, TCU_DRIVER_SOCKET: path.join(home, "driver.sock"), TCU_KERNEL_BANNER: "" };
    const client = new Client({ name: "t", version: "0" });
    await client.connect(new StdioClientTransport({ command: process.execPath, args: [CLI, "mcp"], env }));
    cleanup.push(() => client.close());
    await new Promise((r) => setTimeout(r, 300)); // run record written after connect

    const payload = JSON.stringify({ type: "agent-turn-complete", "thread-id": "s-1", "turn-id": "t3" });
    const marker = path.join(home, "prev-ran");
    const prev = ["/bin/sh", "-c", `printf '%s' "$1" > ${marker}`, "sh"];
    // Async on purpose: the fake driver lives in this process and must keep answering.
    const runCli = () => new Promise<{ status: number | null; stdout: string }>((resolve) => {
      const child = spawn(process.execPath, [CLI, "turn-ended", "--previous-notify", ...prev, payload], { env, stdio: ["ignore", "pipe", "inherit"] });
      let stdout = "";
      child.stdout.on("data", (d) => (stdout += d));
      child.on("close", (status) => resolve({ status, stdout }));
    });
    const first = await runCli();
    expect([first.status, first.stdout]).toEqual([0, ""]);
    const turnEnded = driver.seen.filter((m) => m.params?.requestType === "ComputerUseIPCTurnEndedRequest");
    expect(turnEnded.map((m) => m.params.request)).toEqual([{ threadID: "s-1", turnID: "t3" }, { threadID: "s-1", turnID: "t3" }]); // host + CLI
    const second = await runCli();
    expect([second.status, second.stdout]).toEqual([0, ""]);
    expect(driver.seen.length).toBe(2); // deduped by the host, so neither side notifies again
    expect(stranger.seen).toEqual([]);
    await new Promise((r) => setTimeout(r, 200));
    const { readFileSync } = await import("node:fs");
    expect(readFileSync(marker, "utf8")).toBe(payload); // previous notify ran with the original payload
  });

  it("exits 0 silently with no hosts and a stdin hook payload", () => {
    const home = mkdtempSync(path.join(os.tmpdir(), "tcu-te-"));
    const r = spawnSync(process.execPath, [CLI, "turn-ended"], { env: { ...process.env, TCU_HOME: home }, input: '{"session_id":"abc","hook_event_name":"Stop"}', encoding: "utf8" });
    expect([r.status, r.stdout, r.stderr]).toEqual([0, "", ""]);
  });
});
