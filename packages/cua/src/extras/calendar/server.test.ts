import { readFileSync } from "node:fs";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { describe, expect, it } from "vitest";
import { createCalendarServer } from "./server.js";

// The driver is a fake answering from testdata/ipc: no real calendar is read or changed.
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`../../../../../testdata/ipc/${name}.json`, import.meta.url), "utf8"));
const ID = { identifier: "EV-1", startDate: "2026-11-08T00:00:00.000Z", endDate: "2026-11-08T01:00:00.000Z" };

async function connect() {
  const calls: { type: string; request: any }[] = [];
  const driver = {
    async request(type: string, request: any) {
      calls.push({ type, request });
      return fixture(type).response;
    },
  };
  const server = createCalendarServer({ driver: driver as any });
  const client = new Client({ name: "t", version: "1" });
  const [a, b] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(a), client.connect(b)]);
  const call = async (name: string, args: Record<string, unknown>) => (await client.callTool({ name, arguments: args })) as any;
  return { client, call, of: (t: string) => calls.filter((c) => c.type === t).map((c) => c.request) };
}

describe("tcu extras calendar", () => {
  it("exposes the six tools", async () => {
    const { client } = await connect();
    expect((await client.listTools()).tools.map((t) => t.name))
      .toEqual(["list_calendars", "list_events", "get_event", "create_event", "update_event", "delete_event"]);
  });

  it("list_events returns the page form with refs and ISO dates", async () => {
    const { call, of } = await connect();
    const r = await call("list_events", { start_date: "2026-11-07T00:00:00Z", end_date: "2026-11-14T00:00:00Z", calendar_ids: ["CAL-1"], limit: 1 });
    expect(of("ComputerUseIPCCalendarListEventsRequest")[0]).toEqual(fixture("ComputerUseIPCCalendarListEventsRequest").request);
    const page = JSON.parse(r.content[0].text);
    expect(page.calendars).toEqual([{ localRef: "cal1", id: "CAL-1" }]);
    expect(page.attendees).toEqual([
      { localRef: "a1", email: "alice@example.com", name: "Alice Example" },
      { localRef: "a2", email: "me@example.com", isCurrentUser: true },
    ]);
    expect(page.events[0]).toMatchObject({ id: ID, calendar: "cal1", attendees: ["a1", "a2"], startDate: ID.startDate, currentUserParticipantStatus: "accepted" });
    expect(Object.keys(page.events[0])).toEqual(["id", "calendar", "title", "startDate", "endDate", "isAllDay", "location", "attendees",
      "recurrenceRFC2445", "isCanceled", "currentUserParticipantStatus", "isEditable"]);
    expect(page.nextCursor).toBe("1");
  });

  it("create, update and delete go straight to the driver", async () => {
    const c = await connect();
    const r = await c.call("create_event", { calendar_id: "CAL-1", title: "Standup", start_date: "2026-11-08T00:00:00Z", end_date: "2026-11-08T01:00:00Z",
      location: "Room 1", recurrence_rfc2445: "FREQ=WEEKLY;BYDAY=MO;COUNT=4" });
    expect(r.isError).toBeFalsy();
    expect(c.of("ComputerUseIPCCalendarCreateEventRequest")[0]).toEqual(fixture("ComputerUseIPCCalendarCreateEventRequest").request);
    await c.call("update_event", { id: { ...ID, startDate: "2026-11-15T00:00:00Z", endDate: "2026-11-15T01:00:00Z" }, span: "future_events", title: "Standup (moved)" });
    expect(c.of("ComputerUseIPCCalendarUpdateEventRequest")[0]).toEqual(fixture("ComputerUseIPCCalendarUpdateEventRequest").request);
    const ok = await c.call("delete_event", { id: ID, span: "this_event" });
    expect(JSON.parse(ok.content[0].text)).toEqual({ deleted: true });
    expect(c.of("ComputerUseIPCCalendarDeleteEventRequest")[0]).toEqual(fixture("ComputerUseIPCCalendarDeleteEventRequest").request);
  });

  it("tells the model when to check with the user", async () => {
    const { client } = await connect();
    expect(client.getInstructions()).toContain("Nothing asks the user before a change is made");
  });
});
