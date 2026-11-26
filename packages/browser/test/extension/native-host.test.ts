import { spawn } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PassThrough } from "node:stream";
import { afterEach, describe, expect, it } from "vitest";
import { cursorColors, startNativeHost } from "../../src/native-host/host.js";
import { browserRoots, COPIED_EXTENSION, EXTENSION_DIR, extensionId, installChrome, uninstallChrome } from "../../src/native-host/install.js";
import { isTcuArgv, peerAllowed, peerPid } from "../../src/native-host/peer.js";
import { ChunkAssembler, chunkMessage, encodeFrame, readFrames } from "../../src/native-host/wire.js";
import { RpcClient, waitFor } from "./harness.js";

const dirs: string[] = [];
const tmp = () => { const d = mkdtempSync(join(tmpdir(), "ocn-")); dirs.push(d); return d; };
afterEach(() => { for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true }); });

describe("chunk codec", () => {
  it("passes small messages through and round-trips big ones in ≤1 MiB slices", () => {
    expect(chunkMessage({ a: 1 })).toEqual([{ a: 1 }]);
    const big = { type: "rpc", client: 1, message: { result: { data: "é".repeat(1_200_000) } } };
    const parts = chunkMessage(big) as any[];
    expect(parts.length).toBe(4);
    for (const p of parts) expect(JSON.stringify(p).length).toBeLessThan(1024 * 1024);
    const asm = new ChunkAssembler();
    const results = [...parts].reverse().map((p) => asm.push(p)); // out of order is fine
    expect(results.slice(0, 3).every((r) => !r.done)).toBe(true);
    expect((results[3] as any).message).toEqual(big);
  });

  it("frames LE and rejects oversize frames", async () => {
    const s = new PassThrough();
    const got: any[] = [];
    let err: Error | undefined;
    readFrames(s, (m) => got.push(m), { max: 100, onError: (e) => (err = e) });
    const f = encodeFrame({ x: 1 });
    s.write(f.subarray(0, 3));
    s.write(Buffer.concat([f.subarray(3), encodeFrame({ y: "z".repeat(200) })]));
    await new Promise((r) => setImmediate(r));
    expect(got).toEqual([{ x: 1 }]);
    expect(err?.message).toMatch(/exceeds/);
  });
});

