# Browser (driven as a native app)

- If `cua.listBrowsers()` includes this browser, use the browser API instead (`cua.getBrowser`, `cua.createBrowserTab`, `cua.getTab`); drive the native window only when no browser entry can reach the page.
- Do your work in a new tab (`pressKey("cmd+t")`) rather than navigating the user's current tab away from what they had open.
- To navigate, focus the address bar (`pressKey("cmd+l")`), `setValue` or `typeText` the URL, then `pressKey("Return")`.
- Read the page's web content from the accessibility tree; it can be large, so prefer a screenshot when you only need to see layout.
- Do not close, reorder or reload the user's existing tabs or windows unless asked.
- Before submitting forms, buying, posting or signing in, confirm with the user unless the task already asked for it.
- When done, leave the tab you used open on the result unless the user asked you to close it.
