# Browser tabs beyond the accessibility tree

A tab returned by `cua.getTab()` or `cua.createBrowserTab()` is the browser client's own tab object with the `Target` methods added, so everything in the browser documentation below works on the same binding: navigation (`goto`, `back`, `forward`, `reload`), `close`, `markDeliverable`, `markHandoff`, Playwright-style locators under `tab.playwright`, the virtual clipboard, dialogs, downloads, uploads, and developer tools. `globalThis.agent` is the browser client itself; use `await agent.documentation.get("<name>")` to read the extra guides the documentation lists.

Start with the accessibility methods (`getAXState`, `click`, `typeText`, …). Switch to locators when a tab is DOM-only, when the tree does not expose what you need, or when the task calls for them. Tabs you create are cleaned up when the turn ends unless you call `markDeliverable()` (keep it open for the user) or `markHandoff()` (keep it for a later turn).
