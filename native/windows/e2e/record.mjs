// Talk to a running tcu-windows-driver directly (no MCP host, no policy check): list windows, or record one window's raw
// `get_window_state` as a fixture. Needs `pnpm build` first. Usage (from the repo root, driver already started):
//   node native/windows/e2e/record.mjs                      → ping + list_windows
//   node native/windows/e2e/record.mjs <windowId> <out.json> → raw get_window_state (with document text) to a file
import { writeFileSync } from "node:fs";
import { DriverClient } from "../../../packages/cua/dist/driver.js";
import { windowsPipePath } from "../../../packages/cua/dist/host/windows/launch.js";

const client = new DriverClient({ socketPath: windowsPipePath(), launch: false });
const [arg, out] = process.argv.slice(2);
console.log("ping:", await client.ping());
if (!arg) {
  console.log(JSON.stringify(await client.request("DesktopWindows.list_windows", {}), null, 1));
} else {
  const state = await client.request("DesktopWindows.get_window_state", { window: Number(arg), include_text: true, include_screenshot: false });
  writeFileSync(out, `${JSON.stringify(state, null, 1)}\n`);
  console.log(`wrote ${out}`);
}
client.close();
