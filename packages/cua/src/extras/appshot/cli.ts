// `tcu appshot`: capture an app window's accessibility text and screenshot through the driver.
// The driver writes ~/.tcu/appshots/<id>/{state.txt,screenshot.png}, plays the shutter sound, animates the
// snapshot into a corner and copies the folder path to the clipboard.
//
//   tcu appshot [app] [--json]   capture `app` (name, bundle id or path; default: the frontmost app behind
//                                this terminal) and print the folder path (or a JSON summary)
//   tcu appshot --mcp            stdio MCP server with one tool, `appshot`, returning the text and the image
import { randomUUID } from "node:crypto";
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import { DriverClient, type Driver } from "../../driver.js";

export interface Appshot { dir: string; text: string; screenshotPath: string; bundleIdentifier: string }

type Update = {
  type: "ax_text" | "completed" | "failed" | "metadata" | "screenshot";
  app: { pid: number; bundleIdentifier: string; appPath?: string | null };
  text?: string | null;
  screenshot?: { url: string; mimeType: string } | null;
  failureReason?: "blocked_by_policy" | "screenshot_capture_failed" | "unknown_capture_failed" | null;
};

export const PERMISSIONS_NEEDED =
  "Appshot needs Accessibility and Screen Recording permission for Other Mouse. Grant them in System Settings > Privacy & Security, then try again.";

function failure(u: Update): Error {
  const app = u.app.bundleIdentifier;
  switch (u.failureReason) {
    case "blocked_by_policy": return new Error(`Appshot is not allowed for '${app}'.`);
    case "screenshot_capture_failed": return new Error(`Could not capture a screenshot of '${app}'. Is a window of it open?`);
    default: return new Error(`Could not capture '${app}'.`);
  }
}

/** StartCapture, then long-poll NextCaptureUpdate until `completed` or `failed`. */
export async function captureAppshot(driver: Driver, app = "", overallTimeoutMs = 60_000): Promise<Appshot> {
  const requestID = randomUUID();
  const start = (await driver.request("ComputerUseIPCAppStartCaptureRequest",
    { app, requestID, permissionRequestID: requestID, version: 2 })) as { result: string };
  if (start.result !== "started") throw new Error(PERMISSIONS_NEEDED);

  let text = "";
  let screenshotPath = "";
  const deadline = Date.now() + overallTimeoutMs;
  while (Date.now() < deadline) {
    let u: Update;
    try {
      u = (await driver.request("ComputerUseIPCAppNextCaptureUpdateRequest", { requestID }, { timeoutMs: 35_000 })) as Update;
    } catch (e) {
      if ((e as { code?: number }).code === -10100) continue; // the long poll's 30 s ran out; ask again
      throw e;
    }
    if (u.type === "ax_text") text = u.text ?? "";
    if (u.type === "screenshot" && u.screenshot) screenshotPath = fileURLToPath(u.screenshot.url);
    if (u.type === "failed") throw failure(u);
    if (u.type === "completed") {
      return { dir: path.dirname(screenshotPath), text, screenshotPath, bundleIdentifier: u.app.bundleIdentifier };
    }
  }
  throw new Error("Appshot timed out.");
}

export function createAppshotServer(driver: Driver = new DriverClient()): McpServer {
  const server = new McpServer(
    { name: "tcu-appshot", version: "0.1.0" },
    { instructions: "Attach what the user is looking at: appshot returns a macOS app window's accessibility text and a screenshot, and saves both to a folder." },
  );
  server.registerTool("appshot", {
    description: "Capture a macOS app window's accessibility text and screenshot (also saved to ~/.tcu/appshots and its path copied to the clipboard). Without app, captures the frontmost app other than terminals.",
    inputSchema: { app: z.string().optional().describe("App name, bundle identifier or path; omit for the frontmost app") },
  }, async ({ app }) => {
    try {
      const shot = await captureAppshot(driver, app ?? "");
      const data = (await readFile(shot.screenshotPath)).toString("base64");
      return {
        content: [
          { type: "text" as const, text: `${shot.text}\n\nSaved to ${shot.dir}` },
          { type: "image" as const, data, mimeType: "image/png" },
        ],
      };
    } catch (e) {
      return { content: [{ type: "text" as const, text: (e as Error).message }], isError: true };
    }
  });
  return server;
}

/** `tcu appshot …`. Returns the exit code, or nothing for the long-running MCP mode. */
export async function run(args: string[] = [], driver?: Driver, out: (s: string) => void = (s) => process.stdout.write(s)): Promise<number | void> {
  if (args.includes("--mcp")) {
    await createAppshotServer(driver).connect(new StdioServerTransport());
    return;
  }
  const json = args.includes("--json");
  const app = args.find((a) => !a.startsWith("--")) ?? "";
  const client = driver ?? new DriverClient();
  try {
    const shot = await captureAppshot(client, app);
    out(json ? `${JSON.stringify(shot)}\n` : `${shot.dir}\n`);
    return 0;
  } catch (e) {
    process.stderr.write(`tcu appshot: ${(e as Error).message}\n`);
    return 1;
  } finally {
    if (!driver) (client as DriverClient).close();
  }
}
