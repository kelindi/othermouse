import { mkdtempSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { isDeepStrictEqual } from "node:util";
import { afterEach, describe, expect, it } from "vitest";
import { bundledApp, DRIVER_UNAVAILABLE, DriverClient, driverApp, encodeFrame, FrameDecoder, MAX_FRAME_BYTES } from "../src/driver.js";
import { runSettings } from "../src/service.js";
import { envelope, fixtures, startFakeDriver } from "./helpers.js";

let stop: (() => Promise<void>) | undefined;
afterEach(async () => { await stop?.(); stop = undefined; });

describe("framing", () => {
  it("is little-endian length + JSON, split across chunks", () => {
    const frame = encodeFrame({ a: 1 });
    expect(frame.readUInt32LE(0)).toBe(7);
    const d = new FrameDecoder();
    expect(d.push(frame.subarray(0, 3))).toEqual([]);
    expect(d.push(Buffer.concat([frame.subarray(3), frame]))).toEqual([{ a: 1 }, { a: 1 }]);
  });
  it("rejects oversized frames", () => {
    const h = Buffer.alloc(4);
    h.writeUInt32LE(MAX_FRAME_BYTES + 1, 0);
    expect(() => new FrameDecoder().push(h)).toThrow(/exceeds/);
  });
});

describe("DriverClient against a fake driver server", () => {
  it("round-trips every testdata/ipc fixture", async () => {
    const all = fixtures();
    const fake = await startFakeDriver((type, request) => {
      const f = all.find((x) => x.requestType === type && isDeepStrictEqual(x.request, request));
      if (!f) throw Object.assign(new Error(`no fixture for ${type}`), { code: -10003 });
      return f.response;
    });
    stop = fake.close;
    const client = new DriverClient({ socketPath: fake.socketPath, launch: false });
    expect(all.length).toBeGreaterThan(20);
    for (const f of all) {
      expect(await client.request(f.requestType, f.request), f.file).toEqual(f.response);
    }
    client.close();
  });

  it("sends the request envelope and surfaces errors as Error(message)", async () => {
    const env = envelope();
    const fake = await startFakeDriver((type) => {
      if (type === "ComputerUseIPCAppStopRequest") throw Object.assign(new Error(env.error.error.message), env.error.error);
      return {};
    });
    stop = fake.close;
    const client = new DriverClient({ socketPath: fake.socketPath, launch: false });
    const turn = env.request.params.turnMetadata;
    const before = Date.now();
    const err = await client.request("ComputerUseIPCAppStopRequest", { app: "TextEdit" }, { turn }).catch((e) => e);
    expect(err).toBeInstanceOf(Error);
    expect(err.message).toBe("You first must call `get_app_state` for 'TextEdit' in this turn.");
    expect(err.code).toBe(-10011);
    expect(String(err)).toBe("Error: You first must call `get_app_state` for 'TextEdit' in this turn.");

    const [ping, req] = fake.received;
    expect({ ...ping, id: 1 }).toEqual(env.ping);
    const { deadlineUnixMilliseconds, ...params } = req.params;
    const { deadlineUnixMilliseconds: _d, ...expected } = env.request.params;
    expect(Object.keys(req.params)).toEqual(Object.keys(env.request.params));
    expect(params).toEqual(expected);
    expect(deadlineUnixMilliseconds).toBeGreaterThanOrEqual(before + 120_000);
    expect(deadlineUnixMilliseconds).toBeLessThan(before + 125_000);
    client.close();
  });

  it("serializes concurrent requests in call order", async () => {
    let active = 0;
    let maxActive = 0;
    const order: number[] = [];
    const fake = await startFakeDriver(async (_t, req) => {
      maxActive = Math.max(maxActive, ++active);
      await new Promise((r) => setTimeout(r, 5));
      order.push(req.n);
      active--;
      return { n: req.n };
    });
    stop = fake.close;
    const client = new DriverClient({ socketPath: fake.socketPath, launch: false });
    const results = await Promise.all([1, 2, 3, 4].map((n) => client.request("X", { n })));
    expect(results).toEqual([1, 2, 3, 4].map((n) => ({ n })));
    expect(order).toEqual([1, 2, 3, 4]);
    expect(maxActive).toBe(1);
    client.close();
  });

  it("launches when unreachable and fails with the exact message", async () => {
    let launched = 0;
    const client = new DriverClient({ socketPath: "/tmp/tcu-nonexistent.sock", launch: async () => { launched++; }, timeoutMs: 1000 });
    const started = Date.now();
    await expect(client.ping()).rejects.toThrow(`${DRIVER_UNAVAILABLE} (Tried /tmp/tcu-nonexistent.sock.)`);
    expect(launched).toBe(1);
    expect(Date.now() - started).toBeGreaterThanOrEqual(5_000);
  }, 10_000);

  it("does not relaunch when the driver refuses the peer (-10000)", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "tcu-"));
    const socketPath = path.join(dir, "d.sock");
    const server = net.createServer((socket) => {
      const decoder = new FrameDecoder();
      socket.on("data", (chunk) => {
        for (const m of decoder.push(chunk) as any[]) {
          socket.end(encodeFrame({ jsonrpc: "2.0", id: m.id, error: { code: -10000, message: "Sender process is not authenticated" } }));
        }
      });
    });
    await new Promise<void>((r) => server.listen(socketPath, r));
    stop = () => new Promise<void>((r) => server.close(() => r()));
    let launched = 0;
    const client = new DriverClient({ socketPath, launch: async () => { launched++; } });
    await expect(client.ping()).rejects.toThrow("Sender process is not authenticated");
    expect(launched).toBe(0);
  });

  it("reconnects after the server drops the connection", async () => {
    const fake = await startFakeDriver(() => ({ ok: true }));
    stop = fake.close;
    const client = new DriverClient({ socketPath: fake.socketPath, launch: false });
    await client.request("A", {});
    fake.drop();
    await new Promise((r) => setTimeout(r, 20));
    expect(await client.request("B", {})).toEqual({ ok: true });
    client.close();
  });
});

describe("tcu settings", () => {
  it.runIf(process.platform === "darwin")("asks the driver to show its Settings window", async () => {
    const calls: unknown[][] = [];
    let closed = false;
    const client = { request: async (...a: unknown[]) => { calls.push(a); return {}; }, close: () => { closed = true; } };
    expect(await runSettings([], client as never)).toBe(0);
    expect(calls).toEqual([["TCUShowSettingsRequest", {}]]);
    expect(closed).toBe(true);
  });
});

describe("bundled binary (Node SEA in Other Mouse.app)", () => {
  it("finds its enclosing app only when it is a SEA under Contents/MacOS", () => {
    expect(bundledApp("/Applications/Other Mouse.app/Contents/MacOS/othermouse", true)).toBe("/Applications/Other Mouse.app");
    expect(bundledApp("/Applications/Other Mouse.app/Contents/MacOS/othermouse", false)).toBeNull();
    expect(bundledApp("/opt/homebrew/bin/node", true)).toBeNull();
  });

  it("launches its own app, not the ~/Applications lookup", () => {
    const own = mkdtempSync(path.join(os.tmpdir(), "tcu-app-"));
    expect(driverApp({ TCU_DRIVER_APP: os.tmpdir() }, own)).toBe(own);
    expect(driverApp({ TCU_DRIVER_APP: own }, null)).toBe(own);
  });
});
