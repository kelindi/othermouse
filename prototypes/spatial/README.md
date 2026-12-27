# Spatial collaboration — experimental Other Mouse menu feature

The prototype explores three related interactions: point to a region of an actual
window and describe a task; review a bounded handoff; let the user take priority
when returning to the target app. It does not replace the installed driver.

## Try the integrated menu

The same Point & delegate panel is implemented in the native policy target and
is reachable from the normal Other Mouse status menu when the experimental
`TCU_SPATIAL_UI=1` flag is set. It is not enabled by default. For safe review while
an installed driver is running, build the uniquely identified preview bundle:

```sh
./prototypes/spatial/build-integrated-preview.sh /tmp/othermouse-integrated-preview
```

Open **Other Mouse Preview.app**, then use its menu bar item → **Point & delegate…**.
The preview starts only the integrated panel/menu, exits the normal service
startup path before registering the router or opening its socket, and does not
configure permissions, agents or updates. The installed service remains intact.
Open Spatial QA.app from the output folder only for a synthetic test chart.

Press **Control + Option + Command + P** or choose the added native menu row.
Eligible windows glow at their true WindowServer bounds. Hover brightens the
candidate and labels its position in the overlapping window stack. Tab/Shift-Tab
cycle front-to-back candidates, Enter or click chooses; fully covered targets
are labeled and cannot accept a drag until brought forward. Click an unobscured portion, then a
noninteractive focus veil dims other windows without moving or resizing them.
Drag a region and write the request in the compact native composer beside it.
Esc or hotkey cancels selection; close dismisses the composer and veil.

Geometry uses window-server metadata, not screenshots, keyboard monitoring,
or network calls. Occluded regions and moved/replaced windows fail closed.
The composer shows direct agent buttons based on the shared Harness catalog.
Claude Code and Codex use their detected first-party interactive CLI with the
approved prompt as a literal argument in a new Terminal task, in a clearly
isolated per-task workspace. Normal permission modes are retained; no
credentials, auto-paste, arbitrary existing chat targeting or bypass flags.
Terminal/CLI may require its own trust or login confirmation. The launcher is
private, deleted before exec, and the prompt is visible to the same local user
in the CLI's ordinary argument/session history. LaunchServices acceptance
does not prove model receipt. Other installed GUI agents can copy and open the
actual app; unsupported agents are copy-only. No screen pixels are captured.

