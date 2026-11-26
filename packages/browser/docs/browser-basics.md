## Browser tabs

A tab's page is shown to you as accessibility (AX) text: one line per element, indented by depth, starting with the
element's index. Use those indices with `tab.click(i)`, `tab.typeText(i, text)`, `tab.setValue(i, value)`,
`tab.pressKey(i, key)`, `tab.scroll(i, direction)`, `tab.selectText(i, text)` and `tab.performSecondaryAction(i, name)`.
Pass `null` as the index to type or press keys at whatever is focused now.

- The first line names the tab: `Browser tab: <id>, Title: "…", URL: "…".`
- After the first full state, later reads show a diff: `~` marks changed lines and `+` added ones; removed elements
  are listed as ID ranges. "There has been no change in the accessibility tree." means exactly that: do not poll again.
  Pass `{ disableDiffing: true }` to get the full tree.
- Indices stay the same for the same element while the page lives. After a navigation they start over; using an old
  index then fails with an error that includes the fresh state.
- Reads wait for the page to settle, so do not sleep before reading state.
- Batch several actions and finish with one `getAXState()` in the same call.
- Fields that hold credentials show `<redacted>` instead of their value.
- Coordinates (`[x, y]` targets) are CSS pixels in the visible viewport, matching `getScreenshot()`.
- Native copy/paste shortcuts are disabled; use `tab.paste(i, text)` or `tab.clipboard`.
- Only `http:`, `https:` and `about:blank` URLs can be opened. Sites need no approval from the user; a site the user has blocked fails with `Browser use is not allowed on …` (don't retry).
