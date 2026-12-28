import { describe, expect, it } from "vitest";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  cliVersion, install, isOurHook, mergeCodexToml, parseTomlStringArray, recordCli, selfCommand, temporaryLocation, uninstall,
  unmergeCodexToml, type InstallContext,
} from "../src/install.js";

const ctxFor = (home: string, write = true): InstallContext => ({ node: "/opt/node/bin/node", cli: "/src/tcu/packages/repl/dist/cli.js", home, write });
const tmpHome = () => mkdtempSync(path.join(os.tmpdir(), "tcu-install-"));
const readJson = (p: string) => JSON.parse(readFileSync(p, "utf8"));
const NODE_HOOK = "[ -x /opt/node/bin/node ] && [ -f /src/tcu/packages/repl/dist/cli.js ] && /opt/node/bin/node /src/tcu/packages/repl/dist/cli.js turn-ended || true";
const GUARD = `[ -x "$1" ] && exec "$@"; while [ $# -gt 0 ] && [ "$1" != --previous-notify ]; do shift; done; [ $# -gt 1 ] && shift && exec "$@"; exit 0`;
const notifyOf = (...argv: string[]) => `notify = ${JSON.stringify(["/bin/sh", "-c", GUARD, "othermouse-notify", ...argv]).replaceAll(",", ", ")}`;

