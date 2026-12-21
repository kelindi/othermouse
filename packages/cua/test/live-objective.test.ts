import { describe, expect, it, vi } from "vitest";
import { objectiveInput, pursue, selectCurrent } from "../src/host/live/objective.js";

const goal = { goal: "Find the latest invoice", allowedLabels: ["April", "May", "Next"], until: "View invoice" };
const active = new AbortController().signal;
type Send = Parameters<typeof pursue>[2];

function fixture(...screens: string[][]) {
  const press = vi.fn();
  const changed = vi.fn(async () => false);
  let observation = 0;
  const send: Send = async cmd => {
    if (cmd.operation === "observe") {
      const options = screens[Math.min(observation++, screens.length - 1)];
      return { options, revision: String(observation), fingerprint: JSON.stringify(options), image: "jpeg" };
    }
    if (cmd.operation === "changed") return { changed: await changed() };
    if (cmd.operation === "press") return press(cmd) ?? {};
    throw new Error("The host owns lifecycle commands");
  };
  const run = (providers: Partial<Parameters<typeof pursue>[1]> = {}, overrides = {}, images = false, speculate = false) =>
    pursue(objectiveInput.parse({ ...goal, ...overrides }), { close: vi.fn(), ...providers }, send, active, images, speculate);
  return { run, send, press, changed };
}

