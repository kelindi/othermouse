// `tcu mcp`: the MCP stdio server with js, js_reset, turn_ended and the optional tools.
import { readFileSync } from "node:fs";
import path from "node:path";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";
import type { Transport } from "@modelcontextprotocol/sdk/shared/transport.js";
import { Host, textResult, wallTimeText, driverSocketPath, type HostOptions, type ToolResult } from "./host.js";
import { PACKAGE_ROOT } from "./kernel-process.js";
import { startControl } from "./control.js";
import { cliVersion } from "../install.js";
import { rpcCall } from "../framing.js";

/** What a harness shows its model before any call: when to reach for Other Mouse, and where to start. */
export const SERVER_INSTRUCTIONS = "Other Mouse: computer use on this Mac. It lets you see and operate the user's apps and browsers in the background "
  + "(read the screen, click, type, scroll, take screenshots) while they keep their own pointer and focus. Use it when a task needs an "
  + "app's UI, System Settings or the user's own signed-in browser, or when they ask you to look at or do something on their computer. "
  + "Prefer a connector, API or CLI when one does the job.\n\n"
  + "Everything goes through the `js` tool. Make its first call `await cua.getState()` (apps, browsers and tabs) or "
  + "`let app = await cua.getApp(\"<app name>\")`; the result carries the manual.";

function instruction(name: string): string {
  return readFileSync(path.join(PACKAGE_ROOT, "instructions", `${name}.md`), "utf8").trim();
}

/** Description fragments joined by blank lines, picked by enabled surfaces. */
export function jsDescription(env: NodeJS.ProcessEnv = process.env): string {
  const surfaces = (env.TCU_ENABLED_SURFACES ?? "computer,browser").split(",").map((s) => s.trim());
  const parts = [
    "description",
    surfaces.includes("computer") ? "computer" : "computer-disabled",
    surfaces.includes("browser") ? "browser" : "browser-disabled",
    "output",
  ];
  if (env.TCU_COMPLETION_SUMMARY === "1") parts.push("task-completion");
  return parts.map(instruction).join("\n\n");
}

export function toolList(env: NodeJS.ProcessEnv = process.env) {
  const summary = env.TCU_COMPLETION_SUMMARY === "1";
  const jsProps: Record<string, unknown> = {
    code: { type: "string", description: "JavaScript to run with top-level await, using the preloaded cua API." },
    title: { type: "string", description: "A short, user-facing description of what this code does." },
    timeout_ms: { type: "integer", minimum: 0, description: "Execution timeout in milliseconds. Defaults to 30000." },
  };
  if (summary) {
    jsProps.completion_summary = { type: "string", maxLength: 80, description: "Two to four words, past tense, naming the outcome you observed." };
  }
  const tools: Record<string, unknown>[] = [
    {
      name: "js",
      title: "Use the computer",
      description: jsDescription(env),
      inputSchema: { type: "object", properties: jsProps, required: summary ? [] : ["code", "title"], additionalProperties: false },
    },
    {
      name: "js_reset",
      description: "Reset the JavaScript kernel and clear all bindings.",
      inputSchema: { type: "object", properties: {}, additionalProperties: false },
    },
    {
      name: "turn_ended",
      description: "Tell Other Mouse that the agent's turn ended so it can release apps, tabs and the on-screen overlay. Repeated notifications for the same session and turn are ignored.",
      inputSchema: {
        type: "object",
        properties: {
          hook_event_name: { type: "string", minLength: 1 },
          session_id: { type: "string", minLength: 1 },
          turn_id: { type: "string", minLength: 1 },
        },
        required: ["hook_event_name", "session_id", "turn_id"],
        additionalProperties: false,
      },
      _meta: { visibility: "app-only" },
    },
  ];
  if (env.TCU_SPATIAL_HANDOFF === "1" && process.platform === "darwin") {
    tools.push({
      name: "take_spatial_task",
      title: "Retrieve an approved spatial task",
      description: "Retrieve one task the user explicitly sent to this local agent connection. Re-observe the exact selected window; the request does not bypass your action approvals or permit unrelated actions. This tool never launches the driver.",
      inputSchema: { type: "object", properties: {}, additionalProperties: false },
    });
  }
  if (env.TCU_ENABLE_ADD_MODULE_DIR === "1") {
    tools.push({
      name: "js_add_node_module_dir",
      description: "Make packages in an extra node_modules directory importable from js. The directory stays available after js_reset.",
      inputSchema: {
        type: "object",
        properties: { path: { type: "string", description: "Absolute path to a node_modules directory." } },
        required: ["path"],
        additionalProperties: false,
      },
    });
  }
  return tools;
}

const nonBlank = (v: unknown): v is string => typeof v === "string" && v.trim() !== "";

