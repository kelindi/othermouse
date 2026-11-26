#!/usr/bin/env node
// Captures real browser snapshot envelopes from headless Chrome for Testing (temp profile, local pages only) and
// writes them as golden cases testdata/ax/browser/captured-*.json.
// Usage: pnpm build && node packages/browser/test/capture-cases.mjs
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import http from "node:http";
import { createBrowserService } from "../dist/service.js";
import { captureEnvelope } from "../dist/ax/capture.js";

const pages = {
  form: `<title>Form</title><h1>Sign up</h1><form><fieldset><legend>Account</legend>
    <label for=n>Name</label><input id=n placeholder="Full name"><label for=e>Email</label><input id=e type=email value="a@b.c">
    <label for=p>Password</label><input id=p type=password value=secret><input type=search aria-label=Search>
    <textarea aria-label=Bio>hello
world</textarea><input type=number aria-label=Age value=3><input type=range aria-label=Volume value=40>
    <label><input type=checkbox checked> Remember me</label><label><input type=radio name=r> A</label><label><input type=radio name=r checked> B</label>
    <select aria-label=Country><option>Canada</option><option selected>France</option></select>
    <select multiple aria-label=Tags><option selected>x</option><option>y</option></select>
    <input type=date aria-label=Day value="2026-01-02"><input type=color aria-label=Tint value="#ff0000"><input type=file aria-label=Attach>
    <button disabled>Disabled</button><button type=submit>Send</button></fieldset></form>`,
  table: `<title>Table</title><table><caption>Prices</caption><thead><tr><th>Item</th><th>Cost</th></tr></thead>
    <tbody><tr><td>Apple</td><td>$1</td></tr><tr><td><a href="/apple">Details</a></td><td>$2</td></tr></tbody></table>
    <div role=grid aria-label=G><div role=row><div role=gridcell aria-selected=true>a</div><div role=gridcell>b</div></div></div>`,
  menu: `<title>Menu</title><nav><ul><li><a href="/one">One</a></li><li><a href="https://www.example.com/two?x=1#y">Two</a></li></ul></nav>
    <div role=menubar><div role=menuitem aria-haspopup=true aria-expanded=false>File</div><div role=menuitem>Edit</div></div>
    <div role=menu><div role=menuitemcheckbox aria-checked=true>Bold</div><div role=menuitemradio aria-checked=false>Left</div></div>
    <div role=tablist><button role=tab aria-selected=true>Tab A</button><button role=tab aria-selected=false>Tab B</button></div>
    <div role=tabpanel>Panel A</div><ul role=tree><li role=treeitem aria-expanded=true>Root<ul role=group><li role=treeitem>Leaf</li></ul></li></ul>
    <details><summary>More</summary>Hidden text</details><details open><summary>Open</summary>Shown text</details>`,
  dialog: `<title>Dialogs</title><p>Behind</p><div role=dialog aria-modal=true aria-labelledby=t><h2 id=t>Confirm</h2><p>Sure?</p>
    <button>Yes</button><button>No</button></div><div role=alert>Saved!</div><div role=status aria-live=polite>3 items</div>
    <progress value=30 max=100></progress><meter value=0.5></meter><hr><img alt="Logo" src="data:image/gif;base64,R0lGODlhAQABAAAAACw="><img src="x.png">`,
  text: `<title>Text</title><main><article><h2>Story</h2><p>Some <b>bold</b> and <a href="/l">a link</a> inline. Then more text.</p>
    <p>${"Long paragraph. ".repeat(60)}</p><blockquote>Quote</blockquote><code>x = 1</code><ol><li>First</li><li>Second <em>em</em></li></ol>
    <div aria-label="Labelled div">content</div><span title="Tip">hover</span><div aria-description="desc">described</div></article></main>`,
  iframe: `<title>Frames</title><h1>Outer</h1><iframe title="Inner" srcdoc="<button>Inside</button><p>Frame text</p>"></iframe>
    <iframe srcdoc="<a href='/x'>Second frame link</a>"></iframe>`,
  big: `<title>Big</title><ul>${Array.from({ length: 505 }, (_, i) => `<li><button>Item ${i}</button></li>`).join("")}</ul>`,
  shadow: `<title>Shadow</title><div id=h></div><script>const r = document.getElementById('h').attachShadow({mode:'open'}); r.innerHTML = '<button>Shadow button</button><input aria-label="Shadow input" value="v">';
    const c = document.body.appendChild(document.createElement('div')).attachShadow({mode:'closed'}); c.innerHTML = '<button>Closed shadow</button>';</script>`,
};
// Mutations applied in-page between steps (diffs, ID stability, focus).
const steps = {
  form: ["document.getElementById('n').value = 'Ada'; document.getElementById('n').focus()", "document.querySelector('button[type=submit]').remove()"],
  menu: ["document.querySelector('[role=tab]').setAttribute('aria-selected','false'); document.querySelectorAll('[role=tab]')[1].setAttribute('aria-selected','true')"],
  big: ["document.querySelector('ul').insertAdjacentHTML('afterbegin', '<li><button>New first</button></li>')", "for (const b of [...document.querySelectorAll('button')].slice(5, 9)) b.remove()"],
  text: ["document.querySelector('p').append(' Appended.')"],
};

const srv = http.createServer((q, r) => { const k = q.url.slice(1).split("?")[0]; r.writeHead(200, { "content-type": "text/html; charset=utf-8" }); r.end(`<!doctype html><meta charset=utf-8>${pages[k] ?? "<title>404</title>"}`); });
await new Promise((r) => srv.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${srv.address().port}`;
const home = mkdtempSync(join(tmpdir(), "tcu-capture-"));
const service = createBrowserService({ homeDir: home, discoverSockets: false, mcpapps: false, chromium: { executable: process.env.TCU_CHROMIUM, headless: true } });
const be = service.inProcess[0];
const P = { session_id: "cap", turn_id: "t", session_context: "live" };
try {
  for (const name of Object.keys(pages)) {
    const { id } = await be.createTab(P);
    const cdp = (method, commandParams = {}, sessionId) => be.executeCdp({ ...P, target: { tabId: id, sessionId }, method, commandParams });
    await cdp("Page.enable"); await cdp("Accessibility.enable"); await cdp("DOM.enable");
    await cdp("Page.navigate", { url: `${base}/${name}` });
    await new Promise((r) => setTimeout(r, 700));
    const cap = async () => (await captureEnvelope({ cdp, tab: { id: 7, title: name, url: `${base}/${name}`, active: true } })).envelope;
    const out = [{ full: false, envelope: await cap() }];
    for (const js of steps[name] ?? []) {
      await cdp("Runtime.evaluate", { expression: js });
      await new Promise((r) => setTimeout(r, 200));
      out.push({ full: false, envelope: await cap() });
    }
    out.push({ full: true, envelope: out.at(-1).envelope });
    for (const s of out) { s.envelope.capturedAt = "2026-11-09T00:00:00.000Z"; s.envelope.tab.url = s.envelope.tab.url.replace(base, "http://127.0.0.1:8000"); }
    const json = JSON.stringify({ steps: out }).replaceAll(base, "http://127.0.0.1:8000");
    writeFileSync(new URL(`../../../testdata/ax/browser/captured-${name}.json`, import.meta.url), json + "\n");
    console.log("wrote", name, out.length, "steps", out[0].envelope.nodes.length, "nodes");
  }
} finally { service.close(); srv.close(); rmSync(home, { recursive: true, force: true }); }
