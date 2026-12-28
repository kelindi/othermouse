// TCU Browser service worker: a JSON-RPC backend reached through `tcu native-host`.
// Agent tabs live in leases (storage.local.leases) and one tab group per session; CDP goes through chrome.debugger.

const HOST = "com.othermouse.browser";
const CHUNK_THRESHOLD = 900 * 1024; // keep in step with src/native-host/wire.ts
const CHUNK_BYTES = 600 * 1024;
const CDP_TIMEOUT_MS = 10_000;
const PING_RACE_MS = 3_000;
const CURSOR_WAIT_MS = 1_500;
const DOWNLOAD_GRANT_MS = 10_000;
const RECONNECT_MS = 5_000;
const GROUP_COLORS = ["blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange", "grey"];
const MANAGEMENT_NAMESPACES = new Set(["windows", "tabs", "tabGroups", "bookmarks"]);

// ---------- state ----------
let port = null;
let reconnectTimer = null;
let ownSeq = 0;
const ownPending = new Map(); // "native-host:n" → resolve
const clients = new Set(); // socket client ids seen on the port
const chunkParts = new Map();
const attached = new Set(); // tabIds we hold a debugger on
const cursorWaits = new Map(); // tabId → Promise
let cursorSeq = 0;
const downloadGrants = new Map(); // tabId → expiry
const trackedDownloads = new Set();
const auditTrail = [];
let leases = []; // {tabId, sessionId, turnId, origin, state, mark?, viewport?}
let sessions = {}; // sessionId → {name?, groupId?, color}
const queues = new Map();

const ready = (async () => {
  const s = await chrome.storage.local.get(["leases", "sessions", "extensionInstanceId"]);
  leases = s.leases ?? [];
  sessions = s.sessions ?? {};
  if (!s.extensionInstanceId) await chrome.storage.local.set({ extensionInstanceId: crypto.randomUUID() });
  // Drop leases whose tabs vanished while the worker was asleep.
  const open = new Set((await chrome.tabs.query({})).map((t) => t.id));
  leases = leases.filter((l) => open.has(l.tabId));
  await save();
})();

const save = () => chrome.storage.local.set({ leases, sessions });

/** Runs fn after every earlier mutation of this session's leases (one promise chain per session). */
function queued(sessionId, fn) {
  const prev = queues.get(sessionId) ?? Promise.resolve();
  const next = prev.then(fn, fn);
  queues.set(sessionId, next.catch(() => {}));
  return next;
}

// ---------- native port ----------
let cursorColors = null;
function connect() {
  if (port) return;
  clearTimeout(reconnectTimer);
  try {
    port = chrome.runtime.connectNative(HOST);
  } catch (e) {
    port = null;
    scheduleReconnect();
    return;
  }
  port.onMessage.addListener(onPortMessage);
  port.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    port = null;
    clients.clear();
    // No controller left: nothing may keep debugging pages (dead-man switch).
    void stopAll();
    scheduleReconnect();
  });
  void hello();
}

function scheduleReconnect() {
  clearTimeout(reconnectTimer);
  reconnectTimer = setTimeout(connect, RECONNECT_MS);
}

async function hello() {
  await ready;
  const { extensionInstanceId, profileName } = await chrome.storage.local.get(["extensionInstanceId", "profileName"]);
  send({ type: "hello", extensionInstanceId, version: chrome.runtime.getManifest().version, family: family(), profileName: profileName ?? "Default" });
}

function family() {
  const brands = (navigator.userAgentData?.brands ?? []).map((b) => b.brand).join(" ");
  if (/Edge/.test(brands)) return "edge";
  if (/Opera/.test(brands)) return "opera";
  if (/Brave/.test(brands) || navigator.brave) return "brave";
  if (/Vivaldi/.test(brands)) return "vivaldi";
  return "chrome";
}

function send(msg) {
  if (!port) return;
  const json = JSON.stringify(msg);
  const bytes = new TextEncoder().encode(json);
  if (bytes.length <= CHUNK_THRESHOLD) return port.postMessage(msg);
  const id = crypto.randomUUID();
  const count = Math.ceil(bytes.length / CHUNK_BYTES);
  for (let index = 0; index < count; index++)
    port.postMessage({ chunk: { id, index, count, data: toBase64(bytes.subarray(index * CHUNK_BYTES, (index + 1) * CHUNK_BYTES)) } });
}

