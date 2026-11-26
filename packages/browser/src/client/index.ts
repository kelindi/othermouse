// Kernel-side browser client: builds Agent/Browsers/Browser/Tab objects whose members
// exist only where the selected backend supports them, and turns every call into nodeRepl.rpc("browser", …).
// Runs inside the untrusted kernel: no Node built-ins, only what the vm context provides.

type Rpc = (service: string, request: unknown) => Promise<any>;

export interface SetupOptions {
  rpc?: Rpc;
  /** Called once per Tab object; may mutate it and/or return the object to hand out. */
  decorateTab?: (tab: any, browser: any) => any;
  environment?: string;
  undocumentedApiMembers?: string[];
  excludedDocumentation?: string[];
}

declare const nodeRepl: { rpc: Rpc } | undefined;

const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
function fromBase64(s: string): Uint8Array {
  const clean = s.replace(/[^A-Za-z0-9+/]/g, "");
  const out = new Uint8Array(Math.floor((clean.length * 3) / 4));
  let o = 0, buf = 0, bits = 0;
  for (const c of clean) {
    buf = (buf << 6) | B64.indexOf(c);
    bits += 6;
    if (bits >= 8) { bits -= 8; out[o++] = (buf >> bits) & 0xff; }
  }
  return out.subarray(0, o);
}

const ms = (o?: { timeoutMs?: number }) => (o?.timeoutMs !== undefined ? { timeout_ms: o.timeoutMs } : {});

function textSel(kind: string, text: string | RegExp, exact?: boolean): string {
  if (text instanceof RegExp || Object.prototype.toString.call(text) === "[object RegExp]") return `internal:${kind}=${String(text)}`;
  return `internal:${kind}=${JSON.stringify(text)}${exact ? "s" : "i"}`;
}
function attrVal(text: string | RegExp, exact?: boolean): string {
  if (typeof text !== "string") return String(text);
  return `"${text.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"${exact ? "s" : "i"}`;
}

function serializeFn(fn: unknown, withTarget: boolean, arg: unknown): string {
  const a = arg === undefined ? "undefined" : JSON.stringify(arg);
  if (typeof fn === "function") return `(t) => (${String(fn)})(${withTarget ? "t, " : ""}${a})`;
  return `(t) => { const f = (${String(fn)}); return typeof f === "function" ? f(${withTarget ? "t, " : ""}${a}) : f; }`;
}

