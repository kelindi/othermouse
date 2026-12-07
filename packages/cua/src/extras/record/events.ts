// Reading Record & Replay recordings: `events.jsonl` lines and a compact digest of them for prompts.
import { existsSync, readFileSync } from "node:fs";
import { SWIFT_EPOCH_OFFSET } from "../messages/shared.js";

/** Session status dates (seconds since 2001) → ISO-8601, recursively. */
export function isoDates<T>(value: T): T {
  if (Array.isArray(value)) return value.map(isoDates) as T;
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([k, v]) =>
      [k, typeof v === "number" && (k === "startedAt" || k === "endedAt") ? new Date((v + SWIFT_EPOCH_OFFSET) * 1000).toISOString() : isoDates(v)])) as T;
  }
  return value;
}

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

const pad = (n: number) => String(n).padStart(2, "0");
const clock = (iso: string) => { const d = new Date(iso); return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`; };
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
