// Run registry and control socket: `~/.tcu/run/<pid>.json` + `<pid>.sock` per `tcu mcp`.
import { execFileSync } from "node:child_process";
import { chmodSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { serveRpc } from "../framing.js";
import { tcuHome, type Host } from "./host.js";

export const runDir = () => path.join(tcuHome(), "run");

export interface RunRecord { pid: number; sessionId: string; controlSocket: string; ancestors: number[]; startedAt: string }

/** Parent chain of `pid` (nearest first, ending at 1), with each process's command name. */
export function ancestry(pid = process.pid): { pid: number; comm: string }[] {
  const table = new Map<number, { ppid: number; comm: string }>();
  try {
    for (const line of execFileSync("ps", ["-A", "-o", "pid=,ppid=,comm="], { encoding: "utf8" }).split("\n")) {
      const m = /^\s*(\d+)\s+(\d+)\s+(.*)$/.exec(line);
      if (m) table.set(Number(m[1]), { ppid: Number(m[2]), comm: m[3]!.trim() });
    }
  } catch {}
  const out: { pid: number; comm: string }[] = [];
  let cur = table.get(pid)?.ppid ?? (pid === process.pid ? process.ppid : 0);
  for (let i = 0; cur > 0 && i < 64; i++) {
    out.push({ pid: cur, comm: table.get(cur)?.comm ?? "" });
    if (cur === 1) break;
    cur = table.get(cur)?.ppid ?? 0;
  }
  return out;
}

const alive = (pid: number) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return (e as NodeJS.ErrnoException).code === "EPERM";
  }
};

/** Live host records; files of dead hosts are deleted on the way. */
export function readRunRecords(dir = runDir()): RunRecord[] {
  let names: string[];
  try {
    names = readdirSync(dir).filter((n) => n.endsWith(".json"));
  } catch {
    return [];
  }
  const out: RunRecord[] = [];
  for (const n of names) {
    const file = path.join(dir, n);
    try {
      const rec = JSON.parse(readFileSync(file, "utf8")) as RunRecord;
      if (alive(rec.pid)) out.push(rec);
      else {
        rmSync(file, { force: true });
        rmSync(rec.controlSocket, { force: true });
      }
    } catch {}
  }
  return out;
}

export async function startControl(host: Host, dir = runDir()): Promise<{ record: RunRecord; close(): void }> {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  readRunRecords(dir); // sweep stale entries
  const controlSocket = path.join(dir, `${process.pid}.sock`);
  rmSync(controlSocket, { force: true });
  // Plain bind; a HOME long enough to overflow sun_path (104 bytes) needs the chdir trick.
  const server = await serveRpc(controlSocket, async (method, params) => {
    switch (method) {
      case "turnEnded": {
        const turn = await host.turnEnded(params);
        return turn ? { sessionId: turn.sessionId, turnId: turn.turnId } : {};
      }
      case "status":
        return { pid: process.pid, sessionId: host.sessionId, turn: host.currentTurn(), stopped: host.stopped };
      // From the driver: the user stopped everything (Pause) / the user chose Resume in the menu.
      case "userStopped":
        host.userStopped();
        return {};
      case "userResumed":
        host.userResumed();
        return {};
      case "revealPreview": {
        const browser = await host.getService("browser");
        if (!browser.revealPreview || typeof params.ticket !== "string") throw new Error("Unknown preview");
        await browser.revealPreview(params.ticket);
        return {};
      }
      case "mcpappsOpen": {
        const browser = await host.getService("browser");
        if (!browser.mcpappsOpen) throw new Error("mcpapps is not available in this build");
        return browser.mcpappsOpen(params);
      }
    }
    throw new Error("Method not found");
  });
  chmodSync(controlSocket, 0o600);
  const record: RunRecord = {
    pid: process.pid,
    sessionId: host.sessionId,
    controlSocket,
    ancestors: ancestry().map((a) => a.pid),
    startedAt: new Date().toISOString(),
  };
  const file = path.join(dir, `${process.pid}.json`);
  writeFileSync(file, JSON.stringify(record), { mode: 0o600 });
  return {
    record,
    close() {
      server.close();
      rmSync(file, { force: true });
      rmSync(controlSocket, { force: true });
    },
  };
}
