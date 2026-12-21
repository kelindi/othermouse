// Native host + `tcu install chrome`. The `tcu` CLI wires `tcu native-host` → runNativeHost()
// and `tcu install chrome [--write]` → installChrome({write}).
export { runNativeHost, startNativeHost, infoFromHello, socketDir, type Hello, type NativeHost, type NativeHostOptions } from "./host.js";
export { installChrome, installFirefox, uninstallChrome, COPIED_EXTENSION, extensionId, extensionIdFromKey, browserRoots, EXTENSION_DIR, NATIVE_HOST_NAME, type InstallChromeOptions, type InstallChromeResult } from "./install.js";
