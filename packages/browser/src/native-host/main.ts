// Direct entry for the native host (`node dist/native-host/main.js`); `tcu native-host` does the same.
import { runNativeHost } from "./host.js";

await runNativeHost();
