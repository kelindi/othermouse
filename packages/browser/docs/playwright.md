## Playwright API

`tab.playwright` offers Playwright-style locators for cases where AX indices are awkward (bulk reads, exact
selectors, iframes). `await tab.playwright.domSnapshot()` returns an ARIA snapshot whose `[ref=eN]` handles work as
selectors: `tab.playwright.locator("aria-ref=e12")`. Locator actions wait for the element to be visible, stable and
enabled; when a locator matches several elements the error lists them. `evaluate` runs read-only JavaScript and must
not change the page. Prefer `tab.ax` input for anything the user would do with mouse and keyboard.
