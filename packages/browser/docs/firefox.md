## Firefox

This is the user's current Firefox profile. Open a new background tab with
`await cua.createBrowserTab("firefox", url)`. For an existing tab, use
`await cua.getTab(id, { browser: "firefox" })` after listing tabs. Only claim tabs needed for this task.
An agent-created tab closes at turn end unless you call `await tab.markDeliverable()` to leave it open for the
user or `await tab.markHandoff()` to keep it for the next turn. Existing tabs are released.

Read `await tab.getAXState()` for a DOM snapshot. Use visible labels with
`await tab.playwright.getByRole("button", { name: "Save" }).click()` and
`await tab.playwright.getByLabel("Name").fill("Sam")`. Read the page again to verify each action.
Use ordinary HTTP(S) pages and top-level controls. The add-on supports plain DOM clicks, Enter on form fields
and viewport screenshots. Avoid index actions, CDP, page evaluation, browser settings and private windows.
