// Framing for the two hops of the extension backend:
//  - Chrome native messaging: 4-byte native-endian length + JSON on stdin/stdout, host→Chrome capped at 1 MiB,
//    so big messages travel as {"chunk":{id,index,count,data}} slices of the message's UTF-8 bytes (base64).
//  - Backend socket: 4-byte little-endian length + JSON-RPC 2.0, 8 MiB in / 64 MiB out.
// The extension (extension/background.js) carries a JS copy of the chunk codec; keep the two in step.
import { randomUUID } from "node:crypto";
import { endianness } from "node:os";
import type { Readable, Writable } from "node:stream";

export const CHUNK_THRESHOLD = 900 * 1024;
/** Raw bytes per chunk; base64 makes it ~800 KiB, under Chrome's 1 MiB host→extension cap with the wrapper. */
export const CHUNK_BYTES = 600 * 1024;
export const SOCKET_MAX_IN = 8 * 1024 * 1024;
export const SOCKET_MAX_OUT = 64 * 1024 * 1024;
/** Chrome refuses extension→host messages over 64 MiB; anything larger from Chrome means a broken stream. */
const NATIVE_MAX_IN = 64 * 1024 * 1024;

export interface Chunk { id: string; index: number; count: number; data: string }

/** Split a message into chunk envelopes when its JSON exceeds the threshold; otherwise return it as is. */
export function chunkMessage(msg: unknown, threshold = CHUNK_THRESHOLD, sliceBytes = CHUNK_BYTES): unknown[] {
  const bytes = Buffer.from(JSON.stringify(msg), "utf8");
  if (bytes.length <= threshold) return [msg];
  const id = randomUUID();
  const count = Math.ceil(bytes.length / sliceBytes);
  const out: unknown[] = [];
  for (let index = 0; index < count; index++)
    out.push({ chunk: { id, index, count, data: bytes.subarray(index * sliceBytes, (index + 1) * sliceBytes).toString("base64") } });
  return out;
}

/** Reassembles chunk envelopes; returns the whole message when the last slice arrives, else undefined. */
export class ChunkAssembler {
  private parts = new Map<string, Buffer[]>();
  push(msg: any): { done: true; message: any } | { done: false } {
    const c: Chunk | undefined = msg?.chunk;
    if (!c) return { done: true, message: msg };
    let parts = this.parts.get(c.id);
    if (!parts) this.parts.set(c.id, (parts = new Array(c.count)));
    parts[c.index] = Buffer.from(c.data, "base64");
    for (let i = 0; i < c.count; i++) if (!parts[i]) return { done: false };
    this.parts.delete(c.id);
    return { done: true, message: JSON.parse(Buffer.concat(parts).toString("utf8")) };
  }
}

type Endian = "LE" | "BE";
const nativeEndian: Endian = endianness();

function readU32(b: Buffer, at: number, e: Endian) { return e === "LE" ? b.readUInt32LE(at) : b.readUInt32BE(at); }

/** Reads length-prefixed JSON frames from a stream. Calls onError (and stops) on an oversize frame. */
export function readFrames(input: Readable, onMessage: (msg: any) => void, opts: { endian?: Endian; max?: number; onError?: (e: Error) => void } = {}) {
  const endian = opts.endian ?? "LE";
  const max = opts.max ?? SOCKET_MAX_IN;
  let buf: Buffer = Buffer.alloc(0);
  let dead = false;
  const onData = (chunk: Buffer) => {
    if (dead) return;
    buf = buf.length ? Buffer.concat([buf, chunk]) : chunk;
    while (buf.length >= 4) {
      const len = readU32(buf, 0, endian);
      if (len > max) {
        dead = true;
        input.off("data", onData);
        opts.onError?.(new Error(`Frame of ${len} bytes exceeds ${max}`));
        return;
      }
      if (buf.length < 4 + len) return;
      const body = buf.subarray(4, 4 + len);
      buf = buf.subarray(4 + len);
      let msg: unknown;
      try { msg = JSON.parse(body.toString("utf8")); } catch (e) { opts.onError?.(e as Error); continue; }
      onMessage(msg);
    }
  };
  input.on("data", onData);
}

export function encodeFrame(msg: unknown, endian: Endian = "LE"): Buffer {
  const body = Buffer.from(JSON.stringify(msg), "utf8");
  const head = Buffer.alloc(4);
  if (endian === "LE") head.writeUInt32LE(body.length); else head.writeUInt32BE(body.length);
  return Buffer.concat([head, body]);
}

/** Native-messaging side: native-endian frames, chunked outbound, reassembled inbound. */
export function nativePort(input: Readable, output: Writable, onMessage: (msg: any) => void, onError?: (e: Error) => void) {
  const assembler = new ChunkAssembler();
  readFrames(input, (m) => {
    let r;
    try { r = assembler.push(m); } catch (e) { onError?.(e as Error); return; }
    if (r.done) onMessage(r.message);
  }, { endian: nativeEndian, max: NATIVE_MAX_IN, onError });
  return {
    send(msg: unknown) {
      for (const part of chunkMessage(msg)) output.write(encodeFrame(part, nativeEndian));
    },
  };
}
