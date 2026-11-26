#!/usr/bin/env node
// `tcu` entry point (`othermouse` when bundled in Other Mouse.app as a Node SEA). Subcommands owned
// by other packages are loaded lazily from their package entry.
import { createRequire } from "node:module";
import { isSea } from "node:sea";

const NAME = isSea() ? "othermouse" : "tcu";
const DOCS_URL = "https://othermouse.com";
const delegated: Record<string, [pkg: string, fn: string, help: string]> = {
  tools: ["@tcu/cua", "runTools", "plain 10-tool computer-use MCP server (stdio), no REPL"],
  service: ["@tcu/cua", "runService", "ensure | status | permissions: start the native driver / show its state"],
  settings: ["@tcu/cua", "runSettings", "open the Settings window: cursor look, motion, banner, live viewer (macOS)"],
  extras: ["@tcu/cua", "runExtras", "messages | calendar | history | record: extra MCP servers (macOS)"],
  appshot: ["@tcu/cua", "runAppshot", "[app]: save the app's state + screenshot to ~/.tcu/appshots (macOS)"],
  lockscreen: ["@tcu/cua", "runLockscreen", "install | uninstall | status: opt-in auto-unlock plugin (macOS, admin)"],
  "native-host": ["@tcu/browser", "runNativeHost", "Chrome native messaging host (started by Chrome)"],
  mcpapps: ["@tcu/browser", "runMcpapps", "open <file.html|url> [--title T] in the mcpapps browser"],
};
const own: Record<string, string> = {
  mcp: "js REPL MCP server (stdio): the main entry for agent harnesses",
  "turn-ended": "[payload] [--previous-notify cmd…]: harness hook; ends the agent's turn",
  install: "claude | opencode | cursor | codex | chrome | chromium [--write <home>]: print or merge config",
  uninstall: "claude | codex | cursor | opencode | chrome | all [--write <home>] [--purge]: undo install",
};
const USAGE = () => {
  const lines = [...Object.entries(own), ...Object.entries(delegated).map(([k, v]) => [k, v[2]] as const)];
  return `${NAME}: Other Mouse\n\nusage: ${NAME} <command> [args]\n\n${lines.map(([k, v]) => `  ${k.padEnd(12)} ${v}`).join("\n")}\n\nDocs: ${DOCS_URL}. Quickstart: ${NAME} install claude --write ~\n`;
};

async function main(argv: string[]): Promise<number> {
  const [cmd, ...rest] = argv;
  if (cmd === undefined || cmd === "--help" || cmd === "-h" || cmd === "help") {
    process.stdout.write(USAGE());
    return 0;
  }
  if (cmd === "--version" || cmd === "-v") {
    process.stdout.write(`${(await import("./install.js")).cliVersion()}\n`);
    return 0;
  }
  // The commands that start or use the driver tell Other Mouse.app how to run `tcu install` (onboarding).
  if (["mcp", "service", "settings", "install"].includes(cmd)) {
    try {
      if (!process.env.VITEST) (await import("./install.js")).recordCli(); // tests must never write the real ~/.tcu
    } catch {} // best effort: never blocks the command
  }
  switch (cmd) {
    case "mcp": {
      const { runMcp } = await import("./host/mcp.js");
      await runMcp();
      return -1; // keep running until the client disconnects
    }
    case "turn-ended": {
      const { turnEndedCli } = await import("./turn-ended.js");
      await turnEndedCli(rest);
      return 0;
    }
    case "install": {
      const { installCli } = await import("./install.js");
      return installCli(rest);
    }
    case "uninstall": {
      const { uninstallCli } = await import("./install.js");
      return uninstallCli(rest);
    }
    // Hidden, for the bundled binary only (it cannot run a .js path): the REPL kernel child (host/kernel-process.ts)
    // and playwright-core's installer (`install chromium`, @tcu/browser install-chromium.ts).
    case "__kernel": {
      const why = await (await import("./kernel/sandbox-check.js")).sandboxRefusal(); // never unsandboxed
      if (why) {
        process.stderr.write(`${NAME} __kernel: ${why}\n`);
        return 1;
      }
      await import("./kernel/main.js");
      return -1;
    }
    case "__playwright": {
      process.argv.splice(2, 1);
      const req = createRequire(import.meta.resolve("@tcu/browser"));
      req(req.resolve("playwright-core/package.json").replace(/package\.json$/, "cli.js")); // not in its "exports"
      return -1;
    }
  }
  const d = cmd ? delegated[cmd] : undefined;
  if (!d) {
    process.stderr.write(`${NAME}: unknown command '${cmd}'\n\n${USAGE()}`);
    return 2;
  }
  const mod: any = await import(d[0]);
  if (typeof mod[d[1]] !== "function") {
    process.stderr.write(`${NAME} ${cmd}: not available in this build\n`);
    return 1;
  }
  const code = await mod[d[1]](rest);
  return typeof code === "number" ? code : -1;
}

main(process.argv.slice(2)).then(
  (code) => {
    if (code >= 0) process.exit(code);
  },
  (e) => {
    if (process.argv[2] === "turn-ended") process.exit(0); // never fails
    const text = String(process.env.TCU_DEBUG ? ((e as Error)?.stack ?? e) : ((e as Error)?.message ?? e));
    // Subcommands spell usage as `tcu <cmd>`; the bundled binary is `othermouse`.
    process.stderr.write(`${NAME}: ${NAME === "tcu" ? text : text.replace(/\btcu (?=[a-z])/g, "othermouse ")}\n`);
    process.exit(1);
  },
);
