import { describe, expect, it, vi } from "vitest";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { createCua } from "../src/kernel/cua.js";
import { createToolsServer } from "../src/tools.js";
import { createDesktopService } from "../src/desktop.js";
import { LiveController } from "../src/host/live/controller.js";
import type { createProviders } from "../src/host/live/providers.js";
import type { Driver } from "../src/driver.js";
import { fakeNodeRepl, makeCtx } from "./helpers.js";

const app = "org.othermouse.bench.reaction";
const path = "/tmp/Fixture.app";
const liveEnv = { TCU_LIVE_APPS: app };
const one = { goal: "Start", choices: ["Start"] };
const multi = { goal: "choose a color", choices: ["Red", "Blue"] };
function fixture(providers: Partial<ReturnType<typeof createProviders>> = {}) {
  let n = 0;
  const press = vi.fn();
  const apple = vi.fn();
  const observe = vi.fn(() => ({ revision: String(++n), options: ["Blue", "Start", "Red"], fingerprint: String(n) }));
  const changed = vi.fn(() => false);
  const close = vi.fn();
  const release = vi.fn();
  const driver: Driver = {
    async request(type: string, req: any): Promise<any> {
      if (type === "ComputerUseIPCAppPolicyRequest") return {
        decision: "allowed", target: { bundleIdentifier: app, displayName: "Fixture", appPath: path },
      };
      if (type === "ComputerUseIPCAppGetSnapshotRequest") return { app: { bundleIdentifier: app }, snapshot: { text: "Start" } };
      if (type === "TCULiveCloseRequest") { release(req.session); return {}; }
      if (req.operation === "observe") return observe();
      if (req.operation === "changed") return { changed: changed() };
      if (req.operation === "appleChoice" || req.operation === "applePlan") return apple(req) ?? {};
      if (req.operation === "advance") return press(req) ?? { fingerprint: String(++n) };
      if (req.operation === "press") return press(req) ?? {};
      return {};
    },
  };
  const controller = new LiveController(driver, liveEnv, () => ({ close, ...providers }));
  const { ctx } = makeCtx();
  const run = (steps = [multi], timeoutMs = 1500) => controller.run({ steps, timeoutMs }, app, ctx);
  return { driver, ctx, controller, apple, press, observe, close, release, changed, run };
}

