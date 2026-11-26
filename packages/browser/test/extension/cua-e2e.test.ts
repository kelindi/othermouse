// Acceptance through the real stack above the socket: cua browser glue (packages/cua kernel) → browser client →
// browser service → socket discovery → `tcu native-host` → extension → Chrome for Testing.
import { existsSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createBrowserApi } from "../../../cua/src/kernel/browser.js";
import { Emitter } from "../../../cua/src/kernel/emitter.js";
import { setupBrowserRuntime } from "../../src/client/index.js";
import { createBrowserService, type ExecContext } from "../../src/service.js";
import { findTestChrome, HOST_MAIN, launchTestBrowser, RpcClient, sockets, waitFor, type TestBrowser } from "./harness.js";

const exe = findTestChrome();
const PAGE = `<!doctype html><title>Fixture</title><main><h1>Hello</h1>
<button onclick="document.title='clicked';this.textContent='Pressed'">Press me</button></main>`;

(exe && existsSync(HOST_MAIN) ? describe : describe.skip)("cua → service → native host → extension", () => {
  let browser: TestBrowser;
  let server: Server;
  let origin = "";
  let service: ReturnType<typeof createBrowserService>;
  let cua: ReturnType<typeof createBrowserApi>;
  let probe: RpcClient;
  const turn = { sessionId: "cua-session", turnId: "t1" };
  const S = { session_id: turn.sessionId, turn_id: turn.turnId, session_context: "live" };
  const savedPaths = process.env.TCU_BROWSER_BACKEND_PATHS;

  beforeAll(async () => {
    server = createServer((_q, r) => { r.setHeader("content-type", "text/html"); r.end(PAGE); });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
    origin = `http://127.0.0.1:${(server.address() as any).port}`;
    browser = await launchTestBrowser(exe!);
    const sock = await waitFor(() => sockets(browser.socketDir)[0], 20_000, "native host socket");
    process.env.TCU_BROWSER_BACKEND_PATHS = sock;
    probe = await RpcClient.open(sock);
    service = createBrowserService({ homeDir: browser.tmp, chromium: false, mcpapps: false } as any);
    const ctx: ExecContext = {
      execId: "x1", requestMeta: null, turn, write: () => {}, emitImage: () => {}, setResponseMeta: () => {},
      signal: new AbortController().signal,
    };
    const agent: any = await setupBrowserRuntime({ rpc: (_s: string, req: unknown) => service.handleRpc(req as any, ctx), undocumentedApiMembers: ["Tab.ax"] } as any);
    cua = createBrowserApi(agent.browsers, new Emitter({} as any, "mac"));
  }, 60_000);

  afterAll(async () => {
    if (savedPaths === undefined) delete process.env.TCU_BROWSER_BACKEND_PATHS; else process.env.TCU_BROWSER_BACKEND_PATHS = savedPaths;
    probe?.close();
    service?.close();
    await browser?.close();
    server?.close();
  }, 20_000);

  const chromeCall = (namespace: string, method: string, ...args: unknown[]) =>
    probe.call("executeUnhandledCommand", { ...S, capability: "management", command: "call", args: { namespace, method, args } }).then((r) => r.value);

  let kept: any;
  it("listBrowsers, createBrowserTab with a session name, AX state and click", async () => {
    const list = await cua.listBrowsers();
    expect(list).toEqual([expect.objectContaining({ type: "extension", family: "chrome", name: "Chrome (Default)" })]);
    const tab: any = await cua.createBrowserTab("chrome", `${origin}/`, { sessionName: "🔎 Test" });
    const info = await chromeCall("tabs", "get", Number(tab.id));
    expect(info.active).toBe(false);
    expect((await chromeCall("tabGroups", "get", info.groupId)).title).toBe("🔎 Test");
    const state: string = await tab.getAXState({ disableDiffing: true });
    expect(state).toContain("Press me");
    const i = Number(/(\d+) button Press me/.exec(state)?.[1]);
    await tab.click(i);
    await waitFor(async () => (await chromeCall("tabs", "get", Number(tab.id))).title === "clicked", 5_000, "click effect");
    expect(await tab.getAXState()).toContain("Pressed");
    await tab.markDeliverable();
    kept = tab;
  }, 60_000);

  it("turn end closes agent tabs and keeps the deliverable", async () => {
    const other: any = await cua.createBrowserTab("chrome", `${origin}/`);
    await service.turnEnded(turn);
    const ids = (await chromeCall("tabs", "query", {})).map((t: any) => String(t.id));
    expect(ids).toContain(kept.id);
    expect(ids).not.toContain(other.id);
  }, 60_000);
});