describe("live objectives", () => {
  it("validates action scope, completion and budgets", () => {
    expect(objectiveInput.parse(goal).maxActions).toBe(12);
    for (const invalid of [{ goal: " " }, { allowedLabels: [] }, { allowedLabels: ["Next", " Next "] },
      { until: " Next " }, { until: " " }, { maxActions: 0 }, { maxActions: 31 }, { maxActions: 1.5 }]) {
      expect(objectiveInput.safeParse({ ...goal, ...invalid }).success).toBe(false);
    }
  });

  it("follows visible controls in any order and verifies completion after the last permitted action", async () => {
    const remote = vi.fn();
    const { run, press } = fixture(["Dismiss", "Next"], ["April"], ["May", goal.until]);
    expect(await run({ remote }, { maxActions: 2 })).toMatchObject({
      status: "completed", actions: [{ route: "exact", label: "Next" }, { route: "exact", label: "April" }],
    });
    expect(remote).not.toHaveBeenCalled();
    expect(press.mock.calls.map(([c]) => [c.index, c.revision])).toEqual([[1, "1"], [0, "2"]]);
  });

  it("never guesses on duplicate targets or when no model can choose", async () => {
    for (const options of [["May", "May", "April"], ["April", "May"], [goal.until, goal.until]]) {
      const { run, press } = fixture(options);
      expect(await run()).toMatchObject({ status: "needs_review", actions: [] });
      expect(press).not.toHaveBeenCalled();
    }
  });

  it("uses only visible allowed labels and shares a picture only when opted in", async () => {
    for (const images of [false, true]) {
      const local = vi.fn().mockResolvedValue({ index: 0, confidence: 0.89 });
      const remote = vi.fn().mockResolvedValue({ index: 1 });
      const { run, press } = fixture(["Private data", "May", "April"], [goal.until]);
      expect(await run({ local, remote }, {}, images)).toMatchObject({
        status: "completed", actions: [{ route: "remote", label: "May" }],
      });
      for (const model of [local, remote]) {
        expect(model).toHaveBeenCalledExactlyOnceWith({
          goal: goal.goal, options: ["April", "May"], ...(images ? { image: "jpeg" } : {}),
        }, expect.anything());
      }
      expect(press).toHaveBeenCalledExactlyOnceWith({ operation: "press", label: "May", index: 1, revision: "1" });
    }
  });

  it("avoids remote calls by default for a confident local answer", async () => {
    const { run } = fixture(["May", "April"], [goal.until]);
    const remote = vi.fn();
    expect(await run({ local: async () => ({ index: 0, confidence: 0.9 }), remote })).toMatchObject({
      status: "completed", actions: [{ route: "local", label: "April" }],
    });
    expect(remote).not.toHaveBeenCalled();
  });

  it("races only with opt-in, cancels the loser, and ignores a late answer", async () => {
    for (const winner of ["local", "remote"]) {
      const { run, press } = fixture(["May", "April"], [goal.until]);
      let finish!: (result: { index: number; confidence: number }) => void;
      const slow = vi.fn(() => new Promise<{ index: number; confidence: number }>(resolve => { finish = resolve; }));
      const fast = vi.fn().mockResolvedValue({ index: 1, confidence: 1 });
      const providers = winner === "local" ? { local: fast, remote: slow } : { local: slow, remote: fast };
      expect(await run(providers, {}, false, true)).toMatchObject({
        status: "completed", actions: [{ route: winner, label: "May" }],
      });
      expect(slow).toHaveBeenCalledExactlyOnceWith(expect.anything(), expect.objectContaining({ aborted: true }));
      finish({ index: 0, confidence: 1 });
      await Promise.resolve();
      expect(press).toHaveBeenCalledOnce();
    }
  });

  it("keeps waiting when the first answer is below threshold", async () => {
    const { run } = fixture(["May", "April"], [goal.until]);
    const local = vi.fn().mockResolvedValue({ index: 1, confidence: 0.89 });
    const remote = async () => { await Promise.resolve(); return { index: 0 }; };
    expect(await run({ local, remote }, {}, false, true)).toMatchObject({
      status: "completed", actions: [{ route: "remote", label: "April" }],
    });
  });

  it("invalidates both predictions on a UI change", async () => {
    const { run, changed, press } = fixture(["May", "April"], ["Next"], [goal.until]);
    const abort = vi.fn();
    const predict = vi.fn((_, signal) => new Promise<never>(() => signal.addEventListener("abort", () => abort())));
    changed.mockResolvedValueOnce(true);
    expect(await run({ local: predict, remote: predict }, {}, false, true)).toMatchObject({
      status: "completed", actions: [{ label: "Next" }],
    });
    expect(abort).toHaveBeenCalledTimes(2);
    expect(predict).toHaveBeenCalledTimes(2);
    expect(press).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ revision: "2", label: "Next" }));
  });

  it("joins an already running change check before trusting a fast prediction", async () => {
    let finish!: (result: { index: number }) => void;
    const remote = async () => new Promise<{ index: number }>(resolve => { finish = resolve; });
    const send: Send = async () => {
      finish({ index: 0 });
      await new Promise(resolve => setTimeout(resolve, 5));
      return { changed: true };
    };
    expect(await selectCurrent({ remote, close() {} }, { goal: "Choose", options: ["A", "B"] }, send, "1", active))
      .toBe("changed");
  });

  it("honors cancellation even if both predictors ignore their signal", async () => {
    const { send, press } = fixture(["May", "April"]);
    const controller = new AbortController();
    const stalled = vi.fn(() => new Promise<never>(() => {}));
    const task = pursue(objectiveInput.parse(goal), { local: stalled, remote: stalled, close() {} },
      send, controller.signal, false, true);
    await Promise.resolve();
    controller.abort();
    expect(await task).toMatchObject({ status: "interrupted", phase: "select" });
    expect(press).not.toHaveBeenCalled();
  });

  it("stops on a cycle or at the action limit, without inferring completion", async () => {
    const cycle = fixture(["May"], ["April"], ["May"]);
    expect(await cycle.run()).toMatchObject({ status: "needs_review" });
    expect(cycle.press).toHaveBeenCalledTimes(2);
    const capped = fixture(["April"], ["May"]);
    expect(await capped.run({}, { maxActions: 1 })).toMatchObject({ status: "needs_review" });
    expect(capped.press).toHaveBeenCalledOnce();
  });

  it("does not press again while waiting for UI progress", async () => {
    const { run, press } = fixture(["Next"], ["Next"], [goal.until]);
    expect(await run()).toMatchObject({ status: "completed" });
    expect(press).toHaveBeenCalledOnce();
  });

  it("bounds invalidations and retries only explicit pre-input rejection", async () => {
    const f = fixture(["May"]);
    f.press.mockReturnValue({ rejectedBeforePress: true });
    expect(await f.run()).toMatchObject({ status: "needs_review", actions: [] });
    expect(f.press).toHaveBeenCalledTimes(20);
    const lost = fixture(["Next"]);
    lost.press.mockRejectedValue(new Error("lost ack"));
    expect(await lost.run()).toMatchObject({ status: "uncertain", pending: "Next", actions: [] });
    expect(lost.press).toHaveBeenCalledOnce();
  });
});

