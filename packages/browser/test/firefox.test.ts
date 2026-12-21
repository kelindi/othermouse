import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, it } from "vitest";
import { installFirefox, uninstallChrome, infoFromHello } from "../src/native-host/index.js";
import { apiSupport } from "../src/manifest.js";

it("registers the Firefox add-on only and prepares a static selector engine", () => {
  const home = mkdtempSync(join(tmpdir(), "om-fx-"));
  try {
    const opts = { home, cliPath: "/tmp/test cli" };
    const plan = installFirefox(opts);
    expect(existsSync(plan.wrapperPath)).toBe(false);
    const r = installFirefox({ ...opts, write: true });
    const manifest = JSON.parse(readFileSync(r.manifests[0]!, "utf8"));
    const extension = JSON.parse(readFileSync(join(r.extensionDir, "manifest.json"), "utf8"));
    expect(manifest.allowed_extensions).toEqual([extension.browser_specific_settings.gecko.id]);
    expect(manifest.allowed_origins).toBeUndefined();
    expect(extension.permissions).not.toContain("debugger");
    uninstallChrome({ home, write: true });
    expect(readFileSync(join(r.extensionDir, "selectors.js"), "utf8")).toContain("OtherMouseInjected");
    expect(readFileSync(r.wrapperPath, "utf8")).toContain("'/tmp/test cli'");
  } finally { rmSync(home, { recursive: true, force: true }); }
});

it("advertises Firefox tab claims and DOM actions without CDP or evaluation", () => {
  const info = infoFromHello({ type: "hello", extensionInstanceId: "abc", family: "firefox" });
  expect(info.type).toBe("extension");
  expect(info.capabilities.tab).not.toContain("cdp");
  expect(apiSupport(info)).toMatchObject({
    "Tab.ax": false, "Tab.playwright": true, "BrowserUser.claimTab": true, "PlaywrightAPI.evaluate": false,
    "PlaywrightLocator.fill": true, "Tab.markDeliverable": true,
  });
});
