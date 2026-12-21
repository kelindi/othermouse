import { inkInput } from "./host/live/ink.js";
import { trackLive, trackedDriver, trackedProviders } from "./host/live/metrics.js";
import { LiveController } from "./host/live/controller.js";
// The `desktop` host service: runs in the trusted host, checks every app-targeting call against
// policy (forbidden and denied apps), and maps snake_case method inputs onto driver requests. Nothing here asks the
// user for approval; the agent asks before sensitive steps (docs/confirmations.md).
import { readFileSync } from "node:fs";
import { createLinuxDesktop } from "./host/linux/index.js";
import { createWindowsDesktop } from "./host/windows/index.js";
import { DriverClient, type Driver, type IPCAction, type IPCAppPolicyResult, type IPCDiscoveredApp, type IPCLocation, type TurnMetadata } from "./driver.js";

// ---- structural host contract (declared locally on purpose) ----

export interface ExecContext {
  execId: string;
  requestMeta: unknown;
  turn: { sessionId: string; turnId: string };
  write(text: string, itemId?: string): void;
  emitImage(bytes: Uint8Array, mimeType: string): void;
  setResponseMeta(meta: Record<string, unknown>): void;
  signal: AbortSignal;
}
export interface HostService {
  handleRpc(request: unknown, ctx: ExecContext): Promise<unknown>;
  afterExec?(ctx: ExecContext): Promise<void>;
  turnEnded?(turn: { sessionId: string; turnId: string }): Promise<void>;
  classifyError?(err: unknown): string | undefined;
}

export type DesktopTarget = "mac" | "linux" | "windows";

export const MAC_METHODS = [
  "list_apps", "get_app_state", "click", "drag", "paste", "perform_secondary_action",
  "press_key", "scroll", "select_text", "set_value", "type_text",
] as const;
const AUDIO_METHODS = ["start_audio_recording", "stop_audio_recording"];
// Linux/Windows drivers take these commands verbatim as `Desktop<Platform>.<command>`.
const DESKTOP_METHODS = [
  "get_window_state", "get_screenshot", "list_apps", "list_windows", "click", "scroll", "drag", "drag_handle", "move",
  "move_relative", "press_key", "key_down", "key_up", "type_text", "type_characters", "activate_window", "launch_app",
  "perform_secondary_action", "clipboard_read", "clipboard_write", "clipboard_release",
];
const WINDOWS_EXTRA = ["get_window", "set_value"];

export const NEED_LOCATION = "Provide element_index or both x and y.";

export interface DesktopServiceOptions {
  driver?: Driver;
  target?: DesktopTarget;
  enableAudio?: boolean;
  liveEnv?: NodeJS.ProcessEnv;
}

export function platformTarget(platform: string = process.platform): DesktopTarget {
  return platform === "linux" ? "linux" : platform === "win32" ? "windows" : "mac";
}

/** `ComputerUseIPCDiscoveredApp` → model-facing app info, keys in this exact order. */
export function mapDiscoveredApp(a: IPCDiscoveredApp): Record<string, unknown> {
  const out: Record<string, unknown> = {
    displayName: a.displayName,
    id: a.bundleIdentifier || a.displayName || "unknown",
    isRunning: a.isRunning,
  };
  if (a.lastUsedDate != null) out.lastUsedDate = a.lastUsedDate;
  if (a.useCount != null) out.useCount = a.useCount;
  return out;
}

type Input = Record<string, unknown>;

function turnMetadata(ctx: ExecContext): TurnMetadata {
  return { session_id: ctx.turn.sessionId, turn_id: ctx.turn.turnId, call_id: ctx.execId };
}

const BUTTONS: Record<string, number> = { left: 0, l: 0, right: 1, r: 1, middle: 2, m: 2 };
const DIRECTIONS: Record<string, "up" | "down" | "left" | "right"> = { up: "up", u: "up", down: "down", d: "down", left: "left", l: "left", right: "right", r: "right" };

const has = (v: unknown) => v !== undefined && v !== null && v !== "";
function location(input: Input): IPCLocation {
  if (has(input.element_index)) return { elementID: { _0: String(input.element_index) } };
  if (typeof input.x === "number" && typeof input.y === "number") return { coordinate: { _0: [input.x, input.y] } };
  throw new Error(NEED_LOCATION);
}
function optional<T extends Input>(o: T): T {
  for (const k of Object.keys(o)) if (o[k] === undefined || o[k] === null) delete o[k];
  return o;
}

