# Spatial collaboration — experimental native prototype

The prototype explores three related interactions: point to a region of an actual
window and describe a task; review a bounded handoff; let the user take priority
when returning to the target app. It does not replace the installed driver.

## Run the companion

```sh
./prototypes/spatial/build.sh /tmp/othermouse-spatial-preview
```

Open the resulting **Spatial Collaboration.app**. Choose an eligible visible
window in the current desktop/Space, select a rectangle, describe the intent,
and approve the draft. A proportional geometry preview shows the selected
region without taking a screenshot. Copy the handoff into an existing agent
only when ready. Clear cancels the local task. The marker is click-through.

The companion uses window-server geometry and metadata, not screen pixels,
keyboard monitoring, or network calls. An obscured region, moved/replaced
window, or unknown foreground ownership prevents handoff. The user may need
to bring the target to the current desktop. Window metadata cannot verify
underlying content changes, so the agent must re-observe the exact target.
Automatic execution and service integration are not implemented. The user
controls explicit clipboard transfer; the agent's existing authorization
requirements still apply.

## Driver-side opt-in policy

- `TCU_SPATIAL_YIELD=1` conservatively refuses new native input actions while
  the target process is foreground or ownership is unknown. Read observations
  remain available. Foreground ownership is process-level, not window-level.
- `TCU_SPATIAL_REVIEW=1` asks for approval for each ordinary native mutation,
  displaying the app and action category (not typed/pasted private content).
  It disables live requests in that mode. It is a request-category review, not
  a predicted visual diff.
- Revalidate target PID, session/turn, deadline, permissions, screen lock and
  ownership after waits or consent. A canceled or invalidated request is never
  silently replayed. Re-observe and issue a fresh request after handback.
- Post-action observations validate the same existing target/session without
  pretending to be a second mutation or showing a second consent prompt. The
  observation-only context is internal to the service and cannot be dispatched
  as input by the action handler.

Both opt-ins default off. The gates do not guarantee interruption of already
dispatched actions, and do not govern browser-extension actions. Do not run a
candidate driver alongside an installed service. Neither flag is enabled in
the installed app by this prototype.

## Local verification

```sh
./prototypes/spatial/build.sh /tmp/othermouse-spatial-preview
./prototypes/spatial/test-policy.sh
# On a supported full Swift toolchain:
cd native/macos
swift run SpatialPolicySmoke
```

- 27 portable state/visibility assertions passed, including invalid/covered
  regions, stale windows and unknown ownership.
- 18 isolated policy assertions passed: foreground/unknown ownership refusal,
  reads, per-request approval, denial, expiry, process/permission/lock/session
  changes during approval, takeover during a viewer wait, fresh handback,
  blocked live batching, and post-action observation without a second approval.
  The runner compiles the actual policy gate body, actual TCUProtocol, app
  resolver and policy list; it excludes only the live environment extension
  and substitutes inert test adapters for the native consent UI and pause
  signal. Injected callbacks and synthetic PIDs never launch an app or dispatch
  an input action. Display wake assertion is disabled for the smoke test.
- The native `TCUActions` target compiled successfully (native SwiftPM build
  engine). The full driver target could not be rebuilt on the current macOS
  SDK/CLT because upstream settings views use unavailable SwiftUI State macros;
  the standard Swift Testing runner was also unavailable in the earlier
  environment. The isolated direct-compiler runner avoids that unrelated UI.
  Existing cached Sparkle 2.10.0 was used for partial SwiftPM verification; the
  upstream dependency lock remains unchanged.
- The earlier companion was physically exercised against a separate native
  synthetic chart: visible window selection, real 274×130-point drag, intent
  review, approval and clear. An occluded target was refused. The revised
  companion built and its initial native layout opened; the synthetic QA window
  was not eligible in the current desktop/Space for a fresh complete retest.
  The new proportional map compiles but still needs a physical review.
  No real clipboard content was overwritten or external app mutated.

Open work: test the actual native consent panel and action dispatch in a
separate candidate-service setup, independently verify accurate per-window
ownership, and explore authorized service-level handoff. No production
integration, installation, or claim of exhaustive protection.

Upstream licensing remains GPLv3; this prototype is source, not an app
distribution or trademark claim.
