// The untrusted kernel. Runs model code in one node:vm context, one ES module per
// call, and talks JSONL with the host over stdin/stdout. Everything privileged goes through nodeRepl.rpc.
import vm from "node:vm";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";
import util from "node:util";
import { randomBytes } from "node:crypto";
import { builtinModules, createRequire } from "node:module";
import { AsyncLocalStorage } from "node:async_hooks";
import { fileURLToPath, pathToFileURL } from "node:url";
import { planCell, CellError, type Kind } from "./cell.js";

const env = process.env;
const cwd = env.TCU_KERNEL_CWD || process.cwd();
const banner = env.TCU_KERNEL_BANNER ?? 'await import("@tcu/cua/globals");';
const kernelEnv = Object.freeze(JSON.parse(env.TCU_KERNEL_ENV || "{}") as Record<string, string>);
const moduleDirs = (env.TCU_NODE_MODULE_DIRS ?? "").split(path.delimiter).filter(Boolean).map(baseOf);
const addedDirs: string[] = [];
const KEY = `__tcu_${randomBytes(4).toString("hex")}`;
delete env.TCU_KERNEL_BANNER;

function baseOf(dir: string): string {
  return path.basename(dir) === "node_modules" ? path.dirname(dir) : dir;
}

// ---------- wire ----------

function send(msg: unknown): void {
  process.stdout.write(JSON.stringify(msg) + "\n");
}
process.stdout.on("error", () => process.exit(0)); // EPIPE: host is gone

// ---------- exec state ----------

interface Tracked { promise: Promise<unknown>; observed: boolean; rejected: boolean; error?: unknown }
interface ExecState { id: string; requestMeta: unknown; pending: Set<Tracked>; seq: number }

const als = new AsyncLocalStorage<ExecState>();
let active: ExecState | null = null;
const waiting = new Map<string, { resolve(v: any): void; reject(e: unknown): void }>();

function current(): ExecState {
  const s = als.getStore();
  if (!s || s !== active) throw new Error("node_repl exec context not found");
  return s;
}

function request(state: ExecState, prefix: string, msg: Record<string, unknown>): Promise<any> {
  const id = `${state.id}.${prefix}${++state.seq}`;
  return new Promise((resolve, reject) => {
    waiting.set(id, { resolve, reject });
    send({ ...msg, id, exec_id: state.id });
  });
}

/** A promise that records whether model code ever looked at it (then/catch/finally/await). */
class TrackedPromise<T> extends Promise<T> {
  static get [Symbol.species]() {
    return Promise;
  }
  entry!: Tracked;
  override then<A = T, B = never>(ok?: ((v: T) => A | PromiseLike<A>) | null, bad?: ((e: any) => B | PromiseLike<B>) | null): Promise<A | B> {
    if (this.entry) this.entry.observed = true;
    return super.then(ok, bad);
  }
}

function track<T>(state: ExecState, inner: Promise<T>): Promise<T> {
  const entry: Tracked = { promise: inner, observed: false, rejected: false };
  inner.then(undefined, (e) => {
    entry.rejected = true;
    entry.error = e;
  });
  state.pending.add(entry);
  const p = new TrackedPromise<T>((res, rej) => inner.then(res, rej));
  Promise.prototype.then.call(p, undefined, () => {}); // keep Node's unhandled-rejection hook quiet
  p.entry = entry;
  return p;
}

/** Await everything the exec started; fail on the first rejection nobody observed. */
async function drain(state: ExecState): Promise<void> {
  const seen = new Set<Tracked>();
  for (;;) {
    const fresh = [...state.pending].filter((t) => !seen.has(t));
    if (!fresh.length) break;
    fresh.forEach((t) => seen.add(t));
    await Promise.allSettled(fresh.map((t) => t.promise));
  }
  for (const t of seen) if (t.rejected && !t.observed) throw withKind(t.error, "unhandled_rejection");
}

function withKind(e: unknown, kind: string): unknown {
  try {
    if (e && typeof e === "object") (e as any).kind = kind;
  } catch {}
  return e;
}