describe("tcu install", () => {
  it("claude: user-scope server, Stop/SubagentStop hooks, idempotent, keeps existing config", async () => {
    const home = tmpHome();
    writeFileSync(path.join(home, ".claude.json"), JSON.stringify({ numStartups: 3, mcpServers: { other: { command: "x" } } }));
    const r = await install("claude", ctxFor(home));
    await install("claude", ctxFor(home));
    expect(r.text).toContain("claude mcp add --scope user othermouse -- /opt/node/bin/node /src/tcu/packages/repl/dist/cli.js mcp");
    const cfg = readJson(path.join(home, ".claude.json"));
    expect(cfg.numStartups).toBe(3);
    expect(cfg.mcpServers).toEqual({ other: { command: "x" }, "othermouse": { type: "stdio", command: "/opt/node/bin/node", args: ["/src/tcu/packages/repl/dist/cli.js", "mcp"], env: {} } });
    const hooks = readJson(path.join(home, ".claude", "settings.json")).hooks;
    const entry = [{ hooks: [{ type: "command", command: NODE_HOOK }] }];
    expect(hooks).toEqual({ Stop: entry, SubagentStop: entry });
    expect(readJson(path.join(home, "Library/Application Support/tcu/trusted-node.json"))).toEqual({ paths: ["/opt/node/bin/node"] });
  });

  it("recordCli writes ~/.tcu/cli.json (0600) for the app's onboarding and rewrites it when the paths change", () => {
    const home = tmpHome();
    recordCli(home, { node: "/opt/node/bin/node", cli: "/src/tcu/packages/repl/dist/cli.js" });
    const file = path.join(home, ".tcu", "cli.json");
    expect(readJson(file)).toEqual({ node: "/opt/node/bin/node", cli: "/src/tcu/packages/repl/dist/cli.js" });
    expect(statSync(file).mode & 0o777).toBe(0o600);
    recordCli(home, { node: "/usr/local/bin/node", cli: "/src/tcu/packages/repl/dist/cli.js" });
    expect(readJson(file).node).toBe("/usr/local/bin/node");
  });

  it("bundled binary: configs run it directly, no node, no trusted-node.json, cli.json is {cli}", async () => {
    const exe = "/Applications/Other Mouse.app/Contents/MacOS/othermouse";
    const home = tmpHome();
    const ctx: InstallContext = { cli: exe, home, write: true };
    const r = await install("claude", ctx);
    expect(r.text).toContain(`claude mcp add --scope user othermouse -- '${exe}' mcp`);
    expect(readJson(path.join(home, ".claude.json")).mcpServers["othermouse"]).toEqual({ type: "stdio", command: exe, args: ["mcp"], env: {} });
    expect(readJson(path.join(home, ".claude", "settings.json")).hooks.Stop[0].hooks[0].command).toBe(`[ -x '${exe}' ] && '${exe}' turn-ended || true`);
    expect(r.files.some((f) => f.endsWith("trusted-node.json"))).toBe(false);
    await install("opencode", ctx);
    expect(readJson(path.join(home, ".config/opencode/opencode.json")).mcp["othermouse"].command).toEqual([exe, "mcp"]);
    expect(readFileSync(path.join(home, ".config/opencode/plugins/tcu.js"), "utf8")).toContain(`await $\`\${${JSON.stringify(exe)}} turn-ended \${payload}\``);
    const toml = mergeCodexToml('notify = ["/opt/node/bin/node", "/src/tcu/packages/repl/dist/cli.js", "turn-ended"]\n', ctx);
    expect(toml).toContain(`${notifyOf(exe, "turn-ended")}\n`); // replaces the checkout's hook, never chains it
    expect(toml).toContain(`command = ${JSON.stringify(exe)}\nargs = ["mcp"]`);
    recordCli(home, { cli: exe });
    expect(readJson(path.join(home, ".tcu", "cli.json"))).toEqual({ cli: exe });
    expect(selfCommand(true)).toEqual({ cli: process.execPath });
  });

  it("claude and codex get a skill that says when to use Other Mouse; uninstall removes it", async () => {
    const home = tmpHome();
    const ctx: InstallContext = { cli: "/Applications/Other Mouse.app/Contents/MacOS/othermouse", home, write: true };
    for (const [harness, dir] of [["claude", ".claude"], ["codex", ".codex"]] as const) {
      const file = path.join(home, dir, "skills", "othermouse", "SKILL.md");
      expect((await install(harness, ctx)).files).toContain(file);
      const skill = readFileSync(file, "utf8");
      expect(skill).toContain('open -a Preview "/absolute/path/mockup.png"');
      expect(skill).toContain("Omit `-g`");
      expect(skill).toContain("in the background");
      expect(skill).not.toContain("Never bring an app to the front");
      expect(skill).toMatch(/^---\nname: othermouse\ndescription: Computer use on this Mac with Other Mouse\./);
      await uninstall(harness, ctx);
      expect(existsSync(file)).toBe(false);
    }
  });

  it("print-only mode writes nothing", async () => {
    const home = tmpHome();
    const r = await install("cursor", ctxFor(home, false));
    expect(r.files).toEqual([]);
    expect(r.text).toContain('"stop"');
  });

  it("opencode: local server and session.idle plugin that skips a deleted CLI", async () => {
    const home = tmpHome();
    const node = process.execPath;
    await install("opencode", { ...ctxFor(home), node });
    const cfg = readJson(path.join(home, ".config/opencode/opencode.json"));
    expect(cfg.mcp["othermouse"]).toEqual({ type: "local", command: [node, "/src/tcu/packages/repl/dist/cli.js", "mcp"], enabled: true });
    const plugin = readFileSync(path.join(home, ".config/opencode/plugins/tcu.js"), "utf8");
    expect(plugin).toContain('event.type !== "session.idle"');
    expect(plugin).toContain(`await $\`\${${JSON.stringify(node)}} \${"/src/tcu/packages/repl/dist/cli.js"} turn-ended \${payload}\`.quiet().nothrow();`);
    // The generated plugin must be valid JS.
    const load = async (src: string) => (await import(`data:text/javascript,${encodeURIComponent(src)}`)).Tcu;
    const calls: string[] = [];
    const $ = (parts: TemplateStringsArray, ...vals: string[]) => {
      calls.push(String.raw(parts, ...vals));
      return { quiet: () => ({ nothrow: async () => {} }) };
    };
    const hooks = await (await load(plugin))({ $ });
    await hooks.event({ event: { type: "session.idle", properties: { sessionID: "ses_1" } } });
    await hooks.event({ event: { type: "message.updated" } });
    expect(calls).toEqual([`${node} /src/tcu/packages/repl/dist/cli.js turn-ended {"hook_event_name":"session.idle","session_id":"ses_1"}`]);
    // The app was deleted: the plugin does nothing.
    await install("opencode", { cli: "/nope/Other Mouse.app/Contents/MacOS/othermouse", home, write: true });
    const gone = await (await load(readFileSync(path.join(home, ".config/opencode/plugins/tcu.js"), "utf8")))({ $ });
    await gone.event({ event: { type: "session.idle", properties: { sessionID: "ses_2" } } });
    expect(calls.length).toBe(1);
  });

  it("cursor: mcp.json and a stop hook", async () => {
    const home = tmpHome();
    mkdirSync(path.join(home, ".cursor"));
    writeFileSync(path.join(home, ".cursor/hooks.json"), JSON.stringify({ version: 1, hooks: { stop: [{ command: "./audit.sh" }] } }));
    await install("cursor", ctxFor(home));
    expect(readJson(path.join(home, ".cursor/mcp.json"))).toEqual({ mcpServers: { "othermouse": { command: "/opt/node/bin/node", args: ["/src/tcu/packages/repl/dist/cli.js", "mcp"] } } });
    expect(readJson(path.join(home, ".cursor/hooks.json")).hooks.stop).toEqual([
      { command: "./audit.sh" },
      { command: NODE_HOOK },
    ]);
  });

  it("codex: wraps an existing notify and replaces the server table", () => {
    const ctx = ctxFor("/h");
    const src = [
      'model = "gpt-5"',
      'notify = ["/usr/local/bin/notifier", \'turn done\']',
      "",
      "[mcp_servers.tcu]",
      'command = "old"',
      'args = ["a", "[b]"]',
      "",
      "[mcp_servers.tcu.env]",
      'X = "1"',
      "",
      "[profiles.fast]",
      'model = "o4"',
      "",
    ].join("\n");
    const out = mergeCodexToml(src, ctx);
    expect(out).toBe([
      'model = "gpt-5"',
      notifyOf("/opt/node/bin/node", "/src/tcu/packages/repl/dist/cli.js", "turn-ended", "--previous-notify", "/usr/local/bin/notifier", "turn done"),
      "",
      "[profiles.fast]",
      'model = "o4"',
      "",
      "[mcp_servers.othermouse]",
      'command = "/opt/node/bin/node"',
      'args = ["/src/tcu/packages/repl/dist/cli.js", "mcp"]',
      'env = { TCU_COMPLETION_SUMMARY = "1" }',
      "startup_timeout_sec = 120",
      "tool_timeout_sec = 600",
      "",
    ].join("\n"));
    expect(mergeCodexToml(out, ctx)).toBe(out); // idempotent: never wraps itself
    expect(mergeCodexToml("", ctx).startsWith(`${notifyOf("/opt/node/bin/node", "/src/tcu/packages/repl/dist/cli.js", "turn-ended")}\n`)).toBe(true);
    // Uninstall gives the chained notify back and drops our table; the rest is as before.
    expect(unmergeCodexToml(out)).toBe(['model = "gpt-5"', 'notify = ["/usr/local/bin/notifier", "turn done"]', "", "[profiles.fast]", 'model = "o4"', ""].join("\n"));
    expect(unmergeCodexToml(mergeCodexToml('model = "x"\n', ctx))).toBe('model = "x"\n');
    expect(parseTomlStringArray('["a\\"b", \'c\']')).toEqual(['a"b', "c"]);
  });

  it("reinstalling from another path replaces our hooks instead of keeping the old one (A → B)", async () => {
    const home = tmpHome();
    const a: InstallContext = { cli: "/Volumes/Other Mouse/Other Mouse.app/Contents/MacOS/othermouse", home, write: true };
    const b: InstallContext = { cli: "/Applications/Other Mouse.app/Contents/MacOS/othermouse", home, write: true };
    mkdirSync(path.join(home, ".claude"), { recursive: true });
    writeFileSync(path.join(home, ".claude/settings.json"), JSON.stringify({ hooks: { Stop: [
      { hooks: [{ type: "command", command: "afplay done.aiff" }] },
      { hooks: [{ type: "command", command: "tcu turn-ended" }] }, // a pre-rename install
    ] } }));
    for (const ctx of [a, b]) for (const h of ["claude", "cursor", "codex"]) await install(h, ctx);
    const stop = readJson(path.join(home, ".claude/settings.json")).hooks.Stop;
    expect(stop.map((e: any) => e.hooks[0].command)).toEqual(["afplay done.aiff", `[ -x '${b.cli}' ] && '${b.cli}' turn-ended || true`]);
    expect(readJson(path.join(home, ".cursor/hooks.json")).hooks.stop).toEqual([{ command: `[ -x '${b.cli}' ] && '${b.cli}' turn-ended || true` }]);
    expect(readFileSync(path.join(home, ".codex/config.toml"), "utf8")).toContain(`${notifyOf(b.cli, "turn-ended")}\n`);
    expect(isOurHook("afplay done.aiff") || isOurHook("my-tcu-thing turn-ended")).toBe(false);
  });

  it("guarded hooks: a deleted app exits 0, and Codex falls back to the chained notify", () => {
    const dir = tmpHome();
    const gone = "/nope/Other Mouse.app/Contents/MacOS/othermouse";
    const hook = `[ -x '${gone}' ] && '${gone}' turn-ended || true`;
    expect(() => execFileSync("/bin/sh", ["-c", hook], { input: "{}" })).not.toThrow();
    const out = path.join(dir, "previous");
    const toml = mergeCodexToml(`notify = ["/bin/sh", "-c", "printf %s \\"$1\\" > ${out}", "x"]\n`, { cli: gone, home: dir, write: false });
    const argv = parseTomlStringArray(/^notify = (.*)$/m.exec(toml)![1]!)!;
    execFileSync(argv[0]!, [...argv.slice(1), '{"type":"agent-turn-complete"}']);
    // The chained notify may finish a moment after the wrapper returns (busy machine): wait for it.
    for (const t = Date.now(); !existsSync(out) && Date.now() - t < 3000;) execFileSync("/bin/sleep", ["0.05"]);
    expect(readFileSync(out, "utf8")).toBe('{"type":"agent-turn-complete"}');
    const bare = parseTomlStringArray(/^notify = (.*)$/m.exec(mergeCodexToml("", { cli: gone, home: dir, write: false }))![1]!)!;
    expect(() => execFileSync(bare[0]!, [...bare.slice(1), "{}"])).not.toThrow();
  });

  it("uninstall reverses each install exactly, prints by default, and purges only with all", async () => {
    const home = tmpHome();
    const ctx = ctxFor(home);
    const before: Record<string, string> = {
      ".claude.json": JSON.stringify({ numStartups: 3, mcpServers: { other: { command: "x" } } }, null, 2) + "\n",
      ".claude/settings.json": JSON.stringify({ hooks: { Stop: [{ hooks: [{ type: "command", command: "afplay a.aiff" }] }] } }, null, 2) + "\n",
      ".cursor/mcp.json": JSON.stringify({ mcpServers: { other: { command: "y" } } }, null, 2) + "\n",
      ".codex/config.toml": 'model = "gpt-5"\nnotify = ["/usr/local/bin/notifier"]\n',
      ".config/opencode/opencode.json": JSON.stringify({ $schema: "https://opencode.ai/config.json", mcp: {} }, null, 2) + "\n",
    };
    for (const [rel, text] of Object.entries(before)) {
      mkdirSync(path.dirname(path.join(home, rel)), { recursive: true });
      writeFileSync(path.join(home, rel), text);
    }
    for (const h of ["claude", "codex", "cursor", "opencode"]) await install(h, ctx);
    const dry = await uninstall("all", { ...ctx, write: false });
    expect(dry.files).toEqual([]);
    expect(dry.text).toContain("Would update");
    expect(dry.text).toContain("uninstall all --write ~` to apply");
    expect(existsSync(path.join(home, ".config/opencode/plugins/tcu.js"))).toBe(true);
    const r = await uninstall("all", ctx);
    for (const [rel, text] of Object.entries(before)) expect([rel, readFileSync(path.join(home, rel), "utf8")]).toEqual([rel, text]);
    expect(readJson(path.join(home, ".cursor/hooks.json"))).toEqual({ version: 1 }); // a file install created keeps only its shell
    expect(existsSync(path.join(home, ".config/opencode/plugins/tcu.js"))).toBe(false);
    expect(r.text).not.toContain("tccutil");
    expect((await uninstall("claude", ctx)).text).toMatch(/^Nothing of Other Mouse found/);
    // --purge: our data dirs; the real user's defaults and $TMPDIR are never touched for another home.
    mkdirSync(path.join(home, ".tcu"), { recursive: true });
    mkdirSync(path.join(home, "Library/Application Support/tcu"), { recursive: true });
    const p = await uninstall("all", ctx, { purge: true });
    expect(existsSync(path.join(home, ".tcu")) || existsSync(path.join(home, "Library/Application Support/tcu"))).toBe(false);
    expect(p.text).toContain("Skipped `defaults delete com.othermouse.app`");
    expect(p.text).toContain("tccutil reset All com.othermouse.app");
    await expect(uninstall("claude", ctx, { purge: true })).rejects.toThrow(/usage/);
    await expect(uninstall("bogus", ctx)).rejects.toThrow(/usage/);
  });

  it("refuses a bundled CLI on a disk image or under App Translocation; VERSION is found from here", () => {
    expect(temporaryLocation("/Volumes/Other Mouse/Other Mouse.app/Contents/MacOS/othermouse")).toBe(true);
    expect(temporaryLocation("/private/var/folders/x/T/AppTranslocation/ABC/d/Other Mouse.app/Contents/MacOS/othermouse")).toBe(true);
    expect(temporaryLocation("/Applications/Other Mouse.app/Contents/MacOS/othermouse")).toBe(false);
    expect(temporaryLocation("/Volumes/dev/tcu/packages/repl/dist/cli.js")).toBe(false); // a checkout on an external disk
    expect(cliVersion()).toBe(readFileSync(path.join(__dirname, "../../../VERSION"), "utf8").split("\n")[0]);
  });
});
