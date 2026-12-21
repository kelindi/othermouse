import { expect, it, vi } from "vitest";
import { createDesktopService } from "../src/desktop.js";
import type { Driver } from "../src/driver.js";
import { makeCtx } from "./helpers.js";

const app = "org.othermouse.bench.reaction";
const displays = [{ id: 1, x: 0, y: 0, width: 1, height: 1, scale: 2 }];
function fixture(settings: NodeJS.ProcessEnv, lost = false) {
  const { ctx } = makeCtx();
  const presses: string[] = [];
  const decide = vi.fn(async () => ({ selected: ["Blue"] }));
  let count = 0;
  const driver: Driver = {
    async request(type: string, req: any): Promise<any> {
      if (type === "ComputerUseIPCAppPolicyRequest") return {
        decision: "allowed", target: { bundleIdentifier: app, appPath: "/tmp/Fixture.app" },
      };
      if (req.operation === "observe") return {
        revision: String(++count), fingerprint: String(presses.length),
        options: presses.length ? ["Done"] : ["Red", "Blue"],
        ...(req.displayContext && { displays }),
      };
      if (req.operation === "appleChoice") return decide();
      if (req.operation === "changed") return { changed: false };
      if (req.operation === "press") {
        presses.push(req.label);
        if (lost) throw Error("ack dropped");
      }
      return {};
    },
  };
  const service = createDesktopService({ driver, target: "mac",
    liveEnv: { TCU_LIVE_APPS: app, TCU_LIVE_PROVIDER: "apple", ...settings } });
  const rpc = (method: string, input: object) => service.handleRpc({ type: "execute", method, args: [{ app, ...input }] }, ctx);
  const run = () => rpc("run_live", { goal: "Private instruction", allowedLabels: ["Red", "Blue"], until: "Done",
    effects: [{ after: "Blue", appears: "Done" }] });
  return { run, presses, decide, steer: () => rpc("steer_live", { goal: "Blue", expectedRevision: 0 }) };
}

it("separates lost replies from acknowledgments without logging choices", async () => {
  const f = fixture({ TCU_LIVE_METRICS: "1", TCU_LIVE_DISPLAYS: "1" }, true);
  const result = await f.run() as { metrics: object };
  expect(result).toMatchObject({ status: "completed", displays, actions: [{ recoveredAck: true, effect: "Done" }],
    metrics: { firstVerifiedMs: expect.any(Number), verifiedEffects: 1, recoveredAcks: 1, phases: { observe: { calls: 2 }, press: { calls: 1, failed: 1 }, appleChoice: { calls: 1 } } } });
  expect(result.metrics).not.toHaveProperty("firstAckMs");
  expect(JSON.stringify(result.metrics)).not.toMatch(/Private|Blue|Done|Red/);
  expect(f.presses).toEqual(["Blue"]);
});

it("isolates simultaneous runs and keeps diagnostics opt-in", async () => {
  const [a,b] = await Promise.all([fixture({}).run(), fixture({ TCU_LIVE_METRICS: "1" }).run()]);
  expect(a).not.toHaveProperty("metrics");
  expect(a).not.toHaveProperty("displays");
  expect(b).not.toHaveProperty("displays");
  expect(b).toMatchObject({ metrics: { firstAckMs: expect.any(Number), phases: { press: { calls: 1 } } } });
});

it("exposes goal revision changes through the scoped desktop RPC", async () => {
  const f = fixture({});
  const pending = Promise.withResolvers<{selected: string[]}>();
  f.decide.mockImplementationOnce(() => pending.promise);
  const task = f.run();
  await vi.waitFor(() => expect(f.decide).toHaveBeenCalledOnce());
  expect(await f.steer()).toEqual({ accepted: true, revision: 1 });
  expect(await f.steer()).toEqual({ accepted: false });
  pending.resolve({ selected: ["Red"] });
  expect(await task).toMatchObject({ status: "completed", actions: [{ label: "Blue", goalRevision: 1 }] });
  expect(f.presses).toEqual(["Blue"]);
});

it("stops with an uncertain outcome if a press disappears before delivery", async () => {
  let writes = 0;
  const driver: Driver = {
    async request(type: string, req: any): Promise<any> {
      if (type === "ComputerUseIPCAppPolicyRequest") return {
        decision: "allowed", target: { bundleIdentifier: app, appPath: "/tmp/Fixture.app" },
      };
      if (req.operation === "observe") return { options: ["Start"], fingerprint: "before", revision: "1" };
      if (req.operation === "press") { writes++; throw Error("dropped"); }
      return {};
    },
  };
  const service = createDesktopService({ driver, target: "mac", liveEnv: { TCU_LIVE_APPS: app, TCU_LIVE_METRICS: "1" } });
  const result = await service.handleRpc({ type: "execute", method: "run_live",
    args: [{ app, goal: "Start", allowedLabels: ["Start"], until: "Done" }] }, makeCtx().ctx);
  expect(writes).toBe(1);
  expect(result).toMatchObject({ status: "uncertain", pending: "Start", actions: [],
    metrics: { verifiedEffects: 0, recoveredAcks: 0 } });
});
