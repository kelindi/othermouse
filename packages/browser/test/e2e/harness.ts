// Shared E2E harness: managed Chromium (headless, temp profile), a fake ExecContext and the kernel client.
import { existsSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { createBrowserService, type ExecContext, type BrowserServiceOptions } from "../../src/service.js";
import { setupBrowserRuntime } from "../../src/client/index.js";

/** $TCU_CHROMIUM, else the newest Chrome for Testing in the Playwright cache. */
export function chromiumPath(): string | undefined {
  if (process.env.TCU_CHROMIUM) return process.env.TCU_CHROMIUM;
  const cache = join(homedir(), "Library", "Caches", "ms-playwright");
  if (!existsSync(cache)) return undefined;
  for (const dir of readdirSync(cache).filter((d) => /^chromium-\d+$/.test(d)).sort((a, b) => Number(b.split("-")[1]) - Number(a.split("-")[1]))) {
    for (const arch of ["chrome-mac-arm64", "chrome-mac", "chrome-mac-x64"]) {
      const p = join(cache, dir, arch, "Google Chrome for Testing.app", "Contents", "MacOS", "Google Chrome for Testing");
      if (existsSync(p)) return p;
    }
  }
  return undefined;
}

export async function startHarness(viewer?: BrowserServiceOptions["viewer"]) {
  const home = mkdtempSync(join(tmpdir(), "tcu-browser-e2e-"));
  const service = createBrowserService({ viewer, homeDir: home, discoverSockets: false, mcpapps: false, chromium: { executable: chromiumPath(), headless: true } });
  const writes: string[] = [];
  const turn = { sessionId: "e2e-session", turnId: "t1" };
  const ctx: ExecContext = {
    execId: "x1", requestMeta: null, turn,
    write: (t) => { writes.push(t); },
    emitImage: () => {},
    setResponseMeta: () => {},
    signal: new AbortController().signal,
  };
  const agent = await setupBrowserRuntime({ rpc: (_s, req) => service.handleRpc(req as any, ctx), undocumentedApiMembers: ["Tab.ax"] });
  return {
    home, service, ctx, agent, writes, turn,
    async close() { service.close(); rmSync(home, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }); },
  };
}
