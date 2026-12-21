# Temporary window annotations

In the plain macOS MCP host set `TCU_LIVE_INK=1` and list eligible bundle IDs in `TCU_LIVE_APPS`. Build both the host and the native service. Call `get_app_state` on an unobscured window, then use `annotate_window` within 60 seconds. Coordinates are pixels of that screenshot measured from the upper left. Obtain a new screenshot after an action or layout change.

```json
{
  "app": "org.othermouse.bench.reaction",
  "durationMs": 5000,
  "marks": [
    { "kind": "underline", "x": 30, "y": 10, "x2": 180, "y2": 52 },
    { "kind": "arrow", "x": 250, "y": 92, "x2": 180, "y2": 52, "color": "orange" },
    { "kind": "label", "x": 250, "y": 90, "x2": 400, "y2": 140, "text": "Start here" }
  ]
}
```

Each call replaces all marks for that app. Pass `"marks": []` to clear. Up to 24 marks can remain for 250 to 15,000 ms, default 5,000. Shapes include `box`, `ellipse`, `underline`, `label` and `arrow`. Only arrows accept reversed endpoints. Other marks use opposite corners of a rectangle. Underlines follow its bottom edge. Labels require single-line text up to 120 UTF-8 bytes. Colors are blue (default), red, orange and green.

The click-through overlay leaves the document unchanged. The service checks the target PID, window identity, bounds, occlusion by normal windows and live session validity. It removes marks when these checks fail. Content changes within unchanged window bounds may leave marks out of date. Clear them explicitly when the user navigates.

The JS kernel exposes the same operation as `await app.annotate(marks, { durationMs: 5000 })` on an enabled app handle. Use `await app.annotate([])` to clear.

## Verify rendering offline

Run `swift test --package-path native/macos --filter WindowInk` to check placement, input validation and rendered pixels. The rendering test draws all five mark types into a synthetic transparent bitmap at 2× scale. It uses the production drawing routine without creating a panel, capturing a screen or starting the driver. Set `TCU_INK_PREVIEW` to a writable PNG path to save the result. Window stacking, occlusion and dismissal still require a guest GUI test.

![Offscreen rendering of the five annotation types](window-annotations.png)
