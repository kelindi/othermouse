// In-page monitor for leased tabs. Injected into every frame, idempotent.
// - Top frame: draws the agent cursor (the native two-pointer mark + fog) in a closed shadow root, glides it between
//   points, presses it on clicks, colors its trailing pointer by what the agent does, and acks AGENT_CURSOR_ARRIVED
//   when it lands.
// - Every frame: blanks iframes of other extensions (password managers etc.) so the agent never reads or clicks them.
(() => {
  if (globalThis.__tcuMonitor) return;
  const own = `chrome-extension://${chrome.runtime.id}/`;
  const observers = [];

  const isForeign = (el) => {
    const src = el.getAttribute("src") || "";
    return src.startsWith("chrome-extension://") && !src.startsWith(own) && el.getAttribute("srcdoc") !== "";
  };

  function blank(root) {
    for (const f of root.querySelectorAll("iframe, frame")) if (isForeign(f)) f.setAttribute("srcdoc", "");
    for (const el of root.querySelectorAll("*")) {
      const shadow = chrome.dom?.openOrClosedShadowRoot?.(el) ?? el.shadowRoot;
      if (shadow && !shadow.__tcuWatched) watch(shadow);
    }
  }

  // Rescans the whole root per mutation batch; index added nodes if huge pages get slow.
  function watch(root) {
    root.__tcuWatched = true;
    blank(root);
    let pending = false;
    const mo = new MutationObserver(() => {
      if (pending) return;
      pending = true;
      queueMicrotask(() => { pending = false; blank(root); });
    });
    mo.observe(root, { subtree: true, childList: true, attributes: true, attributeFilter: ["src"] });
    observers.push(mo);
  }
  watch(document);

  const pointer = globalThis.otherMousePointer;
  function cleanup() {
    for (const mo of observers.splice(0)) mo.disconnect();
    pointer?.cleanup();
    chrome.runtime.onMessage.removeListener(onMessage);
    globalThis.__tcuMonitor = false;
  }

  function onMessage(msg, _sender, reply) {
    if (msg?.type === "tcu-cleanup") { cleanup(); return; }
    if (msg?.type === "tcu-cursor" && window === top) {
      const moved = pointer.move(msg.x, msg.y, msg.colors, msg.animate);
      moved.then(() => reply({ type: "AGENT_CURSOR_ARRIVED", moveSequence: msg.moveSequence }));
      return true;
    }
    if (msg?.type === "tcu-press" && window === top) { pointer.trail("acting"); pointer.press(); }
    if (msg?.type === "tcu-trail" && window === top) pointer.trail(msg.state);
  }
  chrome.runtime.onMessage.addListener(onMessage);
  globalThis.__tcuMonitor = true;
})();
