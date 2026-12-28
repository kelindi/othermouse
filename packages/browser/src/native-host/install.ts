import { injected } from "../playwright.js";
// `tcu install chrome`: writes the wrapper script ~/.tcu/bin/tcu-native-host
// and the `com.othermouse.browser` native-messaging manifest into every installed Chromium-family browser, then prints how to
// load the unpacked extension. The `tcu` CLI calls installChrome(); nothing here runs on import.
import { createHash } from "node:crypto";
import { chmodSync, cpSync, existsSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { isSea } from "node:sea";
import { fileURLToPath } from "node:url";

export const NATIVE_HOST_NAME = "com.othermouse.browser";
const PACKAGE_EXTENSION = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..", "extension");
/** packages/browser/extension (from src/ or dist/native-host); in Other Mouse.app the build moves it from
 * Contents/Resources/cli/node_modules/@tcu/browser/extension to Contents/Resources/extension. */
export const EXTENSION_DIR = existsSync(PACKAGE_EXTENSION) ? PACKAGE_EXTENSION : resolve(PACKAGE_EXTENSION, "../../../../../extension");

/** Chrome's id for a `key`: first 32 hex digits of sha256(DER public key), digits 0-f mapped to a-p. */
export function extensionIdFromKey(key: string): string {
  const hex = createHash("sha256").update(Buffer.from(key, "base64")).digest("hex").slice(0, 32);
  return [...hex].map((h) => String.fromCharCode(97 + parseInt(h, 16))).join("");
}

/** The Chrome Web Store's id for the published extension (the store assigns its own).
 * Unset until the first upload; the connector then accepts both it and the development id. */
export const STORE_EXTENSION_ID: string | undefined = undefined;

export function extensionId(dir = EXTENSION_DIR): string {
  return extensionIdFromKey(JSON.parse(readFileSync(join(dir, "manifest.json"), "utf8")).key);
}

/** User-data roots of the browsers we install for, per platform; NativeMessagingHosts/ lives inside each. */
export function browserRoots(home = homedir(), platform = process.platform): { name: string; root: string }[] {
  if (platform === "darwin") {
    const as = join(home, "Library", "Application Support");
    return [
      ["Google Chrome", "Google/Chrome"], ["Google Chrome Beta", "Google/Chrome Beta"], ["Google Chrome Canary", "Google/Chrome Canary"],
      ["Google Chrome for Testing", "Google/Chrome for Testing"], ["Chromium", "Chromium"],
      ["Microsoft Edge", "Microsoft Edge"], ["Microsoft Edge Beta", "Microsoft Edge Beta"], ["Microsoft Edge Dev", "Microsoft Edge Dev"],
      ["Microsoft Edge Canary", "Microsoft Edge Canary"], ["Brave", "BraveSoftware/Brave-Browser"], ["Vivaldi", "Vivaldi"],
      ["Arc", "Arc/User Data"],
    ].map(([name, rel]) => ({ name: name!, root: join(as, rel!) }));
  }
  const cfg = join(home, ".config");
  return [
    ["Google Chrome", "google-chrome"], ["Google Chrome Beta", "google-chrome-beta"], ["Google Chrome Canary", "google-chrome-unstable"],
    ["Chromium", "chromium"], ["Microsoft Edge", "microsoft-edge"], ["Brave", "BraveSoftware/Brave-Browser"], ["Vivaldi", "vivaldi"],
  ].map(([name, rel]) => ({ name: name!, root: join(cfg, rel!) }));
}

export interface InstallChromeOptions {
  /** Actually write files; otherwise only report the plan. */
  write?: boolean;
  home?: string;
  /** Absolute node binary for the wrapper (default: this process's node; "" runs `cliPath` directly, the bundled binary). */
  nodePath?: string;
  /** Absolute tcu CLI script (default: this process's argv[1]). Run as `<node> <cli> native-host`. */
  cliPath?: string;
  /** Extra args after the CLI path (default ["native-host"]). */
  cliArgs?: string[];
  /** Install for these user-data dirs only (e.g. a test profile) instead of every installed browser. */
  userDataDirs?: string[];
  /** The extension to load (default EXTENSION_DIR). Inside an .app it is copied to `<home>/` + COPIED_EXTENSION on
   * write: Chrome's Load unpacked picker cannot open an app bundle. */
  extensionSource?: string;
  /** Where the wrapper goes (default ~/.tcu/bin/tcu-native-host). */
  wrapperPath?: string;
}

export interface InstallChromeResult { extensionId: string; extensionDir: string; wrapperPath: string; manifests: string[]; text: string }

const sh = (s: string) => `'${s.replaceAll("'", `'\\''`)}'`;
/** Home-relative copy of the bundled extension (Other Mouse.app's onboarding reveals it). */
export const COPIED_EXTENSION = join("Library", "Application Support", "Other Mouse", "extension");
const NAME = isSea() ? "othermouse" : "tcu";

export function installChrome(opts: InstallChromeOptions = {}): InstallChromeResult {
  const home = opts.home ?? homedir();
  const id = extensionId();
  const wrapperPath = opts.wrapperPath ?? join(home, ".tcu", "bin", "tcu-native-host");
  const nodePath = opts.nodePath ?? process.execPath;
  const cliPath = opts.cliPath ?? realpathSync(process.argv[1]!);
  const cliArgs = opts.cliArgs ?? ["native-host"];
  const source = opts.extensionSource ?? EXTENSION_DIR;
  const extensionDir = source.includes(".app/") ? join(home, COPIED_EXTENSION) : source;
  const dirs = opts.userDataDirs?.map((root) => ({ name: root, root })) ?? browserRoots(home).filter((b) => existsSync(b.root));
  const manifests = dirs.map((b) => join(b.root, "NativeMessagingHosts", `${NATIVE_HOST_NAME}.json`));
  const manifest = {
    name: NATIVE_HOST_NAME,
    description: "Other Mouse browser bridge",
    path: wrapperPath,
    type: "stdio",
    allowed_origins: [id, STORE_EXTENSION_ID].filter(Boolean).map((x) => `chrome-extension://${x}/`),
  };
  if (opts.write) {
    mkdirSync(dirname(wrapperPath), { recursive: true });
    writeFileSync(wrapperPath, `#!/bin/sh\nexec ${[nodePath, cliPath, ...cliArgs].filter(Boolean).map(sh).join(" ")} "$@"\n`);
    chmodSync(wrapperPath, 0o755);
    for (const m of manifests) {
      mkdirSync(dirname(m), { recursive: true });
      writeFileSync(m, JSON.stringify(manifest, null, 2) + "\n");
    }
    if (extensionDir !== source) {
      rmSync(extensionDir, { recursive: true, force: true });
      cpSync(source, extensionDir, { recursive: true });
    }
  }
  const verb = opts.write ? "Wrote" : "Would write";
  const text = [
    `${verb} ${wrapperPath} → ${[nodePath, cliPath, ...cliArgs].filter(Boolean).join(" ")}`,
    ...(manifests.length ? manifests.map((m) => `${verb} ${m}`) : ["No Chromium-family browser profile found; nothing to register."]),
    "",
    "Load the extension (once per browser profile):",
    "  1. Open chrome://extensions (edge://extensions in Edge) and turn on Developer mode.",
    `  2. Click "Load unpacked" and choose ${extensionDir}`,
    `  3. Check the id is ${id}, and turn on "Allow access to file URLs" if the agent should upload files.`,
    ...(opts.write ? [] : ["", `Run \`${NAME} install chrome --write ~\` to apply.`]),
  ].join("\n");
  return { extensionId: id, extensionDir, wrapperPath, manifests, text };
}

