// Native driver client and the TS mirror of the wire types (CoreMessages.swift).
import { execFile } from "node:child_process";
import { existsSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { isSea } from "node:sea";
import { launchLinuxDriver, privateLinuxDriver } from "./host/linux/launch.js";
import { launchWindowsDriver, privateWindowsDriver, windowsPipePath } from "./host/windows/launch.js";

export const IPC_API_VERSION = "TCUComputerUseIPC-1";
export const MAX_FRAME_BYTES = 8_388_608;
export const DEFAULT_TIMEOUT_MS = 120_000;
export const DRIVER_UNAVAILABLE = process.platform === "darwin"
  ? "Other Mouse isn't running. Open Other Mouse (in Applications) and finish setup — Accessibility and Screen Recording."
  : "The Other Mouse driver is not running and could not be started.";

// ---- wire types. Optional Swift fields may arrive missing or null. ----

export type SwiftDate = number; // seconds since 2001-01-01T00:00:00Z
export interface IPCApp { pid: number; bundleIdentifier: string; appPath?: string | null }
export interface IPCDiscoveredApp {
  displayName: string; bundleIdentifier: string; appPath?: string | null; lastUsedDate?: SwiftDate | null;
  useCount?: number | null; isRunning: boolean; isFrontmost: boolean;
}
export interface IPCTargetDescriptor { bundleIdentifier: string; displayName: string; appPath: string }
export interface IPCAppPolicyResult {
  decision: "allowed" | "denied" | "forbidden"; target: IPCTargetDescriptor;
  /** Set when the target is forbidden because it hosts the asking agent; model-visible. */
  reason?: string | null;
}
export interface IPCScreenshot { url: string; mimeType: string }
export interface IPCSnapshot { text: string; screenshot?: IPCScreenshot | null }
export interface IPCSnapshotResult { app: IPCApp; snapshot: IPCSnapshot; appSpecificInstructions?: string | null }
export interface IPCActionResult { app: IPCApp; snapshot?: IPCSnapshot | null; observationError?: string | null }
export type IPCLocation = { elementID: { _0: string } } | { coordinate: { _0: [number, number] } };
export type IPCAction =
  | { click: { at: IPCLocation; mouseButton: number; clickCount: number; duration?: number; key?: string } }
  | { performSecondaryAction: { elementID: string; action: string } }
  | { setValue: { elementID: string; value: string } }
  | { selectText: { elementID: string; text: string; prefix?: string; suffix?: string; selection: "text" | "cursor_before" | "cursor_after" } }
  | { scroll: { at: IPCLocation; direction: "up" | "down" | "left" | "right"; pages: number } }
  | { drag: { from: [number, number]; to: [number, number] } }
  | { pressKey: { _0: string; duration?: number } }
  | { type: { _0: string } }
  | { paste: { text: string; format: "text" | "md" | "html" } };
export interface PermissionsStatus { accessibility: boolean; screenRecording: boolean }

export type DisplayRegion = { id: number; x: number; y: number; width: number; height: number; scale: number };
export type DisplayPreview = { display: DisplayRegion; jpeg: string };

/** requestType → [request, response]. */
export interface DriverRequests {
  TCUAnnotationRequest: [import("./host/live/ink.js").InkRequest, Record<string, never>];
  TCULiveRequest: [{
    app: string; session: string; operation: "begin" | "observe" | "press" | "changed" | "advance" | "applePlan" | "appleChoice";
    goal?: string; options?: string[]; nativeButtons?: boolean; displayContext?: boolean; previews?: boolean;
    images?: boolean; revision?: string; index?: number; label?: string;
  }, { displays?: DisplayRegion[]; previews?: DisplayPreview[]; selected?: string[]; windowID?: number; revision?: string; fingerprint?: string; options?: string[]; image?: string; rejectedBeforePress?: boolean; changed?: boolean }];
  TCULiveCloseRequest: [{ session: string }, Record<string, never>];
  ComputerUseIPCListAppsRequest: [Record<string, never>, IPCDiscoveredApp[]];
  ComputerUseIPCFrontmostWindowRequest: [Record<string, never>, { bundleIdentifier: string; name: string; windowTitle?: string | null }];
  ComputerUseIPCAppPolicyRequest: [{ app: string }, IPCAppPolicyResult];
  ComputerUseIPCAppGetSnapshotRequest: [{ app: string; disableDiff: boolean }, IPCSnapshotResult];
  ComputerUseIPCAppStartRequest: [{ app: string }, IPCSnapshotResult];
  ComputerUseIPCAppStopRequest: [{ app: string }, Record<string, never>];
  ComputerUseIPCAppModifyRequest: [{ app: string; modification: "activate" | "deactivate" }, Record<string, never>];
  ComputerUseIPCAppPerformActionRequest: [{ app: string; action: IPCAction; observe?: "ax" | "both" }, IPCActionResult];
  ComputerUseIPCStartAudioRecordingRequest: [{ maxDurationMilliseconds?: number }, Record<string, never>];
  ComputerUseIPCStopAudioRecordingRequest: [Record<string, never>, { url: string }];
  ComputerUseIPCTurnEndedRequest: [{ threadID: string; turnID?: string }, Record<string, never>];
  TCUPermissionsStatusRequest: [{ prompt: boolean }, PermissionsStatus];
  TCUViewerRequest: [{ app?: string; mode: "show" | "hide" | "auto" }, Record<string, never>];
  TCUShowSettingsRequest: [Record<string, never>, Record<string, never>];
}

export interface TurnMetadata {
  thread_id?: string; session_id?: string; turn_id?: string; call_id?: string; item_id?: string;
  model?: string; reasoning_effort?: string; turn_started_at_unix_ms?: number;
}
export interface RequestOptions { signal?: AbortSignal; turn?: TurnMetadata | null; timeoutMs?: number }

/** The surface the desktop service needs; tests substitute fakes. */
export interface Driver {
  request<K extends keyof DriverRequests>(type: K, request: DriverRequests[K][0], opts?: RequestOptions): Promise<DriverRequests[K][1]>;
  request(type: string, request: unknown, opts?: RequestOptions): Promise<unknown>;
}

// ---- framing ----

export function encodeFrame(message: unknown): Buffer {
  const body = Buffer.from(JSON.stringify(message), "utf8");
  if (body.length > MAX_FRAME_BYTES) throw new Error("Request exceeds maximum frame size");
  const header = Buffer.alloc(4);
  header.writeUInt32LE(body.length, 0);
  return Buffer.concat([header, body]);
}

export class FrameDecoder {
  #buf: Buffer = Buffer.alloc(0);
  /** Returns every complete message; throws on an oversized length (caller closes the connection). */
  push(chunk: Buffer): unknown[] {
    this.#buf = this.#buf.length ? Buffer.concat([this.#buf, chunk]) : chunk;
    const out: unknown[] = [];
    while (this.#buf.length >= 4) {
      const len = this.#buf.readUInt32LE(0);
      if (len > MAX_FRAME_BYTES) throw new Error(`Frame of ${len} bytes exceeds the 8 MiB limit`);
      if (this.#buf.length < 4 + len) break;
      out.push(JSON.parse(this.#buf.subarray(4, 4 + len).toString("utf8")));
      this.#buf = this.#buf.subarray(4 + len);
    }
    return out;
  }
}

export function defaultSocketPath(env: NodeJS.ProcessEnv = process.env): string {
  if (env.TCU_DRIVER_SOCKET) return env.TCU_DRIVER_SOCKET;
  if (process.platform === "win32") return windowsPipePath(env);
  if (process.platform === "linux") {
    return env.XDG_RUNTIME_DIR ? path.join(env.XDG_RUNTIME_DIR, "tcu", "tcu.sock") : `/tmp/tcu-${process.getuid?.()}/tcu.sock`;
  }
  return path.join(os.homedir(), "Library", "Application Support", "tcu", "ipc", "tcu.sock");
}

/** The enclosing `….app` when this process is the bundled `Contents/MacOS/othermouse` (a Node SEA), else null. */
export function bundledApp(execPath = process.execPath, sea = isSea()): string | null {
  return sea ? (/^(.+\.app)\/Contents\/MacOS\/[^/]+$/.exec(execPath)?.[1] ?? null) : null;
}

/** Other Mouse.app to launch: the bundled binary's own app, else `$TCU_DRIVER_APP`, ~/Applications, /Applications. */
export function driverApp(env: NodeJS.ProcessEnv = process.env, bundled = bundledApp()): string | undefined {
  const candidates = bundled ? [bundled] : [env.TCU_DRIVER_APP, path.join(os.homedir(), "Applications", "Other Mouse.app"), "/Applications/Other Mouse.app"];
  return candidates.find((p): p is string => !!p && existsSync(p));
}

/** `open -g` the driver app. Returns what it opened (the app, or the bundle id) for the unavailable error. */
export async function launchDriver(env: NodeJS.ProcessEnv = process.env): Promise<string | void> {
  if (process.platform === "linux") return launchLinuxDriver(env);
  if (process.platform === "win32") return launchWindowsDriver(env);
  if (process.platform !== "darwin") return;
  const app = driverApp(env);
  const target = app ? ["-a", app] : ["-b", "com.othermouse.app"];
  await new Promise<void>((resolve) =>
    // No -j: a hidden service hides its overlay, banner and PiP viewer windows too.
    execFile("open", ["-g", ...target, "--args", "--owner-pid", String(process.pid)], () => resolve()),
  );
  return target[1];
}

interface Pending { id: number; resolve(v: unknown): void; reject(e: Error): void; timer: NodeJS.Timeout }

export function rpcError(err: { code?: number; message?: string; data?: unknown }): Error {
  return Object.assign(new Error(err.message ?? "Unknown driver error"), { code: err.code, data: err.data });
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export interface DriverClientOptions {
  socketPath?: string;
  /** Launch the driver when it is not reachable (false for `turn-ended`). Default true. */
  launch?: boolean | (() => Promise<string | void>);
  timeoutMs?: number;
  /** Sent as `params.authToken` (a private Linux driver requires it on the first message). */
  token?: string;
}

/**
 * One connection, one request in flight. Requests are queued in call order; a dropped connection is
 * re-established (and the driver re-launched if allowed) on the next request.
 */
export class DriverClient implements Driver {
  readonly socketPath: string;
  #launch: false | (() => Promise<string | void>);
  #token: string | undefined;
  #timeoutMs: number;
  #socket: net.Socket | null = null;
  #pending: Pending | null = null;
  #nextId = 1;
  #queue: Promise<unknown> = Promise.resolve();

  constructor(opts: DriverClientOptions = {}) {
    // Linux: a launching client with no explicit socket gets its own token-gated driver.
    const privFor = process.platform === "linux" ? privateLinuxDriver : process.platform === "win32" ? privateWindowsDriver : null;
    const priv = privFor && (opts.launch ?? true) === true && !opts.socketPath && !process.env.TCU_DRIVER_SOCKET
      ? privFor(defaultSocketPath()) : null;
    this.socketPath = opts.socketPath ?? priv?.socket ?? defaultSocketPath();
    this.#token = opts.token ?? priv?.token;
    this.#launch = opts.launch === false ? false : typeof opts.launch === "function" ? opts.launch
      : priv ? () => (process.platform === "win32" ? launchWindowsDriver(process.env, priv) : launchLinuxDriver(process.env, priv)) : () => launchDriver();
    this.#timeoutMs = opts.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  }

  request<K extends keyof DriverRequests>(type: K, request: DriverRequests[K][0], opts?: RequestOptions): Promise<DriverRequests[K][1]>;
  request(type: string, request: unknown, opts?: RequestOptions): Promise<unknown>;
  request(type: string, request: unknown, opts: RequestOptions = {}): Promise<unknown> {
    return this.#enqueue(async () => {
      const timeoutMs = opts.timeoutMs ?? this.#timeoutMs;
      opts.signal?.throwIfAborted();
      const socket = await this.#connect();
      opts.signal?.throwIfAborted();
      return this.#roundTrip(socket, "request", {
        clientApiVersion: IPC_API_VERSION,
        requestType: type,
        request,
        turnMetadata: opts.turn ?? null,
        deadlineUnixMilliseconds: Date.now() + timeoutMs,
      }, timeoutMs + 2_000);
    });
  }

  /** Connects (launching if allowed) and returns the server's API version. */
  ping(): Promise<string> {
    return this.#enqueue(async () => {
      const r = (await this.#roundTrip(await this.#connect(), "ping", { clientApiVersion: IPC_API_VERSION }, 5_000)) as { serverApiVersion: string };
      return r.serverApiVersion;
    });
  }

  close(): void {
    this.#socket?.destroy();
    this.#socket = null;
  }

  #enqueue<T>(fn: () => Promise<T>): Promise<T> {
    const run = this.#queue.then(fn, fn);
    this.#queue = run.catch(() => {});
    return run;
  }

  async #connect(): Promise<net.Socket> {
    if (this.#socket && !this.#socket.destroyed) return this.#socket;
    const attempt = async (untilMs: number): Promise<net.Socket | null> => {
      while (Date.now() < untilMs) {
        try {
          return await this.#open();
        } catch (e) {
          // version mismatch or peer auth refused: retrying (or relaunching) will not help
          if ([-10013, -10000].includes((e as { code?: number }).code ?? 0)) throw e;
        }
        await sleep(100);
      }
      return null;
    };
    let socket = await attempt(Date.now() + 250);
    let tried: string | void = this.socketPath;
    if (!socket && this.#launch) {
      tried = (await this.#launch()) || this.socketPath;
      socket = await attempt(Date.now() + 5_000);
    }
    if (!socket) throw new Error(`${DRIVER_UNAVAILABLE} (Tried ${tried}.)`);
    return socket;
  }

  /** Connect and ping once. */
  #open(): Promise<net.Socket> {
    return new Promise((resolve, reject) => {
      const socket = net.createConnection(this.socketPath);
      const decoder = new FrameDecoder();
      const fail = (e: Error) => {
        socket.destroy();
        if (this.#socket === socket) this.#socket = null;
        const p = this.#pending;
        if (p) { this.#pending = null; clearTimeout(p.timer); p.reject(e); }
      };
      socket.on("error", (e) => { fail(e); reject(e); });
      socket.on("close", () => fail(new Error("Other Mouse closed the connection.")));
      socket.on("data", (chunk) => {
        let messages: unknown[];
        try { messages = decoder.push(chunk); } catch (e) { fail(e as Error); return; }
        for (const m of messages as { id?: unknown; result?: unknown; error?: { code?: number; message?: string } }[]) {
          const p = this.#pending;
          if (!p || m.id !== p.id) continue;
          this.#pending = null;
          clearTimeout(p.timer);
          if (m.error) p.reject(rpcError(m.error)); else p.resolve(m.result);
        }
      });
      socket.once("connect", () => {
        this.#socket = socket;
        this.#roundTrip(socket, "ping", { clientApiVersion: IPC_API_VERSION }, 1_000).then(
          () => resolve(socket),
          (e) => { socket.destroy(); this.#socket = null; reject(e); },
        );
      });
    });
  }

  #roundTrip(socket: net.Socket, method: string, params: unknown, timeoutMs: number): Promise<unknown> {
    return new Promise((resolve, reject) => {
      const id = this.#nextId++;
      const timer = setTimeout(() => {
        if (this.#pending?.id !== id) return;
        this.#pending = null;
        socket.destroy(); // a late reply would desynchronize the next request
        reject(new Error("Request deadline exceeded"));
      }, timeoutMs);
      this.#pending = { id, resolve, reject, timer };
      try {
        const p = this.#token ? { ...(params as object), authToken: this.#token } : params;
        socket.write(encodeFrame({ jsonrpc: "2.0", id, method, params: p }));
      } catch (e) {
        this.#pending = null;
        clearTimeout(timer);
        reject(e as Error);
      }
    });
  }
}