// ---------- the vm context ----------

const context = vm.createContext({}, { codeGeneration: { strings: false, wasm: false }, name: "tcu" });
const ctxGlobal = vm.runInContext("globalThis", context) as Record<string, unknown>;
const ctxParse = vm.runInContext("JSON.parse", context) as (s: string) => any;
const CtxError = vm.runInContext("Error", context) as ErrorConstructor;

function format(args: unknown[]): string {
  return args.map((a) => (typeof a === "string" ? a : util.inspect(a, { depth: 4, colors: false }))).join(" ");
}

function consoleMethod(stream: "stdout" | "stderr") {
  return (...args: unknown[]) => {
    const s = als.getStore();
    if (s && s === active) send({ type: "write", exec_id: s.id, kind: "console", text: format(args), item_id: null });
    else process.stderr.write(format(args) + "\n"); // late output never lands in another call's result
    void stream;
  };
}
const ctxConsole = Object.freeze({
  log: consoleMethod("stdout"), info: consoleMethod("stdout"), debug: consoleMethod("stdout"),
  warn: consoleMethod("stderr"), error: consoleMethod("stderr"), trace: consoleMethod("stderr"),
  dir: (v: unknown) => consoleMethod("stdout")(v),
});

const imageMime = (b: Uint8Array): string | null => {
  if (b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4e && b[3] === 0x47) return "image/png";
  if (b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff) return "image/jpeg";
  if (String.fromCharCode(...b.subarray(0, 4)) === "RIFF" && String.fromCharCode(...b.subarray(8, 12)) === "WEBP") return "image/webp";
  return null;
};
const byteLengthGetter = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, "byteLength")!.get!;
/** Realm-safe byte extraction: `instanceof` fails for values created inside the vm context. */
function asBytes(x: unknown): Buffer | null {
  if (ArrayBuffer.isView(x)) return Buffer.from(x.buffer, x.byteOffset, x.byteLength);
  try {
    Reflect.apply(byteLengthGetter, x, []);
    return Buffer.from(x as ArrayBuffer);
  } catch {
    return null;
  }
}
function dataUrl(bytes: Buffer, mime?: string): string {
  const type = mime ?? imageMime(bytes);
  if (!type) throw new Error("nodeRepl.emitImage could not recognize the image bytes (expected PNG, JPEG or WebP)");
  return `data:${type};base64,${bytes.toString("base64")}`;
}
async function toImageUrl(x: unknown): Promise<string> {
  x = await x;
  if (typeof x === "string" || (x && typeof x === "object" && typeof (x as URL).href === "string" && typeof (x as URL).protocol === "string")) {
    const s = String(x);
    if (s.startsWith("data:")) return s;
    if (s.startsWith("file:")) return dataUrl(await fs.promises.readFile(fileURLToPath(s)));
    throw new Error("nodeRepl.emitImage expects a data: URL, a file: URL, image bytes, or {bytes, mimeType}");
  }
  const bytes = asBytes(x);
  if (bytes) return dataUrl(bytes);
  if (x && typeof x === "object") {
    const extra = Object.keys(x).filter((k) => k !== "bytes" && k !== "mimeType");
    if (extra.length) throw new Error(`nodeRepl.emitImage received unsupported keys: ${extra.join(", ")}`);
    const b = asBytes((x as any).bytes);
    if (b) return dataUrl(b, typeof (x as any).mimeType === "string" ? (x as any).mimeType : undefined);
  }
  throw new Error("nodeRepl.emitImage expects a data: URL, a file: URL, image bytes, or {bytes, mimeType}");
}

