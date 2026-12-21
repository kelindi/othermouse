# Live control pilot for macOS

The normal Other Mouse loop waits for the agent to request each observation. The pilot keeps one window under observation and executes either a bounded list of presses or a goal with an unordered set of allowed controls. The model can choose among labels. It cannot invent coordinates or ask the driver to run a tool. Use this only in disposable test apps with reversible actions. The allowlist is a deployment setting, not a test of whether a button is safe.

```mermaid
flowchart TD
  A[Agent supplies goals and allowed labels] --> H[Host checks app and starts bounded run]
  H --> N[Native policy checks current turn and reserves app]
  N --> W[Observe named controls in one window]
  W --> C{All choices unique and visible?}
  C -- No --> W
  C -- Yes --> D{One choice?}
  D -- Yes --> V[Recheck window, revision, control and user authority]
  D -- No --> L{Local selector confident?}
  L -- Yes --> V
  L -- No or absent --> R{Configured chat or Anthropic selector?}
  R -- Yes --> V
  R -- No --> S[Stop and report progress]
  V -- Changed before dispatch --> W
  V -- Valid --> P[Consume revision and press once]
  P -- More steps after UI changes --> W
  P -- Last step or lost acknowledgement --> S
  X[Stop, takeover, disconnect or expiry] --> S
```

## Try it

Use the matching app and MCP host from build 15. For a source build, follow the [developer guide](DEVELOPING.md).

To use the feature from a rebuilt MCP host, set these environment variables on that host. Use a matching rebuilt native driver. Restart the host after configuration changes.

| Setting | Effect |
|---|---|
| `TCU_LIVE_APPS` | Comma-separated bundle identifiers. Unset disables the tool. Choose only disposable test apps. |
| `TCU_LIVE_NATIVE` | Set to `1` for the faster macOS path. Exact steps combine observation, matching and dispatch in Swift. AX-only runs can use verified window-targeted button clicks. |
| `TCU_LIVE_PLAN` | Set to `1` to request one set of preferences for a text-only goal. This may send the goal and labels it mentions to the configured provider before those controls become visible. |
| `TCU_LIVE_SPECULATE` | Set to `1` to let local and remote selectors race. This sends even locally solvable choices to the configured remote provider and can incur charges for canceled requests. |
| `TCU_LIVE_LOCAL_URL` | Optional loopback StartLux server, e.g. `http://127.0.0.1:18387`. |
| `TCU_LIVE_PROVIDER` | Optional `apple` for native on-device text selection, `anthropic` for Messages or `chat` for a chat completions endpoint. |
| `TCU_LIVE_FALLBACK` | Optional `anthropic` or `chat` with `TCU_LIVE_PROVIDER=apple`. Uses the model and credentials below. Leave unset for Apple alone. |
| `TCU_LIVE_MODEL` and `TCU_LIVE_API_KEY` | Chat and Anthropic require a model name. Only loopback chat endpoints can omit the key. Use a model that returns a single zero-based index. Keep credentials in the host. |
| `TCU_LIVE_CHAT_URL` | Full chat endpoint. Defaults to OpenAI chat completions. Only loopback allows plain HTTP. |
| `TCU_LIVE_IMAGES` | Set to `1` to permit individual runs to send JPEGs of the target window to configured selectors. Leave unset for labels only. |

In the JS kernel, bind the fixture in the current turn and use the returned app handle.

```js
const fixture = await cua.getApp("org.othermouse.bench.reaction")
const result = await fixture.runLive([
  { goal: "Start the fixture", choices: ["Start"] },
  { goal: "Click the target", choices: ["TARGET"] }
], { timeoutMs: 10000 })
await fixture.getAXState()
```

In plain MCP mode use `get_app_state` followed by `run_live` with the same app and steps. A single choice is an instruction to press that literal label. For multiple choices, every listed action must already be authorized. All labels must be present exactly once. A local confidence below 0.90 or missing confidence routes to the configured remote selector. Without a fallback the run returns `needs_review`. A provider error interrupts the run. The threshold is experimental.

The host sends only the goal and candidate labels to the configured selector by default. With both the host flag and `images: true`, selectors also receive a JPEG of the window, which can include private content. This includes a remote fallback if enabled. The stream stays on the Mac. The host pools HTTP connections within a run and sends independent decisions, without shared conversation history. The ordinary agent still receives the results of normal state reads.

