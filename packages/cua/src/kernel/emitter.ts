// Output channel and first-use documentation. Runs inside the kernel.
import { readFileSync } from "node:fs";

/** The kernel's frozen `nodeRepl` global, as far as cua uses it. */
export interface NodeRepl {
  env: Record<string, string | undefined>;
  requestMeta: unknown;
  write(value: unknown, itemId?: string): unknown;
  emitImage(image: unknown): Promise<unknown>;
  rpc(service: string, request: unknown): Promise<unknown>;
}

export type DocTarget = "mac" | "linux" | "windows" | "no-cua";

/** Docs live in `packages/cua/docs/`, two levels above both `src/kernel/` and `dist/kernel/`. */
export function readDoc(name: string): string {
  return readFileSync(new URL(`../../docs/${name}.md`, import.meta.url), "utf8");
}

/** A browser as far as docs are concerned. */
export interface DocBrowser { browserId: string; documentation(): Promise<string> }

export interface EmitInput {
  /** String or JSON-able value written to `cua.state`. */
  state?: unknown;
  image?: Uint8Array;
  browser?: DocBrowser;
  /** false: write first-use docs only. */
  emit?: boolean;
}

/** Builds the core doc: core-<target> + confirmations policy + optional audio. */
export function coreDocumentation(nodeRepl: NodeRepl, target: DocTarget, read = readDoc): string {
  let text = `${read(`core-${target}`)}\n${read("confirmations")}`;
  if (nodeRepl.env.TCU_ENABLE_AUDIO === "1") text += `\n${read("audio")}`;
  return text;
}

export class Emitter {
  #chain: Promise<unknown> = Promise.resolve();
  #core: { text: string; meta: unknown } | null = null;
  #otherBrowserApisShown = false;
  #browserDocs = new Map<string, Promise<string>>();
  #shownBrowsers = new Map<string, { text: string; meta: unknown }>();

  constructor(readonly nodeRepl: NodeRepl, readonly target: DocTarget, readonly read = readDoc) {}

  get canWrite(): boolean {
    return typeof this.nodeRepl?.write === "function";
  }

  /** Cached `browser.documentation()` (one fetch per browser id). */
  browserDocumentation(browser: DocBrowser): Promise<string> {
    let p = this.#browserDocs.get(browser.browserId);
    if (!p) {
      p = browser.documentation();
      this.#browserDocs.set(browser.browserId, p);
      p.catch(() => this.#browserDocs.delete(browser.browserId));
    }
    return p;
  }

  /** Core docs (once) → browser docs (first time per browser) → state → image. Serialized. */
  emit(input: EmitInput = {}): Promise<void> {
    const run = async () => {
      if (!this.canWrite) return;
      if (!this.#core) {
        this.#core = { text: coreDocumentation(this.nodeRepl, this.target, this.read), meta: this.nodeRepl.requestMeta };
        await this.nodeRepl.write(this.#core.text, "cua.core");
      }
      if (input.browser && !this.#shownBrowsers.has(input.browser.browserId)) {
        const parts: string[] = [];
        if (!this.#otherBrowserApisShown) parts.push(this.read("other-browser-apis"));
        parts.push(await this.browserDocumentation(input.browser));
        this.#otherBrowserApisShown = true;
        const text = parts.join("\n\n");
        this.#shownBrowsers.set(input.browser.browserId, { text, meta: this.nodeRepl.requestMeta });
        await this.nodeRepl.write(text, `cua.browser.${input.browser.browserId}`);
      }
      if (input.emit === false) return;
      if (input.state !== undefined) {
        await this.nodeRepl.write(typeof input.state === "string" ? input.state : JSON.stringify(input.state), "cua.state");
      }
      if (input.image) await this.nodeRepl.emitImage(input.image);
    };
    const p = this.#chain.then(run, run);
    this.#chain = p.catch(() => {});
    return p;
  }

  /** Re-emit every doc already shown, except ones written during this same request (after context compaction). */
  rewrite(): Promise<void> {
    const run = async () => {
      if (!this.canWrite) return;
      const meta = this.nodeRepl.requestMeta;
      if (!this.#core || this.#core.meta !== meta) {
        this.#core = { text: coreDocumentation(this.nodeRepl, this.target, this.read), meta };
        await this.nodeRepl.write(this.#core.text, "cua.core");
      }
      for (const [id, doc] of this.#shownBrowsers) {
        if (doc.meta === meta) continue;
        doc.meta = meta;
        await this.nodeRepl.write(doc.text, `cua.browser.${id}`);
      }
    };
    const p = this.#chain.then(run, run);
    this.#chain = p.catch(() => {});
    return p;
  }
}
