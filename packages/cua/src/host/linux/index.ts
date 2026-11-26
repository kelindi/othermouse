// Linux `desktop` target: forwards `DesktopLinux.<command>` to native/linux, checks every window-targeting
// call against the Linux policy lists, and owns per-window element-id compaction.
import type { Driver, IPCAppPolicyResult, RequestOptions } from "../../driver.js";

type Input = Record<string, unknown>;
type Ctx = { turn: { sessionId: string; turnId: string }; execId: string; setResponseMeta(meta: Record<string, unknown>): void };
/** `checkApp` from desktop.ts (injected to keep the module graph acyclic). */
export type Check = (policyDriver: Driver, ctx: Ctx, app: string) => Promise<IPCAppPolicyResult>;

export interface AXNode {
  id: string; role: string; name?: string; description?: string; value?: string;
  states?: string[]; actions?: string[]; children?: AXNode[];
}

export const unknownElement = (id: string) => `Unknown element ID ${id} for this window; refresh get_window_state()`;

// ---- policy (Linux ids). Matched against the app id, its last dotted component, and its name. ----
const set = (s: string) => new Set(s.split(/\s+/).filter(Boolean));
const FORBIDDEN = set(`
  gnome-terminal gnome-terminal-server org.gnome.terminal org.gnome.console kgx org.gnome.ptyxis ptyxis konsole
  org.kde.konsole xterm uxterm urxvt rxvt kitty alacritty wezterm org.wezfurlong.wezterm terminator tilix
  com.gexperts.tilix xfce4-terminal lxterminal qterminal foot footclient st ghostty com.mitchellh.ghostty tabby warp
  blackbox terminology guake tilda yakuake cool-retro-term hyper
  polkit-gnome-authentication-agent-1 polkit-kde-authentication-agent-1 gcr-prompter pinentry pinentry-gtk-2
  pinentry-gnome3 pinentry-qt lxpolkit xfce-polkit mate-polkit
  codex chatgpt tcu tcu-linux-driver`);

export function linuxPolicy(app: string, name = app): IPCAppPolicyResult {
  const keys = [app, app.split(".").pop() ?? app, name].map((k) => k.toLowerCase());
  const hit = (s: Set<string>) => keys.some((k) => s.has(k));
  return {
    decision: hit(FORBIDDEN) ? "forbidden" : "allowed",
    target: { bundleIdentifier: app, displayName: name, appPath: app },
  };
}

// ---- element ids: compact decimal strings per window, stable for the same native element across reads ----

export class ElementIds {
  #windows = new Map<number, { toCompact: Map<string, string>; toNative: Map<string, string> }>();

  #for(window: number) {
    let w = this.#windows.get(window);
    if (!w) this.#windows.set(window, (w = { toCompact: new Map(), toNative: new Map() }));
    return w;
  }

  /** Rewrites every node id in place and returns the tree. */
  compact(window: number, tree: AXNode): AXNode {
    const w = this.#for(window);
    const visit = (n: AXNode) => {
      let id = w.toCompact.get(n.id);
      if (id === undefined) {
        id = String(w.toCompact.size);
        w.toCompact.set(n.id, id);
        w.toNative.set(id, n.id);
      }
      n.id = id;
      n.children?.forEach(visit);
    };
    visit(tree);
    return tree;
  }

  native(window: number, id: unknown): string {
    const native = this.#windows.get(window)?.toNative.get(String(id));
    if (native === undefined) throw new Error(unknownElement(String(id)));
    return native;
  }
}

/** The `desktop` execute path for target `linux`. */
export function createLinuxDesktop(driver: Driver, check: Check) {
  const ids = new ElementIds();
  const apps = new Map<number, { id: string; name: string }>(); // window → app, from the latest listing

  const call = (method: string, input: Input, opts: RequestOptions) => driver.request(`DesktopLinux.${method}`, input, opts);

  async function appOf(window: number, opts: RequestOptions) {
    if (!apps.has(window)) {
      const list = (await call("list_apps", {}, opts)) as { id: string; name: string; windows: { id: number }[] }[];
      for (const a of list) for (const w of a.windows) apps.set(w.id, { id: a.id, name: a.name });
    }
    const app = apps.get(window);
    if (!app) throw new Error(`Window ${window} is unavailable.`);
    return app;
  }

  /** Policy answered locally. */
  const policyDriver = (names: Map<string, string>): Driver => ({
    async request(type: string, req: unknown) {
      if (type === "ComputerUseIPCAppPolicyRequest") {
        const app = (req as { app: string }).app;
        return linuxPolicy(app, names.get(app) ?? app);
      }
      throw new Error(`Unsupported request on Linux: ${type}`);
    },
  }) as Driver;

  async function gate(ctx: Ctx, app: { id: string; name: string }) {
    await check(policyDriver(new Map([[app.id, app.name]])), ctx, app.id);
  }

  return {
    async execute(method: string, input: Input, ctx: Ctx): Promise<unknown> {
      const opts: RequestOptions = { turn: { session_id: ctx.turn.sessionId, turn_id: ctx.turn.turnId, call_id: ctx.execId } };
      if (method === "list_apps" || method === "list_windows") {
        const result = await call(method, input, opts);
        if (method === "list_apps") {
          apps.clear();
          for (const a of result as { id: string; name: string; windows: { id: number }[] }[]) for (const w of a.windows) apps.set(w.id, { id: a.id, name: a.name });
        }
        return result;
      }
      if (method === "launch_app") {
        const app = String(input.app ?? "");
        await gate(ctx, { id: app, name: app });
        return call(method, input, opts);
      }
      const window = typeof input.window === "number" ? input.window : undefined;
      if (window === undefined) return call(method, input, opts); // clipboard_*, move_relative, desktop get_screenshot

      await gate(ctx, await appOf(window, opts));
      const req = { ...input };
      if (req.element_id !== undefined && req.element_id !== null) req.element_id = ids.native(window, req.element_id);
      const result = await call(method, req, opts);
      if (method === "get_window_state") {
        const r = result as { window?: number; app?: string; ax_tree?: AXNode | null };
        const observed = typeof r.window === "number" ? r.window : window;
        if (r.app) apps.set(observed, { id: r.app, name: apps.get(window)?.name ?? r.app });
        if (r.ax_tree && typeof r.ax_tree === "object") ids.compact(observed, r.ax_tree);
      }
      return result;
    },
  };
}

export { launchLinuxDriver, linuxDriverPath, privateLinuxDriver } from "./launch.js";
