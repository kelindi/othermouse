// The trusted host core: runs `js` execs against the kernel, dispatches nodeRepl.rpc to in-process services,
// assembles the tool result, and owns turn identity and turn end.
import { randomUUID } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { isSea } from "node:sea";
import { KernelProcess, PACKAGE_ROOT, nodeVersionError, type KernelOptions } from "./kernel-process.js";
import { rpcCall } from "../framing.js";

// ---- structural service contract (declared locally on purpose) ----
export interface Turn { sessionId: string; turnId: string }
export interface ExecContext {
  execId: string;
  requestMeta: unknown;
  turn: Turn;
  write(text: string, itemId?: string): void;
  emitImage(bytes: Uint8Array, mimeType: string): void;
  setResponseMeta(meta: Record<string, unknown>): void;
  signal: AbortSignal;
}

/** Model-visible, same words as the driver's `-10012`. */
export const USER_STOPPED = "The user stopped what you were doing. Stop, and ask the user how they want to continue.";
export interface HostService {
  handleRpc(request: unknown, ctx: ExecContext): Promise<unknown>;
  afterExec?(ctx: ExecContext): Promise<void> | void;
  turnEnded?(turn: Turn): Promise<void> | void;
  classifyError?(err: unknown): string | undefined;
  revealPreview?(ticket: string): Promise<void>;
  /** Optional, browser only: `tcu mcpapps open` via the control socket. */
  mcpappsOpen?(params: { url: string; title?: string }): Promise<unknown>;
}
export type ServiceFactory = () => HostService | Promise<HostService>;

export interface TextItem { type: "text"; text: string }
export interface ImageItem { type: "image"; data: string; mimeType: string }
export interface ToolResult { content: (TextItem | ImageItem)[]; isError?: boolean; _meta?: Record<string, unknown>; [k: string]: unknown }

export const AFTER_EXEC_TIMEOUT_MS = 10_000;
export const TURN_ENDED_TIMEOUT_MS = 4_000;
export const DEFAULT_TIMEOUT_MS = 30_000;

const defaultServices: Record<string, ServiceFactory> = {
  async desktop() {
    const mod: any = await import("@tcu/cua");
    if (typeof mod.createDesktopService !== "function") throw new Error("Trusted RPC service is not configured: desktop");
    return mod.createDesktopService();
  },
  async browser() {
    const mod: any = await import("@tcu/browser");
    if (typeof mod.createBrowserService !== "function") throw new Error("Trusted RPC service is not configured: browser");
    return mod.createBrowserService({ viewer: process.platform === "darwin" ? browserViewer : undefined });
  },
};

export function tcuHome(): string {
  return process.env.TCU_HOME ?? path.join(os.homedir(), ".tcu");
}

// Share only with an already running local viewer.
const browserViewer = {
  enabled() {
    if (!existsSync(driverSocketPath())) return false;
    try {
      const config = JSON.parse(readFileSync(path.join(tcuHome(), "config.json"), "utf8"));
      return config.viewer !== "off" && config.overlay?.viewer?.mode !== "never";
    } catch { return true; }
  },
  async send(request: { ticket: string; name: string; data?: string }, turn: Turn) {
    await rpcCall(driverSocketPath(), "request", {
      clientApiVersion: "TCUComputerUseIPC-1",
      requestType: "TCUBrowserPreviewRequest",
      request,
      turnMetadata: { thread_id: turn.sessionId, turn_id: turn.turnId },
      deadlineUnixMilliseconds: Date.now() + 1000,
    }, 1000);
  },
};

export function driverSocketPath(): string {
  return process.env.TCU_DRIVER_SOCKET ?? path.join(os.homedir(), "Library/Application Support/tcu/ipc/tcu.sock");
}

/**
 * Host turn end: tell the driver, but only if it is already running (never launch). `idle`: the host's
 * idle fallback ended it, which the driver must not take as a reason to lift a stop.
 */
export async function notifyDriverTurnEnded(turn: Turn, opts: { idle?: boolean } = {}): Promise<void> {
  const sock = driverSocketPath();
  if (!existsSync(sock)) return;
  await rpcCall(sock, "request", {
    clientApiVersion: "TCUComputerUseIPC-1",
    requestType: "ComputerUseIPCTurnEndedRequest",
    request: { threadID: turn.sessionId, turnID: turn.turnId, ...(opts.idle ? { idle: true } : {}) },
    turnMetadata: null,
    deadlineUnixMilliseconds: Date.now() + 1000,
  }, 1000).catch(() => {});
}