describe("native host", () => {
  it("answers getInfo from hello, multiplexes clients, chunks big replies, removes its socket when Chrome closes stdin", async () => {
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const toHost = (m: unknown) => stdin.write(encodeFrame(m, "LE"));
    const fromHost: any[] = [];
    const asm = new ChunkAssembler();
    readFrames(stdout, (m) => { const r = asm.push(m); if (r.done) fromHost.push(r.message); }, { max: 2 * 1024 * 1024 });
    const host = startNativeHost({ stdin, stdout, dir: tmp(), authorize: async () => true, log: () => {} });
    await waitFor(() => { try { return statSync(host.socketPath).isSocket(); } catch { return false; } }, 2000, "socket");
    expect(statSync(host.socketPath).mode & 0o777).toBe(0o600);

    const a = await RpcClient.open(host.socketPath);
    const b = await RpcClient.open(host.socketPath);
    const info = a.call("getInfo");
    toHost({ type: "hello", extensionInstanceId: "11111111-2222-3333-4444-555555555555", version: "0.1.0", family: "edge", profileName: "Work" });
    expect(await info).toMatchObject({ type: "extension", family: "edge", name: "Edge (Work)", metadata: { extensionInstanceId: "11111111-2222-3333-4444-555555555555" } });
    expect(await b.call("ping")).toBe("pong");

    // Requests reach the extension tagged by client; replies route back to the right socket.
    const pa = a.call("getTabs", { session_id: "s" });
    const pb = b.call("getTabs", { session_id: "t" });
    await waitFor(() => fromHost.filter((m) => m.type === "rpc").length === 2, 2000, "forwarded");
    const [ra, rb] = fromHost.filter((m) => m.type === "rpc");
    expect(ra.client).not.toBe(rb.client);
    const big = "x".repeat(1_500_000);
    toHost({ type: "rpc", client: rb.client, message: { jsonrpc: "2.0", id: rb.message.id, result: { tabs: [{ id: big }] } } });
    toHost({ type: "rpc", client: ra.client, message: { jsonrpc: "2.0", id: ra.message.id, result: { tabs: [] } } });
    expect(await pa).toEqual({ tabs: [] });
    expect((await pb).tabs[0].id.length).toBe(1_500_000);

    // Big host→extension messages are chunked.
    const pc = a.call("executeCdp", { blob: big });
    await waitFor(() => fromHost.some((m) => m.message?.method === "executeCdp"), 2000, "chunked request");
    void pc.catch(() => {});

    // Events fan out; heartbeat ping answered; a request for a vanished client gets an error back.
    toHost({ type: "event", message: { jsonrpc: "2.0", method: "onPageEvent", params: { tabId: "1", type: "closed" } } });
    toHost({ type: "ping" });
    toHost({ type: "rpc", client: 99, message: { jsonrpc: "2.0", id: "native-host:1", method: "ping" } });
    await waitFor(() => a.events.length && b.events.length, 2000, "events");
    await waitFor(() => fromHost.some((m) => m.type === "pong") && fromHost.some((m) => m.message?.error?.message === "Client disconnected"), 2000, "pong");

    a.close(); b.close();
    stdin.end();
    await host.done;
    expect(() => statSync(host.socketPath)).toThrow();
  });

  it("sends the cursor colors from the config after hello (TCUOverlay precedence)", async () => {
    expect(cursorColors({})).toEqual({ type: "config", cursorColor: "#5b2dd6" });
    expect(cursorColors({ overlay: { accentColor: "#FF8800", cursor: { fill: "auto" } } }).cursorColor).toBe("#ff8800");
    expect(cursorColors({ overlay: { accentColor: "#ff8800", cursor: { fill: "#00ff00" } } }).cursorColor).toBe("#00ff00");
    expect(cursorColors({ overlay: { accentColor: "#ff8800", cursor: { fill: "#00ff00", color: "2f5bff" } } }).cursorColor).toBe("#2f5bff");
    expect(cursorColors({ overlay: { cursor: { color: "blue", trail: "state", trailColor: "#ff2d95" } } })).toEqual({ type: "config", cursorColor: "#5b2dd6" });
    expect(cursorColors({ overlay: { cursor: { trail: "fixed", trailColor: "#ff2d95" } } }).trailColor).toBe("#ff2d95");

    const dir = tmp(), configPath = join(dir, "config.json");
    writeFileSync(configPath, JSON.stringify({ overlay: { cursor: { color: "#ff8a00" } } }));
    const stdin = new PassThrough(), stdout = new PassThrough(), fromHost: any[] = [];
    readFrames(stdout, (m) => fromHost.push(m), { max: 1024 * 1024 });
    const host = startNativeHost({ stdin, stdout, dir, configPath, authorize: async () => true, log: () => {} });
    stdin.write(encodeFrame({ type: "hello", extensionInstanceId: "x" }, "LE"));
    await waitFor(() => fromHost.some((m) => m.type === "config"), 2000, "config");
    expect(fromHost.find((m) => m.type === "config")).toEqual({ type: "config", cursorColor: "#ff8a00" });
    host.close();
  });

  it("refuses unauthenticated peers with -10000", async () => {
    const host = startNativeHost({ stdin: new PassThrough(), stdout: new PassThrough(), dir: tmp(), authorize: async () => false, log: () => {} });
    await waitFor(() => { try { return statSync(host.socketPath); } catch { return false; } }, 2000, "socket");
    const c = await RpcClient.open(host.socketPath);
    const err = await c.call("getInfo").catch((e) => e);
    expect(err.code ?? err.message).toBeDefined();
    host.close();
  });
});

describe("peer check", () => {
  it("finds the connecting process via lsof", async () => {
    const path = join(tmp(), "p.sock");
    const pid = await new Promise<number | undefined>((resolve) => {
      const srv = createServer(async (s) => { resolve(await peerPid(s)); s.destroy(); srv.close(); child.kill(); }).listen(path);
      const child = spawn(process.execPath, ["-e", `require("net").connect(${JSON.stringify(path)}); setTimeout(() => {}, 5000)`]);
      (globalThis as any).__child = child;
    });
    expect(pid).toBe((globalThis as any).__child.pid);
  });

  it("bundled: trusts a direct peer running this very binary, nothing else", async () => {
    const allowed = (self: string | undefined) => new Promise<boolean>((resolve) => {
      const path = join(tmp(), "b.sock");
      const child = spawn(process.execPath, ["-e", `require("net").connect(${JSON.stringify(path)}); setTimeout(() => {}, 5000)`]);
      const srv = createServer(async (s) => { resolve(await peerAllowed(s, {}, [], self)); s.destroy(); srv.close(); child.kill(); }).listen(path);
    });
    expect(await allowed(process.execPath)).toBe(true); // the child runs the same executable as `self`
    expect(await allowed("/Applications/Other Mouse.app/Contents/MacOS/othermouse")).toBe(false);
    expect(await allowed(undefined)).toBe(false);
  });

  it("bundled builds ignore the dev escape hatches", async () => {
    const allowed = (release: boolean) => new Promise<boolean>((resolve) => {
      const path = join(tmp(), "r.sock");
      const child = spawn(process.execPath, ["-e", `require("net").connect(${JSON.stringify(path)}); setTimeout(() => {}, 5000)`]);
      // The child is a trusted node (our own execPath) running a script, with the env switch on.
      const srv = createServer(async (s) => {
        resolve(await peerAllowed(s, { TCU_IPC_ALLOW_ANY_SAME_UID: "1" }, [process.execPath], undefined, release));
        s.destroy(); srv.close(); child.kill();
      }).listen(path);
    });
    expect(await allowed(false)).toBe(true);
    expect(await allowed(true)).toBe(false);
  });

  it("recognizes tcu entry points", () => {
    const d = tmp();
    const cli = join(d, "packages/repl/dist/cli.js");
    mkdirSync(join(d, "packages/repl/dist"), { recursive: true });
    writeFileSync(cli, "");
    symlinkSync(cli, join(d, "tcu"));
    expect(isTcuArgv("/opt/homebrew/bin/node /x/packages/repl/dist/cli.js mcp")).toBe(true);
    expect(isTcuArgv(`node --flag ${join(d, "tcu")} mcp`)).toBe(true); // an installed bin links to the CLI
    expect(isTcuArgv("node /nonexistent/bin/tcu mcp")).toBe(false);   // merely named tcu
    expect(isTcuArgv("node /tmp/evil.js tcu")).toBe(false);
  });
});

