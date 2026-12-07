// Helpers shared by the `tcu extras messages`, `calendar` and `record` MCP servers.
import { readFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";

export const SWIFT_EPOCH_OFFSET = 978_307_200; // seconds from 1970 to 2001
const DATE_KEYS = new Set(["date", "lastMessageDate", "sentAt", "from", "to", "startDate", "endDate"]);

export const tcuHome = () => process.env.TCU_HOME || path.join(os.homedir(), ".tcu"); // empty = unset, as in the service

export function readJson<T>(file: string, fallback: T): T {
  try {
    return { ...fallback, ...JSON.parse(readFileSync(file, "utf8")) };
  } catch {
    return fallback;
  }
}

/** ISO-8601 argument → Swift date (seconds since 2001). */
export function swiftDate(value: string | undefined, name: string): number | undefined {
  if (value === undefined) return undefined;
  const ms = Date.parse(value);
  if (Number.isNaN(ms)) throw new Error(`Invalid ${name}: expected an ISO-8601 date.`);
  return ms / 1000 - SWIFT_EPOCH_OFFSET;
}

/** Driver JSON → model JSON: Swift dates become ISO-8601 strings, nulls are dropped. */
export function isoDates(value: unknown, key = ""): unknown {
  if (typeof value === "number" && DATE_KEYS.has(key)) return new Date((value + SWIFT_EPOCH_OFFSET) * 1000).toISOString();
  if (Array.isArray(value)) return value.map((v) => isoDates(v));
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).filter(([, v]) => v !== null && v !== undefined).map(([k, v]) => [k, isoDates(v, k)]));
  }
  return value;
}

/** Drops undefined keys so optional Swift fields are simply absent on the wire. */
export const compact = <T extends Record<string, unknown>>(o: T): T =>
  Object.fromEntries(Object.entries(o).filter(([, v]) => v !== undefined)) as T;

export type Content = { type: "text"; text: string } | { type: "image"; data: string; mimeType: string };
export const json = (value: unknown): Content[] => [{ type: "text", text: JSON.stringify(isoDates(value)) }];

/** Registers a tool whose handler errors become `isError` text results. */
export function tool(server: McpServer, name: string, description: string, shape: Record<string, unknown>,
  run: (args: any) => Promise<Content[]>): void {
  server.registerTool(name, { description, inputSchema: shape as any }, async (args: any) => {
    try {
      return { content: await run(args) };
    } catch (err) {
      return { content: [{ type: "text" as const, text: err instanceof Error ? err.message : String(err) }], isError: true };
    }
  });
}