## Goal-driven runs

Use `run_live_goal` after `get_app_state` in MCP, or pass one object to `runLive`. For example, the following task reads the currently available controls at every step and handles the simulated loading delay.

```js
await fixture.runLive({
  goal: "Preview a day pass for one adult riding the Blue line to Harbor.",
  allowedLabels: ["Start", "Blue line", "Red line", "Green line", "Harbor", "Campus", "Market",
    "Adult", "Child", "Senior", "Single ride", "Day pass", "Week pass", "Preview trip"],
  until: "Edit trip", maxActions: 12
})
```

The objective can contain up to 64 distinct allowed labels. The host intersects these with current controls. **A sole visible allowed label is pressed automatically.** More than one eligible control invokes selection. Each possible action must be acceptable in that context. Duplicate targets, cycles, repeated lack of progress and exhausted budgets stop the run for review. Seeing a unique enabled completion control returns `completed` without pressing it. Verify the actual outcome separately.

With native buttons enabled, the driver checks current geometry, process, window, role and the exact AX hit at the center. If a control cannot take the fast path, the driver can use AXPress before any event has been sent. A verified button receives a matched down/up pair addressed to its process and window. The listener recognizes the driver's clicks by sender and random per-monitor tag. In image mode the driver uses AXPress. A posted event pair does not guarantee the app accepted the click.

### Reusing goal preferences

For an on-device test, set `TCU_LIVE_PROVIDER=apple`, `TCU_LIVE_NATIVE=1` and `TCU_LIVE_PLAN=1` alongside the app allowlist. Leave the StartLux URL unset for Apple alone. This uses the native Foundation Models framework when the system model is available on macOS 26 or later. By default Apple requires no key, accepts text only and keeps selection on device.

The planner receives the goal and the subset of allowed labels mentioned as whole words or phrases in that goal. It runs only if at least two labels match. Remote planning can overlap the first unambiguous step. The native Apple route waits for a multiple-choice screen because it shares the driver's serial connection. Apple must return exact labels, while HTTP planners return unique bounded indexes. A plan contains preferences only and expires at the end of the run.

The host uses a preference only when exactly one eligible label on the current screen appears in the goal and the planner selected it. Every press still requires a fresh native check. Overlapping labels such as “Red” and “Red line”, omitted choices and unusable plans go through ordinary selection. A model can still misunderstand a condition or negation. Use only reversible test actions. The `planned` route records preference reuse and `apple` records a direct on-device decision.

## Stop and verification

A run allows 1–30 steps, 1–16 choices each, and up to 25 seconds. A revision expires after three seconds. During HTTP selection the host checks for changes about every 100 ms and cancels stale requests. Native Apple inference serializes driver calls, so a change check can queue behind inference. Every route revalidates before input. Changed pictures or controls can cause another decision and another provider charge. A second step waits for a changed fingerprint. A change alone does not prove the previous step achieved its goal.

Use Other Mouse Stop or Pause, take over in the viewer, or click inside the target app to interrupt. The driver checks authority again just before pressing. An action already sent may still complete. Check the app after `dispatched`, `interrupted`, `needs_review` or `uncertain`. Never automatically resend an uncertain action. Only an explicit driver rejection before dispatch permits automatic reconsideration.

The pilot uses macOS accessibility controls and an optional single-window ScreenCaptureKit stream. It has no voice channel, continuous model video stream, free-form OS planner, typing or dragging. Browser tasks stay on the browser service. Some custom controls lack usable accessibility labels. The driver rejects recognized secure fields and excludes web content. Neither check guarantees that a window contains no sensitive information.

## Selecting a model

The controller owns observation, allowed actions, revision checks and recovery. A text model only needs to choose a zero-based index from the supplied options. Planning is optional. Screenshot tasks require a selector that accepts JPEGs. Each adapter validates replies before dispatch.

For a local chat completions server, set `TCU_LIVE_PROVIDER=chat`, `TCU_LIVE_CHAT_URL=http://127.0.0.1:8080/v1/chat/completions` and `TCU_LIVE_MODEL` to the served model name. Adjust the port as needed. Leave `TCU_LIVE_API_KEY` unset for a keyless server. The `remote` action route identifies the chat or Anthropic adapter even when chat runs on loopback.

