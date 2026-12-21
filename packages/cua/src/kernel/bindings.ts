import type { DisplayPreview } from "../driver.js";
import type { InkRequest } from "../host/live/ink.js";
// Native `App` bindings and the argument validation shared with browser tabs.
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import type { Emitter } from "./emitter.js";
import { linuxStateText } from "./linux/render.js";

// ---- validation (exact model-visible strings) ----

export const E = {
  index: "Element index must be a non-negative integer.",
  duration: "durationMs must be an integer from 0 to 30000 milliseconds.",
  macPixels: "macOS scroll accepts pages, not pixels.",
  pages: "pages must be greater than 0",
  macTypeIndex: "Typing into a specific element is only supported on Linux.",
  macGetApp: "macOS getApp requires an app name, path, or bundle ID.",
  point: "Coordinates must be an [x, y] pair of finite numbers.",
} as const;

export type Vec2 = [number, number];
export type Desktop = { target: "mac" | "linux" | "windows" } & Record<string, (input?: Record<string, unknown>) => Promise<any>>;

export function elementIndex(i: unknown): number {
  if (typeof i !== "number" || !Number.isSafeInteger(i) || i < 0) throw new Error(E.index);
  return i;
}
export function durationSeconds(ms: unknown): number | undefined {
  if (ms === undefined) return undefined;
  if (typeof ms !== "number" || !Number.isInteger(ms) || ms < 0 || ms > 30_000) throw new Error(E.duration);
  return ms / 1000;
}
const DIRS: Record<string, string> = { up: "up", u: "up", down: "down", d: "down", left: "left", l: "left", right: "right", r: "right" };
export function direction(d: unknown): "up" | "down" | "left" | "right" {
  const v = DIRS[String(d)];
  if (!v) throw new Error(`Invalid scroll direction: ${String(d)}`);
  return v as "up";
}
const BUTTONS: Record<string, string> = { left: "left", l: "left", right: "right", r: "right", middle: "middle", m: "middle" };
export function mouseButton(b: unknown): "left" | "right" | "middle" {
  if (b === undefined) return "left";
  const v = BUTTONS[String(b)];
  if (!v) throw new Error(`Invalid mouse button: ${String(b)}`);
  return v as "left";
}
export function point(p: unknown): Vec2 {
  if (!Array.isArray(p) || p.length !== 2 || !p.every((n) => typeof n === "number" && Number.isFinite(n))) throw new Error(E.point);
  return [p[0], p[1]];
}
/** `number | Vec2` → `{element_index}` or `{x, y}`. */
function at(target: unknown, indexKey = "element_index"): Record<string, unknown> {
  if (Array.isArray(target)) {
    const [x, y] = point(target);
    return { x, y };
  }
  return { [indexKey]: elementIndex(target) };
}
function strip<T extends Record<string, unknown>>(o: T): T {
  for (const k of Object.keys(o)) if (o[k] === undefined) delete o[k];
  return o;
}

/** `data:` or `file:` URL → bytes in this realm. */
export async function urlBytes(url: string): Promise<Uint8Array> {
  if (url.startsWith("data:")) return new Uint8Array(Buffer.from(url.slice(url.indexOf(",") + 1), "base64"));
  return new Uint8Array(await readFile(url.startsWith("file:") ? fileURLToPath(url) : url));
}

export interface BindingContext {
  emitter: Emitter;
  /** Bundle ids that already had a state shown in this kernel (app-specific instructions go out once). */
  seenBundles: Set<string>;
}

interface MacState { app: string; bundleIdentifier?: string; text: string; screenshot: { url: string } | null; appSpecificInstructions?: string }

/** Prefix app-specific instructions on the first state for a bundle id. */
export function macStateText(r: MacState, seen: Set<string>): string {
  const bid = r.bundleIdentifier ?? r.app;
  const first = !seen.has(bid);
  seen.add(bid);
  if (first && r.appSpecificInstructions && bid !== "com.apple.iWork.Numbers") {
    return `<app_specific_instructions>\n${r.appSpecificInstructions}\n</app_specific_instructions>\n${r.text}`;
  }
  return r.text;
}

