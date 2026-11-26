import { afterEach, describe, expect, it } from "vitest";
import { mkdtempSync, mkdirSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { makeHost, PNG, texts, WALL } from "./helpers.js";
import type { ExecContext, Host, HostOptions } from "../src/host/host.js";
import { PACKAGE_ROOT } from "../src/host/kernel-process.js";

let host: Host | undefined;
const start = (opts: HostOptions = {}) => (host = makeHost(opts));
const run = (code: string, extra: { timeoutMs?: number; signal?: AbortSignal; meta?: unknown } = {}) => host!.runJs({ code, ...extra });
afterEach(() => host?.close());

describe("cells", () => {
  it("carries bindings, warns on const reassignment, prints nothing by default", async () => {
    start();
    expect(texts(await run("const a = 1; let b = 2; function f() { return 40 } 1 + 1"))).toEqual([expect.stringMatching(WALL)]);
    const r = await run("a = a + f(); console.log(a, b)");
    expect(texts(r).slice(1)).toEqual(["Warning: a was declared with const; use let for reassignable variables.\n41 2"]);
    await run("const q = 1");
    expect(texts(await run("const q = 0; console.log(q)")).slice(1)).toEqual(["Warning: q was declared with const; use let for reassignable variables.\n0"]);
  });

  it("keeps bindings that initialized before a throw", async () => {
    start();
    const r = await run("let tab = { id: 7 }; var v = 1; await Promise.resolve(); throw new Error('click failed'); let never = 1;");
    expect(r.isError).toBe(true);
    expect(texts(r)).toEqual([expect.stringMatching(WALL), "click failed"]);
    expect(texts(await run("console.log(tab.id, v, typeof never)"))[1]).toBe("7 1 undefined");
  });

  it("supports top-level await and dynamic imports, refuses static ones and process", async () => {
    start();
    expect(texts(await run("const { join } = await import('node:path'); await new Promise(r => setTimeout(r, 5)); console.log(join('a', 'b'))"))[1]).toBe("a/b");
    expect(texts(await run('import x from "lodash";'))[1]).toBe('Top-level static import "lodash" is not supported in node_repl. Use await import("lodash") instead.');
    expect(texts(await run('await import("node:process")'))[1]).toBe('Importing module "process" is not allowed in node_repl');
    expect(texts(await run("console.log(typeof process, typeof require, typeof Buffer)"))[1]).toBe("undefined undefined function");
    expect(texts(await run("eval('1')"))[1]).toMatch(/Code generation from strings disallowed/);
  });

  it("loads ESM packages inside the context and CJS packages from our node_modules", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "tcu-mods-"));
    const pkg = path.join(dir, "node_modules", "esm-pkg");
    mkdirSync(pkg, { recursive: true });
    writeFileSync(path.join(pkg, "package.json"), JSON.stringify({ name: "esm-pkg", type: "module", exports: "./index.js" }));
    writeFileSync(path.join(pkg, "index.js"), 'import { helper } from "./helper.js"; import { sep } from "node:path"; export const hasRepl = typeof nodeRepl.write; export { helper, sep };');
    writeFileSync(path.join(pkg, "helper.js"), "export const helper = () => 'helped';");
    start({ kernel: { moduleDirs: [path.join(dir, "node_modules"), path.join(PACKAGE_ROOT, "node_modules")] } });
    const r = await run("const m = await import('esm-pkg'); const acorn = await import('acorn'); console.log(m.hasRepl, m.helper(), m.sep, typeof acorn.parse)");
    expect(texts(r)[1]).toBe("function helped / function");
  });

  it("retries the banner until it succeeds and runs it once per kernel", async () => {
    const flag = path.join(mkdtempSync(path.join(os.tmpdir(), "tcu-banner-")), "ready");
    const banner = `const fs = await import("node:fs"); if (!fs.existsSync(${JSON.stringify(flag)})) throw new Error("banner not ready"); nodeRepl.write("DOCS", "cua.core");`;
    start({ kernel: { banner } });
    expect(texts(await run("console.log('x')"))).toEqual([expect.stringMatching(WALL), "banner not ready"]);
    writeFileSync(flag, "");
    expect(texts(await run("console.log('x')")).slice(1)).toEqual(["x", "DOCS"]);
    expect(texts(await run("console.log('y')")).slice(1)).toEqual(["y"]);
  });

  it("rejects late nodeRepl calls with exec context not found", async () => {
    start();
    await run("setTimeout(() => { try { nodeRepl.write('late') } catch (e) { globalThis.lateErr = e.message } }, 0)");
    await new Promise((r) => setTimeout(r, 50));
    expect(texts(await run("console.log(globalThis.lateErr)"))[1]).toBe("node_repl exec context not found");
  });
});

