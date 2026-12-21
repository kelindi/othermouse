// `tcu install <claude|opencode|cursor|codex|chrome|chromium|firefox> [--write <home>]` and
// `tcu uninstall <claude|codex|cursor|opencode|chrome|firefox|all> [--write <home>] [--purge]`, its exact reverse.
// Without --write they only print. With --write <home> they edit the harness files under <home> (pass your real home
// directory to install for real); install also records this node in trusted-node.json there.
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { isSea } from "node:sea";
import { fileURLToPath } from "node:url";

/** `node` is absent for the bundled `othermouse` binary, which runs as `<cli> <args>`. */
export interface InstallContext { node?: string; cli: string; home: string; write: boolean }
export interface InstallResult { text: string; files: string[] }

/** `othermouse` for the bundled binary, `tcu` in a checkout. */
const NAME = isSea() ? "othermouse" : "tcu";

const sh = (s: string) => (/^[\w@%+=:,./-]+$/.test(s) ? s : `'${s.replaceAll("'", `'\\''`)}'`);
const json = (v: unknown) => JSON.stringify(v, null, 2);

/** argv that runs this CLI: `[node, cli.js, …args]` in a checkout, `[othermouse, …args]` when bundled. */
function argv(ctx: InstallContext, ...args: string[]): string[] {
  return ctx.node ? [ctx.node, ctx.cli, ...args] : [ctx.cli, ...args];
}

function cmd(ctx: InstallContext, ...args: string[]): string {
  return argv(ctx, ...args).map(sh).join(" ");
}

/** `{command, args}` for a stdio MCP server entry. */
function stdio(ctx: InstallContext, ...args: string[]): { command: string; args: string[] } {
  const [command, ...rest] = argv(ctx, ...args);
  return { command: command!, args: rest };
}

function readJson(file: string): Record<string, any> {
  if (!existsSync(file)) return {};
  const text = readFileSync(file, "utf8");
  if (!text.trim()) return {};
  try {
    return JSON.parse(text);
  } catch {
    throw new Error(`${file} is not plain JSON; add the snippet above by hand`);
  }
}

function writeFile(file: string, text: string, files: string[]): void {
  mkdirSync(path.dirname(file), { recursive: true });
  writeFileSync(file, text);
  files.push(file);
}

function mergeJson(file: string, mutate: (cfg: Record<string, any>) => void, files: string[]): void {
  const cfg = readJson(file);
  mutate(cfg);
  writeFile(file, json(cfg) + "\n", files);
}

/** A turn-ended hook command of ours: any spelling of this CLI (bundled, a checkout's cli.js, a `tcu` bin). */
export function isOurHook(command: unknown): boolean {
  return typeof command === "string" && /\bturn-ended\b/.test(command)
    && /othermouse|\/repl\/dist\/cli\.js|(^|[\s'"/])tcu(['"]?\s|$)/.test(command);
}

/** `hooks[event]` without our commands: Cursor's `{command}` entries, Claude's `{hooks: [{command}]}` groups. */
function stripHooks(list: any[] | undefined): any[] {
  const out: any[] = [];
  for (const e of Array.isArray(list) ? list : []) {
    if (isOurHook(e?.command)) continue;
    if (Array.isArray(e?.hooks)) {
      const hooks = e.hooks.filter((h: any) => !isOurHook(h?.command));
      if (!hooks.length && e.hooks.length) continue;
      out.push({ ...e, hooks });
    } else out.push(e);
  }
  return out;
}

/** `hooks[event]` with ours replaced by `entry` (a reinstall from another path re-points it, never duplicates). */
function addHook(list: any[] | undefined, entry: any): any[] {
  return [...stripHooks(list), entry];
}

/**
 * `<cli> turn-ended`, guarded so a deleted app never breaks the agent's turn:
 * `[ -x <exe> ] && <exe> turn-ended || true` (a checkout also checks its cli.js).
 */
function hookCommand(ctx: InstallContext): string {
  const checks = [`[ -x ${sh(argv(ctx)[0]!)} ]`, ...(ctx.node ? [`[ -f ${sh(ctx.cli)} ]`] : [])];
  return `${checks.join(" && ")} && ${cmd(ctx, "turn-ended")} || true`;
}

function realpathOr(p: string): string {
  try {
    return realpathSync(p);
  } catch {
    return p;
  }
}

function trustedNode(ctx: InstallContext, files: string[]): void {
  if (!ctx.node) return; // the bundled binary is trusted by its code signature
  const file = path.join(ctx.home, "Library/Application Support/tcu/trusted-node.json");
  const cur = readJson(file);
  const paths: string[] = Array.isArray(cur.paths) ? cur.paths : [];
  // The driver compares against the resolved executable of the ancestor process, so record both spellings.
  for (const p of new Set([ctx.node, realpathOr(ctx.node)])) if (!paths.includes(p)) paths.push(p);
  writeFile(file, json({ paths }) + "\n", files);
}

// ---------------- harnesses ----------------

/** The skill that tells an agent when to reach for Other Mouse: `<home>/<dir>/skills/othermouse/SKILL.md`. */
const skillPath = (home: string, dir: string) => path.join(home, dir, "skills", "othermouse", "SKILL.md");
const skillText = () => readFileSync(fileURLToPath(new URL("../instructions/skill.md", import.meta.url)), "utf8");

function claude(ctx: InstallContext): InstallResult {
  const server = stdio(ctx, "mcp");
  const hookEntry = { hooks: [{ type: "command", command: hookCommand(ctx) }] };
  const hooks = { hooks: { Stop: [hookEntry], SubagentStop: [hookEntry] } };
  const files: string[] = [];
  if (ctx.write) {
    mergeJson(path.join(ctx.home, ".claude.json"), (c) => {
      c.mcpServers = { ...c.mcpServers, "othermouse": { type: "stdio", ...server, env: {} } };
    }, files);
    mergeJson(path.join(ctx.home, ".claude", "settings.json"), (c) => {
      c.hooks ??= {};
      c.hooks.Stop = addHook(c.hooks.Stop, hookEntry);
      c.hooks.SubagentStop = addHook(c.hooks.SubagentStop, hookEntry);
    }, files);
    writeFile(skillPath(ctx.home, ".claude"), skillText(), files);
  }
  const text = [
    "# Claude Code",
    "# 1. Register the MCP server for all projects:",
    `claude mcp add --scope user othermouse -- ${cmd(ctx, "mcp")}`,
    "#    or put this in a project's .mcp.json:",
    json({ mcpServers: { "othermouse": server } }),
    "# 2. Turn-end hooks, merged into ~/.claude/settings.json:",
    json(hooks),
    "# 3. A skill that tells Claude when to use it, saved as ~/.claude/skills/othermouse/SKILL.md.",
    "# Plain tools instead of the REPL (optional):",
    `claude mcp add --scope user othermouse-tools -- ${cmd(ctx, "tools")}`,
  ].join("\n");
  return { text, files };
}

function opencodePlugin(ctx: InstallContext): string {
  return `// tcu: tell tcu when an opencode session goes idle, so it releases apps, tabs and the overlay.
import { existsSync } from "node:fs";

export const Tcu = async ({ $ }) => ({
  event: async ({ event }) => {
    if (event.type !== "session.idle" || !existsSync(${JSON.stringify(argv(ctx)[0])})) return; // the app was deleted
    const payload = JSON.stringify({ hook_event_name: "session.idle", session_id: event.properties?.sessionID });
    await $\`${argv(ctx).map((a) => `\${${JSON.stringify(a)}}`).join(" ")} turn-ended \${payload}\`.quiet().nothrow();
  },
});
`;
}

function opencode(ctx: InstallContext): InstallResult {
  const server = { type: "local", command: argv(ctx, "mcp"), enabled: true };
  const dir = path.join(ctx.home, ".config", "opencode");
  const files: string[] = [];
  if (ctx.write) {
    const target = existsSync(path.join(dir, "opencode.jsonc")) && !existsSync(path.join(dir, "opencode.json"))
      ? path.join(dir, "opencode.jsonc")
      : path.join(dir, "opencode.json");
    mergeJson(target, (c) => {
      c.$schema ??= "https://opencode.ai/config.json";
      c.mcp ??= {};
      if (c.mcp.servers && typeof c.mcp.servers === "object") c.mcp.servers["othermouse"] = { type: "local", command: server.command };
      else c.mcp["othermouse"] = server;
    }, files);
    writeFile(path.join(dir, "plugins", "tcu.js"), opencodePlugin(ctx), files);
  }
  const text = [
    "# opencode",
    "# 1. MCP server, merged into ~/.config/opencode/opencode.json:",
    json({ $schema: "https://opencode.ai/config.json", mcp: { "othermouse": server } }),
    "# 2. Turn-end plugin, saved as ~/.config/opencode/plugins/tcu.js:",
    opencodePlugin(ctx).trimEnd(),
  ].join("\n");
  return { text, files };
}

function cursor(ctx: InstallContext): InstallResult {
  const server = stdio(ctx, "mcp");
  const hook = { command: hookCommand(ctx) };
  const files: string[] = [];
  if (ctx.write) {
    mergeJson(path.join(ctx.home, ".cursor", "mcp.json"), (c) => {
      c.mcpServers = { ...c.mcpServers, "othermouse": server };
    }, files);
    mergeJson(path.join(ctx.home, ".cursor", "hooks.json"), (c) => {
      c.version ??= 1;
      c.hooks ??= {};
      c.hooks.stop = addHook(c.hooks.stop, hook);
    }, files);
  }
  const text = [
    "# Cursor",
    "# 1. MCP server, merged into ~/.cursor/mcp.json:",
    json({ mcpServers: { "othermouse": server } }),
    "# 2. Turn-end hook, merged into ~/.cursor/hooks.json:",
    json({ version: 1, hooks: { stop: [hook] } }),
    "# 3. Approve the server once: `cursor-agent mcp enable othermouse` (or accept the prompt in Cursor).",
  ].join("\n");
  return { text, files };
}

// ---- Codex: config.toml, edited textually (no TOML dependency) ----

const tomlStr = (s: string) => JSON.stringify(s); // JSON escapes are valid TOML basic-string escapes
const tomlArray = (a: string[]) => `[${a.map(tomlStr).join(", ")}]`;

/** Parse a TOML array of strings (basic or literal). Returns null if it has anything else. */
export function parseTomlStringArray(src: string): string[] | null {
  const out: string[] = [];
  const re = /\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)')\s*(,|$)/gy;
  const body = src.trim().replace(/^\[/, "").replace(/\]$/, "").trim().replace(/,\s*$/, "");
  if (!body) return out;
  let m: RegExpExecArray | null;
  let last = 0;
  re.lastIndex = 0;
  while (last < body.length && (m = re.exec(body))) {
    out.push(m[1] !== undefined ? JSON.parse(`"${m[1]}"`) : m[2]!);
    last = re.lastIndex;
  }
  return last >= body.length ? out : null;
}

const TOML_HEADER = /^\s*\[\[?\s*[A-Za-z0-9_"'.\- ]+\]\]?\s*(#.*)?$/;
const NOTIFY_RE = /^notify\s*=\s*(\[[\s\S]*?\])[ \t]*(#.*)?$/m;

/**
 * Codex runs `notify` as argv (no shell), so the guard is a tiny sh wrapper: run ours if the app is still there, else
 * the chained previous notify, else nothing. `$0` is a label; codex appends the JSON payload.
 */
const NOTIFY_GUARD = `[ -x "$1" ] && exec "$@"; while [ $# -gt 0 ] && [ "$1" != --previous-notify ]; do shift; done; [ $# -gt 1 ] && shift && exec "$@"; exit 0`;
const NOTIFY_LABEL = "othermouse-notify";

/** Top-level keys (before the first [table] header) and the tables. */
function splitToml(src: string): { top: string; tables: string[] } {
  const lines = src.split("\n");
  const firstTable = lines.findIndex((l) => TOML_HEADER.test(l));
  return { top: (firstTable < 0 ? lines : lines.slice(0, firstTable)).join("\n"), tables: firstTable < 0 ? [] : lines.slice(firstTable) };
}

/** The tables without [mcp_servers.othermouse] (and the pre-rename [mcp_servers.tcu]) and their sub-tables. */
function dropServerTables(tables: string[]): string[] {
  const kept: string[] = [];
  let skipping = false;
  for (const line of tables) {
    if (TOML_HEADER.test(line)) skipping = /^\s*\[\s*mcp_servers\.(tcu|othermouse)\s*(\.|\])/.test(line);
    if (!skipping) kept.push(line);
  }
  return kept;
}

/** An existing notify of ours (any CLI spelling, guarded or not): what follows its `turn-ended`, else null. */
function ourNotifyTail(old: string[], ctx?: InstallContext): string[] | null {
  const ours = old.includes("turn-ended") && old.some((a) => a === ctx?.cli || a === "tcu" || a === NOTIFY_LABEL
    || a.endsWith("/repl/dist/cli.js") || a.endsWith("/othermouse"));
  return ours ? old.slice(old.indexOf("turn-ended") + 1) : null;
}

export function mergeCodexToml(src: string, ctx: InstallContext): string {
  const notifyBase = ["/bin/sh", "-c", NOTIFY_GUARD, NOTIFY_LABEL, ...argv(ctx, "turn-ended")];
  let { top, tables } = splitToml(src);
  const m = NOTIFY_RE.exec(top);
  let notify = notifyBase;
  if (m) {
    const old = parseTomlStringArray(m[1]!) ?? [];
    // Ours (moving between CLI spellings must not chain twice): re-point it, keeping any chained --previous-notify.
    const tail = ourNotifyTail(old, ctx);
    notify = tail ? [...notifyBase, ...tail] : old.length ? [...notifyBase, "--previous-notify", ...old] : notifyBase;
    top = top.replace(NOTIFY_RE, () => `notify = ${tomlArray(notify)}`); // a function: `$1` in the guard is not a pattern
  } else {
    top = `notify = ${tomlArray(notify)}\n` + top;
  }
  // Drop any existing [mcp_servers.othermouse] (and its sub-tables), then append ours.
  const kept = dropServerTables(tables);
  const table = [
    "[mcp_servers.othermouse]",
    `command = ${tomlStr(stdio(ctx, "mcp").command)}`,
    `args = ${tomlArray(stdio(ctx, "mcp").args)}`,
    `env = { TCU_COMPLETION_SUMMARY = "1" }`,
    "startup_timeout_sec = 120",
    "tool_timeout_sec = 600",
  ].join("\n");
  const body = [top, ...kept].join("\n").replace(/\s*$/, "");
  return `${body}\n\n${table}\n`;
}

/** mergeCodexToml's reverse: our server tables go, and our notify gives way to the one it chained (or none). */
export function unmergeCodexToml(src: string): string {
  let { top, tables } = splitToml(src);
  const m = NOTIFY_RE.exec(top);
  const tail = m ? ourNotifyTail(parseTomlStringArray(m[1]!) ?? []) : null;
  if (tail) {
    const previous = tail[0] === "--previous-notify" ? tail.slice(1) : [];
    top = previous.length ? top.replace(NOTIFY_RE, () => `notify = ${tomlArray(previous)}`) : top.replace(new RegExp(`${NOTIFY_RE.source}\\n?`, "m"), "");
  }
  const body = [top, ...dropServerTables(tables)].join("\n").replace(/\s*$/, "");
  return body ? `${body}\n` : "";
}

function codex(ctx: InstallContext): InstallResult {
  const file = path.join(ctx.home, ".codex", "config.toml");
  const current = existsSync(file) ? readFileSync(file, "utf8") : "";
  const merged = mergeCodexToml(current, ctx);
  const files: string[] = [];
  if (ctx.write) {
    writeFile(file, merged, files);
    writeFile(skillPath(ctx.home, ".codex"), skillText(), files);
  }
  const notifyLine = /^notify = .*$/m.exec(merged)![0];
  const table = merged.slice(merged.indexOf("[mcp_servers.othermouse]")).trimEnd();
  const text = [
    "# Codex — in ~/.codex/config.toml (an existing notify is kept via --previous-notify):",
    notifyLine,
    "",
    table,
    "",
    "# Plus a skill that tells Codex when to use it, saved as ~/.codex/skills/othermouse/SKILL.md.",
  ].join("\n");
  return { text, files };
}

async function browserInstall(kind: "chrome" | "chromium" | "firefox", ctx: InstallContext): Promise<InstallResult> {
  const mod: any = await import("@tcu/browser");
  const fn = kind === "chrome" ? mod.installChrome : kind === "firefox" ? mod.installFirefox : mod.installChromium;
  if (typeof fn !== "function") throw new Error(`${NAME} install ${kind}: not available in this build`);
  const r = await fn({ write: ctx.write, home: ctx.home, nodePath: ctx.node ?? "", cliPath: ctx.cli });
  return { text: String(r?.text ?? ""), files: ctx.write && Array.isArray(r?.manifests) ? r.manifests : [] }; // print mode wrote nothing
}

export const HARNESSES = ["claude", "opencode", "cursor", "codex", "chrome", "chromium", "firefox"] as const;

export async function install(harness: string, ctx: InstallContext): Promise<InstallResult> {
  let r: InstallResult;
  switch (harness) {
    case "claude": r = claude(ctx); break;
    case "opencode": r = opencode(ctx); break;
    case "cursor": r = cursor(ctx); break;
    case "codex": r = codex(ctx); break;
    case "chrome":
    case "firefox":
    case "chromium": return browserInstall(harness, ctx);
    default: throw new Error(`usage: ${NAME} install <${HARNESSES.join("|")}> [--write <home>]`);
  }
  if (ctx.write) trustedNode(ctx, r.files);
  return r;
}

/** Prefer the `node` on PATH when it is this same binary: it survives version-manager / Homebrew upgrades. */
export function stableNodePath(): string {
  const real = realpathSync(process.execPath);
  for (const dir of (process.env.PATH ?? "").split(path.delimiter)) {
    const cand = path.join(dir, "node");
    try {
      if (dir && realpathSync(cand) === real) return cand;
    } catch {}
  }
  return process.execPath;
}

export function defaultCliPath(): string {
  return realpathSync(fileURLToPath(new URL("./cli.js", import.meta.url)));
}

/** How to run this CLI: `{node, cli: …/dist/cli.js}` in a checkout, `{cli: …/Contents/MacOS/othermouse}` when bundled. */
export function selfCommand(bundled = isSea()): { node?: string; cli: string } {
  return bundled ? { cli: process.execPath } : { node: stableNodePath(), cli: defaultCliPath() };
}

/**
 * Records how to run this CLI in `<home>/.tcu/cli.json` (`{node, cli}`, or `{cli}` for the bundled binary, which is
 * run directly), so Other Mouse.app's onboarding can run `<node> <cli> install` / `<cli> install`.
 */
export function recordCli(home = os.homedir(), entry = selfCommand()): void {
  const file = path.join(home, ".tcu", "cli.json");
  const text = json(entry) + "\n";
  if (existsSync(file) && readFileSync(file, "utf8") === text) return;
  mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, text, { mode: 0o600 });
}

/** A bundled CLI on a disk image or under App Translocation: configs written now would break once it is gone. */
export function temporaryLocation(cli: string): boolean {
  return cli.includes(".app/") && (cli.startsWith("/Volumes/") || cli.includes("/AppTranslocation/"));
}

export async function installCli(argv: string[]): Promise<number> {
  const [harness, ...rest] = argv;
  const w = rest.indexOf("--write");
  const writeHome = w >= 0 ? rest[w + 1] : undefined;
  if (w >= 0 && !writeHome) {
    process.stderr.write(`${NAME} install: --write needs the home directory to install into (e.g. --write ~)\n`);
    return 2;
  }
  const ctx: InstallContext = {
    ...selfCommand(),
    home: writeHome ? path.resolve(writeHome) : os.homedir(),
    write: !!writeHome,
  };
  if (ctx.write && temporaryLocation(ctx.cli)) {
    process.stderr.write(`${NAME} install: Other Mouse is running from a temporary location (${ctx.cli}). `
      + "Move Other Mouse to Applications, open it once, then run this again.\n");
    return 1;
  }
  try {
    const r = await install(harness ?? "", ctx);
    process.stdout.write(r.text.trimEnd() + "\n");
    if (r.files.length) process.stdout.write(`\n# wrote:\n${r.files.map((f) => `#   ${f}`).join("\n")}\n`);
    return 0;
  } catch (e) {
    process.stderr.write(`${(e as Error).message}\n`);
    return 1;
  }
}

// ---------------- uninstall ----------------

export const UNINSTALL_TARGETS = ["claude", "codex", "cursor", "opencode", "chrome", "firefox", "all"] as const;

/** One uninstall run: what it changed (or would change) and the files it wrote or removed. */
interface Undo { ctx: InstallContext; lines: string[]; files: string[] }

/** Edits `<home>/rel` when `mutate` reports a change; a file that isn't plain JSON is reported, not touched. */
function editJson(u: Undo, rel: string, mutate: (c: Record<string, any>) => boolean): void {
  const file = path.join(u.ctx.home, rel);
  if (!existsSync(file)) return;
  let cfg: Record<string, any>;
  try {
    cfg = readJson(file);
  } catch {
    u.lines.push(`${file} is not plain JSON; remove othermouse from it by hand`);
    return;
  }
  if (!mutate(cfg)) return;
  u.lines.push(`${u.ctx.write ? "Updated" : "Would update"} ${file}`);
  if (u.ctx.write) writeFile(file, json(cfg) + "\n", u.files);
}

function remove(u: Undo, file: string): void {
  if (!existsSync(file)) return;
  u.lines.push(`${u.ctx.write ? "Removed" : "Would remove"} ${file}`);
  if (u.ctx.write) {
    rmSync(file, { recursive: true, force: true });
    u.files.push(file);
  }
}

/** Deletes `keys` from `obj`; true if any was there. */
function drop(obj: any, ...keys: string[]): boolean {
  if (!obj || typeof obj !== "object") return false;
  const hit = keys.filter((k) => k in obj);
  for (const k of hit) delete obj[k];
  return hit.length > 0;
}

/** Strips our hooks from `c.hooks[events]`, dropping lists (and `hooks`) it empties. */
function dropHooks(c: Record<string, any>, ...events: string[]): boolean {
  let changed = false;
  for (const e of events) {
    const list = c.hooks?.[e];
    if (!Array.isArray(list)) continue;
    const kept = stripHooks(list);
    if (kept.length === list.length && JSON.stringify(kept) === JSON.stringify(list)) continue;
    changed = true;
    if (kept.length) c.hooks[e] = kept;
    else delete c.hooks[e];
  }
  if (changed && c.hooks && !Object.keys(c.hooks).length) delete c.hooks;
  return changed;
}

const UNDO: Record<string, (u: Undo) => void | Promise<void>> = {
  claude(u) {
    editJson(u, ".claude.json", (c) => drop(c.mcpServers, "othermouse", "othermouse-tools"));
    editJson(u, ".claude/settings.json", (c) => dropHooks(c, "Stop", "SubagentStop"));
    remove(u, path.dirname(skillPath(u.ctx.home, ".claude")));
  },
  codex(u) {
    remove(u, path.dirname(skillPath(u.ctx.home, ".codex")));
    const file = path.join(u.ctx.home, ".codex", "config.toml");
    if (!existsSync(file)) return;
    const src = readFileSync(file, "utf8");
    const out = unmergeCodexToml(src);
    if (out === src) return;
    u.lines.push(`${u.ctx.write ? "Updated" : "Would update"} ${file}`);
    if (u.ctx.write) writeFile(file, out, u.files);
  },
  cursor(u) {
    editJson(u, ".cursor/mcp.json", (c) => drop(c.mcpServers, "othermouse"));
    editJson(u, ".cursor/hooks.json", (c) => dropHooks(c, "stop"));
  },
  opencode(u) {
    for (const f of ["opencode.json", "opencode.jsonc"]) {
      editJson(u, `.config/opencode/${f}`, (c) => [drop(c.mcp, "othermouse"), drop(c.mcp?.servers, "othermouse")].some(Boolean));
    }
    remove(u, path.join(u.ctx.home, ".config", "opencode", "plugins", "tcu.js"));
  },
  async firefox(u) {
    const mod = await import("@tcu/browser");
    const plan = mod.installFirefox({ home: u.ctx.home, write: false, cliPath: u.ctx.cli });
    for (const file of [...plan.manifests, plan.wrapperPath, plan.extensionDir]) remove(u, file);
  },
  async chrome(u) {
    const mod: any = await import("@tcu/browser");
    const r = mod.uninstallChrome({ home: u.ctx.home, write: u.ctx.write });
    if (r.text) u.lines.push(r.text);
    if (u.ctx.write) u.files.push(...r.removed);
  },
};

/** `--purge` (with `all`): everything else Other Mouse keeps. The per-user prefs and temp files only for the real home. */
function purge(u: Undo): void {
  const home = u.ctx.home;
  for (const rel of [".tcu", "Library/Application Support/tcu", "Library/Logs/Other Mouse"]) remove(u, path.join(home, rel));
  if (path.resolve(home) !== os.homedir()) {
    u.lines.push("Skipped `defaults delete com.othermouse.app` and $TMPDIR/tcu-audio: not this user's home");
  } else {
    remove(u, path.join(os.tmpdir(), "tcu-audio"));
    u.lines.push(`${u.ctx.write ? "Ran" : "Would run"} defaults delete com.othermouse.app`);
    if (u.ctx.write) try { execFileSync("/usr/bin/defaults", ["delete", "com.othermouse.app"], { stdio: "ignore" }); } catch {} // none yet
  }
  u.lines.push("", "Privacy grants stay until you reset them:", "  tccutil reset All com.othermouse.app");
}

export async function uninstall(target: string, ctx: InstallContext, opts: { purge?: boolean } = {}): Promise<InstallResult> {
  if (!(UNINSTALL_TARGETS as readonly string[]).includes(target) || (opts.purge && target !== "all")) {
    throw new Error(`usage: ${NAME} uninstall <${UNINSTALL_TARGETS.join("|")}> [--write <home>] [--purge (with all)]`);
  }
  const u: Undo = { ctx, lines: [], files: [] };
  for (const t of target === "all" ? UNINSTALL_TARGETS.slice(0, -1) : [target]) await UNDO[t]!(u);
  if (opts.purge) purge(u);
  if (!u.lines.length) u.lines.push(`Nothing of Other Mouse found for ${target} in ${ctx.home}.`);
  if (target === "all") u.lines.push("", "Then quit Other Mouse and move it to the Trash.");
  if (!ctx.write) u.lines.push("", `Run \`${NAME} uninstall ${target} --write ~${opts.purge ? " --purge" : ""}\` to apply.`);
  return { text: u.lines.join("\n"), files: u.files };
}

export async function uninstallCli(argv: string[]): Promise<number> {
  const [target, ...rest] = argv;
  const w = rest.indexOf("--write");
  const writeHome = w >= 0 ? rest[w + 1] : undefined;
  if (w >= 0 && !writeHome) {
    process.stderr.write(`${NAME} uninstall: --write needs the home directory (e.g. --write ~)\n`);
    return 2;
  }
  const ctx: InstallContext = { ...selfCommand(), home: writeHome ? path.resolve(writeHome) : os.homedir(), write: !!writeHome };
  try {
    const r = await uninstall(target ?? "", ctx, { purge: rest.includes("--purge") });
    process.stdout.write(r.text.trimEnd() + "\n");
    return 0;
  } catch (e) {
    process.stderr.write(`${(e as Error).message}\n`);
    return 1;
  }
}

/** The first line of the nearest VERSION file above this module: the checkout's root in dev, the CLI tree in
 * Other Mouse.app (the Makefile copies it there). The MCP server reports it. */
export function cliVersion(from = path.dirname(fileURLToPath(import.meta.url))): string {
  for (let dir = from; ; dir = path.dirname(dir)) {
    const file = path.join(dir, "VERSION");
    if (existsSync(file)) return readFileSync(file, "utf8").split("\n")[0]!.trim();
    if (path.dirname(dir) === dir) return "0.0.0";
  }
}
