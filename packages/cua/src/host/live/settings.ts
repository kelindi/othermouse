import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

// Settings grants label-only live actions to named apps. Never inherit an HTTP
// provider, image flag, fallback, or checkpoint directory for these grants.
export const appleOnly = Object.freeze({
  TCU_LIVE_PROVIDER: "apple", TCU_LIVE_NATIVE: "1", TCU_LIVE_PLAN: "1",
});

export function onDeviceApps(env: NodeJS.ProcessEnv): string[] {
  // Explicitly injected environments (including tests) must not read the user's home.
  if (env !== process.env && !env.TCU_HOME) return [];
  try {
    const home = env.TCU_HOME || join(homedir(), ".tcu");
    const settings = JSON.parse(readFileSync(join(home, "config.json"), "utf8")).onDeviceIntelligence;
    if (settings?.enabled !== true || !Array.isArray(settings.apps) ||
        !settings.apps.every((id: unknown) => typeof id === "string" && /^[a-zA-Z0-9.-]+$/.test(id))) return [];
    return settings.apps;
  } catch { return []; }
}
