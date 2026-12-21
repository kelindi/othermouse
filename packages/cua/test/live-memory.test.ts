import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it } from "vitest";
import { LiveMemory, withLiveMemory } from "../src/host/live/memory.js";
import { pursue } from "../src/host/live/objective.js";

const dirs: string[] = [];
function temp() {
  const dir = mkdtempSync(join(tmpdir(), "live-memory-"));
  dirs.push(dir);
  return dir;
}
afterEach(() => { for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true }); });

const plan = { goal: "Preview a private itinerary", allowedLabels: ["Start trip", "Next"], until: "Preview", maxActions: 2,
  effects: [{ after: "Start trip", appears: "Next" }] };

function fixture() {
  const dir = temp();
  const presses: string[] = [];
  const run = (screens: string[], windowID = 5, goal = plan) =>
    withLiveMemory({ TCU_LIVE_MEMORY_DIR: dir }, "one", "trip", goal, async cmd => {
      if (cmd.operation === "press") { presses.push(cmd.label!); return {}; }
      if (cmd.operation !== "observe") throw Error("Unexpected command");
      const value = screens.shift();
      if (!value) throw Error("Lost session");
      return { windowID, fingerprint: value, revision: value, options: [value] };
    }, send => pursue(goal, { close() {} }, send, new AbortController().signal, false));
  return { dir, run, presses };
}

it("resumes a pending press only from a fresh matching postcondition", async () => {
  const { run, presses, dir } = fixture();
  expect((await run(["Start trip"])).status).toBe("interrupted");
  for (const [name, id] of [["Next", 8], ["Start trip", 5], ["Preview", 5]] as const)
    expect((await run([name], id)).status).toBe("needs_review");
  expect((await run(["Next", "Preview"])).status).toBe("completed");
  expect((await run(["Preview"])).status).toBe("completed");
  expect((await run(["Next"])).status).toBe("needs_review");
  expect(presses).toEqual(["Start trip", "Next"]);
  const raw = readFileSync(join(dir, "live-v1.sqlite")).toString();
  expect(raw).not.toContain(plan.goal);
  expect(raw).not.toContain("Start trip");
});

it("keeps the original budget and goal across restarts", async () => {
  const { run, presses } = fixture();
  const once = { ...plan, maxActions: 1 };
  await run(["Start trip"], 5, once);
  await expect(run(["Next"])).rejects.toThrow(/different goal/);
  expect((await run(["Next"], 5, once)).status).toBe("needs_review");
  expect(presses).toEqual(["Start trip"]);
});

it("orders tasks, isolates notes, and fences competing writes", () => {
  const dir = temp();
  const one = new LiveMemory(dir, "one");
  const two = new LiveMemory(dir, "two");
  try {
    const { version } = one.enqueue("a", plan);
    one.enqueue("b", plan, 1);
    one.note("a", "Need confirmation");
    expect(one.list()).toMatchObject([{ id: "b" }, { id: "a", note: "Need confirmation" }]);
    expect(two.list()).toEqual([]);
    one.save("a", version, { presses: [] });
    expect(() => one.save("a", version, { presses: [] })).toThrow(/another run/);
  } finally { one.close(); two.close(); }
});

it("requires opt-in and rejects relative storage", async () => {
  await expect(withLiveMemory({}, "one", "task", plan, async () => ({}),
    async () => ({ status: "completed", actions: [] }))).rejects.toThrow(/TCU_LIVE_MEMORY_DIR/);
  expect(() => new LiveMemory(".", "one")).toThrow(/absolute/);
});

it("persists intent before dispatch and never retries after losing the acknowledgment", async () => {
  const dir = temp();
  const env = { TCU_LIVE_MEMORY_DIR: dir };
  let label = "Start trip";
  let calls = 0;
  let saved;
  const run = () => withLiveMemory(env, "one", "trip", plan, async cmd => {
    if (cmd.operation === "press") {
      calls++;
      const observer = new LiveMemory(dir, "one");
      try { saved = observer.list()[0]?.state; } finally { observer.close(); }
      throw Error("No acknowledgment");
    }
    if (calls === 1 && label === "Start trip") throw Error("Session lost");
    return { windowID: 7, fingerprint: label, options: [label], revision: label };
  }, send => pursue(plan, { close() {} }, send, new AbortController().signal, false));
  expect((await run()).status).toBe("uncertain");
  expect(saved).toBe("unverified");
  label = "Preview"; // Wrong effect, despite seeing a terminal marker.
  expect((await run()).status).toBe("needs_review");
  expect(calls).toBe(1);
});

it("fences an in-flight decision if another instance takes over its checkpoint", async () => {
  const env = { TCU_LIVE_MEMORY_DIR: temp() };
  const choice = { ...plan, allowedLabels: ["Blue", "Red"], effects: undefined };
  const presses: string[] = [];
  const run = (decide: () => Promise<{ index: number }>) =>
    withLiveMemory(env, "one", "trip", choice, async cmd => {
      if (cmd.operation === "press") { presses.push(cmd.label!); return {}; }
      if (cmd.operation === "changed") return { changed: false };
      const screen = presses.length ? "done" : "choice";
      return { windowID: 7, fingerprint: screen, options: presses.length ? ["Preview"] : choice.allowedLabels, revision: screen };
    }, send => pursue(choice, { close() {}, remote: decide }, send, new AbortController().signal, false));
  const deciding = Promise.withResolvers<void>();
  const release = Promise.withResolvers<void>();
  const older = run(async () => { deciding.resolve(); await release.promise; return { index: 0 }; });
  await deciding.promise;
  try { expect((await run(async () => ({ index: 1 }))).status).toBe("completed"); }
  finally { release.resolve(); }
  expect((await older).status).not.toBe("completed");
  expect(presses).toEqual(["Red"]);
});
