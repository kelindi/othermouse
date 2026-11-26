// `tcu extras history`: the Computer History MCP server, plus one-shot CLI subcommands
// `start`, `stop`, `status` and `summarize`. While the server runs it also writes memories for finished segments.
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import { DriverClient, type Driver } from "../../driver.js";
import { historyRoot, memoriesDir, searchMemories, summarizePending, summarizerCommand } from "./memories.js";

const SWIFT_EPOCH = 978_307_200;
/** Driver dates (seconds since 2001) → ISO-8601, recursively for the known date keys. */
export function isoDates<T>(value: T): T {
  if (Array.isArray(value)) return value.map(isoDates) as T;
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([k, v]) =>
      [k, typeof v === "number" && /^(startedAt|endedAt|start|end)$/.test(k) ? new Date((v + SWIFT_EPOCH) * 1000).toISOString() : isoDates(v)])) as T;
  }
  return value;
}

type Behavior = "observe" | "do_not_observe";
interface Rule { scope: "app" | "url"; bundleID?: string; urlDomain?: string }
interface Settings { observation: { defaultApplicationBehavior: Behavior; defaultURLBehavior: Behavior; allowlist: Rule[]; blocklist: Rule[] } }

const BEHAVIOR = z.enum(["observe", "do_not_observe"]);
const RULE = z.object({ scope: z.enum(["app", "url"]), bundleID: z.string().optional(), urlDomain: z.string().optional() });

export interface HistoryServerOptions { driver?: Driver; root?: string }

export function createHistoryServer(opts: HistoryServerOptions = {}): McpServer {
  const driver = opts.driver ?? new DriverClient();
  const root = opts.root ?? historyRoot();
  const server = new McpServer(
    { name: "tcu-computer-history", version: "0.1.0" },
    { instructions: `Computer History records what the user does on this Mac (only after they turn it on) and turns it into Markdown memories in ${memoriesDir(root)}. Search memories for context about the user's recent work; pause recording when the user asks.` },
  );
  const text = (value: unknown) => ({ content: [{ type: "text" as const, text: typeof value === "string" ? value : JSON.stringify(isoDates(value)) }] });
  const tool = (name: string, description: string, shape: z.ZodRawShape, fn: (args: any) => Promise<unknown>) =>
    server.registerTool(name, { description, inputSchema: shape }, async (args: any) => {
      try { return text(await fn(args)); } catch (err) {
        return { content: [{ type: "text" as const, text: err instanceof Error ? err.message : String(err) }], isError: true };
      }
    });
  const req = (type: string, request: unknown = {}) => driver.request(type, request);

  tool("computer_history_status", "Whether Computer History is recording, paused or off, and where its event files are.", {},
    () => req("ComputerUseIPCHistoryStatusRequest"));
  tool("computer_history_pause", "Pause Computer History recording, for a fixed time or until resumed.",
    { duration: z.enum(["thirty_minutes", "one_hour", "until_tomorrow"]).optional().describe("Omit to pause until computer_history_resume") },
    ({ duration }) => req("ComputerUseIPCHistoryPauseRequest", duration ? { duration } : {}));
  tool("computer_history_resume", "Resume a paused Computer History recording. It cannot turn recording on; only the user can.", {},
    () => req("ComputerUseIPCHistoryResumeRequest"));
  tool("computer_history_get_settings", "Which apps and websites Computer History observes: the default behaviors plus allow and block lists.", {},
    () => req("ComputerUseIPCHistoryGetSettingsRequest"));
  tool("computer_history_update_settings",
    "Change what Computer History observes. Use exclude_application / exclude_url to stop recording an app (bundle_id) or a site (domain, subdomains included), include_* to undo that, change_default_* to flip the default, or replace_all with full settings.",
    {
      operation: z.enum(["replace_all", "change_default_application_behavior", "change_default_url_behavior", "include_application", "exclude_application", "include_url", "exclude_url"]),
      settings: z.object({ observation: z.object({ defaultApplicationBehavior: BEHAVIOR, defaultURLBehavior: BEHAVIOR, allowlist: z.array(RULE), blocklist: z.array(RULE) }) })
        .optional().describe("Full settings, for replace_all"),
      behavior: BEHAVIOR.optional().describe("For change_default_application_behavior and change_default_url_behavior"),
      bundle_id: z.string().optional().describe("App bundle identifier, for include_application and exclude_application"),
      domain: z.string().optional().describe("Website domain such as example.com, for include_url and exclude_url"),
    },
    async ({ operation, settings, behavior, bundle_id, domain }) => {
      switch (operation) {
        case "replace_all":
          if (!settings) throw new Error("replace_all requires settings");
          return req("ComputerUseIPCHistoryUpdateSettingsRequest", { settings });
        case "change_default_application_behavior":
        case "change_default_url_behavior": {
          if (!behavior) throw new Error(`${operation} requires behavior`);
          const current = (await req("ComputerUseIPCHistoryGetSettingsRequest")) as Settings;
          const key = operation === "change_default_url_behavior" ? "defaultURLBehavior" : "defaultApplicationBehavior";
          return req("ComputerUseIPCHistoryUpdateSettingsRequest", { settings: { observation: { ...current.observation, [key]: behavior } } });
        }
        case "include_application":
        case "exclude_application":
          if (!bundle_id) throw new Error(`${operation} requires bundle_id`);
          return req("ComputerUseIPCHistoryUpdateObservationPolicyRequest", { target: { scope: "app", bundleID: bundle_id }, observe: operation === "include_application" });
        case "include_url":
        case "exclude_url":
          if (!domain) throw new Error(`${operation} requires domain`);
          return req("ComputerUseIPCHistoryUpdateObservationPolicyRequest", { target: { scope: "url", urlDomain: domain.toLowerCase() }, observe: operation === "include_url" });
      }
    });
  tool("computer_history_search",
    "Search the memories Computer History wrote about the user's recent activity (10-minute and 6-hour summaries). Every word of query must appear; an empty query lists the newest memories.",
    {
      query: z.string().describe("Words to look for"),
      from: z.string().optional().describe("ISO-8601 start of the time range"),
      to: z.string().optional().describe("ISO-8601 end of the time range"),
      limit: z.number().int().min(1).max(50).optional().describe("Maximum memories to return (default 10)"),
    },
    async (args) => ({ memories: searchMemories({ root, ...args }) }));
  return server;
}