function configTurnIdleMs(): number {
  if (process.env.TCU_TURN_IDLE_MS) return Number(process.env.TCU_TURN_IDLE_MS);
  try {
    const v = JSON.parse(readFileSync(path.join(tcuHome(), "config.json"), "utf8")).turnIdleMs;
    if (typeof v === "number") return v;
  } catch {}
  return 60_000;
}

export function wallTimeText(ms: number): string {
  return `Wall time: ${(ms / 1000).toFixed(4)} seconds\nOutput:`;
}

/** Item order: wall time, unnamed output, error, named outputs (first-write order), images. */
export function assembleResult(r: {
  wallMs: number; output: string; error?: string; errorKind?: string; named: Map<string, string[]>; images: ImageItem[];
  durationMs?: number; responseMeta?: Record<string, unknown>;
}): ToolResult {
  const content: (TextItem | ImageItem)[] = [{ type: "text", text: wallTimeText(r.wallMs) }];
  const out = r.output.endsWith("\n") ? r.output.slice(0, -1) : r.output;
  if (out) content.push({ type: "text", text: out });
  if (r.error !== undefined) content.push({ type: "text", text: r.error });
  for (const parts of r.named.values()) content.push({ type: "text", text: parts.join("\n") });
  content.push(...r.images);
  return {
    content,
    isError: r.error !== undefined,
    _meta: { "tcu/executionDurationMs": r.durationMs ?? 0, ...(r.errorKind ? { "tcu/errorKind": r.errorKind } : {}), ...r.responseMeta },
  };
}

export function textResult(text: string, isError = false): ToolResult {
  return { content: [{ type: "text", text }], isError };
}

const withTimeout = <T>(p: Promise<T> | T, ms: number) =>
  Promise.race([Promise.resolve(p), new Promise<void>((r) => setTimeout(r, ms).unref())]);

/** Countdown for the js timeout. */
class Clock {
  private timer?: NodeJS.Timeout;
  constructor(private ms: number, private onExpire: () => void) {}
  start() {
    if (this.ms <= 0) return; // timeout_ms 0 means "no timeout"
    this.timer = setTimeout(this.onExpire, this.ms);
  }
  stop() {
    clearTimeout(this.timer);
    this.timer = undefined;
  }
}

export interface HostOptions {
  services?: Record<string, ServiceFactory>;
  kernel?: Partial<KernelOptions>;
  driverTurnEnded?: (turn: Turn, opts: { idle?: boolean }) => Promise<void>;
  turnIdleMs?: number;
}

interface RunArgs { code: string; timeoutMs?: number; meta?: unknown; signal?: AbortSignal }

export class Host {
  readonly sessionId = randomUUID();
  private turnN = 1;
  private activeKey: Turn | null = null; // turn with js activity since the last turn end
  private ended = new Set<string>();
  private idleTimer?: NodeJS.Timeout;
  private kernel: KernelProcess | null = null;
  private kernelStarting: Promise<KernelProcess> | null = null;
  private services = new Map<string, Promise<HostService>>();
  private queue: Promise<unknown> = Promise.resolve();
  private execN = 0;
  private abortCurrent: ((message: string) => void) | null = null;
  private addedDirs: string[] = [];
  private factories: Record<string, ServiceFactory>;
  private turnIdleMs: number;
  /** A harness hook (or the turn_ended tool) ended a turn at least once: the idle fallback is off from then on. */
  private hookSeen = false;
  /**
   * A stop in the driver (`userStopped` on the control socket) while no cell was running: the next app or browser command of
   * a turn in progress is refused once, so the agent hears about it. Nothing stays blocked after that.
   */
  stopped = false;
  /** This host already told the agent about the last stop, so the driver's own one-time refusal is retried, not shown. */
  private told = false;
  private lastTurn: Turn | null = null;
  /** Conversations this host has served: its own id and any the harness sent in turn metadata. */
  readonly sessions = new Set<string>();

  constructor(private opts: HostOptions = {}) {
    this.factories = opts.services ?? defaultServices;
    this.turnIdleMs = opts.turnIdleMs ?? configTurnIdleMs();
  }

  // ---------- turns ----------

