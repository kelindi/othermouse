# Firefox profile smoke test on macOS

Use the installed Firefox application and a disposable profile. The add-on only needs the Other Mouse native host. No debugging port, second browser download or profile copy is required for normal use.

1. Run `make -C native/macos app CONFIG=debug SIGN_IDENTITY=- APP="build/Firefox Test.app"` from the repo root. Use a test account with no existing Other Mouse native messaging registration.
2. In that build, go to **Settings → Agents → Set Up Browsers → Set Up Firefox**. Leave **Reconnect when Firefox restarts** checked and click **Connect Firefox**. Verify that a temporary setup tab opens and closes, the original tab stays open and the connection is live. Quit and reopen Firefox with Other Mouse still running. Check that the same profile reconnects once. Press Escape during a subsequent setup to check cancellation. For manual setup choose **Set up manually → Reveal Add-on in Finder** and open `about:debugging#/runtime/this-firefox` in the test profile and use **Load Temporary Add-on** with the revealed manifest. Confirm the connected state. Firefox removes temporary add-ons on restart.
3. In the test profile, sign into a local fixture with an HttpOnly session cookie. Provide a labeled Name input and a Save button that copies the input value into a heading. Leave that page open.
4. Connect the build’s bundled `othermouse mcp` to an MCP client. Run these through its JS tool, replacing the fixture URL.

```js
let tab = await cua.getTab({url: "http://127.0.0.1:8000/start"}, {browser: "firefox"})
await tab.playwright.getByRole("textbox", {name: "Name"}).fill("done")
await tab.playwright.getByRole("button", {name: "Save"}).click()
await tab.getAXState()
await tab.getScreenshot()
let other = await cua.createBrowserTab("firefox", "http://127.0.0.1:8000/signed")
```

5. Check the heading and screenshot. The second tab should show the signed-in fixture. A concurrent session must fail to claim the original tab. Set the test home’s `.tcu/browser/config.json` to `{"origins":{"denied":["127.0.0.1"]}}` and verify subsequent snapshots and clicks fail. Remove that test setting.
6. End the turn. The original tab must remain open and the unmarked agent-created tab must close. Turn off reconnect, remove the temporary extension and run `othermouse uninstall firefox --write ~` in the test account. Chrome’s connector should be untouched.

The DOM bridge supports top-level HTTP(S) pages, labels, ordinary form actions and viewport screenshots. Firefox privileged pages, private windows, CDP, trusted input events, and cross-frame actions are outside this implementation. Test on real sites before a release. For persistent installation, arrange Mozilla signing and update the onboarding instructions to point to the signed build.


## Launch test

The opt-in Swift test `firefoxReconnectOnLaunch` runs on a Mac with Accessibility granted to the test runner and English Firefox. Use an isolated test account. First connect a disposable profile with reconnect enabled, quit Firefox and quit Other Mouse so only the test watcher is active. Use a home containing that test configuration and the prepared Firefox manifest. The test writes a readiness file into the test home. Launch the same profile when that file appears.

```sh
cd native/macos
TCU_TEST_FIREFOX_HOME="$HOME" swift test --filter firefoxReconnectOnLaunch &
runner=$!
while kill -0 "$runner" 2>/dev/null && [ ! -f "$HOME/watcher-ready" ]; do sleep 0.2; done
if [ -f "$HOME/watcher-ready" ]; then
  unlink "$HOME/watcher-ready"
  open -a Firefox
fi
wait "$runner"
```

A successful run requires a live Firefox connector socket. A registered native host alone is insufficient. Verify under a different test profile that the watcher leaves it alone.