export async function getMacApp(desktop: Desktop, target: unknown, c: BindingContext) {
  if (typeof target !== "string") throw new Error(E.macGetApp);
  const r: MacState = await desktop.get_app_state({ app: target, disableDiff: true });
  await c.emitter.emit({ state: macStateText(r, c.seenBundles) });
  return bindMacApp(desktop, r.app, c);
}

export function bindMacApp(desktop: Desktop, app: string, c: BindingContext) {
  const state = (disableDiff: boolean): Promise<MacState> => desktop.get_app_state({ app, disableDiff });
  const shot = async (r: MacState) => (r.screenshot ? urlBytes(r.screenshot.url) : undefined);
  return {
    async getAXState(o: { emit?: boolean; disableDiffing?: boolean } = {}) {
      const text = macStateText(await state(o.disableDiffing === true), c.seenBundles);
      await c.emitter.emit({ state: text, emit: o.emit });
      return text;
    },
    async getScreenshot(o: { emit?: boolean } = {}) {
      const bytes = await shot(await state(false));
      if (!bytes) throw new Error(`Screenshot unavailable for ${app}.`);
      await c.emitter.emit({ image: bytes, emit: o.emit });
      return bytes;
    },
    async getAXStateAndScreenshot(o: { emit?: boolean; disableDiffing?: boolean } = {}) {
      const r = await state(o.disableDiffing === true);
      const text = macStateText(r, c.seenBundles);
      const screenshot = await shot(r);
      await c.emitter.emit({ state: text, image: screenshot, emit: o.emit });
      return screenshot ? { state: text, screenshot } : { state: text };
    },
    ...(typeof desktop.preview_displays === "function" ? {
      async previewDisplays(o: { emit?: boolean } = {}) {
        const previews: DisplayPreview[] = await desktop.preview_displays({ app });
        const results = [];
        for (const { display, jpeg } of previews) {
          const screenshot = Buffer.from(jpeg, "base64");
          await c.emitter.emit({ state: JSON.stringify(display), image: screenshot, emit: o.emit });
          results.push({ display, screenshot });
        }
        return results;
      },
    } : {}),
    ...(typeof desktop.annotate_window === "function" ? {
      async annotate(marks: InkRequest["marks"], options: { durationMs?: number } = {}) {
        return desktop.annotate_window(strip({ app, marks, durationMs: options.durationMs }));
      },
    } : {}),
    ...(typeof desktop.steer_live === "function" ? {
      async steerLive(goal: string, expectedRevision: number) {
        return desktop.steer_live({ app, goal, expectedRevision });
      },
    } : {}),
    ...(typeof desktop.run_live === "function" ? {
      async runLive(plan: { goal: string; choices: string[] }[] |
        { goal: string; allowedLabels: string[]; until: string; undoLabel?: string; taskId?: string; effects?: { after: string; appears: string }[]; maxActions?: number }, o: { images?: boolean; timeoutMs?: number; emit?: boolean } = {}) {
        const task = Array.isArray(plan) ? { steps: plan } : {
          goal: plan.goal, allowedLabels: plan.allowedLabels, until: plan.until, undoLabel: plan.undoLabel, effects: plan.effects, taskId: plan.taskId, maxActions: plan.maxActions,
        };
        const result = await desktop.run_live(strip({ app, ...task, images: o.images, timeoutMs: o.timeoutMs }));
        await c.emitter.emit({ state: JSON.stringify(result), emit: o.emit });
        return result;
      },
    } : {}),
    async click(target: number | Vec2, o: { mouseButton?: string; clickCount?: number; key?: string; durationMs?: number; observe?: "ax" | "both"; emit?: boolean } = {}) {
      const input = strip({ app, ...at(target), mouse_button: mouseButton(o.mouseButton), click_count: o.clickCount ?? 1, key: o.key, duration: durationSeconds(o.durationMs) });
      const r: MacState | { observationError: string } | null = await desktop.click(
        o.observe === undefined ? input : { ...input, observe: o.observe });
      if (!r) return;
      if ("observationError" in r) {
        await c.emitter.emit({ state: r.observationError, emit: o.emit });
        return r;
      }
      const text = macStateText(r, c.seenBundles);
      // Missing image data must not mask an already dispatched click.
      const screenshot = await shot(r).catch(() => undefined);
      await c.emitter.emit({ state: text, image: screenshot, emit: o.emit });
      return screenshot ? { state: text, screenshot } : { state: text };
    },
    async drag(from: Vec2, to: Vec2) {
      const [from_x, from_y] = point(from);
      const [to_x, to_y] = point(to);
      await desktop.drag({ app, from_x, from_y, to_x, to_y });
    },
    async scroll(target: number | Vec2, dir: string, distance?: number | { pixels: number }) {
      if (distance !== undefined && typeof distance === "object") throw new Error(E.macPixels);
      const pages = distance ?? 1;
      if (!(typeof pages === "number" && pages > 0)) throw new Error(E.pages);
      await desktop.scroll({ app, direction: direction(dir), ...at(target), pages });
    },
    async paste(text: string, o: { format?: string } = {}) {
      await desktop.paste({ app, text, format: o.format ?? "text" });
    },
    async pressKey(key: string, o: { durationMs?: number } = {}) {
      await desktop.press_key(strip({ app, key, duration: durationSeconds(o.durationMs) }));
    },
    async typeText(text: string, index?: number) {
      if (index !== undefined) throw new Error(E.macTypeIndex);
      await desktop.type_text({ app, text });
    },
    async selectText(index: number, text: string, o: { prefix?: string; suffix?: string; selectionType?: string } = {}) {
      await desktop.select_text(strip({ app, element_index: elementIndex(index), text, prefix: o.prefix, suffix: o.suffix, selection_type: o.selectionType ?? "text" }));
    },
    async setValue(index: number, value: string) {
      await desktop.set_value({ app, element_index: elementIndex(index), value });
    },
    async performSecondaryAction(index: number, action: string) {
      await desktop.perform_secondary_action({ app, element_index: elementIndex(index), action });
    },
  };
}

