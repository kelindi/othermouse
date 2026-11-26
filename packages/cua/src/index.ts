// @tcu/cua host side: native driver client, the `desktop` service with its policy check, `tcu tools`, `tcu service`,
// and the `tcu extras` dispatcher. The kernel side is `@tcu/cua/globals` (src/kernel/).
export * from "./driver.js";
export { checkApp, createDesktopService, macAction, mapDiscoveredApp, platformTarget, MAC_METHODS } from "./desktop.js";
export type { ExecContext, HostService, DesktopServiceOptions, DesktopTarget } from "./desktop.js";
export { ACTION_DONE, createToolsServer, runTools, runToolsServer } from "./tools.js";
export { recordTrustedNode, runLockscreen, runService, runSettings } from "./service.js";
export { EXTRAS, runAppshot, runExtras } from "./extras/index.js";