  currentTurn(meta?: unknown): Turn {
    let md: any = (meta as any)?.["x-codex-turn-metadata"];
    if (typeof md === "string") {
      try {
        md = JSON.parse(md);
      } catch {
        md = null;
      }
    }
    const sid = md?.session_id ?? md?.thread_id;
    if (typeof sid === "string" && sid) return { sessionId: sid, turnId: typeof md.turn_id === "string" ? md.turn_id : `t${this.turnN}` };
    return { sessionId: this.sessionId, turnId: `t${this.turnN}` };
  }

  private touchTurn(turn: Turn): void {
    this.activeKey = turn;
    this.lastTurn = turn;
    this.sessions.add(turn.sessionId);
    clearTimeout(this.idleTimer);
    if (this.turnIdleMs > 0 && !this.hookSeen) {
      this.idleTimer = setTimeout(() => void this.turnEnded({ hook_event_name: "idle" }), this.turnIdleMs);
      this.idleTimer.unref();
    }
  }

  /**
   * Explicit ids (turn_ended tool, Codex notify) end exactly that turn; a bare hook (Claude Code, Cursor,
   * opencode, idle) ends the turn that saw js activity, if any. Repeats are ignored. Returns the ended turn.
   * Any end other than `idle` is a real one: it turns the idle fallback off for good and lifts a stop.
   */
  async turnEnded(event: { hook_event_name?: string; session_id?: string; turn_id?: string }): Promise<Turn | null> {
    const idle = event.hook_event_name === "idle";
    const lift = !idle && this.stopped;
    if (!idle) {
      this.hookSeen = true;
      this.stopped = false;
      this.told = false;
    }
    let turn: Turn | null;
    if (event.session_id && event.turn_id) turn = { sessionId: event.session_id, turnId: event.turn_id };
    else turn = this.activeKey ?? (lift ? this.lastTurn : null);
    if (!turn) return null;
    const notify = this.opts.driverTurnEnded ?? notifyDriverTurnEnded;
    const key = `${turn.sessionId}\u0000${turn.turnId}`;
    if (this.ended.has(key)) {
      if (lift) await notify(turn, {}).catch(() => {}); // the driver lifts its stop on a real end only
      return null;
    }
    this.ended.add(key);
    if (this.activeKey && this.activeKey.sessionId === turn.sessionId && this.activeKey.turnId === turn.turnId) {
      this.activeKey = null;
      clearTimeout(this.idleTimer);
    }
    if (turn.sessionId === this.sessionId && turn.turnId === `t${this.turnN}`) this.turnN++;
    const services = await Promise.all([...this.services.values()].map((p) => p.catch(() => null)));
    await Promise.all(services.map((s) => s?.turnEnded && withTimeout(Promise.resolve().then(() => s.turnEnded!(turn!)).catch(() => {}), TURN_ENDED_TIMEOUT_MS)));
    await notify(turn, idle ? { idle: true } : {}).catch(() => {});
    return turn;
  }

  /**
   * The user stopped the agents (the driver's `userStopped`, from Pause): abort the running cell, which tells the agent. With no cell
   * running, the next app or browser command carries the message instead (once).
   */
  userStopped(): void {
    if (this.abortCurrent) {
      this.told = true;
      this.abortCurrent(`js execution stopped; kernel reset. ${USER_STOPPED}`);
    } else if (this.activeKey) this.stopped = true; // between cells of a turn; an idle agent was not doing anything
  }

  /** The user chose Resume in the menu (the driver's `userResumed`). */
  userResumed(): void {
    this.stopped = false;
    this.told = false;
  }

  // ---------- services ----------

  getService(name: string): Promise<HostService> {
    let p = this.services.get(name);
    if (!p) {
      const factory = Object.hasOwn(this.factories, name) ? this.factories[name] : undefined;
      if (!factory) return Promise.reject(new Error(`Trusted RPC service is not configured: ${name}`));
      p = Promise.resolve().then(factory);
      this.services.set(name, p);
      p.catch(() => this.services.delete(name)); // retry creation on the next call
    }
    return p;
  }

  // ---------- kernel ----------