describe("single goal plan", () => {
  const trip = {
    goal: "Take the Blue line to Harbor.",
    allowedLabels: ["Next", "Harbor", "Red line", "Blue line", "Campus"],
  };

  it("overlaps planning with navigation and resolves each new screen by label", async () => {
    const f = fixture(["Next"], ["Blue line", "Red line"], ["Campus", "Harbor"], [goal.until]);
    let finish!: (result: number[]) => void;
    const plan = vi.fn(() => new Promise<number[]>(resolve => { finish = resolve; }));
    f.press.mockImplementationOnce(() => { finish([0, 1]); return {}; });
    const remote = vi.fn();
    expect(await f.run({ plan, remote }, trip)).toMatchObject({
      status: "completed", actions: [
        { route: "exact", label: "Next" }, { route: "planned", label: "Blue line" },
        { route: "planned", label: "Harbor" },
      ],
    });
    expect(plan).toHaveBeenCalledExactlyOnceWith({ goal: trip.goal, options: ["Harbor", "Blue line"] }, expect.anything());
    expect(f.press.mock.calls.map(([cmd]) => [cmd.index, cmd.revision])).toEqual([[0, "1"], [0, "2"], [1, "3"]]);
    expect(remote).not.toHaveBeenCalled();
  });

  it("avoids partial words, ambiguous matches, missing preferences and stale options", async () => {
    for (const [request, approval] of [["Go to Harbors via Blue line", [0]], ["Try Harbor or Campus via Blue line", [0, 1]],
      ["Avoid Harbor via Blue line", [1]]] as const) {
      const f = fixture(["Harbor", "Campus"], [goal.until]);
      const plan = vi.fn(async () => [...approval]);
      const remote = vi.fn(async () => ({ index: 1 }));
      expect(await f.run({ plan, remote }, { ...trip, goal: request })).toMatchObject({
        status: "completed", actions: [{ label: "Campus", route: "remote" }],
      });
    }
  });

  it("invalidates a decision while awaiting a goal plan", async () => {
    const f = fixture(["Harbor", "Campus"], ["Blue line", "Red line"], [goal.until]);
    f.changed.mockResolvedValueOnce(true);
    const plan = vi.fn(async () => {
      await new Promise(resolve => setTimeout(resolve, 150));
      return [0, 1];
    });
    expect(await f.run({ plan }, trip)).toMatchObject({
      status: "completed", actions: [{ label: "Blue line", route: "planned" }],
    });
    expect(f.press).toHaveBeenCalledOnce();
  });

  it("fails back to normal selection on provider errors and avoids plans for images", async () => {
    const plan = vi.fn(async () => { throw Error("failed"); });
    for (const images of [false, true]) {
      const f = fixture(["Harbor", "Campus"], [goal.until]);
      expect(await f.run({ plan }, trip, images)).toMatchObject({ status: "needs_review" });
      expect(f.press).not.toHaveBeenCalled();
    }
    expect(plan).toHaveBeenCalledOnce();
  });
});

