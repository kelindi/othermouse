// `tcu service ensure|status|permissions` (driver lifecycle helpers).
import { execFile } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { bundledApp, driverApp, DriverClient } from "./driver.js";

/** Records this Node binary so the driver accepts `tcu` hosts it spawns from. */
export function recordTrustedNode(file = path.join(os.homedir(), "Library", "Application Support", "tcu", "trusted-node.json")): void {
  if (bundledApp()) return; // the bundled binary is trusted by its Team ID signature, not as a node
  let paths: string[] = [];
  try {
    paths = (JSON.parse(readFileSync(file, "utf8")) as { paths?: string[] }).paths ?? [];
  } catch {}
  if (paths.includes(process.execPath)) return;
  mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, `${JSON.stringify({ paths: [...paths, process.execPath] }, null, 2)}\n`, { mode: 0o600 });
}

/** Returns the process exit code. Output goes to stdout as JSON for status/permissions. */
export async function runService(args: string[], out: (s: string) => void = (s) => process.stdout.write(s)): Promise<number> {
  const [sub = "ensure"] = args;
  if (sub === "ensure") {
    recordTrustedNode();
    const client = new DriverClient();
    try {
      out(`Other Mouse is running (${await client.ping()}).\n`);
      return 0;
    } finally {
      client.close();
    }
  }
  if (sub === "status" || sub === "permissions") {
    const client = new DriverClient({ launch: sub === "permissions" });
    try {
      const version = await client.ping();
      const permissions = await client.request("TCUPermissionsStatusRequest", { prompt: sub === "permissions" });
      out(`${JSON.stringify({ running: true, apiVersion: version, socket: client.socketPath, ...permissions })}\n`);
      return 0;
    } catch (err) {
      if (sub === "permissions") throw err;
      out(`${JSON.stringify({ running: false, socket: client.socketPath, error: (err as Error).message })}\n`);
      return 1;
    } finally {
      client.close();
    }
  }
  throw new Error(`usage: tcu service <ensure|status|permissions>`);
}

/** `tcu settings`: starts the driver if needed and shows its Settings window. */
export async function runSettings(_args: string[] = [], client: Pick<DriverClient, "request" | "close"> = new DriverClient({ launch: true })): Promise<number> {
  if (process.platform !== "darwin") throw new Error("tcu settings is macOS only; edit ~/.tcu/config.json instead.");
  try {
    await client.request("TCUShowSettingsRequest", {});
    return 0;
  } finally {
    client.close();
  }
}

/** `tcu lockscreen install|uninstall|status`: forwards to the bundled `TCUClient`, which asks for admin rights. */
export async function runLockscreen(args: string[], env: NodeJS.ProcessEnv = process.env): Promise<number> {
  const [verb] = args;
  if (!["install", "uninstall", "status"].includes(verb ?? "")) throw new Error("usage: tcu lockscreen <install|uninstall|status>");
  if (process.platform !== "darwin") throw new Error("tcu lockscreen is macOS only.");
  const app = driverApp(env);
  if (!app) throw new Error("Other Mouse.app not found; install it (README) or run `make -C native/macos install`.");
  return new Promise((resolve) => {
    const child = execFile(path.join(app, "Contents", "MacOS", "TCUClient"), ["lockscreen", verb!], (err) =>
      resolve(err ? (typeof (err as { code?: unknown }).code === "number" ? (err as { code: number }).code : 1) : 0));
    child.stdout?.pipe(process.stdout);
    child.stderr?.pipe(process.stderr);
  });
}