With `TCU_SPATIAL_HANDOFF=1` on a compatible driver and MCP host, an actual
retrieval-ready session can be selected and a request queued explicitly.
The in-memory queue is bound to PID + conversation, expires after two minutes,
revalidates the target at retrieval, permits a single claim and supports
revoke. The opt-in `take_spatial_task` tool does not itself wake a model.
A temporarily covered, previously validated rectangle may be handed off as text
when window identity and geometry still match, but retrieval/action safeguards
and re-observation apply. Moved/replaced targets remain stale.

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
./prototypes/spatial/build.sh /tmp/othermouse-integrated-preview
./prototypes/spatial/test-policy.sh
./prototypes/spatial/test-interaction.sh
./prototypes/spatial/test-launch.sh
./prototypes/spatial/test-review.sh
./prototypes/spatial/test-dot.sh
# On a supported full Swift toolchain:
cd native/macos
swift run SpatialPolicySmoke
```

- Portable geometry/state tests cover invalid and covered regions, stale windows, ownership, multiple visible regions and composer placement.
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
  engine). The default macOS 27.3 SDK lacks SwiftUI State macros in upstream settings, reproduced with a minimal View. Using the already-installed macOS 26.5 SDK (set SPATIAL_PREVIEW_SDK to its path) compiled the full TCUService and full SpatialPolicySmoke product; all 18 policy assertions passed against the full policy module. The direct-compiler smoke runner remains useful on CLT environments without the macro plugin or Swift Testing.
  Existing cached Sparkle 2.10.0 was used for partial SwiftPM verification; the
  upstream dependency lock remains unchanged.
- The earlier companion was physically exercised against a separate native
  synthetic chart: visible window selection, real 274×130-point drag, intent
  review, approval and clear. An occluded target was refused. The integrated menu feature and revised native panel built and opened in the preview bundle. In presentation, the new panel correctly refused the covered synthetic QA window (including a Dock overlap). A full revised drag/approval/handback physical retest and map review remain outstanding.
  No real clipboard content was overwritten or external app mutated.

The latest native preview compiled with full bounds, hover, focus veil and compact composer. The earlier neon outline mode was physically confirmed; latest physical walkthrough is outstanding. Inbox tests passed recipient isolation, single claim, stale rejection, expiry, revocation and capacity. No live agent was contacted.

Open work: test actual connected-agent retrieval, consent/action dispatch and current native pointer flow, and independently verify per-window ownership. The menu entry is integrated and opt-in, but the installed app is unchanged; no live driver activation, automatic dispatch, or exhaustive protection claim.

Upstream licensing remains GPLv3; this prototype is source, not an app
distribution or trademark claim.

The native drag/stack smoke runner dispatches events only to isolated in-process
AppKit views and checks valid drag, blocked start, crossing obstruction, Tab,
Shift-Tab and Return. This is not a physical pointer or live-agent test.

Direct launch is verified against a local stub (exact arguments, escaped text,
no shell injection, self-deleting launcher). Installed Claude Code and Codex
CLI help confirms initial prompt support; physical model invocation is not
covered by the automated test.

## Desktop comments and local handoff history

Draw a valid region, type a comment, and press Add comment. Each annotation
gets a stable numbered, noninteractive pin attached to the original window
geometry. Repeat across windows. Open Comments from the native status menu to
edit or remove individual comments, tag another region, or launch a new
Claude Code or Codex task for the ready notes together. Changed windows are
excluded from submission and must be reselected. If the ready count changes
at launch, review again rather than silently dropping comments. Choosing an
unambiguously identified covered window can bring it forward; the app does
not request Accessibility permission or raise ambiguous windows.

Comments and all handoff records (exact prompt, destination, date and
honest status) are kept locally in a user-only Application Support directory;
the isolated preview uses its own review file. No pixels, cloud sync or
automatic inference is added. Prior-boot anchors are retained for recall but
must be reselected. Log entries distinguish copied, queued, retrieved, opened,
failed or expired; an opened terminal task is not verified execution. The
review panel stays available while the agent runs. The destination grid shows
only CLI-backed or retrieval-ready destinations; manual copy remains separate.

Synthetic review tests verify stable numbering, edit/remove, multi-window
prompt construction, stale-window exclusion, copied/assigned status and JSON
round-trip restoration. Real model completion and app-level physical testing
of the new comment workflow remain outstanding.

## Optional private Dot handoff

The native send grid and review board can expose Dot only when an owner-only
local route configuration contains a valid exact E.164 recipient and the
service registers the existing AppleScriptMessagesTransport. The configuration
is private local data, not a bundled contact or a repository credential.
A user click sends the approved text to that one configured iMessage handle;
no arbitrary recipient parsing, screenshots, URL embedding, clipboard paste,
or automatic retries. macOS may ask the user to grant Messages Automation
permission for the candidate app; it is never granted programmatically.
The log offers the documented ChatGPT Dot web entry as a separate view action, not a send mechanism. A successful transport call means submitted to Messages; the receiving Dot
must independently confirm receipt. An uncertain send stays in the log and
requires verifying the conversation before retrying. Messages over 8,000
characters are not sent or truncated. A separate recorder test verifies
literal payload, exact destination, file permissions and duplicate throttle.
No live send was performed by the test.

## Focus toolbar

Select a window to enter Interact mode. The dimming panel ignores mouse
events; clicks and scrolling reach the actual desktop normally. The compact
bottom toolbar offers Interact, Draw box, Point comment, comment review,
Send, and Exit. Draw/point explicitly install the temporary input overlay;
Esc returns to interaction. Add comment closes the small composer and returns
to interaction without leaving the selected window. The Send popover offers
only available agents and Copy as fallback. No screenshot capture is implied.
In-process AppKit tests exercise both rectangle dragging and point selection;
physical pointer and scroll behavior remains subject to desktop review.

## Main Dot in ChatGPT, no Messages

The preferred Dot button queues an explicitly approved request into a
private, owner-only local inbox and opens the installed ChatGPT app via
LaunchServices, without clipboard, Messages, or private app UI injection.
The payload is HMAC-signed with a local key outside the repository. The
connected Dot may use the single-purpose helper `dot-inbox.py claim` to
verify and atomically receive one request; the helper never evaluates the
prompt. A separate monitor is required for actual pickup. The local preview
uses a five-minute condition watch, the fastest supported cadence for this
account. The result is delivered to the main private ChatGPT conversation.
The app cannot claim to navigate the native main Dot view automatically.

The monitor can write a signed, exact-ID result using `dot-inbox.py result`;
the app displays received, resolved, blocked or needs review and the actual
outcome. CLI launches remain unverified until the user marks them resolved.
History is unbounded and retains each status transition. No automatic
deletion of old receipts. Successful handoff closes the focus toolbar and
veil; a failed handoff preserves the comments. Recent comments remains
available from the real status menu. Synthetic inbox tests use a random local
test key and no agent or network requests.

## Sticky element anchors and window status map

Point comments attempt a unique fingerprint of an accessibility element in
the expressly selected window, only when Accessibility permission is already
granted and the bounded read completes unambiguously. The label is either
Element linked or Region comment; no raw AX text or screenshots are stored.
An anchored comment can follow a uniquely matched element after window
movement or scrolling. Duplicate, absent, offscreen, incomplete, protected
app or inaccessible matches fail closed; geometry-only comments retain the
original window bounds requirement. At handoff the current unique match is
rechecked, and the receiving agent must observe the target again before
acting. This is not DOM-level mapping or universal element recognition.

Clickable small per-window badges summarize comments and real receipt state
(queued, received, sent-unverified, needs review, resolved). They only show
where the badge area is unobscured, open the relevant comments first, and
can be hidden/shown from the real status menu. The map does not infer an
unconnected agent's activity or cancel its work. Synthetic tests cover unique
matching across movement, duplicate/missing refusal and receipt-derived
status transitions. Physical sticky-scroll testing requires Accessibility
permission for the local candidate and remains outstanding.

## Scoped comments and native UX audit

The menu and Control–Option–Command–C open the Comments review. The
selector and previous/next controls navigate only tagged windows or confirmed
Messages conversations; All tagged windows is an explicit separate scope.
Sending uses the visible scope and refuses a changed ready count. Two
conversations in the same Messages window are distinct; if a title is not
available, a Messages comment requires a user-confirmed conversation label.
Window titles are not DOM or browser-tab identifiers. Re-observe the exact
target and verify recipient identity before acting; never reuse stale
coordinates or infer a new recipient. Closed sources remain in history.

Review and History separate draft, queued, received, needs-review and
resolved states. Agent buttons remain direct and only show available
destinations; the Dot queue discloses its polling delay. Verified retry
results can update a needs-review receipt without duplicating log events.
The preview initializes receipt polling at launch.

Settings and Add to Agents in the isolated menu open the original native
Settings view. Cursor appearance, pause preview and reset are local in-memory
experiments; agent setup, system permissions, update and uninstall are
unavailable in the preview. The installed config is not written.

The native binary supports the explicit `--spatial-visual-audit <directory>`
mode to render Comments, filtered window, History, empty, composer, toolbar,
Cursor settings and Agents settings in light and dark using synthetic data.
It does not open a driver socket, submit tasks, or load real review history.
The isolation fixture checks that cursor changes and reset do not alter a
throwaway config. For a normal preview, `--open-preview-settings` opens its
Settings window. Native light/dark visual review, scoped model regressions,
AppKit interaction callbacks and Settings navigation were exercised; global
hotkey physical retest, sticky scroll, automatic Dot pickup and real CLI
agent completion remain experimental. No production changes are implied.
