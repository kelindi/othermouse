import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { ElementIds } from "../../host/linux/index.js";
import { condense, linuxStateText, renderLinuxTree, type LinuxNode } from "./render.js";

const fixture = (name: string) => new URL(`./fixtures/${name}`, import.meta.url);

describe("linux AX renderer", () => {
  // Recorded from gedit 48 on X11 (native/linux/e2e): raw driver output → host id compaction → text.
  for (const name of ["gedit-main", "gedit-unfollowed", "gedit-dialog"]) {
    it(`renders the recorded ${name} tree`, () => {
      const r = JSON.parse(readFileSync(fixture(`${name}.json`), "utf8"));
      new ElementIds().compact(r.window, r.ax_tree);
      expect(`${linuxStateText(r)}\n`).toBe(readFileSync(fixture(`${name}.expected.txt`), "utf8"));
    });
  }

  it("prunes, collapses, merges and labels", () => {
    const tree: LinuxNode = {
      id: "0", role: "frame", name: "Win", states: ["enabled", "active"], children: [
        { id: "1", role: "panel", states: ["enabled"], children: [{ id: "2", role: "filler", states: ["enabled"] }] }, // empty → pruned
        { id: "3", role: "filler", states: ["enabled"], children: [ // single child → collapsed
          { id: "4", role: "push button", name: "OK", states: ["enabled", "focusable"], actions: ["click", "showContextMenu"],
            children: [{ id: "5", role: "label", name: "OK", states: ["enabled"] }] }, // text already in the parent's labels
        ] },
        { id: "6", role: "label", name: "Hello", states: ["enabled"] },
        { id: "7", role: "label", name: "world", states: ["enabled"] }, // merged into 6
        { id: "8", role: "check box", name: "Remember", states: ["enabled", "checkable", "focused"], actions: ["toggle", "expand"] },
        { id: "9", role: "menu item", name: "Open", states: [] },
        { id: "10", role: "text", states: ["enabled", "editable"], value: "a\tb\nc", description: "Notes" },
      ],
    };
    expect(renderLinuxTree(tree)).toBe([
      "0 frame Win",
      "\t4 push button OK",
      "\t6 text Hello world",
      "\t8 check box (focused, unchecked) Remember, Secondary Actions: toggle, expand",
      "\t9 (disabled) Open",
      "\t10 text (settable) Description: Notes, Value: a\\tb\\nc",
    ].join("\n"));
  });

  it("keeps a labelled or interactive container and sorts long labels last", () => {
    const long = "x".repeat(150);
    const [n] = condense({ id: "0", role: "frame", states: ["enabled"], children: [
      { id: "1", role: "panel", name: "Sidebar", states: ["enabled"], children: [{ id: "2", role: "button", name: "A", states: ["enabled"] }] },
      { id: "3", role: "label", name: long, description: "short", states: ["enabled"] },
    ] });
    const text = renderLinuxTree(n!);
    expect(text).toContain("\t1 container Sidebar\n\t\t2 button A");
    expect(text).toContain(`\t3 text Description: short, ${long}`);
  });

  it("prefixes the source and the unfollowed modal; passes pre-rendered text through", () => {
    expect(linuxStateText({ accessibility_source: "x11", ax_tree: { id: "0", role: "window", name: "xclock", states: ["enabled"] } }))
      .toBe("Accessibility source: x11\n0 window xclock");
    expect(linuxStateText({ ax_tree: { id: "0", role: "frame", name: "W", states: ["enabled"] }, focused_modal: { id: 9, title: "Save?" } }))
      .toBe("Accessibility source: at_spi\nFocused modal window 9: Save?\n0 frame W");
    expect(linuxStateText({ accessibility_source: "at_spi", ax_tree: "0 frame W" })).toBe("Accessibility source: at_spi\n0 frame W");
  });
});
