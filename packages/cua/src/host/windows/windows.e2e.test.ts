// Windows E2E (mirrors the Linux gedit run): the real `cua` kernel API → desktop service → DriverClient → named pipe →
// tcu-windows-driver.exe → Notepad over UI Automation. Runs only with TCU_E2E=1 on Windows; see native/windows/TESTING.md.
import { describe, expect, it } from "vitest";
import { createDesktopService } from "../../desktop.js";
import { createCua } from "../../kernel/cua.js";
import { fakeNodeRepl } from "../../../test/helpers.js";
import { unknownElement } from "../linux/index.js";

const run = process.env.TCU_E2E === "1" && process.platform === "win32";
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const FIELD = /^\t*(\d+) (?:edit|document) \([^)]*settable[^)]*\)/m;

describe.skipIf(!run)("windows e2e (Notepad)", () => {
  it("drives Notepad through cua", { timeout: 180_000 }, async () => {
    const desktop = createDesktopService({ target: "windows" });
    const { nodeRepl, writes, images } = fakeNodeRepl({ desktop }, { TCU_PLATFORM: "win32" });
    const { cua } = (await createCua(nodeRepl as never, { browser: false, computer: true })) as { cua: any };
    expect(cua.computer.target).toBe("windows");

    const before = new Set(((await cua.listWindows({ emit: false })) as { id: number }[]).map((w) => w.id));
    await cua.computer.launch_app({ app: "notepad" });
    type Win = { id: number; app: string; title?: string };
    let win: Win | undefined;
    for (let i = 0; i < 100 && !win; i++) {
      win = ((await cua.listWindows({ emit: false })) as Win[]).find((w) => w.app === "notepad" && !before.has(w.id));
      if (!win) await sleep(200);
    }
    expect(win, "a new Notepad window").toBeTruthy();
    expect((await cua.listApps({ emit: false })).find((a: any) => a.id === "notepad")).toMatchObject({ isRunning: true });

    const app = await cua.getApp({ windowId: win!.id });
    const first = writes.at(-1)!.text;
    expect(first.startsWith("0 window ")).toBe(true);
    const field = Number(FIELD.exec(first)?.[1]);
    expect(Number.isInteger(field), first).toBe(true);

    await app.click(field);
    await app.typeText("hello tcu");
    expect(await app.getAXState()).toContain("hello tcu");
    await app.setValue(field, "set by tcu");
    expect(await app.getAXState()).toContain("set by tcu");

    // Enough lines to scroll, then scroll by pixels and see the pixels move.
    await app.paste(Array.from({ length: 120 }, (_, i) => `line ${i}`).join("\n"));
    await app.pressKey("ctrl+Home");
    const top = await app.getScreenshot();
    expect([...top.slice(0, 3)]).toEqual([0xff, 0xd8, 0xff]);
    await app.scroll([300, 300], "down", { pixels: 600 });
    const scrolled = await app.getScreenshot();
    expect(Buffer.compare(Buffer.from(top), Buffer.from(scrolled))).not.toBe(0);
    expect(images.length).toBeGreaterThanOrEqual(2);

    // A coordinate click moves the caret into the text; typing lands there, not at the end.
    await app.pressKey("ctrl+End");
    await app.click([200, 160]);
    await app.typeText("Z");
    const value = /^\t*\d+ (?:edit|document) \([^)]*settable[^)]*\)[^\n]*Value: (.*)$/m.exec(await app.getAXState({ disableDiffing: true }))?.[1] ?? "";
    expect(value.includes("Z") && !value.endsWith("Z"), value.slice(-60)).toBe(true);

    await expect(app.selectText(field, "set")).rejects.toThrow("selectText is unavailable on Windows.");
    await expect(app.click(99_999)).rejects.toThrow(unknownElement("99999"));
    await expect(cua.getApp({ windowId: 1 })).rejects.toThrow("Window 1 is unavailable.");

    // Close: classic Notepad asks to save (the dialog shows up inside the window's tree); Windows 11 Notepad may not.
    await app.pressKey("alt+F4");
    await sleep(800);
    const dialog = await app.getAXState().catch(() => "");
    const discard = /^\t*(\d+) button[^\n]*Don't save/im.exec(dialog)?.[1];
    if (discard) await app.click(Number(discard));
    let open = true;
    for (let i = 0; i < 50 && open; i++) {
      open = (await cua.listWindows({ emit: false })).some((w: any) => w.id === win!.id);
      if (open) await sleep(100);
    }
    expect(open, dialog).toBe(false);
  });
});
