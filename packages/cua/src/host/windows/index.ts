// Windows `desktop` target: forwards `DesktopWindows.<command>` to native/windows, checks every window-targeting
// call against the Windows policy lists,
// compacts UIA runtime ids to per-window element indices, and renders the tree into the Windows result shape.
import type { Driver, IPCAppPolicyResult, RequestOptions } from "../../driver.js";
import { findNode, windowsResult, type WinRawState } from "../../kernel/windows/render.js";
import { ElementIds, type AXNode, type Check } from "../linux/index.js";

type Input = Record<string, unknown>;
type Ctx = Parameters<Check>[1];

// ---- policy. Keys: lower-case executable stem (the driver's app id) and the display name. ----
const set = (s: string) => new Set(s.split(/\s+/).filter(Boolean));
const FORBIDDEN = set(`
  cmd powershell powershell_ise pwsh windowsterminal wt openconsole conhost mintty wsl wslhost bash alacritty wezterm
  wezterm-gui hyper tabby warp kitty ghostty
  consent credentialuibroker logonui lockapp winlogon
  codex chatgpt tcu tcu-windows-driver`);

const stem = (app: string) => (app.split(/[\\/]/).pop() ?? app).replace(/\.exe$/i, "").toLowerCase();

export function windowsPolicy(app: string, name = app): IPCAppPolicyResult {
  const keys = [stem(app), name.toLowerCase()];
  const hit = (s: Set<string>) => keys.some((k) => s.has(k));
  return {
    decision: hit(FORBIDDEN) ? "forbidden" : "allowed",
    target: { bundleIdentifier: stem(app), displayName: name, appPath: app },
  };
}

type AppEntry = { id: string; displayName?: string; windows?: { id: number }[] };

/** The `desktop` execute path for target `windows`. */
export function createWindowsDesktop(driver: Driver, check: Check) {
  const ids = new ElementIds();
  const apps = new Map<number, { id: string; name: string }>(); // window → app, from the latest listing

  const call = (method: string, input: Input, opts: RequestOptions) => driver.request(`DesktopWindows.${method}`, input, opts);
  const remember = (list: AppEntry[]) => {
    for (const a of list) for (const w of a.windows ?? []) apps.set(w.id, { id: a.id, name: a.displayName ?? a.id });
  };

  async function appOf(window: number, opts: RequestOptions) {
    if (!apps.has(window)) remember((await call("list_apps", {}, opts)) as AppEntry[]);
    const app = apps.get(window);
    if (!app) throw new Error(`Window ${window} is unavailable.`);
    return app;
  }

  /** Policy is answered here. */
  const policyDriver = (name: string): Driver => ({
    request(type: string, req: unknown) {
      if (type === "ComputerUseIPCAppPolicyRequest") return Promise.resolve(windowsPolicy((req as { app: string }).app, name));
      return Promise.reject(new Error(`Unsupported request on Windows: ${type}`));
    },
  }) as Driver;

  async function gate(ctx: Ctx, app: { id: string; name: string }) {
    await check(policyDriver(app.name), ctx, app.id);
  }

  return {
    async execute(method: string, input: Input, ctx: Ctx): Promise<unknown> {
      const opts: RequestOptions = { turn: { session_id: ctx.turn.sessionId, turn_id: ctx.turn.turnId, call_id: ctx.execId } };
      if (method === "list_apps") {
        const list = (await call(method, input, opts)) as AppEntry[];
        apps.clear();
        remember(list);
        return list;
      }
      if (method === "list_windows" || method === "get_window") return call(method, input, opts);
      if (method === "launch_app") {
        const app = String(input.app ?? "");
        await gate(ctx, { id: stem(app), name: app });
        return call(method, input, opts);
      }
      const window = typeof input.window === "number" ? input.window : undefined;
      if (window === undefined) return call(method, input, opts); // clipboard_*, move_relative, desktop get_screenshot

      await gate(ctx, await appOf(window, opts));
      const req = { ...input };
      if (req.element_index !== undefined && req.element_index !== null) {
        req.element_id = ids.native(window, req.element_index);
        delete req.element_index;
      }
      const result = await call(method, req, opts);
      if (method !== "get_window_state") return result;
      const r = result as WinRawState;
      const focused = r.tree && r.focused_id !== undefined ? findNode(r.tree, r.focused_id) : undefined;
      if (r.tree) ids.compact(window, r.tree as unknown as AXNode); // rewrites ids in place
      r.focused_id = focused?.id;
      return windowsResult(r);
    },
  };
}

export { launchWindowsDriver, privateWindowsDriver, windowsDriverPath, windowsPipePath } from "./launch.js";
