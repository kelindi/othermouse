// Turns one `js` call into an ES module source: binding analysis with acorn, the `@prev`
// prelude that carries earlier bindings, var-commit markers for partial persistence, and the export epilogue.
// Pure: no vm, no I/O, so it is unit-testable on its own.
import { parse } from "acorn";

export type Kind = "const" | "let" | "var" | "function" | "class";

export interface CellPlan {
  source: string;
  /** Every binding the module exports, with the kind it should have when carried into the next cell. */
  bindings: Map<string, Kind>;
  /** Names that came in through the `@prev` prelude (always initialized). */
  carried: Set<string>;
  warnings: string[];
}

/** Thrown for constructs we refuse before evaluation; `kind` becomes the exec's error_kind. */
export class CellError extends Error {
  constructor(message: string, readonly kind: string, name = "Error") {
    super(message);
    this.name = name;
  }
}

type Node = any;
interface Edit { at: number; end: number; text: string }

export const staticImportMessage = (spec: string) =>
  `Top-level static import "${spec}" is not supported in node_repl. Use await import("${spec}") instead.`;

function patternNames(p: Node, out: string[]): string[] {
  if (!p) return out;
  switch (p.type) {
    case "Identifier": out.push(p.name); break;
    case "ObjectPattern": for (const prop of p.properties) patternNames(prop.type === "RestElement" ? prop.argument : prop.value, out); break;
    case "ArrayPattern": for (const el of p.elements) patternNames(el, out); break;
    case "RestElement": patternNames(p.argument, out); break;
    case "AssignmentPattern": patternNames(p.left, out); break;
  }
  return out;
}

/** Visit every node; `enterFunctions:false` stops at function and class boundaries. */
function walk(node: Node, visit: (n: Node) => void, enterFunctions: boolean): void {
  if (!node || typeof node.type !== "string") return;
  visit(node);
  if (!enterFunctions && /Function|Class/.test(node.type)) return;
  for (const key in node) {
    if (key === "type" || key === "start" || key === "end") continue;
    const v = node[key];
    if (Array.isArray(v)) for (const c of v) walk(c, visit, enterFunctions);
    else if (v && typeof v.type === "string") walk(v, visit, enterFunctions);
  }
}

export function planCell(code: string, prev: ReadonlyMap<string, Kind>, opts: { key: string; banner?: string }): CellPlan {
  const ast = parse(code, { ecmaVersion: "latest", sourceType: "module", allowHashBang: true }) as Node;
  const declared = new Map<string, Kind>();
  const edits: Edit[] = [];
  const commit = (names: string[], init: Node) => {
    // `var a = f()` → `var a = K.c(["a"], f())`: f() runs first, then the name is marked committed.
    edits.push({ at: init.start, end: init.start, text: `${opts.key}.c(${JSON.stringify(names)}, ` });
    edits.push({ at: init.end, end: init.end, text: ")" });
  };

  for (let stmt of ast.body) {
    if (stmt.type === "ImportDeclaration" || stmt.type === "ExportAllDeclaration" || (stmt.type === "ExportNamedDeclaration" && stmt.source)) {
      throw new CellError(staticImportMessage(stmt.source.value), "import_error", "SyntaxError");
    }
    if (stmt.type === "ExportNamedDeclaration" && stmt.declaration) {
      edits.push({ at: stmt.start, end: stmt.declaration.start, text: "" }); // the export epilogue covers it
      stmt = stmt.declaration;
    }
    if (stmt.type === "VariableDeclaration" && stmt.kind !== "var") {
      for (const d of stmt.declarations) for (const n of patternNames(d.id, [])) declared.set(n, stmt.kind);
    } else if (stmt.type === "FunctionDeclaration") {
      declared.set(stmt.id.name, "function");
    } else if (stmt.type === "ClassDeclaration") {
      declared.set(stmt.id.name, "class");
    }
    // `var` anywhere outside functions is module-scoped, including inside blocks and for-heads.
    walk(stmt, (n) => {
      if (n.type !== "VariableDeclaration" || n.kind !== "var") return;
      for (const d of n.declarations) {
        const names = patternNames(d.id, []);
        for (const name of names) if (!declared.has(name)) declared.set(name, "var");
        if (d.init) commit(names, d.init);
      }
    }, false);
  }

  // Names written anywhere in the cell (this ignores shadowing, so a local `x = …` inside a function
  // that declares its own `x` still flips a carried const to let; harmless apart from the warning).
  const assigned = new Set<string>();
  walk(ast, (n) => {
    if (n.type === "AssignmentExpression") patternNames(n.left, []).forEach((x) => assigned.add(x));
    else if (n.type === "UpdateExpression" && n.argument.type === "Identifier") assigned.add(n.argument.name);
    else if ((n.type === "ForInStatement" || n.type === "ForOfStatement") && n.left.type !== "VariableDeclaration") {
      patternNames(n.left, []).forEach((x) => assigned.add(x));
    }
  }, true);

  const warnings: string[] = [];
  const warn = (name: string) => warnings.push(`Warning: ${name} was declared with const; use let for reassignable variables.`);
  const bindings = new Map<string, Kind>();
  const carried = new Set<string>();
  const prelude: string[] = [];
  for (const [name, kind] of prev) {
    if (declared.has(name)) {
      if (kind === "const" && declared.get(name) === "const") warn(name);
      continue;
    }
    let k: Kind = kind === "function" ? "var" : kind === "class" ? "let" : kind;
    if (k === "const" && assigned.has(name)) {
      k = "let";
      warn(name);
    }
    prelude.push(`${k} ${name} = __prev.${name};`);
    bindings.set(name, k);
    carried.add(name);
  }
  for (const [name, kind] of declared) bindings.set(name, kind);

  let body = code;
  for (const e of edits.sort((a, b) => b.at - a.at || b.end - a.end)) body = body.slice(0, e.at) + e.text + body.slice(e.end);

  const parts: string[] = [];
  if (prelude.length) parts.push(`import * as __prev from "@prev";`, ...prelude);
  parts.push(`const ${opts.key} = import.meta.${opts.key};`);
  if (opts.banner !== undefined) parts.push(`await (async () => {\n${opts.banner}\n})();`, `${opts.key}.b();`);
  parts.push(body);
  if (bindings.size) parts.push(`;export { ${[...bindings.keys()].join(", ")} };`);
  return { source: parts.join("\n") + "\n", bindings, carried, warnings };
}