const nodeRepl = Object.freeze({
  cwd,
  homeDir: os.homedir(),
  tmpDir: os.tmpdir(),
  env: kernelEnv,
  get requestMeta(): unknown {
    const s = als.getStore();
    return s && s === active ? s.requestMeta : null;
  },
  write(value: unknown, itemId?: string): void {
    const s = current();
    const text = typeof value === "string" ? value : util.inspect(value, { depth: 4, colors: false });
    send({ type: "write", exec_id: s.id, kind: "write", text, item_id: typeof itemId === "string" ? itemId : null });
  },
  emitImage(image: unknown): Promise<void> {
    const s = current();
    return track(s, toImageUrl(image).then((image_url) => request(s, "i", { type: "emit_image", image_url })).then(() => undefined));
  },
  rpc(service: string, req: unknown): Promise<unknown> {
    const s = current();
    let json: string | undefined;
    try {
      json = JSON.stringify(req);
    } catch {}
    if (typeof service !== "string" || json === undefined) {
      return track(s, Promise.reject(new TypeError("nodeRepl.rpc needs a service name and a JSON-serializable request")));
    }
    return track(s, request(s, "r", { type: "rpc", service, request: JSON.parse(json) }));
  },
});

Object.assign(ctxGlobal, {
  global: ctxGlobal, Buffer, URL, URLSearchParams, TextEncoder, TextDecoder, AbortController, AbortSignal,
  structuredClone, fetch, Headers, Request, Response, performance, crypto: globalThis.crypto,
  setTimeout, clearTimeout, setInterval, clearInterval, setImmediate, clearImmediate, queueMicrotask, atob, btoa,
});
for (const [name, value] of [["console", ctxConsole], ["nodeRepl", nodeRepl], ["tmpDir", os.tmpdir()]] as const) {
  Object.defineProperty(ctxGlobal, name, { value, writable: false, configurable: false, enumerable: false });
}

// ---------- modules ----------

const builtins = new Set(builtinModules);
const cache = new Map<string, vm.Module>(); // realpath or "node:x" → module
const localFiles = new Set<string>(); // path-specifier imports from cells: re-read every cell
const modulePath = new WeakMap<vm.Module, string>();

const importError = (message: string) => withKind(new CtxError(message), "import_error");

async function mainRealmModule(key: string, spec: string): Promise<vm.Module> {
  const ns = await import(spec);
  const names = Object.keys(ns);
  const mod = new vm.SyntheticModule(names, function () {
    for (const n of names) this.setExport(n, ns[n]);
  }, { context, identifier: key });
  cache.set(key, mod);
  return mod;
}

function nearestType(file: string): string | undefined {
  for (let dir = path.dirname(file); ; dir = path.dirname(dir)) {
    try {
      return JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8")).type ?? "commonjs";
    } catch {}
    if (dir === path.dirname(dir)) return undefined;
  }
}

function resolveBare(spec: string, referrer: string | null): string {
  const bases = referrer ? [referrer] : [];
  for (const b of [...moduleDirs, ...addedDirs, cwd]) bases.push(path.join(b, "__tcu__.cjs"));
  for (const b of bases) {
    try {
      // Require-style resolution, so packages whose exports only offer an "import" condition
      // will not resolve; add an ESM resolver if one shows up in practice.
      return createRequire(b).resolve(spec);
    } catch {}
  }
  throw importError(`Cannot find package "${spec}". Add its node_modules directory or install it in ${cwd}.`);
}

async function loadSpecifier(spec: string, referrer: string | null): Promise<vm.Module> {
  if (spec === "process" || spec === "node:process") throw importError(`Importing module "process" is not allowed in node_repl`);
  if (spec.startsWith("node:") || builtins.has(spec)) {
    const key = spec.startsWith("node:") ? spec : `node:${spec}`;
    return cache.get(key) ?? mainRealmModule(key, key);
  }
  const isPath = spec.startsWith("./") || spec.startsWith("../") || spec.startsWith("/") || spec.startsWith("file:");
  if (!isPath) return loadFile(resolveBare(spec, referrer), false);
  const file = spec.startsWith("file:") ? fileURLToPath(spec) : path.resolve(referrer ? path.dirname(referrer) : cwd, spec);
  let stat: fs.Stats;
  try {
    stat = fs.statSync(file);
  } catch {
    throw importError(`Cannot find module "${spec}"`);
  }
  if (!stat.isFile()) throw importError(`Cannot import "${spec}": only .js and .mjs files can be imported by path`);
  if (!referrer && !/\.m?js$/.test(file)) throw importError(`Cannot import "${spec}": only .js and .mjs files can be imported by path`);
  return loadFile(file, !referrer);
}

