import { verifiedEffect } from "./metrics.js";
import { setTimeout as sleep } from "node:timers/promises";
import { z } from "zod";
import type { DriverRequests } from "../../driver.js";
import type { createProviders, Selector } from "./providers.js";

const label = z.string().trim().min(1).max(160).regex(/^[^\p{Cc}]+$/u);
export const objectiveInput = z.object({
  goal: z.string().trim().min(1).max(500),
  allowedLabels: z.array(label).min(1).max(64)
    .refine(labels => new Set(labels).size === labels.length, "Allowed labels must be unique"),
  until: label,
  undoLabel: label.optional(),
  taskId: z.string().regex(/^[a-zA-Z0-9_-]{1,64}$/).optional(),
  effects: z.array(z.object({ after: label, appears: label }).strict()).min(1).max(64).optional(),
  maxActions: z.number().int().min(1).max(30).default(12),
}).refine(input => !input.allowedLabels.includes(input.until), "The completion control cannot be an action")
  .refine(({ effects, allowedLabels, undoLabel }) => !effects ||
    (new Set(effects.map(e => e.after)).size === effects.length &&
     effects.every(e => e.after !== e.appears && e.after !== undoLabel && allowedLabels.includes(e.after))),
    "Every effect requires a unique allowed action and a different resulting label")
  .refine(input => !input.undoLabel || input.allowedLabels.includes(input.undoLabel), "Undo must be explicitly allowed");

type Providers = ReturnType<typeof createProviders>;
type Send = (cmd: Omit<DriverRequests["TCULiveRequest"][0], "app" | "session">) => Promise<DriverRequests["TCULiveRequest"][1]>;
type Pick = { route: "exact" | "local" | "remote" | "apple" | "planned"; index: number };
type Action = {
  label: string; route: Pick["route"]; elapsedMs: number; goalRevision?: number;
  effect?: string; recoveredAck?: boolean;
};

// Only a goal can change. App, deadline, action scope and success conditions are fixed.
export class Steering {
  revision = 0;
  locked = false;
  current = new AbortController();
  constructor(public goal: string) {}
  update(goal: string, expected: number) {
    if (this.locked || this.revision !== expected) return false;
    const parsed = objectiveInput.shape.goal.safeParse(goal);
    if (!parsed.success) return false;
    const previous = this.current;
    this.current = new AbortController();
    this.goal = parsed.data;
    this.revision++;
    previous.abort();
    return true;
  }
}

// Plans contain preferences, never actions or element IDs. Match only a single literal
// mention in the current choice set. For "Red" and "Red line" both match, so defer.
function mentioned(goal: string, label: string): boolean {
  const escaped = label.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`(?<![\\p{L}\\p{N}_])${escaped}(?![\\p{L}\\p{N}_])`, "iu").test(goal);
}

type Preferences = Promise<Set<string>>;

async function choose(providers: Providers, input: Parameters<Selector>[0], signal: AbortSignal, speculate: boolean,
                      preferences?: Preferences) {
  if (preferences && !input.image) {
    const matches = input.options.filter(label => mentioned(input.goal, label));
    if (matches.length === 1 && (await preferences).has(matches[0])) {
      signal.throwIfAborted();
      return { route: "planned", index: input.options.indexOf(matches[0]) } as const;
    }
  }
  const ask = async (route: "local" | "remote" | "apple"): Promise<Pick | null> => {
    signal.throwIfAborted();
    const selector = providers[route];
    if (!selector) return null;
    const { index, confidence } = await selector(input, signal);
    if (!Number.isInteger(index) || index < 0 || index >= input.options.length) return null;
    if (route === "local" && (confidence === undefined || !Number.isFinite(confidence) ||
        confidence < 0.9 || confidence > 1)) return null;
    return { route, index };
  };
  if (providers.apple) return await ask("local") ?? await ask("apple") ?? await ask("remote");
  if (!speculate || !providers.local || !providers.remote) return await ask("local") ?? await ask("remote");

  // Only this race produces a candidate. Neither branch has access to the command sender.
  // A failed or low-confidence result leaves the other branch eligible to answer.
  const pending = [ask("local"), ask("remote")].map(p => p.catch(() => null));
  return await Promise.race(pending) ?? (await Promise.all(pending)).find(p => p !== null) ?? null;
}

