// @tcu/browser: host-side browser service (in-process in `tcu mcp`).
export { createBrowserService, BrowserService, type BrowserServiceOptions, type ExecContext, type HostService } from "./service.js";
export { ManagedChromium, findChromium, CdpPipe, type ManagedChromiumOptions } from "./backends/chromium.js";
export { SocketBackend, discoverSockets } from "./backends/socket.js";
export type * from "./backends/types.js";
export type { Envelope, WireNode } from "./ax/envelope.js";
export { installChromium, type InstallChromiumOptions } from "./install-chromium.js";
// Extension-backend entry points (native host, `tcu install chrome`, `tcu mcpapps`), re-exported for `tcu` CLI dispatch.
export { runNativeHost, installChrome, installFirefox, uninstallChrome } from "./native-host/index.js";
export { runMcpapps, McpAppsBackend } from "./backends/mcpapps/index.js";
