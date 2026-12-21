import { z } from "zod";

const pixel = z.number().finite().nonnegative();
const mark = z.object({
  kind: z.enum(["arrow", "ellipse", "box", "underline", "label"]),
  x: pixel, y: pixel, x2: pixel, y2: pixel,
  color: z.enum(["blue", "green", "red", "orange"]).optional(),
  text: z.string().trim().min(1).regex(/^[^\p{Cc}\p{Zl}\p{Zp}]+$/u)
    .refine(text => Buffer.byteLength(text) <= 120).optional(),
}).strict().refine(m => (m.kind === "label") === (m.text !== undefined), "Only labels require text")
  .refine(m => m.kind === "arrow" ? m.x !== m.x2 || m.y !== m.y2 : m.x < m.x2 && m.y < m.y2,
    "Expected a nonempty rectangle or distinct arrow endpoints");

export const inkInput = z.object({
  app: z.string().min(1), marks: z.array(mark).max(24), durationMs: z.number().int().min(250).max(15000).optional(),
}).strict();

export type InkRequest = z.output<typeof inkInput>;
