// One isolated listener per top-level document, installed on first use.
if (!globalThis.otherMouseReady) {
  const engine = new globalThis.OtherMouseInjected(globalThis, {
    isUnderTest: false, sdkLanguage: "javascript", frameSeq: 0, testIdAttributeName: "data-testid",
    stableRafCount: 1, browserName: "firefox", shouldPrependErrorPrefix: false, isUtilityWorld: true, customEngines: [],
  });
  const pointer = globalThis.otherMousePointer;
  async function run(command, p, colors) {
    const end = Date.now() + Math.min(15000, p.timeout_ms ?? 5000);
    const op = command.replace(/^playwright_locator_/, "");
    do {
      if (location.href !== p.expectedURL) throw new Error("Firefox page changed. Read it again.");
      if (command === "playwright_dom_snapshot")
        return { dom_snapshot: engine.ariaSnapshot(document.body || document.documentElement, { mode: "ai" }) };
      const nodes = engine.querySelectorAll(engine.parseSelector(p.selector), document);
      if (op === "count") return { count: nodes.length };
      if (op === "all_text_contents") return { values: nodes.map(e => e.textContent) };
      if (nodes.length > 1) throw new Error("Multiple matches. Use a more specific locator.");
      const el = nodes[0];
      const visible = !!el && engine.elementState(el, "visible", true).matches;
      if (op === "is_visible") return { value: visible };
      if (op === "wait_for") {
        if ({ visible, hidden: !visible, detached: !el, attached: !!el }[p.state]) return {};
      } else if (el) {
        const enabled = engine.elementState(el, "enabled").matches;
        if (op === "is_enabled") return { value: enabled };
        if (op === "inner_text") return { value: el.innerText };
        if (op === "text_content") return { value: el.textContent };
        if (op === "get_attribute") return { value: el.getAttribute(p.name) };
        if (visible && enabled) {
          el.scrollIntoView({ block: "nearest", behavior: "instant" });
          if (["click", "set_checked", "fill", "select_option", "press"].includes(op)) {
            const r = el.getBoundingClientRect();
            const x = (Math.max(0, r.left) + Math.min(innerWidth, r.right)) / 2;
            const y = (Math.max(0, r.top) + Math.min(innerHeight, r.bottom)) / 2;
            await pointer.move(x, y, colors);
            if (location.href !== p.expectedURL || !el.isConnected) throw new Error("Firefox page changed. Read it again.");
          }
          switch (op) {
            case "click":
              if ((p.button && p.button !== "left") || p.modifiers?.length) throw new Error("Firefox supports plain clicks only.");
              pointer.press(); el.click(); break;
            case "set_checked":
              if (!el.matches('input[type=checkbox],input[type=radio]')) throw new Error("Expected a checkbox or radio button.");
              if (el.checked !== p.checked) { pointer.press(); el.click(); }
              if (el.checked !== p.checked) throw new Error("Checked state did not change.");
              break;
            case "fill": {
              if (!el.matches("input,textarea") || el.type === "file" || el.readOnly) throw new Error("Expected an editable text field.");
              el.focus();
              const value = p.replace ? p.value : el.value + p.value;
              Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), "value").set.call(el, value);
              el.dispatchEvent(new Event("input", { bubbles: true }));
              el.dispatchEvent(new Event("change", { bubbles: true }));
              break;
            }
            case "press":
              if (p.value !== "Enter" || !el.form) throw new Error("Only Enter on form fields is supported.");
              el.form.requestSubmit(); break;
            case "select_option": {
              const result = engine.selectOptions(el, p.values.map(v => typeof v === "string" ? { valueOrLabel: v } : v));
              if (!Array.isArray(result)) throw new Error(String(result));
              break;
            }
            default: throw new Error("Unsupported Firefox locator action.");
          }
          return {};
        }
      }
      await new Promise(resolve => setTimeout(resolve, 75));
    } while (Date.now() < end);
    throw new Error("Firefox locator timed out.");
  }
  browser.runtime.onMessage.addListener(({ command, p, colors }, sender) => {
    if (sender.id !== browser.runtime.id) return;
    if (command === "clearPointer") { pointer.cleanup(); return; }
    return run(command, p, colors).then(result => ({ result }), e => ({ error: e.message }));
  });
  globalThis.otherMouseReady = true;
}