/** Reverses installChrome: the manifest in every browser root, the wrapper and the copied extension. */
export function uninstallChrome(opts: { home?: string; write?: boolean } = {}): { removed: string[]; text: string } {
  const home = opts.home ?? homedir();
  const targets = [
    ...browserRoots(home).map((b) => join(b.root, "NativeMessagingHosts", `${NATIVE_HOST_NAME}.json`)),
    join(home, ".tcu", "bin", "tcu-native-host"),
    join(home, COPIED_EXTENSION),
  ].filter((p) => existsSync(p));
  if (opts.write) for (const p of targets) rmSync(p, { recursive: true, force: true });
  const verb = opts.write ? "Removed" : "Would remove";
  return { removed: targets, text: targets.map((p) => `${verb} ${p}`).join("\n") };
}

/** Firefox uses a different manifest, add-on ID and native messaging directory. */
export function installFirefox(opts: InstallChromeOptions = {}): InstallChromeResult {
  const home = opts.home ?? homedir();
  const id = "browser@othermouse.com";
  const wrapperPath = opts.wrapperPath ?? join(home, ".tcu", "bin", "firefox-native-host");
  const command = [opts.nodePath ?? process.execPath, opts.cliPath ?? realpathSync(process.argv[1]!), ...(opts.cliArgs ?? ["native-host"])];
  const root = process.platform === "darwin" ? "Library/Application Support/Mozilla/NativeMessagingHosts" : ".mozilla/native-messaging-hosts";
  const manifest = join(home, root, NATIVE_HOST_NAME + ".json");
  const extensionDir = join(home, COPIED_EXTENSION, "..", "firefox");
  if (opts.write) {
    const source = opts.extensionSource ?? resolve(dirname(fileURLToPath(import.meta.url)), "..", "..", "firefox");
    const engine = injected();
    mkdirSync(extensionDir, { recursive: true });
    for (const file of ["manifest.json", "background.js", "content.js"]) cpSync(join(source, file), join(extensionDir, file));
    cpSync(join(EXTENSION_DIR, "cursor.js"), join(extensionDir, "cursor.js"));
    // Static selector engine, loaded in Firefox's isolated world. No dynamic code from the agent.
    writeFileSync(join(extensionDir, "selectors.js"), `(() => { const module = {}; ${engine}\n globalThis.OtherMouseInjected = module.exports.InjectedScript(); })();`);
    mkdirSync(dirname(wrapperPath), { recursive: true });
    writeFileSync(wrapperPath, `#!/bin/sh\nexport TCU_FIREFOX_HOST=1\nexec ${command.filter(Boolean).map(sh).join(" ")}\n`, { mode: 0o755 });
    mkdirSync(dirname(manifest), { recursive: true });
    writeFileSync(manifest, JSON.stringify({ name: NATIVE_HOST_NAME, description: "Other Mouse Firefox bridge",
      path: wrapperPath, type: "stdio", allowed_extensions: [id] }, null, 2) + "\n");
  }
  return { extensionId: id, extensionDir, wrapperPath, manifests: [manifest],
    text: `${opts.write ? "Registered" : "Would register"} ${manifest}. In Firefox, open about:debugging#/runtime/this-firefox → Load Temporary Add-on… → ${extensionDir}/manifest.json. Reload after restarting Firefox.` };
}