export async function setupBrowserRuntime(opts: SetupOptions = {}): Promise<any> {
  const rpc: Rpc = opts.rpc ?? ((s, r) => {
    const repl = typeof nodeRepl !== "undefined" ? nodeRepl : (globalThis as any).nodeRepl;
    if (!repl) throw new Error("nodeRepl is not available");
    return repl.rpc(s, r);
  });
  const setup = await rpc("browser", { method: "setup", params: {
    environment: opts.environment ?? "desktop",
    undocumentedApiMembers: opts.undocumentedApiMembers ?? [],
    excludedDocumentation: opts.excludedDocumentation ?? [],
  } });
  const disabled = new Set<string>(setup.disabledMemberIds ?? []);
  const exec = (type: string, payload: Record<string, unknown> = {}) => rpc("browser", { method: "execute", params: { type, ...payload } });

  /** Assigns members whose `Class.member` id is supported. */
  function build(cls: string, support: Record<string, boolean> | undefined, members: Record<string, unknown>) {
    const o: Record<string, unknown> = {};
    for (const [name, value] of Object.entries(members)) {
      const id = `${cls}.${name}`;
      if (disabled.has(id)) continue;
      if (support && support[id] === false) continue;
      o[name] = value;
    }
    return o;
  }

  const browserCache = new Map<string, any>();

  async function makeBrowser(info: any): Promise<any> {
    const cached = browserCache.get(info.id);
    if (cached) return cached;
    const s: Record<string, boolean> = info.apiSupport ?? {};
    const bid = info.id as string;
    const B = { browser_id: bid };
    const tabCache = new Map<string, any>();

    function makeTab(id: string): any {
      const existing = tabCache.get(id);
      if (existing) return existing;
      const T = { ...B, tab_id: id };
      const axGet = async (mode: "state" | "screenshot" | "both" = "state", o?: { disableDiffing?: boolean }) => {
        const content = mode === "screenshot" ? "screenshot" : mode === "both" ? "axStateAndScreenshot" : "axState";
        const r = await exec("tab_ax_get_state", { ...T, content, ...(o?.disableDiffing ? { disable_diffing: true } : {}) });
        if (mode === "screenshot") {
          if (r.data === undefined) throw new Error(r.screenshot_unavailable ?? "Screenshot unavailable");
          return fromBase64(r.data);
        }
        if (mode === "both") return { state: r.state, ...(r.data !== undefined ? { screenshot: fromBase64(r.data) } : {}),
          ...(r.screenshot_unavailable ? { screenshotUnavailable: r.screenshot_unavailable } : {}) };
        return r.state as string;
      };
      const action = (a: Record<string, unknown>) => exec("tab_ax_action", { ...T, action: a }).then(() => undefined);
      const loc = (selector: string): any => {
        const L: any = {
          selector,
          all: async () => { const { count } = await exec("playwright_locator_count", { ...T, selector }); return Array.from({ length: count }, (_, i) => loc(`${selector} >> nth=${i}`)); },
          allTextContents: async (o?: { timeoutMs?: number }) => (await exec("playwright_locator_all_text_contents", { ...T, selector, ...ms(o) })).values,
          and: (other: any) => loc(`${selector} >> internal:and=${JSON.stringify(other.selector)}`),
          check: (o: any = {}) => exec("playwright_locator_set_checked", { ...T, selector, checked: true, ...(o.force ? { force: true } : {}), ...ms(o) }).then(() => undefined),
          uncheck: (o: any = {}) => exec("playwright_locator_set_checked", { ...T, selector, checked: false, ...(o.force ? { force: true } : {}), ...ms(o) }).then(() => undefined),
          setChecked: (checked: boolean, o: any = {}) => exec("playwright_locator_set_checked", { ...T, selector, checked, ...(o.force ? { force: true } : {}), ...ms(o) }).then(() => undefined),
          click: (o: any = {}) => exec("playwright_locator_click", { ...T, selector, ...(o.button ? { button: o.button } : {}), ...(o.modifiers ? { modifiers: o.modifiers } : {}), ...(o.force ? { force: true } : {}), ...ms(o) }).then(() => undefined),
          dblclick: (o: any = {}) => exec("playwright_locator_dblclick", { ...T, selector, ...(o.button ? { button: o.button } : {}), ...(o.modifiers ? { modifiers: o.modifiers } : {}), ...(o.force ? { force: true } : {}), ...ms(o) }).then(() => undefined),
          count: async () => (await exec("playwright_locator_count", { ...T, selector })).count,
          downloadMedia: async (o?: { timeoutMs?: number }) => (await exec("playwright_locator_download_media", { ...T, selector, ...ms(o) })).path,
          evaluate: async (fn: unknown, arg?: unknown, o?: { timeoutMs?: number }) => (await exec("playwright_evaluate", { ...T, selector, script: serializeFn(fn, true, arg), ...ms(o) })).value,
          evaluateAll: async (fn: unknown, arg?: unknown, o?: { timeoutMs?: number }) => (await exec("playwright_evaluate", { ...T, selector, selector_mode: "all", script: serializeFn(fn, true, arg), ...ms(o) })).value,
          fill: (value: string, o?: { timeoutMs?: number }) => exec("playwright_locator_fill", { ...T, selector, value, replace: true, ...ms(o) }).then(() => undefined),
          type: (value: string, o?: { timeoutMs?: number }) => exec("playwright_locator_fill", { ...T, selector, value, replace: false, ...ms(o) }).then(() => undefined),
          filter: (o: any = {}) => {
            let sel = selector;
            if (o.hasText !== undefined) sel += ` >> ${textSel("has-text", o.hasText)}`;
            if (o.hasNotText !== undefined) sel += ` >> ${textSel("has-not-text", o.hasNotText)}`;
            if (o.has) sel += ` >> internal:has=${JSON.stringify(o.has.selector)}`;
            if (o.hasNot) sel += ` >> internal:has-not=${JSON.stringify(o.hasNot.selector)}`;
            if (o.visible !== undefined) sel += ` >> visible=${o.visible ? "true" : "false"}`;
            return loc(sel);
          },
          first: () => loc(`${selector} >> nth=0`),
          last: () => loc(`${selector} >> nth=-1`),
          nth: (i: number) => loc(`${selector} >> nth=${i}`),
          or: (other: any) => loc(`${selector} >> internal:or=${JSON.stringify(other.selector)}`),
          getAttribute: async (name: string, o?: { timeoutMs?: number }) => (await exec("playwright_locator_get_attribute", { ...T, selector, name, ...ms(o) })).value,
          innerText: async (o?: { timeoutMs?: number }) => (await exec("playwright_locator_inner_text", { ...T, selector, ...ms(o) })).value,
          textContent: async (o?: { timeoutMs?: number }) => (await exec("playwright_locator_text_content", { ...T, selector, ...ms(o) })).value,
          isEnabled: async () => (await exec("playwright_locator_is_enabled", { ...T, selector })).value,
          isVisible: async () => (await exec("playwright_locator_is_visible", { ...T, selector })).value,
          locator: (sel: string, o: any = {}) => loc(`${selector} >> ${sel}`).filter(o),
          press: (value: string, o?: { timeoutMs?: number }) => exec("playwright_locator_press", { ...T, selector, value, ...ms(o) }).then(() => undefined),
          pressSequentially: (value: string, o?: { timeoutMs?: number }) => exec("playwright_locator_press_sequentially", { ...T, selector, value, ...ms(o) }).then(() => undefined),
          selectOption: (value: unknown, o?: { timeoutMs?: number }) => exec("playwright_locator_select_option", { ...T, selector, values: Array.isArray(value) ? value : [value], ...ms(o) }).then(() => undefined),
          waitFor: (o: { state?: string; timeoutMs?: number } = {}) => exec("playwright_locator_wait_for", { ...T, selector, state: o.state ?? "visible", ...ms(o) }).then(() => undefined),
          ...finders((sel) => loc(`${selector} >> ${sel}`)),
        };
        return L;
      };
      const frameLoc = (prefix: string): any => ({
        frameLocator: (sel: string) => frameLoc(`${prefix} >> ${sel} >> internal:control=enter-frame`),
        locator: (sel: string) => loc(`${prefix} >> ${sel}`),
        ...finders((sel) => loc(`${prefix} >> ${sel}`)),
      });
      const dialogObj = (d: { id: string; type: string }) => {
        const h = (action: "accept" | "dismiss", prompt_text?: string) => exec("tab_handle_js_dialog", { ...T, dialog_id: d.id, action, ...(prompt_text !== undefined ? { prompt_text } : {}) }).then(() => undefined);
        const o: any = { type: d.type, dismiss: () => h("dismiss") };
        if (d.type === "confirm") o.accept = () => h("accept");
        if (d.type === "prompt") o.accept = (text: string) => h("accept", text);
        return o;
      };
      const playwright = build("PlaywrightAPI", s, {
        domSnapshot: async () => (await exec("playwright_dom_snapshot", T)).dom_snapshot,
        elementInfo: (o: any) => exec("playwright_element_info", { ...T, x: o.x, y: o.y, ...(o.includeNonInteractable ? { include_non_interactable: true } : {}) }),
        elementScreenshot: async (o: any) => fromBase64((await exec("playwright_element_screenshot", { ...T, x: o.x, y: o.y, ...(o.includeNonInteractable ? { include_non_interactable: true } : {}) })).data),
        evaluate: async (fn: unknown, arg?: unknown, o?: { timeoutMs?: number }) => (await exec("playwright_evaluate", { ...T, script: serializeFn(fn, false, arg), ...ms(o) })).value,
        expectNavigation: async (act: () => Promise<unknown>, o: any = {}) => {
          const before = (await exec("get_tab", T)).url;
          const r = await act();
          if (o.url) await exec("playwright_wait_for_url", { ...T, url: o.url, ...(o.waitUntil ? { wait_until: o.waitUntil } : {}), ...ms(o) });
          else {
            const deadline = Date.now() + (o.timeoutMs ?? 30000);
            while ((await exec("get_tab", T)).url === before) {
              if (Date.now() > deadline) throw new Error(`Timeout ${o.timeoutMs ?? 30000}ms exceeded while waiting for navigation`);
              await exec("playwright_wait_for_timeout", { ...T, timeout_ms: 100 });
            }
            await exec("playwright_wait_for_load_state", { ...T, state: o.waitUntil ?? "load", ...ms(o) });
          }
          return r;
        },
        frameLocator: (sel: string) => frameLoc(`${sel} >> internal:control=enter-frame`.replace(/^ >> /, "")),
        locator: (sel: string) => loc(sel),
        ...finders((sel) => loc(sel)),
        waitForEvent: async (event: string, o?: { timeoutMs?: number }) => {
          if (event === "download") {
            const { download_id } = await exec("playwright_wait_for_download", { ...T, ...ms(o) });
            return { path: async (po?: { timeoutMs?: number }) => (await exec("playwright_download_path", { ...T, download_id, ...ms(po) })).path };
          }
          if (event === "filechooser") {
            const { file_chooser_id, is_multiple } = await exec("playwright_wait_for_file_chooser", { ...T, ...ms(o) });
            return { isMultiple: () => is_multiple,
              setFiles: (files: string | string[], so?: { timeoutMs?: number }) => exec("playwright_file_chooser_set_files", { ...T, file_chooser_id, files: Array.isArray(files) ? files : [files], ...ms(so) }).then(() => undefined) };
          }
          throw new Error(`Unsupported event: ${event}`);
        },
        waitForLoadState: (o: any = {}) => exec("playwright_wait_for_load_state", { ...T, state: o.state ?? "load", ...ms(o) }).then(() => undefined),
        waitForTimeout: (timeoutMs: number) => exec("playwright_wait_for_timeout", { ...T, timeout_ms: timeoutMs }).then(() => undefined),
        waitForURL: (url: string, o: any = {}) => exec("playwright_wait_for_url", { ...T, url, ...(o.waitUntil ? { wait_until: o.waitUntil } : {}), ...ms(o) }).then(() => undefined),
      });
      const tabCaps: string[] = info.capabilities?.tab ?? [];
      const tab: any = build("Tab", s, {
        id,
        ax: build("AXAPI", s, {
          get: axGet,
          write: async (mode: "state" | "screenshot" | "both" = "state", o?: { disableDiffing?: boolean }) => {
            const r: any = await axGet(mode, o);
            const repl: any = (globalThis as any).nodeRepl;
            if (mode === "state") repl?.write(r);
            else if (mode === "screenshot") await repl?.emitImage(r);
            else { repl?.write(r.state); if (r.screenshot) await repl?.emitImage(r.screenshot); }
          },
          click: (target: number | [number, number], o: any = {}) => action({ kind: "click", target, ...(o.mouseButton ? { mouse_button: o.mouseButton } : {}),
            ...(o.clickCount !== undefined ? { click_count: o.clickCount } : {}), ...(o.key ? { key: o.key } : {}), ...(o.duration !== undefined ? { duration: o.duration } : {}) }),
          drag: (from: [number, number], to: [number, number]) => action({ kind: "drag", from, to }),
          paste: (i: number | null, text: string, o: any = {}) => action({ kind: "paste", element_index: i, text, format: o.format ?? "text" }),
          performSecondaryAction: (i: number, a: string) => action({ kind: "perform_secondary_action", element_index: i, action: a }),
          pressKey: (i: number | null, key: string, o: any = {}) => action({ kind: "press_key", element_index: i, key, ...(o.duration !== undefined ? { duration: o.duration } : {}) }),
          scroll: (target: number | [number, number], direction: string, pages?: number) => action({ kind: "scroll", target, direction, ...(pages !== undefined ? { pages } : {}) }),
          selectText: (i: number, text: string, o: any = {}) => action({ kind: "select_text", element_index: i, text, ...(o.prefix !== undefined ? { prefix: o.prefix } : {}),
            ...(o.suffix !== undefined ? { suffix: o.suffix } : {}), ...(o.selectionType ? { selection_type: o.selectionType } : {}) }),
          setValue: (i: number, value: string) => action({ kind: "set_value", element_index: i, value }),
          typeText: (i: number | null, text: string) => action({ kind: "type_text", element_index: i, text }),
        }),
        capabilities: {
          list: async () => tabCaps.map((c) => ({ id: c, description: TAB_CAPS[c] ?? c })),
          get: async (c: string) => {
            if (!tabCaps.includes(c)) throw new Error(`Tab capability ${c} is not available.`);
            if (c === "cdp") return {
              documentation: async () => (await exec("get_documentation", { name: "cdp" })),
              call: (method: string, params?: Record<string, unknown>, o: any = {}) => exec("tab_cdp_call", { ...T, method, ...(params ? { params } : {}), ...(o.target ? { target: o.target } : {}), ...ms(o) }),
              events: (o: any = {}) => exec("tab_cdp_events", { ...T, ...(o.afterSequence !== undefined ? { after_sequence: o.afterSequence } : {}), ...(o.methods ? { methods: o.methods } : {}),
                ...(o.limit ? { limit: o.limit } : {}), ...(o.target ? { target: o.target } : {}), ...ms(o) }),
            };
            if (c === "webmcp") return {
              documentation: async () => "WebMCP tools exposed by the page.",
              listTools: async () => (await exec("webmcp_list_tools", T)).tools,
              invokeTool: async (tool: any, input: unknown, o: any = {}) => (await exec("webmcp_invoke_tool", { ...T, tool_name: tool.name, registration_id: tool.registrationId ?? tool.registration_id ?? "", input, ...ms(o) })).result,
            };
            if (c === "pageAssets") return { documentation: async () => "List the page's loaded resources.", list: () => exec("tab_page_assets_list", T) };
            return { documentation: async () => c };
          },
        },
        clipboard: build("TabClipboardAPI", s, {
          read: async () => (await exec("tab_clipboard_read", T)).items,
          readText: async () => (await exec("tab_clipboard_read_text", T)).text,
          write: (items: unknown[]) => exec("tab_clipboard_write", { ...T, items }).then(() => undefined),
          writeText: (text: string) => exec("tab_clipboard_write_text", { ...T, text }).then(() => undefined),
        }),
        content: build("ContentAPI", s, {
          export: async () => (await exec("tab_content_export", T)).path,
          exportGsuite: async (type: string) => (await exec("tab_content_export_gsuite", { ...T, export_type: type })).path,
          exportYouTubeTranscript: async () => (await exec("tab_content_export_youtube_transcript", T)).path,
        }),
        cua: build("CUAAPI", s, {
          click: (o: any) => exec("cua_click", { ...T, x: o.x, y: o.y, ...(o.button !== undefined ? { button: o.button } : {}), ...(o.keypress ? { keys: o.keypress } : {}) }).then(() => undefined),
          double_click: (o: any) => exec("cua_double_click", { ...T, x: o.x, y: o.y, ...(o.keypress ? { keys: o.keypress } : {}) }).then(() => undefined),
          downloadMedia: (o: any) => exec("cua_download_media", { ...T, x: o.x, y: o.y, ...ms(o) }).then(() => undefined),
          drag: (o: any) => exec("cua_drag", { ...T, path: o.path, ...(o.keys ? { keys: o.keys } : {}) }).then(() => undefined),
          keypress: (o: any) => exec("cua_keypress", { ...T, keys: o.keys, ...(o.duration !== undefined ? { duration: o.duration } : {}) }).then(() => undefined),
          move: (o: any) => exec("cua_move", { ...T, x: o.x, y: o.y, ...(o.keys ? { keys: o.keys } : {}) }).then(() => undefined),
          scroll: (o: any) => exec("cua_scroll", { ...T, x: o.x, y: o.y, scroll_x: o.scrollX, scroll_y: o.scrollY, ...(o.keypress ? { keys: o.keypress } : {}) }).then(() => undefined),
          type: (o: any) => exec("cua_type", { ...T, text: o.text }).then(() => undefined),
        }),
        dev: build("TabDevAPI", s, { logs: (o: any = {}) => exec("tab_dev_logs", { ...T, ...o }) }),
        dom_cua: build("DomCUAAPI", s, {
          click: (o: any) => exec("dom_cua_click", { ...T, node_id: o.node_id }).then(() => undefined),
          double_click: (o: any) => exec("dom_cua_double_click", { ...T, node_id: o.node_id }).then(() => undefined),
          downloadMedia: (o: any) => exec("dom_cua_download_media", { ...T, node_id: o.node_id, ...ms(o) }).then(() => undefined),
          get_visible_dom: () => exec("dom_cua_get_visible_dom", T),
          keypress: (o: any) => exec("dom_cua_keypress", { ...T, keys: o.keys }).then(() => undefined),
          scroll: (o: any) => exec("dom_cua_scroll", { ...T, scroll_x: o.x, scroll_y: o.y, ...(o.node_id ? { node_id: o.node_id } : {}) }).then(() => undefined),
          type: (o: any) => exec("dom_cua_type", { ...T, text: o.text }).then(() => undefined),
        }),
        playwright,
        back: () => exec("navigate_tab_back", T).then(() => undefined),
        close: () => exec("close_tab", T).then(() => { tabCache.delete(id); }),
        forward: () => exec("navigate_tab_forward", T).then(() => undefined),
        getJsDialog: async () => { const { dialog } = await exec("tab_get_js_dialog", T); return dialog ? dialogObj(dialog) : undefined; },
        goto: (url: string, o: { prepareAccessibility?: boolean } = {}) => exec("navigate_tab_url", { ...T, url, ...(o.prepareAccessibility ? { prepare_accessibility: true } : {}) }).then(() => undefined),
        markDeliverable: () => exec("mark_tab", { ...T, status: "deliverable" }).then(() => undefined),
        markHandoff: () => exec("mark_tab", { ...T, status: "handoff" }).then(() => undefined),
        reload: () => exec("navigate_tab_reload", T).then(() => undefined),
        requestManualHandoff: () => exec("tab_manual_handoff_request", T).then(() => undefined),
        requestUserTakeover: (reason?: string) => exec("tab_manual_handoff_request", { ...T, ...(reason ? { reason } : {}) }).then(() => undefined),
        screenshot: async (o: any = {}) => fromBase64((await exec("tab_screenshot", { ...T, ...(o.fullPage ? { fullPage: true } : {}),
          ...(o.clip ? { cropX: o.clip.x, cropY: o.clip.y, cropWidth: o.clip.width, cropHeight: o.clip.height } : {}) })).data),
        title: async () => (await exec("get_tab", T)).title,
        url: async () => (await exec("get_tab", T)).url,
      });
      const decorated = opts.decorateTab?.(tab, browser) ?? tab;
      tabCache.set(id, decorated);
      return decorated;
    }

    const browserCaps: string[] = info.capabilities?.browser ?? [];
    const browser: any = build("Browser", s, {
      browserId: bid,
      capabilities: {
        list: async () => browserCaps.map((c) => ({ id: c, description: BROWSER_CAPS[c] ?? c })),
        get: async (c: string) => {
          if (!browserCaps.includes(c)) throw new Error(`Browser capability ${c} is not available.`);
          if (c === "visibility") return { documentation: async () => "get(): Promise<boolean>; set(visible: boolean): Promise<void> — show or hide the browser window.",
            get: async () => (await exec("browser_visibility_get", B)).visible, set: (visible: boolean) => exec("browser_visibility_set", { ...B, visible }).then(() => undefined) };
          if (c === "viewport") return { documentation: async () => "set({ width, height }): Promise<void>; reset(): Promise<void> — CSS-pixel viewport size (240–4096 × 160–4096).",
            set: (o: { width: number; height: number }) => exec("browser_viewport_set", { ...B, width: o.width, height: o.height }).then(() => undefined),
            reset: () => exec("browser_viewport_reset", B).then(() => undefined) };
          if (c === "management") return { documentation: async () => "call(namespace, method, ...args) — Chrome-compatible windows/tabs/tabGroups/bookmarks calls.",
            call: async (namespace: string, method: string, ...args: unknown[]) => (await exec("browser_management_call", { ...B, namespace, method, args })).value,
            auditTrail: () => exec("browser_management_get_audit_trail", B) };
          return { documentation: async () => c };
        },
      },
      tabs: build("Tabs", s, {
        content: (o: any) => exec("tabs_content", { ...B, urls: o.urls, content_type: o.contentType, ...ms(o) }),
        get: async (tid: string) => { const r = await exec("get_tab", { ...B, tab_id: tid }); return makeTab(r.id); },
        list: async () => (await exec("list_tabs", B)).tabs,
        new: async () => makeTab((await exec("create_tab", B)).id),
        selected: async () => { const r = await exec("selected_tab", B); return r.id ? makeTab(r.id) : undefined; },
      }),
      user: build("BrowserUser", s, {
        claimTab: async (t: string | { id: string }) => makeTab((await exec("browser_user_claim_tab", { ...B, tab_id: typeof t === "string" ? t : t.id })).id),
        getTabContext: (t?: string | { id: string }) => exec("browser_user_get_tab_context", { ...B, ...(t ? { tab_id: typeof t === "string" ? t : t.id } : {}) }),
        openTabs: async () => (await exec("browser_user_open_tabs", B)).tabs,
      }),
      documentation: () => exec("get_browser_documentation", B),
      history: async (o: any = {}) => (await exec("browser_user_history", { ...B, ...(o.queries ? { queries: o.queries } : {}), ...(o.limit ? { limit: o.limit } : {}),
        ...(o.from ? { from: new Date(o.from).toISOString() } : {}), ...(o.to ? { to: new Date(o.to).toISOString() } : {}) })).items,
      nameSession: (name: string) => exec("name_session", { ...B, name }).then(() => undefined),
    });
    browserCache.set(bid, browser);
    return browser;
  }

  const agent = build("Agent", undefined, {
    browsers: build("Browsers", undefined, {
      get: async (id: string) => makeBrowser(await exec("get_browser", { id })),
      getDefault: async () => makeBrowser(await exec("get_default_browser")),
      getForUrl: async (url: string) => makeBrowser(await exec("get_browser_for_url", { url })),
      list: () => exec("list_browsers"),
    }),
    documentation: build("Documentation", undefined, { get: (name: string) => exec("get_documentation", { name }) }),
  });
  return agent;
}

