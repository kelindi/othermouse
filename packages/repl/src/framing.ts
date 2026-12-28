// Length-prefixed JSON frames: 4-byte little-endian length + UTF-8 JSON, 8 MiB cap.
// Used for the host control socket and driver requests for turn completion and browser previews.
import net from "node:net";

export const MAX_FRAME = 8_388_608;

export function encodeFrame(message: unknown): Buffer {
  const body = Buffer.from(JSON.stringify(message), "utf8");
  const head = Buffer.alloc(4);
  head.writeUInt32LE(body.length, 0);
  return Buffer.concat([head, body]);
}

/** Feed socket chunks in; get whole decoded messages out. Throws on an oversize frame. */
export class FrameReader {
  private buf = Buffer.alloc(0);
  push(chunk: Buffer): unknown[] {
    this.buf = Buffer.concat([this.buf, chunk]);
    const out: unknown[] = [];
    while (this.buf.length >= 4) {
      const len = this.buf.readUInt32LE(0);
      if (len > MAX_FRAME) throw new Error("frame too large");
      if (this.buf.length < 4 + len) break;
      out.push(JSON.parse(this.buf.subarray(4, 4 + len).toString("utf8")));
      this.buf = this.buf.subarray(4 + len);
    }
    return out;
  }
}

/** One JSON-RPC call over a fresh connection to a framed Unix socket. Never retries, never launches. */
export function rpcCall(socketPath: string, method: string, params: unknown, timeoutMs: number): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const sock = net.connect(socketPath);
    const reader = new FrameReader();
    const timer = setTimeout(() => done(new Error(`${method} timed out`)), timeoutMs);
    function done(err: Error | null, value?: unknown) {
      clearTimeout(timer);
      sock.destroy();
      if (err) reject(err);
      else resolve(value);
    }
    sock.on("connect", () => sock.write(encodeFrame({ jsonrpc: "2.0", id: 1, method, params })));
    sock.on("data", (chunk) => {
      try {
        for (const msg of reader.push(chunk) as { result?: unknown; error?: { message?: string } }[]) {
          if (msg.error) return done(new Error(msg.error.message ?? "error"));
          return done(null, msg.result);
        }
      } catch (e) {
        done(e as Error);
      }
    });
    sock.on("error", (e) => done(e));
    sock.on("close", () => done(new Error("connection closed")));
  });
}

/** Serve framed JSON-RPC on a Unix socket; `handle` returns the result or throws. */
export function serveRpc(socketPath: string, handle: (method: string, params: any) => Promise<unknown>): Promise<net.Server> {
  const server = net.createServer((conn) => {
    const reader = new FrameReader();
    conn.on("data", (chunk) => {
      let msgs: any[];
      try {
        msgs = reader.push(chunk) as any[];
      } catch {
        return conn.destroy();
      }
      for (const msg of msgs) {
        handle(msg.method, msg.params ?? {}).then(
          (result) => conn.write(encodeFrame({ jsonrpc: "2.0", id: msg.id, result: result ?? {} })),
          (e) => conn.write(encodeFrame({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: String(e?.message ?? e) } })),
        );
      }
    });
    conn.on("error", () => {});
  });
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(socketPath, () => resolve(server));
  });
}