describe("result layout", () => {
  it("orders wall time, output, error, named outputs, images", async () => {
    start();
    const png = JSON.stringify([...PNG]);
    const r = await run(`console.log("out"); nodeRepl.write({k: 1}); nodeRepl.write("docs", "cua.core"); nodeRepl.write("state", "cua.state"); nodeRepl.write("more", "cua.core"); await nodeRepl.emitImage(new Uint8Array(${png})); throw new Error("bad")`);
    expect(r.isError).toBe(true);
    expect(texts(r)).toEqual([expect.stringMatching(WALL), "out\n{ k: 1 }", "bad", "docs\nmore", "state", "<image image/png>"]);
    expect(r.content[5]).toEqual({ type: "image", mimeType: "image/png", data: Buffer.from(PNG).toString("base64") });
    expect(r._meta?.["tcu/executionDurationMs"]).toEqual(expect.any(Number));
  });

  it("validates emitImage input", async () => {
    start();
    expect(texts(await run("await nodeRepl.emitImage({ bytes: new Uint8Array(4), mimeType: 'image/png', extra: 1 })"))[1]).toBe(
      "nodeRepl.emitImage received unsupported keys: extra",
    );
    expect(texts(await run("await nodeRepl.emitImage('data:image/png;base64,***')"))[1]).toBe("nodeRepl.emitImage received an invalid base64 data URL");
  });
});

describe("timeouts, cancellation, reset", () => {
  it("kills and resets on timeout", async () => {
    start();
    await run("const keep = 1");
    const r = await run("await new Promise(() => {})", { timeoutMs: 200 });
    expect(texts(r)).toEqual([expect.stringMatching(WALL), "js execution timed out; kernel reset, rerun your request"]);
    expect(texts(await run("console.log(typeof keep)"))[1]).toBe("undefined");
  });

  it("cancel kills the kernel; a queued call is cancelled before execution", async () => {
    start();
    const ac = new AbortController();
    const first = run("await new Promise(() => {})", { signal: ac.signal });
    const queued = new AbortController();
    queued.abort();
    const second = run("console.log('never')", { signal: queued.signal });
    setTimeout(() => ac.abort(), 100);
    expect(texts(await first)[1]).toBe("js execution cancelled; kernel reset");
    expect(texts(await second)[1]).toBe("js execution cancelled before execution");
  });

  it("js_reset drops bindings", async () => {
    start();
    await run("const x = 1");
    expect(host!.reset()).toBe("Kernel reset.");
    expect(texts(await run("console.log(typeof x)"))[1]).toBe("undefined");
  });

  it("an uncaught exception resets the kernel with the steering message", async () => {
    start();
    const r = await run("setTimeout(() => { throw new Error('kaboom') }, 0); await new Promise(r => setTimeout(r, 200))");
    expect(texts(r)[1]).toBe(
      "node_repl kernel uncaught_exception: kaboom; kernel reset. Catch or handle async errors (including Promise rejections and EventEmitter 'error' events) to avoid kernel termination.",
    );
    expect(texts(await run("console.log('alive')"))[1]).toBe("alive");
  });
});

describe("services", () => {
  it("routes rpc, merges service output and response meta, runs after-exec hooks", async () => {
    start({
      services: {
        desktop: () => ({
          async handleRpc(req: any, ctx: ExecContext) {
            ctx.write('{"apps":[]}', "cua.state");
            ctx.emitImage(PNG, "image/png");
            ctx.setResponseMeta({ "example/meta": { kind: "computerUse" } });
            return { echo: req.x, turn: ctx.turn.turnId };
          },
          afterExec(ctx: ExecContext) {
            ctx.write("after", "cua.after");
          },
        }),
      },
    });
    const r = await run("const v = await nodeRepl.rpc('desktop', {x: 5}); console.log(v.echo, v.turn, v instanceof Object)");
    expect(texts(r).slice(1)).toEqual(["5 t1 true", '{"apps":[]}', "after", "<image image/png>"]);
    expect(r._meta?.["example/meta"]).toEqual({ kind: "computerUse" });
  });

  it("unknown services and un-awaited rejections", async () => {
    start({ services: { desktop: () => ({ handleRpc: async () => { throw new Error("Computer Use was not approved to use TextEdit"); } }) } });
    expect(texts(await run("await nodeRepl.rpc('nope', {})"))[1]).toBe("Trusted RPC service is not configured: nope");
    const caught = await run("try { await nodeRepl.rpc('desktop', {}) } catch (e) { console.log(e.message, e.kind, e instanceof Error) }");
    expect(texts(caught)[1]).toBe("Computer Use was not approved to use TextEdit cua_error true");
    const r = await run("nodeRepl.rpc('desktop', {}); console.log('went on')");
    expect(r.isError).toBe(true);
    expect(texts(r).slice(1)).toEqual(["went on", "Computer Use was not approved to use TextEdit"]);
    expect(r._meta?.["tcu/errorKind"]).toBe("unhandled_rejection");
  });
});