  private kernelOptions(): KernelOptions {
    const k = this.opts.kernel ?? {};
    const surfaces = process.env.TCU_ENABLED_SURFACES ?? "computer,browser";
    const kernelEnv: Record<string, string> = {
      TCU_ENABLED_SURFACES: surfaces,
      TCU_BROWSER_ENV: process.env.TCU_BROWSER_ENV ?? "desktop",
      TCU_PLATFORM: process.platform,
    };
    if (process.env.TCU_ENABLE_AUDIO) kernelEnv.TCU_ENABLE_AUDIO = process.env.TCU_ENABLE_AUDIO;
    const userDirs = (process.env.TCU_NODE_MODULE_DIRS ?? "").split(path.delimiter).filter(Boolean);
    return {
      node: process.env.TCU_NODE,
      cwd: process.cwd(),
      kernelEnv,
      // Our own node_modules first so the banner's `@tcu/cua/globals` resolves.
      moduleDirs: [path.join(PACKAGE_ROOT, "node_modules"), ...userDirs],
      banner: process.env.TCU_KERNEL_BANNER,
      denyDirs: process.env.TCU_HOME ? [process.env.TCU_HOME] : [],
      ...k,
      // The bundled app never runs model code unsandboxed: TCU_KERNEL_SANDBOX=0 is a dev-checkout switch.
      sandbox: isSea() || (k.sandbox ?? process.env.TCU_KERNEL_SANDBOX !== "0"),
    };
  }

  private async ensureKernel(): Promise<KernelProcess> {
    if (this.kernel && !this.kernel.exited) return this.kernel;
    if (!this.kernelStarting) {
      this.kernelStarting = (async () => {
        const opts = this.kernelOptions();
        const bad = nodeVersionError(opts.node ?? process.execPath);
        if (bad) throw new Error(bad);
        const k = new KernelProcess(opts);
        await k.ready;
        for (const dir of this.addedDirs) k.send({ type: "add_node_module_dir", path: dir });
        this.kernel = k;
        return k;
      })().finally(() => {
        this.kernelStarting = null;
      });
    }
    return this.kernelStarting;
  }

  /** `js_reset`: kill the kernel; bindings and module caches go with it, services and added dirs stay. */
  reset(): string {
    this.abortCurrent?.("js execution reset");
    this.kernel?.kill();
    this.kernel = null;
    return "Kernel reset.";
  }

  addNodeModuleDir(dir: string): void {
    this.addedDirs.push(dir);
    this.kernel?.send({ type: "add_node_module_dir", path: dir });
  }

  close(): void {
    clearTimeout(this.idleTimer);
    this.kernel?.kill();
  }

  // ---------- exec ----------

  async runJs(args: RunArgs): Promise<ToolResult> {
    const t0 = performance.now();
    const turn = this.currentTurn(args.meta);
    this.touchTurn(turn);
    const prior = this.queue;
    let release!: () => void;
    this.queue = new Promise<void>((r) => (release = r));
    try {
      await prior;
      if (args.signal?.aborted) {
        return assembleResult({ wallMs: performance.now() - t0, output: "", error: "js execution cancelled before execution", named: new Map(), images: [] });
      }
      return await this.exec(args, turn, t0);
    } finally {
      release();
      this.touchTurn(turn);
    }
  }