async function loadFile(file: string, local: boolean): Promise<vm.Module> {
  const real = fs.realpathSync(file);
  const hit = cache.get(real);
  if (hit) return hit;
  const url = pathToFileURL(real).href;
  let mod: vm.Module;
  if (real.endsWith(".json")) {
    const value = ctxParse(fs.readFileSync(real, "utf8"));
    mod = new vm.SyntheticModule(["default"], function () {
      this.setExport("default", value);
    }, { context, identifier: url });
  } else if (real.endsWith(".mjs") || (real.endsWith(".js") && nearestType(real) === "module")) {
    mod = new vm.SourceTextModule(fs.readFileSync(real, "utf8"), {
      context,
      identifier: url,
      initializeImportMeta(meta: any) {
        meta.url = url;
        meta.filename = real;
        meta.dirname = path.dirname(real);
        meta.main = false;
        meta.resolve = (s: string) => pathToFileURL(resolveBare(s, real)).href;
      },
      importModuleDynamically: ((s: string) => dynamicImport(s, real)) as any,
    });
  } else {
    return mainRealmModule(real, url); // CJS, .node, builtins: loaded natively in the main realm
  }
  modulePath.set(mod, real);
  cache.set(real, mod);
  if (local) localFiles.add(real);
  return mod;
}

const linker = (spec: string, ref: vm.Module) => loadSpecifier(spec, modulePath.get(ref) ?? null);

async function ready(mod: vm.Module): Promise<vm.Module> {
  if (mod.status === "unlinked") await mod.link(linker);
  if (mod.status === "linked") await mod.evaluate();
  if (mod.status === "errored") throw mod.error;
  return mod;
}

async function dynamicImport(spec: string, referrer: string | null): Promise<vm.Module> {
  return ready(await loadSpecifier(spec, referrer));
}

// ---------- cells ----------

interface Binding { kind: Kind; value: unknown }
let prev = new Map<string, Binding>();
let bannerDone = banner.trim() === "";
let cellNo = 0;

function v8SyntaxError(code: string): unknown {
  try {
    new vm.SourceTextModule(code, { context });
  } catch (e) {
    return withKind(e, "syntax_error");
  }
  return null;
}

async function runCell(code: string): Promise<void> {
  for (const f of localFiles) cache.delete(f);
  localFiles.clear();
  let plan;
  try {
    plan = planCell(code, new Map([...prev].map(([k, b]) => [k, b.kind])), { key: KEY, banner: bannerDone ? undefined : banner });
  } catch (e) {
    if (e instanceof CellError) throw withKind(new CtxError(e.message), e.kind);
    throw v8SyntaxError(code) ?? withKind(new SyntaxError((e as Error).message), "syntax_error");
  }
  for (const w of plan.warnings) ctxConsole.log(w);

  const marked = new Set<string>();
  const snapshot = prev;
  const mod = new vm.SourceTextModule(plan.source, {
    context,
    identifier: path.join(cwd, `.tcu_cell_${++cellNo}.mjs`),
    initializeImportMeta(meta: any) {
      meta[KEY] = {
        c: (names: string[], v: unknown) => (names.forEach((n) => marked.add(n)), v),
        b: () => (bannerDone = true),
      };
      meta.url = pathToFileURL(path.join(cwd, `.tcu_cell_${cellNo}.mjs`)).href;
      meta.filename = fileURLToPath(meta.url);
      meta.dirname = cwd;
      meta.main = true;
    },
    importModuleDynamically: ((s: string) => dynamicImport(s, null)) as any,
  });
  await mod.link(async (spec) => {
    if (spec !== "@prev") throw importError(`Top-level static import "${spec}" is not supported in node_repl. Use await import("${spec}") instead.`);
    const names = [...snapshot.keys()];
    const m = new vm.SyntheticModule(names, function () {
      for (const n of names) this.setExport(n, snapshot.get(n)!.value);
    }, { context, identifier: "@prev" });
    return m;
  });

  let failure: unknown;
  let failed = false;
  try {
    await mod.evaluate();
  } catch (e) {
    failed = true;
    failure = e;
  }
  // Partial persistence: keep what definitely initialized. Lexical bindings still in the TDZ throw
  // when read from the namespace; vars count if their commit marker fired or they hold a value.
  const ns = mod.namespace as Record<string, unknown>;
  const next = new Map(prev);
  for (const [name, kind] of plan.bindings) {
    let value: unknown;
    try {
      value = ns[name];
    } catch {
      continue;
    }
    if (failed && kind === "var" && !plan.carried.has(name) && !marked.has(name) && value === undefined) continue;
    next.set(name, { kind, value });
  }
  prev = next;
  if (failed) throw failure;
}

