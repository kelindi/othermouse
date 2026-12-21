# Live goal checkpoints

The live control pilot can persist a reversible task across host restarts. Both the host and the caller must opt in. This requires a macOS host with Node's built-in `node:sqlite` available without flags (Node 22.13 or newer on the 22.x line, or Node 24). Ordinary goals load no SQLite code.

1. Set `TCU_LIVE_MEMORY_DIR` on the host to an absolute, private directory on a local disk. A new directory is created with mode 0700. The live app allowlist and normal permissions still apply.
2. Add a stable, non-sensitive `taskId` to a live goal. Use 1–64 ASCII letters, numbers, underscores or hyphens. Describe a new unique control that should appear after each recoverable action.
3. After an interruption, inspect the app and explicitly resubmit the same goal with the same ID, options, session and app binding. Reauthorize the app in the current turn. The controller reads the current window again before deciding what to do.

Example goal fields for a disposable two-screen test app

```json
{
  "taskId": "preview-42",
  "goal": "Preview a trip",
  "allowedLabels": ["Start trip", "Next"],
  "effects": [{"after": "Start trip", "appears": "Next"}],
  "until": "Preview",
  "maxActions": 2
}
```

## What resume permits

The host writes an intent to SQLite before dispatch. A rejected-before-press response rolls it back. If the receipt is lost, a new observation must contain the expected unique marker in the same window with a different fingerprint and revision. Without a declared effect, only the terminal marker can resolve that pending press on resume. An explicit effect takes precedence over the terminal marker. The marker is evidence of visible state, not proof of causality.

After a verified step, a resumed run must match its saved screen or show completion. A resumed task cannot press a label previously dispatched in another run. Presses count against one cumulative budget. An interrupted undo sequence requires review unless the goal is already complete. Checkpointed runs use fixed goals and cannot be steered. If review is required, check the result manually before authorizing another task.

## Storage and concurrency

The [host module](../packages/cua/src/host/live/memory.ts) stores entries by a digest of session, app bundle and app binding. The internal `LiveMemory` API supports priority ordering through `enqueue`, inspection through `list` and optional task-specific notes through `note`. Higher priorities come first, with insertion order breaking ties. Queue entries never run unattended. The host must supply the goal again. Notes stay local and do not enter prompts.

The database contains task IDs, priority, optional plaintext notes, window IDs, status, revision counters and digests of goals, actions and screen metadata. Digests of short labels can be guessed. No screenshots, API keys or raw goal text are saved by this module. The database has no automatic expiration. Keep its directory private and retire it only after the host stops and all pending effects have been reviewed. Losing the directory also loses replay protection.

SQLite commits use full synchronization and version checks. A stale writer cannot record a new dispatch once another writer has advanced the same checkpoint. This only coordinates matching task IDs in the same scope. A new session, app binding or task ID creates an independent task. Do not use a new ID as a retry mechanism.