function toBase64(bytes) {
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  return btoa(bin);
}

function onPortMessage(msg) {
  if (msg?.chunk) {
    const c = msg.chunk;
    let parts = chunkParts.get(c.id);
    if (!parts) chunkParts.set(c.id, (parts = new Array(c.count)));
    parts[c.index] = Uint8Array.from(atob(c.data), (ch) => ch.charCodeAt(0));
    for (let i = 0; i < c.count; i++) if (!parts[i]) return;
    chunkParts.delete(c.id);
    const all = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
    let at = 0;
    for (const p of parts) { all.set(p, at); at += p.length; }
    msg = JSON.parse(new TextDecoder().decode(all));
  }
  if (msg.type === "ping") return send({ type: "pong" });
  // Cursor colors from the native host (~/.tcu/config.json: cursor.color, and cursor.trailColor when fixed).
  if (msg.type === "config") return void (cursorColors = { front: msg.cursorColor, trail: msg.trailColor, enabled: msg.cursorEnabled });
  if (msg.type === "rpc") return void onRpc(msg.client, msg.message);
}

function sendEvent(method, params) {
  send({ type: "event", message: { jsonrpc: "2.0", method, params } });
}

class RpcError extends Error {
  constructor(code, message) { super(message); this.code = code; }
}

async function onRpc(client, m) {
  if (m.method === undefined) {
    // Response to one of our own requests (heartbeat ping).
    const done = ownPending.get(m.id);
    if (done) { ownPending.delete(m.id); done(m); }
    if (m.error?.message === "Client disconnected") clients.delete(client);
    return;
  }
  clients.add(client);
  const handler = Object.hasOwn(methods, m.method) ? methods[m.method] : undefined;
  let reply;
  try {
    if (!handler) throw new RpcError(-32601, "Method not found");
    await ready;
    const p = m.params ?? {};
    if (p.session_id && m.method !== "turnEnded") await queued(p.session_id, () => activateTurn(p.session_id, p.turn_id));
    const result = MUTATING.has(m.method) && p.session_id ? await queued(p.session_id, () => handler(p)) : await handler(p);
    reply = { jsonrpc: "2.0", id: m.id, result: result === undefined ? {} : result };
  } catch (e) {
    reply = { jsonrpc: "2.0", id: m.id, error: { code: e.code ?? -32000, message: e.message ?? String(e) } };
  }
  if (m.id !== undefined) send({ type: "rpc", client, message: reply });
}

/** Ask one socket client something (ids `native-host:<n>` never collide with client ids). */
function requestClient(client, method, params) {
  const id = `native-host:${++ownSeq}`;
  return new Promise((resolve) => {
    ownPending.set(id, resolve);
    send({ type: "rpc", client, message: { jsonrpc: "2.0", id, method, params } });
  });
}

const race = (p, ms, onTimeout) => new Promise((resolve, reject) => {
  const t = setTimeout(() => reject(onTimeout()), ms);
  p.then((v) => { clearTimeout(t); resolve(v); }, (e) => { clearTimeout(t); reject(e); });
});

// ---------- heartbeat / dead-man switch ----------
async function heartbeat() {
  connect();
  if (!port) return stopAll();
  send({ type: "ping" });
  const alive = await Promise.any([...clients].map((c) =>
    race(requestClient(c, "ping", {}), PING_RACE_MS, () => new Error("timeout")).then((r) => {
      if (r.error) throw new Error(r.error.message);
    }))).then(() => true, () => false);
  if (!alive) await stopAll();
}

async function stopAll() {
  const targets = await chrome.debugger.getTargets();
  await Promise.all(targets.filter((t) => t.attached && t.tabId !== undefined).map((t) => detachTab(t.tabId)));
  attached.clear();
  for (const l of leases) void chrome.tabs.sendMessage(l.tabId, { type: "tcu-cleanup" }).catch(() => {});
}

