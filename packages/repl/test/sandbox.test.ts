import { afterEach, describe, expect, it } from "vitest";
import { execFile, execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { sandboxProfile } from "../src/host/kernel-process.js";
import { sandboxRefusal } from "../src/kernel/sandbox-check.js";
import type { ExecContext, Host } from "../src/host/host.js";
import { makeHost, texts } from "./helpers.js";

let host: Host | undefined;
const servers: net.Server[] = [];
afterEach(() => {
  host?.close();
  servers.splice(0).forEach((s) => s.close());
});

const listen = (p: string) =>
  new Promise<void>((r) => {
    const s = net.createServer((c) => c.end("hi")).listen(p, () => r());
    servers.push(s);
  });

describe.runIf(process.platform === "darwin")("kernel sandbox (macOS)", () => {
  it("denies the driver socket directory and tcu state, while nodeRepl.rpc still works", async () => {
    expect(sandboxProfile("/Users/u")).toContain('(deny network-outbound (remote unix-socket (subpath "/Users/u/Library/Application Support/tcu")))');
    // Same rule, pointed at a temp dir standing in for ~/Library/Application Support/tcu.
    const denied = mkdtempSync(path.join(os.tmpdir(), "tcu-deny-"));
    const open = mkdtempSync(path.join(os.tmpdir(), "tcu-open-"));
    await listen(path.join(denied, "tcu.sock"));
    await listen(path.join(open, "ok.sock"));
    host = makeHost({
      kernel: { sandbox: true, denyDirs: [denied] },
      services: { desktop: () => ({ handleRpc: async (_r: unknown, ctx: ExecContext) => `pong ${ctx.execId}` }) },
    });
    const connect = (p: string) => `await new Promise((res) => { const s = net.connect(${JSON.stringify(p)}); s.on("data", d => { console.log("connected"); s.destroy(); res(); }); s.on("error", e => { console.log(e.code); res(); }); });`;
    const r = await host.runJs({
      code: `const net = await import("node:net"); const fs = await import("node:fs");
${connect(path.join(denied, "tcu.sock"))}
${connect(path.join(open, "ok.sock"))}
try { fs.writeFileSync(${JSON.stringify(path.join(denied, "x"))}, "x"); console.log("wrote") } catch (e) { console.log(e.code) }
console.log(await nodeRepl.rpc("desktop", {}));`,
    });
    expect(texts(r)[1]).toBe("EPERM\nconnected\nEPERM\npong x1");
  });

  it("also keeps the kernel out of LaunchAgents, agent configs and Other Mouse's binaries", () => {
    const home = realpathSync(mkdtempSync(path.join(os.tmpdir(), "tcu-home-")));
    for (const d of ["Library/LaunchAgents", ".claude", ".codex", ".cursor", ".config/opencode", "projects"]) mkdirSync(path.join(home, d), { recursive: true });
    const profile = sandboxProfile(home, [], ["/bin/echo"]);
    expect(profile).toContain('(deny process-exec (literal "/bin/echo"))');
    const script = `const fs = require("fs"); const cp = require("child_process"); const out = [];
for (const f of ["Library/LaunchAgents/x.plist", ".claude/settings.json", ".claude.json", ".codex/config.toml", ".cursor/mcp.json", ".config/opencode/opencode.json", "projects/ok.txt"]) {
  try { fs.writeFileSync(${JSON.stringify(home)} + "/" + f, "x"); out.push("wrote"); } catch (e) { out.push(e.code); } }
try { cp.execFileSync("/bin/echo", ["hi"]); out.push("ran"); } catch (e) { out.push("denied"); }
console.log(out.join(" "));`;
    const out = execFileSync("/usr/bin/sandbox-exec", ["-p", profile, process.execPath, "-e", script], { encoding: "utf8" }).trim();
    expect(out).toBe("EPERM EPERM EPERM EPERM EPERM EPERM wrote denied");
  });

  it("__kernel refuses to start unless it is inside the sandbox", async () => {
    const home = realpathSync(mkdtempSync("/tmp/tcu-h-")); // short: the driver socket path must fit sun_path
    expect(await sandboxRefusal(home)).toBe("the kernel only runs inside its sandbox");
    expect(await sandboxRefusal(home, "linux")).toBeNull();
    // A hand-written profile that only blocks the probe file still fails on the driver socket.
    const sock = path.join(home, "Library/Application Support/tcu/ipc/tcu.sock");
    mkdirSync(path.dirname(sock), { recursive: true });
    await listen(sock);
    const check = fileURLToPath(new URL("../dist/kernel/sandbox-check.js", import.meta.url));
    const probe = `import(${JSON.stringify(check)}).then((m) => m.sandboxRefusal(${JSON.stringify(home)})).then((r) => console.log(String(r)))`;
    const run = (profile: string) =>
      new Promise<string>((resolve, reject) => {
        // async: the socket server above lives in this process
        execFile("/usr/bin/sandbox-exec", ["-p", profile, process.execPath, "-e", probe], { encoding: "utf8" },
          (err, stdout) => (err ? reject(err) : resolve(stdout.trim())));
      });
    const support = path.join(home, "Library/Application Support/tcu");
    expect(await run(`(version 1)(allow default)(deny file-write* (subpath ${JSON.stringify(support)}))`)).toBe("the kernel only runs inside its sandbox");
    expect(await run(sandboxProfile(home, [], []))).toBe("null");
  });
});
