import { describe, expect, it } from "vitest";
import { planCell } from "../src/kernel/cell.js";

describe("planCell", () => {
  it("collects top-level bindings including destructuring and nested var", () => {
    const p = planCell("const {a, b: [c, ...d]} = o; let e; function f(){} class G {} if (x) { var h = 1; let i = 2 } for (var j of k) {}", new Map(), { key: "K" });
    expect([...p.bindings]).toEqual([["a", "const"], ["c", "const"], ["d", "const"], ["e", "let"], ["f", "function"], ["G", "class"], ["h", "var"], ["j", "var"]]);
    expect(p.source).toContain("var h = K.c([\"h\"], 1)");
    expect(p.source).toContain("export { a, c, d, e, f, G, h, j }");
  });

  it("carries previous bindings and flips assigned consts to let with a warning", () => {
    const prev = new Map([["x", "const"], ["y", "const"], ["z", "let"]] as const);
    const p = planCell("x = 2; const y = 3;", prev, { key: "K" });
    expect(p.source).toContain('import * as __prev from "@prev";\nlet x = __prev.x;\nlet z = __prev.z;');
    expect(p.warnings).toEqual([
      "Warning: x was declared with const; use let for reassignable variables.",
      "Warning: y was declared with const; use let for reassignable variables.",
    ]);
  });

  it("rejects static imports with the exact message", () => {
    expect(() => planCell('import fs from "node:fs";', new Map(), { key: "K" })).toThrow(
      'Top-level static import "node:fs" is not supported in node_repl. Use await import("node:fs") instead.',
    );
  });
});
