import { createHash } from "node:crypto";
import { lstatSync, mkdirSync } from "node:fs";
import { createRequire } from "node:module";
import { isAbsolute, join } from "node:path";
import type { DatabaseSync } from "node:sqlite";
import type { pursue } from "./objective.js";

type Send = Parameters<typeof pursue>[2];
type Plan = {
  goal: string; allowedLabels: string[]; until: string; maxActions: number;
  effects?: { after: string; appears: string }[]; undoLabel?: string;
};
type Progress = {
  window?: number;
  screen?: string;
  pending?: { label: string; fingerprint: string; revision: string };
  presses: string[];
  undoUsed?: boolean;
  completed?: boolean;
};
type Entry = { digest: string; version: number; data: string };
const hash = (value: unknown) => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const idPattern = /^[a-zA-Z0-9_-]{1,64}$/;

// This is a host-side queue. Listing a task never gives permission to run it.
// SQLite is loaded only for an explicitly configured task.
export class LiveMemory {
  private readonly db: DatabaseSync;
  private readonly scope: string;
  constructor(directory: string, scope: string) {
    if (!isAbsolute(directory) || !scope) throw Error("An absolute private memory directory and scope are required");
    mkdirSync(directory, { mode: 0o700, recursive: true });
    const stat = lstatSync(directory);
    if (!stat.isDirectory() || stat.uid !== process.getuid?.() || (stat.mode & 0o077))
      throw Error("Live memory requires an owner-only directory");
    const { DatabaseSync } = createRequire(import.meta.url)("node:sqlite") as typeof import("node:sqlite");
    this.scope = hash(scope);
    this.db = new DatabaseSync(join(directory, "live-v1.sqlite"));
    try {
      this.db.exec(`PRAGMA busy_timeout=500;
        PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS tasks(
          scope TEXT, id TEXT, digest TEXT, data TEXT, version INTEGER DEFAULT 0,
          priority INTEGER, note TEXT DEFAULT '', state TEXT DEFAULT 'queued', UNIQUE(scope,id)
        )`);
    } catch (error) { this.db.close(); throw error; }
  }

  close() { this.db.close(); }

  enqueue(id: string, plan: Plan, priority = 0) {
    if (!idPattern.test(id) || !Number.isSafeInteger(priority)) throw Error("Invalid live task ID or priority");
    // Canonicalize object keys, but retain label order and every execution option.
    const digest = hash(Object.entries(plan).sort(([a], [b]) => a.localeCompare(b)));
    this.db.prepare("INSERT OR IGNORE INTO tasks(scope,id,digest,data,priority) VALUES(?,?,?,?,?)")
      .run(this.scope, id, digest, JSON.stringify({ presses: [] }), priority);
    const row = this.db.prepare("SELECT digest,version,data FROM tasks WHERE scope=? AND id=?")
      .get(this.scope, id) as Entry;
    if (row.digest !== digest) throw Error("Live task ID is bound to a different goal or configuration");
    return row;
  }

  list() {
    return this.db.prepare("SELECT id,priority,state,note FROM tasks WHERE scope=? ORDER BY priority DESC,rowid")
      .all(this.scope);
  }

  note(id: string, text: string) {
    if (text.length > 2048) throw Error("Task note too long");
    if (!this.db.prepare("UPDATE tasks SET note=? WHERE scope=? AND id=?").run(text, this.scope, id).changes)
      throw Error("Unknown task");
  }

  // A concurrent resume fences the older writer before it can dispatch a press.
  save(id: string, version: number, progress: Progress) {
    const state = progress.completed ? "completed" : progress.pending ? "unverified" : "paused";
    const result = this.db.prepare("UPDATE tasks SET data=?,state=?,version=version+1 WHERE scope=? AND id=? AND version=?")
      .run(JSON.stringify(progress), state, this.scope, id, version);
    if (!result.changes) throw Error("Live task changed in another run");
  }
}

export async function withLiveMemory<T extends { status: string; actions: unknown[] }>(
  env: NodeJS.ProcessEnv, scope: string, taskId: string | undefined, plan: Plan, send: Send, run: (send: Send) => Promise<T>,
) {
  if (taskId === undefined) return run(send);
  if (!env.TCU_LIVE_MEMORY_DIR) throw Error("Task checkpoints require TCU_LIVE_MEMORY_DIR");
  const store = new LiveMemory(env.TCU_LIVE_MEMORY_DIR, scope);
  try {
    const entry = store.enqueue(taskId, plan);
    const progress: Progress = JSON.parse(entry.data);
    let version = entry.version;
    const save = () => { store.save(taskId, version, progress); version++; };
    const prior = new Set(progress.presses);
    const resuming = progress.screen !== undefined;
    let initial = true;
    let blocked = false;
    let terminal = false;
    let current: { fingerprint: string; revision: string; options: string[] } | undefined;
    const stop = (): never => {
      blocked = true;
      throw Error("Inspect the current window before continuing this task");
    };
    const tracked: Send = async command => {
      if (blocked || command.operation === "advance") return stop();
      if (command.operation === "observe") {
        const frame = await send(command);
        const { fingerprint, revision, windowID, options } = frame;
        if (!fingerprint || !revision || windowID === undefined || !options) return stop();
        const screen = hash([windowID, fingerprint, options]);
        const unique = (value: string) => options.filter(label => label === value).length === 1;
        terminal = unique(plan.until);
        // Never infer success from a changed fingerprint alone. Only a declared
        // postcondition or terminal marker can discharge a pending operation.
        if (progress.window !== undefined && progress.window !== windowID) return stop();
        progress.window = windowID;
        if (progress.completed && !terminal) return stop();
        const expected = plan.effects?.find(e => hash(e.after) === progress.pending?.label)?.appears;
        const verified = progress.pending && unique(expected ?? plan.until) &&
          progress.pending.fingerprint !== hash(fingerprint) && progress.pending.revision !== hash(revision);
        if (initial && resuming) {
          if (!terminal && progress.undoUsed) return stop();
          if (progress.pending ? !verified : !terminal && progress.screen !== screen) return stop();
        }
        current = { revision, options, fingerprint };
        if (verified) progress.pending = undefined;
        if (progress.screen !== screen || initial) {
          progress.screen = screen;
          save();
        }
        initial = false;
        return frame;
      }
      if (command.operation !== "press") return send(command);
      const label = command.label;
      if (!current || !label || command.revision !== current.revision || current.options[command.index ?? -1] !== label ||
          terminal || prior.has(hash(label)) || progress.presses.length >= plan.maxActions) return stop();
      const before = progress.pending;
      const undo = progress.undoUsed;
      progress.pending = { label: hash(label), fingerprint: hash(current.fingerprint), revision: hash(current.revision) };
      progress.presses.push(progress.pending.label);
      if (label === plan.undoLabel) progress.undoUsed = true;
      current = undefined;
      save(); // Commit the intent before calling the driver, even if the process subsequently dies.
      const reply = await send(command);
      if (reply.rejectedBeforePress) {
        progress.pending = before;
        progress.undoUsed = undo;
        progress.presses.pop();
        save();
      }
      return reply;
    };
    const result = await run(tracked);
    if (blocked) return { status: "needs_review", actions: result.actions, message: "Inspect the task checkpoint and current window." };
    if (result.status === "completed" && terminal) {
      progress.completed = true;
      save();
    }
    return result;
  } finally { store.close(); }
}
