// Starting the Linux driver: a detached `tcu-linux-driver` process.
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { accessSync, constants } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const BIN = "tcu-linux-driver";

const executable = (p: string) => {
  try {
    accessSync(p, constants.X_OK);
    return true;
  } catch {
    return false;
  }
};

/** `$TCU_LINUX_DRIVER`, `$TCU_HOME/bin`, this checkout's `native/linux/target/release`, then `$PATH`. */
export function linuxDriverPath(env: NodeJS.ProcessEnv = process.env): string | null {
  const repo = fileURLToPath(new URL("../../../../../native/linux/target/release/", import.meta.url)); // src|dist/host/linux → repo root
  const candidates = [
    env.TCU_LINUX_DRIVER,
    path.join(env.TCU_HOME ?? path.join(os.homedir(), ".tcu"), "bin", BIN),
    path.join(repo, BIN),
    ...(env.PATH ?? "").split(path.delimiter).filter(Boolean).map((d) => path.join(d, BIN)),
  ];
  return candidates.find((p): p is string => !!p && executable(p)) ?? null;
}

export interface PrivateDriver { socket: string; token: string }

/**
 * Linux has no Seatbelt sandbox, so each launching client gets its own driver on a private socket, gated by a random
 * token handed over on the driver's stdin. The token lives only in this process and the driver (which marks
 * itself non-dumpable), never in argv, env or files, so the kernel cannot speak to the driver directly.
 */
export function privateLinuxDriver(defaultSocket: string, pid = process.pid): PrivateDriver {
  return { socket: path.join(path.dirname(defaultSocket), `host-${pid}.sock`), token: randomBytes(32).toString("base64url") };
}

/** Fire and forget; the caller's connect loop decides whether it came up. */
export async function launchLinuxDriver(env: NodeJS.ProcessEnv = process.env, priv?: PrivateDriver): Promise<void> {
  const bin = linuxDriverPath(env);
  if (!bin) return;
  const args = ["--owner-pid", String(process.pid)];
  if (env.TCU_MOUSE_SIZE_PX) args.push("--mouse-size-px", env.TCU_MOUSE_SIZE_PX);
  if (priv) args.push("--socket", priv.socket, "--token-stdin");
  const child = spawn(bin, args, { detached: true, stdio: [priv ? "pipe" : "ignore", "ignore", "ignore"], env });
  child.on("error", () => {});
  if (priv) {
    child.stdin!.on("error", () => {});
    child.stdin!.end(`${priv.token}\n`);
  }
  child.unref();
}
