// Firefox WebExtension. Only tabs claimed or created by the requesting session accept actions.
const leases = new Map();
let colors;
const clearPointer = id => browser.tabs.sendMessage(id, { command: "clearPointer" }, { frameId: 0 }).catch(() => {});
const web = url => /^https?:\/\//i.test(url);
const info = tab => ({ id: String(tab.id), url: tab.url, title: tab.title });
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
function lease(id, session) {
  const entry = leases.get(id);
  if (!entry || entry.session !== session) throw new Error("Claim this Firefox tab first.");
  return entry;
}
function check(url, denied) {
  if (!web(url)) throw new Error("Firefox only supports ordinary HTTP and HTTPS pages.");
  const u = new URL(url);
  if ([u.origin, u.host, u.hostname].some(value => denied.includes(value))) throw new Error("Site blocked by Other Mouse.");
}
async function action(session, command, p) {
  const id = Number(p.tab_id);
  lease(id, session);
  const tab = await browser.tabs.get(id);
  if (tab.url !== p.expectedURL) throw new Error("Firefox tab changed. Read it again.");
  if (command === "close_tab") return browser.tabs.remove(id);
  if (command === "navigate_tab_url") {
    if (tab.url === "about:blank" && p.url === "about:blank") return {};
    check(p.url, p.denied);
    await browser.tabs.update(id, { url: p.url });
  } else {
    if (tab.url === "about:blank" && command === "playwright_dom_snapshot") return { dom_snapshot: "Blank Firefox tab" };
    check(tab.url, p.denied);
    if (command === "navigate_tab_back") await browser.tabs.goBack(id);
    else if (command === "navigate_tab_forward") await browser.tabs.goForward(id);
    else if (command === "navigate_tab_reload") await browser.tabs.reload(id);
    else if (command === "tab_screenshot") {
      if (p.fullPage || p.cropWidth != null) throw new Error("Firefox supports viewport screenshots only.");
      const data = await browser.tabs.captureTab(id, { format: "jpeg", quality: 70 });
      if ((await browser.tabs.get(id)).url !== tab.url) throw new Error("Firefox tab changed.");
      return { data: data.split(",")[1] };
    } else {
      if (command !== "playwright_dom_snapshot" && !command.startsWith("playwright_locator_")) throw new Error("Unsupported Firefox action.");
      const [probe] = await browser.scripting.executeScript({ target: { tabId: id }, func: () => !!globalThis.otherMouseReady });
      if (!probe?.result) await browser.scripting.executeScript({ target: { tabId: id }, files: ["selectors.js", "cursor.js", "content.js"] });
      const reply = await browser.tabs.sendMessage(id, { command, p, colors }, { frameId: 0 });
      if (reply.error) throw new Error(reply.error);
      return reply.result;
    }
  }
  for (let n = 0; n < 150; n++) {
    await sleep(80);
    const current = await browser.tabs.get(id);
    if (current.status === "complete" && current.url !== "about:blank") {
      check(current.url, p.denied);
      return {};
    }
  }
  throw new Error("Firefox navigation timed out.");
}

async function handle(method, p) {
  const session = p.session_id;
  if (!session) throw new Error("Missing session");
  const id = Number(p.tabId);
  switch (method) {
    case "getUserTabs":
    case "getTabs": {
      const tabs = await browser.tabs.query({ windowType: "normal" });
      return { tabs: tabs.filter(t => !t.incognito && (method === "getTabs"
        ? leases.get(t.id)?.session === session : web(t.url) && !leases.get(t.id)?.created)).map(info) };
    }
    case "claimUserTab": {
      const tab = await browser.tabs.get(id);
      if (tab.incognito || !web(tab.url)) throw new Error("This tab is unavailable.");
      if (leases.has(id)) lease(id, session);
      else leases.set(id, { session, created: false });
      return info(tab);
    }
    case "createTab": {
      const tab = await browser.tabs.create({ active: false, url: "about:blank" });
      leases.set(tab.id, { session, created: true });
      return info(tab);
    }
    case "markTab": lease(id, session).mark = p.status; return {};
    case "nameSession": return {};
    case "getCommittedTabUrl": lease(id, session); return { url: (await browser.tabs.get(id)).url };
    case "executeUnhandledCommand":
      if (p.capability === "viewer" && p.command === "reveal") {
        const tabId = Number(p.args.tabId);
        lease(tabId, session);
        const tab = await browser.tabs.update(tabId, { active: true });
        await browser.windows.update(tab.windowId, { focused: true });
        return {};
      }
      if (p.capability === "firefox") return action(session, p.command, p.args);
      break;
    case "turnEnded":
      for (const [key, entry] of leases) {
        if (entry.session !== session) continue;
        await clearPointer(key);
        if (entry.mark === "handoff") { entry.mark = undefined; continue; }
        leases.delete(key);
        if (entry.created && !entry.mark) await browser.tabs.remove(key).catch(() => {});
      }
      return {};
  }
  throw new Error("Unsupported Firefox command: " + method);
}

async function connect() {
  await browser.alarms.clear("retry");
  const { extensionInstanceId = crypto.randomUUID() } = await browser.storage.local.get("extensionInstanceId");
  await browser.storage.local.set({ extensionInstanceId });
  const port = browser.runtime.connectNative("com.othermouse.browser");
  const onRemoved = tabId => {
    if (leases.delete(tabId)) port.postMessage({ type: "event", message: {
      jsonrpc: "2.0", method: "onPageEvent", params: { tabId: String(tabId), type: "closed" },
    } });
  };
  browser.tabs.onRemoved.addListener(onRemoved);
  port.onDisconnect.addListener(() => {
    browser.tabs.onRemoved.removeListener(onRemoved);
    for (const id of leases.keys()) void clearPointer(id);
    leases.clear();
    browser.alarms.create("retry", { delayInMinutes: 0.5 });
  });
  const chunks = new Map();
  port.onMessage.addListener(async msg => {
    // The native bridge frames large requests using the same codec for both browsers.
    if (msg.chunk) {
      const { id, index, count, data } = msg.chunk;
      const parts = chunks.get(id) ?? Array(count).fill(null);
      parts[index] = Uint8Array.from(atob(data), c => c.charCodeAt(0));
      if (parts.includes(null)) { chunks.set(id, parts); return; }
      chunks.delete(id);
      msg = JSON.parse(await new Blob(parts).text());
    }
    if (msg.type === "config") { colors = { front: msg.cursorColor, trail: msg.trailColor, enabled: msg.cursorEnabled }; return; }
    if (msg.type === "ping") return port.postMessage({ type: "pong" });
    if (msg.type !== "rpc" || !msg.message.method) return;
    const { method, params, id } = msg.message;
    const message = { jsonrpc: "2.0", id };
    try { message.result = await handle(method, params) ?? {}; }
    catch (e) { message.error = { code: -32000, message: e.message }; }
    if (id !== undefined) port.postMessage({ type: "rpc", client: msg.client, message });
  });
  port.postMessage({ type: "hello", family: "firefox", extensionInstanceId, version: browser.runtime.getManifest().version });
}
browser.alarms.onAlarm.addListener(alarm => { if (alarm.name === "retry") connect(); });
connect();
