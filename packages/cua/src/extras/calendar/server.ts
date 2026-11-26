// `tcu extras calendar`: EventKit calendars through the driver. Nothing here asks the user; the agent is told to
// confirm changes the request did not name.
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import { DriverClient, type Driver } from "../../driver.js";
import { compact, isoDates, json, swiftDate, tool, type Content } from "../messages/shared.js";

interface WireEventID { identifier: string; startDate: number; endDate: number }
interface WireAttendee { email?: string | null; name?: string | null; isCurrentUser?: boolean | null }
interface WireEvent {
  id: WireEventID; calendarID: string; title: string; startDate: number; endDate: number; isAllDay: boolean;
  location?: string | null; notes?: string | null; url?: string | null; attendees: WireAttendee[]; recurrenceRFC2445?: string | null;
  isCanceled: boolean; currentUserParticipantStatus: string; isEditable: boolean;
}

/** The token-efficient page form: each calendar and attendee once, referenced by localRef. */
export function pageForm(events: WireEvent[], nextCursor?: string | null): Record<string, unknown> {
  const calendars: { localRef: string; id: string }[] = [];
  const attendees: ({ localRef: string } & WireAttendee)[] = [];
  const calRef = (id: string) => (calendars.find((c) => c.id === id) ?? calendars[calendars.push({ localRef: `cal${calendars.length + 1}`, id }) - 1]!).localRef;
  const attRef = (a: WireAttendee) => {
    const key = a.email ?? a.name ?? "";
    const hit = attendees.find((x) => (x.email ?? x.name ?? "") === key);
    if (hit) return hit.localRef;
    const ref = `a${attendees.length + 1}`;
    attendees.push(compact({ localRef: ref, email: a.email ?? undefined, name: a.name ?? undefined, isCurrentUser: a.isCurrentUser ?? undefined }));
    return ref;
  };
  const mapped = events.map((e) => ({
    id: e.id, calendar: calRef(e.calendarID), title: e.title, startDate: e.startDate, endDate: e.endDate, isAllDay: e.isAllDay,
    location: e.location, notes: e.notes, url: e.url, attendees: e.attendees.map(attRef), recurrenceRFC2445: e.recurrenceRFC2445,
    isCanceled: e.isCanceled, currentUserParticipantStatus: e.currentUserParticipantStatus, isEditable: e.isEditable,
  }));
  return isoDates(compact({ events: mapped, calendars, attendees, nextCursor: nextCursor ?? undefined })) as Record<string, unknown>;
}

const EVENT_ID = z.object({
  identifier: z.string(), startDate: z.string().describe("ISO-8601, as returned"), endDate: z.string().describe("ISO-8601, as returned"),
}).describe("The event's id object exactly as returned by list_events or get_event");
const SPAN = z.enum(["this_event", "future_events"]).describe("For repeating events: just this occurrence, or this and all later ones");

const wireID = (id: { identifier: string; startDate: string; endDate: string }): WireEventID =>
  ({ identifier: id.identifier, startDate: swiftDate(id.startDate, "id.startDate")!, endDate: swiftDate(id.endDate, "id.endDate")! });

export interface CalendarServerOptions { driver?: Driver }

export function createCalendarServer(opts: CalendarServerOptions = {}): McpServer {
  const driver = opts.driver ?? new DriverClient();
  const server = new McpServer(
    { name: "tcu-calendar", version: "0.1.0" },
    { instructions: "Read the user's calendars and events, and create, change or delete events. List at most 31 days at a time. Nothing asks the user before a change is made: ask them first before deleting an event, changing a repeating series, or adding attendees (they are sent invitations), unless their request named that change." },
  );

  const getEvent = (id: WireEventID) => driver.request("ComputerUseIPCCalendarGetEventRequest", { id }) as Promise<WireEvent>;

  tool(server, "list_calendars", "List the user's calendars with their ids, accounts, whether they can be edited, and which is the default.", {},
    async () => json(await driver.request("ComputerUseIPCCalendarListCalendarsRequest", {})));

  tool(server, "list_events",
    "List events (repeating events expanded into occurrences) between two dates at most 31 days apart, sorted by start. Pass nextCursor back as cursor for more.",
    {
      start_date: z.string().describe("ISO-8601 start"), end_date: z.string().describe("ISO-8601 end"),
      calendar_ids: z.array(z.string()).optional(), limit: z.number().int().min(1).max(500).optional().describe("Default 50"),
      cursor: z.string().optional(),
    },
    async (a) => {
      const page = await driver.request("ComputerUseIPCCalendarListEventsRequest", compact({
        startDate: swiftDate(a.start_date, "start_date"), endDate: swiftDate(a.end_date, "end_date"),
        calendarIDs: a.calendar_ids ?? [], limit: a.limit ?? 50, cursor: a.cursor,
      })) as { events: WireEvent[]; nextCursor?: string | null };
      return text(pageForm(page.events, page.nextCursor));
    });

  tool(server, "get_event", "Get one event occurrence by its id object.", { id: EVENT_ID },
    async (a) => text(pageForm([await getEvent(wireID(a.id))])));

  const FIELDS = {
    calendar_id: z.string().optional(), title: z.string().optional(), start_date: z.string().optional().describe("ISO-8601"),
    end_date: z.string().optional().describe("ISO-8601"), is_all_day: z.boolean().optional(), location: z.string().optional(),
    notes: z.string().optional(), url: z.string().optional(),
    recurrence_rfc2445: z.string().optional().describe('RFC 2445 RRULE value, e.g. "FREQ=WEEKLY;BYDAY=MO;COUNT=4"'),
    attendees: z.array(z.object({ email: z.string().optional(), name: z.string().optional() })).optional(),
  };
  const fields = (a: any) => compact({
    calendarID: a.calendar_id, title: a.title, startDate: swiftDate(a.start_date, "start_date"), endDate: swiftDate(a.end_date, "end_date"),
    isAllDay: a.is_all_day, location: a.location, notes: a.notes, url: a.url, recurrenceRFC2445: a.recurrence_rfc2445, attendees: a.attendees,
  });

  tool(server, "create_event", "Create an event. Without end_date it lasts one hour (or the whole day when all-day).",
    { ...FIELDS, title: z.string().min(1), start_date: z.string().describe("ISO-8601") },
    async (a) => {
      const event = await driver.request("ComputerUseIPCCalendarCreateEventRequest", { ...fields(a), isAllDay: a.is_all_day ?? false }) as WireEvent;
      return text(pageForm([event]));
    });

  tool(server, "update_event", "Change an event. Only the fields you pass change; an empty string clears a text field.",
    { id: EVENT_ID, span: SPAN, ...FIELDS },
    async (a) => {
      const id = wireID(a.id);
      const event = await driver.request("ComputerUseIPCCalendarUpdateEventRequest", { id, span: a.span, ...fields(a) }) as WireEvent;
      return text(pageForm([event]));
    });

  tool(server, "delete_event", "Delete an event (not recoverable).", { id: EVENT_ID, span: SPAN },
    async (a) => {
      const id = wireID(a.id);
      await driver.request("ComputerUseIPCCalendarDeleteEventRequest", { id, span: a.span });
      return text({ deleted: true });
    });

  return server;
}

const text = (value: unknown): Content[] => [{ type: "text", text: JSON.stringify(value) }];

/** `tcu extras calendar`: serves over stdio until the client disconnects. */
export async function run(): Promise<void> {
  await createCalendarServer().connect(new StdioServerTransport());
}

