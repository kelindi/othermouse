---
name: othermouse
description: Computer use on this Mac with Other Mouse. See and operate the user's apps and browsers in the background (read the screen, click, type, scroll, take screenshots). Use when a task needs an app's UI, System Settings or the user's own signed-in browser, or when they ask you to look at, open, check or do something on their computer. Prefer a connector, API or CLI when one does the job.
---

# Other Mouse

Other Mouse gives you a second mouse on the user's Mac. Keep research, testing and intermediate steps in the background so the user can keep working.

## Showing the user a result

When the user asks to open or show something, or you tell them you're opening a result for review, bring that result to the front on their current desktop. Respect requests to keep it in the background.

- For local files, run macOS `open` directly from the shell with quoted absolute paths. Use `open -a Preview "/absolute/path/mockup.png"` for images and PDFs, `open -a "QuickTime Player" "/absolute/path/movie.mp4"` for videos, and `open "/absolute/path/index.html"` for HTML. Pass multiple mockups together for comparison.
- Omit `-g` and `--background`. Those flags leave the viewer behind other windows. A screenshot or Other Mouse preview alone doesn't show the file on the user's desktop.
- If the viewer is on an Other Mouse desk, use the bundled `TCUClient desks list` to identify it and `TCUClient desks here <pid>` to bring that app to the user's display. The client is inside Other Mouse.app under `Contents/MacOS`.
- Verify that the requested result came forward when possible. A successful exit code alone doesn't confirm visibility. If it stayed hidden, say so.

## When to use Other Mouse

Use Other Mouse for native app interactions, the user's signed-in browser and checking what something looks like on screen.

When a connector, API, CLI or dedicated tool covers the job, use that instead.

## How

For UI automation, use the `js` tool of the `othermouse` MCP server (`mcp__othermouse__js` in Claude Code). It runs JavaScript with a `cua` object already loaded.

Your first call must be exactly one of these and nothing else:

```js
await cua.getState()                        // lists apps, browsers and tabs
let app = await cua.getApp("System Settings") // when you already know the app
```

The result carries the full manual and the current UI state. Read it, then act on the handle (`await app.click(12)`, `await app.typeText("hello")`) and finish each batch with `await app.getAXState()`.

## Rules

- Do not drive the Mac with AppleScript, `osascript`, System Events or synthetic events unless the user asks for that.
- Other Mouse does not ask the user for approval. You do: check with them before sending sensitive data, paying, deleting for good, or changing security settings, as the manual in the first result spells out.
- If a call fails because the user stopped you, stop and ask how they want to continue.
- Terminals, agent apps and system authentication dialogs are off limits; use the shell for those.