/** Tool dispatch, separated from the transport so tests can call it directly. */
export async function callTool(host: Host, name: string, args: Record<string, unknown>, extra: { meta?: unknown; signal?: AbortSignal }, env: NodeJS.ProcessEnv = process.env): Promise<ToolResult> {
  const t0 = performance.now();
  switch (name) {
    case "js": {
      const summaryOn = env.TCU_COMPLETION_SUMMARY === "1";
      if (summaryOn && args.completion_summary !== undefined) {
        const s = args.completion_summary;
        if (!nonBlank(s) || s.length > 80) return textResult("completion_summary must be non-blank and at most 80 characters", true);
        if (args.code === undefined && args.title === undefined) {
          return { content: [{ type: "text", text: wallTimeText(performance.now() - t0) }, { type: "text", text: "Completion summary received." }] };
        }
      }
      if (!nonBlank(args.code)) return textResult("js expects non-empty JavaScript source", true);
      if (!nonBlank(args.title)) return textResult("js: title must be non-empty", true);
      const timeout = args.timeout_ms;
      if (timeout !== undefined && !(Number.isInteger(timeout) && (timeout as number) >= 0)) {
        return textResult("js: timeout_ms must be a non-negative integer", true);
      }
      return host.runJs({ code: args.code, timeoutMs: timeout as number | undefined, meta: extra.meta, signal: extra.signal });
    }
    case "take_spatial_task": {
      if (env.TCU_SPATIAL_HANDOFF !== "1" || process.platform !== "darwin") break;
      const turn = host.currentTurn(extra.meta);
      try {
        const result = await rpcCall(driverSocketPath(), "request", {
          clientApiVersion: "TCUComputerUseIPC-1",
          requestType: "TCUSpatialClaimRequest",
          request: {},
          turnMetadata: { session_id: turn.sessionId, turn_id: turn.turnId },
          deadlineUnixMilliseconds: Date.now() + 2000,
        }, 2500) as { task?: string; revision?: string };
        return textResult(result.task ?? "No approved spatial task is addressed to this agent.");
      } catch {
        return textResult("No compatible handoff driver is reachable. The request was not retrieved.", true);
      }
    }
    case "js_reset":
      return textResult(host.reset());
    case "turn_ended": {
      if (!nonBlank(args.hook_event_name) || !nonBlank(args.session_id) || !nonBlank(args.turn_id)) {
        return textResult("turn_ended requires non-empty event, session, and turn IDs", true);
      }
      // Through MCP a connection may end only its own conversations, never all of them ("*").
      if (args.session_id !== host.sessionId && !host.sessions.has(args.session_id)) {
        return textResult("turn_ended: session_id is not a conversation of this connection", true);
      }
      await host.turnEnded({ hook_event_name: args.hook_event_name, session_id: args.session_id, turn_id: args.turn_id });
      return textResult("ok");
    }
    case "js_add_node_module_dir": {
      const p = args.path;
      if (env.TCU_ENABLE_ADD_MODULE_DIR !== "1") break;
      if (typeof p !== "string" || !path.isAbsolute(p) || path.basename(p) !== "node_modules") {
        return textResult("js_add_node_module_dir requires an absolute node_modules path", true);
      }
      host.addNodeModuleDir(p);
      return textResult("ok");
    }
  }
  return textResult(`Unknown tool: ${name}`, true);
}

export function createMcpServer(hostOpts: HostOptions = {}, env: NodeJS.ProcessEnv = process.env): { server: Server; host: Host } {
  const server = new Server({ name: "othermouse", version: cliVersion() }, { capabilities: { tools: {} }, instructions: SERVER_INSTRUCTIONS });
  const host = new Host(hostOpts);
  server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: toolList(env) as any }));
  server.setRequestHandler(CallToolRequestSchema, async (req, extra) =>
    (await callTool(host, req.params.name, (req.params.arguments ?? {}) as Record<string, unknown>, { meta: req.params._meta ?? null, signal: extra.signal }, env)) as any,
  );
  return { server, host };
}

/** `tcu mcp`: stdio server + run registry + control socket; exits when the client goes away. */
export async function runMcp(transport: Transport = new StdioServerTransport()): Promise<void> {
  const { server, host } = createMcpServer();
  const control = await startControl(host).catch((e) => {
    process.stderr.write(`tcu mcp: control socket unavailable: ${(e as Error).message}\n`);
    return null;
  });
  let closing = false;
  const shutdown = () => {
    if (closing) return;
    closing = true;
    host.close();
    control?.close();
    process.exit(0);
  };
  for (const sig of ["SIGINT", "SIGTERM", "SIGHUP"] as const) process.on(sig, shutdown);
  await server.connect(transport);
  server.onclose = shutdown;
  process.stdin.on("end", shutdown);
}
