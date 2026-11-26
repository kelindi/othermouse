// Site-specific instructions: domain glob → hint text, attached to the first
// observation of a matching page. Table lives in site-instructions.json (empty by default; add entries as needed).
import { readFileSync } from "node:fs";

interface Entry { match: string; text: string }
let table: Entry[] | undefined;

function load(): Entry[] {
  if (!table) {
    // Read from src/ whether running from src (tests) or dist (build output does not copy json).
    for (const rel of ["./site-instructions.json", "../src/site-instructions.json"]) {
      try { table = JSON.parse(readFileSync(new URL(rel, import.meta.url), "utf8")); break; } catch { /* next */ }
    }
    table ??= [];
  }
  return table!;
}

const glob = (g: string) => new RegExp("^" + g.split("*").map((s) => s.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*") + "$", "i");

export function siteInstructionsFor(url: string): string | undefined {
  let host: string;
  try {
    const u = new URL(url);
    if (u.protocol !== "http:" && u.protocol !== "https:") return undefined;
    host = u.hostname;
  } catch { return undefined; }
  // Never for localhost / link-local.
  if (host === "localhost" || host === "127.0.0.1" || host === "[::1]" || host.startsWith("169.254.")) return undefined;
  return load().find((e) => glob(e.match).test(host))?.text;
}
