// `tcu native-host`: Chrome starts it when the extension calls connectNative. It owns one
// backend socket in ~/.tcu/browser/sockets/, multiplexes every socket client onto the single extension port, and
// answers getInfo/ping itself from the extension's hello.
import { MEMBERS } from "../manifest.js";
import { randomUUID } from "node:crypto";
import { chmodSync, mkdirSync, readFileSync, unlinkSync, unwatchFile, watchFile } from "node:fs";
import { createServer, type Server, type Socket } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";
import type { Readable, Writable } from "node:stream";
import type { BackendInfo } from "../backends/types.js";
import { peerAllowed } from "./peer.js";
import { encodeFrame, nativePort, readFrames, SOCKET_MAX_IN, SOCKET_MAX_OUT } from "./wire.js";

export interface Hello { type: "hello"; extensionInstanceId: string; version?: string; family?: string; profileName?: string }

const FAMILY_NAMES: Record<string, string> = { firefox: "Firefox", chrome: "Chrome", edge: "Edge", brave: "Brave", opera: "Opera", vivaldi: "Vivaldi", chromium: "Chromium" };

// Firefox WebExtensions expose tabs and isolated content scripts, without CDP.
const firefoxMembers = new Set([
  "Browser.browserId", "Browser.tabs", "Browser.documentation", "Browser.user", "Browser.nameSession",
  "BrowserUser.openTabs", "BrowserUser.claimTab", "Tabs.get", "Tabs.list", "Tabs.new", "Tabs.selected",
  "Tab.id", "Tab.markDeliverable", "Tab.markHandoff", "Tab.playwright", "Tab.back", "Tab.close", "Tab.forward", "Tab.goto", "Tab.reload",
  "Tab.screenshot", "Tab.title", "Tab.url", "PlaywrightAPI.domSnapshot", "PlaywrightAPI.locator",
]);
const firefoxSupport = Object.fromEntries(MEMBERS.map(({ id, cls, name }) => [id,
  firefoxMembers.has(id) || (cls === "PlaywrightAPI" && name.startsWith("getBy")) ||
  (cls === "PlaywrightLocator" && ["locator","first","last","nth","and","or","filter","all","allTextContents",
    "count","click","fill","getAttribute","innerText","textContent","isVisible","isEnabled","check","uncheck",
    "setChecked","selectOption","waitFor","type","press"].includes(name)) || (cls === "PlaywrightLocator" && name.startsWith("getBy"))]));
firefoxSupport["Tab.ax"] = false;

export function infoFromHello(h: Hello): BackendInfo {
  const family = h.family ?? "chrome";
  return {
    type: "extension", family,
    name: `${FAMILY_NAMES[family] ?? family} (${h.profileName ?? "Default"})`,
    version: h.version,
    capabilities: family === "firefox" ? { browser: [], tab: [] } : { browser: ["viewport", "management"], tab: ["cdp"] },
    apiSupportOverrides: family === "firefox" ? firefoxSupport : { "BrowserUser.getTabContext": true },
    metadata: { extensionInstanceId: h.extensionInstanceId },
  };
}

export interface CursorColors { type: "config"; cursorColor: string; trailColor?: string; cursorEnabled?: boolean }

const hex = (v: unknown): string | undefined =>
  typeof v === "string" && /^#?([0-9a-f]{3}|[0-9a-f]{6}|[0-9a-f]{8})$/i.test(v.trim()) ? `#${v.trim().replace(/^#/, "").toLowerCase()}` : undefined;

/** The in-page cursor's colors from `~/.tcu/config.json`, with TCUOverlay's precedence: the agent
 * pointer is `overlay.cursor.color`, else a hex `cursor.fill`, else `accentColor`, else violet; the trailing pointer
 * gets `cursor.trailColor` only when `cursor.trail` is "fixed" (otherwise the page keeps its state colors). */
export function cursorColors(root: any): CursorColors {
  const o = root?.overlay ?? {}, c = o.cursor ?? {};
  const cursorColor = hex(c.color) ?? hex(c.fill) ?? hex(o.accentColor) ?? "#5b2dd6";
  return { type: "config", cursorColor, ...(c.enabled === false ? { cursorEnabled: false } : {}),
    ...(c.trail === "fixed" ? { trailColor: hex(c.trailColor) ?? "#0a0a0a" } : {}) };
}

export function socketDir(env = process.env): string {
  return env.TCU_BROWSER_SOCKET_DIR ?? join(homedir(), ".tcu", "browser", "sockets");
}

export interface NativeHostOptions {
  stdin?: Readable;
  stdout?: Writable;
  dir?: string;
  /** `~/.tcu/config.json` (tests point it elsewhere). */
  configPath?: string;
  /** Override the peer check (tests). */
  authorize?: (sock: Socket) => Promise<boolean>;
  log?: (msg: string) => void;
}

export interface NativeHost { socketPath: string; close(): void; done: Promise<void> }

const HELLO_WAIT_MS = 5_000;

