// mcpapps: `tcu mcpapps open fixture.html` → a document-only tab the session can list and read.
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { McpAppsBackend, parseMcpappsArgs, pickHost } from "../../src/backends/mcpapps/index.js";
import { createBrowserService } from "../../src/service.js";
import { findTestChrome } from "./harness.js";

const exe = findTestChrome();
const S = { session_id: "s-1", turn_id: "t-1", session_context: "live" as const };

describe("tcu mcpapps open (args and host choice)", () => {
  it("turns a file into a file: URL and keeps http(s) URLs", () => {
    const d = mkdtempSync(join(tmpdir(), "ocm-"));
    writeFileSync(join(d, "a.html"), "<p>x</p>");
    expect(parseMcpappsArgs(["open", join(d, "a.html"), "--title", "App"])).toEqual({ url: pathToFileURL(join(d, "a.html")).href, title: "App" });
    expect(parseMcpappsArgs(["open", "https://example.com/app"])).toEqual({ url: "https://example.com/app", title: undefined });
    expect(() => parseMcpappsArgs(["open", join(d, "missing.html")])).toThrow(/No such file/);
    expect(() => parseMcpappsArgs([])).toThrow(/usage/);
    rmSync(d, { recursive: true });
  });

  it("prefers the host under our harness, else the newest", () => {
    const a = { pid: 10, controlSocket: "a", ancestors: [5, 1], startedAt: "2026-01-01T00:00:00Z" };
    const b = { pid: 11, controlSocket: "b", ancestors: [7, 1], startedAt: "2026-02-01T00:00:00Z" };
    expect(pickHost([a, b], [99, 5, 1])).toBe(a);
    expect(pickHost([a, b], [42])).toBe(b);
    expect(pickHost([], [5])).toBeUndefined();
  });
});

(exe ? describe : describe.skip)("mcpapps backend on Chrome for Testing", () => {
  let dir: string;
  let mcp: McpAppsBackend;
  let fixture: string;

  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), "ocm-"));
    fixture = join(dir, "fixture.html");
    writeFileSync(fixture, `<!doctype html><title>Fixture App</title><h1>Weather</h1><button onclick="this.textContent='done'">Refresh</button>`);
    mcp = new McpAppsBackend({ executable: exe, headless: true, userDataDir: join(dir, "profile"), sessionId: "s-1" });
  });
  afterAll(async () => {
    mcp?.close();
    await new Promise((r) => setTimeout(r, 300));
    rmSync(dir, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
  });

  it("opens a page as a document-only tab and blocks navigation", async () => {
    const info = await mcp.getInfo();
    expect(info).toMatchObject({ type: "mcpapps", name: "Other Mouse Apps", discoveryScope: "session", apiSupportOverrides: { "Tab.ax": false },
      executionPolicy: { documentOnly: true, clickDispatch: "synthetic" }, metadata: { sessionId: "s-1" } });
    const { url } = parseMcpappsArgs(["open", fixture]);
    const { id } = await mcp.open(url, "Weather app");
    const { tabs } = await mcp.getTabs(S);
    expect(tabs).toEqual([expect.objectContaining({ id, title: "Weather app" })]);
    const r = await mcp.executeCdp({ ...S, target: { tabId: id }, method: "Runtime.evaluate", commandParams: { expression: "document.querySelector('h1').textContent", returnByValue: true } });
    expect(r.result.value).toBe("Weather");
    await expect(mcp.executeCdp({ ...S, target: { tabId: id }, method: "Page.navigate", commandParams: { url: "https://example.com" } })).rejects.toThrow(/not available/);
    await expect(mcp.createTab()).rejects.toThrow();
    await mcp.turnEnded();
    expect((await mcp.getTabs(S)).tabs.length).toBe(1);
  }, 30_000);

  it("is listed by the browser service under browser_id mcpapps", async () => {
    const service = createBrowserService({ homeDir: dir, chromium: false, mcpapps: false, discoverSockets: false, backends: [mcp] });
    const ctx: any = { execId: "e", requestMeta: null, turn: { sessionId: "s-1", turnId: "t-1" }, write() {}, emitImage() {}, setResponseMeta() {}, signal: new AbortController().signal };
    const listed: any = await service.handleRpc({ method: "execute", params: { type: "list_tabs", browser_id: "mcpapps" } }, ctx);
    expect(listed.tabs.map((t: any) => t.title)).toEqual(["Weather app"]);
  }, 30_000);
});