// ---- Linux and Windows ----

export const DESKTOP_E = {
  getApp: (p: "linux" | "windows") => `${p} getApp requires { windowId } from listApps() or listWindows().`,
  window: (id: number) => `Window ${id} is unavailable.`,
  linuxSelect: "selectText is unavailable on Linux.",
  linuxSetValue: "setValue is unavailable on Linux; use click, pressKey, and typeText.",
  windowsHeld: "Held clicks are unavailable on Windows.",
  windowsNeedsId: "Coordinate input requires screenshotId when the window has multiple screenshot regions.",
  windowsBadId: "screenshotId must match a region from the latest screenshot observation.",
  windowsNoEmit: "Windows screenshots are displayed by Desktop; emit: false is unavailable.",
  pixels: "Scroll distance must be { pixels } with a finite number greater than 0.",
  linuxKeyNeedsPoint: "key and durationMs require a coordinate target on Linux.",
  textOnly: (p: string) => `${p} paste supports only format "text".`,
  windowsSelect: "selectText is unavailable on Windows.",
  windowsIndexScreenshot: "screenshotId applies only to coordinate input.",
  windowsTypeIndex: E.macTypeIndex,
} as const;

type Region = { id: string; zIndex: number; bytes: Uint8Array; originX?: number; originY?: number; width?: number; height?: number };

async function regions(raw: unknown): Promise<Region[]> {
  const list = Array.isArray(raw) ? raw : raw ? [raw] : [];
  return Promise.all(list.map(async (s: any, i: number) => strip({
    id: String(s.id ?? i), zIndex: s.z_index ?? s.zIndex ?? i,
    bytes: await urlBytes(typeof s === "string" ? s : s.data_url ?? s.url),
    originX: s.origin_x, originY: s.origin_y, width: s.width, height: s.height,
  })));
}

