// API manifest: the class/member surface of the kernel browser client, with per-backend support.
import type { BackendInfo, BackendType } from "./backends/types.js";

export interface MemberSpec {
  id: string;            // "Class.member"
  cls: string;
  name: string;
  sig: string;           // TypeScript signature as shown in docs
  doc: string;
  unsupportedByDefaultIn: BackendType[];
  documented: boolean;
}

const N: BackendType[] = ["mcpapps"];
const ALL_BUT_EXT: BackendType[] = ["iab", "cdp", "mcpapps"];

// [Class, member, signature, doc, unsupportedByDefaultIn?, documented?]
type Row = [string, string, string, string, BackendType[]?, boolean?];
const ROWS: Row[] = [
  ["Agent", "browsers", "browsers: Browsers;", "Find and select browsers.", []],
  ["Agent", "documentation", "documentation: Documentation;", "Read packaged browser-use guides by name.", N],
  ["Browsers", "get", "get(id: string): Promise<Browser>;", "Select a browser by id or backend type.", []],
  ["Browsers", "getDefault", "getDefault(): Promise<Browser>;", "Pick the default available browser.", N, false],
  ["Browsers", "getForUrl", "getForUrl(url: string): Promise<Browser>;", "Pick the browser best suited to a URL.", N, false],
  ["Browsers", "list", 'list(): Promise<Array<{ family?: string; id: string; metadata?: { extensionInstanceId?: string; sessionId?: string }; name: string; profileName?: string; type: "iab" | "extension" | "cdp" | "mcpapps" }>>;', "List the browsers that are connected now.", []],
  ["Browser", "browserId", "browserId: string;", "Id of this browser.", N],
  ["Browser", "capabilities", "capabilities: BrowserCapabilityCollection;", "Optional browser capabilities; list ids with `list()`, then read `documentation()` of one before use.", N],
  ["Browser", "tabs", "tabs: Tabs;", "Tabs of this browser.", []],
  ["Browser", "user", "user: BrowserUser;", "The user's own tabs in this browser.", ["iab", "cdp", "mcpapps"]],
  ["Browser", "documentation", "documentation(): Promise<string>;", "Browser guide plus the API reference for this browser.", []],
  ["Browser", "history", "history(options: BrowserHistoryOptions): Promise<Array<BrowserHistoryEntry>>;", "Recent history, newest first.", ALL_BUT_EXT],
  ["Browser", "nameSession", "nameSession(name: string): Promise<void>;", "Give the agent's tab session a visible name.", N],
  ["BrowserUser", "claimTab", "claimTab(tab: string | BrowserUserTabInfo): Promise<Tab>;", "Take control of a user tab from `openTabs()`.", N],
  ["BrowserUser", "getTabContext", "getTabContext(tab?: string | BrowserUserTabInfo): Promise<BrowserUserTabContext>;", "Read a user tab without claiming it.", ["extension", "iab", "cdp", "mcpapps"], false],
  ["BrowserUser", "openTabs", "openTabs(): Promise<Array<BrowserUserTabInfo>>;", "The user's open tabs, most recently used first.", N],
  ["Tabs", "content", "content(options: TabsContentOptions): Promise<Array<TabsContentResult>>;", "Load URLs in throwaway tabs and extract their content.", ["iab", "extension", "cdp", "mcpapps"]],
  ["Tabs", "get", "get(id: string): Promise<Tab>;", "A tab by id.", []],
  ["Tabs", "list", "list(): Promise<Array<TabInfo>>;", "Tabs the agent controls in this browser.", []],
  ["Tabs", "new", "new(): Promise<Tab>;", "Open a new agent tab.", N],
  ["Tabs", "selected", "selected(): Promise<undefined | Tab>;", "The selected tab, if any.", N],
  ["Tab", "ax", "ax: AXAPI;", "Accessibility state and element actions.", ["iab", "extension", "cdp", "mcpapps"]],
  ["Tab", "capabilities", "capabilities: TabCapabilityCollection;", "Optional tab capabilities; list ids with `list()`, then read `documentation()` of one before use.", []],
  ["Tab", "clipboard", "clipboard: TabClipboardAPI;", "The session's virtual clipboard.", N],
  ["Tab", "content", "content: ContentAPI;", "Export tab content to files.", N],
  ["Tab", "cua", "cua: CUAAPI;", "Pixel-coordinate input.", N],
  ["Tab", "dev", "dev: TabDevAPI;", "Developer tools such as console logs.", N],
  ["Tab", "dom_cua", "dom_cua: DomCUAAPI;", "Input addressed by DOM node ids.", N],
  ["Tab", "id", "id: string;", "Tab id.", []],
  ["Tab", "playwright", "playwright: PlaywrightAPI;", "Playwright-style locators and page helpers.", []],
  ["Tab", "back", "back(): Promise<void>;", "Go back in history.", N],
  ["Tab", "close", "close(): Promise<void>;", "Close the tab.", N],
  ["Tab", "forward", "forward(): Promise<void>;", "Go forward in history.", N],
  ["Tab", "getJsDialog", "getJsDialog(): Promise<undefined | Dialog>;", "The open JavaScript dialog, if any.", N],
  ["Tab", "goto", "goto(url: string): Promise<void>;", "Navigate to a URL.", N],
  ["Tab", "markDeliverable", "markDeliverable(): Promise<void>;", "Keep this tab open for the user after the turn.", ["cdp", "mcpapps"]],
  ["Tab", "markHandoff", "markHandoff(): Promise<void>;", "Keep this tab for the agent's next turn.", ["cdp", "mcpapps"]],
  ["Tab", "reload", "reload(): Promise<void>;", "Reload the page.", N],
  ["Tab", "requestManualHandoff", "requestManualHandoff(): Promise<void>;", "", ["extension", "iab", "cdp", "mcpapps"], false],
  ["Tab", "requestUserTakeover", 'requestUserTakeover(reason?: "authentication" | "captcha" | "user_requested" | "other"): Promise<void>;', "Ask the user to take over this tab.", ["extension", "iab", "cdp", "mcpapps"]],
  ["Tab", "screenshot", "screenshot(options: ScreenshotOptions): Promise<Uint8Array>;", "JPEG screenshot of the tab.", []],
  ["Tab", "title", "title(): Promise<undefined | string>;", "Current title.", []],
  ["Tab", "url", "url(): Promise<undefined | string>;", "Current URL.", []],
  ["AXAPI", "click", "click(target: number | AXPoint, options?: AXClickOptions): Promise<void>;", "Click an element index or a viewport point.", N],
  ["AXAPI", "drag", "drag(from: AXPoint, to: AXPoint): Promise<void>;", "Drag between two viewport points.", N],
  ["AXAPI", "get", 'get(mode?: "state", options?: AXStateOptions): Promise<string>;\n   get(mode: "screenshot"): Promise<Uint8Array>;\n   get(mode: "both", options?: AXStateOptions): Promise<{ screenshot?: Uint8Array; state: string }>;', "Return state and/or screenshot without showing it.", N],
  ["AXAPI", "paste", "paste(elementIndex: null | number, text: string, options?: AXPasteOptions): Promise<void>;", "Paste through the virtual clipboard; null uses the focused element.", N],
  ["AXAPI", "performSecondaryAction", "performSecondaryAction(elementIndex: number, action: string): Promise<void>;", "Run one of the element's listed Secondary Actions.", N],
  ["AXAPI", "pressKey", "pressKey(elementIndex: null | number, key: string, options?: AXPressKeyOptions): Promise<void>;", "Press a key chord, focusing the element first when given.", N],
  ["AXAPI", "scroll", "scroll(target: number | AXPoint, direction: AXDirection, pages?: number): Promise<void>;", "Scroll an element or a viewport point.", N],
  ["AXAPI", "selectText", "selectText(elementIndex: number, text: string, options?: AXSelectTextOptions): Promise<void>;", "Select text or place the caret inside an element.", N],
  ["AXAPI", "setValue", "setValue(elementIndex: number, value: string): Promise<void>;", "Set a form control's value directly.", N],
  ["AXAPI", "typeText", "typeText(elementIndex: null | number, text: string): Promise<void>;", "Type text, focusing the element first when given.", N],
  ["AXAPI", "write", 'write(mode?: "state", options?: AXStateOptions): Promise<void>;\n   write(mode: "screenshot"): Promise<void>;\n   write(mode: "both", options?: AXStateOptions): Promise<void>;', "Show state and/or screenshot to the model (preferred).", N],
  ["ContentAPI", "export", "export(): Promise<string>;", "Export page content to a file.", ["iab", "extension", "cdp", "mcpapps"]],
  ["ContentAPI", "exportGsuite", 'exportGsuite(type: "pdf" | "md" | "xlsx" | "csv" | "docx" | "pptx"): Promise<string>;', "Export a Google Docs/Sheets/Slides tab.", N],
  ["ContentAPI", "exportYouTubeTranscript", "exportYouTubeTranscript(): Promise<string>;", "Save a YouTube watch page's transcript as text.", N],
  ["CUAAPI", "click", "click(options: ClickOptions): Promise<void>;", "Click a viewport point.", N],
  ["CUAAPI", "double_click", "double_click(options: DoubleClickOptions): Promise<void>;", "Double-click a viewport point.", N],
  ["CUAAPI", "downloadMedia", "downloadMedia(options: CuaDownloadMediaOptions): Promise<void>;", "Download the media at a point.", ["iab", "mcpapps"], false],
  ["CUAAPI", "drag", "drag(options: DragOptions): Promise<void>;", "Drag along a path.", N],
  ["CUAAPI", "keypress", "keypress(options: KeypressOptions): Promise<void>;", "Press keys together.", N],
  ["CUAAPI", "move", "move(options: MoveOptions): Promise<void>;", "Move the pointer.", N],
  ["CUAAPI", "scroll", "scroll(options: ScrollOptions): Promise<void>;", "Scroll by a delta at a point.", N],
  ["CUAAPI", "type", "type(options: TypeOptions): Promise<void>;", "Type at the focus.", N],
  ["DomCUAAPI", "click", "click(options: DomClickOptions): Promise<void>;", "Click a node from `get_visible_dom()`.", N],
  ["DomCUAAPI", "double_click", "double_click(options: DomClickOptions): Promise<void>;", "Double-click a node.", N],
  ["DomCUAAPI", "downloadMedia", "downloadMedia(options: DomDownloadMediaOptions): Promise<void>;", "Download a node's media.", ["iab", "mcpapps"], false],
  ["DomCUAAPI", "get_visible_dom", "get_visible_dom(): Promise<unknown>;", "Visible DOM with ids for interactive nodes.", N],
  ["DomCUAAPI", "keypress", "keypress(options: DomKeypressOptions): Promise<void>;", "Press keys at the focus.", N],
  ["DomCUAAPI", "scroll", "scroll(options: DomScrollOptions): Promise<void>;", "Scroll the page or a node.", N],
  ["DomCUAAPI", "type", "type(options: DomTypeOptions): Promise<void>;", "Type at the focus.", N],
  ["PlaywrightAPI", "domSnapshot", "domSnapshot(): Promise<string>;", "ARIA snapshot of the page with [ref=eN] handles, iframes expanded.", []],
  ["PlaywrightAPI", "elementInfo", "elementInfo(options: ElementInfoOptions): Promise<Array<ElementInfo>>;", "Selector hints for elements at a point.", N, false],
  ["PlaywrightAPI", "elementScreenshot", "elementScreenshot(options: ElementScreenshotOptions): Promise<Uint8Array>;", "Screenshot marking elements at a point.", N, false],
  ["PlaywrightAPI", "evaluate", "evaluate<TResult, TArg>(pageFunction: PlaywrightEvaluateFunction<TArg, TResult>, arg?: TArg, options?: PlaywrightEvaluateOptions): Promise<TResult>;", "Run read-only JavaScript in the page.", []],
  ["PlaywrightAPI", "expectNavigation", "expectNavigation<T>(action: () => Promise<T>, options: { timeoutMs?: number; url?: string; waitUntil?: LoadState }): Promise<T>;", "Run an action and wait for the navigation it causes.", N],
  ["PlaywrightAPI", "frameLocator", "frameLocator(frameSelector: string): PlaywrightFrameLocator;", "Locators inside an iframe.", []],
  ["PlaywrightAPI", "getByLabel", "getByLabel(text: TextMatcher, options: { exact?: boolean }): PlaywrightLocator;", "Find by label.", []],
  ["PlaywrightAPI", "getByPlaceholder", "getByPlaceholder(text: TextMatcher, options: { exact?: boolean }): PlaywrightLocator;", "Find by placeholder.", []],
  ["PlaywrightAPI", "getByRole", "getByRole(role: string, options: { exact?: boolean; name?: TextMatcher }): PlaywrightLocator;", "Find by ARIA role.", []],
  ["PlaywrightAPI", "getByTestId", "getByTestId(testId: string): PlaywrightLocator;", "Find by test id.", []],
  ["PlaywrightAPI", "getByText", "getByText(text: TextMatcher, options: { exact?: boolean }): PlaywrightLocator;", "Find by text.", []],
  ["PlaywrightAPI", "locator", "locator(selector: string): PlaywrightLocator;", "Locator for a selector.", []],
  ["PlaywrightAPI", "waitForEvent", 'waitForEvent(event: "download", options?: WaitForEventOptions): Promise<PlaywrightDownload>;\n   waitForEvent(event: "filechooser", options?: WaitForEventOptions): Promise<PlaywrightFileChooser>;', "Start waiting before the action that triggers the event.", N],
  ["PlaywrightAPI", "waitForLoadState", "waitForLoadState(options: PageWaitForLoadStateOptions): Promise<void>;", "Wait for a load state.", N],
  ["PlaywrightAPI", "waitForTimeout", "waitForTimeout(timeoutMs: number): Promise<void>;", "Sleep.", N],
  ["PlaywrightAPI", "waitForURL", "waitForURL(url: string, options: PageWaitForURLOptions): Promise<void>;", "Wait until the URL matches.", N],
  ...["frameLocator", "getByLabel", "getByPlaceholder", "getByRole", "getByTestId", "getByText", "locator"].map((m): Row => {
    const sig = { frameLocator: "frameLocator(frameSelector: string): PlaywrightFrameLocator;", locator: "locator(selector: string): PlaywrightLocator;",
      getByRole: "getByRole(role: string, options: { exact?: boolean; name?: TextMatcher }): PlaywrightLocator;", getByTestId: "getByTestId(testId: string): PlaywrightLocator;" }[m]
      ?? `${m}(text: TextMatcher, options: { exact?: boolean }): PlaywrightLocator;`;
    return ["PlaywrightFrameLocator", m, sig, "Same as the page method, inside this frame.", []];
  }),
  ["PlaywrightLocator", "all", "all(): Promise<Array<PlaywrightLocator>>;", "One locator per match.", []],
  ["PlaywrightLocator", "allTextContents", "allTextContents(options: { timeoutMs?: number }): Promise<Array<string>>;", "textContent of every match.", []],
  ["PlaywrightLocator", "and", "and(locator: PlaywrightLocator): PlaywrightLocator;", "Match both.", []],
  ["PlaywrightLocator", "check", "check(options: LocatorCheckOptions): Promise<void>;", "Check a checkbox or switch.", []],
  ["PlaywrightLocator", "click", "click(options: LocatorClickOptions): Promise<void>;", "Click the match.", []],
  ["PlaywrightLocator", "count", "count(): Promise<number>;", "Number of matches.", []],
  ["PlaywrightLocator", "dblclick", "dblclick(options: LocatorClickOptions): Promise<void>;", "Double-click the match.", N],
  ["PlaywrightLocator", "downloadMedia", "downloadMedia(options: LocatorDownloadMediaOptions): Promise<string>;", "Download the matched media or link; returns the file path.", N],
  ["PlaywrightLocator", "evaluate", "evaluate<TResult, TArg>(pageFunction: LocatorEvaluateFunction<TArg, TResult>, arg?: TArg, options?: PlaywrightEvaluateOptions): Promise<TResult>;", "Read-only JavaScript on the single match.", []],
  ["PlaywrightLocator", "evaluateAll", "evaluateAll<TResult, TArg>(pageFunction: LocatorEvaluateAllFunction<TArg, TResult>, arg?: TArg, options?: PlaywrightEvaluateOptions): Promise<TResult>;", "Read-only JavaScript on all matches.", []],
  ["PlaywrightLocator", "fill", "fill(value: string, options: { timeoutMs?: number }): Promise<void>;", "Replace the value.", []],
  ["PlaywrightLocator", "filter", "filter(options: LocatorFilterOptions): PlaywrightLocator;", "Narrow the matches.", []],
  ["PlaywrightLocator", "first", "first(): PlaywrightLocator;", "First match.", []],
  ["PlaywrightLocator", "getAttribute", "getAttribute(name: string, options: { timeoutMs?: number }): Promise<null | string>;", "Attribute of the first match.", []],
  ["PlaywrightLocator", "getByLabel", "getByLabel(text: TextMatcher, options: { exact?: boolean }): PlaywrightLocator;", "Find by label inside.", []],
  ["PlaywrightLocator", "getByPlaceholder", "getByPlaceholder(text: TextMatcher, options: { exact?: boolean }): PlaywrightLocator;", "Find by placeholder inside.", []],
  ["PlaywrightLocator", "getByRole", "getByRole(role: string, options: { exact?: boolean; name?: TextMatcher }): PlaywrightLocator;", "Find by role inside.", []],
  ["PlaywrightLocator", "getByTestId", "getByTestId(testId: string): PlaywrightLocator;", "Find by test id inside.", []],
  ["PlaywrightLocator", "getByText", "getByText(text: TextMatcher, options: { exact?: boolean }): PlaywrightLocator;", "Find by text inside.", []],
  ["PlaywrightLocator", "innerText", "innerText(options: { timeoutMs?: number }): Promise<string>;", "Rendered text of the first match.", []],
  ["PlaywrightLocator", "isEnabled", "isEnabled(): Promise<boolean>;", "Whether the first match is enabled.", []],
  ["PlaywrightLocator", "isVisible", "isVisible(): Promise<boolean>;", "Whether the first match is visible.", []],
  ["PlaywrightLocator", "last", "last(): PlaywrightLocator;", "Last match.", []],
  ["PlaywrightLocator", "locator", "locator(selector: string, options: LocatorLocatorOptions): PlaywrightLocator;", "Descendant locator.", []],
  ["PlaywrightLocator", "nth", "nth(index: number): PlaywrightLocator;", "Nth match.", []],
  ["PlaywrightLocator", "or", "or(locator: PlaywrightLocator): PlaywrightLocator;", "Match either.", []],
  ["PlaywrightLocator", "press", "press(value: string, options: { timeoutMs?: number }): Promise<void>;", "Press a key on the match.", N],
  ["PlaywrightLocator", "pressSequentially", "pressSequentially(value: string, options: LocatorPressSequentiallyOptions): Promise<void>;", "Type key by key without clearing.", N],
  ["PlaywrightLocator", "selectOption", "selectOption(value: SelectOptionInput | Array<SelectOptionInput>, options: { timeoutMs?: number }): Promise<void>;", "Choose options of a <select>.", []],
  ["PlaywrightLocator", "setChecked", "setChecked(checked: boolean, options: LocatorCheckOptions): Promise<void>;", "Set checked state.", []],
  ["PlaywrightLocator", "textContent", "textContent(options: { timeoutMs?: number }): Promise<null | string>;", "Raw textContent of the first match.", []],
  ["PlaywrightLocator", "type", "type(value: string, options: { timeoutMs?: number }): Promise<void>;", "Type without clearing.", []],
  ["PlaywrightLocator", "uncheck", "uncheck(options: LocatorCheckOptions): Promise<void>;", "Uncheck.", []],
  ["PlaywrightLocator", "waitFor", "waitFor(options: LocatorWaitForOptions): Promise<void>;", "Wait for a state.", []],
  ["PlaywrightDownload", "path", "path(options: { timeoutMs?: number }): Promise<null | string>;", "Local path once the download finished.", N],
  ["PlaywrightFileChooser", "isMultiple", "isMultiple(): boolean;", "Whether several files are accepted.", N],
  ["PlaywrightFileChooser", "setFiles", "setFiles(files: FileChooserFiles, options: { timeoutMs?: number }): Promise<void>;", "Choose files by absolute path.", N],
  ["TabClipboardAPI", "read", "read(): Promise<Array<TabClipboardItem>>;", "Read clipboard items.", N],
  ["TabClipboardAPI", "readText", "readText(): Promise<string>;", "Read clipboard text.", N],
  ["TabClipboardAPI", "write", "write(items: Array<TabClipboardItem>): Promise<void>;", "Write clipboard items.", N],
  ["TabClipboardAPI", "writeText", "writeText(text: string): Promise<void>;", "Write clipboard text.", N],
  ["TabDevAPI", "logs", "logs(options: TabDevLogsOptions): Promise<Array<TabDevLogEntry>>;", "Console messages captured for this tab.", N],
  ["AlertDialog", "type", 'type: "alert";', "", N],
  ["AlertDialog", "dismiss", "dismiss(): Promise<void>;", "", N],
  ["BeforeUnloadDialog", "type", 'type: "beforeunload";', "", N],
  ["BeforeUnloadDialog", "dismiss", "dismiss(): Promise<void>;", "", N],
  ["ConfirmDialog", "type", 'type: "confirm";', "", N],
  ["ConfirmDialog", "accept", "accept(): Promise<void>;", "", N],
  ["ConfirmDialog", "dismiss", "dismiss(): Promise<void>;", "", N],
  ["Documentation", "get", "get(name: string): Promise<string>;", "Read a guide by name.", N],
  ["PromptDialog", "type", 'type: "prompt";', "", N],
  ["PromptDialog", "accept", "accept(text: string): Promise<void>;", "", N],
  ["PromptDialog", "dismiss", "dismiss(): Promise<void>;", "", N],
];

