// Acceptance at the backend layer: Chrome for Testing + unpacked extension + native host, driven
// over the backend socket exactly as the browser service would. Skips when no Chrome for Testing / dist build exists.
import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { extensionId } from "../../src/native-host/install.js";
import { findTestChrome, HOST_MAIN, launchTestBrowser, RpcClient, sockets, waitFor, type TestBrowser } from "./harness.js";

const exe = findTestChrome();
const run = exe && existsSync(HOST_MAIN) ? describe : describe.skip;

const PAGE = `<!doctype html><title>Fixture</title>
<button id=b style="position:absolute;left:40px;top:40px;width:200px;height:60px" onclick="document.title='clicked'">Press me</button>
<a id=pop href="/popup" target="_blank" style="position:absolute;left:40px;top:140px">popup</a>
<iframe id=foreign src="chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/x.html"></iframe>`;

vi.setConfig({ testTimeout: 20_000 });

run("extension backend over the native host (Chrome for Testing)", () => {
  let browser: TestBrowser;
  let rpc: RpcClient;
  let server: Server;
  let origin = "";
  const S = { session_id: "s-1", turn_id: "t-1", session_context: "live" };

  beforeAll(async () => {
    server = createServer((req, res) => {
      res.setHeader("content-type", "text/html");
      res.end(req.url === "/popup" ? "<title>Popup</title>popup" : PAGE);
    });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
    origin = `http://127.0.0.1:${(server.address() as any).port}`;
    browser = await launchTestBrowser(exe!);
    const sock = await waitFor(() => sockets(browser.socketDir)[0], 20_000, "native host socket");
    rpc = await RpcClient.open(sock);
  }, 40_000);

  afterAll(async () => {
    rpc?.close();
    await browser?.close();
    server?.close();
  }, 20_000);

  const cdp = (tabId: string, method: string, commandParams: Record<string, unknown> = {}) =>
    rpc.call("executeCdp", { ...S, target: { tabId }, method, commandParams });
  const evaluate = async (tabId: string, expression: string) =>
    (await cdp(tabId, "Runtime.evaluate", { expression, returnByValue: true })).result.value;
  const chromeCall = (namespace: string, method: string, ...args: unknown[]) =>
    rpc.call("executeUnhandledCommand", { ...S, capability: "management", command: "call", args: { namespace, method, args } }).then((r) => r.value);

  it("answers getInfo from the extension's hello", async () => {
    const info = await rpc.call("getInfo");
    expect(info).toMatchObject({
      type: "extension", family: "chrome", name: "Chrome (Default)",
      capabilities: { browser: ["viewport", "management"], tab: ["cdp"] },
      apiSupportOverrides: { "BrowserUser.getTabContext": true },
    });
    expect(info.metadata.extensionInstanceId).toMatch(/^[0-9a-f-]{36}$/);
    expect(await rpc.call("ping")).toBe("pong");
    expect(extensionId()).toBe("ebamfbbpkbgbapogbmokhkfbhmlembke");
  });

  let tabA = "";
  it("creates an inactive agent tab in a group titled by nameSession", async () => {
    await rpc.call("nameSession", { ...S, name: "🔎 Test" });
    tabA = (await rpc.call("createTab", S)).id;
    const tab = await chromeCall("tabs", "get", Number(tabA));
    expect(tab.active).toBe(false);
    expect(tab.groupId).toBeGreaterThan(-1);
    expect(tab.mutedInfo.muted).toBe(true);
    expect((await chromeCall("tabGroups", "get", tab.groupId)).title).toBe("🔎 Test");
    expect((await rpc.call("getTabs", S)).tabs.map((t: any) => t.id)).toEqual([tabA]);
    expect((await rpc.call("getUserTabs", S)).tabs.some((t: any) => t.id === tabA)).toBe(false);
  });

  it("drives the page over CDP: navigate, AX tree, click", async () => {
    await cdp(tabA, "Page.enable");
    await cdp(tabA, "Page.navigate", { url: `${origin}/` });
    await waitFor(async () => (await evaluate(tabA, "document.readyState")) === "complete", 10_000, "load");
    expect((await rpc.call("getCommittedTabUrl", { ...S, tabId: tabA })).url).toBe(`${origin}/`);
    const { nodes } = await cdp(tabA, "Accessibility.getFullAXTree");
    expect(nodes.some((n: any) => n.role?.value === "button" && n.name?.value === "Press me")).toBe(true);
    rpc.notify("moveMouse", { ...S, tabId: tabA, x: 100, y: 70 });
    for (const type of ["mousePressed", "mouseReleased"])
      await cdp(tabA, "Input.dispatchMouseEvent", { type, x: 100, y: 70, button: "left", clickCount: 1 });
    expect(await evaluate(tabA, "document.title")).toBe("clicked");
    // The cursor overlay landed (closed shadow root host, no pointer events).
    expect(await evaluate(tabA, "getComputedStyle(document.querySelector('tcu-agent-cursor')).pointerEvents")).toBe("none");
    expect(rpc.events.some((e) => e.method === "onCDPEvent" && e.params.source.tabId === tabA)).toBe(true);
    // The monitor blanked the foreign-extension iframe.
    await waitFor(async () => (await evaluate(tabA, "document.getElementById('foreign').getAttribute('srcdoc')")) === "", 5_000, "iframe blanked");
  });

  it("refuses raw-CDP escapes", async () => {
    await expect(cdp(tabA, "Target.exposeDevToolsProtocol", {})).rejects.toThrow(/not allowed/);
    await expect(cdp(tabA, "Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: false })).rejects.toThrow(/flatten/);
    await expect(rpc.call("executeCdp", { ...S, session_id: "other", target: { tabId: tabA }, method: "Runtime.enable" })).rejects.toThrow(/not part of this session/);
  });

  it("moves >1 MiB both ways through the chunked native port", async () => {
    // host → extension: a 1.5 MB request; extension → host: a >1 MiB PNG.
    expect(await evaluate(tabA, `'${"a".repeat(1_500_000)}'.length`)).toBe(1_500_000);
    await evaluate(tabA, `(() => { const c = document.createElement('canvas'); c.width = 1200; c.height = 800;
      const x = c.getContext('2d'); const d = x.createImageData(1200, 800); crypto.getRandomValues(d.data.subarray(0, 65536));
      for (let i = 65536; i < d.data.length; i += 65536) d.data.set(crypto.getRandomValues(new Uint8Array(Math.min(65536, d.data.length - i))), i);
      for (let i = 3; i < d.data.length; i += 4) d.data[i] = 255; x.putImageData(d, 0, 0);
      c.style = 'position:absolute;left:0;top:0'; document.body.append(c); return 1; })()`);
    const shot = await cdp(tabA, "Page.captureScreenshot", { format: "png" });
    const png = Buffer.from(shot.data, "base64");
    expect(png.length).toBeGreaterThan(1024 * 1024);
    expect(png.subarray(0, 4).toString("hex")).toBe("89504e47");
  }, 30_000);

  it("adopts popups into the session", async () => {
    await evaluate(tabA, "document.querySelector('canvas')?.remove(); 1");
    const before = (await rpc.call("getTabs", S)).tabs.length;
    await evaluate(tabA, "document.getElementById('pop').click(); 1");
    await waitFor(async () => (await rpc.call("getTabs", S)).tabs.length > before, 5_000, "popup lease");
  });

  it("turn end closes agent tabs and keeps a deliverable, ungrouped and released", async () => {
    const tabB = (await rpc.call("createTab", S)).id;
    await rpc.call("markTab", { ...S, tabId: tabA, status: "deliverable" });
    await rpc.call("turnEnded", { session_id: S.session_id, turn_id: S.turn_id });
    const all = (await chromeCall("tabs", "query", {})).map((t: any) => String(t.id));
    expect(all).toContain(tabA);
    expect(all).not.toContain(tabB);
    expect((await chromeCall("tabs", "get", Number(tabA))).groupId).toBe(-1);
    expect((await rpc.call("getTabs", { ...S, turn_id: "t-2" })).tabs).toEqual([]);
    const { targetInfos } = await browser.cdp.send("Target.getTargets");
    expect(targetInfos.filter((t: any) => t.type === "page" && t.attached)).toEqual([]);
  });

  it("killing the native host detaches every debugger within 35 s", async () => {
    const S2 = { ...S, turn_id: "t-2" };
    const tab = (await rpc.call("createTab", S2)).id;
    await rpc.call("executeCdp", { ...S2, target: { tabId: tab }, method: "Runtime.evaluate", commandParams: { expression: "1" } });
    const attachedPages = async () => (await browser.cdp.send("Target.getTargets")).targetInfos.filter((t: any) => t.type === "page" && t.attached);
    expect((await attachedPages()).length).toBe(1);
    const old = sockets(browser.socketDir)[0]!;
    const hostPid = Number(execFileSync("lsof", ["-t", old]).toString().trim().split("\n")[0]);
    const t0 = Date.now();
    process.kill(hostPid, "SIGKILL");
    await waitFor(async () => (await attachedPages()).length === 0, 35_000, "debugger detach");
    // port.onDisconnect fires as soon as the host dies, so this is ~immediate; the 30 s heartbeat is the backstop.
    expect(Date.now() - t0).toBeLessThan(5_000);
    // The extension reconnects and Chrome starts a fresh host with a new socket.
    const fresh = await waitFor(() => sockets(browser.socketDir).find((p) => p !== old), 15_000, "host restart");
    rpc.close();
    rpc = await RpcClient.open(fresh);
    expect((await rpc.call("getInfo")).type).toBe("extension");
  }, 60_000);
});