function windowsText(r: any, id: number): string {
  if (r.tree == null) return `Accessibility state unavailable for window ${id}.`;
  const parts = [r.tree];
  if (r.focused_element) parts.push(`Focused element: ${r.focused_element}`);
  if (r.selected_text) parts.push(`Selected text: ${r.selected_text}`);
  if (r.selected_elements) parts.push(`Selected elements:\n${r.selected_elements}`);
  if (r.document_text) parts.push(`Document text:\n${r.document_text}`);
  return parts.join("\n\n");
}

export async function getDesktopApp(desktop: Desktop, target: unknown, c: BindingContext) {
  const platform = desktop.target as "linux" | "windows";
  const id = (target as { windowId?: unknown } | null)?.windowId;
  if (typeof id !== "number" || !Number.isSafeInteger(id) || id <= 0) throw new Error(DESKTOP_E.getApp(platform));
  if (platform === "linux") {
    const windows: { id: number }[] = await desktop.list_windows();
    if (!windows.some((w) => w.id === id)) throw new Error(DESKTOP_E.window(id));
  } else {
    await desktop.get_window({ id });
  }
  const app = bindDesktopApp(desktop, id, c);
  const text = await app.getAXState({ disableDiffing: true, emit: false });
  await c.emitter.emit({ state: text });
  return app;
}

