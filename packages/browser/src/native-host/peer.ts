// Socket peer check for the native host's backend socket.
// Node exposes no LOCAL_PEERPID, so the peer pid comes from lsof: the client end of a connected AF_UNIX socket
// lists `->0x<addr>` where <addr> is the kernel address of our accepted socket.
import { execFile } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { Socket } from "node:net";
import { isSea } from "node:sea";
import { promisify } from "node:util";

const run = promisify(execFile);

export function trustedNodePaths(home = homedir()): string[] {
  try {
    const { paths } = JSON.parse(readFileSync(join(home, "Library", "Application Support", "tcu", "trusted-node.json"), "utf8"));
    return (Array.isArray(paths) ? paths : []).map(real);
  } catch {
    return [];
  }
}

function real(p: string) {
  try { return realpathSync(p); } catch { return p; }
}

/** pid of the process on the other end of an accepted unix socket, or undefined. */
export async function peerPid(sock: Socket): Promise<number | undefined> {
  const fd = (sock as any)._handle?.fd;
  if (typeof fd !== "number" || fd < 0) return undefined;
  const self = (await run("lsof", ["-n", "-a", "-p", String(process.pid), "-d", String(fd), "-U", "-F", "d"])).stdout;
  const addr = self.match(/^d(0x[0-9a-f]+)$/m)?.[1];
  if (!addr) return undefined;
  const all = (await run("lsof", ["-n", "-U", "-F", "pn"], { maxBuffer: 32 * 1024 * 1024 })).stdout;
  let pid: number | undefined;
  for (const line of all.split("\n")) {
    if (line[0] === "p") pid = Number(line.slice(1));
    else if (line === `n->${addr}` && pid !== process.pid) return pid;
  }
  return undefined;
}

async function procInfo(pid: number): Promise<{ ppid: number; uid: number; exe?: string; args: string } | undefined> {
  try {
    const [ps, txt, args] = await Promise.all([
      run("ps", ["-o", "ppid=,uid=", "-p", String(pid)]),
      run("lsof", ["-n", "-a", "-p", String(pid), "-d", "txt", "-F", "n"]),
      run("ps", ["-ww", "-o", "args=", "-p", String(pid)]),
    ]);
    const [ppid, uid] = ps.stdout.trim().split(/\s+/).map(Number);
    const exe = txt.stdout.split("\n").find((l) => l.startsWith("n"))?.slice(1);
    return { ppid: ppid!, uid: uid!, exe, args: args.stdout.trim() };
  } catch {
    return undefined;
  }
}

/**
 * True when the script node runs (the first argument after node that is not an option) is the tcu CLI,
 * `…/packages/repl/dist/cli.js`, after resolving symlinks (an installed `tcu` bin links to it). A file merely named
 * `tcu`, or `tcu` anywhere else on the command line, does not count.
 */
export function isTcuArgv(args: string): boolean {
  // ps joins argv with spaces, so a script path containing spaces fails closed.
  const script = args.split(/\s+/).slice(1).find((a) => !a.startsWith("-")) ?? "";
  return !!script && real(script).endsWith("/repl/dist/cli.js");
}

/**
 * Peer rule for backend sockets: TCU_IPC_ALLOW_ANY_SAME_UID=1 (dev), else same uid and an ancestor (≤16 levels,
 * including the peer) whose executable is a trusted node running a tcu entry point, or (bundled, `self` set) a peer that is
 * this very `othermouse` binary: the TS stand-in for the driver's Team ID rule. The bundled build (`release`, a Node SEA)
 * ignores the environment switch and trusted-node.json: only `self` counts.
 */
export async function peerAllowed(sock: Socket, env = process.env, trusted = trustedNodePaths(),
  self = isSea() ? real(process.execPath) : undefined, release = isSea()): Promise<boolean> {
  if (release) trusted = [];
  else if (env.TCU_IPC_ALLOW_ANY_SAME_UID === "1") return true;
  const pid = await peerPid(sock).catch(() => undefined);
  if (!pid) return false;
  const uid = process.getuid?.();
  let cur: number | undefined = pid;
  for (let depth = 0; cur && cur > 1 && depth < 16; depth++) {
    const info = await procInfo(cur);
    if (!info) return false;
    if (depth === 0 && info.uid !== uid) return false;
    if (info.exe && trusted.includes(real(info.exe)) && isTcuArgv(info.args)) return true;
    if (depth === 0 && self && info.exe && real(info.exe) === self) return true;
    cur = info.ppid;
  }
  return false;
}
