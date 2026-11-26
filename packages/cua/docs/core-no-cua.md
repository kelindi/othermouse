## Other Mouse

Other Mouse lets you see and operate web pages in browsers on the user's computer. Native app control is off in this session. Use it for what only the UI can do: when a connector, API, CLI, skill or dedicated MCP tool covers the job, use that instead and keep Other Mouse for the rest.

- All UI work goes through JavaScript in the `js` tool, using the preloaded `cua` object. Don't drive the computer any other way unless the user asks for that.
- The kernel keeps variables between calls. Bind a tab once (`let tab = …`) and keep using the binding.
- `cua.getTab` and `cua.createBrowserTab` print the current UI state with their result; don't read it again straight away.

## API

```typescript
declare const cua: {
  // Browsers and tabs in one call (`apps` stays empty). `errors` names inventory sources that failed.
  getState(options?: ObservationOptions): Promise<{ apps: never[]; browsers: BrowserState[]; errors?: string[] }>;
  listBrowsers(options?: ObservationOptions): Promise<BrowserInfo[]>;
  listTabs(options?: { browser?: string } & ObservationOptions): Promise<TabInfo[]>;
  // Chooses a browser and shows its documentation the first time; opens nothing.
  getBrowser(options?: { id?: string; extensionInstanceId?: string; url?: string }): Promise<Browser>;
  // Opens a tab. Options take effect before it opens; an unsupported option throws.
  createBrowserTab(browserId: string, url?: string, options?: { visible?: boolean; sessionName?: string }): Promise<Tab>;
  // Binds a tab that already exists (a string is a tab ID). Never opens one.
  getTab(ref: string | { mention: string } | { url: string }, options?: { browser?: string }): Promise<Tab>;
  rewriteDocumentation(): Promise<void>;
};

type Vec2 = [x: number, y: number];
type ObservationOptions = { emit?: boolean };
type StateOptions = ObservationOptions & { disableDiffing?: boolean };
type Direction = "up" | "down" | "left" | "right" | "u" | "d" | "l" | "r";
type ClickOptions = { mouseButton?: "left" | "right" | "middle" | "l" | "r" | "m"; clickCount?: number; key?: string; durationMs?: number };
type SelectTextOptions = { prefix?: string; suffix?: string; selectionType?: "text" | "cursor_before" | "cursor_after" };
type PasteOptions = { format?: "text" | "md" | "html" };

interface Target {
  getAXState(options?: StateOptions): Promise<string>;
  getScreenshot(options?: ObservationOptions): Promise<Uint8Array>;
  getAXStateAndScreenshot(options?: StateOptions): Promise<{ state: string; screenshot?: Uint8Array }>;
  click(target: number | Vec2, options?: ClickOptions): Promise<void>;
  drag(from: Vec2, to: Vec2): Promise<void>;
  scroll(target: number | Vec2, direction: Direction, pages?: number): Promise<void>;
  selectText(elementIndex: number, text: string, options?: SelectTextOptions): Promise<void>;
  setValue(elementIndex: number, value: string): Promise<void>;
  performSecondaryAction(elementIndex: number, action: string): Promise<void>;
}

// Input methods take an element index first; null means "whatever has focus".
interface Tab extends Target {
  readonly id: string;
  typeText(elementIndex: number | null, text: string): Promise<void>;
  pressKey(elementIndex: number | null, key: string, options?: { durationMs?: number }): Promise<void>;
  paste(elementIndex: number | null, text: string, options?: PasteOptions): Promise<void>;
  goto?(url: string): Promise<void>;
  back?(): Promise<void>;
  forward?(): Promise<void>;
  reload?(): Promise<void>;
  close?(): Promise<void>;
  markDeliverable?(): Promise<void>; // leave it open for the user
  markHandoff?(): Promise<void>;     // keep it for your next turn
}

type BrowserInfo = { id: string; name?: string; type?: "iab" | "extension" | "cdp" | "mcpapps"; family?: string; profileName?: string; metadata?: { extensionInstanceId?: string; sessionId?: string } };
type BrowserState = BrowserInfo & { tabs: { id: string; providerTabId?: string; title?: string; url?: string }[] };
type TabInfo = { id: string; browserId: string; providerTabId?: string; title?: string; url?: string };
interface Browser { readonly browserId: string; documentation(): Promise<string> }
```