/** Indexes are relative to the permitted choices, never the full accessibility tree. */
export async function selectCurrent(providers: Providers, input: Parameters<Selector>[0],
                                    send: Send, revision: string, signal: AbortSignal,
                                    speculate = false, preferences?: Preferences): Promise<Pick | "changed" | null> {
  signal.throwIfAborted();
  if (!input.options.length) return null;
  if (input.options.length === 1) return { route: "exact", index: 0 };
  if (input.image) {
    // AX can publish a new set of controls before the next 15 fps window sample.
    // Let one frame arrive and invalidate mixed observations before sharing an image.
    await sleep(75, undefined, { signal });
    if ((await send({ operation: "changed", revision })).changed !== false) return "changed";
    signal.throwIfAborted();
  }
  const inference = new AbortController();
  const child = AbortSignal.any([inference.signal, signal]);
  let changed = false;
  const watch = async () => {
    while (!child.aborted) {
      try { await sleep(100, undefined, { signal: child }); } catch { return; }
      if ((await send({ operation: "changed", revision })).changed !== false) {
        changed = true;
        return;
      }
    }
  };
  const watcher = watch();
  let pick;
  try {
    const prediction = choose(providers, input, child, speculate, preferences);
    pick = await Promise.race([prediction, watcher.then(() => null)]);
  } finally {
    inference.abort();
    // A check that began before the predictor finished may have consumed the revision.
    await watcher;
  }
  signal.throwIfAborted();
  return changed ? "changed" : pick;
}

