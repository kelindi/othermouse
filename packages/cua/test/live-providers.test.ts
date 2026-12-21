import http from "node:http";
import https from "node:https";
import { once } from "node:events";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createProviders } from "../src/host/live/providers.js";

const input = { goal: "Show the file", options: ["Close", "Open"] };
const image = "/9j/2Q==";
const signal = new AbortController().signal;
const auth = { TCU_LIVE_API_KEY: "secret", TCU_LIVE_MODEL: "model-a" };
const cleanup: (() => void)[] = [];
afterEach(() => {
  for (const close of cleanup.splice(0).reverse()) close();
  vi.restoreAllMocks();
});

function providers(env: NodeJS.ProcessEnv) {
  const result = createProviders(env);
  cleanup.push(result.close);
  return result;
}

async function server(reply: (res: http.ServerResponse) => void) {
  const requests: { req: http.IncomingMessage; body: any }[] = [];
  const app = http.createServer(async (req, res) => {
    let data = "";
    for await (const chunk of req) data += chunk;
    requests.push({ req, body: JSON.parse(data) });
    reply(res);
  });
  app.listen(0, "127.0.0.1");
  await once(app, "listening");
  cleanup.push(() => { app.close(); app.closeAllConnections(); });
  const address = app.address();
  if (!address || typeof address === "string") throw new Error("Missing test address");
  return { url: "http://127.0.0.1:" + address.port, requests };
}

