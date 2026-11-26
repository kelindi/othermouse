// Kernel banner target: `await import("@tcu/cua/globals")` installs globalThis.cua.
import { createCua } from "./cua.js";
import type { NodeRepl } from "./emitter.js";

const nodeRepl = (globalThis as { nodeRepl?: NodeRepl }).nodeRepl;
const raw = nodeRepl?.env?.TCU_ENABLED_SURFACES;
if (raw === undefined) throw new Error("TCU_ENABLED_SURFACES is required");
const surfaces = new Set(raw.split(",").map((s) => s.trim()).filter(Boolean));
for (const s of surfaces) if (s !== "browser" && s !== "computer") throw new Error(`unknown TCU_ENABLED_SURFACES surface=${s}`);

const { cua, agent } = await createCua(nodeRepl!, { browser: surfaces.has("browser"), computer: surfaces.has("computer") });
cua.initialize = cua.getState;
(globalThis as Record<string, unknown>).cua = cua;
if (agent) (globalThis as Record<string, unknown>).agent = agent;

export {};