  private async exec(args: RunArgs, turn: Turn, t0: number): Promise<ToolResult> {
    let output = "";
    const named = new Map<string, string[]>();
    const images: ImageItem[] = [];
    let responseMeta: Record<string, unknown> = {};
    let durationMs: number | undefined;
    const finish = (error?: string, errorKind?: string) =>
      assembleResult({ wallMs: performance.now() - t0, output, error, errorKind, named, images, durationMs, responseMeta });

    let kernel: KernelProcess;
    try {
      kernel = await this.ensureKernel();
    } catch (e) {
      return finish((e as Error).message);
    }

    const execId = `x${++this.execN}`;
    const abort = new AbortController();
    const write = (text: string, itemId?: string | null) => {
      if (itemId) {
        const parts = named.get(itemId) ?? [];
        parts.push(text);
        named.set(itemId, parts);
      } else output += text;
    };
    let clock!: Clock;
    const ctx: ExecContext = {
      execId,
      requestMeta: args.meta ?? null,
      turn,
      write: (text, itemId) => write(text, itemId),
      emitImage: (bytes, mimeType) => images.push({ type: "image", data: Buffer.from(bytes).toString("base64"), mimeType }),
      setResponseMeta: (meta) => (responseMeta = { ...responseMeta, ...meta }),
      signal: abort.signal,
    };

    const outcome = await new Promise<{ error?: string; kind?: string; killed?: boolean }>((resolve) => {
      let submitted = false;
      const settle = (r: { error?: string; kind?: string; killed?: boolean }) => {
        clock.stop();
        kernel.off("message", onMessage);
        kernel.off("exit", onExit);
        args.signal?.removeEventListener("abort", onCancel);
        this.abortCurrent = null;
        resolve(r);
      };
      const kill = (error: string) => {
        abort.abort(new Error(error));
        kernel.kill();
        if (this.kernel === kernel) this.kernel = null;
        settle({ error, killed: true });
      };
      clock = new Clock(args.timeoutMs ?? DEFAULT_TIMEOUT_MS, () => kill("js execution timed out; kernel reset, rerun your request"));
      const onCancel = () => kill("js execution cancelled; kernel reset");
      const onExit = () => {
        if (this.kernel === kernel) this.kernel = null;
        abort.abort(new Error("kernel exited"));
        settle({ error: kernel.crashMessage(), killed: true });
      };
      const onMessage = (msg: any) => {
        if (msg.exec_id !== execId && msg.id !== execId) return;
        switch (msg.type) {
          case "write":
            write(msg.kind === "console" ? `${msg.text}\n` : String(msg.text), msg.item_id);
            break;
          case "emit_image": {
            const m = /^data:([^;,]+);base64,([A-Za-z0-9+/]*={0,2})$/.exec(String(msg.image_url));
            if (m) images.push({ type: "image", data: m[2]!, mimeType: m[1]! });
            kernel.send(m
              ? { type: "emit_result", id: msg.id, ok: true }
              : { type: "emit_result", id: msg.id, ok: false, error: "nodeRepl.emitImage received an invalid base64 data URL" });
            break;
          }
          case "rpc":
            void this.dispatchRpc(kernel, msg, ctx);
            break;
          case "submitted_code_complete":
            submitted = true;
            clock.stop();
            durationMs = msg.execution_duration_ms;
            break;
          case "exec_result":
            if (!submitted) clock.stop();
            if (msg.fatal) {
              // The kernel is exiting; make sure the next call starts a fresh one.
              kernel.kill();
              if (this.kernel === kernel) this.kernel = null;
            }
            settle(msg.ok ? {} : { error: String(msg.error ?? ""), kind: msg.error_kind });
            break;
        }
      };
      this.abortCurrent = kill;
      kernel.on("message", onMessage);
      kernel.on("exit", onExit);
      args.signal?.addEventListener("abort", onCancel, { once: true });
      if (args.signal?.aborted) return onCancel();
      kernel.send({ type: "exec", id: execId, code: args.code, request_meta: args.meta ?? null });
      clock.start();
    });

    if (!outcome.killed) {
      // After-exec hooks: sequential, 10 s each, output merged into this result.
      for (const p of this.services.values()) {
        const s = await p.catch(() => null);
        if (s?.afterExec) await withTimeout(Promise.resolve().then(() => s.afterExec!(ctx)).catch(() => {}), AFTER_EXEC_TIMEOUT_MS);
      }
    }
    return finish(outcome.error, outcome.kind ?? (outcome.killed ? "execution_reset" : undefined));
  }

  private async dispatchRpc(kernel: KernelProcess, msg: any, ctx: ExecContext): Promise<void> {
    let service: HostService | undefined;
    try {
      if (this.stopped) { // every trusted service, app and browser alike; said once
        this.stopped = false;
        this.told = true;
        throw new Error(USER_STOPPED);
      }
      service = await this.getService(String(msg.service));
      const told = this.told && msg.service === "desktop";
      if (told) this.told = false;
      let value: unknown;
      try {
        value = await service.handleRpc(msg.request, ctx);
      } catch (err) {
        // The driver refuses each stopped conversation once too; the agent has heard it from us already.
        if (!told || !String((err as Error)?.message).includes(USER_STOPPED)) throw err;
        value = await service.handleRpc(msg.request, ctx);
      }
      kernel.send({ type: "rpc_result", id: msg.id, ok: true, value: value ?? null });
    } catch (err) {
      const kind = service?.classifyError?.(err) ?? (msg.service === "desktop" ? "cua_error" : msg.service === "browser" ? "browser_error" : "unknown");
      kernel.send({ type: "rpc_result", id: msg.id, ok: false, error: (err as Error)?.message ?? String(err), error_kind: kind });
    }
  }
}