describe("live decision providers", () => {
  it("requires explicit routing and rejects invalid or unsafe destinations", () => {
    const inactive = providers({ ...auth, TCU_LIVE_CHAT_URL: "https://example.com/" });
    expect(inactive.local).toBeUndefined();
    expect(inactive.remote).toBeUndefined();
    for (const url of ["https://example.com", "http://127.0.0.1.example.com", "http://localhost@evil.example",
      "http://[::2]", "file:///tmp/file", "http://127.0.0.1/admin", "http://localhost/?token=secret"]) {
      expect(() => createProviders({ TCU_LIVE_LOCAL_URL: url })).toThrow(/^Invalid loopback TCU_LIVE_LOCAL_URL$/);
    }
    expect(() => createProviders({ ...auth, TCU_LIVE_PROVIDER: "other" })).toThrow(/Unsupported/);
    expect(() => createProviders({ TCU_LIVE_PROVIDER: "anthropic" })).toThrow(/API_KEY/);
    expect(() => createProviders({ ...auth, TCU_LIVE_PROVIDER: "chat", TCU_LIVE_CHAT_URL: "http://example.com" }))
      .toThrow(/Invalid TCU_LIVE_CHAT_URL/);
  });

  it("reuses local connections, sends only authorized fields, and returns calibrated scores", async () => {
    const { url, requests } = await server(res => res.end(JSON.stringify({
      answers: { action: { type: "choice", choice: "1", confidence: 0.92 } },
    })));
    const { local } = providers({ ...auth, TCU_LIVE_LOCAL_URL: url, TCU_LIVE_PROVIDER: "anthropic" });
    const extra = { ...input, url: "https://example.com", metadata: "private" };
    expect(await local!(extra, signal)).toEqual({ index: 1, confidence: 0.92 });
    await local!({ ...input, image }, signal);
    expect(requests).toHaveLength(2);
    const [first, second] = requests;
    expect(first.req.socket).toBe(second.req.socket);
    expect(first.req.url).toBe("/v1/systemone");
    expect(first.req.headers.authorization).toBeUndefined();
    expect(first.req.headers["x-api-key"]).toBeUndefined();
    expect(first.body).toEqual({
      state: { goal: input.goal },
      questions: { action: { type: "choice", instructions: expect.any(String), criteria: { 0: "Close", 1: "Open" } } },
    });
    expect(second.body.images).toEqual(["data:image/jpeg;base64," + image]);
  });

  it("sends Anthropic Messages with an optional JPEG to a fixed HTTPS origin", async () => {
    const { url, requests } = await server(res => res.end(JSON.stringify({
      stop_reason: "end_turn", content: [{ type: "text", text: " 1\n" }],
    })));
    // Intercept TLS calls and route only the request payload to the test server.
    const mock = vi.spyOn(https, "request").mockImplementation(((target: URL, opts: https.RequestOptions,
      cb: (res: http.IncomingMessage) => void) => {
      expect(target.href).toBe("https://api.anthropic.com/v1/messages");
      return http.request(url, { ...opts, agent: false }, cb);
    }) as typeof https.request);
    const { remote } = providers({ ...auth, TCU_LIVE_PROVIDER: "anthropic", TCU_LIVE_CHAT_URL: "https://example.com/" });
    expect(await remote!(input, signal)).toEqual({ index: 1 });
    expect(await remote!({ ...input, image }, signal)).toEqual({ index: 1 });
    expect(mock).toHaveBeenCalledTimes(2);
    expect(requests[0].req.headers["x-api-key"]).toBe("secret");
    expect(requests[0].req.headers.authorization).toBeUndefined();
    expect(requests[0].body.model).toBe("model-a");
    expect(requests[0].body.messages[0].content).toContain(input.goal);
    expect(requests[1].body.messages[0].content[0]).toEqual({
      type: "image", source: { type: "base64", media_type: "image/jpeg", data: image },
    });
  });

  it("supports chat image and text input, rejecting malformed or truncated replies", async () => {
    let content = "0", finish = "stop";
    const { url, requests } = await server(res => res.end(JSON.stringify({
      choices: [{ finish_reason: finish, message: { content } }],
    })));
    const { remote } = providers({ ...auth, TCU_LIVE_PROVIDER: "chat", TCU_LIVE_CHAT_URL: url + "/api/chat" });
    expect(await remote!({ ...input, image }, signal)).toEqual({ index: 0 });
    expect(requests[0].req.url).toBe("/api/chat");
    expect(requests[0].req.headers.authorization).toBe("Bearer secret");
    expect(requests[0].body.messages[0].content[0].image_url.url).toBe("data:image/jpeg;base64," + image);
    for (content of ["", "-1", "99", "01", "0.0", "0 or 1", "0\nsecret"]) {
      await expect(remote!(input, signal)).rejects.toThrow(/^Invalid live decision index$/);
    }
    expect(requests[1].body.messages[0].content).toContain(input.goal);
    finish = "length";
    content = "1";
    await expect(remote!(input, signal)).rejects.toThrow(/Invalid chat/);
  });

  it("rejects invalid input and malformed local data without returning any server output", async () => {
    let body = "";
    const { url, requests } = await server(res => res.end(body));
    const { local } = providers({ TCU_LIVE_LOCAL_URL: url + "/v1/systemone" });
    await expect(local!({ ...input, image: "https://example.com" }, signal)).rejects.toThrow(/JPEG/);
    await expect(local!({ ...input, options: [] }, signal)).rejects.toThrow(/Invalid/);
    expect(requests).toHaveLength(0);
    for (const bad of [{ choice: null }, { choice: true }, { confidence: -0.1 }, { confidence: 1.1 }, { choice: "2" }]) {
      body = JSON.stringify({ answers: { action: { type: "choice", choice: "1", ...bad } } });
      await expect(local!(input, signal)).rejects.toThrow(/Invalid/);
    }
    for (body of ["secret", " ".repeat(65_536) + "{}"]) {
      await expect(local!(input, signal)).rejects.toThrow(/^Live decision request failed$/);
    }
  });

  it("never follows redirects or exposes error bodies", async () => {
    const { url, requests } = await server(res => {
      res.writeHead(307, { Location: "/leak" });
      res.end("secret");
    });
    const { remote } = providers({ ...auth, TCU_LIVE_PROVIDER: "chat", TCU_LIVE_CHAT_URL: url });
    await expect(remote!(input, signal)).rejects.toThrow(/^Live decision request failed$/);
    expect(requests).toHaveLength(1);
  });

  it("honors cancellation, deadlines and teardown while reading a partial response", async () => {
    const { url, requests } = await server(res => res.write("{"));
    const { local, close } = providers({ TCU_LIVE_LOCAL_URL: url });
    const abort = new AbortController();
    const first = local!(input, abort.signal);
    await vi.waitFor(() => expect(requests).toHaveLength(1));
    abort.abort("secret");
    await expect(first).rejects.toMatchObject({ name: "AbortError", message: "Live decision cancelled" });
    const deadline = new AbortController();
    const timer = vi.spyOn(AbortSignal, "timeout").mockReturnValueOnce(deadline.signal);
    const second = local!(input, signal);
    await vi.waitFor(() => expect(requests).toHaveLength(2));
    expect(timer).toHaveBeenCalledWith(5_000);
    deadline.abort();
    await expect(second).rejects.toThrow(/timed out/);
    const third = local!(input, signal);
    await vi.waitFor(() => expect(requests).toHaveLength(3));
    close();
    await expect(third).rejects.toMatchObject({ name: "AbortError" });
    await expect(local!(input, signal)).rejects.toMatchObject({ name: "AbortError" });
    expect(requests).toHaveLength(3);
  });
});