function errorKind(e: any): string {
  if (e && typeof e === "object" && typeof e.kind === "string") return e.kind;
  if (e?.code === "ERR_MODULE_NOT_FOUND") return "import_error";
  switch (e?.name) {
    case "SyntaxError": return "syntax_error";
    case "ReferenceError": return "reference_error";
    case "TypeError": return "type_error";
  }
  return "unknown";
}

function errorText(e: unknown): string {
  if (util.types.isNativeError(e) || (e && typeof e === "object" && typeof (e as Error).message === "string")) return (e as Error).message;
  return String(e);
}

function deepFreeze<T>(v: T): T {
  if (v && typeof v === "object") {
    Object.values(v).forEach(deepFreeze);
    Object.freeze(v);
  }
  return v;
}

async function handleExec(msg: { id: string; code: string; request_meta?: unknown }): Promise<void> {
  const state: ExecState = { id: msg.id, requestMeta: deepFreeze(msg.request_meta ?? null), pending: new Set(), seq: 0 };
  active = state;
  const started = performance.now();
  let error: unknown;
  let failed = false;
  try {
    await als.run(state, () => runCell(msg.code));
  } catch (e) {
    failed = true;
    error = e;
  }
  try {
    await drain(state);
  } catch (e) {
    if (!failed) {
      failed = true;
      error = e;
    }
  }
  send({ type: "submitted_code_complete", exec_id: state.id, execution_duration_ms: Math.round(performance.now() - started) });
  active = null;
  send(failed
    ? { type: "exec_result", id: state.id, ok: false, error: errorText(error), error_kind: errorKind(error) }
    : { type: "exec_result", id: state.id, ok: true });
}

// ---------- process ----------

function fatal(kind: "uncaught_exception" | "unhandled_rejection", e: unknown): void {
  const error = `node_repl kernel ${kind}: ${errorText(e)}; kernel reset. Catch or handle async errors (including Promise rejections and EventEmitter 'error' events) to avoid kernel termination.`;
  process.stdout.write(JSON.stringify({ type: "exec_result", id: active?.id ?? null, ok: false, error, error_kind: kind, fatal: true }) + "\n", () => process.exit(1));
}
process.on("uncaughtException", (e) => fatal("uncaught_exception", e));
process.on("unhandledRejection", (e) => fatal("unhandled_rejection", e));

let queue: Promise<void> = Promise.resolve();
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = ctxParse(line);
  if (msg.type === "exec") {
    queue = queue.then(() => handleExec(msg));
  } else if (msg.type === "rpc_result" || msg.type === "emit_result") {
    const w = waiting.get(msg.id);
    if (!w) return;
    waiting.delete(msg.id);
    if (msg.ok) w.resolve(msg.value ?? null);
    else w.reject(withKind(new CtxError(String(msg.error ?? "rpc failed")), msg.error_kind ?? "unknown"));
  } else if (msg.type === "add_node_module_dir" && typeof msg.path === "string") {
    addedDirs.push(baseOf(msg.path));
  }
});
rl.on("close", () => process.exit(0));
send({ type: "ready", node: process.version });
