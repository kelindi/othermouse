// `tcu turn-ended [payload] [--previous-notify <cmd…>]`. Prints nothing, always exits 0,
// never launches the driver.
import { spawn } from "node:child_process";
import { rpcCall } from "./framing.js";
import { ancestry, readRunRecords, type RunRecord } from "./host/control.js";
import { notifyDriverTurnEnded } from "./host/host.js";

const asObject = (s: string | undefined): Record<string, unknown> | null => {
  if (!s) return null;
  try {
    const v = JSON.parse(s);
    return v && typeof v === "object" && !Array.isArray(v) ? v : null;
  } catch {
    return null;
  }
};

/** Split argv into the JSON payload (Codex appends it last) and the wrapped previous notify command. */
export function parseTurnEndedArgs(argv: string[]): { payloadText?: string; previous: string[] } {
  const i = argv.indexOf("--previous-notify");
  const head = i < 0 ? argv : argv.slice(0, i);
  let previous = i < 0 ? [] : argv.slice(i + 1);
  let payloadText = head.find((a) => asObject(a));
  if (!payloadText && previous.length && asObject(previous.at(-1))) {
    payloadText = previous.at(-1);
    previous = previous.slice(0, -1);
  }
  return { payloadText, previous };
}

function readStdin(timeoutMs: number): Promise<string> {
  return new Promise((resolve) => {
    let data = "";
    const done = () => {
      clearTimeout(timer);
      process.stdin.pause();
      resolve(data);
    };
    const timer = setTimeout(done, timeoutMs);
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", (d) => (data += d));
    process.stdin.on("end", done);
    process.stdin.on("error", done);
  });
}

/**
 * Hosts to notify: walk our ancestors nearest-first (skipping pid 1 / launchd) and stop at the first one some
 * host also descends from — that is the harness process both of us run under.
 */
export function pickTargets(mine: { pid: number; comm: string }[], hosts: RunRecord[]): RunRecord[] {
  for (const a of mine) {
    if (a.pid <= 1 || /(^|\/)launchd$/.test(a.comm)) continue;
    const hits = hosts.filter((h) => h.ancestors.includes(a.pid));
    if (hits.length) return hits;
  }
  return [];
}

export async function turnEndedCli(argv: string[]): Promise<void> {
  const { payloadText: argPayload, previous } = parseTurnEndedArgs(argv);
  let payloadText = argPayload;
  try {
    if (!payloadText && !process.stdin.isTTY) payloadText = await readStdin(1000);
    const payload = asObject(payloadText) ?? {};
    const str = (v: unknown) => (typeof v === "string" && v ? v : undefined);
    const event = {
      hook_event_name: str(payload.hook_event_name) ?? str(payload.type) ?? "turn-ended",
      session_id: str(payload.session_id) ?? str(payload["thread-id"]),
      turn_id: str(payload.turn_id) ?? str(payload["turn-id"]),
    };
    const targets = pickTargets(ancestry(), readRunRecords());
    await Promise.all(targets.map(async (h) => {
      const res = (await rpcCall(h.controlSocket, "turnEnded", event, 1000).catch(() => null)) as { sessionId?: string; turnId?: string } | null;
      if (res?.sessionId && res.turnId) await notifyDriverTurnEnded({ sessionId: res.sessionId, turnId: res.turnId });
    }));
  } catch {}
  if (previous.length) {
    try {
      const child = spawn(previous[0]!, [...previous.slice(1), ...(argPayload ? [argPayload] : [])], { stdio: "ignore", detached: true });
      child.on("error", () => {});
      child.unref();
    } catch {}
  }
}
