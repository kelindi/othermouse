# Overlay + viewer live checks

Drawing only; nothing here sends input to any app. Everything ends by itself.

1. Demo: `swift build --package-path native/macos && native/macos/.build/debug/TCUService --overlay-demo [self]`
   (or `~/"Applications/Other Mouse.app/Contents/MacOS/TCUService" --overlay-demo self`). Without `self` it picks the topmost
   window of a background app; with `self` (or when there is none) it opens its own "Other Mouse demo" window, so
   nothing covers the target. Over ~12 s: the banner shows (`overlay.banner`, strings from `~/.tcu/config.json`), the
   two-pointer cursor (violet front pointer, trailing pointer with a knockout gap, white outlines, dark halo)
   glides along arcs to 6 points, turning toward its heading and stretching with speed (the trailing pointer lags a
   few points and settles exactly), presses on clicks (two quick presses on the second stop). The trailing pointer is
   ink while acting, then shows in turn: lime (looking), scarlet for 1.2 s (refused action), lime, lime,
   hollow (Esc), lime. The PiP viewer springs in bottom-right with the cursor (same trail color) drawn
   inside the video, then turn end: cursor fades, banner fades ~0.3 s later, viewer shrinks out. Exits after ~16 s
   (hard stop 25 s); Esc (if the terminal has Accessibility) or Ctrl-C ends it.
   - The menu-bar glyph is not part of the demo (no status item); `TCU_UI_DEMO_OUT=<dir> TCUService --ui-demo status`
     renders it per state, `--ui-demo cursor` renders the cursor per state at 1× and 4× offscreen.
   - Expected: where your frontmost window overlaps the target, the cursor is hidden behind it (level juggling).
   - No Screen Recording for the launching process → the viewer is skipped with a printed message.
   - Edit `~/.tcu/config.json` `overlay` and rerun: changes apply without restarting the service.
2. With the TCUActions live script (`Tests/TCUActionsTests/LIVE.md`) and the service running: the cursor reaches each
   action point before the event fires (willAct returns ≤ 350 ms), the controlled app never comes forward, the banner
   shows during the session and fades after `tcu turn-ended`.
3. Viewer: send `TCUViewerRequest {"mode":"hide"}` → hidden for the rest of the turn; `{"mode":"show"}` → shown even if
   the app is frontmost; close button → hidden until the next turn. `~/.tcu/config.json` `{"viewer":"off"}` disables auto.
4. Audio: `swift test --package-path native/macos --filter threeSecondRecordingIsAValidWav` (runs when the test process
   has Screen Recording; otherwise skipped).