export const MEMBERS: MemberSpec[] = ROWS.map(([cls, name, sig, doc, unsupported = [], documented = true]) => ({
  id: `${cls}.${name}`, cls, name, sig, doc, unsupportedByDefaultIn: unsupported, documented,
}));

/** Commands we do not implement; hidden from docs and absent from client objects. */
export const DISABLED_MEMBER_IDS = [
  "Tab.requestUserTakeover", "Tab.requestManualHandoff", "Tabs.content", "ContentAPI.export",
  // Pixel and DOM-id input are replaced by tab.ax.
  "Tab.cua", "Tab.dom_cua",
];

/** Whether `member` is usable on a backend (manifest default, backend override, disabled list). */
export function memberSupported(id: string, info: Pick<BackendInfo, "type" | "apiSupportOverrides">): boolean {
  if (DISABLED_MEMBER_IDS.includes(id)) return false;
  const override = info.apiSupportOverrides?.[id];
  if (override !== undefined) return override;
  if (id === "Tab.ax") return info.type !== "mcpapps"; // tab.ax is on for every backend that can render AX state
  const m = MEMBERS.find((x) => x.id === id);
  return !!m && !m.unsupportedByDefaultIn.includes(info.type);
}

export function apiSupport(info: Pick<BackendInfo, "type" | "apiSupportOverrides">): Record<string, boolean> {
  return Object.fromEntries(MEMBERS.map((m) => [m.id, memberSupported(m.id, info)]));
}

/** API reference text for one browser: classes with their supported, documented members. */
export function apiReference(info: Pick<BackendInfo, "type" | "apiSupportOverrides">, undocumented: string[]): string {
  const out: string[] = [];
  const classes = [...new Set(MEMBERS.map((m) => m.cls))];
  for (const cls of classes) {
    const members = MEMBERS.filter((m) => m.cls === cls && m.documented && !undocumented.includes(m.id) && memberSupported(m.id, info));
    if (!members.length) continue;
    out.push(`interface ${cls} {`);
    for (const m of members) out.push(`   ${m.sig}${m.doc ? ` // ${m.doc}` : ""}`);
    out.push("}");
  }
  return out.join("\n");
}

export function manifest() {
  return { version: 1, members: MEMBERS.map(({ id, cls, name, unsupportedByDefaultIn, documented }) => ({ id, cls, name, unsupportedByDefaultIn, documented })) };
}