/** snake_case desktop input → `ComputerUseIPCAction`. */
export function macAction(method: string, input: Input): IPCAction {
  const el = () => String(input.element_index);
  switch (method) {
    case "click": {
      const b = input.mouse_button ?? "left";
      const mouseButton = typeof b === "number" ? b : BUTTONS[String(b)];
      if (mouseButton === undefined) throw new Error(`Invalid mouse button: ${String(b)}`);
      return { click: optional({ at: location(input), mouseButton, clickCount: (input.click_count as number) ?? 1, duration: input.duration as number, key: input.key as string }) };
    }
    case "drag":
      return { drag: { from: [input.from_x as number, input.from_y as number], to: [input.to_x as number, input.to_y as number] } };
    case "paste":
      return { paste: { text: String(input.text ?? ""), format: (input.format as "text") ?? "text" } };
    case "perform_secondary_action":
      return { performSecondaryAction: { elementID: el(), action: String(input.action) } };
    case "press_key":
      return { pressKey: optional({ _0: String(input.key), duration: input.duration as number }) };
    case "scroll": {
      const direction = DIRECTIONS[String(input.direction)];
      if (!direction) throw new Error(`Invalid scroll direction: ${String(input.direction)}`);
      const pages = (input.pages as number) ?? 1;
      if (!(pages > 0)) throw new Error("pages must be greater than 0");
      return { scroll: { at: location(input), direction, pages } };
    }
    case "select_text":
      return { selectText: optional({ elementID: el(), text: String(input.text), prefix: input.prefix as string, suffix: input.suffix as string, selection: ((input.selection_type ?? input.selection) as "text") ?? "text" }) };
    case "set_value":
      return { setValue: { elementID: el(), value: String(input.value) } };
    case "type_text":
      return { type: { _0: String(input.text) } };
  }
  throw new Error(`Unknown desktop method: ${method}`);
}

/**
 * Policy check: returns the policy result for an app agents may use; throws the model-visible refusal for a
 * forbidden or denied one. Shared by the `desktop` service and `tcu tools`.
 */
export async function checkApp(driver: Driver, ctx: ExecContext, app: string): Promise<IPCAppPolicyResult> {
  const policy = await driver.request("ComputerUseIPCAppPolicyRequest", { app }, { turn: turnMetadata(ctx) });
  const { target } = policy;
  if (policy.decision === "denied") throw new Error(`Computer Use is blocked from using the app '${target.bundleIdentifier}' by your organization's policy.`);
  if (policy.decision === "forbidden") throw new Error(policy.reason ?? `Computer Use is not allowed to use the app '${target.bundleIdentifier}' for safety reasons.`);
  return policy;
}

