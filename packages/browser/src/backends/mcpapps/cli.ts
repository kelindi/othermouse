// `tcu mcpapps open <file.html|url> [--title T]`: asks a running `tcu mcp` host, over
// its control socket, to open the page in its mcpapps backend.
import { execFileSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { connect } from "node:net";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { encodeFrame, readFrames } from "../../native-host/wire.js";

interface RunRecord { pid: number; controlSocket: string; ancestors: number[]; startedAt: string }

export function parseMcpappsArgs(argv: string[]): { url: string; title?: string } {
  const [verb, target, ...rest] = argv;
  if (verb !== "open" || !target) throw new Error("usage: tcu mcpapps open <file.html|url> [--title T]");
  const t = rest.indexOf("--title");
  const title = t >= 0 ? rest[t + 1] : undefined;
  if (/^https?:\/\//i.test(target) || /^file:\/\//i.test(target)) return { url: target, title };
  const file = resolve(target);
  if (!existsSync(file)) throw new Error(`No such file: ${file}`);
  return { url: pathToFileURL(file).href, title };
}

function liveHosts(dir = join(homedir(), ".tcu", "run")): RunRecord[] {
  let names: string[] = [];
  try { names = readdirSync(dir).filter((n) => n.endsWith(".json")); } catch {}
  const out: RunRecord[] = [];
  for (const n of names) {
    try {
      const rec = JSON.parse(readFileSync(join(dir, n), "utf8")) as RunRecord;
      process.kill(rec.pid, 0);
      out.push(rec);
    } catch {}
  }
  return out;
}

function myAncestors(): number[] {
  const parent = new Map<number, number>();
  for (const line of execFileSync("ps", ["-A", "-o", "pid=,ppid="], { encoding: "utf8" }).split("\n")) {
    const [pid, ppid] = line.trim().split(/\s+/).map(Number);
    if (pid) parent.set(pid, ppid!);
  }
  const out: number[] = [];
  for (let cur = process.ppid; cur > 1 && out.length < 64; cur = parent.get(cur) ?? 0) out.push(cur);
  return out;
}

/** The host sharing our nearest ancestor (same harness), else the most recently started one. */
export function pickHost(hosts: RunRecord[], ancestors: number[]): RunRecord | undefined {
  for (const a of ancestors) {
    const hit = hosts.find((h) => h.pid === a || h.ancestors.includes(a));
    if (hit) return hit;
  }
  return [...hosts].sort((x, y) => y.startedAt.localeCompare(x.startedAt))[0];
}

export function rpcOnce(socketPath: string, method: string, params: unknown, timeoutMs: number): Promise<any> {
  return new Promise((res, rej) => {
    const sock = connect(socketPath);
    const t = setTimeout(() => { sock.destroy(); rej(new Error(`${method} timed out`)); }, timeoutMs);
    const finish = (fn: () => void) => { clearTimeout(t); sock.destroy(); fn(); };
    sock.on("error", (e) => finish(() => rej(e)));
    sock.on("connect", () => sock.write(encodeFrame({ jsonrpc: "2.0", id: 1, method, params })));
    readFrames(sock, (m) => {
      if (m.id !== 1) return;
      finish(() => (m.error ? rej(new Error(m.error.message)) : res(m.result)));
    });
  });
}

/** Entry for `tcu mcpapps …`; returns the exit code. */
export async function runMcpapps(argv: string[]): Promise<number> {
  try {
    const params = parseMcpappsArgs(argv);
    const host = pickHost(liveHosts(), myAncestors());
    if (!host) throw new Error("No running `tcu mcp` host. Start your agent harness first.");
    const r = await rpcOnce(host.controlSocket, "mcpappsOpen", params, 60_000);
    process.stdout.write(`Opened ${params.url} as mcpapps tab ${r?.id ?? "?"} (tcu host ${host.pid})\n`);
    return 0;
  } catch (e) {
    process.stderr.write(`tcu mcpapps: ${(e as Error).message}\n`);
    return 1;
  }
}
