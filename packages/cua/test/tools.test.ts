import { mkdtempSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { describe, expect, it } from "vitest";
import { createToolsServer } from "../src/tools.js";

const dir = mkdtempSync(path.join(os.tmpdir(), "tcu-tools-"));
const png = path.join(dir, "s.png");
writeFileSync(png, Buffer.from("89504e470d0a1a0a", "hex"));
const TEXTEDIT = { bundleIdentifier: "com.apple.TextEdit", displayName: "TextEdit", appPath: "/System/Applications/TextEdit.app" };

function driver() {
  const calls: { type: string; request: any }[] = [];
  return {
    calls,
    async request(type: string, request: any): Promise<any> {
      calls.push({ type, request });
      if (type === "ComputerUseIPCAppPolicyRequest") return { decision: "allowed", target: TEXTEDIT };
      if (type === "ComputerUseIPCListAppsRequest") return [{ displayName: "TextEdit", bundleIdentifier: "com.apple.TextEdit", isRunning: true, isFrontmost: false }];
      if (type === "ComputerUseIPCAppGetSnapshotRequest" || request.observe === "both" || request.observe === "ax") {
        return { app: { pid: 1, bundleIdentifier: "com.apple.TextEdit" }, snapshot: { text: "STATE", screenshot: { url: pathToFileURL(png).href, mimeType: "image/png" } }, appSpecificInstructions: "Hint." };
      }
      return { app: { pid: 1, bundleIdentifier: "com.apple.TextEdit" } };
    },
  };
}

async function connect() {
  const d = driver();
  const server = createToolsServer({ driver: d as any });
  const client = new Client({ name: "t", version: "1" });
  const [a, b] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(a), client.connect(b)]);
  return { client, d };
}

describe("tcu tools", () => {
  it("exposes the ten tools", async () => {
    const { client } = await connect();
    expect(client.getInstructions()).toContain("## Checking with the user"); // the model is told when to ask
    const { tools } = await client.listTools();
    expect(tools.map((t) => t.name)).toEqual(["list_apps", "get_app_state", "click", "perform_secondary_action", "set_value", "select_text", "scroll", "drag", "press_key", "type_text"]);
    const click = tools.find((t) => t.name === "click")!.inputSchema as any;
    expect(click.required).toEqual(["app"]);
    expect(click.properties.app.description).toBe("App name, full app path, or bundle identifier");
    expect(click.properties.element_index.type).toBe("string");
  });

  it("get_app_state returns text then image; instructions only the first time", async () => {
    const { client } = await connect();
    const r1: any = await client.callTool({ name: "get_app_state", arguments: { app: "TextEdit" } });
    expect(r1.isError).toBeFalsy();
    expect(r1.content[0]).toEqual({ type: "text", text: "<app_specific_instructions>\nHint.\n</app_specific_instructions>\nSTATE" });
    expect(r1.content[1]).toEqual({ type: "image", data: Buffer.from("89504e470d0a1a0a", "hex").toString("base64"), mimeType: "image/png" });
    const r2: any = await client.callTool({ name: "get_app_state", arguments: { app: "TextEdit" } });
    expect(r2.content[0].text).toBe("STATE");
  });

  it("actions return the completion text; missing location is an error", async () => {
    const { client, d } = await connect();
    await client.callTool({ name: "get_app_state", arguments: { app: "TextEdit" } });
    const r: any = await client.callTool({ name: "click", arguments: { app: "TextEdit", element_index: "4" } });
    expect(r.content).toEqual([{ type: "text", text: "Action completed. Call `get_app_state` to fetch the updated UI state." }]);
    expect(d.calls.at(-1)!.request.action).toEqual({ click: { at: { elementID: { _0: "4" } }, mouseButton: 0, clickCount: 1 } });
    const bad: any = await client.callTool({ name: "scroll", arguments: { app: "TextEdit", direction: "down", x: 3 } });
    expect(bad).toMatchObject({ isError: true, content: [{ type: "text", text: "Provide element_index or both x and y." }] });
    const list: any = await client.callTool({ name: "list_apps", arguments: {} });
    expect(list.content[0].text).toBe('[{"displayName":"TextEdit","id":"com.apple.TextEdit","isRunning":true}]');
  });

  it("returns AX alone or with the image from a single click request", async () => {
    const { client, d } = await connect();
    await client.callTool({ name: "get_app_state", arguments: { app: "TextEdit" } });
    for (const observe of ["ax", "both"]) {
      const result: any = await client.callTool({ name: "click", arguments: { app: "TextEdit", element_index: "4", observe } });
      expect(result.content[0]).toEqual({ type: "text", text: "STATE" });
      expect(result.content.length).toBe(observe === "ax" ? 1 : 2);
      if (observe === "both") expect(result.content[1].type).toBe("image");
      expect(d.calls.at(-1)?.request.observe).toBe(observe);
    }
    expect(d.calls.filter(c => c.type === "ComputerUseIPCAppGetSnapshotRequest")).toHaveLength(1);
  });

  it("an app is used without any prompt", async () => {
    const { client, d } = await connect();
    await client.callTool({ name: "type_text", arguments: { app: "TextEdit", text: "hi" } });
    expect(d.calls.map((c) => c.type)).toEqual(["ComputerUseIPCAppPolicyRequest", "ComputerUseIPCAppPerformActionRequest"]);
  });
});
