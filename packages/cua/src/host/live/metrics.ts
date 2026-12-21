import { AsyncLocalStorage } from "node:async_hooks";
import type { Driver, DriverRequests, RequestOptions } from "../../driver.js";
import { createProviders } from "./providers.js";

type Live = DriverRequests["TCULiveRequest"];
type Phase = Live[0]["operation"] | "local" | "remote" | "plan";
type Stats = { calls: number; ms: number; failed: number };
type Run = {
  start: number;
  phases: Partial<Record<Phase, Stats>>;
  firstObservationMs?: number;
  firstAckMs?: number;
  firstVerifiedMs?: number;
  verifiedEffects: number;
  recoveredAcks: number;
  stalePresses: number;
  invalidations: number;
  displays?: Live[1]["displays"];
};
const active = new AsyncLocalStorage<Run>();
const elapsed = (start: number) => Math.round((performance.now() - start) * 100) / 100;

async function measure<T>(phase: Phase, fn: () => Promise<T>): Promise<T> {
  const run = active.getStore();
  if (!run) return fn();
  const bucket = run.phases[phase] ??= { calls: 0, ms: 0, failed: 0 };
  bucket.calls++;
  const start = performance.now();
  try { return await fn(); }
  catch (error) { bucket.failed++; throw error; }
  finally { bucket.ms += elapsed(start); }
}

// No goal, labels, timestamps, screenshots, credentials or provider replies in metrics.
// Counts include stale attempts and concurrent calls, so phase times may overlap.
export function trackedProviders(env?: NodeJS.ProcessEnv) {
  const providers = createProviders(env);
  for (const phase of ["local", "remote"] as const) {
    const select = providers[phase];
    if (select) providers[phase] = (input, signal) => measure(phase, () => select(input, signal));
  }
  const plan = providers.plan;
  if (plan) providers.plan = (input, signal) => measure("plan", () => plan(input, signal));
  return providers;
}

export function trackedDriver(driver: Driver, displays: boolean): Driver {
  return {
    async request(type: string, req: unknown, opts?: RequestOptions): Promise<any> {
      const run = active.getStore();
      if (!run || type !== "TCULiveRequest") return driver.request(type, req, opts);
      const input = req as Live[0];
      const phase = input.operation;
      const command = displays && phase === "observe" ? { ...input, displayContext: true } : input;
      const result = await measure(phase, () => driver.request("TCULiveRequest", command, opts));
      if (phase === "observe") {
        run.firstObservationMs ??= elapsed(run.start);
        if (displays) run.displays = result.displays;
      }
      if (phase === "changed" && result.changed) run.invalidations++;
      if (phase === "press" || phase === "advance") {
        if (result.rejectedBeforePress) run.stalePresses++;
        else run.firstAckMs ??= elapsed(run.start);
      }
      return result;
    },
  };
}

export function verifiedEffect(recovered: boolean) {
  const run = active.getStore();
  if (!run) return;
  run.firstVerifiedMs ??= elapsed(run.start);
  run.verifiedEffects++;
  if (recovered) run.recoveredAcks++;
}

export async function trackLive<T>(fn: () => Promise<T>, metrics: boolean) {
  const run: Run = { start: performance.now(), phases: {}, verifiedEffects: 0, recoveredAcks: 0, stalePresses: 0, invalidations: 0 };
  const result = await active.run(run, fn);
  const { start, displays, ...stats } = run;
  return { ...result, ...(metrics && { metrics: structuredClone({ ...stats, wallMs: elapsed(start) }) }),
    ...(displays && { displays }) };
}
