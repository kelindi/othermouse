// URL shortening for the AX text: the URL is parsed
// RFC 3986-style with invalid characters percent-encoded and non-ASCII hosts converted to punycode, then an
// exact-case "http:"/"https:" scheme, a leading "//" and one leading "www." are removed. Unparseable URLs and
// data: URLs yield undefined (the label is omitted).

import { domainToASCII } from "node:url";

const HEX = /^[0-9A-Fa-f]{2}$/;
// Characters allowed verbatim per component (besides ALPHA / DIGIT and valid %XX escapes).
const PATH_OK = new Set("-._~!$&'()*+,;=:@/");
const QUERY_OK = new Set("-._~!$&'()*+,;=:@/?");
const USER_OK = new Set("-._~!$&'()*+,;=:");
const HOST_OK = /^[A-Za-z0-9\-._~!$&'()*+,;=%]*$/;

function encode(s: string, ok: Set<string>): string {
  let out = "";
  for (let i = 0; i < s.length; i++) {
    const c = s[i]!;
    if (/[A-Za-z0-9]/.test(c) || ok.has(c)) out += c;
    else if (c === "%" && HEX.test(s.slice(i + 1, i + 3))) out += c;
    else {
      const cp = s.codePointAt(i)!;
      const ch = String.fromCodePoint(cp);
      if (ch.length === 2) i++;
      for (const b of new TextEncoder().encode(ch)) out += "%" + b.toString(16).toUpperCase().padStart(2, "0");
    }
  }
  return out;
}

function host(h: string): string | undefined {
  if (h.startsWith("[")) return /^\[[0-9A-Fa-f:.]+\]$/.test(h) ? h : undefined;
  if (/[^\x00-\x7f]/.test(h)) {
    const a = domainToASCII(h);
    return a === "" ? undefined : a;
  }
  return HOST_OK.test(h) ? h : undefined;
}

/** Swift-Foundation-like absolute URL normalisation; undefined when it would not parse. */
export function normalizeURL(raw: string): string | undefined {
  const m = /^([A-Za-z][A-Za-z0-9+.-]*):/.exec(raw);
  if (!m) return undefined;
  const scheme = m[1]!;
  let rest = raw.slice(scheme.length + 1);
  let out = scheme + ":";
  if (rest.startsWith("//")) {
    rest = rest.slice(2);
    const end = rest.search(/[/?#]/);
    const authority = end < 0 ? rest : rest.slice(0, end);
    rest = end < 0 ? "" : rest.slice(end);
    const at = authority.lastIndexOf("@");
    const user = at < 0 ? undefined : authority.slice(0, at);
    let hp = at < 0 ? authority : authority.slice(at + 1);
    let port: string | undefined;
    const pm = /:([^:\]]*)$/.exec(hp);
    if (pm) {
      port = pm[1]!;
      hp = hp.slice(0, pm.index);
      if (!/^[0-9]*$/.test(port)) return undefined;
    }
    const h = host(hp);
    if (h === undefined) return undefined;
    out += "//" + (user === undefined ? "" : encode(user, USER_OK) + "@") + h + (port === undefined ? "" : ":" + port);
  }
  const hashAt = rest.indexOf("#");
  const frag = hashAt < 0 ? undefined : rest.slice(hashAt + 1);
  if (hashAt >= 0) rest = rest.slice(0, hashAt);
  const qAt = rest.indexOf("?");
  const query = qAt < 0 ? undefined : rest.slice(qAt + 1);
  const path = qAt < 0 ? rest : rest.slice(0, qAt);
  out += encode(path, PATH_OK);
  if (query !== undefined) out += "?" + encode(query, QUERY_OK);
  if (frag !== undefined) out += "#" + encode(frag, QUERY_OK);
  return out;
}

export function shortenURL(raw: string): string | undefined {
  const m = /^([A-Za-z][A-Za-z0-9+.-]*):/.exec(raw);
  if (m && m[1]!.toLowerCase() === "data") return undefined;
  let s = normalizeURL(raw);
  if (s === undefined) return undefined;
  if (s.startsWith("https:")) s = s.slice(6);
  else if (s.startsWith("http:")) s = s.slice(5);
  else return s;
  if (s.startsWith("//")) s = s.slice(2);
  if (s.startsWith("www.")) s = s.slice(4);
  return s;
}
