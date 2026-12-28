// Browser E2E on managed Chromium (headless, temp profile) against a local fixture site.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import { startSite } from "./fixture-site.js";
import { chromiumPath, startHarness } from "./harness.js";

const exe = chromiumPath();
const run = exe && existsSync(exe) ? describe : describe.skip;

run("managed Chromium (iab)", () => {
  let site: Awaited<ReturnType<typeof startSite>>;
  let h: Awaited<ReturnType<typeof startHarness>>;
  let browser: any;
  const idx = (state: string, re: RegExp) => {
    const line = state.split("\n").find((l) => re.test(l));
    if (!line) throw new Error(`no line matching ${re} in:\n${state}`);
    return Number(/^\t*[~+]?\t*(\d+) /.exec(line)![1]);
  };

  beforeAll(async () => {
    site = await startSite();
    h = await startHarness();
    browser = await h.agent.browsers.get("iab");
  }, 60_000);
  afterAll(async () => { await h?.close(); await site?.close(); });

  test("locator actions draw one click-through pointer and reinstall it after navigation", async () => {
    const tab = await browser.tabs.new();
    try {
      for (let i = 0; i < 2; i++) {
        await tab.goto(site.url + "/form?visit=" + i);
        await tab.playwright.locator("#name").fill("Ada");
        await tab.playwright.getByRole("button", { name: "Submit" }).click();
        expect(await tab.playwright.locator("tcu-agent-cursor").count()).toBe(1);
        expect(await tab.playwright.locator("#out").textContent({})).toBe("Hello Ada");
      }
    } finally { await tab.close(); }
  });

  test("viewer keeps separate cards, reuses a ticket and retires it on close or turn end", async () => {
    const frames: { ticket: string; name: string; data?: string }[] = [];
    const local = await startHarness({ enabled: () => true, send: async (frame) => { frames.push(frame); } });
    try {
      const b = await local.agent.browsers.get("iab");
      const a = await b.tabs.new(), other = await b.tabs.new();
      await a.goto(site.url + "/form");
      await other.goto(site.url + "/form");
      await local.service.afterExec(local.ctx);
      expect(frames).toHaveLength(2);
      expect(frames[0]!.ticket).not.toEqual(frames[1]!.ticket);
      expect(frames.every((f) => f.data?.startsWith("/9j/"))).toBe(true);
      await a.playwright.locator("#name").fill("Ada");
      await local.service.afterExec(local.ctx);
      expect(frames[2]!.ticket).toEqual(frames[0]!.ticket);
      await a.close();
      expect(frames[3]).toMatchObject({ ticket: frames[0]!.ticket });
      expect(frames[3]!.data).toBeUndefined();
      await expect(local.service.revealPreview(frames[0]!.ticket)).rejects.toThrow(/ended/);
      await local.service.revealPreview(frames[1]!.ticket);
      await local.service.turnEnded(local.turn);
      await expect(local.service.revealPreview(frames[1]!.ticket)).rejects.toThrow(/ended/);
    } finally { await local.close(); }
  }, 30_000);

  test("list browsers and docs", async () => {
    const list = await h.agent.browsers.list();
    expect(list).toEqual([{ id: "iab", name: "Other Mouse Browser", type: "iab", metadata: { sessionId: "e2e-session" } }]);
    const doc = await browser.documentation();
    expect(doc).toContain("## API reference (Other Mouse Browser)");
    expect(doc).not.toContain("ax: AXAPI;");
    expect(typeof browser.tabs.new).toBe("function");
    expect(browser.user).toBeUndefined();
  });

  test("create, goto, state header, click, type, diff", async () => {
    const tab = await browser.tabs.new();
    expect(typeof tab.ax.click).toBe("function");
    expect(tab.cua).toBeUndefined();
    await tab.goto(`${site.url}/form`);
    const state: string = await tab.ax.get("state", { disableDiffing: true });
    expect(state.split("\n")[0]).toBe(`Browser tab: ${tab.id}, Title: "Form", URL: "${site.url}/form".`);
    expect(state).toMatch(/text field \(settable\).*Name/);
    // credential redaction: password and email values never appear
    expect(state).not.toContain("hunter2");
    expect(state).not.toContain("me@example.com");
    expect(state).toContain("<redacted>");
    const name = idx(state, /text field.*Name/);
    await tab.ax.typeText(name, "Ada");
    await tab.ax.click(idx(state, /button Submit/));
    const diff: string = await tab.ax.get("state");
    expect(diff).toContain("Hello Ada");
    expect(await tab.playwright.locator("#out").textContent({})).toBe("Hello Ada");
    // setValue on checkbox and select
    await tab.ax.setValue(idx(state, /checkbox/), "1");
    expect(await tab.playwright.evaluate(() => (document.getElementById("agree") as HTMLInputElement).checked)).toBe(true);
    // no-change sentinel on an unchanged large-enough tree is subject to thresholds; just check it renders
    expect(typeof (await tab.ax.get("state"))).toBe("string");
    await tab.close();
  }, 60_000);

  test("stale index after navigation gives the previous-page error with fresh state", async () => {
    const tab = await browser.tabs.new();
    await tab.goto(`${site.url}/`);
    const state: string = await tab.ax.get("state", { disableDiffing: true });
    const link = idx(state, /Form page/);
    await tab.goto(`${site.url}/next`);
    const err = await tab.ax.click(link).then(() => null, (e: Error) => e);
    expect(err?.message).toMatch(new RegExp(`^Accessibility element ${link} belongs to a previous page\\n\\nBrowser tab: ${tab.id}, Title: "Next"`));
    expect(err?.message).toContain("Second page");
    await tab.close();
  }, 60_000);

  test("JS dialog handled via click(i)", async () => {
    const tab = await browser.tabs.new();
    await tab.goto(`${site.url}/dialog`);
    const s1: string = await tab.ax.get("state", { disableDiffing: true });
    await tab.ax.click(idx(s1, /button Ask/));
    const s2: string = await tab.ax.get("state");
    expect(s2).toContain("127.0.0.1");
    expect(s2).toContain("Delete everything?");
    expect((await tab.getJsDialog())?.type).toBe("confirm");
    const shot = await tab.ax.get("both");
    expect(shot.screenshot).toBeUndefined();
    await tab.ax.click(idx(s2, /button OK/));
    expect(await tab.getJsDialog()).toBeUndefined();
    const s3: string = await tab.ax.get("state", { disableDiffing: true });
    expect(s3).toContain("yes");
    await tab.close();
  }, 60_000);

  test("upload via filechooser", async () => {
    const tab = await browser.tabs.new();
    await tab.goto(`${site.url}/upload`);
    const s: string = await tab.ax.get("state", { disableDiffing: true });
    const file = join(h.home, "hello.txt");
    writeFileSync(file, "hi");
    const chooser = tab.playwright.waitForEvent("filechooser");
    await tab.ax.click(idx(s, /File/));
    const fc = await chooser;
    expect(fc.isMultiple()).toBe(false);
    await fc.setFiles(file);
    expect(await tab.playwright.locator("#n").textContent({})).toBe("hello.txt");
    await tab.close();
  }, 60_000);

  test("download path", async () => {
    const tab = await browser.tabs.new();
    await tab.goto(`${site.url}/download`);
    const s: string = await tab.ax.get("state", { disableDiffing: true });
    const dl = tab.playwright.waitForEvent("download");
    await tab.ax.click(idx(s, /Get file/));
    const path = await (await dl).path({});
    expect(path).toBeTruthy();
    expect(readFileSync(path, "utf8")).toBe("downloaded content\n");
    await tab.close();
  }, 60_000);

  test("screenshot is a JPEG", async () => {
    const tab = await browser.tabs.new();
    await tab.goto(`${site.url}/`);
    const bytes: Uint8Array = await tab.ax.get("screenshot");
    expect([bytes[0], bytes[1], bytes[2]]).toEqual([0xff, 0xd8, 0xff]);
    expect((await tab.playwright.domSnapshot())).toMatch(/heading "Fixture home"/);
    await tab.close();
  }, 60_000);

  test("turn end closes unmarked tabs and keeps marked ones", async () => {
    const a = await browser.tabs.new();
    const b = await browser.tabs.new();
    const c = await browser.tabs.new();
    await b.markHandoff();
    await c.markDeliverable();
    await h.service.turnEnded(h.turn);
    const ids = (await browser.tabs.list()).map((t: any) => t.id);
    expect(ids).not.toContain(a.id);
    expect(ids).toContain(b.id);
    expect(ids).not.toContain(c.id); // deliverable: released to the user, no longer an agent tab
  }, 60_000);
});