export function startNativeHost(opts: NativeHostOptions = {}): NativeHost {
  const stdin = opts.stdin ?? process.stdin;
  const stdout = opts.stdout ?? process.stdout;
  const log = opts.log ?? ((m: string) => process.stderr.write(`tcu native-host: ${m}\n`));
  const authorize = opts.authorize ?? ((s: Socket) => peerAllowed(s));
  const dir = opts.dir ?? socketDir();
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  chmodSync(dir, 0o700);
  const socketPath = join(dir, `${process.env.TCU_FIREFOX_HOST === "1" ? "ff-" : ""}${randomUUID()}.sock`);
  const configPath = opts.configPath ?? join(homedir(), ".tcu", "config.json");
  // The cursor colors go to the extension after its hello and again whenever the config file changes (Settings).
  const sendColors = () => {
    let root: unknown = {};
    try { root = JSON.parse(readFileSync(configPath, "utf8")); } catch {}
    port.send(cursorColors(root));
  };

  let info: BackendInfo | undefined;
  const helloWaiters: (() => void)[] = [];
  const clients = new Map<number, Socket>();
  let nextClient = 1;
  let resolveDone!: () => void;
  const done = new Promise<void>((r) => (resolveDone = r));
  let server: Server | undefined;
  let closed = false;

  const toClient = (sock: Socket, msg: unknown) => {
    const frame = encodeFrame(msg);
    if (frame.length - 4 > SOCKET_MAX_OUT) {
      const id = (msg as any)?.id;
      if (id !== undefined) sock.write(encodeFrame({ jsonrpc: "2.0", id, error: { code: -10005, message: "Response exceeds maximum frame size" } }));
      return;
    }
    sock.write(frame);
  };

  const port = nativePort(stdin, stdout, (msg) => {
    switch (msg?.type) {
      case "hello":
        info = infoFromHello(msg);
        for (const w of helloWaiters.splice(0)) w();
        sendColors();
        unwatchFile(configPath);
        watchFile(configPath, { interval: 2_000, persistent: false }, sendColors);
        return;
      case "ping":
        port.send({ type: "pong" });
        return;
      case "pong":
        return;
      case "event":
        for (const sock of clients.values()) toClient(sock, msg.message);
        return;
      case "rpc": {
        const sock = clients.get(msg.client);
        if (sock) toClient(sock, msg.message);
        else if (msg.message?.method !== undefined && msg.message.id !== undefined)
          // The extension asked a client that is gone (its heartbeat): answer so it can forget the client.
          port.send({ type: "rpc", client: msg.client, message: { jsonrpc: "2.0", id: msg.message.id, error: { code: -32000, message: "Client disconnected" } } });
        return;
      }
    }
  }, (e) => log(`native port: ${e.message}`));

  const close = () => {
    if (closed) return;
    closed = true;
    unwatchFile(configPath);
    for (const s of clients.values()) s.destroy();
    server?.close();
    try { unlinkSync(socketPath); } catch {}
    resolveDone();
  };
  // Chrome closes stdin when the extension port disconnects; that ends the host.
  stdin.on("end", close);
  stdin.on("close", close);

  const waitHello = () => info ? Promise.resolve() : new Promise<void>((resolve, reject) => {
    const t = setTimeout(() => reject(new Error("Extension has not said hello")), HELLO_WAIT_MS);
    helloWaiters.push(() => { clearTimeout(t); resolve(); });
  });

  server = createServer(async (sock) => {
    sock.pause();
    const ok = await authorize(sock).catch(() => false);
    if (!ok) {
      sock.end(encodeFrame({ jsonrpc: "2.0", id: null, error: { code: -10000, message: "Sender process is not authenticated" } }));
      return;
    }
    const client = nextClient++;
    clients.set(client, sock);
    sock.on("close", () => clients.delete(client));
    sock.on("error", () => sock.destroy());
    readFrames(sock, async (req) => {
      if (req?.method === "getInfo" || req?.method === "ping") {
        if (req.id === undefined) return;
        try {
          if (req.method === "getInfo") await waitHello();
          toClient(sock, { jsonrpc: "2.0", id: req.id, result: req.method === "ping" ? "pong" : info });
        } catch (e) {
          toClient(sock, { jsonrpc: "2.0", id: req.id, error: { code: -32000, message: (e as Error).message } });
        }
        return;
      }
      port.send({ type: "rpc", client, message: req });
    }, { max: SOCKET_MAX_IN, onError: () => sock.destroy() });
    sock.resume();
  });
  // Bind with a 0177 umask so the socket is 0600 from its first instant (bind happens inside listen()).
  const umask = process.umask(0o177);
  try {
    server.listen(socketPath, () => log(`listening on ${socketPath}`));
  } finally {
    process.umask(umask);
  }
  server.on("error", (e) => { log(`socket: ${e.message}`); close(); });

  return { socketPath, close, done };
}

/** Entry for `tcu native-host`: runs until Chrome closes the port, then removes the socket and exits. */
export async function runNativeHost(): Promise<void> {
  const host = startNativeHost();
  for (const sig of ["SIGINT", "SIGTERM", "SIGHUP"] as const) process.on(sig, () => host.close());
  await host.done;
  process.exit(0);
}
