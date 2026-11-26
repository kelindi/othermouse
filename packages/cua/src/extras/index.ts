// `tcu extras <name>` dispatcher. Each feature lives in ./<name>/server.ts and exports `run(args): Promise<void>` (args = argv after the name).
export const EXTRAS = ["messages", "calendar", "history", "record"] as const;

/** `tcu extras <name> …`: runs until the MCP client disconnects. */
export async function runExtras([name, ...rest]: string[] = []): Promise<void> {
  if (!EXTRAS.includes(name as (typeof EXTRAS)[number])) {
    throw new Error(`Unknown extras server: ${String(name)}. Expected one of: ${EXTRAS.join(", ")}.`);
  }
  const mod = (await import(`./${name}/server.js`)) as { run?: (args: string[]) => Promise<void> };
  if (typeof mod.run !== "function") throw new Error(`Extras server ${name} does not export run().`);
  await mod.run(rest);
}

/** `tcu appshot …` (./appshot/cli.ts exports `run(args): Promise<number | void>`). */
export async function runAppshot(args: string[] = []): Promise<number | void> {
  const spec = "./appshot/cli.js";
  const mod = (await import(spec).catch(() => ({}))) as { run?: (a: string[]) => Promise<number | void> };
  if (typeof mod.run !== "function") throw new Error("tcu appshot is not available in this build.");
  return mod.run(args);
}
