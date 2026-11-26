// `tcu install chromium`: Chrome for Testing for the managed `iab` browser,
// downloaded by playwright-core's installer into ~/.tcu/browser/chromium (where findChromium looks).
import { spawnSync } from "node:child_process";
import { createRequire } from "node:module";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { isSea } from "node:sea";
import { findChromium } from "./backends/chromium.js";

export interface InstallChromiumOptions { write?: boolean; home?: string }

export function installChromium(opts: InstallChromiumOptions = {}): { text: string; manifests: string[] } {
  const home = opts.home ?? homedir();
  const dir = join(home, ".tcu", "browser", "chromium");
  // The bundled binary cannot run a script path; it runs playwright-core's CLI as its hidden `__playwright` command.
  const cli = isSea() ? "__playwright" : join(dirname(createRequire(import.meta.url).resolve("playwright-core/package.json")), "cli.js");
  const q = (s: string) => `'${s.replaceAll("'", `'\\''`)}'`;
  const cmd = `PLAYWRIGHT_BROWSERS_PATH=${q(dir)} ${q(process.execPath)} ${q(cli)} install chromium`;
  if (!opts.write) return { text: `Chrome for Testing for the Other Mouse browser installs into ${dir}.\nRun with --write, or:\n  ${cmd}`, manifests: [] };
  const r = spawnSync(process.execPath, [cli, "install", "chromium"], { env: { ...process.env, PLAYWRIGHT_BROWSERS_PATH: dir }, stdio: ["ignore", "inherit", "inherit"] });
  if (r.status !== 0) throw new Error(`Chromium install failed (exit ${r.status}). Command: ${cmd}`);
  return { text: `Installed Chrome for Testing: ${findChromium(home) ?? dir}`, manifests: [] };
}