function finders(mk: (sel: string) => any) {
  return {
    getByLabel: (text: string | RegExp, o: { exact?: boolean } = {}) => mk(textSel("label", text, o.exact)),
    getByPlaceholder: (text: string | RegExp, o: { exact?: boolean } = {}) => mk(`internal:attr=[placeholder=${attrVal(text, o.exact)}]`),
    getByRole: (role: string, o: { exact?: boolean; name?: string | RegExp } = {}) => mk(`internal:role=${role}${o.name !== undefined ? `[name=${attrVal(o.name, o.exact)}]` : ""}`),
    getByTestId: (id: string) => mk(`internal:testid=[data-testid=${attrVal(id, true)}]`),
    getByText: (text: string | RegExp, o: { exact?: boolean } = {}) => mk(textSel("text", text, o.exact)),
  };
}

const BROWSER_CAPS: Record<string, string> = {
  visibility: "Show or hide the browser window.",
  viewport: "Set or reset the viewport size.",
  management: "Chrome-style windows, tabs, tab groups and bookmarks calls.",
};
const TAB_CAPS: Record<string, string> = {
  cdp: "Send raw Chrome DevTools Protocol commands to this tab.",
  webmcp: "Call tools the page registers through WebMCP.",
  pageAssets: "List resources the page loaded.",
};