chrome.alarms.create("tcu-heartbeat", { periodInMinutes: 0.5 });
chrome.alarms.onAlarm.addListener((a) => { if (a.name === "tcu-heartbeat") void heartbeat(); });
chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
connect();

// ---------- leases, groups ----------
function lease(sessionId, tabId) {
  const l = leases.find((x) => x.tabId === Number(tabId) && x.sessionId === sessionId);
  if (!l) throw new RpcError(-32000, `Tab ${tabId} is not part of this session`);
  return l;
}

async function activateTurn(sessionId, turnId) {
  let changed = false;
  for (const l of leases) {
    if (l.sessionId !== sessionId) continue;
    if (l.turnId === turnId) continue;
    l.turnId = turnId;
    if (l.state === "handoff") { l.state = "active"; delete l.mark; }
    changed = true;
  }
  if (changed) await save();
}

function session(id) {
  return (sessions[id] ??= { color: GROUP_COLORS[Math.floor(Math.random() * GROUP_COLORS.length)] });
}

async function groupTab(sessionId, tabId) {
  const s = session(sessionId);
  const tab = await chrome.tabs.get(tabId);
  const group = s.groupId !== undefined ? await chrome.tabGroups.get(s.groupId).catch(() => undefined) : undefined;
  if (group && group.windowId === tab.windowId) {
    await chrome.tabs.group({ groupId: group.id, tabIds: [tabId] });
  } else {
    s.groupId = await chrome.tabs.group({ tabIds: [tabId], createProperties: { windowId: tab.windowId } });
    await chrome.tabGroups.update(s.groupId, { title: s.name ?? "Other Mouse", color: s.color });
  }
}

async function addLease(p, tabId, origin) {
  leases = leases.filter((l) => l.tabId !== tabId);
  leases.push({ tabId, sessionId: p.session_id, turnId: p.turn_id, origin, state: "active" });
  await save();
  void injectMonitor(tabId);
}

async function injectMonitor(tabId) {
  await chrome.scripting.executeScript({ target: { tabId, allFrames: true }, files: ["cursor.js", "content.js"] }).catch(() => {});
}

async function lastNormalWindow() {
  try { return (await chrome.windows.getLastFocused({ windowTypes: ["normal"] })).id; } catch { return undefined; }
}

// ---------- debugger ----------
async function ensureAttached(tabId) {
  if (attached.has(tabId)) return;
  try {
    await chrome.debugger.attach({ tabId }, "1.3");
  } catch (e) {
    // After a worker restart our old attachment survives and reports as "Another debugger".
    if (!/Another debugger/i.test(e.message)) throw e;
  }
  attached.add(tabId);
}

async function detachTab(tabId) {
  attached.delete(tabId);
  await chrome.debugger.detach({ tabId }).catch(() => {});
}

chrome.debugger.onEvent.addListener((source, method, params) => {
  if (source.tabId === undefined || !attached.has(source.tabId)) return;
  sendEvent("onCDPEvent", { source: source.sessionId ? { tabId: String(source.tabId), sessionId: source.sessionId } : { tabId: String(source.tabId) }, method, params });
});

chrome.debugger.onDetach.addListener((source, reason) => {
  if (source.tabId === undefined) return;
  const had = attached.delete(source.tabId);
  if (had) sendEvent("onCDPDetach", { tabId: String(source.tabId), reason });
});

async function sendCdp(tabId, sessionId, method, params) {
  await ensureAttached(tabId);
  const target = sessionId ? { tabId, sessionId } : { tabId };
  try {
    return await race(chrome.debugger.sendCommand(target, method, params ?? {}), CDP_TIMEOUT_MS, () => {
      if (method === "Page.navigate") void chrome.debugger.sendCommand({ tabId }, "Page.stopLoading").catch(() => {});
      else void detachTab(tabId); // next call re-attaches with a fresh session
      return new RpcError(-32000, `CDP command ${method} timed out after ${CDP_TIMEOUT_MS} ms`);
    });
  } catch (e) {
    if (/not attached/i.test(e.message) && attached.has(tabId)) {
      attached.delete(tabId);
      return sendCdp(tabId, sessionId, method, params);
    }
    throw e;
  }
}

