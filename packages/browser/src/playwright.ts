// Playwright surface over raw CDP: Playwright's InjectedScript (from
// playwright-core, Apache-2.0) runs in an isolated world per frame; actionability waits and retries are ours.
import { readFileSync, mkdirSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { TabController, TabError } from "./tab.js";

let injectedSource: string | undefined;
/** The InjectedScript bundle string embedded in playwright-core's server bundle. */
export function injected(): string {
  if (injectedSource) return injectedSource;
  const req = createRequire(import.meta.url);
  const pkg = dirname(req.resolve("playwright-core/package.json"));
  const bundle = readFileSync(join(pkg, "lib", "coreBundle.js"), "utf8");
  const marker = bundle.indexOf("source5 = '\\nvar __commonJS");
  const start = marker >= 0 ? marker : bundle.search(/source\d+ = '\\nvar __commonJS = obj =>[^\n]*InjectedScript/);
  if (start < 0) throw new Error("Playwright InjectedScript source not found in playwright-core");
  const end = bundle.indexOf("\n", start);
  const literal = bundle.slice(bundle.indexOf("'", start), end).replace(/;\s*$/, "");
  injectedSource = Function(`"use strict"; return ${literal};`)() as string;
  return injectedSource;
}

const WORLD = "__tcu_playwright__";
const FRAME_HOP = " >> internal:control=enter-frame >> ";

interface Frame { frameId: string; sessionId?: string; seq: number }

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export class Playwright {
  private contexts = new Map<string, { ctx: number; loader: string }>(); // `${session}|${frameId}` → isolated world
  private frameSeqs = new Map<string, number>();
  private nextSeq = 1;

  constructor(private readonly tab: TabController) {}

  private cdp(m: string, p: Record<string, unknown> = {}, s?: string) { return this.tab.cdp(m, p, s); }

  private async mainFrame(): Promise<Frame> {
    const { frameTree } = await this.cdp("Page.getFrameTree");
    return { frameId: frameTree.frame.id, seq: 0 };
  }

  /** Isolated world with the InjectedScript installed, for one frame. */
  private async world(frame: Frame): Promise<number> {
    const key = `${frame.sessionId ?? ""}|${frame.frameId}`;
    const { frameTree } = await this.cdp("Page.getFrameTree", {}, frame.sessionId);
    const loader = findFrame(frameTree, frame.frameId)?.loaderId ?? "";
    const cached = this.contexts.get(key);
    if (cached && cached.loader === loader) {
      const ok = await this.cdp("Runtime.evaluate", { expression: "!!globalThis.__tcuInjected", contextId: cached.ctx, returnByValue: true }, frame.sessionId).catch(() => null);
      if (ok?.result?.value) return cached.ctx;
    }
    const { executionContextId } = await this.cdp("Page.createIsolatedWorld", { frameId: frame.frameId, worldName: WORLD, grantUniveralAccess: true }, frame.sessionId);
    const opts = { isUnderTest: false, sdkLanguage: "javascript", frameSeq: frame.seq, testIdAttributeName: "data-testid", stableRafCount: 1,
      browserName: "chromium", shouldPrependErrorPrefix: false, isUtilityWorld: true, customEngines: [] };
    const r = await this.cdp("Runtime.evaluate", { contextId: executionContextId, returnByValue: true,
      expression: `(() => { if (!globalThis.__tcuInjected) { const module = {}; ${injected()}\n globalThis.__tcuInjected = new (module.exports.InjectedScript())(globalThis, ${JSON.stringify(opts)}); } return true; })()` }, frame.sessionId);
    if (r.exceptionDetails) throw new TabError(`Could not install locator engine: ${r.exceptionDetails.exception?.description ?? r.exceptionDetails.text}`);
    this.contexts.set(key, { ctx: executionContextId, loader });
    return executionContextId;
  }

  private async eval<T = any>(frame: Frame, fn: string, args: unknown[] = []): Promise<T> {
    const ctx = await this.world(frame);
    const r = await this.cdp("Runtime.callFunctionOn", { functionDeclaration: fn, executionContextId: ctx, arguments: args.map((value) => ({ value })),
      returnByValue: true, awaitPromise: true }, frame.sessionId);
    if (r.exceptionDetails) throw new TabError(cleanError(r.exceptionDetails));
    return r.result.value as T;
  }

  /** Walk ` >> internal:control=enter-frame >> ` hops; returns the innermost frame and the remaining selector. */
  private async resolveFrames(selector: string): Promise<{ frame: Frame; selector: string }> {
    let frame = await this.mainFrame();
    const ref = /^aria-ref=f(\d+)e\d+$/.exec(selector);
    if (ref) {
      const seq = Number(ref[1]);
      for (const [key, s] of this.frameSeqs) if (s === seq) { const [sessionId, frameId] = key.split("|"); return { frame: { frameId: frameId!, sessionId: sessionId || undefined, seq }, selector }; }
    }
    const parts = selector.split(FRAME_HOP);
    for (const hop of parts.slice(0, -1)) {
      const objectId = await this.queryOneObject(frame, hop);
      frame = await this.childFrame(frame, objectId);
    }
    return { frame, selector: parts.at(-1)! };
  }

  private async childFrame(parent: Frame, iframeObjectId: string): Promise<Frame> {
    const { node } = await this.cdp("DOM.describeNode", { objectId: iframeObjectId }, parent.sessionId);
    if (!node.frameId) throw new TabError("Selector does not resolve to an iframe element");
    const sessionId = this.tab.sessionForTarget(node.frameId) ?? parent.sessionId;
    const key = `${sessionId ?? ""}|${node.frameId}`;
    if (!this.frameSeqs.has(key)) this.frameSeqs.set(key, this.nextSeq++);
    return { frameId: node.frameId, sessionId, seq: this.frameSeqs.get(key)! };
  }

  private async queryOneObject(frame: Frame, selector: string): Promise<string> {
    const ctx = await this.world(frame);
    const r = await this.cdp("Runtime.evaluate", { contextId: ctx, expression: `(() => { const i = globalThis.__tcuInjected;
      return i.querySelector(i.parseSelector(${JSON.stringify(selector)}), document, true); })()` }, frame.sessionId);
    if (r.exceptionDetails) throw new TabError(cleanError(r.exceptionDetails));
    if (!r.result.objectId) throw new TabError(`No element matches selector ${selector}`);
    return r.result.objectId;
  }

  // ---- queries -------------------------------------------------------------------------------------------------

  private async matches(frame: Frame, selector: string): Promise<{ count: number; visible: number; info: any[] }> {
    return this.eval(frame, `function(sel){ const i = globalThis.__tcuInjected; const els = i.querySelectorAll(i.parseSelector(sel), document);
      const vis = els.filter((e) => i.utils.isElementVisible(e));
      return { count: els.length, visible: vis.length, info: els.slice(0, 5).map((e) => ({ tag: e.tagName.toLowerCase(), role: i.utils.getAriaRole(e) || null,
        type: e.getAttribute("type"), ariaLabel: e.getAttribute("aria-label"), text: (e.innerText || e.textContent || "").trim().replace(/\\s+/g, " ").slice(0, 120),
        visible: i.utils.isElementVisible(e), disabled: !!e.disabled })) }; }`, [selector]);
  }

  private diagnostics(kind: string, m: { count: number; visible: number; info: any[] }) {
    return `Locator diagnostics: ${JSON.stringify({ kind, matchCount: m.count, visibleCount: m.visible, matches: m.info })}`;
  }

  /** Wait until exactly one element matches (strict), then return its object id and frame. */
  private async one(selector: string, timeoutMs: number, opts: { visible?: boolean } = {}): Promise<{ frame: Frame; objectId: string }> {
    const deadline = Date.now() + timeoutMs;
    let last: { count: number; visible: number; info: any[] } | undefined;
    let frame: Frame | undefined;
    let inner = selector;
    for (;;) {
      try {
        ({ frame, selector: inner } = await this.resolveFrames(selector));
        last = await this.matches(frame, inner);
        if (last.count > 1) throw new TabError(`strict mode violation: ${selector} resolved to ${last.count} elements\n\n${this.diagnostics("multiple_matches", last)}`);
        if (last.count === 1 && (!opts.visible || last.visible === 1)) return { frame, objectId: await this.queryOneObject(frame, inner) };
      } catch (e) {
        if (e instanceof TabError && /strict mode violation|not an iframe/.test(e.message)) throw e;
      }
      if (Date.now() > deadline) {
        const kind = !last || last.count === 0 ? "no_matches" : "no_visible_match";
        throw new TabError(`Timeout ${timeoutMs}ms exceeded waiting for ${selector}\n\n${this.diagnostics(kind, last ?? { count: 0, visible: 0, info: [] })}`);
      }
      await sleep(100);
    }
  }

  private async callOn<T = any>(frame: Frame, objectId: string, fn: string, args: unknown[] = []): Promise<T> {
    const r = await this.cdp("Runtime.callFunctionOn", { objectId, functionDeclaration: fn, arguments: args.map((value) => ({ value })), returnByValue: true, awaitPromise: true }, frame.sessionId);
    if (r.exceptionDetails) throw new TabError(cleanError(r.exceptionDetails));
    return r.result.value as T;
  }

  /** Actionability: visible, stable, enabled, receives events; returns the click point. */
  private async actionable(selector: string, timeoutMs: number, force: boolean, needEnabled = true): Promise<{ frame: Frame; objectId: string; x: number; y: number }> {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      const { frame, objectId } = await this.one(selector, Math.max(0, deadline - Date.now()), { visible: !force });
      await this.callOn(frame, objectId, `function(){ this.scrollIntoView({block: "center", inline: "center", behavior: "instant"}); }`).catch(() => {});
      const state = await this.callOn<{ ok: boolean; reason?: string; x?: number; y?: number }>(frame, objectId, `async function(force, needEnabled){
        const i = globalThis.__tcuInjected; const r1 = this.getBoundingClientRect(); await new Promise((r) => requestAnimationFrame(() => r()));
        const r2 = this.getBoundingClientRect();
        if (!force) { if (r1.x !== r2.x || r1.y !== r2.y || r1.width !== r2.width || r1.height !== r2.height) return { ok: false, reason: "not stable" };
          if (needEnabled) { const s = i.elementState(this, "enabled"); if (!s.matches) return { ok: false, reason: "not enabled" }; } }
        let x = r2.left + r2.width / 2, y = r2.top + r2.height / 2;
        for (let w = window; w.frameElement; w = w.parent) { const fr = w.frameElement.getBoundingClientRect(); x += fr.left + w.frameElement.clientLeft; y += fr.top + w.frameElement.clientTop; }
        if (!force) { const hit = i.expectHitTarget({ x: r2.left + r2.width / 2, y: r2.top + r2.height / 2 }, this); if (hit !== "done") return { ok: false, reason: "intercepted:" + hit.hitTargetDescription }; }
        return { ok: true, x, y }; }`, [force, needEnabled]);
      if (state.ok) {
        this.tab.ctx.moveMouse?.(state.x!, state.y!);
        return { frame, objectId, x: state.x!, y: state.y! };
      }
      if (Date.now() > deadline) {
        const m = await this.matches(frame, (await this.resolveFrames(selector)).selector);
        const kind = state.reason?.startsWith("intercepted") ? "intercepted" : "action_failed";
        throw new TabError(`Timeout ${timeoutMs}ms exceeded: element is ${state.reason?.replace(/^intercepted:/, "covered by ")}\n\n${this.diagnostics(kind, m)}`);
      }
      await sleep(100);
    }
  }

  private async mouseClick(x: number, y: number, o: { button?: string; clickCount?: number; modifiers?: string[] }) {
    const mods = (o.modifiers ?? []).reduce((m, k) => m | ({ Alt: 1, Control: 2, Meta: 4, Shift: 8, ControlOrMeta: process.platform === "darwin" ? 4 : 2 } as Record<string, number>)[k]!, 0);
    const button = o.button ?? "left";
    await this.cdp("Input.dispatchMouseEvent", { type: "mouseMoved", x, y, modifiers: mods });
    for (let i = 1; i <= (o.clickCount ?? 1); i++) {
      await this.cdp("Input.dispatchMouseEvent", { type: "mousePressed", x, y, button, buttons: 1, clickCount: i, modifiers: mods });
      await this.cdp("Input.dispatchMouseEvent", { type: "mouseReleased", x, y, button, buttons: 0, clickCount: i, modifiers: mods });
    }
  }

  async waitForUrl(url: string, waitUntil: string | undefined, timeoutMs: number) {
    const re = globToRegex(url);
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      const h = await this.cdp("Page.getNavigationHistory");
      const cur = h.entries[h.currentIndex]?.url ?? "";
      if (cur === url || re.test(cur)) {
        if (waitUntil && waitUntil !== "commit") await this.tab.waitForLoadState(waitUntil as any, Math.max(1, deadline - Date.now()));
        return { url: cur };
      }
      if (Date.now() > deadline) throw new TabError(`Timeout ${timeoutMs}ms exceeded while waiting for URL ${url} (current: ${cur})`);
      await sleep(100);
    }
  }

  // ---- command dispatch ----------------------------------------------------------------------------------------

  async command(type: string, p: any): Promise<unknown> {
    const timeout = p.timeout_ms ?? 30_000;
    switch (type) {
      case "playwright_dom_snapshot": return { dom_snapshot: await this.domSnapshot() };
      case "playwright_evaluate": return { value: await this.evaluate(p) };
      case "playwright_locator_count": {
        const { frame, selector } = await this.resolveFrames(p.selector);
        return { count: (await this.matches(frame, selector)).count };
      }
      case "playwright_locator_is_visible": case "playwright_locator_is_enabled": {
        const { frame, selector } = await this.resolveFrames(p.selector);
        const v = await this.eval<boolean>(frame, `function(sel, state){ const i = globalThis.__tcuInjected; const e = i.querySelector(i.parseSelector(sel), document, false);
          return !!e && i.elementState(e, state).matches; }`, [selector, type.endsWith("visible") ? "visible" : "enabled"]);
        return { value: v };
      }
      case "playwright_locator_all_text_contents": {
        const { frame, selector } = await this.resolveFrames(p.selector);
        return { values: await this.eval(frame, `function(sel){ const i = globalThis.__tcuInjected; return i.querySelectorAll(i.parseSelector(sel), document).map((e) => e.textContent || ""); }`, [selector]) };
      }
      case "playwright_locator_text_content": case "playwright_locator_inner_text": case "playwright_locator_get_attribute": {
        const { frame, objectId } = await this.one(p.selector, timeout);
        const fn = type.endsWith("text_content") ? "function(){ return this.textContent; }"
          : type.endsWith("inner_text") ? "function(){ return this.innerText; }" : "function(n){ return this.getAttribute(n); }";
        return { value: await this.callOn(frame, objectId, fn, [p.name]) };
      }
      case "playwright_locator_read_all": {
        const { frame, selector } = await this.resolveFrames(p.selector);
        return { values: await this.eval(frame, `function(sel, rel){ const i = globalThis.__tcuInjected;
          return i.querySelectorAll(i.parseSelector(sel), document).map((e) => { const t = rel ? i.querySelector(i.parseSelector(rel), e, false) : e;
            return t ? { text: (t.innerText ?? t.textContent ?? "").trim(), value: "value" in t ? String(t.value) : null, href: t.href ?? null } : null; }); }`, [selector, p.relative_selector ?? null]) };
      }
      case "playwright_locator_wait_for": {
        const deadline = Date.now() + timeout;
        for (;;) {
          const { frame, selector } = await this.resolveFrames(p.selector).catch(() => ({ frame: undefined as any, selector: "" }));
          const m = frame ? await this.matches(frame, selector).catch(() => ({ count: 0, visible: 0, info: [] })) : { count: 0, visible: 0, info: [] };
          const ok = p.state === "attached" ? m.count > 0 : p.state === "detached" ? m.count === 0 : p.state === "visible" ? m.visible > 0 : m.visible === 0;
          if (ok) return {};
          if (Date.now() > deadline) throw new TabError(`Timeout ${timeout}ms exceeded while waiting for ${p.selector} to be ${p.state}`);
          await sleep(100);
        }
      }
      case "playwright_locator_click": case "playwright_locator_dblclick": {
        const { x, y } = await this.actionable(p.selector, timeout, Boolean(p.force));
        await this.mouseClick(x, y, { button: p.button, clickCount: type.endsWith("dblclick") ? 2 : 1, modifiers: p.modifiers });
        return {};
      }
      case "playwright_locator_fill": {
        const { frame, objectId } = await this.actionable(p.selector, timeout, false);
        const value = p.replace === false ? undefined : p.value;
        if (value === undefined) {
          await this.callOn(frame, objectId, "function(){ this.focus(); }");
          await this.cdp("Input.insertText", { text: p.value });
          return {};
        }
        const r = await this.callOn<string>(frame, objectId, "function(v){ return globalThis.__tcuInjected.fill(this, v); }", [value]);
        if (r === "needsinput") {
          if (value) await this.cdp("Input.insertText", { text: value });
          else await this.cdp("Input.dispatchKeyEvent", { type: "keyDown", key: "Delete", code: "Delete", windowsVirtualKeyCode: 46 }).then(() =>
            this.cdp("Input.dispatchKeyEvent", { type: "keyUp", key: "Delete", code: "Delete", windowsVirtualKeyCode: 46 }));
        } else if (r !== "done") throw new TabError(r);
        return {};
      }
      case "playwright_locator_press": case "playwright_locator_press_sequentially": {
        const { frame, objectId } = await this.one(p.selector, timeout);
        await this.callOn(frame, objectId, "function(){ this.focus(); }");
        const keys = type.endsWith("sequentially") ? [...p.value] : [p.value];
        for (const k of keys) await this.tab.action({ kind: "press_key", element_index: null, key: playwrightKeyToChord(k) }, undefined);
        return {};
      }
      case "playwright_locator_set_checked": {
        for (let attempt = 0; attempt < 2; attempt++) {
          const { frame, objectId, x, y } = await this.actionable(p.selector, timeout, Boolean(p.force));
          const checked = await this.callOn<boolean>(frame, objectId, `function(){ const s = globalThis.__tcuInjected.elementState(this, "checked"); return s.matches; }`);
          if (checked === p.checked) return {};
          await this.mouseClick(x, y, {});
        }
        const { frame, objectId } = await this.one(p.selector, timeout);
        const now = await this.callOn<boolean>(frame, objectId, `function(){ return globalThis.__tcuInjected.elementState(this, "checked").matches; }`);
        if (now !== p.checked) throw new TabError("Clicking the checkbox did not change its state");
        return {};
      }
      case "playwright_locator_select_option": {
        const { frame, objectId } = await this.actionable(p.selector, timeout, false);
        const values = (Array.isArray(p.values ?? p.value) ? (p.values ?? p.value) : [p.values ?? p.value]).map((v: any) => (typeof v === "string" ? { valueOrLabel: v } : v));
        const r = await this.callOn(frame, objectId, "function(o){ return globalThis.__tcuInjected.selectOptions(this, o); }", [values]);
        if (typeof r === "string" && r.startsWith("error:")) throw new TabError(r.slice(6));
        return {};
      }
      case "playwright_locator_download_media": return this.downloadMedia(p, timeout);
      case "playwright_element_info": return this.elementInfo(p.x, p.y, Boolean(p.include_non_interactable));
      case "playwright_element_screenshot": {
        const infos = (await this.elementInfo(p.x, p.y, Boolean(p.include_non_interactable))) as any[];
        const boxes = infos.map((i) => i.boundingBox).filter(Boolean);
        const id = "__tcu_marks__";
        await this.cdp("Runtime.evaluate", { expression: `(() => { const d = document.createElement("div"); d.id = ${JSON.stringify(id)};
          d.style.cssText = "position:fixed;inset:0;pointer-events:none;z-index:2147483647";
          for (const b of ${JSON.stringify(boxes)}) { const e = document.createElement("div"); e.style.cssText = "position:fixed;border:2px solid #e11;left:" + b.x + "px;top:" + b.y + "px;width:" + b.width + "px;height:" + b.height + "px"; d.appendChild(e); }
          const c = document.createElement("div"); c.style.cssText = "position:fixed;width:10px;height:10px;border-radius:5px;background:#e11;left:${p.x - 5}px;top:${p.y - 5}px"; d.appendChild(c);
          document.documentElement.appendChild(d); })()` });
        try { return { data: await this.tab.screenshot({}) }; }
        finally { await this.cdp("Runtime.evaluate", { expression: `document.getElementById(${JSON.stringify(id)})?.remove()` }); }
      }
    }
    throw new Error(`Unknown browser command: ${type}`);
  }

  async domSnapshot(): Promise<string> {
    const main = await this.mainFrame();
    return this.snapshotFrame(main, 0, Date.now() + 1000);
  }

  private async snapshotFrame(frame: Frame, depth: number, deadline: number): Promise<string> {
    const text = await this.eval<string>(frame, `function(){ return globalThis.__tcuInjected.ariaSnapshot(document.body || document.documentElement, { mode: "ai" }); }`);
    const lines = text.split("\n");
    const out: string[] = [];
    for (const line of lines) {
      const m = /^(\s*)- iframe(.*)\[ref=([\w]+)\](.*)$/.exec(line);
      if (!m || depth > 3) { out.push(line); continue; }
      const objectId = await this.queryOneObject(frame, `aria-ref=${m[3]}`).catch(() => undefined);
      const attrs = objectId ? await this.callOn<{ id: string | null; name: string | null }>(frame, objectId, "function(){ return { id: this.getAttribute('id'), name: this.getAttribute('name') }; }") : { id: null, name: null };
      out.push(`${m[1]}- iframe${m[2]}${attrs.id ? `[id="${attrs.id}"] ` : ""}${attrs.name ? `[name="${attrs.name}"] ` : ""}[ref=${m[3]}]${m[4]}${m[4]?.endsWith(":") ? "" : ":"}`);
      const left = deadline - Date.now();
      if (!objectId || left <= 0) continue;
      try {
        const child = await this.childFrame(frame, objectId);
        const inner = await Promise.race([this.snapshotFrame(child, depth + 1, deadline), sleep(Math.min(500, left)).then(() => undefined)]);
        if (inner) out.push(...inner.split("\n").map((l) => `${m[1]}  ${l}`));
      } catch { /* frame not reachable */ }
    }
    return out.join("\n");
  }

  private async evaluate(p: { script: string; selector?: string; selector_mode?: "all"; timeout_ms?: number }): Promise<unknown> {
    if (!p.selector) {
      const main = await this.mainFrame();
      return this.eval(main, `async function(){ return await (${p.script})(undefined); }`);
    }
    const { frame, selector } = await this.resolveFrames(p.selector);
    if (p.selector_mode === "all")
      return this.eval(frame, `async function(sel){ const i = globalThis.__tcuInjected; const els = i.querySelectorAll(i.parseSelector(sel), document); return await (${p.script})(els); }`, [selector]);
    const { objectId } = await this.one(p.selector, p.timeout_ms ?? 30_000);
    return this.callOn(frame, objectId, `async function(){ return await (${p.script})(this); }`);
  }

  private async elementInfo(x: number, y: number, all: boolean): Promise<unknown[]> {
    const main = await this.mainFrame();
    return this.eval(main, `function(x, y, all){ const i = globalThis.__tcuInjected; const out = [];
      const interactive = (e) => e.matches("a[href],button,input,select,textarea,summary,label,[role],[onclick],[tabindex],[contenteditable]");
      for (const e of document.elementsFromPoint(x, y)) { if (!all && !interactive(e)) continue; const r = e.getBoundingClientRect();
        let primary = null; try { primary = i.generateSelectorSimple(e); } catch (err) {}
        const role = i.utils.getAriaRole(e) || null; const name = role ? i.utils.getElementAccessibleNameText ? null : null : null;
        out.push({ tagName: e.tagName.toLowerCase(), role, ariaName: e.getAttribute("aria-label") || (e.innerText || "").trim().slice(0, 80) || null,
          boundingBox: { x: r.x, y: r.y, width: r.width, height: r.height }, nodeId: null, testId: e.getAttribute("data-testid"),
          visibleText: ("value" in e && typeof e.value === "string" && e.type !== "password" ? e.value : (e.innerText || "").trim().slice(0, 200)) || null,
          preview: i.previewNode(e), selector: { primary, candidates: primary ? [primary] : [] } }); void name; }
      return out; }`, [x, y, all]);
  }

  private async downloadMedia(p: any, timeout: number): Promise<{ path: string }> {
    let src: string;
    if (typeof p.selector === "string" && p.selector.startsWith("internal:media-url=")) src = p.selector.slice("internal:media-url=".length);
    else {
      const { frame, objectId } = await this.one(p.selector, timeout);
      src = await this.callOn<string>(frame, objectId, `function(){ const e = this.matches("video,audio,img,source,a[href]") ? this : this.querySelector("video,audio,img,source,a[href]");
        return e ? (e.currentSrc || e.src || e.href || "") : ""; }`);
    }
    if (!src) throw new TabError("The element has no media or link URL to download.");
    const r = await this.cdp("Runtime.evaluate", { awaitPromise: true, returnByValue: true,
      expression: `fetch(${JSON.stringify(src)}, {credentials: "include"}).then(async (r) => { if (!r.ok) throw new Error("HTTP " + r.status); const b = new Uint8Array(await r.arrayBuffer());
        let s = ""; for (let i = 0; i < b.length; i += 32768) s += String.fromCharCode(...b.subarray(i, i + 32768)); return { type: r.headers.get("content-type") || "", data: btoa(s) }; })` });
    if (r.exceptionDetails) throw new TabError(`Download failed: ${cleanError(r.exceptionDetails)}`);
    const dir = join(homedir(), ".tcu", "browser", "downloads");
    mkdirSync(dir, { recursive: true });
    let name = "download";
    try { name = decodeURIComponent(new URL(src).pathname.split("/").pop() || "download"); } catch { /* data: or blob: */ }
    const path = join(dir, `${Date.now()}-${name.replace(/[^\w.-]/g, "_")}`);
    writeFileSync(path, Buffer.from(r.result.value.data, "base64"));
    return { path };
  }
}

