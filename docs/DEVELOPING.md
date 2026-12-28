# Developing Other Mouse

Internal names: the dev CLI is `tcu` (bundled as `othermouse`), the bundle id is `com.othermouse.app`, state lives in
`~/.tcu`, environment variables start with `TCU_`, and the Swift modules are `TCU*`. User-facing text says
"Other Mouse".

```
harness ──MCP stdio──► tcu mcp (js REPL host: policy) ──► native driver (Other Mouse.app / tcu-linux-driver)
                          └─ sandboxed kernel runs the model's JS (`cua`, `agent` browser)
```

`tcu mcp` exposes `js`, `js_reset` and `turn_ended`; the model writes JavaScript against `cua`. `tcu tools` is a plain
10-tool server for harnesses that prefer one call per action.

## Build from source

Needs Node 22+, pnpm, and on macOS Xcode 16+.

```sh
pnpm install && pnpm build
make -C native/macos install          # macOS: builds and installs ~/Applications/Other Mouse.app (with othermouse)
cargo build --release --manifest-path native/linux/Cargo.toml   # Linux instead
npm link ./packages/repl              # puts `tcu` on PATH
tcu service ensure                    # macOS: starts the driver, trusts this node
```

`make -C native/macos` (no target) builds the app into `native/macos/build` without installing it.

## The `tcu` CLI

`tcu install <harness>` prints the config; add `--write ~` to merge it into your files (it also adds the turn-end hook).

| harness | command | what it sets up |
|---|---|---|
| Claude Code | `tcu install claude --write ~` | `tcu mcp` server + `Stop`/`SubagentStop` hooks → `tcu turn-ended` |
| opencode | `tcu install opencode --write ~` | `mcp.othermouse` in `opencode.json` + a `session.idle` plugin |
| Cursor | `tcu install cursor --write ~` | `~/.cursor/mcp.json` + `stop` hook |
| Codex CLI | `tcu install codex --write ~` | `[mcp_servers.othermouse]` + `notify` (an existing notify is chained) |
| anything else | run `tcu mcp` over stdio | turns end after 60 s idle (`TCU_TURN_IDLE_MS`) |

Browsers: `tcu install chromium` (managed Chrome for Testing) or `tcu install chrome` (extension + native host).
Extras (macOS): `tcu extras messages|calendar|record` are separate MCP servers. `tcu settings` opens the
Settings window. `tcu --help` lists everything.

Everything Settings doesn't show (cursor size, state colors, motion, banner text, viewer size and corner, large title
cards via `ui.titleCards`, …) lives in `~/.tcu/config.json` (only values you change).

Desks (macOS; the last onboarding step and Settings → Desks turn them on or off): `"desks": {"enabled": true}` in `~/.tcu/config.json` (or `TCU_DESKS=1` for the
driver) gives each conversation its own desk, a headless Retina (2x) virtual display that holds the windows of the apps
its agent launches ("Calculator is on Claude's desk"; `Sources/TCUDesk`, user-visible strings in `DeskText`). The keeper checks for stray
windows every 0.1 s for the first 10 s, then every second. A ⌘Tab or Dock switch brings a desk app onto the main
display. The expanded viewer and status menu also offer **Bring here** for both desk and shared apps. For shared
apps this raises the existing window in place. Desk moves are checked against the on-screen window list before
**Send back** replaces **Bring here**.

Click the mini preview to expand it, or drag it to move it without opening it. It shrinks again when you move away.
Hover over the expanded preview to see its controls. Use the arrows to switch cards or click the name to pick an app or tab.
The selected card stays in front as other apps update. Closing a card hides it for this turn.
Click an expanded desk preview to control it. A blue ring appears and the agent's native actions on that app wait.
Press Esc or move the pointer away to give control back.

On a Mac with the viewer running, browser cards show the latest viewport after each batch of actions. **Bring here**
opens that tab in its browser and keeps it open after the turn. The local viewer holds thumbnails in memory.
Chrome, Firefox and managed Chromium draw the agent pointer on the page without moving your Mac pointer.
The command `TCUClient desks [list | here <app> | back <app>]` manages desk placement from a terminal.
`TCU_DESK_TRACE=1` logs what the desk manager does.

## Platforms

| | status |
|---|---|
| macOS 14+ | full: native apps, browsers, viewer, extras, opt-in lock-screen unlock |
| Linux (X11 + AT-SPI) | `cua` desktop surface; verified in a Docker desktop (`native/linux/e2e/run.sh`) |
| Windows (UIA) | in progress |

## Safety model

- Every app call is checked against policy: system auth UI and the app hosting the asking agent are forbidden,
  `deniedApps` are denied. Terminals, code editors and other agent apps are allowed. Other apps need no approval from the user; the agent docs (`packages/cua/docs/confirmations.md`) tell the
  model when to ask. Websites, downloads, uploads and audio recording are the same: no prompt (a site can be blocked
  with `origins.denied` in `~/.tcu/browser/config.json`), and so are the extras (Messages, Calendar, Record & Replay):
  their tool descriptions tell the model when to check with the user. The driver has no consent cards of its own.
- Esc aborts what is running and tells the agent once; it does not keep anything off. There is no back-off when the
  user works in the same app, and two agents may use one app.
- Model code runs in a separate kernel process that cannot reach the driver (a Seatbelt profile on macOS, a private
  token-gated driver on Linux and Windows).
- Sessions end with each turn.
- The lock-screen auto-unlock is off by default and needs an admin to install (`tcu lockscreen install`).

## Tests

```sh
pnpm build && pnpm test
swift build --package-path native/macos && swift test --package-path native/macos
cargo test --manifest-path native/linux/Cargo.toml
```

Desks live: `TCU_LIVE_DESKS=1 swift test --package-path native/macos --filter LiveDeskDisplay` (a display, no apps) and
`native/macos/.build/debug/TCUService --desk-demo [/System/Applications/Calculator.app]` from a terminal with
Accessibility (launch onto a desk, the viewer with real HID mouse events: hover, take control, clicks on the video,
Esc, also while an agent keeps clicking; Bring here / Send back; the status menu, focus guard, pointer fence; here /
back / quit / release / relaunch through the router held on the desk for 10 s; teardown; quits the app it launched and
refuses one that is already running). It moves the real pointer for a few seconds. With `TCU_UI_DEMO_OUT=<dir>` it
also saves the frame the viewer shows. Desk viewer snapshots without any window on screen:
`TCU_UI_DEMO_OUT=<dir> swift test --package-path native/macos --filter deskViewerSnapshots`.

UI snapshots without Screen Recording: `TCU_UI_DEMO_OUT=<dir> native/macos/.build/debug/TCUService --ui-demo all` (or
`banner`, `ask`, `stop`, `glance`, `desk`, `recording`, `permissions`, `onboarding`, `settings`, `status`, `cursor`; light
and dark).

## Release

`make -C native/macos dmg NOTARY_PROFILE=<profile>` builds, signs (Developer ID), notarizes and staples the disk image. After a
dependency or Node bump, regenerate `THIRD_PARTY_NOTICES.txt` (the app bundles it with `LICENSE`):
`make -C native/macos cli`, then `node scripts/third-party-notices.mjs <Node's LICENSE for NODE_VERSION>`
(from the Node tarball or `https://raw.githubusercontent.com/nodejs/node/<version>/LICENSE`).

## Docs

- Model-facing docs: `packages/cua/docs/` (first-call manual), `packages/browser/docs/`, `packages/repl/instructions/`.