// ---------- cursor ----------
const READ_METHODS = /^(Page\.captureScreenshot|Accessibility\.|DOMSnapshot\.|DOM\.(getDocument|describeNode|querySelector|getOuterHTML|getBoxModel))/;

async function tabVisible(tab) {
  if (!tab.active) return false;
  const win = await chrome.windows.get(tab.windowId).catch(() => undefined);
  return Boolean(win?.focused && win.state !== "minimized");
}

function moveCursor(tabId, x, y) {
  const seq = ++cursorSeq;
  const wait = (async () => {
    const tab = await chrome.tabs.get(tabId);
    const animate = await tabVisible(tab);
    await injectMonitor(tabId);
    await chrome.tabs.sendMessage(tabId, { type: "tcu-cursor", x, y, moveSequence: seq, animate, colors: cursorColors }, { frameId: 0 });
  })().catch(() => {});
  cursorWaits.set(tabId, wait);
}

// ---------- downloads ----------
chrome.downloads.onCreated.addListener((item) => {
  const now = Date.now();
  for (const [tabId, until] of downloadGrants) {
    if (until < now) { downloadGrants.delete(tabId); continue; }
    downloadGrants.delete(tabId); // single use
    trackedDownloads.add(item.id);
    sendEvent("onDownloadChange", { id: String(item.id), filename: item.filename, url: item.url, status: item.state });
    return;
  }
});

chrome.downloads.onChanged.addListener(async (delta) => {
  if (!trackedDownloads.has(delta.id) || !delta.state && !delta.filename) return;
  const [item] = await chrome.downloads.search({ id: delta.id });
  if (!item) return;
  if (item.state !== "in_progress") trackedDownloads.delete(item.id);
  sendEvent("onDownloadChange", { id: String(item.id), filename: item.filename, url: item.url, status: item.state });
});

// ---------- tab lifecycle ----------
chrome.tabs.onRemoved.addListener((tabId) => {
  attached.delete(tabId);
  cursorWaits.delete(tabId);
  const had = leases.some((l) => l.tabId === tabId);
  if (!had) return;
  leases = leases.filter((l) => l.tabId !== tabId);
  void save();
  sendEvent("onPageEvent", { tabId: String(tabId), type: "closed" });
});

// Inactive agent tabs stay muted; the one the user is looking at may play sound.
chrome.tabs.onActivated.addListener(({ tabId, windowId }) => {
  for (const l of leases)
    if (l.origin === "agent") void chrome.tabs.get(l.tabId).then((t) => t.windowId === windowId && chrome.tabs.update(t.id, { muted: t.id !== tabId })).catch(() => {});
});

// Popups and target=_blank children of a leased tab inherit its lease.
chrome.webNavigation.onCreatedNavigationTarget.addListener(async ({ sourceTabId, tabId }) => {
  await ready;
  const parent = leases.find((l) => l.tabId === sourceTabId);
  if (!parent) return;
  await queued(parent.sessionId, async () => {
    await addLease({ session_id: parent.sessionId, turn_id: parent.turnId }, tabId, "agent");
    if (parent.origin === "agent") await groupTab(parent.sessionId, tabId).catch(() => {});
    await save();
  });
});

// Re-arm the in-page monitor (cursor + foreign-extension frame blanking) after every leased navigation.
chrome.webNavigation.onCommitted.addListener(({ tabId, frameId }) => {
  if (frameId === 0 && leases.some((l) => l.tabId === tabId)) void injectMonitor(tabId);
});

// ---------- backend methods ----------
const MUTATING = new Set(["createTab", "claimUserTab", "markTab", "nameSession", "turnEnded"]);

const tabInfo = (t) => ({ id: String(t.id), providerTabId: String(t.id), url: t.url || t.pendingUrl, title: t.title });