describe("explicit undo and model escalation", () => {
  const options = ["Blue", "Red", "Green"];
  const undo = ["Undo selection"];
  const spec = { allowedLabels: [...options, ...undo], undoLabel: undo[0] };
  const apple = async () => ({ index: 1 });
  it("uses the restored revision and excludes the failed choice from the remote request", async () => {
    const f = fixture(options, undo, options, [goal.until]);
    const remote = vi.fn(async () => ({ index: 1 }));
    expect(await f.run({ apple, remote }, spec)).toMatchObject({
      status: "completed", actions: [{ label: "Red" }, { label: "Undo selection" }, { label: "Green", route: "remote" }],
    });
    expect(remote).toHaveBeenCalledExactlyOnceWith({ goal: goal.goal, options: ["Blue", "Green"] }, expect.anything());
    expect(f.press.mock.calls.map(([c]) => [c.index, c.revision])).toEqual([[1, "1"], [0, "2"], [2, "3"]]);
  });
  it.each(["apple", "local", "remote"])("recovers with %s as the only selector", async route => {
    const f = fixture(options, undo, options, [goal.until]);
    const decide = vi.fn(async () => ({ index: 1, confidence: 0.95 }));
    expect(await f.run({ [route]: decide }, spec)).toMatchObject({
      status: "completed", actions: [{ label: "Red", route }, { label: undo[0] }, { label: "Green", route }],
    });
    expect(decide).toHaveBeenLastCalledWith({ goal: goal.goal, options: ["Blue", "Green"] }, expect.anything());
  });
  it("refuses an unknown undo, mixed screen, or exhausted budget", async () => {
    expect(objectiveInput.safeParse({ ...goal, undoLabel: "Undo" }).success).toBe(false);
    const remote = vi.fn();
    for (const [screens, providers, config, presses] of [
      [[undo], { apple, remote }, spec, 0],
      [[options, [...undo, "Blue"]], { apple, remote }, spec, 1],
      [[options, undo], { apple, remote }, { ...spec, maxActions: 2 }, 1],
    ] as const) {
      const f = fixture(...screens);
      expect(await f.run(providers, config)).toMatchObject({ status: "needs_review" });
      expect(f.press).toHaveBeenCalledTimes(presses);
    }
    expect(remote).not.toHaveBeenCalled();
  });
  it("does not choose on a different screen, assume a remaining answer or undo twice", async () => {
    for (const [first, restored] of [[options, options.slice().reverse()], [options.slice(0, 2), options.slice(0, 2)]]) {
      const f = fixture(first, undo, restored);
      const remote = vi.fn();
      expect(await f.run({ apple, remote }, spec)).toMatchObject({ status: "needs_review" });
      expect(remote).not.toHaveBeenCalled();
    }
    const f = fixture(options, undo, options, undo);
    expect(await f.run({ apple, remote: async () => ({ index: 0 }) }, spec)).toMatchObject({ status: "needs_review" });
    expect(f.press).toHaveBeenCalledTimes(3);
  });
  it("checks for a changed window before sending a JPEG", async () => {
    const f = fixture(options, [goal.until]);
    f.changed.mockResolvedValueOnce(true);
    const remote = vi.fn();
    await f.run({ remote }, spec, true);
    expect(remote).not.toHaveBeenCalled();
    expect(f.press).not.toHaveBeenCalled();
  });
  it("escalates an abstention but never a thrown driver error", async () => {
    const remote = vi.fn(async () => ({ index: 0 }));
    const f = fixture(options, [goal.until]);
    expect(await f.run({ apple: async () => ({ index: -1 }), remote }, spec)).toMatchObject({
      status: "completed", actions: [{ route: "remote" }],
    });
    const lost = fixture(options);
    expect(await lost.run({ apple: async () => { throw Error("disconnected"); }, remote }, spec))
      .toMatchObject({ status: "interrupted" });
    expect(remote).toHaveBeenCalledOnce();
    expect(lost.press).not.toHaveBeenCalled();
  });
});

describe("action effect verification", () => {
  const effects = [{ after: "Next", appears: "May" }];
  it("validates effects and refuses to use preexisting evidence", async () => {
    for (const invalid of [[...effects, ...effects], [{ after: "Other", appears: "May" }], [{ after: "Next", appears: "Next" }]]) {
      expect(objectiveInput.safeParse({ ...goal, effects: invalid }).success).toBe(false);
    }
    const f = fixture(["Next", "May"]);
    expect(await f.run({ remote: async () => ({ index: 1 }) }, { effects })).toMatchObject({ status: "needs_review" });
    expect(f.press).not.toHaveBeenCalled();
  });

  it("waits through unrelated changes for a new marker before the next choice", async () => {
    const f = fixture(["Next"], ["April"], ["May"], [goal.until]);
    expect(await f.run({}, { effects })).toMatchObject({
      status: "completed", actions: [{ label: "Next", effect: "May" }, { label: "May" }],
    });
    expect(f.press.mock.calls.map(([c]) => c.revision)).toEqual(["1", "3"]);
  });

  it("stops on ambiguous effects even when the completion button appears", async () => {
    const f = fixture(["Next"], [goal.until, "May", "May"]);
    expect(await f.run({}, { effects })).toMatchObject({ status: "needs_review", missingEffect: "May" });
    expect(f.press).toHaveBeenCalledOnce();
  });

  it("reconciles a lost receipt on a fresh expected marker without repeating input", async () => {
    const f = fixture(["Next"], ["May"], [goal.until]);
    f.press.mockRejectedValueOnce(Error("lost receipt"));
    expect(await f.run({}, { effects })).toMatchObject({
      status: "completed", actions: [{ label: "Next", recoveredAck: true, effect: "May" }, { label: "May" }],
    });
    expect(f.press.mock.calls.map(([c]) => c.label)).toEqual(["Next", "May"]);
  });

  it("reconciles a lost terminal receipt only with a unique success marker", async () => {
    for (const options of [[goal.until], [goal.until, goal.until], ["April"]]) {
      const f = fixture(["Next"], options);
      f.press.mockRejectedValueOnce(Error("lost receipt"));
      expect(await f.run()).toMatchObject(options.length === 1 && options[0] === goal.until
        ? { status: "completed", actions: [{ recoveredAck: true, effect: goal.until }] }
        : { status: "uncertain", pending: "Next", actions: [] });
      expect(f.press).toHaveBeenCalledOnce();
    }
  });
});
