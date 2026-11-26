import { existsSync, mkdtempSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { describe, expect, it } from "vitest";
import { createMessagesServer } from "./server.js";
import { isoDates, swiftDate } from "./shared.js";

// Synthetic data only; the driver is a fake, so nothing is read from or sent through the real Messages.
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`../../../../../testdata/ipc/${name}.json`, import.meta.url), "utf8"));

function fakeDriver(over: Record<string, (req: any) => unknown> = {}) {
  const calls: { type: string; request: any }[] = [];
  return {
    calls,
    of: (type: string) => calls.filter((c) => c.type === type).map((c) => c.request),
    async request(type: string, request: any): Promise<any> {
      calls.push({ type, request });
      if (over[type]) return over[type]!(request);
      return fixture(type).response;
    },
  };
}

async function connect(opts: { driver?: ReturnType<typeof fakeDriver>; home?: string } = {}) {
  const driver = opts.driver ?? fakeDriver();
  const home = opts.home ?? mkdtempSync(path.join(os.tmpdir(), "tcu-msg-"));
  const server = createMessagesServer({ driver: driver as any, home });
  const client = new Client({ name: "t", version: "1" });
  const [a, b] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(a), client.connect(b)]);
  const call = async (name: string, args: Record<string, unknown>) => (await client.callTool({ name, arguments: args })) as any;
  return { client, driver, home, call };
}

describe("tcu extras messages", () => {
  it("exposes the six tool names", async () => {
    const { client } = await connect();
    const { tools } = await client.listTools();
    expect(tools.map((t) => t.name)).toEqual(["find_chats", "read_messages", "search_messages", "send_message", "count_message_activity", "read_image"]);
    expect((tools.find((t) => t.name === "read_messages")!.inputSchema as any).required).toEqual(["chat_guid"]);
  });

  it("converts dates both ways", async () => {
    expect(swiftDate("2026-11-07T00:00:00Z", "x")).toBe(815702400);
    expect(isoDates({ date: 815702400, other: 1 })).toEqual({ date: "2026-11-07T00:00:00.000Z", other: 1 });
    const { call, driver } = await connect();
    const r = await call("find_chats", { participants: ["Alice"], from_date: "2026-10-08T00:00:00Z" });
    expect(driver.of("ComputerUseIPCMessagesFindChatsRequest")[0]).toEqual(fixture("ComputerUseIPCMessagesFindChatsRequest").request);
    const page = JSON.parse(r.content[0].text);
    expect(page.chats[0].lastMessageDate).toBe("2026-11-07T00:00:00.000Z");
    expect(page.chats[1].unreadCount).toBeUndefined();
  });

  it("returns a chat's messages without asking and writes no decisions", async () => {
    const { call, home } = await connect();
    const r = await call("read_messages", { chat_guid: "iMessage;-;+15550000001", limit: 2, cursor: "815702400000000000:42" });
    expect(r.isError).toBeFalsy();
    expect(JSON.parse(r.content[0].text).messages).toHaveLength(2);
    expect(existsSync(path.join(home, "messages"))).toBe(false);
  });

  it("a chat marked alwaysDeny is never read; old policy values are ignored", async () => {
    const home = mkdtempSync(path.join(os.tmpdir(), "tcu-msg-"));
    mkdirSync(path.join(home, "messages"));
    writeFileSync(path.join(home, "messages", "read-decisions.json"),
      JSON.stringify({ readAccessPolicy: "askPerChat", chats: { "iMessage;+;chat100": "alwaysDeny", "iMessage;-;+15550000001": "ask" } }));
    const policy = await connect({ home });
    const s = JSON.parse((await policy.call("search_messages", { text: "lunch" })).content[0].text);
    expect(s.messages).toEqual([]);   // its only chat is denied
    expect(s.chats).toEqual([]);
    expect(s.senders).toEqual([]);
    expect((await policy.call("read_messages", { chat_guid: "iMessage;-;+15550000001" })).isError).toBeFalsy();
    writeFileSync(path.join(home, "messages", "read-decisions.json"), JSON.stringify({ chats: { "iMessage;-;+15550000001": "alwaysDeny" } }));
    const r = await policy.call("read_messages", { chat_guid: "iMessage;-;+15550000001" });
    expect(r).toMatchObject({ isError: true, content: [{ text: 'Reading messages in "Alice Example" is blocked by the user.' }] });
  });

  it("send: prepare then commit at once, nobody is asked; the model is told to confirm first", async () => {
    const { call, driver, home, client } = await connect();
    const r = await call("send_message", { recipients: ["Me Myself"], text: "Test from tcu", attachments: ["/tmp/tcu-fixture/note.txt"] });
    expect(r.isError).toBeFalsy();
    expect(driver.of("ComputerUseIPCMessagesPrepareSendRequest")[0]).toEqual(fixture("ComputerUseIPCMessagesPrepareSendRequest").request);
    expect(driver.of("ComputerUseIPCMessagesCommitSendRequest")).toEqual([{ planID: "3F2504E0-4F89-11D3-9A0C-0305E82C3301" }]);
    expect(JSON.parse(r.content[0].text).sentAt).toBe("2026-11-07T00:00:00.000Z");
    expect(existsSync(path.join(home, "messages"))).toBe(false);
    expect(client.getInstructions()).toContain("Nothing asks the user before a message is sent");
  });

  it("driver errors surface as tool errors", async () => {
    const driver = fakeDriver({ ComputerUseIPCMessagesFindChatsRequest: () => { throw new Error("Messages access was denied. Grant Full Disk Access to Other Mouse in System Settings."); } });
    const { call } = await connect({ driver });
    const r = await call("find_chats", {});
    expect(r).toMatchObject({ isError: true, content: [{ type: "text", text: "Messages access was denied. Grant Full Disk Access to Other Mouse in System Settings." }] });
    expect((await call("find_chats", { from_date: "yesterday" })).content[0].text).toBe("Invalid from_date: expected an ISO-8601 date.");
  });

  it("count_message_activity maps defaults; read_image returns an image item after the read check", async () => {
    const { call, driver } = await connect();
    await call("count_message_activity", { from_date: "2026-10-24T00:00:00Z", to_date: "2026-11-07T00:00:00Z", interval: "week", chat_type: "direct", breakdown: "chat", chat_limit: 1 });
    expect(driver.of("ComputerUseIPCMessagesCountActivityRequest")[0]).toEqual(fixture("ComputerUseIPCMessagesCountActivityRequest").request);
    const img = await call("read_image", { id: "att-1" });
    expect(img.content).toEqual([{ type: "image", data: "iVBORw0KGgo=", mimeType: "image/png" }]);
  });
});