const methods = {
  async ping() { return "pong"; },

  async getTabs(p) {
    const out = [];
    for (const l of leases.filter((x) => x.sessionId === p.session_id)) {
      const t = await chrome.tabs.get(l.tabId).catch(() => undefined);
      if (t) out.push(tabInfo(t));
    }
    return { tabs: out };
  },

  async getUserTabs() {
    const agent = new Set(leases.filter((l) => l.origin === "agent").map((l) => l.tabId));
    const groups = new Map((await chrome.tabGroups.query({})).map((g) => [g.id, g.title]));
    const tabs = await chrome.tabs.query({ windowType: "normal" });
    return {
      tabs: tabs.filter((t) => !agent.has(t.id)).map((t) => ({
        ...tabInfo(t),
        ...(t.lastAccessed ? { lastOpened: new Date(t.lastAccessed).toISOString() } : {}),
        ...(t.groupId > -1 && groups.get(t.groupId) ? { tabGroup: groups.get(t.groupId) } : {}),
      })),
    };
  },

  async getUserHistory(p) {
    const limit = p.limit ?? 100;
    const startTime = p.from ? Date.parse(p.from) : 0;
    const endTime = p.to ? Date.parse(p.to) : undefined;
    const seen = new Map();
    for (const text of p.queries?.length ? p.queries : [""])
      for (const h of await chrome.history.search({ text, startTime, ...(endTime ? { endTime } : {}), maxResults: limit }))
        if (!seen.has(h.url)) seen.set(h.url, h);
    return {
      items: [...seen.values()].sort((a, b) => b.lastVisitTime - a.lastVisitTime).slice(0, limit)
        .map((h) => ({ url: h.url, ...(h.title ? { title: h.title } : {}), dateVisited: new Date(h.lastVisitTime).toISOString() })),
    };
  },

  async createTab(p) {
    const windowId = p.preferredWindowId !== undefined ? Number(p.preferredWindowId) : await lastNormalWindow();
    const tab = windowId !== undefined
      ? await chrome.tabs.create({ windowId, active: false, url: "about:blank" })
      : (await chrome.windows.create({ focused: false, url: "about:blank", type: "normal" })).tabs[0];
    await chrome.tabs.update(tab.id, { muted: true }).catch(() => {});
    await addLease(p, tab.id, "agent");
    await groupTab(p.session_id, tab.id);
    await save();
    return { id: String(tab.id) };
  },

  async claimUserTab(p) {
    const t = await chrome.tabs.get(Number(p.tabId)).catch(() => { throw new RpcError(-32000, `Tab ${p.tabId} not found`); });
    const other = leases.find((l) => l.tabId === t.id && l.sessionId !== p.session_id);
    if (other) throw new RpcError(-32000, `Tab ${p.tabId} is in use by another session`);
    if (!leases.some((l) => l.tabId === t.id)) await addLease(p, t.id, "user");
    return { id: String(t.id), title: t.title, url: t.url };
  },

  async markTab(p) {
    lease(p.session_id, p.tabId).mark = p.status;
    await save();
    return {};
  },

  async nameSession(p) {
    const s = session(p.session_id);
    s.name = p.name;
    if (s.groupId !== undefined) await chrome.tabGroups.update(s.groupId, { title: p.name }).catch(() => {});
    await save();
    return {};
  },

  async attach(p) {
    await ensureAttached(lease(p.session_id, p.tabId).tabId);
    return {};
  },

  async detach(p) {
    await detachTab(lease(p.session_id, p.tabId).tabId);
    return {};
  },

  async executeCdp(p) {
    const tabId = lease(p.session_id, p.target.tabId).tabId;
    const params = p.commandParams ?? {};
    if (p.method === "Target.exposeDevToolsProtocol") throw new RpcError(-32000, "Target.exposeDevToolsProtocol is not allowed");
    if (p.method === "Target.setAutoAttach" && params.flatten !== true) throw new RpcError(-32000, "Target.setAutoAttach requires flatten: true");
    // Trailing pointer of the in-page cursor: ink for input, lime while the agent reads the page.
    const trail = p.method.startsWith("Input.") ? "acting" : READ_METHODS.test(p.method) ? "observing" : null;
    if (trail) chrome.tabs.sendMessage(tabId, { type: "tcu-trail", state: trail }, { frameId: 0 }).catch(() => {});
    if (p.method === "Input.dispatchMouseEvent") {
      const wait = cursorWaits.get(tabId);
      if (wait) await race(wait, CURSOR_WAIT_MS, () => new Error("cursor")).catch(() => {});
      if (params.type === "mousePressed") chrome.tabs.sendMessage(tabId, { type: "tcu-press" }, { frameId: 0 }).catch(() => {});
    }
    return sendCdp(tabId, p.target.sessionId, p.method, params);
  },

  async getCommittedTabUrl(p) {
    const t = await chrome.tabs.get(lease(p.session_id, p.tabId).tabId);
    return { url: t.url ?? "" };
  },

  async executeUnhandledCommand(p) {
    if (p.capability === "viewer" && p.command === "reveal") {
      const { tabId } = lease(p.session_id, p.args.tabId);
      const tab = await chrome.tabs.update(tabId, { active: true });
      await chrome.windows.update(tab.windowId, { focused: true });
      return {};
    }
    if (p.capability === "viewport") {
      const mine = leases.filter((l) => l.sessionId === p.session_id && attached.has(l.tabId));
      if (p.command === "set") {
        const width = Math.min(4096, Math.max(240, Math.round(p.args.width)));
        const height = Math.min(4096, Math.max(160, Math.round(p.args.height)));
        for (const l of mine) l.viewport = { width, height };
        await Promise.all(mine.map((l) => sendCdp(l.tabId, undefined, "Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 0, mobile: false })));
        return {};
      }
      if (p.command === "reset") {
        for (const l of mine) delete l.viewport;
        await Promise.all(mine.map((l) => sendCdp(l.tabId, undefined, "Emulation.clearDeviceMetricsOverride", {})));
        return {};
      }
    }
    if (p.capability === "management") {
      if (p.command === "getAuditTrail") return { entries: auditTrail.slice() };
      if (p.command === "call") {
        const { namespace, method, args = [] } = p.args ?? {};
        const fn = MANAGEMENT_NAMESPACES.has(namespace) ? chrome[namespace]?.[method] : undefined;
        if (typeof fn !== "function") throw new RpcError(-32000, `chrome.${namespace}.${method} is not available`);
        auditTrail.push({ at: new Date().toISOString(), sessionId: p.session_id, namespace, method, args });
        if (auditTrail.length > 500) auditTrail.shift();
        return { value: await fn.apply(chrome[namespace], args) };
      }
    }
    throw new RpcError(-32000, `Unsupported capability command: ${p.capability}.${p.command}`);
  },

  async moveMouse(p) {
    moveCursor(lease(p.session_id, p.tabId).tabId, p.x, p.y);
  },

  async allowDownload(p) {
    downloadGrants.set(lease(p.session_id, p.tabId).tabId, Date.now() + DOWNLOAD_GRANT_MS);
    return {};
  },

  // Order: detach → remove monitors → ungroup deliverables → close agent tabs → release claimed tabs
  // → park handoff leases.
  async turnEnded(p) {
    const mine = leases.filter((l) => l.sessionId === p.session_id);
    await Promise.all(mine.map((l) => detachTab(l.tabId)));
    await Promise.all(mine.map((l) => chrome.tabs.sendMessage(l.tabId, { type: "tcu-cleanup" }).catch(() => {})));
    const deliver = mine.filter((l) => l.mark === "deliverable");
    if (deliver.length) await chrome.tabs.ungroup(deliver.map((l) => l.tabId)).catch(() => {});
    for (const l of deliver) await chrome.tabs.update(l.tabId, { muted: false }).catch(() => {});
    const close = mine.filter((l) => l.origin === "agent" && !l.mark);
    if (close.length) await chrome.tabs.remove(close.map((l) => l.tabId)).catch(() => {});
    const keep = new Set(mine.filter((l) => l.mark === "handoff").map((l) => l.tabId));
    for (const l of mine) if (keep.has(l.tabId)) l.state = "handoff";
    leases = leases.filter((l) => l.sessionId !== p.session_id || keep.has(l.tabId));
    for (const [tabId] of downloadGrants) if (mine.some((l) => l.tabId === tabId)) downloadGrants.delete(tabId);
    await save();
    return {};
  },
};