describe("turns", () => {
  it("uses Codex metadata when present, else synthesized ids; dedupes turn end", async () => {
    const ended: string[] = [];
    const driver: string[] = [];
    start({
      driverTurnEnded: async (t) => void driver.push(`${t.sessionId}/${t.turnId}`),
      services: { desktop: () => ({ handleRpc: async (_r: unknown, ctx: ExecContext) => ctx.turn, turnEnded: async (t) => void ended.push(t.turnId) }) },
    });
    const first = await run("console.log(JSON.stringify(await nodeRepl.rpc('desktop', {})))");
    expect(JSON.parse(texts(first)[1]!)).toEqual({ sessionId: host!.sessionId, turnId: "t1" });
    expect(await host!.turnEnded({ hook_event_name: "Stop", session_id: "claude-session" })).toEqual({ sessionId: host!.sessionId, turnId: "t1" });
    expect(await host!.turnEnded({ hook_event_name: "Stop" })).toBeNull(); // no activity since
    const meta = { "x-codex-turn-metadata": { session_id: "s-1", turn_id: "T7" } };
    const second = await run("console.log(JSON.stringify(await nodeRepl.rpc('desktop', {})))", { meta });
    expect(JSON.parse(texts(second)[1]!)).toEqual({ sessionId: "s-1", turnId: "T7" });
    expect(await host!.turnEnded({ hook_event_name: "Stop", session_id: "s-1", turn_id: "T7" })).toEqual({ sessionId: "s-1", turnId: "T7" });
    expect(await host!.turnEnded({ hook_event_name: "Stop", session_id: "s-1", turn_id: "T7" })).toBeNull();
    expect(ended).toEqual(["t1", "T7"]);
    expect(driver).toEqual([`${host!.sessionId}/t1`, "s-1/T7"]);
    expect(host!.currentTurn().turnId).toBe("t2");
  });

  it("ends the turn after the idle timeout, until a harness hook shows up", async () => {
    const ended: string[] = [];
    start({ turnIdleMs: 100, driverTurnEnded: async (t, o) => void ended.push(`${t.turnId}${o.idle ? " idle" : ""}`) });
    await run("1");
    await new Promise((r) => setTimeout(r, 250));
    expect(ended).toEqual(["t1 idle"]);
    await run("2");
    await host!.turnEnded({ hook_event_name: "Stop" });
    await run("3");
    await new Promise((r) => setTimeout(r, 250));
    expect(ended).toEqual(["t1 idle", "t2"]); // hooks seen: no idle fallback any more
  });

  it("Esc aborts the running cell, or is said once on the next command; nothing stays blocked", async () => {
    start({ services: { desktop: () => ({ handleRpc: async () => "ran" }), browser: () => ({ handleRpc: async () => "ran" }) } });
    const STOP = "The user pressed Esc to stop what you were doing. Stop, and ask the user how they want to continue.";
    // A running cell is aborted: that error is how the agent hears about it.
    const running = run("await new Promise((r) => setTimeout(r, 5000))");
    await new Promise((r) => setTimeout(r, 300));
    host!.userStopped();
    const killed = await running;
    expect(killed.isError).toBe(true);
    expect(texts(killed).at(-1)).toBe(`js execution stopped; kernel reset. ${STOP}`);
    expect(host!.stopped).toBe(false);
    for (const service of ["desktop", "browser"]) {
      expect(texts(await run(`console.log(await nodeRepl.rpc('${service}', {}))`))[1]).toBe("ran");
    }
    // Esc between cells of a turn: the next command is refused once, then everything works again.
    host!.userStopped();
    expect(host!.stopped).toBe(true);
    expect(texts(await run("await nodeRepl.rpc('browser', {})")).at(-1)).toBe(STOP);
    expect(texts(await run("console.log(await nodeRepl.rpc('browser', {}))"))[1]).toBe("ran");
    // Resume in the menu, or a real turn end, clears a pending one.
    host!.userStopped();
    host!.userResumed();
    expect(texts(await run("console.log(await nodeRepl.rpc('desktop', {}))"))[1]).toBe("ran");
    host!.userStopped();
    await host!.turnEnded({ hook_event_name: "Stop" });
    expect(host!.stopped).toBe(false);
    // An idle agent (no turn in progress) is not told about an Esc that was not meant for it.
    host!.userStopped();
    expect(host!.stopped).toBe(false);
    expect(texts(await run("console.log(await nodeRepl.rpc('desktop', {}))"))[1]).toBe("ran");
    // The driver's own one-time refusal is retried when this host already told the agent.
    let refusals = 1;
    start({ services: { desktop: () => ({ handleRpc: async () => { if (refusals-- > 0) throw new Error(STOP); return "ran"; } }) } });
    await run("1");
    host!.userStopped();
    expect(texts(await run("await nodeRepl.rpc('desktop', {})")).at(-1)).toBe(STOP);
    expect(texts(await run("console.log(await nodeRepl.rpc('desktop', {}))"))[1]).toBe("ran");
  });
});
