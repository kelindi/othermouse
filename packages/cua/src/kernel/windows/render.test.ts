import { describe, expect, it } from "vitest";
import { condense, renderWindowsTree, windowsResult, type WinNode } from "./render.js";

describe("windows AX renderer", () => {
  it("condenses, names roles and states, and orders labels", () => {
    const long = "x".repeat(150);
    const tree: WinNode = {
      id: "0", control_type: "Window", name: "W", enabled: true, children: [
        { id: "1", control_type: "Pane", enabled: true, children: [{ id: "2", control_type: "Pane", enabled: true }] }, // empty → gone
        { id: "3", control_type: "Custom", enabled: true, children: [ // one child → collapsed
          { id: "4", control_type: "Button", name: "OK", enabled: true, actions: ["Invoke", "Toggle"],
            children: [{ id: "5", control_type: "Text", name: "OK", enabled: true }] }, // already the parent's name
        ] },
        { id: "6", control_type: "Text", name: "Hello", enabled: true },
        { id: "7", control_type: "Text", name: "world", enabled: true }, // merged into 6
        { id: "8", control_type: "CheckBox", name: "Wrap", enabled: true, focused: true, toggle: "off", actions: ["Toggle"] },
        { id: "9", control_type: "MenuItem", name: "File", enabled: false, expand: "collapsed", actions: ["Expand"] },
        { id: "10", control_type: "Edit", help_text: "Notes", value: "a\tb\nc", settable: true, enabled: true },
        { id: "11", control_type: "Group", name: "Side", enabled: true, children: [{ id: "12", control_type: "Hyperlink", name: long, help_text: "short", enabled: true }] },
      ],
    };
    expect(renderWindowsTree(tree)).toBe([
      "0 window W",
      "\t4 button OK, Secondary Actions: Toggle",
      "\t6 text Hello world",
      "\t8 check box (focused, unchecked) Wrap, Secondary Actions: Toggle",
      "\t9 menu item (collapsed, disabled) File, Secondary Actions: Expand",
      "\t10 edit (settable) Description: Notes, Value: a\\tb\\nc",
      "\t11 group Side",
      `\t\t12 hyperlink Description: short, ${long}`,
    ].join("\n"));
    expect(condense({ id: "0", control_type: "Pane" })).toHaveLength(1); // the root always stays
  });

  it("builds the Windows result shape", () => {
    const tree: WinNode = { id: "0", control_type: "Window", name: "W", children: [{ id: "1", control_type: "Document", name: "Text editor", value: "hi", focused: true, settable: true }] };
    expect(windowsResult({ window: 5, tree, focused_id: "1", document_text: "hi", selected_text: "h" })).toEqual({
      window: 5, tree: "0 window W\n\t1 document (focused, settable) Text editor, Value: hi", focused_element: "1 document (settable) Text editor", selected_text: "h",
    });
    expect(windowsResult({ window: 5, tree: null })).toEqual({ window: 5, tree: null });
    expect(windowsResult({ tree, document_text: "long text" }).document_text).toBe("long text");
  });
});