it("requires opt-in and accepts only a bounded set of unique plan indexes", async () => {
  let content = "[1,0]";
  const { url } = await server(res => res.end(JSON.stringify({
    choices: [{ finish_reason: "stop", message: { content } }],
  })));
  const env = { ...auth, TCU_LIVE_PROVIDER: "chat", TCU_LIVE_CHAT_URL: url };
  expect(providers(env).plan).toBeUndefined();
  const { plan } = providers({ ...env, TCU_LIVE_PLAN: "1" });
  expect(await plan!(input, signal)).toEqual([1, 0]);
  for (content of ["[0,0]", "[1,2]", "[0,-1]", "1", "[0.5]", '["1"]', "secret"]) {
    await expect(plan!(input, signal)).rejects.toThrow(/^Invalid live plan$/);
  }
});

it("requires explicit Apple fallback and keeps planning local", () => {
  const apple = { ...auth, TCU_LIVE_PROVIDER: "apple", TCU_LIVE_PLAN: "1" };
  expect(providers(apple).remote).toBeUndefined();
  for (const fallback of ["anthropic", "chat"]) {
    const p = providers({ ...apple, TCU_LIVE_FALLBACK: fallback });
    expect(p.remote).toBeTypeOf("function");
    expect(p.plan).toBeUndefined();
  }
  expect(() => providers({ ...apple, TCU_LIVE_FALLBACK: "bogus" })).toThrow(/FALLBACK/);
  expect(() => providers({ ...auth, TCU_LIVE_FALLBACK: "chat" })).toThrow(/FALLBACK/);
  expect(() => providers({ TCU_LIVE_PROVIDER: "apple", TCU_LIVE_FALLBACK: "chat" })).toThrow(/API_KEY/);
});

it("allows keyless chat only on loopback and omits the authorization header", async () => {
  const { url, requests } = await server(res => res.end(JSON.stringify({
    choices: [{ finish_reason: "stop", message: { content: "1" } }],
  })));
  const config = { TCU_LIVE_PROVIDER: "chat", TCU_LIVE_MODEL: "local-test" };
  expect(() => providers({ ...config, TCU_LIVE_CHAT_URL: "https://example.com" })).toThrow(/API_KEY/);
  const p = providers({ ...config, TCU_LIVE_CHAT_URL: url + "/v1/chat/completions" });
  expect(await p.remote!(input, signal)).toEqual({ index: 1 });
  expect(requests[0].req.headers.authorization).toBeUndefined();
  expect(requests[0].body.model).toBe("local-test");
});
