// `tcu extras messages`: read, search, count and send iMessages/SMS through the driver.
// Nothing here asks the user: the agent is told to confirm a send with them first. A chat marked `alwaysDeny` in
// `read-decisions.json` is never read.
import path from "node:path";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import { DriverClient, type Driver } from "../../driver.js";
import { compact, json, tcuHome, readJson, swiftDate, tool, type Content } from "./shared.js";

/** `read-decisions.json`: only `alwaysDeny` matters (a block list); other values from older builds are ignored. */
interface ReadDecisions { chats?: Record<string, string> }

interface ChatRef { localRef: string; guid: string; displayName: string }
interface MessagesPage { chats: ChatRef[]; senders: { localRef: string }[]; messages: { chat: string; sender: string }[]; nextCursor?: string | null }

export interface MessagesServerOptions { driver?: Driver; home?: string }

export function createMessagesServer(opts: MessagesServerOptions = {}): McpServer {
  const driver = opts.driver ?? new DriverClient();
  const dir = path.join(opts.home ?? tcuHome(), "messages");
  const readFile = path.join(dir, "read-decisions.json");
  const server = new McpServer(
    { name: "tcu-messages", version: "0.1.0" },
    { instructions: "Read, search and count the user's Messages (iMessage, SMS, RCS) and send messages. Find a chat with find_chats, then pass its guid as chat_guid. Nothing asks the user before a message is sent: unless their request names both the recipient and what to say, show them the recipients and the exact text and get a yes first." },
  );

  /** False only for a chat the user blocked (`alwaysDeny`). */
  function mayRead(chat: { guid: string }): boolean {
    return readJson<ReadDecisions>(readFile, {}).chats?.[chat.guid] !== "alwaysDeny";
  }

  /** Removes messages from chats the user blocked, and the references only they used. */
  function filterPage(page: MessagesPage): MessagesPage {
    const allowed = new Set(page.chats.filter(mayRead).map((c) => c.localRef));
    const messages = page.messages.filter((m) => allowed.has(m.chat));
    const senders = new Set(messages.map((m) => m.sender));
    return { ...page, chats: page.chats.filter((c) => allowed.has(c.localRef)), senders: page.senders.filter((s) => senders.has(s.localRef)), messages };
  }

  const LIMIT = z.number().int().min(1).max(200).optional().describe("Maximum results (default 20)");
  const DATE = (what: string) => z.string().optional().describe(`ISO-8601 ${what}`);

  tool(server, "find_chats",
    "Find Messages conversations by participant (name, phone number or e-mail), chat name, activity dates or unread state. Returns chats with guids, most recent first; people are listed once under participants and referenced by localRef.",
    {
      participants: z.array(z.string()).optional().describe("Names, phone numbers or e-mails that must all be in the chat"),
      exact_participants: z.boolean().optional().describe("Only chats with exactly these participants"),
      name: z.string().optional().describe("Part of the chat's name"),
      from_date: DATE("start of the last-activity window"), to_date: DATE("end of the last-activity window"),
      unread_only: z.boolean().optional(), limit: LIMIT,
    },
    async (a) => json(await driver.request("ComputerUseIPCMessagesFindChatsRequest", compact({
      participants: a.participants ?? [], exactParticipants: a.exact_participants ?? false, name: a.name,
      fromDate: swiftDate(a.from_date, "from_date"), toDate: swiftDate(a.to_date, "to_date"), unreadOnly: a.unread_only ?? false, limit: a.limit ?? 20,
    }))));

  tool(server, "read_messages",
    "Read a chat's messages, newest page first (each page is in chronological order). Pass next_cursor back as cursor for older messages. Senders are referenced by localRef; \"me\" is the user.",
    {
      chat_guid: z.string().describe("Chat guid from find_chats"), from_date: DATE("start date"), to_date: DATE("end date"),
      unread_only: z.boolean().optional(), limit: LIMIT, cursor: z.string().optional().describe("nextCursor from the previous page"),
    },
    async (a) => {
      const page = await driver.request("ComputerUseIPCMessagesReadMessagesRequest", compact({
        chatGUID: a.chat_guid, fromDate: swiftDate(a.from_date, "from_date"), toDate: swiftDate(a.to_date, "to_date"),
        unreadOnly: a.unread_only ?? false, limit: a.limit ?? 20, cursor: a.cursor,
      })) as MessagesPage;
      const chat = page.chats[0] ?? { guid: a.chat_guid, displayName: a.chat_guid };
      if (!mayRead(chat)) throw new Error(`Reading messages in "${chat.displayName}" is blocked by the user.`);
      return json(page);
    });

  tool(server, "search_messages",
    "Search message text (case- and accent-insensitive) across chats, optionally limited to chats or participants and a date range. Newest matches first by page; pass nextCursor back as cursor for more.",
    {
      text: z.string().min(1), chat_guids: z.array(z.string()).optional(), participants: z.array(z.string()).optional(),
      exact_participants: z.boolean().optional(), from_date: DATE("start date"), to_date: DATE("end date"),
      limit: LIMIT, cursor: z.string().optional(),
    },
    async (a) => json(filterPage(await driver.request("ComputerUseIPCMessagesSearchMessagesRequest", compact({
      text: a.text, chatGUIDs: a.chat_guids ?? [], participants: a.participants ?? [], exactParticipants: a.exact_participants ?? false,
      fromDate: swiftDate(a.from_date, "from_date"), toDate: swiftDate(a.to_date, "to_date"), limit: a.limit ?? 20, cursor: a.cursor,
    })) as MessagesPage)));

  tool(server, "send_message",
    "Send a message to an existing chat (chat_guid) or to recipients (names from Contacts, phone numbers or e-mails). It is sent at once, with no prompt: confirm the recipients and exact text with the user first unless their request named both.",
    {
      chat_guid: z.string().optional(), recipients: z.array(z.string()).optional(), text: z.string().optional(),
      attachments: z.array(z.string()).optional().describe("Absolute paths of files to attach"),
    },
    async (a) => {
      const paths: string[] = a.attachments ?? [];
      const prepared = await driver.request("ComputerUseIPCMessagesPrepareSendRequest", compact({
        chatGUID: a.chat_guid, recipients: a.recipients ?? [], text: a.text,
        attachments: paths.map((p) => ({ filename: path.basename(p) })), attachmentPaths: paths,
      })) as { planID: string };
      const result = await driver.request("ComputerUseIPCMessagesCommitSendRequest", { planID: prepared.planID }) as { chatGUID?: string | null };
      return json(result);
    });

  tool(server, "count_message_activity",
    "Count sent and received messages over a date range, overall or per chat, in day/week/month/year buckets (local time zone). Counts only; no message content.",
    {
      from_date: DATE("start date"), to_date: DATE("end date"),
      interval: z.enum(["total", "day", "week", "month", "year"]).optional().describe("Bucket size (default total)"),
      chat_type: z.enum(["direct", "group"]).optional(), chat_guids: z.array(z.string()).optional(),
      breakdown: z.enum(["overall", "chat"]).optional().describe("Default overall"),
      rank_by: z.enum(["total", "sent", "received"]).optional().describe("Chat ranking for breakdown chat (default total)"),
      chat_limit: z.number().int().min(1).max(200).optional().describe("Chats per page for breakdown chat (default 10)"),
      cursor: z.string().optional(),
    },
    async (a) => json(await driver.request("ComputerUseIPCMessagesCountActivityRequest", compact({
      fromDate: swiftDate(a.from_date, "from_date"), toDate: swiftDate(a.to_date, "to_date"), interval: a.interval ?? "total",
      chatType: a.chat_type, chatGUIDs: a.chat_guids ?? [], breakdown: a.breakdown ?? "overall", rankBy: a.rank_by ?? "total",
      chatLimit: a.chat_limit ?? 10, cursor: a.cursor,
    }))));

  tool(server, "read_image",
    "Return an image attachment (by the attachment id from read_messages or search_messages) so you can look at it.",
    { id: z.string().min(1).describe("Attachment id") },
    async (a): Promise<Content[]> => {
      const img = await driver.request("ComputerUseIPCMessagesReadImageRequest", { id: a.id }) as
        { data: string; mimeType: string; chatGUID: string; chatDisplayName: string };
      if (!mayRead({ guid: img.chatGUID })) throw new Error(`Reading messages in "${img.chatDisplayName}" is blocked by the user.`);
      return [{ type: "image", data: img.data, mimeType: img.mimeType }];
    });

  return server;
}

/** `tcu extras messages`: serves over stdio until the client disconnects. */
export async function run(): Promise<void> {
  await createMessagesServer().connect(new StdioServerTransport());
}