function findFrame(ft: any, id: string): any {
  if (ft.frame.id === id) return ft.frame;
  for (const c of ft.childFrames ?? []) { const f = findFrame(c, id); if (f) return f; }
  return undefined;
}

function cleanError(d: any): string {
  return (d.exception?.description ?? d.text ?? "Error").split("\n    at ")[0].replace(/^Error: /, "");
}

function globToRegex(g: string): RegExp {
  if (g.startsWith("/") && g.lastIndexOf("/") > 0) { try { return new RegExp(g.slice(1, g.lastIndexOf("/")), g.slice(g.lastIndexOf("/") + 1)); } catch { /* glob */ } }
  let re = "";
  for (let i = 0; i < g.length; i++) {
    const c = g[i]!;
    if (c === "*") { if (g[i + 1] === "*") { re += ".*"; i++; } else re += "[^/]*"; }
    else if (c === "?") re += ".";
    else re += c.replace(/[.+^${}()|[\]\\]/g, "\\$&");
  }
  return new RegExp(`^${re}$`);
}

/** Playwright key names ("Control+A", "Enter", "a") → our chord grammar. */
function playwrightKeyToChord(k: string): string {
  if (k.length === 1) return k;
  return k.split("+").map((part) => ({ Control: "ctrl", Meta: "super", Alt: "alt", Shift: "shift", ControlOrMeta: process.platform === "darwin" ? "super" : "ctrl",
    Enter: "Return", Backspace: "BackSpace", ArrowLeft: "Left", ArrowRight: "Right", ArrowUp: "Up", ArrowDown: "Down", PageUp: "Page_Up", PageDown: "Page_Down",
    Space: "space", " ": "space" } as Record<string, string>)[part] ?? part).join("+");
}