export function bindDesktopApp(desktop: Desktop, window: number, c: BindingContext) {
  const linux = desktop.target === "linux";
  const P = linux ? "Linux" : "Windows";
  let shots: Region[] = []; // Windows: regions of the latest screenshot observation
  const read = async (include_screenshot: boolean) => {
    const r = await desktop.get_window_state(linux
      ? { window, include_screenshot, follow_focused_modal: true }
      : { window, include_text: true, include_screenshot });
    const text = linux ? linuxStateText(r) : windowsText(r, window);
    if (linux && typeof r.window === "number") window = r.window; // a followed modal becomes the input target
    const list = include_screenshot ? await regions(r.screenshots ?? r.screenshot) : [];
    if (!linux) shots = list;
    return { text, list };
  };
  const coord = (target: number | Vec2, o: { screenshotId?: string } = {}): Record<string, unknown> => {
    if (!Array.isArray(target)) {
      if (!linux && o.screenshotId !== undefined) throw new Error(DESKTOP_E.windowsIndexScreenshot);
      return at(target, linux ? "element_id" : "element_index");
    }
    const p = at(target);
    if (linux) return p;
    if (o.screenshotId !== undefined) {
      if (!shots.some((s) => s.id === o.screenshotId)) throw new Error(DESKTOP_E.windowsBadId);
      return { ...p, screenshotId: o.screenshotId };
    }
    if (shots.length > 1) throw new Error(DESKTOP_E.windowsNeedsId);
    return shots.length === 1 ? { ...p, screenshotId: shots[0]!.id } : p;
  };
  const showRegions = (list: Region[]) => list.length > 1 ? `\n${list.map((s, i) => `Image ${i + 1}: screenshotId="${s.id}"`).join("\n")}` : "";
  const elementKey = linux ? "element_id" : "element_index";

  const app = {
    async getAXState(o: { emit?: boolean; disableDiffing?: boolean } = {}) {
      const { text } = await read(false); // always a full tree on these platforms
      if (!linux) shots = [];
      await c.emitter.emit({ state: text, emit: o.emit });
      return text;
    },
    async getScreenshot(o: { emit?: boolean } = {}) {
      if (!linux && o.emit === false) throw new Error(DESKTOP_E.windowsNoEmit);
      const { list } = await read(true);
      if (linux) {
        if (list.length !== 1) throw new Error(`Screenshot unavailable for window ${window}.`);
        await c.emitter.emit({ image: list[0]!.bytes, emit: o.emit });
        return list[0]!.bytes;
      }
      for (const s of list) await c.emitter.emit({ image: s.bytes });
      if (list.length > 1) {
        await c.emitter.emit({ state: showRegions(list).slice(1) });
        return list;
      }
      return list[0]?.bytes;
    },
    async getAXStateAndScreenshot(o: { emit?: boolean } = {}) {
      const { text, list } = await read(true);
      const state = linux ? text : text + showRegions(list);
      await c.emitter.emit({ state, emit: o.emit });
      for (const s of list) await c.emitter.emit({ image: s.bytes, emit: o.emit });
      return list.length > 1 ? { state, screenshots: list } : { state, screenshot: list[0]?.bytes };
    },
    async click(target: number | Vec2, o: { mouseButton?: string; clickCount?: number; key?: string; durationMs?: number; screenshotId?: string } = {}) {
      if (!linux && (o.key !== undefined || o.durationMs !== undefined)) throw new Error(DESKTOP_E.windowsHeld);
      if (linux && (o.key !== undefined || o.durationMs !== undefined) && !Array.isArray(target)) throw new Error(DESKTOP_E.linuxKeyNeedsPoint);
      if (linux && o.durationMs !== undefined) durationSeconds(o.durationMs);
      await desktop.click(strip({ window, ...coord(target, o), mouse_button: mouseButton(o.mouseButton), click_count: o.clickCount ?? 1, key: o.key, duration: o.durationMs }));
    },
    async drag(from: Vec2, to: Vec2, o: { screenshotId?: string } = {}) {
      const [fx, fy] = point(from);
      const [tx, ty] = point(to);
      if (linux) return void (await desktop.drag({ window, path: [{ x: fx, y: fy }, { x: tx, y: ty }] }));
      const id = coord(from, o).screenshotId;
      await desktop.drag(strip({ window, from_x: fx, from_y: fy, to_x: tx, to_y: ty, screenshotId: id as string | undefined }));
    },
    async scroll(target: number | Vec2, dir: string, distance?: { pixels: number; screenshotId?: string }) {
      const pixels = (distance as { pixels?: unknown } | undefined)?.pixels;
      if (typeof distance !== "object" || typeof pixels !== "number" || !Number.isFinite(pixels) || pixels <= 0) throw new Error(DESKTOP_E.pixels);
      const d = direction(dir);
      if (linux) return void (await desktop.scroll({ window, direction: d, ...coord(target), pixels }));
      const p = coord(point(target), distance);
      const sign = d === "up" || d === "left" ? -1 : 1;
      await desktop.scroll({ window, ...p, scrollX: d === "left" || d === "right" ? sign * pixels : 0, scrollY: d === "up" || d === "down" ? sign * pixels : 0 });
    },
    async paste(text: string, o: { format?: string } = {}) {
      if ((o.format ?? "text") !== "text") throw new Error(DESKTOP_E.textOnly(P));
      await desktop.type_text({ window, text });
    },
    async pressKey(key: string, o: { durationMs?: number } = {}) {
      if (!linux && o.durationMs !== undefined) throw new Error(DESKTOP_E.windowsHeld);
      if (o.durationMs !== undefined && !(Number.isInteger(o.durationMs) && o.durationMs >= 0)) throw new Error(E.duration);
      await desktop.press_key(strip({ window, key, duration: o.durationMs }));
    },
    async typeText(text: string, index?: number) {
      if (!linux && index !== undefined) throw new Error(DESKTOP_E.windowsTypeIndex);
      await desktop.type_text(strip({ window, text, element_id: index === undefined ? undefined : String(elementIndex(index)) }));
    },
    async selectText() {
      throw new Error(linux ? DESKTOP_E.linuxSelect : DESKTOP_E.windowsSelect);
    },
    async setValue(index: number, value: string) {
      if (linux) throw new Error(DESKTOP_E.linuxSetValue);
      await desktop.set_value({ window, element_index: elementIndex(index), value });
    },
    async performSecondaryAction(index: number, action: string) {
      const i = elementIndex(index);
      await desktop.perform_secondary_action({ window, [elementKey]: linux ? String(i) : i, action });
    },
  };
  if (!linux) return app;
  return Object.assign(app, {
    typeCharacters: async (text: string) => ({ charactersSent: await desktop.type_characters({ window, text }) }),
  });
}