describe("bounded live actions", () => {
  it("runs through the kernel on the policy-resolved path only when enabled", async () => {
    const { driver, press } = fixture();
    for (const enabled of [false, true]) {
      const desktop = createDesktopService({ driver, target: "mac", liveEnv: enabled ? liveEnv : {} });
      const { nodeRepl } = fakeNodeRepl({ desktop });
      const { cua } = await createCua(nodeRepl as any, { computer: true, browser: false });
      const handle = await (cua as any).getApp(app);
      if (!enabled) expect(handle.runLive).toBeUndefined();
      else expect(await handle.runLive([one])).toMatchObject({ status: "dispatched", actions: [{ route: "exact" }] });
    }
    expect(press).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ app: path, index: 1, label: "Start" }));
  });
  it("reports the actual run on the opt-in MCP tool", async () => {
    const { driver } = fixture();
    const server = createToolsServer({ driver, liveEnv });
    const client = new Client({ name: "test", version: "1" });
    const [a, b] = InMemoryTransport.createLinkedPair();
    await Promise.all([server.connect(a), client.connect(b)]);
    try {
      await client.callTool({ name: "get_app_state", arguments: { app } });
      const response = await client.callTool({ name: "run_live", arguments: { app, steps: [one] } });
      expect(JSON.stringify(response.content)).toContain("dispatched");
      const goal = await client.callTool({ name: "run_live_goal",
        arguments: { app, goal: "Reach Start", allowedLabels: ["Red"], until: "Start" } });
      expect(JSON.stringify(goal.content)).toContain("completed");
    } finally { await client.close(); }
  });
  it("uses native advance only for exact labels and stops on uncertain delivery", async () => {
    const { ctx, driver, press, observe } = fixture();
    const native = new LiveController(driver, { ...liveEnv, TCU_LIVE_NATIVE: "1" });
    press.mockReturnValueOnce({ rejectedBeforePress: true }).mockReturnValueOnce({ fingerprint: "ok" })
      .mockImplementationOnce(() => { throw new Error("lost reply"); });
    expect(await native.run({ steps: [one, one, one] }, app, ctx)).toMatchObject({
      status: "uncertain", pending: "Start", actions: [{ label: "Start" }],
    });
    expect(press.mock.calls.map(([request]) => request.operation)).toEqual(["advance", "advance", "advance"]);
    expect(observe).not.toHaveBeenCalled();
  });
  it("gates the app, image sharing, and candidate set before opening", async () => {
    const { controller, ctx, release } = fixture();
    await expect(controller.run({ steps: [one] }, "another", ctx)).rejects.toThrow(/disabled/);
    await expect(controller.run({ steps: [one], images: true }, app, ctx)).rejects.toThrow(/images/);
    await expect(controller.run({ steps: [{ ...one, choices: ["X", "X"] }] }, app, ctx)).rejects.toThrow(/unique/);
    expect(release).not.toHaveBeenCalled();
  });
  it("routes uncertain choices to a configured remote with only allowed labels", async () => {
    const local = vi.fn().mockResolvedValueOnce({ index: 0, confidence: 0.95 }).mockResolvedValue({ index: 0, confidence: 0.5 });
    const remote = vi.fn().mockResolvedValue({ index: 1 });
    const { run, press, close, release } = fixture({ local, remote });
    expect(await run([one, multi, multi])).toMatchObject({ status: "dispatched", actions: [
      { label: "Start", route: "exact" }, { label: "Red", route: "local" }, { label: "Blue", route: "remote" },
    ] });
    expect(remote).toHaveBeenCalledExactlyOnceWith({ goal: multi.goal, options: multi.choices }, expect.anything());
    expect(press.mock.calls.map(([req]) => req.index)).toEqual([1, 2, 0]);
    expect(close).toHaveBeenCalledOnce();
    expect(release).toHaveBeenCalledOnce();
  });
  it("does not guess without confidence or a fallback", async () => {
    const { run, press } = fixture({ local: async () => ({ index: 0 }) });
    expect(await run()).toMatchObject({ status: "needs_review" });
    expect(press).not.toHaveBeenCalled();
  });
  it("cancels superseded inference and consumes only the fresh revision", async () => {
    const abort = vi.fn();
    const local = vi.fn().mockImplementationOnce((_, signal) => new Promise(() => signal.addEventListener("abort", abort)))
      .mockResolvedValue({ index: 1, confidence: 1 });
    const { run, changed, press } = fixture({ local });
    changed.mockReturnValueOnce(true);
    expect(await run()).toMatchObject({ status: "dispatched" });
    expect(abort).toHaveBeenCalledOnce();
    expect(press).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ revision: "2", label: "Blue" }));
  });
  it("ends stalled inference at turn end", async () => {
    const { controller, ctx, press, run, release } = fixture({ remote: async () => new Promise(() => {}) });
    const result = run();
    await new Promise(resolve => setTimeout(resolve, 10));
    controller.stop(ctx.turn);
    expect(await result).toMatchObject({ status: "interrupted", phase: "select" });
    expect(press).not.toHaveBeenCalled();
    expect(release).toHaveBeenCalledOnce();
  });
  it("does not repeat a press on unchanged UI", async () => {
    const { run, observe, press } = fixture();
    observe.mockReturnValue({ revision: "r", fingerprint: "same", options: ["Start"] });
    expect(await run([one, one], 150)).toMatchObject({ status: "interrupted" });
    expect(press).toHaveBeenCalledOnce();
  });
  it("makes a new decision only after explicit rejection before input", async () => {
    const remote = vi.fn().mockResolvedValueOnce({ index: 0 }).mockResolvedValueOnce({ index: 1 });
    const { run, press } = fixture({ remote });
    press.mockReturnValueOnce({ rejectedBeforePress: true });
    expect(await run()).toMatchObject({ status: "dispatched", actions: [{ label: "Blue" }] });
    expect(press.mock.calls.map(([req]) => [req.revision, req.label])).toEqual([["1", "Red"], ["2", "Blue"]]);
  });
  it("never replays an unacknowledged press", async () => {
    const { run, press, release } = fixture();
    press.mockImplementation(() => { throw Error("lost acknowledgement"); });
    expect(await run([one, one])).toMatchObject({ status: "uncertain", pending: "Start", actions: [] });
    expect(press).toHaveBeenCalledOnce();
    expect(release).toHaveBeenCalledOnce();
  });
});

it("routes Apple decisions through the scoped driver without an API key or image", async () => {
  const { ctx, driver, apple, press } = fixture();
  const local = new LiveController(driver, { ...liveEnv, TCU_LIVE_PROVIDER: "apple", TCU_LIVE_IMAGES: "1" });
  apple.mockReturnValueOnce({ selected: ["Blue"] });
  expect(await local.run({ steps: [multi] }, app, ctx)).toMatchObject({
    status: "dispatched", actions: [{ label: "Blue", route: "apple" }],
  });
  expect(apple).toHaveBeenCalledWith(expect.objectContaining({ operation: "appleChoice", options: multi.choices }));
  expect(press).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ label: "Blue", index: 0 }));
  for (const selected of [[], ["untrusted"], ["Blue", "Red"]]) {
    apple.mockReturnValueOnce({ selected });
    expect(await local.run({ steps: [multi] }, app, ctx)).toMatchObject({ status: "needs_review" });
  }
  await expect(local.run({ steps: [multi], images: true }, app, ctx)).rejects.toThrow(/labels only/);
  expect(press).toHaveBeenCalledOnce();
});

