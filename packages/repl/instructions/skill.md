---
name: othermouse
description: Computer use on this Mac with Other Mouse. See and operate the user's apps and browsers in the background (read the screen, click, type, scroll, take screenshots). Use when a task needs an app's UI, System Settings or the user's own signed-in browser, or when they ask you to look at, open, check or do something on their computer. Prefer a connector, API or CLI when one does the job.
---

# Other Mouse

Other Mouse gives you a second mouse on the user's Mac. Apps stay in the background and the user keeps their own pointer and focus, so they can keep working while you do.

Use it for what only the UI can do:

- a native app (Notes, Calendar, Finder, System Settings, any app without an API you can reach);
- the user's own browser, with their sign-ins and open tabs;
- checking what something looks like on screen.

When a connector, API, CLI or dedicated tool covers the job, use that instead.

## How

Everything goes through the `js` tool of the `othermouse` MCP server (in Claude Code: `mcp__othermouse__js`; load it with tool search first if it is deferred). It runs JavaScript with a `cua` object already loaded.

Your first call must be exactly one of these and nothing else:

```js
await cua.getState()                        // lists apps, browsers and tabs
let app = await cua.getApp("System Settings") // when you already know the app
```

The result carries the full manual and the current UI state. Read it, then act on the handle (`await app.click(12)`, `await app.typeText("hello")`) and finish each batch with `await app.getAXState()`.

## Rules

- Do not drive the Mac with AppleScript, `osascript`, System Events or synthetic events unless the user asks for that.
- Never bring an app to the front yourself.
- Other Mouse does not ask the user for approval. You do: check with them before sending sensitive data, paying, deleting for good, or changing security settings, as the manual in the first result spells out.
- If a call fails because the user stopped you, stop and ask how they want to continue.
- Terminals, agent apps and system authentication dialogs are off limits; use the shell for those.
