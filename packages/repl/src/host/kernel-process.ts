// Spawning and talking to the kernel child: JSONL over stdio, Seatbelt on macOS,
// a 64 KiB stderr ring for crash messages.
import { spawn, execFileSync, type ChildProcess } from "node:child_process";
import { EventEmitter } from "node:events";
import { existsSync, realpathSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { isSea } from "node:sea";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

export const PACKAGE_ROOT = fileURLToPath(new URL("../../", import.meta.url));
// Works from both src/host (vitest) and dist/host: the kernel always runs compiled.
export const KERNEL_PATH = path.join(PACKAGE_ROOT, "dist", "kernel", "main.js");

export interface KernelOptions {
  node?: string;
  cwd: string;
  /** Exposed to model code as `nodeRepl.env`. */
  kernelEnv: Record<string, string>;
  moduleDirs: string[];
  banner?: string;
  sandbox: boolean;
  /** Extra directories the sandbox must keep the kernel out of (besides the defaults). */
  denyDirs?: string[];
}

const STDERR_RING = 64 * 1024;

export function nodeVersionError(node: string): string | null {
  let version: string;
  try {
    version = node === process.execPath ? process.version : execFileSync(node, ["--version"], { encoding: "utf8" }).trim();
  } catch {
    return "Node runtime not found; install Node or set TCU_NODE";
  }
  const major = Number(/^v?(\d+)/.exec(version)?.[1] ?? 0);
  return major >= 22 ? null : `Node ${version} is too old; Other Mouse needs Node 22 or newer`;
}

/** Seatbelt matches resolved paths (/var → /private/var), so resolve the longest existing prefix. */
function resolvedPath(p: string): string {
  const rest: string[] = [];
  for (let cur = p; ; cur = path.dirname(cur)) {
    try {
      return path.join(realpathSync(cur), ...rest);
    } catch {
      if (cur === path.dirname(cur)) return p;
      rest.unshift(path.basename(cur));
    }
  }
}

/** Other Mouse.app binaries model code must not start: its own copies would inherit the sandbox anyway, but a
 * bundled CLI started fresh is the one process that may pass the driver's peer check. In the bundled form the kernel *is*
 * `othermouse` (`__kernel`), so that one binary cannot be denied; `__kernel` checks its own sandbox instead (cli.ts). */
export function appBinaries(home = os.homedir(), execPath = process.execPath, sea = isSea()): string[] {
  const own = sea ? /^(.+\.app)\/Contents\/MacOS\/[^/]+$/.exec(execPath)?.[1] : undefined;
  const apps = [...new Set([own, path.join(home, "Applications", "Other Mouse.app"), "/Applications/Other Mouse.app"].filter((a): a is string => !!a))];
  return apps.flatMap((app) => ["TCUService", "TCUClient", "othermouse"].map((b) => resolvedPath(path.join(app, "Contents", "MacOS", b))))
    .filter((b) => !(sea && b === resolvedPath(execPath)));
}

/**
 * Sandbox profile: no connections to the driver socket or tcu state, no writes to tcu state, LaunchAgents or the agents'
 * own config (hooks, MCP servers, permissions), no starting Other Mouse's binaries.
 */
export function sandboxProfile(home: string, extra: string[] = [], binaries: string[] = appBinaries(home)): string {
  const q = (s: string) => JSON.stringify(s); // SBPL strings use the same escapes as JSON for our paths
  const dirs = [path.join(home, "Library/Application Support/tcu"), path.join(home, ".tcu"), ...extra].map(resolvedPath);
  const writeOnly = [path.join(home, "Library/LaunchAgents"), path.join(home, ".codex"), path.join(home, ".cursor"),
    path.join(home, ".config/opencode")].map(resolvedPath);
  const sub = [...dirs, ...writeOnly].map((d) => `(subpath ${q(d)})`).join(" ");
  const re = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return [
    "(version 1)",
    "(allow default)",
    ...dirs.map((d) => `(deny network-outbound (remote unix-socket (subpath ${q(d)})))`),
    `(deny file-write* ${sub} (regex #"^${re(resolvedPath(home))}/\\.claude"))`, // ~/.claude/, ~/.claude.json*
    ...(binaries.length ? [`(deny process-exec ${binaries.map((b) => `(literal ${q(b)})`).join(" ")})`] : []),
  ].join("\n");
}

export class KernelProcess extends EventEmitter {
  readonly proc: ChildProcess;
  readonly ready: Promise<void>;
  private stderr = "";
  exited = false;

  constructor(opts: KernelOptions) {
    super();
    const node = opts.node ?? process.execPath;
    // The bundled `othermouse` (Node SEA) runs the kernel as its hidden `__kernel` command; its SEA config already
    // carries the vm-modules flags, and it ignores node flags and script paths on the command line.
    const args = !opts.node && isSea() ? ["__kernel"] : ["--experimental-vm-modules", "--disable-warning=ExperimentalWarning", KERNEL_PATH];
    const env: Record<string, string> = {};
    for (const k of ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL"]) if (process.env[k] !== undefined) env[k] = process.env[k]!;
    if (opts.banner !== undefined) env.TCU_KERNEL_BANNER = opts.banner;
    env.TCU_KERNEL_ENV = JSON.stringify(opts.kernelEnv);
    env.TCU_NODE_MODULE_DIRS = opts.moduleDirs.join(path.delimiter);
    env.TCU_KERNEL_CWD = opts.cwd;
    const sandboxed = opts.sandbox && process.platform === "darwin" && existsSync("/usr/bin/sandbox-exec");
    const [cmd, argv] = sandboxed
      ? ["/usr/bin/sandbox-exec", ["-p", sandboxProfile(os.homedir(), opts.denyDirs), node, ...args]]
      : [node, args];
    this.proc = spawn(cmd, argv, { cwd: opts.cwd, env, stdio: ["pipe", "pipe", "pipe"] });
    this.proc.stdin!.on("error", () => {});
    this.proc.stderr!.on("data", (d: Buffer) => {
      this.stderr = (this.stderr + d.toString("utf8")).slice(-STDERR_RING);
    });
    const lines = readline.createInterface({ input: this.proc.stdout!, crlfDelay: Infinity });
    this.ready = new Promise((resolve, reject) => {
      lines.on("line", (line) => {
        let msg: any;
        try {
          msg = JSON.parse(line);
        } catch {
          return;
        }
        if (msg.type === "ready") resolve();
        else this.emit("message", msg);
      });
      const onExit = (err?: Error) => {
        if (this.exited) return;
        this.exited = true;
        reject(err ?? new Error(this.crashMessage()));
        this.emit("exit");
      };
      this.proc.on("error", onExit);
      // "close" (not "exit") so every stdout line is delivered before we report the exit.
      this.proc.on("close", () => onExit());
    });
    this.ready.catch(() => {});
  }

  send(msg: unknown): void {
    if (!this.exited) this.proc.stdin!.write(JSON.stringify(msg) + "\n");
  }

  /** Last 2 KiB of stderr, for `node_repl kernel exited unexpectedly; kernel reset. <tail>`. */
  crashMessage(): string {
    const tail = this.stderr.slice(-2048).trim();
    return `node_repl kernel exited unexpectedly; kernel reset.${tail ? ` ${tail}` : ""}`;
  }

  kill(): void {
    if (!this.exited) this.proc.kill("SIGKILL");
  }
}
