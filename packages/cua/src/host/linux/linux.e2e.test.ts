// Linux E2E: the real `cua` kernel API → desktop service → DriverClient → tcu-linux-driver
// → gedit over X11 + AT-SPI. Runs only with TCU_E2E=1 on Linux; see native/linux/e2e/run.sh for the container recipe.
import { describe, expect, it } from "vitest";
import { DriverClient } from "../../driver.js";
import { createDesktopService } from "../../desktop.js";
import { createCua } from "../../kernel/cua.js";
import { fakeNodeRepl } from "../../../test/helpers.js";

const run = process.env.TCU_E2E === "1" && process.platform === "linux";
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

describe.skipIf(!run)("linux e2e (gedit)", () => {
  it("drives gedit through cua", { timeout: 120_000 }, async () => {
    const desktop = createDesktopService({ target: "linux" });
    const { nodeRepl, writes, images } = fakeNodeRepl({ desktop }, { TCU_PLATFORM: "linux" });
    const { cua } = (await createCua(nodeRepl as never, { browser: false, computer: true })) as { cua: any };
    expect(cua.computer.target).toBe("linux");

    await cua.computer.launch_app({ app: "gedit" });
    // The host's private driver refuses a client without the launch token (what model code would be).
    const intruder = new DriverClient({ socketPath: (desktop.driver as DriverClient).socketPath, launch: false });
    await expect(intruder.ping()).rejects.toMatchObject({ code: -10000 });
    intruder.close();
    let win: { id: number; app: string; title?: string } | undefined;
    for (let i = 0; i < 100 && !win; i++) {
      win = ((await cua.listWindows({ emit: false })) as typeof win[]).find((w) => w?.app.includes("gedit"));
      if (!win) await sleep(200);
    }
    expect(win, "gedit window").toBeTruthy();
    expect((await cua.listApps({ emit: false })).find((a: any) => a.id === win!.app)).toMatchObject({ isRunning: true });

    const app = await cua.getApp({ windowId: win!.id });
    const first = writes.at(-1)!.text;
    expect(first.startsWith("Accessibility source: at_spi\n0 frame ")).toBe(true);
    const field = Number(/^\t*(\d+) text \([^)]*settable/m.exec(first)?.[1]);
    expect(Number.isInteger(field)).toBe(true);

    await app.typeText("hello tcu", field);
    expect(await app.getAXState()).toMatch(/text \([^)]*settable[^)]*\) Value: hello tcu/);
    expect(await app.typeCharacters(" + more")).toEqual({ charactersSent: 7 });
    expect(await app.getAXState()).toContain("Value: hello tcu + more");

    // Enough lines to scroll, then scroll by pixels and see the pixels move.
    await app.paste(Array.from({ length: 120 }, (_, i) => `line ${i}`).join("\n"));
    await app.pressKey("ctrl+Home");
    const top = await app.getScreenshot();
    expect([...top.slice(0, 3)]).toEqual([0xff, 0xd8, 0xff]);
    await app.scroll([300, 300], "down", { pixels: 600 });
    const scrolled = await app.getScreenshot();
    expect(Buffer.compare(Buffer.from(top), Buffer.from(scrolled))).not.toBe(0);
    expect(images.length).toBeGreaterThanOrEqual(2);

    // Coordinate click moves the caret into the middle of the document.
    await app.click([300, 300]);
    await app.typeCharacters("Z");
    const value = /text \([^)]*settable[^)]*\) Value: (.*)$/m.exec(await app.getAXState({ disableDiffing: true }))![1]!;
    expect(value.includes("Z") && !value.endsWith("Z"), value.slice(-60)).toBe(true);

    await expect(app.selectText(field, "hello")).rejects.toThrow("selectText is unavailable on Linux.");
    await expect(app.setValue(field, "x")).rejects.toThrow("setValue is unavailable on Linux; use click, pressKey, and typeText.");
    await expect(app.click(99_999)).rejects.toThrow("Unknown element ID 99999 for this window; refresh get_window_state()");
    await expect(cua.getApp({ windowId: 1 })).rejects.toThrow("Window 1 is unavailable.");

    // Quitting raises the unsaved-changes dialog; the binding follows the focused modal.
    await app.pressKey("ctrl+q");
    await sleep(500);
    const dialog = await app.getAXState();
    const discard = /^\t*(\d+) .*Close without Saving/m.exec(dialog)?.[1];
    expect(discard, dialog).toBeTruthy();
    await app.click(Number(discard));
    let open = true;
    for (let i = 0; i < 50 && open; i++) {
      open = (await cua.listWindows({ emit: false })).some((w: any) => w.id === win!.id);
      if (open) await sleep(100);
    }
    expect(open).toBe(false);
  });
});
