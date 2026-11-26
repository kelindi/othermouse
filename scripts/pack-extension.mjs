#!/usr/bin/env node
// Chrome Web Store upload: packages/browser/extension as a zip, minus the manifest's `key` (the store assigns its own
// ID and rejects uploads that carry one) and minus TESTING.md. Writes build/othermouse-chrome-<version>.zip.
// Usage: node scripts/pack-extension.mjs
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { join, resolve } from "node:path";

const root = resolve(import.meta.dirname, "..");
const src = join(root, "packages/browser/extension");
const out = join(root, "build");
const stage = join(out, "chrome-extension");
rmSync(stage, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
cpSync(src, stage, { recursive: true, filter: (p) => !p.endsWith("TESTING.md") && !p.endsWith(".DS_Store") });
const manifest = JSON.parse(readFileSync(join(stage, "manifest.json"), "utf8"));
delete manifest.key;
writeFileSync(join(stage, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n");
const zip = join(out, `othermouse-chrome-${manifest.version}.zip`);
rmSync(zip, { force: true });
execFileSync("zip", ["-qr", "-X", zip, "."], { cwd: stage });
rmSync(stage, { recursive: true, force: true });
console.log(zip);
