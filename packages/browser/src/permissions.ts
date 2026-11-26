// Site limits: the `denied` list of config.json. Sites need no approval from the user; the agent asks before
// sensitive steps (packages/cua/docs/confirmations.md).
import { readFileSync } from "node:fs";
import { join } from "node:path";

export interface BrowserConfig {
  origins: { denied: string[] };
  fullCdpAccessEnabled: boolean;
}

const readJson = (p: string) => { try { return JSON.parse(readFileSync(p, "utf8")); } catch { return undefined; } };

export class SitePermissions {
  constructor(private readonly dir: string) {}

  config(): BrowserConfig {
    const c = readJson(join(this.dir, "config.json")) ?? {};
    const denied = Array.isArray(c.origins?.denied) ? c.origins.denied.filter((o: unknown): o is string => typeof o === "string") : [];
    return { origins: { denied }, fullCdpAccessEnabled: c.fullCdpAccessEnabled === true };
  }

  /** Throws the model-visible refusal when `url` is on the denied list (an origin, a host or a hostname). */
  check(url: string): void {
    let u: URL;
    try { u = new URL(url); } catch { return; }
    if (u.protocol !== "http:" && u.protocol !== "https:") return; // about:blank, data: and chrome: pages are not origin-gated
    if (this.config().origins.denied.some((o) => o === u.origin || o === u.host || o === u.hostname)) {
      throw new Error(`Browser use is not allowed on ${u.origin}.`);
    }
  }
}
