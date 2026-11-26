# Testing the TCU Browser extension

## Automated (no real profile touched)

```sh
pnpm build && pnpm vitest run packages/browser/test/extension
```

The suite finds Chrome for Testing (`$TCU_CHROMIUM`, `~/.tcu/browser/chromium`, or the Playwright cache) and skips
when there is none. Each run makes a temporary `--user-data-dir`, writes `com.othermouse.browser.json` into that profile's
own `NativeMessagingHosts/` dir, loads this folder with `--load-extension`, and runs headless with
`--use-mock-keychain`. It covers:

- `chrome-e2e`: the backend socket protocol end to end: `getInfo` from `hello`, inactive grouped tab titled by
  `nameSession`, CDP navigate/AX/click, cursor overlay, foreign-extension iframe blanking, raw-CDP refusals,
  >1 MiB both ways through chunks, popup adoption, turn-end order, debugger detach after the host is killed.
- `cua-e2e`: `cua.listBrowsers()` / `cua.createBrowserTab("chrome", url, {sessionName})` / `getAXState` / `click` /
  `markDeliverable` / turn end, through the browser service and socket discovery.
- `mcpapps`: `tcu mcpapps open` argument handling, the mcpapps backend on a fixture page, service listing.
- `native-host`: chunk codec, framing, client multiplexing, peer lookup, `tcu install chrome` output.

Set `TCU_TEST_CHROME_LOG=1` to see Chrome's stderr.

## Manual, with your own Chrome (you run these; nothing does it for you)

1. `pnpm build && npm link ./packages/repl` so `tcu` is on PATH.
2. `tcu install chrome` prints the plan; `tcu install chrome --write ~` writes `~/.tcu/bin/tcu-native-host` and
   `com.othermouse.browser.json` into each installed Chromium-family browser's `NativeMessagingHosts/`.
3. In `chrome://extensions` (or `edge://extensions`): Developer mode on → Load unpacked → this folder. The id must be
   `ebamfbbpkbgbapogbmokhkfbhmlembke`. Turn on "Allow access to file URLs" if the agent should upload files.
4. Optional: name the profile the agent sees: open the extension's service worker console and run
   `chrome.storage.local.set({profileName: "Work"})`, then reload the extension.
5. Check the bridge: `ls ~/.tcu/browser/sockets/` shows one `<uuid>.sock` per Chrome profile with the extension.
6. From your harness, run `js`: `await cua.listBrowsers()` lists `{type:"extension", family:"chrome", name:"Chrome (Default)"}`;
   `const t = await cua.createBrowserTab("chrome", "https://example.com", {sessionName: "🔎 Test"})` opens a background
   tab in a group titled `🔎 Test` without taking focus; `await t.getAXState()` prints the page.
7. End the turn: the agent tab closes (a tab marked with `markDeliverable()` stays, ungrouped).
8. Kill the host (`pkill -f "cli.js native-host"`): the yellow "is debugging this browser" bar disappears within a few
   seconds and Chrome starts a new host after 5 s.

Uninstall: remove the extension in `chrome://extensions`, delete `~/.tcu/bin/tcu-native-host` and every
`NativeMessagingHosts/com.othermouse.browser.json`.
