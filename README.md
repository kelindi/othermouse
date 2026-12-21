# Other Mouse (beta)

Other Mouse lets the AI agent in your terminal or editor (Claude Code, Codex CLI, Cursor, opencode) use your Mac's
apps and browser in the background, while you keep using the Mac yourself.

## Requirements

- macOS 14 Sonoma or later
- A Mac with Apple Silicon (M1 or later)
- At least one agent: Claude Code, Codex CLI, Cursor or opencode (others work through MCP)

## Install

1. Download Other Mouse from [othermouse.com](https://othermouse.com) and open the DMG.
2. Drag **Other Mouse** to **Applications**.
3. Open Other Mouse from Applications. It lives in the menu bar (two small pointers).
4. Follow the setup window: grant **Accessibility** and **Screen Recording**, add Other Mouse to your agents, and
   try the short test drive.

## Connect your agents

The setup window adds Other Mouse to Claude Code, Codex CLI, Cursor and opencode with one click, and gives you a
setup prompt for other agents. To add more later, choose **Add to Agents…** in the menu-bar menu (or the **Agents** page
in Settings).

You can also connect an agent from Terminal:

```sh
"/Applications/Other Mouse.app/Contents/MacOS/othermouse" install claude --write ~
```

Use `codex`, `cursor` or `opencode` in place of `claude` for the other agents. Leave out `--write ~` to see the
changes without making them. Start a new agent session afterwards.

## Using it

Ask your agent for things that need the Mac: "check my calendar for Thursday", "fill in this form in Chrome",
"rename these photos in Finder", "find the setting that turns off…". The agent works in the background; apps are not
brought to the front.

- **No approval prompts.** Agents can use your apps and websites without asking Other Mouse first; your agent asks you before it
  does something sensitive (sending, buying, deleting, changing security settings). Terminals, agent apps and system
  security prompts are never available to agents.
- **⇧⌘Esc pauses Other Mouse.** Press it anywhere (or choose **Pause Other Mouse** in the menu): whatever the agent was
  doing is cut off and it is told to stop and check with you. Agents stay off until you resume: ⇧⌘Esc again, **Resume**
  in the menu or the Settings window, or opening the app.
- **Menu bar.** The icon shows what the agent is doing (Acting, Reading, Error). The
  menu lists the apps in use, with **Stop Using …** for each, plus **Pause Other Mouse**, **Settings…**, **Add to Agents…**, **Connect Chrome…** and **Set up…**.

## Browser

Agents get their own private, hidden Chromium browser. To let them work in your own Chrome (with your sign-ins),
choose **Connect Chrome…** in the menu-bar menu (or **Connect…** on Settings' Agents page): it installs the connector,
then walks you through loading the extension with Developer mode in `chrome://extensions`. Repeat the last two steps
in each Chrome profile agents may use. Tabs an agent opens are grouped under **Other Mouse**. Websites need
no approval from you; list sites agents must never use under `origins.denied` in `~/.tcu/browser/config.json`.

## Settings

Choose **Settings…** (⌘,) in the menu-bar menu. It has two pages:

- **Cursor**: the cursor (Mark, Classic or Off), the trailing pointer, the agent's color, Presence (Menu bar or
  Banner) and the live viewer, with a live preview.
- **Agents**: add Other Mouse to each agent, and connect Chrome.

## Privacy

Other Mouse runs entirely on your Mac and has no telemetry or analytics. Screenshots and on-screen text that your
agent reads go to your agent, and from there to the model provider your agent uses, just like anything else you
share with it.

The optional [live control pilot](docs/live-control.md) is disabled by default. If you enable a selector, Other Mouse sends it the goal and candidate labels for multiple-choice steps. The Apple selector runs on device. Optional goal planning may send candidate labels mentioned in the goal before the corresponding controls appear. Window images require both host and per-run opt-in. A configured remote fallback can receive the same data.

Optional [task checkpoints](docs/live-memory.md) store progress and any host-provided notes in a private directory you choose. The data stays there until you remove it. [Window annotations](docs/window-annotations.md) are also opt-in.

## Uninstall

In Settings, open the **Other Mouse** app menu and choose **Uninstall Other Mouse…**. It removes Other Mouse from
your agents and deletes its data. Or from Terminal:

```sh
"/Applications/Other Mouse.app/Contents/MacOS/othermouse" uninstall all --write ~ --purge
```

then drag Other Mouse from Applications to the Trash.

## Beta notes and known issues

- Agents only start using Other Mouse in sessions started after you connect them.
- If a permission shows as on but the agent still can't see or control apps, use **Set up…** to fix it (macOS
  sometimes keeps a stale grant after an update).
- Some apps expose little to accessibility; the agent then falls back to screenshots, which is slower.
- Apps opened by the agent stay open after it finishes.
- Chrome shows a "developer mode extensions" notice while the extension is loaded from a folder.
- Other Mouse updates itself. To check now, choose **Check for Updates…** in the menu-bar menu.

## Bug reports

**Copy Diagnostics** in the menu-bar menu saves a zip (versions, permissions, logs; no screenshots) to attach to a
report.

---

Building from source, the developer CLI and tests: [docs/DEVELOPING.md](docs/DEVELOPING.md).

## License

Copyright © 2026 Two Supply. Other Mouse is free software, released under the [GNU General Public License v3.0](LICENSE):
you may use, change and share it, and anything you distribute that is built on it must be released under the same
license with its source. It comes with no warranty. Third-party components keep their own licenses; see
[THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt).

The Other Mouse name and logo are not covered by that license. Please give a fork its own name and icon.

Contributions are welcome. By sending one you agree that Two Supply may also release it under other terms.
