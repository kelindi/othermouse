// Local fixture site for browser E2E tests (no external network).
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";

const page = (title: string, body: string) => `<!doctype html><html><head><meta charset="utf-8"><title>${title}</title></head><body>${body}</body></html>`;

export const PAGES: Record<string, string> = {
  "/": page("Home", `<h1>Fixture home</h1><a href="/form">Form page</a><a href="/next">Next page</a>`),
  "/form": page("Form", `<h1>Sign up</h1>
    <label for="name">Name</label><input id="name" type="text">
    <label for="email">Email</label><input id="email" type="email" value="me@example.com">
    <label for="pw">Password</label><input id="pw" type="password" value="hunter2">
    <label><input id="agree" type="checkbox"> I agree</label>
    <select id="color" aria-label="Color"><option value="r">Red</option><option value="g">Green</option></select>
    <button id="go" onclick="document.getElementById('out').textContent = 'Hello ' + document.getElementById('name').value">Submit</button>
    <p id="out">Nothing yet</p>`),
  "/dialog": page("Dialogs", `<button onclick="document.getElementById('r').textContent = confirm('Delete everything?') ? 'yes' : 'no'">Ask</button><p id="r">pending</p>`),
  "/upload": page("Upload", `<label for="f">File</label><input id="f" type="file" onchange="document.getElementById('n').textContent = this.files[0].name"><p id="n">none</p>`),
  "/download": page("Download", `<a href="/file.txt" download="file.txt">Get file</a>`),
  "/next": page("Next", `<h1>Second page</h1><button>Only button</button>`),
};

export async function startSite(): Promise<{ url: string; close(): Promise<void>; server: Server }> {
  const server = createServer((req, res) => {
    const path = (req.url ?? "/").split("?")[0]!;
    if (path === "/file.txt") {
      res.writeHead(200, { "content-type": "text/plain", "content-disposition": 'attachment; filename="file.txt"' });
      res.end("downloaded content\n");
      return;
    }
    const html = PAGES[path];
    res.writeHead(html ? 200 : 404, { "content-type": "text/html; charset=utf-8" });
    res.end(html ?? page("Not found", "<p>404</p>"));
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  const { port } = server.address() as AddressInfo;
  return { url: `http://127.0.0.1:${port}`, server, close: () => new Promise((r) => server.close(() => r())) };
}