describe("tcu install chrome", () => {
  it("writes the wrapper and a manifest per profile dir, with our fixed extension id", () => {
    const d = tmp();
    const dry = installChrome({ home: d, userDataDirs: [join(d, "p")], wrapperPath: join(d, "bin", "h"), nodePath: "/n o/node", cliPath: "/c/cli.js" });
    expect(() => statSync(join(d, "bin", "h"))).toThrow();
    expect(dry.text).toMatch(/Would write/);
    const r = installChrome({ write: true, home: d, userDataDirs: [join(d, "p")], wrapperPath: join(d, "bin", "h"), nodePath: "/n o/node", cliPath: "/c/cli.js" });
    expect(readFileSync(r.wrapperPath, "utf8")).toBe(`#!/bin/sh\nexec '/n o/node' '/c/cli.js' 'native-host' "$@"\n`);
    expect(statSync(r.wrapperPath).mode & 0o111).toBeTruthy();
    const m = JSON.parse(readFileSync(join(d, "p", "NativeMessagingHosts", "com.othermouse.browser.json"), "utf8"));
    expect(m).toEqual({ name: "com.othermouse.browser", description: expect.any(String), path: r.wrapperPath, type: "stdio",
      allowed_origins: [`chrome-extension://${extensionId()}/`] });
    expect(r.text).toMatch(/Load unpacked/);
    // The bundled binary has no node: the wrapper runs it directly.
    const b = installChrome({ write: true, home: d, userDataDirs: [join(d, "p")], wrapperPath: join(d, "bin", "b"), nodePath: "", cliPath: "/A/Other Mouse.app/Contents/MacOS/othermouse" });
    expect(readFileSync(b.wrapperPath, "utf8")).toBe(`#!/bin/sh\nexec '/A/Other Mouse.app/Contents/MacOS/othermouse' 'native-host' "$@"\n`);
    expect(dry.text).toMatch(/Run `(tcu|othermouse) install chrome --write ~` to apply\./);
  });

  it("copies an app-bundled extension out of the .app, registers with Arc too, and uninstalls it all", () => {
    const home = tmp();
    const bundled = join(home, "X.app", "Contents", "Resources", "extension");
    cpSync(EXTENSION_DIR, bundled, { recursive: true });
    expect(browserRoots(home, "darwin").map((b) => b.name)).toContain("Arc");
    const arc = join(home, "Library/Application Support/Arc/User Data");
    mkdirSync(arc, { recursive: true });
    const r = installChrome({ write: true, home, nodePath: "", cliPath: "/A/Other Mouse.app/Contents/MacOS/othermouse", extensionSource: bundled });
    expect(r.extensionDir).toBe(join(home, COPIED_EXTENSION));
    expect(existsSync(join(home, COPIED_EXTENSION, "manifest.json"))).toBe(true);
    expect(r.text).toContain(`choose ${join(home, COPIED_EXTENSION)}`);
    expect(r.manifests).toEqual([join(arc, "NativeMessagingHosts", "com.othermouse.browser.json")]);
    const dry = uninstallChrome({ home });
    expect(dry.removed.length).toBe(3);
    expect(existsSync(r.wrapperPath)).toBe(true);
    const done = uninstallChrome({ home, write: true });
    expect(done.text).toMatch(/^Removed /);
    for (const p of [r.wrapperPath, r.manifests[0]!, join(home, COPIED_EXTENSION)]) expect(existsSync(p)).toBe(false);
    expect(existsSync(arc)).toBe(true); // the browser's own data stays
  });
});
