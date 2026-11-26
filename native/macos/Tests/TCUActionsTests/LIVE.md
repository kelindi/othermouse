# TCUActions live checks

Background-input checks that drive a real app. They are opt-in because they launch TextEdit and post events.

## Prerequisites

- The process that runs `swift test` (your terminal app) has **Accessibility** permission
  (System Settings > Privacy & Security > Accessibility). Without it the test prints `SKIP:` and passes.
- **TextEdit is not running.** The test opens its own temporary `.rtf` document and force-quits TextEdit at the
  end; if TextEdit is already open it prints `SKIP:` so it never touches your documents.
- Keep working in any other app while it runs; that is the point of the test.

## Run

```sh
TCU_LIVE=1 swift test --package-path native/macos --filter TCUActionsTests.ActionsLiveTextEdit
```

## What it does and expects (`LiveTextEditTests.swift`)

TextEdit is launched with `activates = false`, so your frontmost app stays frontmost the whole time.

| step | action | expected |
|---|---|---|
| 1 | `click` by screenshot coordinate on line 2 | caret moves to line 2 (no real cursor movement) |
| 2 | `type("héllo tcu ✓")`, then `type(" abc oo xyz o")` | both strings appear verbatim (Unicode via keycode 0 + Unicode string) |
| 3 | `pressKey("super+a")` | whole document selected (menu item pressed through AX) |
| 4 | `selectText("tcu", prefix: "héllo ", cursor_after)` | zero-length selection right after `héllo tcu` |
| 5 | `paste("**bold**", md)` | `bold` inserted after `tcu`, rendered in a Bold font; the clipboard is restored afterwards |
| 6 | `scroll` element (scroll area) down 1 page; `pages: 0` | visible character range moves down; `pages must be greater than 0` |
| 7 | `drag` across a line | a selection longer than 5 characters |
| 8 | `setValue` on the text area | value replaced exactly |
| 9 | `performSecondaryAction` `raise` on the window; `Bogus` | first succeeds; second fails with `Bogus is not a valid secondary action for 3` |
| 10 | `setValue` on the window | `Cannot set a value for an element that is not settable` |
| end | — | `NSWorkspace.frontmostApplication` and the hardware cursor position are unchanged |

## Manual: Electron app

Not automated (we only send input to apps the test launches itself). To check by hand with an Electron app you own
(e.g. a scratch VS Code window), keep another app frontmost and, from the `tcu` REPL:
`cua.getApp("Visual Studio Code")`, then `click` a text field by element id and `typeText("hello")`; the text appears
and the Electron window never comes to the front.
