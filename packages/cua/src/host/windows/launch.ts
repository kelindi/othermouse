// Reaching the Windows driver: the pipe `\\.\pipe\tcu-<user SID>` and a detached
// `tcu-windows-driver.exe`. As on Linux, a launching host gets a private, token-gated driver of its own.
import { execFileSync, spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const BIN = "tcu-windows-driver.exe";

/** The `S-1-…` SID in `whoami /user /fo csv /nh` output (`"host\user","S-1-5-21-…"`). */
export function parseSid(whoami: string): string | null {
  return /S-1-[0-9-]+/.exec(whoami)?.[0] ?? null;
}

let sid: string | null | undefined;
function userSid(): string | null {
  if (sid === undefined) {
    try {
      sid = parseSid(execFileSync("whoami", ["/user", "/fo", "csv", "/nh"], { encoding: "utf8", windowsHide: true }));
    } catch {
      sid = null;
    }
  }
  return sid;
}

/** `$TCU_DRIVER_SOCKET`, else the per-user pipe. */
export function windowsPipePath(env: NodeJS.ProcessEnv = process.env, getSid: () => string | null = userSid): string {
  if (env.TCU_DRIVER_SOCKET) return env.TCU_DRIVER_SOCKET;
  const s = getSid();
  if (!s) throw new Error("Could not determine the current Windows user's SID (whoami /user).");
  return `\\\\.\\pipe\\tcu-${s}`;
}

/** `$TCU_WINDOWS_DRIVER`, `$TCU_HOME/bin`, this checkout's cargo outputs, then `$PATH`. */
export function windowsDriverPath(env: NodeJS.ProcessEnv = process.env, exists: (p: string) => boolean = existsSync): string | null {
  const target = fileURLToPath(new URL("../../../../../native/windows/target/", import.meta.url)); // src|dist/host/windows → repo root
  const candidates = [
    env.TCU_WINDOWS_DRIVER,
    path.join(env.TCU_HOME ?? path.join(os.homedir(), ".tcu"), "bin", BIN),
    ...["release", "x86_64-pc-windows-msvc/release", "aarch64-pc-windows-msvc/release", "x86_64-pc-windows-gnu/release"].map((d) => path.join(target, d, BIN)),
    ...(env.PATH ?? "").split(path.delimiter).filter(Boolean).map((d) => path.join(d, BIN)),
  ];
  return candidates.find((p): p is string => !!p && exists(p)) ?? null;
}

export interface PrivateDriver { socket: string; token: string }

export function privateWindowsDriver(defaultPipe: string, pid = process.pid): PrivateDriver {
  return { socket: `${defaultPipe}-host-${pid}`, token: randomBytes(32).toString("base64url") };
}

/** Fire and forget; the caller's connect loop decides whether it came up. */
export async function launchWindowsDriver(env: NodeJS.ProcessEnv = process.env, priv?: PrivateDriver): Promise<void> {
  const bin = windowsDriverPath(env);
  if (!bin) return;
  const args = ["--owner-pid", String(process.pid)];
  if (priv) args.push("--pipe", priv.socket, "--token-stdin");
  const child = spawn(bin, args, { detached: true, windowsHide: true, stdio: [priv ? "pipe" : "ignore", "ignore", "ignore"], env });
  child.on("error", () => {});
  if (priv) {
    child.stdin!.on("error", () => {});
    child.stdin!.end(`${priv.token}\n`);
  }
  child.unref();
}