/** Drive a single existing lease. Its owner supplies the deadline and closes it on every outcome. */
export async function pursue(input: z.output<typeof objectiveInput>, providers: Providers, send: Send,
                             signal: AbortSignal, images: boolean, speculate = false, steering = new Steering(input.goal)) {
  const actions: Action[] = [];
  const effects = new Map(input.effects?.map(e => [e.after, e.appears]));
  let verifiedFrame: Awaited<ReturnType<Send>> | undefined;
  let preferenceRevision = 0;
  const visited = new Set<string>();
  let preferences: Preferences | undefined;
  const planning = new AbortController();
  let previous: string | undefined;
  // A recovery is limited to one explicit undo followed by the exact previous choice screen.
  let reversible: { fingerprint: string; rejected: string } | undefined;
  // Prefer the configured fallback, otherwise reuse the active selector.
  // Skip cached preferences so the reduced option set gets a fresh decision.
  const recoverySelector = providers.remote ? { remote: providers.remote, close() {} }
    : providers.apple || providers.local ? providers : undefined;
  let restoring = false;
  let usedUndo = false;
  let pending: string | undefined;
  let phase = "observe";
  let start = performance.now();
  try {
    // Bound retries independently of the action budget. A changing UI may repeatedly invalidate a prediction.
    const observationLimit = 20;
    let remaining = observationLimit;
    while (remaining-- > 0) {
      phase = "observe";
      signal.throwIfAborted();
      const { options, revision, fingerprint, image } = verifiedFrame ?? await send({ operation: "observe" });
      verifiedFrame = undefined;
      signal.throwIfAborted();
      if (!options || !revision || !fingerprint || (images && !image)) throw new Error("Incomplete frame");
      const counts = new Map<string, number>();
      for (const name of options) counts.set(name, (counts.get(name) ?? 0) + 1);
      if (restoring && counts.has(input.until)) break;
      if (counts.get(input.until) === 1) return { status: "completed", actions };
      if (counts.has(input.until) || input.allowedLabels.some(name => (counts.get(name) ?? 0) > 1)) break;
      let choices = input.allowedLabels.filter(name => counts.has(name));
      // Give a just-pressed control time to update. Never repeat an action on the old observation.
      if (previous === fingerprint || choices.length === 0) {
        await sleep(50, undefined, { signal });
        continue;
      }
      if (actions.length >= input.maxActions) break;
      const undo = !!input.undoLabel && choices.includes(input.undoLabel);
      if (restoring) {
        if (!reversible || fingerprint !== reversible.fingerprint || undo) break;
        const { rejected } = reversible;
        choices = choices.filter(choice => choice !== rejected);
        // Never promote the last remaining alternative to an automatic press.
        if (choices.length < 2) break;
      } else if (visited.has(fingerprint)) break;
      if (undo && (usedUndo || choices.length !== 1 || !reversible || !recoverySelector ||
          actions.length + 2 > input.maxActions)) break;
      const { goal, revision: goalRevision, current } = steering;
      if (preferenceRevision !== goalRevision) {
        preferences = undefined;
        preferenceRevision = goalRevision;
      }
      const decisionSignal = AbortSignal.any([signal, current.signal]);
      if (!preferences && providers.plan && !images && (!providers.apple || choices.length > 1)) {
        // Start while unambiguous navigation is running. Only task-supplied labels leave the host.
        const options = input.allowedLabels.filter(label => mentioned(goal, label));
        if (options.length >= 2) {
          const child = AbortSignal.any([decisionSignal, planning.signal, AbortSignal.timeout(2000)]);
          preferences = providers.plan({ goal, options }, child)
            .then(indices => new Set(indices.map(i => options[i])))
            .catch(() => new Set<string>());
        }
      }
      phase = "select";
      const selector = restoring && recoverySelector ? recoverySelector : providers;
      const pick = await selectCurrent(selector, {
        goal, options: choices, ...(images ? { image } : {}),
      }, send, revision, decisionSignal, speculate, restoring ? undefined : preferences).catch(error => {
        if (current.signal.aborted && !signal.aborted) return "changed" as const;
        throw error;
      });
      if (current.signal.aborted) continue;
      if (pick === "changed") continue;
      if (!pick) break;
      const target = choices[pick.index];
      signal.throwIfAborted();
      const expected = effects.get(target);
      // An already-visible marker cannot provide evidence of this action.
      if (expected && counts.has(expected)) break;
      steering.locked = true;
      phase = "press";
      pending = target;
      const ack = await send({ operation: "press", revision, label: target, index: options.indexOf(target) })
        .catch(() => undefined);
      if (ack?.rejectedBeforePress === true) {
        pending = undefined;
        steering.locked = false;
        continue;
      }
      const action: Action = { label: target, route: pick.route, elapsedMs: Math.round(performance.now() - start),
        ...(goalRevision > 0 && { goalRevision }) };
      if (ack) {
        pending = undefined;
        actions.push(action);
      }
      if (expected || !ack) {
        phase = "verify";
        // Without a receipt, only a new expected marker can reconcile delivery.
        // Read the same lease. Never dispatch a second press to test the first.
        const marker = expected ?? input.until;
        for (let i = 0; i < (expected ? observationLimit : 1); i++) {
          signal.throwIfAborted();
          if (i) await sleep(50, undefined, { signal });
          const next = await send({ operation: "observe" });
          signal.throwIfAborted();
          if (!next.options || !next.revision || !next.fingerprint || (images && !next.image)) break;
          const n = next.options.filter(label => label === marker).length;
          if (n > 1) break;
          if (n === 1 && next.fingerprint !== fingerprint && next.revision !== revision) {
            verifiedEffect(!ack);
            action.effect = marker;
            verifiedFrame = next;
            break;
          }
        }
        if (!verifiedFrame) {
          if (!ack) throw new Error("Unconfirmed effect");
          return { status: "needs_review", actions, missingEffect: marker };
        }
        if (!ack) {
          pending = undefined;
          action.recoveredAck = true;
          actions.push(action);
        }
      }
      steering.locked = false;
      start = performance.now();
      if (undo) {
        usedUndo = true;
        restoring = true;
      } else {
        restoring = false;
        reversible = choices.length > 1 && !usedUndo ? { fingerprint, rejected: target } : undefined;
      }
      visited.add(fingerprint);
      previous = fingerprint;
      remaining = observationLimit;
    }
    return { status: "needs_review", actions };
  } catch {
    if (pending) return { status: "uncertain", actions, pending, message: "Inspect the app before any further action." };
    return { status: "interrupted", actions, phase };
  } finally { steering.locked = true; planning.abort(); }
}
