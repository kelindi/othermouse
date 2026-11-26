# Lock-screen auto-unlock: install, test, uninstall, recover

Opt-in and off by default. Installing it changes how your Mac's lock screen decides to open, so:

- **Try it in a VM first** (UTM or Parallels macOS guest, snapshot taken), then on a real Mac.
- On a real Mac, keep a way back in before you install: a **second admin account**, or **Remote Login (ssh)**
  enabled from another machine. The recovery steps below assume one of these, or a restart.
- The stock password unlock is kept as the second alternative of the rule, so a broken plug-in should only
  remove the *automatic* path. That is what this checklist verifies; until it has passed on your macOS version,
  treat it as unverified.

## What install changes

| what | where |
|---|---|
| plug-in (root:wheel, not group/other writable) | `/Library/Security/SecurityAgentPlugins/TCULockScreen.bundle` |
| driver cdhash + broker socket path | `/Library/Application Support/TCU/driver.plist` |
| broker socket directory (root, mode 1733) | `/Library/Application Support/TCU/run/` |
| byte-for-byte backup of the stock rule | `/Library/Application Support/TCU/screensaver-rule.backup.plist` |
| new right: mechanism `TCULockScreen:allow`, `tries` 1 | authorization db `com.othermouse.lockscreen.allow` |
| rule: `com.othermouse.lockscreen.allow` OR `use-login-window-ui`, `k-of-n` 1 | authorization db `system.login.screensaver` |

`system.login.console` (the login window after a restart) is never touched.

## Install

```sh
S="$HOME/Applications/Other Mouse.app/Contents/Resources/lockscreen/tcu-lockscreen.sh"
"$S" --dry-run install                       # prints every command and the new rule; changes nothing
~/"Applications/Other Mouse.app/Contents/MacOS/TCUClient" lockscreen install    # admin password prompt
~/"Applications/Other Mouse.app/Contents/MacOS/TCUClient" lockscreen status     # → installed
```

Then quit TCU from its menu-bar item so the next request starts a driver that sees the install.
The plug-in trusts only the Other Mouse.app build whose cdhash was recorded: **after every rebuild/reinstall of Other Mouse.app
(`make -C native/macos install`) run `lockscreen install` again**, or auto-unlock silently stays off.

## Manual checklist (VM first)

Record macOS version and result of each step.

1. **Password still works.** Lock (⌃⌘Q), type your password → unlocks. Repeat with a wrong password → stays locked,
   then the right one → unlocks. *If this fails, stop and run Uninstall.*
2. **Plug-in loads.** `log show --last 5m --predicate 'process BEGINSWITH "SecurityAgent" OR process == "authd"' | grep -i tcu`
   shows no load errors for `TCULockScreen`.
3. **No active turn → stays locked.** With no agent running, lock the screen; from ssh run
   `tcu tools` or a REPL call that targets TextEdit (any app request) → it fails with `-10020`
   `The screen is locked. Computer Use cannot see or control apps until the user unlocks it.` Screen stays locked.
4. **Active turn → unlocks once.** Start an agent turn that calls `cua.getApp("TextEdit")` (creates a session),
   then, in the same turn, lock the screen, don't touch anything for 2 s, and let the agent call `getApp` again.
   Expect: display wakes, screen unlocks without a password, the request succeeds, and a black cover reading
   `Press any key or click to unlock` hides the desktop while the agent keeps working in the background.
5. **Cover relocks.** Press any key on the cover → the real lock screen appears at once; your password unlocks it.
6. **Turn end relocks.** Repeat 4, let the turn end (or press Esc) → the screen locks again.
7. **Physical input pauses.** Start a turn with a session, lock, then move the mouse or press a key on the lock
   screen (after 1 s), and let the agent request again → stays locked, `-10020`; stderr of TCUService logs
   `Automatic unlock is paused because physical input was detected.`, and where macOS allows windows above
   the lock screen the same notice appears there. It stays paused until you unlock yourself.
8. **Cap.** With the plug-in made to deny (e.g. stop TCU between attempts), at most 3 attempts per locked episode.
9. **Stranger is refused.** While locked with a pending attempt, `nc -U "/Library/Application Support/TCU/run/lockscreen.sock"`
   and send `{"type":"authorize"}` → `{"allow":false}` (only Apple's SecurityAgent/authorizationhost are trusted).
10. **Uninstall restores.** Run Uninstall below; `security authorizationdb read system.login.screensaver` shows
    `rule` = `use-login-window-ui`, no `k-of-n`; `status` → `not installed`; step 1 still passes.

Open questions this checklist settles:
whether loginwindow keeps its own password UI with a two-delegate rule (else the AX target in step 4 is
SecurityAgent's dialog), whether SecurityAgentHelper may connect to the socket under `/Library/Application Support`,
whether a listen-only HID tap sees input on the lock screen, and whether a window above the shielding level shows there.

## Uninstall

```sh
~/"Applications/Other Mouse.app/Contents/MacOS/TCUClient" lockscreen uninstall   # → Stock screen-unlock behavior restored
```

It writes the backup back unchanged (or the stock `use-login-window-ui` rule if there is no usable backup),
removes the right, the plug-in, `driver.plist` and the socket directory, then re-reads the rule to check.

## Recovery

If the lock screen refuses your password:

1. **Restart** (hold the power button). The login window after a restart uses `system.login.console`, which
   TCU never changes, so you can log in normally. Then run Uninstall, or the commands in step 3.
2. **From another admin account** (Fast User Switching from the lock screen's user list) **or over ssh**, run step 3.
3. Restore by hand (any admin shell):
   ```sh
   sudo security authorizationdb write system.login.screensaver < "/Library/Application Support/TCU/screensaver-rule.backup.plist"
   # no backup? write the stock rule:
   sudo security authorizationdb write system.login.screensaver use-login-window-ui
   sudo security authorizationdb remove com.othermouse.lockscreen.allow
   sudo rm -rf /Library/Security/SecurityAgentPlugins/TCULockScreen.bundle "/Library/Application Support/TCU"
   ```
4. **Safe mode** (Apple silicon: hold power until startup options, pick the disk, hold Shift, "Continue in Safe Mode";
   Intel: hold Shift at boot) still evaluates the
   same authorization database, so it is a way to log in, not a fix: log in there and run step 3.
5. **Recovery OS** as a last resort: Utilities → Terminal, then delete the plug-in from the data volume
   (`rm -rf "/Volumes/Macintosh HD/Library/Security/SecurityAgentPlugins/TCULockScreen.bundle"`), restart, log in
   (step 1) and run step 3. Do not edit `/var/db/auth.db` directly.
