import { Host, type HostOptions, type ToolResult } from "../src/host/host.js";

export const PNG = Uint8Array.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0]);

export function makeHost(opts: HostOptions = {}): Host {
  return new Host({
    turnIdleMs: 0,
    driverTurnEnded: async () => {},
    services: {},
    ...opts,
    kernel: { banner: "", sandbox: false, ...opts.kernel },
  });
}

export const texts = (r: ToolResult) => r.content.map((c) => (c.type === "text" ? c.text : `<image ${c.mimeType}>`));
export const WALL = /^Wall time: \d+\.\d{4} seconds\nOutput:$/;
