// Test harness: Chrome for Testing with a throwaway --user-data-dir, our unpacked extension, and the native-host
// manifest written into that profile only (never the user's real browser dirs).
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { connect, type Socket } from "node:net";
import { homedir, tmpdir } from "node:os";
import { join, resolve } from "node:path";
import type { Readable, Writable } from "node:stream";
import { CdpPipe, findChromium } from "../../src/backends/chromium.js";
import { EXTENSION_DIR, installChrome } from "../../src/native-host/install.js";
import { encodeFrame, readFrames } from "../../src/native-host/wire.js";

export const HOST_MAIN = resolve(import.meta.dirname, "../../dist/native-host/main.js");

/** Chrome for Testing (branded Chrome ignores --load-extension since 137). */
export function findTestChrome(): string | undefined {
  const cands = [process.env.TCU_CHROMIUM, findChromium()];
  const pw = join(homedir(), "Library", "Caches", "ms-playwright");
  if (existsSync(pw))
    for (const d of readdirSync(pw).filter((n) => /^chromium-\d+$/.test(n)).sort().reverse())
      cands.push(join(pw, d, "chrome-mac-arm64", "Google Chrome for Testing.app", "Contents", "MacOS", "Google Chrome for Testing"),
        join(pw, d, "chrome-mac", "Google Chrome for Testing.app", "Contents", "MacOS", "Google Chrome for Testing"));
  return cands.find((c) => c && /for Testing|chromium|chrome$/i.test(c) && !c.startsWith("/Applications/Google Chrome.app") && existsSync(c));
}

export interface TestBrowser {
  tmp: string;
  socketDir: string;
  proc: ChildProcess;
  cdp: CdpPipe;
  close(): Promise<void>;
}

export async function launchTestBrowser(exe: string, opts: { headless?: boolean } = {}): Promise<TestBrowser> {
  // Short root: unix socket paths are capped at 104 bytes.
  const tmp = mkdtempSync(join(tmpdir(), "ocx-"));
  const profile = join(tmp, "profile");
  const socketDir = join(tmp, "s");
  installChrome({ write: true, userDataDirs: [profile], wrapperPath: join(tmp, "tcu-native-host"), cliPath: HOST_MAIN, cliArgs: [] });
  const args = [
    "--remote-debugging-pipe", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check",
    `--load-extension=${EXTENSION_DIR}`, `--disable-extensions-except=${EXTENSION_DIR}`, "--window-size=1280,900",
    // Without it the cookie store waits on the Keychain ("Chrome Safe Storage") and every http request stalls.
    "--use-mock-keychain",
    ...(opts.headless === false ? [] : ["--headless=new"]), ...(process.env.TCU_TEST_CHROME_FLAGS?.split(" ") ?? []), "about:blank",
  ];
  const proc = spawn(exe, args, {
    stdio: ["ignore", "ignore", process.env.TCU_TEST_CHROME_LOG ? "inherit" : "ignore", "pipe", "pipe"],
    env: { ...process.env, TCU_BROWSER_SOCKET_DIR: socketDir, TCU_IPC_ALLOW_ANY_SAME_UID: "1" },
  });
  const cdp = new CdpPipe(proc.stdio[3] as Writable, proc.stdio[4] as Readable);
  // Watchdog: if this test process dies (killed runner), take Chrome and the profile with it.
  spawn("/bin/sh", ["-c", `while kill -0 ${process.pid} 2>/dev/null; do sleep 1; done; kill -9 ${proc.pid}; rm -rf '${tmp}'`],
    { detached: true, stdio: "ignore" }).unref();
  return {
    tmp, socketDir, proc, cdp,
    async close() {
      if (proc.exitCode === null) {
        const exited = new Promise((r) => proc.once("exit", r));
        await cdp.send("Browser.close").catch(() => {});
        await Promise.race([exited, sleep(5000)]);
        if (proc.exitCode === null) proc.kill("SIGKILL");
      }
      rmSync(tmp, { recursive: true, force: true });
    },
  };
}

export const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export async function waitFor<T>(fn: () => T | Promise<T>, timeoutMs: number, what: string): Promise<NonNullable<T>> {
  const end = Date.now() + timeoutMs;
  for (;;) {
    const v = await fn();
    if (v) return v as NonNullable<T>;
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await sleep(100);
  }
}

export const sockets = (dir: string) => (existsSync(dir) ? readdirSync(dir).filter((n) => n.endsWith(".sock")).map((n) => join(dir, n)) : []);

/** Minimal backend socket client: LE-framed JSON-RPC 2.0 over the backend socket. */
export class RpcClient {
  private next = 1;
  private pending = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void }>();
  events: any[] = [];
  private constructor(private sock: Socket) {
    readFrames(sock, (msg) => {
      if (msg.id !== undefined && msg.method === undefined) {
        const p = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) p?.reject(Object.assign(new Error(msg.error.message), { code: msg.error.code }));
        else p?.resolve(msg.result);
      } else if (msg.method === "ping" && msg.id !== undefined) {
        sock.write(encodeFrame({ jsonrpc: "2.0", id: msg.id, result: "pong" }));
      } else if (msg.method) this.events.push(msg);
    }, { max: 64 * 1024 * 1024 });
    sock.on("close", () => { for (const p of this.pending.values()) p.reject(new Error("socket closed")); });
  }
  static open(path: string): Promise<RpcClient> {
    return new Promise((res, rej) => {
      const s = connect(path, () => res(new RpcClient(s)));
      s.once("error", rej);
    });
  }
  call(method: string, params: Record<string, unknown> = {}): Promise<any> {
    const id = this.next++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.sock.write(encodeFrame({ jsonrpc: "2.0", id, method, params }));
    });
  }
  notify(method: string, params: Record<string, unknown>) {
    this.sock.write(encodeFrame({ jsonrpc: "2.0", method, params }));
  }
  close() { this.sock.destroy(); }
}