export function createDesktopService(opts: DesktopServiceOptions = {}): HostService & { readonly driver: Driver; readonly target: DesktopTarget } {
  const driver = opts.driver ?? new DriverClient();
  const target = opts.target ?? platformTarget();
  const audio = opts.enableAudio ?? process.env.TCU_ENABLE_AUDIO === "1";
  const liveEnv = opts.liveEnv ?? process.env;
  const metrics = liveEnv.TCU_LIVE_METRICS === "1";
  const displays = liveEnv.TCU_LIVE_DISPLAYS === "1";
  const live = new LiveController(metrics || displays ? trackedDriver(driver, displays) : driver,
    liveEnv, metrics ? trackedProviders : undefined);
  const inkEnv = opts.liveEnv ?? process.env;
  const inkApps = new Set(inkEnv.TCU_LIVE_INK === "1"
    ? inkEnv.TCU_LIVE_APPS?.split(",").map(id => id.trim()).filter(Boolean) : []);
  const methods = target === "mac"
    ? [...MAC_METHODS, ...(inkApps.size ? ["annotate_window"] : []), ...(live.enabled ? ["run_live", "steer_live"] : []),
       ...(live.previewsEnabled ? ["preview_displays"] : []), ...(audio ? AUDIO_METHODS : [])]
    : [...DESKTOP_METHODS, ...(target === "windows" ? WINDOWS_EXTRA : [])];

  const linux = target === "linux" ? createLinuxDesktop(driver, (d, ctx, app) => checkApp(d, ctx as ExecContext, app)) : null;
  const windows = target === "windows" ? createWindowsDesktop(driver, (d, ctx, app) => checkApp(d, ctx as ExecContext, app)) : null;

  async function execute(method: string, input: Input, ctx: ExecContext): Promise<unknown> {
    if (!methods.includes(method)) throw new Error(`Unknown desktop method: ${method}`);
    const turn = turnMetadata(ctx);
    if (linux) return linux.execute(method, input, ctx);
    if (windows) return windows.execute(method, input, ctx);
    if (method === "list_apps") return (await driver.request("ComputerUseIPCListAppsRequest", {}, { turn })).map(mapDiscoveredApp);
    if (method === "start_audio_recording") {
      return driver.request("ComputerUseIPCStartAudioRecordingRequest", optional({ maxDurationMilliseconds: input.max_duration_ms as number }), { turn });
    }
    if (method === "stop_audio_recording") {
      const { url } = await driver.request("ComputerUseIPCStopAudioRecordingRequest", {}, { turn });
      const filepath = new URL(url).pathname;
      const bytes = readFileSync(filepath);
      return { filepath, data_url: `data:audio/wav;base64,${bytes.toString("base64")}`, bytes: bytes.length };
    }

    // App-targeting: check policy, substitute the resolved path, tag the response.
    const policy = await checkApp(driver, ctx, String(input.app ?? ""));
    if (method === "preview_displays") return live.preview(policy.target.bundleIdentifier, policy.target.appPath, ctx);
    if (method === "steer_live") {
      const { goal, expectedRevision, requestId } = input;
      if (typeof goal !== "string" || typeof expectedRevision !== "number" || !Number.isSafeInteger(expectedRevision)
        || (requestId !== undefined && typeof requestId !== "string")) throw new Error("Invalid steering request");
      const accepted = live.steer(ctx.turn, requestId ?? ctx.execId, policy.target.bundleIdentifier, goal, expectedRevision);
      return { accepted, ...(accepted && { revision: expectedRevision + 1 }) };
    }
    if (method === "run_live") {
      const run = () => live.run(input, policy.target.bundleIdentifier, ctx, policy.target.appPath);
      return metrics || displays ? trackLive(run, metrics) : run();
    }
    const app = policy.target.appPath;
    if (method === "annotate_window") {
      if (!inkApps.has(policy.target.bundleIdentifier)) throw new Error("Annotations are disabled for this app.");
      return driver.request("TCUAnnotationRequest", inkInput.parse({ ...input, app }), { turn, signal: ctx.signal });
    }
    if (method === "get_app_state") {
      const r = await driver.request("ComputerUseIPCAppGetSnapshotRequest", { app, disableDiff: input.disableDiff === true }, { turn });
      return {
        app, bundleIdentifier: r.app.bundleIdentifier, text: r.snapshot.text,
        screenshot: r.snapshot.screenshot ? { url: r.snapshot.screenshot.url, mimeType: r.snapshot.screenshot.mimeType } : null,
        ...(r.appSpecificInstructions ? { appSpecificInstructions: r.appSpecificInstructions } : {}),
      };
    }
    const observe = method === "click" ? input.observe : undefined;
    if (observe !== undefined && observe !== "ax" && observe !== "both") {
      throw new Error('click observe must be "ax" or "both".');
    }
    const action = macAction(method, input);
    const result = await driver.request("ComputerUseIPCAppPerformActionRequest",
      { app, action, ...(observe ? { observe } : {}) }, { turn });
    if (!observe) return null;
    // Older drivers ignore unknown fields. A separate get_app_state could relaunch
    // an app the click closed. Let the caller decide whether to read again.
    if (!result.snapshot) {
      const reason = result.observationError ?? "The driver returned no state. Update Other Mouse or read the app state separately.";
      return { observationError: "Click dispatched. Do not repeat the click. " + reason };
    }
    return {
      app, bundleIdentifier: result.app.bundleIdentifier, text: result.snapshot.text,
      screenshot: observe === "both" ? result.snapshot.screenshot ?? null : null,
    };
  }

  return {
    driver,
    target,
    async handleRpc(request, ctx) {
      const req = request as { type?: string; method?: string; args?: unknown[] };
      if (req?.type === "setup") return { target, methods };
      if (req?.type === "execute") return execute(String(req.method), (req.args?.[0] ?? {}) as Input, ctx);
      throw new Error(`Unsupported desktop request: ${String(req?.type)}`);
    },
    async afterExec(ctx) { live.stop(ctx.turn, ctx.execId); },
    async turnEnded(turn) { live.stop(turn); },
    classifyError: () => "cua_error",
  };
}
