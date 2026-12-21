import { inkInput } from "./host/live/ink.js";
import { goalInput, liveInput } from "./host/live/controller.js";
// `tcu tools`: ten plain MCP tools over the native driver, same policy check as the REPL.
import { randomUUID } from "node:crypto";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import type { Driver, DisplayPreview } from "./driver.js";
import { macStateText } from "./kernel/bindings.js";
import { readDoc } from "./kernel/emitter.js";
import { onDeviceApps } from "./host/live/settings.js";
import { createDesktopService, NEED_LOCATION, type ExecContext } from "./desktop.js";

export const ACTION_DONE = "Action completed. Call `get_app_state` to fetch the updated UI state.";
const APP = z.string().describe("App name, full app path, or bundle identifier");
const INDEX = z.string().describe("Element index from the latest get_app_state output");

export interface ToolsServerOptions { driver?: Driver; liveEnv?: NodeJS.ProcessEnv; turnIdleMs?: number }

type Extra = { _meta?: Record<string, unknown>; signal: AbortSignal; requestId: string | number };

export function createToolsServer(opts: ToolsServerOptions = {}): McpServer {
  const server = new McpServer(
    { name: "tcu-tools", version: "0.1.0" },
    // Nothing here asks the user for approval, so the model gets the rules for when to ask (the same ones the REPL shows).
    { instructions: "Other Mouse: computer use on this Mac. See and operate the user's native apps in the background while they keep their own pointer and focus. Use it when a task needs an app's UI or the user asks you to look at or do something on their computer; prefer a connector, API or CLI when one does the job. Read an app's accessibility tree and screenshot with get_app_state, then act on element indices from that output.\n\n" + readDoc("confirmations") },
  );
  const desktop = createDesktopService({ driver: opts.driver, liveEnv: opts.liveEnv, target: "mac", enableAudio: false });
  const seen = new Set<string>();

  // No turn hooks reach this server, so a turn is a burst of calls separated by TCU_TURN_IDLE_MS of quiet.
  const sessionId = randomUUID();
  const idleMs = opts.turnIdleMs ?? (Number(process.env.TCU_TURN_IDLE_MS) || 60_000);
  let turnNumber = 1;
  let lastCall = 0;
  const turnOf = (meta?: Record<string, unknown>) => {
    const codex = meta?.["x-codex-turn-metadata"] as { session_id?: string; thread_id?: string; turn_id?: string } | undefined;
    if (codex?.turn_id) return { sessionId: codex.session_id ?? codex.thread_id ?? sessionId, turnId: codex.turn_id };
    const now = Date.now();
    if (lastCall && now - lastCall > idleMs) {
      void desktop.turnEnded?.({ sessionId, turnId: `t${turnNumber}` });
      turnNumber++;
    }
    lastCall = now;
    return { sessionId, turnId: `t${turnNumber}` };
  };

  async function run(method: string, input: Record<string, unknown>, extra: Extra) {
    const responseMeta: Record<string, unknown> = {};
    const ctx: ExecContext = {
      execId: String(extra.requestId),
      requestMeta: extra._meta ?? null,
      turn: turnOf(extra._meta),
      write: () => {},
      emitImage: () => {},
      setResponseMeta: (m) => Object.assign(responseMeta, m),
      signal: extra.signal,
    };
    try {
      if ((method === "click" || method === "scroll") && input.element_index === undefined && (input.x === undefined || input.y === undefined)) {
        throw new Error(NEED_LOCATION);
      }
      const result = await desktop.handleRpc({ type: "execute", method: method === "run_live_goal" ? "run_live" : method, args: [input] }, ctx);
      return { content: await render(method, result), _meta: responseMeta };
    } catch (err) {
      return { content: [{ type: "text" as const, text: err instanceof Error ? err.message : String(err) }], isError: true };
    }
  }

  async function render(method: string, result: unknown) {
    if (method === "preview_displays") return (result as DisplayPreview[]).flatMap(({ display, jpeg }) => [
      { type: "text" as const, text: JSON.stringify(display) },
      { type: "image" as const, data: jpeg, mimeType: "image/jpeg" },
    ]);
    if (method === "steer_live" || method === "list_apps" || method === "run_live" || method === "run_live_goal") return [{ type: "text" as const, text: JSON.stringify(result) }];
    if (method !== "get_app_state" && !(method === "click" && result)) return [{ type: "text" as const, text: ACTION_DONE }];
    if (result && typeof result === "object" && "observationError" in result) {
      return [{ type: "text" as const, text: String(result.observationError) }];
    }
    const r = result as { app: string; bundleIdentifier?: string; text: string; screenshot: { url: string; mimeType?: string } | null; appSpecificInstructions?: string };
    const content: ({ type: "text"; text: string } | { type: "image"; data: string; mimeType: string })[] = [
      { type: "text", text: macStateText(r, seen) },
    ];
    if (r.screenshot) {
      try {
        const bytes = await readFile(fileURLToPath(r.screenshot.url));
        content.push({ type: "image", data: bytes.toString("base64"), mimeType: r.screenshot.mimeType ?? "image/png" });
      } catch {
        // The state is still useful without its screenshot.
      }
    }
    return content;
  }

  const tool = (name: string, description: string, shape: z.ZodRawShape) =>
    server.registerTool(name, { description, inputSchema: shape }, (args: Record<string, unknown>, extra: Extra) => run(name, args, extra));

  tool("list_apps", "List apps on this Mac that are running or were used in the last two weeks, with their bundle identifiers.", {});
  tool("get_app_state",
    "Start or continue controlling an app and return its current state: the accessibility tree as text (each element prefixed by its index) and a screenshot of its window. Call this first for every app in each turn, and after actions that did not return state. Later calls return a diff when that is shorter. The app is launched in the background if needed and never brought to the front.",
    { app: APP });
  const env = opts.liveEnv ?? process.env;
  const explicitApps = env.TCU_LIVE_APPS?.split(",").some(id => id.trim());
  if (explicitApps) {
    if ((opts.liveEnv ?? process.env).TCU_LIVE_INK === "1") {
      tool("annotate_window", "After get_app_state, show temporary click-through marks over an enabled, unobscured window. Use screenshot pixels from top left. Give top-left and bottom-right corners, or start and end for arrows. Underline follows the bottom edge. Only labels require text. Each call replaces the previous marks. Pass [] to clear. Defaults to 5 seconds.",
        inkInput.shape);
    }
    if (env.TCU_LIVE_IMAGES === "1" && env.TCU_LIVE_DISPLAYS === "1") {
      tool("preview_displays", "After get_app_state, preview only the enabled window on each display. Each JPEG follows its normalized top-left window rectangle. Use a fresh full screenshot for clicks.", { app: APP });
    }
  }
  if (explicitApps || onDeviceApps(env).length) {
    tool("steer_live", "Change only the instruction of a pending run_live_goal in this turn. Supply its MCP request ID as text. Revision starts at 0. Rejection leaves the original goal in force.",
      { app: APP, requestId: z.string().min(1), expectedRevision: z.number().int().nonnegative(), goal: z.string().trim().min(1).max(500) });
    tool("run_live", "After get_app_state, press named buttons in an enabled test app. Supply only reversible, authorized choices. One choice is exact, multiple let a configured selector decide. Images share the window with the selector. Verify results with get_app_state and never repeat uncertain actions.",
      { app: APP, ...liveInput.shape });
    tool("run_live_goal", "After get_app_state, pursue a goal in an enabled test app. List only reversible authorized controls. A sole eligible label is pressed automatically. The selector chooses among multiple allowed labels. Set undoLabel only for an allowed control that appears alone after a rejected choice and restores the previous options. Stop when the unique until control appears. Images share the window with configured selectors. Verify the outcome and never repeat uncertain actions.",
      { app: APP, ...goalInput.shape });
  }
  tool("click",
    "Click an element by index, or a point in screenshot pixel coordinates (origin at the window's top-left). Prefer element indices.",
    {
      app: APP, element_index: INDEX.optional(),
      observe: z.enum(["ax", "both"]).optional().describe("Return updated accessibility text (ax) or text and an available screenshot (both) with this click. Check the result before acting again."),
      x: z.number().describe("X in screenshot pixels").optional(), y: z.number().describe("Y in screenshot pixels").optional(),
      click_count: z.number().int().describe("Number of clicks; 2 for a double click").default(1),
      mouse_button: z.enum(["left", "right", "middle"]).default("left"),
    });
  tool("perform_secondary_action",
    "Invoke an accessibility action listed under an element's Secondary Actions (for example Expand, Show Menu, Increment). Only use action names that appear in the state.",
    { app: APP, element_index: INDEX, action: z.string().describe("Exact action name from the element's Secondary Actions") });
  tool("set_value", "Replace the value of a settable element (text fields, sliders, checkboxes) directly through accessibility.",
    { app: APP, element_index: INDEX, value: z.string() });
  tool("select_text",
    "Select text inside an editable element, or put the cursor right before or after it. Use prefix and suffix (the characters around the match) when the text occurs more than once.",
    {
      app: APP, element_index: INDEX, text: z.string(), prefix: z.string().optional(), suffix: z.string().optional(),
      selection: z.enum(["text", "cursor_before", "cursor_after"]).optional(),
    });
  tool("scroll", "Scroll an element, or the point under screenshot coordinates, by a number of pages.", {
    app: APP, direction: z.enum(["up", "down", "left", "right"]), element_index: INDEX.optional(),
    x: z.number().optional(), y: z.number().optional(), pages: z.number().describe("Pages to scroll; fractions allowed").default(1),
  });
  tool("drag", "Drag with the left mouse button from one point to another, in screenshot pixel coordinates.", {
    app: APP, from_x: z.number(), from_y: z.number(), to_x: z.number(), to_y: z.number(),
  });
  tool("press_key",
    'Press a key or chord in the app using xdotool names, e.g. "Return", "Tab", "Escape", "super+s", "ctrl+shift+Left", "KP_0".',
    { app: APP, key: z.string() });
  tool("type_text", "Type literal text into the focused element of the app. Focus a field first (click it) if needed.", {
    app: APP, text: z.string(),
  });
  return server;
}

export async function runToolsServer(opts: ToolsServerOptions = {}): Promise<void> {
  await createToolsServer(opts).connect(new StdioServerTransport());
}

/** `tcu tools`: serves until stdin closes. */
export async function runTools(_args: string[] = []): Promise<void> {
  await runToolsServer();
}