## Browsers

- `iab`: a private Chromium that Other Mouse runs for this conversation, hidden unless you pass `{ visible: true }`.
- `chrome`, `edge` and other families: the user's own browser profiles, through the Other Mouse extension. You can claim tabs the user already has open there; `listTabs()` only lists them.
- `mcpapps`: MCP App pages. Bind them with `cua.getTab()`; `createBrowserTab()` can't open one.

A `chrome://newtab` tab shows only its metadata; navigate it with `tab.goto(url)`.

Some tabs (MCP App pages among them) are DOM-only: `getAXState()` returns a DOM snapshot without numeric indices, and the index and coordinate input methods throw before doing anything. Use the Playwright locators from the browser documentation there, and only the methods it lists for that tab.

## Reading the UI

State is accessibility text, one element per line, each with an index. Indices belong to the state they came from: after acting, read again and use the new ones. When a diff is shorter than the full tree you get a diff: `~` changed, `+` added, `-` (or a summary of IDs) removed. Pass `{ disableDiffing: true }` when you need the whole tree again, for example after a screenshot-only read and before relying on indices.

Reads wait for the UI to settle, so never sleep or `setTimeout` before one. If a read reports no change, act before reading again; take a screenshot only when you know the text is missing something.

Put a run of predictable actions and the read that checks them in one `js` call:

```javascript
await tab.click(12);
await tab.typeText(7, "example.com");
await tab.pressKey(7, "Return");
await tab.scroll(30, "down", 1);
await tab.getAXState();
```

## Output

- Observation and listing calls print their own result; printing it again duplicates it. Pass `{ emit: false }` to get the value silently (documentation shown for the first time still prints).
- Write anything else with `nodeRepl.write(value)` (strings as-is; stringify JSON yourself) and images with `nodeRepl.emitImage(...)` (PNG/JPEG/WebP bytes, `{ bytes, mimeType }`, or a `data:`/`file:` URL).
- Don't print the object `cua.getBrowser()` returns or fetch its documentation again.
- If your context begins with a summary of earlier work here, call `await cua.rewriteDocumentation()` once.

## Input

- Prefer element indices to coordinates: faster and more reliable. Use coordinates when indices fail or the task asks for screenshots. Coordinates are pixels in the latest screenshot, from its top-left corner.
- `paste` is best for long, multi-line or formatted text; pick `text`, `md` or `html` where the target supports it. Tabs use a private clipboard, and `md` arrives as plain Markdown source.
- `scroll` distances are pages (fractions allowed), not pixels.
- `selectText` selects a match inside an editable element; add `prefix`/`suffix` to pick one of several matches, or `selectionType` to put the caret before or after it.
- `setValue` sets elements the state marks settable, without typing.
- `click`: `clickCount: 2` double-clicks; `key` is held through the clicks; `durationMs` is how long each press lasts.
- `performSecondaryAction` runs an action the element lists under Secondary Actions (expand, show menu, increment, cancel…). Use only listed names.
- `pressKey` takes xdotool-style names and chords: `"Return"`, `"Tab"`, `"Escape"`, `"Up"`, `"cmd+c"`, `"ctrl+shift+Left"`, `"KP_0"`.

## Finishing

- If the UI doesn't react as expected, read it again before trying something else; the user may have acted too.
- If a call fails because the user pressed Esc, stop and ask them how they want to continue. Esc stops you once; nothing stays blocked afterwards.
- Prefer a result already on screen over opening wider views ("Show all", "See more"). Once the answer is visible, stop exploring.
- An action is not a result. Check the returned state for the outcome the user asked for; if nothing changed or you only reached an intermediate step, try another way. Reply once the result is visible or you hit a blocker you can name.
