// Builds the model-facing `cua` object. Runs inside the kernel; tests drive it with a fake nodeRepl.
import { getDesktopApp, getMacApp, type BindingContext, type Desktop } from "./bindings.js";
import { createBrowserApi, bindTab, type Browsers, type ClientTab, type ClientBrowser } from "./browser.js";
import { Emitter, readDoc, type DocTarget, type NodeRepl } from "./emitter.js";

export interface CuaOptions {
  browser: boolean;
  computer: boolean;
  /** Override how the browser runtime is obtained (tests). Default: `@tcu/browser/client` `setupBrowserRuntime`. */
  setupBrowser?: (options: BrowserSetupOptions) => Promise<{ browsers: Browsers }>;
  readDoc?: (name: string) => string;
}

/** What cua passes to the browser client. */
export interface BrowserSetupOptions {
  environment: string;
  undocumentedApiMembers: string[];
  excludedDocumentation: string[];
  decorateTab(tab: ClientTab, browser: ClientBrowser): ClientTab;
}

const BROWSER_ENVS = new Set(["desktop"]);

/** The raw `desktop` proxy (`cua.computer`). If setup fails, every method rejects with the setup error. */
export async function createDesktopProxy(nodeRepl: NodeRepl): Promise<{ desktop: Desktop; ok: boolean }> {
  try {
    const { target, methods } = (await nodeRepl.rpc("desktop", { type: "setup" })) as { target: Desktop["target"]; methods: string[] };
    const desktop = { target } as Desktop;
    for (const method of methods) desktop[method] = (...args: unknown[]) => nodeRepl.rpc("desktop", { type: "execute", method, args });
    return { desktop, ok: true };
  } catch (err) {
    const fail = () => Promise.reject(err);
    const desktop = new Proxy({} as Desktop, { get: (_t, key) => (key === "then" ? undefined : fail) });
    return { desktop, ok: false };
  }
}

function platformTarget(nodeRepl: NodeRepl): Desktop["target"] {
  const p = nodeRepl.env.TCU_PLATFORM;
  return p === "linux" ? "linux" : p === "win32" || p === "windows" ? "windows" : "mac";
}

export async function createCua(nodeRepl: NodeRepl, opts: CuaOptions): Promise<{ cua: Record<string, unknown>; agent?: unknown }> {
  const browserEnv = nodeRepl.env.TCU_BROWSER_ENV;
  if (opts.browser && browserEnv !== undefined && !BROWSER_ENVS.has(browserEnv)) throw new Error("Invalid TCU_BROWSER_ENV");

  // Late-bound so the browser client can decorate tabs it hands out itself (popups, `tabs.get`).
  let decorate: ((tab: ClientTab, browser: ClientBrowser) => ClientTab) | null = null;
  const [desktopResult, runtime] = await Promise.all([
    opts.computer ? createDesktopProxy(nodeRepl) : undefined,
    opts.browser ? setupBrowser(opts, browserEnv, (tab, browser) => decorate?.(tab, browser) ?? tab) : undefined,
  ]);
  const desktop = desktopResult?.desktop;
  const target: DocTarget = !desktop ? "no-cua" : desktopResult.ok ? desktop.target : platformTarget(nodeRepl);
  const emitter = new Emitter(nodeRepl, target, opts.readDoc ?? readDoc);
  const ctx: BindingContext = { emitter, seenBundles: new Set() };
  const browserApi = runtime ? createBrowserApi(runtime.browsers, emitter) : undefined;
  if (browserApi) decorate = (tab, browser) => bindTab(tab, browser, emitter);

  const apps = async (): Promise<unknown[]> => {
    if (!desktop) return [];
    if (target === "linux") {
      const list: { id: unknown; name?: string; windows?: unknown[] }[] = await desktop.list_apps();
      return list.map((a) => ({ id: a.id, displayName: a.name, isRunning: (a.windows?.length ?? 0) > 0, windows: a.windows }));
    }
    return desktop.list_apps();
  };

  const cua: Record<string, unknown> = {
    async getState(o: { emit?: boolean } = {}) {
      const errors: string[] = [];
      const [a, b] = await Promise.allSettled([apps(), browserApi ? browserApi.inventory(errors) : Promise.resolve([])]);
      if (a.status === "rejected") errors.unshift(`Native apps: ${String(a.reason)}`);
      if (b.status === "rejected") errors.push(`Browsers: ${String(b.reason)}`);
      const state: Record<string, unknown> = {
        apps: a.status === "fulfilled" ? a.value : [],
        browsers: b.status === "fulfilled" ? b.value : [],
      };
      if (errors.length) state.errors = errors;
      await emitter.emit({ state, emit: o.emit });
      return state;
    },
    rewriteDocumentation: () => emitter.rewrite(),
  };

  if (desktop) {
    cua.computer = desktop;
    cua.listApps = async (o: { emit?: boolean } = {}) => {
      const list = await apps();
      await emitter.emit({ state: list, emit: o.emit });
      return list;
    };
    cua.getApp = (t: unknown) => (target === "mac" ? getMacApp(desktop, t, ctx) : getDesktopApp(desktop, t, ctx));
    if (target !== "mac") {
      cua.listWindows = async (o: { emit?: boolean } = {}) => {
        const list = await desktop.list_windows();
        await emitter.emit({ state: list, emit: o.emit });
        return list;
      };
    }
  }
  if (runtime && browserApi) {
    const { inventory: _inventory, ...methods } = browserApi;
    Object.assign(cua, { browsers: runtime.browsers }, methods);
  }

  await emitter.emit(); // core docs land in the first tool result (the banner runs inside the first exec)
  return { cua, agent: runtime };
}

/**
 * Browser runtime from `@tcu/browser/client` `setupBrowserRuntime(options)`. A failed setup must not take the
 * computer surface down with it: the provider then rejects every call with the setup error, which getState
 * reports as `Browsers: <err>`.
 */
async function setupBrowser(opts: CuaOptions, environment = "desktop", decorateTab: BrowserSetupOptions["decorateTab"]): Promise<{ browsers: Browsers }> {
  const options: BrowserSetupOptions = {
    environment,
    undocumentedApiMembers: ["Tab.ax"],
    excludedDocumentation: ["tab-claiming-chrome", "tab-mentions-iab", "confirmations"],
    decorateTab,
  };
  try {
    if (opts.setupBrowser) return await opts.setupBrowser(options);
    const client = (await import("@tcu/browser/client")) as { setupBrowserRuntime?: (o: BrowserSetupOptions) => Promise<{ browsers: Browsers }> };
    if (typeof client.setupBrowserRuntime !== "function") throw new Error("The browser access host is unavailable");
    return await client.setupBrowserRuntime(options);
  } catch (err) {
    const fail = () => Promise.reject(err);
    return { browsers: { list: fail, get: fail } };
  }
}
