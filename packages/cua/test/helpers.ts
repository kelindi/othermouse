import { mkdtempSync, readdirSync, readFileSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { encodeFrame, FrameDecoder } from "../src/driver.js";
import type { ExecContext, HostService } from "../src/desktop.js";

export const IPC_DIR = fileURLToPath(new URL("../../../testdata/ipc/", import.meta.url));

export interface Fixture { file: string; requestType: string; request: unknown; response: unknown }
export function fixtures(): Fixture[] {
  return readdirSync(IPC_DIR)
    .filter((f) => f.endsWith(".json") && !f.startsWith("_"))
    .map((file) => {
      const j = JSON.parse(readFileSync(path.join(IPC_DIR, file), "utf8"));
      return { file, requestType: file.split(".")[0]!, request: j.request, response: j.response };
    });
}
export const envelope = () => JSON.parse(readFileSync(path.join(IPC_DIR, "_envelope.json"), "utf8"));

export type DriverError = { code: number; message: string; name?: string };
export type Handler = (requestType: string, request: any, params: any) => unknown | Promise<unknown>;

/** In-process fake driver speaking the driver protocol on a Unix socket. Throw a DriverError from the handler to reply with an error. */
export async function startFakeDriver(handler: Handler) {
  const dir = mkdtempSync(path.join(os.tmpdir(), "tcu-"));
  const socketPath = path.join(dir, "d.sock");
  const received: any[] = [];
  const sockets = new Set<net.Socket>();
  const server = net.createServer((socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    const decoder = new FrameDecoder();
    socket.on("data", async (chunk) => {
      for (const msg of decoder.push(chunk) as any[]) {
        received.push(msg);
        const reply = (body: object) => socket.write(encodeFrame({ jsonrpc: "2.0", id: msg.id, ...body }));
        if (msg.method === "ping") {
          reply({ result: { serverApiVersion: "TCUComputerUseIPC-1" } });
          continue;
        }
        try {
          reply({ result: await handler(msg.params.requestType, msg.params.request, msg.params) });
        } catch (e: any) {
          reply({ error: { code: e.code ?? -10005, message: e.message, data: { name: e.name ?? "unknownError" } } });
        }
      }
    });
  });
  await new Promise<void>((r) => server.listen(socketPath, r));
  return {
    socketPath,
    received,
    requests: () => received.filter((m) => m.method === "request").map((m) => m.params),
    drop: () => { for (const s of sockets) s.destroy(); },
    close: () => { for (const s of sockets) s.destroy(); return new Promise<void>((r) => server.close(() => r())); },
  };
}

export function makeCtx(over: Partial<ExecContext> = {}) {
  const meta: Record<string, unknown>[] = [];
  const ctx: ExecContext = {
    execId: "x1",
    requestMeta: null,
    turn: { sessionId: "s-1", turnId: "t1" },
    write: () => {},
    emitImage: () => {},
    setResponseMeta: (m) => meta.push(m),
    signal: new AbortController().signal,
    ...over,
  };
  return { ctx, meta };
}

/** A kernel-side `nodeRepl` whose rpc goes to in-process host services. */
export function fakeNodeRepl(services: Record<string, HostService>, env: Record<string, string> = {}) {
  const { ctx } = makeCtx();
  const writes: { text: string; itemId?: string }[] = [];
  const images: Uint8Array[] = [];
  const nodeRepl = {
    env: { TCU_PLATFORM: "darwin", ...env },
    requestMeta: {} as unknown,
    write: (value: unknown, itemId?: string) => { writes.push({ text: typeof value === "string" ? value : JSON.stringify(value), itemId }); },
    emitImage: async (img: Uint8Array) => { images.push(img); },
    rpc: async (service: string, request: unknown) => {
      const s = services[service];
      if (!s) throw new Error(`Trusted RPC service is not configured: ${service}`);
      return JSON.parse(JSON.stringify((await s.handleRpc(request, ctx)) ?? null));
    },
  };
  return { nodeRepl, writes, images };
}
