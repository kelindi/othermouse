// In-page monitor for leased tabs. Injected into every frame, idempotent.
// - Top frame: draws the agent cursor (the native two-pointer mark + fog) in a closed shadow root, glides it between
//   points, presses it on clicks, colors its trailing pointer by what the agent does, and acks AGENT_CURSOR_ARRIVED
//   when it lands.
// - Every frame: blanks iframes of other extensions (password managers etc.) so the agent never reads or clicks them.
(() => {
  if (globalThis.__tcuMonitor) return;
  const own = `chrome-extension://${chrome.runtime.id}/`;
  const observers = [];
  let host = null;
  let cursor = null;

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

  // The native agent cursor, style "two" (TCUOverlay CursorLayer): the violet front pointer is the agent's
  // pointer (its tip is the hotspot); a trailing pointer of the same shape sits 8.556 units down-right, with a gap
  // knocked out around the front one. Mark units at 0.8 px. Both carry a white outline (W units, centered) and the clear
  // gap between the outlines is GAP units; a white band redraws the outline along the cut. Trailing pointer: ink while
  // acting, lime while the agent reads the page. A soft dark fog halo (Artwork.fogProfile) sits under the mark's middle.
  const P = "M1.2 1.4C0.9 0.6 1.6 -0.1 2.4 0.3L20.2 8.6C21.2 9.1 21 10.5 20 10.8L12.6 12.8L10.3 20.3C10 21.3 8.6 21.4 8.2 20.4Z";
  const U = 0.8, W = 1.5 / U, GAP = 1.5, CUT = GAP + W, OFF = 8.556;
  const FOG = [[0, .30], [6, .285], [10, .26], [14, .228], [18, .185], [22, .137], [26, .1], [30, .063], [34, .035], [38, .016], [42, 0]]
    .map(([r, a]) => `rgba(0,0,0,${a}) ${(r / 42 * 100).toFixed(1)}%`).join(",");
  const CSS = `:host{all:initial}
    .c{position:fixed;left:0;top:0;width:0;height:0;pointer-events:none;will-change:transform}
    .fog{position:absolute;left:-30px;top:-30px;width:84px;height:84px;border-radius:50%;
      background:radial-gradient(closest-side,${FOG});transform-origin:21px 21px}
    svg{position:absolute;left:-3.2px;top:-3.2px;overflow:visible;transform-origin:6px 6px}
    path{stroke-linejoin:round}
    .front{fill:var(--front,#5b2dd6);stroke:rgba(255,255,255,.8);stroke-width:${W}}
    .tf{fill:var(--trail,#0a0a0a);stroke:rgba(255,255,255,.8);stroke-width:${W};transition:fill .15s}
    .obs .tf{fill:var(--trail,#9dff3a)}
    @media (prefers-reduced-motion:reduce){.tf{transition:none}}`;
  const SVG = `<svg width="32" height="32" viewBox="-4 -4 40 40"><defs>
    <mask id="k" maskUnits="userSpaceOnUse" x="-10" y="-10" width="60" height="60"><rect x="-10" y="-10" width="60" height="60" fill="#fff"/>
      <path d="${P}" fill="#000" stroke="#000" stroke-width="${2 * CUT - W}"/></mask>
    <clipPath id="t"><path d="${P}" transform="translate(${OFF} ${OFF})"/></clipPath></defs>
    <g mask="url(#k)"><path class="tf" d="${P}" transform="translate(${OFF} ${OFF})"/>
      <path d="${P}" fill="none" stroke="rgba(255,255,255,.8)" stroke-width="${2 * CUT + W}" clip-path="url(#t)"/></g>
    <path class="front" d="${P}"/></svg>`;
  let fog = null, arrow = null, at = null, glide = 0, settle = null, trailTimer = 0;

  function ensureCursor() {
    if (cursor?.isConnected || !document.documentElement) return;
    host = document.createElement("tcu-agent-cursor");
    host.style.cssText = "all:initial;position:fixed;left:0;top:0;width:0;height:0;z-index:2147483646;pointer-events:none";
    const shadow = host.attachShadow({ mode: "closed" });
    shadow.innerHTML = `<style>${CSS}</style><div class="c"><div class="fog"></div>${SVG}</div>`;
    cursor = shadow.querySelector(".c");
    [fog, arrow] = cursor.children;
    at = null;
    document.documentElement.appendChild(host);
  }

  // Trailing pointer state: "acting" holds 0.8 s after the last input, then back to "observing".
  function trail(state) {
    if (!cursor?.isConnected) return;
    clearTimeout(trailTimer);
    cursor.classList.toggle("obs", state === "observing");
    if (state === "acting") trailTimer = setTimeout(() => cursor?.classList.add("obs"), 800);
  }

  const place = (p) => { at = p; cursor.style.transform = `translate(${p.x}px, ${p.y}px)`; };

  // The user's colors (native host → background): the agent pointer, and a fixed trailing color if they chose one.
  const HEX = /^#[0-9a-f]{3,8}$/i;
  function paint(colors) {
    if (!cursor) return;
    for (const [name, value] of [["--front", colors?.front], ["--trail", colors?.trail]])
      if (HEX.test(value ?? "")) cursor.style.setProperty(name, value); else cursor.style.removeProperty(name);
  }

  // Native glide (TCUOverlay Motion.swift): a cubic Bézier bowed by 0.28 × distance (≤ 220 px, upward unless
  // that leaves the viewport) with handles at 0.42 / 0.15, driven by a spring (damping 0.9) whose response grows
  // with distance. Resolves at the native "close enough" point (99.5 % or 3.157 px); the glide then settles.
  function move({ x, y, animate }) {
    ensureCursor();
    if (!cursor) return Promise.resolve();
    cancelAnimationFrame(glide);
    settle?.(); // a retarget releases the previous move's waiter
    const from = at, dx = from ? x - from.x : 0, dy = from ? y - from.y : 0, dist = Math.hypot(dx, dy);
    if (!animate || !from || dist < 0.5 || matchMedia("(prefers-reduced-motion: reduce)").matches) {
      place({ x, y });
      return Promise.resolve();
    }
    let nx = dy / dist, ny = -dx / dist;
    if (ny > 0 || (Math.abs(ny) < 1e-6 && nx > 0)) { nx = -nx; ny = -ny; }
    const bow = dist > 10 ? Math.min(dist * 0.28, 220) : 0;
    const m = { x: from.x + dx / 2 + nx * bow * 0.6, y: from.y + dy / 2 + ny * bow * 0.6 }; // ≈ the bowed midpoint
    const side = m.x < 20 || m.y < 20 || m.x > innerWidth - 20 || m.y > innerHeight - 20 ? -1 : 1;
    const p1 = { x: from.x + dx * 0.42 + nx * side * bow, y: from.y + dy * 0.42 + ny * side * bow };
    const p2 = { x: x - dx * 0.15 + nx * side * bow * 0.58, y: y - dy * 0.15 + ny * side * bow * 0.58 };
    const bez = (t) => {
      const u = 1 - t, a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t;
      return { x: a * from.x + b * p1.x + c * p2.x + d * x, y: a * from.y + b * p1.y + c * p2.y + d * y };
    };
    const response = Math.min(2.2, Math.max(0.12, 0.9 * (0.28 + 0.12 * Math.log2(1 + dist / 100))));
    const w = 2 * Math.PI / response, z = 0.9, wd = w * Math.sqrt(1 - z * z);
    const spring = (t) => 1 - Math.exp(-z * w * t) * (Math.cos(wd * t) + (z * w / wd) * Math.sin(wd * t));
    return new Promise((resolve) => {
      const t0 = performance.now();
      let arrived = false;
      const done = settle = () => { if (!arrived) { arrived = true; resolve(); } };
      const frame = (now) => {
        const k = spring((now - t0) / 1000), p = bez(Math.min(1, k));
        place(p);
        if (k >= 0.995 || Math.hypot(x - p.x, y - p.y) <= 3.157) done();
        if (Math.abs(1 - k) > 0.001) glide = requestAnimationFrame(frame); else place({ x, y });
      };
      glide = requestAnimationFrame(frame);
      setTimeout(() => { if (settle === done && !arrived) { cancelAnimationFrame(glide); place({ x, y }); } done(); }, 1_200); // no rAF in hidden tabs
    });
  }

  // Native press (CursorLayer.pressCurve): a spring (stiffness 400, damping 33 → ω 20, ζ 0.825) toward 0.7, released
  // after 90 ms and springing back, sampled at 60 Hz. The mark pivots near the front tip, the fog about its upper-left
  // quarter point.
  const PRESS = (() => {
    const w = 20, z = 0.825, wd = w * Math.sqrt(1 - z * z), hold = 0.09, frames = [];
    const s = (t) => 1 - Math.exp(-z * w * t) * (Math.cos(wd * t) + (z * w / wd) * Math.sin(wd * t));
    const held = 1 - 0.3 * s(hold);
    for (let i = 0, t = 0; t <= 0.47; t = ++i / 60)
      frames.push({ transform: `scale(${(t < hold ? 1 - 0.3 * s(t) : held + (1 - held) * s(t - hold)).toFixed(4)})` });
    frames.push({ transform: "scale(1)" });
    return frames;
  })();

  function press() {
    if (!cursor?.isConnected || matchMedia("(prefers-reduced-motion: reduce)").matches) return;
    for (const el of [arrow, fog]) el.animate(PRESS, { duration: (PRESS.length - 1) * 1000 / 60 });
  }

  function cleanup() {
    for (const mo of observers.splice(0)) mo.disconnect();
    cancelAnimationFrame(glide);
    clearTimeout(trailTimer);
    host?.remove();
    host = cursor = fog = arrow = at = null;
    chrome.runtime.onMessage.removeListener(onMessage);
    globalThis.__tcuMonitor = false;
  }

  function onMessage(msg, _sender, reply) {
    if (msg?.type === "tcu-cleanup") { cleanup(); return; }
    if (msg?.type === "tcu-cursor" && window === top) {
      const moved = move(msg);
      paint(msg.colors);
      trail("acting");
      moved.then(() => reply({ type: "AGENT_CURSOR_ARRIVED", moveSequence: msg.moveSequence }));
      return true;
    }
    if (msg?.type === "tcu-press" && window === top) { trail("acting"); press(); }
    if (msg?.type === "tcu-trail" && window === top) trail(msg.state);
  }
  chrome.runtime.onMessage.addListener(onMessage);
  globalThis.__tcuMonitor = true;
})();