/**
 * The summarizer sends recorded activity to an agent CLI, so it runs only after the user turned it on on the service's
 * native card (`summarizer on`); the consent lives in the service, not in a file or variable.
 */
export async function summarizerConsent(driver: Driver, enable?: boolean): Promise<boolean> {
  const r = (await driver.request("TCUHistorySummarizerRequest", enable === undefined ? {} : { enable }, { timeoutMs: 10 * 60_000 })) as { enabled?: boolean };
  return r.enabled === true;
}

export const SUMMARIZER_OFF = "The Computer History summarizer is off. Turn it on with `othermouse extras history summarizer on` (Other Mouse asks you to confirm).";

/** Writes memories for finished segments now and then every minute while the server runs, while the user allows it. */
function startSummarizerLoop(root: string, driver: Driver): void {
  if (!summarizerCommand()) return;
  const log = (msg: string) => process.stderr.write(`${msg}\n`);
  const pass = () => void summarizerConsent(driver).catch(() => false)
    .then((on) => (on ? summarizePending({ root, log }) : undefined))
    .catch((err) => log(`computer history: ${String(err)}`));
  setTimeout(pass, 10_000).unref();
  setInterval(pass, 60_000).unref();
}

export async function run(args: string[] = []): Promise<void> {
  const [cmd] = args;
  const root = historyRoot();
  if (cmd === "summarizer") {
    const verb = args[1] ?? "status";
    if (!["on", "off", "status"].includes(verb)) throw new Error("Usage: history summarizer on|off|status");
    const client = new DriverClient();
    const on = await summarizerConsent(client, verb === "status" ? undefined : verb === "on");
    client.close();
    process.stdout.write(`${on ? "on" : "off"}\n`);
    return;
  }
  if (cmd === "summarize") {
    const client = new DriverClient();
    const on = await summarizerConsent(client).finally(() => client.close());
    if (!on) throw new Error(SUMMARIZER_OFF);
    const files = await summarizePending({ root, log: (m) => process.stderr.write(`${m}\n`) });
    for (const f of files) process.stdout.write(`${f}\n`);
    return;
  }
  if (cmd === "start" || cmd === "stop" || cmd === "status") {
    const client = new DriverClient();
    const type = { start: "ComputerUseIPCHistoryStartRequest", stop: "ComputerUseIPCHistoryStopRequest", status: "ComputerUseIPCHistoryStatusRequest" }[cmd];
    process.stdout.write(`${JSON.stringify(isoDates(await client.request(type, {})), null, 2)}\n`);
    client.close();
    return;
  }
  if (cmd) throw new Error(`Unknown history command: ${cmd}. Expected start, stop, status, summarize or summarizer.`);
  const driver = new DriverClient();
  startSummarizerLoop(root, driver);
  await createHistoryServer({ root, driver }).connect(new StdioServerTransport());
}