## Optional fallback and recovery

When you configure a fallback, Apple returning no usable choice can send the goal and candidate labels to the remote provider. This includes model unavailability or refusal. A driver error interrupts the run. With both image flags enabled, visual selection bypasses Apple and may send the target window directly to the remote provider.

For reversible tests, set `undoLabel: "Undo selection"` in the goal and include that exact label in `allowedLabels`. This works with `run_live_goal` and the JS goal API. Only use it if the app shows that control alone among eligible actions after rejecting a choice.

The controller can undo once per goal after an acknowledged multi-option press. It needs a selector and budget for both presses. It prefers a configured chat or Anthropic selector, otherwise it asks the on-device selector again. Local confidence checks still apply. The original controls must return, and at least two alternatives must remain after excluding the rejected choice. Otherwise it stops for review. It never retries a press with an unknown outcome.

## Verify a goal and change direction

For an action with a predictable outcome, declare a unique button that should appear afterward. For instance, a reversible preview might accept the following goal.

```js
await fixture.runLive({
  goal: "Show the preview",
  allowedLabels: ["Start", "Preview"],
  effects: [{ after: "Start", appears: "Preview" }, { after: "Preview", appears: "Edit" }],
  until: "Edit",
  maxActions: 2
})
```

An effect marker must be absent before the press and appear exactly once on a fresh observation with a different fingerprint. If an acknowledgment is lost, the controller checks for the declared marker or, without one, the terminal button. A verified result records `effect` and, when applicable, `recoveredAck`. If verification fails, inspect the app before continuing. A marker is evidence of the UI transition only. It cannot verify arbitrary external side effects.

During a pending JS goal, the same execution can call `fixture.steerLive("New instruction", 0)`. In plain MCP, send `steer_live` concurrently with the app, the active goal's MCP `requestId` as text, the new `goal` and `expectedRevision`. The revision starts at zero. An accepted change invalidates the previous selection and plan. It preserves the app, allowed labels, deadline, effects and completion condition. Rejected changes leave the original instruction active. Steering is unavailable during dispatch or verification, for fixed steps, or when using a persistent task ID.

For explicit resume after interruptions, see [task checkpoints and local notes](live-memory.md). The task store is optional and local. No worker executes queued tasks automatically.

## Window and timing options

| Host setting | Effect when set to `1` |
|---|---|
| `TCU_LIVE_INK` | Expose [temporary annotations](window-annotations.md) on allowlisted windows. |
| `TCU_LIVE_DISPLAYS` | Return `displays` for the last explicit observation. Each entry has a display ID, backing scale and a normalized window-relative rectangle with top-left origin. No other window or desktop pixels are captured. |
| `TCU_LIVE_METRICS` | Include local per-run timing and counters in the response. The native benchmark enables this option. |

The `metrics` object contains wall time from the live call through cleanup, per-phase calls, failures and elapsed milliseconds, stale press rejections and screen invalidations. Concurrent calls can overlap. `firstObservationMs`, `firstAckMs` and `firstVerifiedMs` appear only when each event occurs. Acknowledgment is distinct from effect verification. `verifiedEffects` counts successful marker checks and `recoveredAcks` counts those that resolved a lost reply. The combined native advance path has no separate observation timing or display report. Metrics contain no labels, goals or images. The enclosing action list still includes chosen labels.

### Preview a window across displays

Enable both `TCU_LIVE_DISPLAYS=1` and `TCU_LIVE_IMAGES=1` on the host and allowlist the test app. After observing the app, call `await app.previewDisplays()` or the MCP tool `preview_displays` with the app name. Each request explicitly shares JPEG crops with the calling agent. The preview does not invoke a selector. Standalone geometry reporting never enables image sharing.

The native service captures the authorized window once and derives one thumbnail per intersecting display, up to eight, each at most 384 pixels on its long edge. Results are ordered by display ID. The rectangle describes the display intersection in normalized window coordinates. A preview may include obscured contents of that window. It omits other apps and desktop backgrounds. A changed observation or unsupported driver fails without substituting a full screenshot. Use a fresh full-window screenshot for pointer and annotation coordinates.
