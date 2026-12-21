import { randomUUID } from "node:crypto";
import { setTimeout as sleep } from "node:timers/promises";
import { z } from "zod";
import type { Driver, DriverRequests } from "../../driver.js";
import type { ExecContext } from "../../desktop.js";
import { appleOnly, onDeviceApps } from "./settings.js";
import { createProviders } from "./providers.js";

import { withLiveMemory } from "./memory.js";
import { objectiveInput, pursue, selectCurrent, Steering } from "./objective.js";

export const liveInput = z.object({
  steps: z.array(z.object({
    goal: z.string().trim().min(1).max(500),
    choices: z.array(z.string().trim().min(1).max(160)).min(1).max(16)
      .refine(labels => new Set(labels).size === labels.length, "Choices must be unique"),
  }).strict()).min(1).max(30),
  images: z.boolean().optional(),
  timeoutMs: z.number().int().min(100).max(25000).optional(),
});
type Command = DriverRequests["TCULiveRequest"][0];
type Action = { label: string; route: "exact" | "local" | "remote" | "apple" | "planned"; elapsedMs: number };
export const goalInput = objectiveInput.safeExtend({
  images: liveInput.shape.images, timeoutMs: liveInput.shape.timeoutMs,
});

export class LiveController {
  private readonly apps: Set<string>;
  private readonly active = new Map<ExecContext, Set<AbortController>>();
  private readonly goals = new Map<Steering, { ctx: ExecContext; bundle: string }>();

  steer(turn: ExecContext["turn"], execId: string, bundle: string, goal: string, expectedRevision: number): boolean {
    const matches = [...this.goals].filter(([, run]) => run.bundle === bundle && run.ctx.execId === execId &&
      run.ctx.turn.sessionId === turn.sessionId && run.ctx.turn.turnId === turn.turnId);
    return matches.length === 1 && matches[0][0].update(goal, expectedRevision);
  }

  constructor(private readonly driver: Driver, private readonly env = process.env,
              private readonly factory = createProviders) {
    this.apps = new Set(env.TCU_LIVE_APPS?.split(",").map(s => s.trim()).filter(Boolean));
  }
  get enabled() { return this.apps.size > 0 || onDeviceApps(this.env).length > 0; }

  get previewsEnabled() {
    return this.apps.size > 0 && this.env.TCU_LIVE_DISPLAYS === "1" && this.env.TCU_LIVE_IMAGES === "1";
  }

  async preview(bundle: string, app: string, ctx: ExecContext) {
    if (!this.previewsEnabled || !this.apps.has(bundle)) throw new Error("Display previews disabled for this app.");
    const session = randomUUID();
    const turn = { session_id: ctx.turn.sessionId, turn_id: ctx.turn.turnId, call_id: ctx.execId };
    const cancel = new AbortController();
    const runs = this.active.get(ctx) ?? new Set<AbortController>();
    runs.add(cancel);
    this.active.set(ctx, runs);
    const signal = AbortSignal.any([ctx.signal, cancel.signal, AbortSignal.timeout(6000)]);
    const opts = { turn, signal, timeoutMs: 4000 };
    try {
      await this.driver.request("TCULiveRequest", { operation: "begin", session, app, images: true }, opts);
      signal.throwIfAborted();
      const { previews } = await this.driver.request("TCULiveRequest",
        { operation: "observe", session, app, previews: true }, opts);
      signal.throwIfAborted();
      if (!previews?.length || previews.length > 8) throw new Error("Display previews unavailable.");
      return previews;
    } finally {
      runs.delete(cancel);
      if (!runs.size) this.active.delete(ctx);
      await this.driver.request("TCULiveCloseRequest", { session }, { turn, timeoutMs: 1500 }).catch(() => {});
    }
  }

  stop(turn: ExecContext["turn"], execId?: string) {
    for (const [ctx, runs] of this.active) {
      if (ctx.turn.sessionId === turn.sessionId && ctx.turn.turnId === turn.turnId &&
          (execId === undefined || execId === ctx.execId)) for (const controller of runs) controller.abort();
    }
  }

