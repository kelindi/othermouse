// Computer History on the host side: event digests, the pluggable summarizer runner that turns
// recorder segments into Markdown memories, and memory search. The driver records; this file only reads
// segments and writes `<TCU_HOME>/history/memories/*.md`.
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { accessSync, constants, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, unlinkSync, writeFileSync, openSync, closeSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const tcuHome = (env: NodeJS.ProcessEnv = process.env) => env.TCU_HOME || path.join(os.homedir(), ".tcu");
export const historyRoot = (env: NodeJS.ProcessEnv = process.env) => path.join(tcuHome(env), "history");
export const memoriesDir = (root: string) => path.join(root, "memories");

export interface EventRecord {
  id: string; timestamp: string; kind: "app" | "window" | "mouse" | "keyboard" | "selection" | "ax" | "diagnostic";
  app?: { bundleID?: string; name?: string; pid?: number };
  window?: { title?: string; url?: string };
  mouse?: { button: string; clickCount: number; x: number; y: number };
  keyboard?: { shortcut?: string; text?: string };
  selection?: { text: string };
  ax?: { focusedRole?: string; text: string };
  diagnostic?: { message: string };
}

interface SegmentMetadata { segmentID: string; startedAt: string; endedAt?: string; eventCount: number }

// ---- digest ----

const pad = (n: number) => String(n).padStart(2, "0");
const clock = (iso: string) => { const d = new Date(iso); return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`; };
/** Local `YYYY-MM-DDTHH-MM-SS`, the prefix of segment and memory names. */
export const stamp = (d: Date) => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}-${pad(d.getMinutes())}-${pad(d.getSeconds())}`;
const cut = (s: string, n: number) => (s.length > n ? `${s.slice(0, n)}…` : s);

export function readEvents(file: string): EventRecord[] {
  if (!existsSync(file)) return [];
  return readFileSync(file, "utf8").split("\n").filter(Boolean).flatMap((line) => {
    try { return [JSON.parse(line) as EventRecord]; } catch { return []; }
  });
}

/** One line per event, with a context line whenever the app or window changes. Capped at `maxChars`. */
export function digest(events: EventRecord[], maxChars = 60_000): string {
  const out: string[] = [];
  let size = 0;
  let context = "";
  for (const [i, e] of events.entries()) {
    const lines: string[] = [];
    const ctx = [e.app?.name ?? e.app?.bundleID, e.window?.title && `"${e.window.title}"`, e.window?.url && `<${e.window.url}>`].filter(Boolean).join(" ");
    if (ctx && ctx !== context) { context = ctx; lines.push(`${clock(e.timestamp)} == ${ctx}`); }
    const t = clock(e.timestamp);
    if (e.kind === "mouse" && e.mouse) lines.push(`${t} click ${e.mouse.button}${e.mouse.clickCount > 1 ? ` x${e.mouse.clickCount}` : ""}`);
    if (e.kind === "keyboard" && e.keyboard?.shortcut) lines.push(`${t} key ${e.keyboard.shortcut}`);
    if (e.kind === "keyboard" && e.keyboard?.text) lines.push(`${t} typed ${JSON.stringify(cut(e.keyboard.text, 500))}`);
    if (e.kind === "selection" && e.selection) lines.push(`${t} selected ${JSON.stringify(cut(e.selection.text, 500))}`);
    if (e.kind === "ax" && e.ax) {
      lines.push(`${t} screen text${e.ax.focusedRole ? ` (focus: ${e.ax.focusedRole})` : ""}:`);
      for (const l of cut(e.ax.text, 1500).split("\n")) lines.push(`    | ${l}`);
    }
    if (e.kind === "diagnostic" && e.diagnostic) lines.push(`${t} note ${e.diagnostic.message}`);
    const chunk = lines.join("\n");
    if (size + chunk.length > maxChars) { out.push(`… ${events.length - i} more events omitted`); break; }
    if (chunk) { out.push(chunk); size += chunk.length + 1; }
  }
  return out.join("\n");
}

// ---- summarizer command ----

function onPath(cmd: string, env: NodeJS.ProcessEnv): boolean {
  return (env.PATH ?? "").split(path.delimiter).some((dir) => {
    try { accessSync(path.join(dir, cmd), constants.X_OK); return true; } catch { return false; }
  });
}

/**
 * `$TCU_HISTORY_SUMMARIZER` (a shell command; `off` disables), else the first agent CLI found on PATH, run
 * with no tools so recorded content cannot make it act. The prompt arrives on stdin; the memory is stdout.
 */
export function summarizerCommand(env: NodeJS.ProcessEnv = process.env): string | null {
  const set = env.TCU_HISTORY_SUMMARIZER?.trim();
  if (set) return set === "off" || set === "none" ? null : set;
  if (onPath("claude", env)) return `claude -p --tools "" --strict-mcp-config --no-session-persistence`;
  if (onPath("codex", env)) return "codex exec --ephemeral --skip-git-repo-check --sandbox read-only --color never -";
  if (onPath("opencode", env)) return `opencode run --pure "$(cat)"`;
  return null;
}

export type Runner = (command: string, input: string) => Promise<string>;

/** Runs `command` through /bin/sh in an empty temp directory with `input` on stdin. */
export const runCommand: Runner = (command, input) => new Promise((resolve, reject) => {
  const cwd = mkdtempSync(path.join(os.tmpdir(), "tcu-summarizer-"));
  const child = spawn("/bin/sh", ["-c", command], { cwd, stdio: ["pipe", "pipe", "pipe"] });
  let stdout = "", stderr = "";
  const timer = setTimeout(() => child.kill("SIGTERM"), 10 * 60_000);
  child.stdout.on("data", (d) => { stdout += d; });
  child.stderr.on("data", (d) => { stderr += d; });
  child.on("error", reject);
  child.on("close", (code) => {
    clearTimeout(timer);
    rmSync(cwd, { recursive: true, force: true });
    if (code === 0 && stdout.trim()) resolve(stdout);
    else reject(new Error(`summarizer exited ${code}: ${cut(stderr.trim(), 300)}`));
  });
  child.stdin.on("error", () => {});
  child.stdin.end(input);
});

export function summarizerPrompt(): string {
  for (const rel of ["./summarizer.md", "../../../src/extras/history/summarizer.md"]) {
    const file = fileURLToPath(new URL(rel, import.meta.url));
    if (existsSync(file)) return readFileSync(file, "utf8");
  }
  throw new Error("summarizer.md not found");
}

// ---- memory files ----

export interface Frontmatter { [key: string]: string }

/** Splits `---` YAML frontmatter (flat `key: value` lines only) from the body. */
export function splitFrontmatter(text: string): { fields: Frontmatter; lines: string[]; body: string } {
  const t = text.replace(/^\s*```(?:markdown|md)?\n([\s\S]*?)\n```\s*$/, "$1").trim();
  const m = /^---\n([\s\S]*?)\n---\n?([\s\S]*)$/.exec(t);
  if (!m) return { fields: {}, lines: [], body: t };
  const lines = m[1]!.split("\n").filter((l) => l.trim());
  const fields: Frontmatter = {};
  for (const l of lines) {
    const i = l.indexOf(":");
    if (i > 0) fields[l.slice(0, i).trim()] = l.slice(i + 1).trim().replace(/^["']|["']$/g, "");
  }
  return { fields, lines, body: m[2]!.trim() };
}

const slugify = (s: string) => s.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 48).replace(/-+$/, "") || "activity";

export interface WriteMemoryInput { root: string; kind: "10min" | "6h"; start: Date; end: Date; sources: string[]; output: string; generator: string }

/** `memories/<YYYY-MM-DDTHH-MM-SS>-<4 hex>-{10min|6h}-<slug>.md`, our frontmatter first, then the model's. */
export function writeMemory(m: WriteMemoryInput): string {
  const { fields, lines, body } = splitFrontmatter(m.output);
  const title = fields.title || /^#+\s*(.+)$/m.exec(body)?.[1] || "Activity";
  const ours: Record<string, string> = {
    kind: m.kind, start: m.start.toISOString(), end: m.end.toISOString(),
    sources: JSON.stringify(m.sources), generated_at: new Date().toISOString(), generator: m.generator,
  };
  const theirs = lines.filter((l) => !(l.slice(0, l.indexOf(":")).trim() in ours));
  if (!fields.title) theirs.unshift(`title: ${JSON.stringify(title)}`);
  const text = ["---", ...Object.entries(ours).map(([k, v]) => `${k}: ${v}`), ...theirs, "---", "", body, ""].join("\n");
  const dir = memoriesDir(m.root);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const file = path.join(dir, `${stamp(m.start)}-${randomBytes(2).toString("hex")}-${m.kind}-${slugify(title)}.md`);
  writeFileSync(file, text, { mode: 0o600 });
  return file;
}

function listMemories(root: string): string[] {
  try { return readdirSync(memoriesDir(root)).filter((f) => f.endsWith(".md")).sort(); } catch { return []; }
}

// ---- pending work ----

interface Failure { count: number; retryAt: number }
const failures = new Map<string, Failure>();
const SEGMENT_MS = 10 * 60_000;
const WINDOW_MS = 6 * 3600_000;

function segments(root: string, since: Date): { dir: string; meta: SegmentMetadata }[] {
  const base = path.join(root, "segments");
  const firstDay = stamp(since).slice(0, 10);
  let days: string[] = [];
  try { days = readdirSync(base).filter((d) => d >= firstDay).sort(); } catch { return []; }
  return days.flatMap((day) => {
    let ids: string[] = [];
    try { ids = readdirSync(path.join(base, day)).sort(); } catch { return []; }
    return ids.flatMap((id) => {
      const dir = path.join(base, day, id);
      try { return [{ dir, meta: JSON.parse(readFileSync(path.join(dir, "metadata.json"), "utf8")) as SegmentMetadata }]; } catch { return []; }
    });
  });
}

/** One summarizer pass at a time per TCU_HOME, across processes. */
function withLock<T>(root: string, fn: () => Promise<T>): Promise<T | undefined> {
  mkdirSync(root, { recursive: true, mode: 0o700 });
  const lock = path.join(root, "summarizer.lock");
  const take = () => { const fd = openSync(lock, "wx", 0o600); writeFileSync(fd, String(process.pid)); closeSync(fd); };
  try { take(); } catch {
    const pid = Number(readFileSync(lock, "utf8"));
    let alive = false;
    try { process.kill(pid, 0); alive = true; } catch { /* stale */ }
    if (alive) return Promise.resolve(undefined);
    try { unlinkSync(lock); take(); } catch { return Promise.resolve(undefined); }
  }
  return fn().finally(() => { try { unlinkSync(lock); } catch { /* gone */ } });
}

export interface SummarizeOptions {
  root?: string; now?: Date; command?: string | null; runner?: Runner; log?: (msg: string) => void;
}

/**
 * Writes a 10-minute memory for every closed, non-empty segment without one, then a 6-hour memory for every
 * finished 00/06/12/18 h window whose 10-minute memories are all written. Returns the files written.
 */
export async function summarizePending(o: SummarizeOptions = {}): Promise<string[]> {
  const root = o.root ?? historyRoot();
  const command = o.command === undefined ? summarizerCommand() : o.command;
  if (!command) return [];
  const now = o.now ?? new Date();
  const run = o.runner ?? runCommand;
  const log = o.log ?? (() => {});
  const generator = path.basename(command.trim().split(/\s+/)[0]!.replace(/^["']|["']$/g, ""));
  const since = new Date(now.getTime() - 48 * 3600_000); // how far back to look for unsummarized work
  const written: string[] = [];

  const attempt = async (key: string, fn: () => Promise<string>) => {
    const f = failures.get(key);
    if (f && (f.count >= 3 || f.retryAt > now.getTime())) return false;
    try { written.push(await fn()); failures.delete(key); return true; } catch (err) {
      failures.set(key, { count: (f?.count ?? 0) + 1, retryAt: now.getTime() + 30 * 60_000 });
      log(`computer history: ${key}: ${err instanceof Error ? err.message : String(err)}`);
      return false;
    }
  };

  await withLock(root, async () => {
    const prompt = summarizerPrompt();
    const pending = new Set<string>();
    for (const { dir, meta } of segments(root, since)) {
      const start = new Date(meta.startedAt);
      const closed = meta.endedAt !== undefined || now.getTime() - start.getTime() > SEGMENT_MS + 60_000;
      const prefix = meta.segmentID.slice(0, 19);
      if (!closed || meta.eventCount === 0 || start < since) continue;
      if (listMemories(root).some((f) => f.startsWith(prefix) && f.includes("-10min-"))) continue;
      const end = new Date(meta.endedAt ?? start.getTime() + SEGMENT_MS);
      const events = readEvents(path.join(dir, "events.jsonl"));
      if (!events.length) continue;
      const input = `${prompt}\n\n# Recording\n\nWindow: 10 minutes, ${clock(start.toISOString())}–${clock(end.toISOString())} local time.\n\n<observed_events>\n${digest(events)}\n</observed_events>\n`;
      const ok = await attempt(meta.segmentID, async () =>
        writeMemory({ root, kind: "10min", start, end, sources: [meta.segmentID], output: await run(command, input), generator }));
      if (!ok) pending.add(prefix);
    }

    // 6-hour windows aligned to local 00, 06, 12 and 18 h.
    const first = new Date(since); first.setMinutes(0, 0, 0); first.setHours(Math.floor(first.getHours() / 6) * 6);
    for (let w = first; w.getTime() + WINDOW_MS <= now.getTime(); w = new Date(w.getTime() + WINDOW_MS)) {
      const wEnd = new Date(w.getTime() + WINDOW_MS);
      const memories = listMemories(root);
      if (memories.some((f) => f.startsWith(stamp(w)) && f.includes("-6h-"))) continue;
      const inside = memories.filter((f) => f.includes("-10min-")).flatMap((f) => {
        const { fields, body } = splitFrontmatter(readFileSync(path.join(memoriesDir(root), f), "utf8"));
        const s = new Date(fields.start ?? "");
        return s >= w && s < wEnd ? [{ f, title: fields.title ?? "", body }] : [];
      });
      const unsummarized = segments(root, w).some(({ meta }) => {
        const s = new Date(meta.startedAt);
        return s >= w && s < wEnd && meta.eventCount > 0 && !memories.some((f) => f.startsWith(meta.segmentID.slice(0, 19)) && f.includes("-10min-"));
      });
      if (!inside.length || unsummarized) continue;
      const input = `${prompt}\n\n# Earlier memories\n\nWindow: 6 hours starting ${w.toISOString()}.\n\n<earlier_memories>\n${inside
        .map((m) => `### ${m.title} (${m.f})\n${m.body}`).join("\n\n")}\n</earlier_memories>\n`;
      await attempt(`6h:${stamp(w)}`, async () =>
        writeMemory({ root, kind: "6h", start: w, end: wEnd, sources: inside.map((m) => m.f), output: await run(command, input), generator }));
    }
  });
  return written;
}

// ---- search ----

export interface MemoryHit { path: string; kind?: string; title?: string; start?: string; end?: string; content: string }

/** Memories whose text contains every whitespace-separated term of `query` (case-insensitive), newest first. */
export function searchMemories(o: { root?: string; query: string; from?: string; to?: string; limit?: number }): MemoryHit[] {
  const root = o.root ?? historyRoot();
  const terms = o.query.toLowerCase().split(/\s+/).filter(Boolean);
  const from = o.from ? new Date(o.from).getTime() : -Infinity;
  const to = o.to ? new Date(o.to).getTime() : Infinity;
  const hits: MemoryHit[] = [];
  for (const f of listMemories(root).reverse()) {
    const file = path.join(memoriesDir(root), f);
    const text = readFileSync(file, "utf8");
    const { fields, body } = splitFrontmatter(text);
    const s = new Date(fields.start ?? NaN).getTime(), e = new Date(fields.end ?? fields.start ?? NaN).getTime();
    if (!Number.isNaN(s) && (e < from || s > to)) continue;
    const lower = text.toLowerCase();
    if (!terms.every((t) => lower.includes(t))) continue;
    hits.push({ path: file, kind: fields.kind, title: fields.title, start: fields.start, end: fields.end, content: cut(body, 4000) });
    if (hits.length >= (o.limit ?? 10)) break;
  }
  return hits;
}