describe("goal steering", () => {
  const plan = { goal: "Red", allowedLabels: multi.choices, until: "Done" };
  it("retires a stalled prediction on an unchanged desktop, then acts only on the new goal", async () => {
    let started!: () => void;
    const pending = new Promise<void>(resolve => { started = resolve; });
    const remote = vi.fn().mockImplementationOnce(() => { started(); return new Promise(() => {}); })
      .mockResolvedValue({ index: 1 });
    const f = fixture({ remote });
    f.observe.mockReturnValueOnce({ revision: "a", fingerprint: "same", options: multi.choices })
      .mockReturnValueOnce({ revision: "b", fingerprint: "same", options: multi.choices })
      .mockReturnValueOnce({ revision: "c", fingerprint: "done", options: ["Done"] });
    const result = f.controller.run(plan, app, f.ctx);
    await pending;
    const steer = (expected = 0) => f.controller.steer(f.ctx.turn, f.ctx.execId, app, "Blue", expected);
    expect(f.controller.steer(f.ctx.turn, "other", app, "Blue", 0)).toBe(false);
    expect(f.controller.steer(f.ctx.turn, f.ctx.execId, "other", "Blue", 0)).toBe(false);
    expect(f.controller.steer(f.ctx.turn, f.ctx.execId, app, " ", 0)).toBe(false);
    expect(steer()).toBe(true);
    expect(steer()).toBe(false);
    expect(remote.mock.calls[0][1].aborted).toBe(true);
    expect(await result).toMatchObject({ status: "completed", actions: [{ label: "Blue", goalRevision: 1 }] });
    expect(remote.mock.calls.map(([input]) => input.goal)).toEqual(["Red", "Blue"]);
    expect(f.press).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ revision: "b", label: "Blue" }));
    expect(steer(1)).toBe(false);
  });

  it("rejects steering during dispatch", async () => {
    const f = fixture({ remote: async () => ({ index: 0 }) });
    f.observe.mockReturnValueOnce({ revision: "a", fingerprint: "same", options: multi.choices })
      .mockReturnValueOnce({ revision: "b", fingerprint: "done", options: ["Done"] });
    const steer = vi.fn(() => f.controller.steer(f.ctx.turn, f.ctx.execId, app, "Blue", 0));
    f.press.mockImplementationOnce(() => { steer(); return {}; });
    expect(await f.controller.run(plan, app, f.ctx)).toMatchObject({ status: "completed" });
    expect(steer).toHaveReturnedWith(false);
  });
});

it("scopes Settings grants to local labels and revokes them before dispatch", async () => {
  const { mkdtempSync, writeFileSync, rmSync } = await import("node:fs");
  const { tmpdir } = await import("node:os");
  const home = mkdtempSync(tmpdir() + "/om-settings-");
  try {
    const set = (enabled: boolean) => writeFileSync(home + "/config.json", JSON.stringify({ onDeviceIntelligence: { enabled, apps: [app] } }));
    const { ctx, driver, apple, press } = fixture();
    const local = new LiveController(driver, { TCU_HOME: home, TCU_LIVE_IMAGES: "1", TCU_LIVE_PROVIDER: "remote" });
    expect(local.enabled).toBe(false);
    set(true);
    expect(local.enabled).toBe(true);
    await expect(local.run({ steps: [one] }, "another", ctx)).rejects.toThrow(/disabled/);
    await expect(local.run({ steps: [one], images: true }, app, ctx)).rejects.toThrow(/images/);
    expect(await local.run({ steps: [one] }, app, ctx)).toMatchObject({ actions: [{ route: "exact" }] });
    expect(apple).not.toHaveBeenCalled();
    apple.mockReturnValueOnce({ selected: ["Blue"] });
    expect(await local.run({ steps: [multi] }, app, ctx)).toMatchObject({ actions: [{ route: "apple" }] });
    press.mockClear();
    apple.mockImplementationOnce(() => { set(false); return { selected: ["Blue"] }; });
    await local.run({ steps: [multi] }, app, ctx);
    expect(local.enabled).toBe(false);
    expect(press).not.toHaveBeenCalled();
  } finally { rmSync(home, { recursive: true, force: true }); }
});
