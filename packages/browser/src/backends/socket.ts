// Socket backends: JSON-RPC 2.0 over a unix socket with 4-byte LE length frames.
// Used for the extension's native host; discovery lists ~/.tcu/browser/sockets/*.sock.
import { connect, type Socket } from "node:net";
import { readdirSync, unlinkSync } from "node:fs";
import { join } from "node:path";
import type { Backend, BackendEvent, BackendInfo, SessionParams } from "./types.js";

const MAX_IN = 8 * 1024 * 1024;
const MAX_OUT = 64 * 1024 * 1024;

export class SocketBackend implements Backend {
  private nextId = 1;
  private pending = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void }>();
  private buf = Buffer.alloc(0);
  private events = new Set<(e: BackendEvent) => void>();
  private closes = new Set<() => void>();
  private closed = false;

  private constructor(readonly key: string, private readonly sock: Socket) {
    sock.on("data", (d) => this.onData(d));
    sock.on("close", () => this.shutdown());
    sock.on("error", () => this.shutdown());
  }

  static connect(path: string, timeoutMs = 5000): Promise<SocketBackend> {
    return new Promise((resolve, reject) => {
      const sock = connect(path);
      const t = setTimeout(() => { sock.destroy(); reject(new Error("connect timeout")); }, timeoutMs);
      sock.once("connect", () => { clearTimeout(t); resolve(new SocketBackend(path, sock)); });
      sock.once("error", (e) => { clearTimeout(t); reject(e); });
    });
  }

  private onData(d: Buffer) {
    this.buf = Buffer.concat([this.buf, d]);
    while (this.buf.length >= 4) {
      const len = this.buf.readUInt32LE(0);
      if (len > MAX_IN) { this.sock.destroy(); return; }
      if (this.buf.length < 4 + len) return;
      const msg = JSON.parse(this.buf.subarray(4, 4 + len).toString("utf8"));
      this.buf = this.buf.subarray(4 + len);
      this.dispatch(msg);
    }
  }

  private dispatch(msg: any) {
    if (msg.method && msg.id !== undefined) {
      // Backend → service request: only `ping` is defined.
      this.send(msg.method === "ping" ? { jsonrpc: "2.0", id: msg.id, result: "pong" } : { jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "Method not found" } });
      return;
    }
    if (msg.method) {
      for (const l of this.events) l({ method: msg.method, params: msg.params } as BackendEvent);
      return;
    }
    const p = this.pending.get(msg.id);
    if (!p) return;
    this.pending.delete(msg.id);
    if (msg.error) p.reject(new Error(msg.error.message ?? "Backend error"));
    else p.resolve(msg.result);
  }

  private send(obj: unknown) {
    const body = Buffer.from(JSON.stringify(obj), "utf8");
    if (body.length > MAX_OUT) throw new Error("Message too large");
    const head = Buffer.alloc(4);
    head.writeUInt32LE(body.length, 0);
    this.sock.write(Buffer.concat([head, body]));
  }

  request<T = any>(method: string, params: unknown = {}, timeoutMs = 60_000): Promise<T> {
    if (this.closed) return Promise.reject(new Error("Browser backend disconnected"));
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      const t = setTimeout(() => { this.pending.delete(id); reject(new Error(`Browser backend request ${method} timed out`)); }, timeoutMs);
      this.pending.set(id, { resolve: (v) => { clearTimeout(t); resolve(v); }, reject: (e) => { clearTimeout(t); reject(e); } });
      this.send({ jsonrpc: "2.0", id, method, params });
    });
  }

  private shutdown() {
    if (this.closed) return;
    this.closed = true;
    for (const p of this.pending.values()) p.reject(new Error("Browser backend disconnected"));
    this.pending.clear();
    for (const l of this.closes) l();
  }

  getInfo() { return this.request<BackendInfo>("getInfo", {}, 5000); }
  getTabs(p: SessionParams) { return this.request("getTabs", p); }
  getUserTabs(p: SessionParams) { return this.request("getUserTabs", p); }
  getUserHistory(p: any) { return this.request("getUserHistory", p); }
  createTab(p: any) { return this.request("createTab", p); }
  claimUserTab(p: any) { return this.request("claimUserTab", p); }
  markTab(p: any) { return this.request("markTab", p); }
  nameSession(p: any) { return this.request("nameSession", p); }
  attach(p: any) { return this.request("attach", p); }
  detach(p: any) { return this.request("detach", p); }
  executeCdp(p: any) { return this.request("executeCdp", p); }
  getCommittedTabUrl(p: any) { return this.request("getCommittedTabUrl", p); }
  executeUnhandledCommand(p: any) { return this.request("executeUnhandledCommand", p); }
  moveMouse(p: any) { if (!this.closed) this.send({ jsonrpc: "2.0", method: "moveMouse", params: p }); }
  allowDownload(p: any) { return this.request("allowDownload", p); }
  turnEnded(p: any) { return this.request("turnEnded", p, 4000); }
  ping() { return this.request<"pong">("ping", {}, 3000); }
  onEvent(l: (e: BackendEvent) => void) { this.events.add(l); return () => { this.events.delete(l); }; }
  onClose(l: () => void) { this.closes.add(l); return () => { this.closes.delete(l); }; }
  close() { this.sock.destroy(); this.shutdown(); }
}

/** Connect to every socket in `dir` (or the given paths), unlinking ones that refuse connections. */
export async function discoverSockets(paths: string[] | { dir: string }): Promise<{ backend: SocketBackend; info: BackendInfo }[]> {
  let list: string[];
  if (Array.isArray(paths)) list = paths;
  else {
    try { list = readdirSync(paths.dir).filter((f) => f.endsWith(".sock")).map((f) => join(paths.dir, f)); }
    catch { list = []; }
  }
  const out = await Promise.all(list.map(async (path) => {
    let backend: SocketBackend;
    try { backend = await SocketBackend.connect(path); }
    catch (e) {
      if (!Array.isArray(paths) && ((e as NodeJS.ErrnoException).code === "ECONNREFUSED" || (e as NodeJS.ErrnoException).code === "ENOENT")) {
        try { unlinkSync(path); } catch { /* already gone */ }
      }
      return undefined;
    }
    try { return { backend, info: await backend.getInfo() }; }
    catch { backend.close(); return undefined; }
  }));
  return out.filter((x): x is { backend: SocketBackend; info: BackendInfo } => !!x);
}
