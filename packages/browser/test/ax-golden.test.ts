// Golden corpus: every testdata/ax/browser/*.json case rendered by our renderer must equal its snapshot
// <case>.expected.txt byte for byte (steps chained).
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { createRevision, type Revision } from "../src/ax/renderer.js";

const dir = fileURLToPath(new URL("../../../testdata/ax/browser/", import.meta.url));
const cases = fs.readdirSync(dir).filter((f) => f.endsWith(".json") && fs.existsSync(path.join(dir, f.replace(/\.json$/, ".expected.txt"))));

export function renderCase(steps: { full?: boolean; envelope: unknown }[]): string {
  let prev: Revision | null = null;
  return steps
    .map((step, i) => {
      // Thresholds are pinned to the defaults so the corpus does not depend on the environment.
      prev = createRevision(prev, step.envelope, { full: step.full ?? false, minSavedBytes: 1000, minSavedRatio: 0.3 });
      return `=== step ${i}\n${prev.text}`;
    })
    .join("\n");
}

describe("ax golden corpus", () => {
  it("has cases", () => expect(cases.length).toBeGreaterThan(0));
  for (const f of cases)
    it(f, () => {
      const { steps } = JSON.parse(fs.readFileSync(path.join(dir, f), "utf8"));
      expect(renderCase(steps)).toBe(fs.readFileSync(path.join(dir, f.replace(/\.json$/, ".expected.txt")), "utf8"));
    });
});