  async run(input: unknown, bundle: string, ctx: ExecContext, app = bundle) {
    const local = onDeviceApps(this.env).includes(bundle);
    const env: NodeJS.ProcessEnv = local ? appleOnly : this.env;
    if (!local && !this.apps.has(bundle)) throw new Error("Live mode is disabled for this app.");
    const hasSteps = typeof input === "object" && input !== null && "steps" in input;
    if (hasSteps && ("goal" in input || "allowedLabels" in input || "until" in input || "undoLabel" in input ||
        "taskId" in input || "effects" in input))
      throw new Error("Supply either steps or one goal.");
    const plan = hasSteps ? liveInput.parse(input) : goalInput.parse(input);
    const { images = false, timeoutMs = 20000 } = plan;
    const nativeButtons = !images && env.TCU_LIVE_NATIVE === "1";
    const speculate = env.TCU_LIVE_SPECULATE === "1";
    if (images && env.TCU_LIVE_IMAGES !== "1") throw new Error("Live window images are disabled.");
    const apple = env.TCU_LIVE_PROVIDER === "apple";
    if (images && apple && !env.TCU_LIVE_FALLBACK) throw new Error("Apple live selection supports labels only.");
    const providers = this.factory(env);
    const session = randomUUID();
    const turn = { session_id: ctx.turn.sessionId, turn_id: ctx.turn.turnId, call_id: ctx.execId };
    const controller = new AbortController();
    const runs = this.active.get(ctx) ?? new Set<AbortController>();
    runs.add(controller);
    this.active.set(ctx, runs);
    const deadline = performance.now() + timeoutMs;
    const signal = AbortSignal.any([ctx.signal, controller.signal, AbortSignal.timeout(timeoutMs)]);
    const send = (cmd: Omit<Command, "app" | "session">) => {
      signal.throwIfAborted();
      // Recheck after inference and before dispatch, including while a session is active.
      if (local && !onDeviceApps(this.env).includes(bundle)) throw new Error("On-device actions disabled for this app.");
      const remaining = Math.floor(deadline - performance.now());
      if (remaining <= 0) throw new Error("Live deadline reached");
      return this.driver.request("TCULiveRequest", { ...cmd, app, session },
        { turn, timeoutMs: Math.min(4000, remaining), signal });
    };
    if (apple && !images) {
      providers.apple = async ({ goal, options }, child) => {
        child.throwIfAborted();
        const { selected } = await send({ operation: "appleChoice", goal, options });
        child.throwIfAborted();
        return { index: selected?.length === 1 ? options.indexOf(selected[0]) : -1 };
      };
      if (env.TCU_LIVE_PLAN === "1") providers.plan = async ({ goal, options }, child) => {
        child.throwIfAborted();
        const { selected } = await send({ operation: "applePlan", goal, options });
        child.throwIfAborted();
        return (selected ?? []).map(label => options.indexOf(label)).filter(index => index >= 0);
      };
    }
    const actions: Action[] = [];
    let pending: string | undefined;
    let previous: string | undefined;
    let phase = "begin";
    try {
      await send({ operation: "begin", images, nativeButtons });
      if (!("steps" in plan)) {
        const steering = new Steering(plan.goal);
        if (!plan.taskId) this.goals.set(steering, { ctx, bundle });
        try {
          return await withLiveMemory(env, JSON.stringify([ctx.turn.sessionId, bundle, app]), plan.taskId, plan, send,
            scopedSend => pursue(plan, providers, scopedSend, signal, images, speculate, steering));
        } finally {
          this.goals.delete(steering);
        }
      }
      const { steps } = plan;
      for (const { goal, choices } of steps) {
        const start = performance.now();
        for (;;) {
          if (nativeButtons && choices.length === 1) {
            phase = "advance";
            pending = choices[0];
            const ack = await send({ operation: "advance", label: pending });
            if (ack.rejectedBeforePress === true) { pending = undefined; continue; }
            if (!ack.fingerprint) throw new Error("Missing native press acknowledgement");
            previous = ack.fingerprint;
            actions.push({ label: choices[0], route: "exact", elapsedMs: Math.round(performance.now() - start) });
            pending = undefined;
            break;
          }
          phase = "observe";
          const { options, revision, fingerprint, image } = await send({ operation: "observe" });
          signal.throwIfAborted();
          if (!options || !revision || !fingerprint || (images && !image)) throw new Error("Incomplete frame");
          // Acknowledgement alone does not establish that an app advanced.
          if (previous === fingerprint || choices.some(label => options.filter(o => o === label).length !== 1)) {
            await sleep(50, undefined, { signal });
            continue;
          }
          phase = "select";
          const pick = await selectCurrent(providers, { goal, options: choices, ...(images ? { image } : {}) },
            send, revision, signal, speculate);
          if (pick === "changed") continue;
          if (!pick || !choices[pick.index]) return { status: "needs_review", actions };
          const label = choices[pick.index]!;
          signal.throwIfAborted();
          phase = "press";
          pending = label;
          const ack = await send({ operation: "press", revision, label, index: options.indexOf(label) });
          pending = undefined;
          if (ack.rejectedBeforePress === true) continue;
          actions.push({ label, route: pick.route, elapsedMs: Math.round(performance.now() - start) });
          previous = fingerprint;
          break;
        }
      }
      return { status: "dispatched", actions };
    } catch {
      if (pending) return { status: "uncertain", actions, pending, message: "Inspect the app before any further action." };
      return { status: "interrupted", actions, phase };
    } finally {
      providers.close();
      runs.delete(controller);
      if (!runs.size) this.active.delete(ctx);
      await this.driver.request("TCULiveCloseRequest", { session }, { turn, timeoutMs: 1500 }).catch(() => {});
    }
  }
}
