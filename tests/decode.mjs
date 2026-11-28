#!/usr/bin/env node
// tests/decode.mjs -- prove the mirror-tag encoding is invertible.
//
// This is a HARNESS-SIDE oracle, deliberately independent of irelay.sh and
// irelay.bat: it re-derives every success row's CANON straight from docs/SPEC.md
// (§引用解析, §中转 tag, §环境变量) and docs/irelay-design.md (§4.3, §4.4,
// §5.1-§5.3), then checks three things:
//
//   1. the MIRROR line the tool printed ends in the escape of that CANON
//      (exact when the untruncated encoding fits in 128 chars);
//   2. decoding the printed tag with the inverse of the documented escape
//      (__ _s _c _b _e _a, longest token first) reconstructs the CANON -- an
//      exact string for an untruncated row, and a >=12-hex-char prefix for a
//      row whose digest tail was truncated (design §5.3, IS-5 exception);
//   3. the mapping is injective: the mandated collision pair a_b/c vs a/b_c
//      yields two different tags, and over the whole corpus distinct CANON
//      values never share a tag and one CANON never maps to two tags.
//
// Rows whose expectation is a controlled failure are skipped. Any violation
// prints a line the harness gate can grep and exits non-zero.
//
// No external dependencies. Reads tests/cases.tsv with the same cell grammar
// as tests/run.mjs (LF-only tabs, cells -, \n, \t and \\; argv/env are
// space-separated). The reference model here follows the SAME documented rules
// as the implementations but is written from the prose, not copied from them.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const CASES_FILE = path.join(HERE, 'cases.tsv');
const COLUMNS = ['id', 'impl', 'argv', 'env', 'expect_exit', 'expect_stdout', 'expect_stderr', 'expect_log'];

// ---- fixture parsing (same grammar as tests/run.mjs) ----------------------

export function unescapeCell(raw) {
  if (raw === '-') return '';
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const c = raw[i];
    if (c !== '\\') {
      out += c;
      continue;
    }
    const n = raw[i + 1];
    if (n === 'n') {
      out += '\n';
      i++;
    } else if (n === 't') {
      out += '\t';
      i++;
    } else if (n === '\\') {
      out += '\\';
      i++;
    } else {
      throw new Error(`unknown escape sequence \\${n === undefined ? '<eof>' : n} in cell ${JSON.stringify(raw)}`);
    }
  }
  return out;
}

function splitList(cell) {
  const text = unescapeCell(cell);
  if (text === '') return [];
  return text.split(' ').filter((part) => part !== '');
}

function parseEnv(cell) {
  const env = {};
  for (const item of splitList(cell)) {
    const eq = item.indexOf('=');
    if (eq <= 0) throw new Error(`invalid env entry ${JSON.stringify(item)}`);
    env[item.slice(0, eq)] = item.slice(eq + 1);
  }
  return env;
}

export function loadCases(file = CASES_FILE) {
  const buf = fs.readFileSync(file);
  if (buf.includes(0x0d)) throw new Error(`${file} contains a 0x0D byte (must be LF-only)`);
  let text = buf.toString('utf8');
  if (text.charCodeAt(0) === 0xfeff) text = text.slice(1);
  const rows = [];
  let header = false;
  for (const line of text.split('\n')) {
    if (line === '') continue;
    const cols = line.split('\t');
    if (!header) {
      header = true;
      if (cols.length === COLUMNS.length && COLUMNS.every((name, i) => cols[i] === name)) continue;
    }
    if (cols.length !== COLUMNS.length) throw new Error(`bad column count in ${file}: ${JSON.stringify(line.slice(0, 40))}`);
    rows.push({
      id: cols[0],
      impl: cols[1],
      argv: splitList(cols[2]),
      env: parseEnv(cols[3]),
      expectExit: Number(cols[4]),
      expectStdout: unescapeCell(cols[5]),
      expectStderr: unescapeCell(cols[6]),
      expectLog: unescapeCell(cols[7]),
    });
  }
  return rows;
}

// ---- documented reference model ------------------------------------------

function lowerAscii(s) {
  let out = '';
  for (const ch of s) {
    const c = ch.charCodeAt(0);
    out += c >= 65 && c <= 90 ? String.fromCharCode(c + 32) : ch;
  }
  return out;
}

function validHost(host) {
  if (host === '') return false;
  if (host.startsWith('.') || host.endsWith('.')) return false;
  for (const label of host.split('.')) {
    if (label === '') return false;
    if (!/^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$/.test(label)) return false;
  }
  return true;
}

function validDomain(domain) {
  if (domain === '') return false;
  if (domain.startsWith('[')) {
    const close = domain.indexOf(']');
    if (close < 0) return false;
    const inside = domain.slice(1, close);
    const after = domain.slice(close + 1);
    if (inside === '') return false;
    if (!/^[0-9A-Fa-f:]+$/.test(inside)) return false;
    if (!inside.includes(':')) return false;
    if (after === '') return true;
    if (!after.startsWith(':')) return false;
    const port = after.slice(1);
    return port !== '' && /^[0-9]+$/.test(port);
  }
  if (domain.includes(':')) {
    const idx = domain.lastIndexOf(':');
    const host = domain.slice(0, idx);
    const port = domain.slice(idx + 1);
    if (host === '' || host.includes(':')) return false;
    if (port === '' || !/^[0-9]+$/.test(port)) return false;
    return validHost(host);
  }
  return validHost(domain);
}

function validComponent(comp) {
  if (comp === '') return false;
  if (/[^a-z0-9._-]/.test(comp)) return false;
  if (/^[._-]/.test(comp) || /[._-]$/.test(comp)) return false;
  let rest = comp;
  while (rest !== '') {
    const m = /^[a-z0-9]+/.exec(rest);
    if (!m) return false;
    rest = rest.slice(m[0].length);
    if (rest === '') break;
    const sepM = /^[^a-z0-9]+/.exec(rest);
    if (!sepM) return false;
    const sep = sepM[0];
    rest = rest.slice(sep.length);
    const okSep = sep === '.' || sep === '_' || sep === '__' || /^-+$/.test(sep);
    if (!okSep) return false;
    if (rest === '') return false;
  }
  return true;
}

class InvalidRef extends Error {}

// parseRef implements docs/SPEC.md §引用解析 and design §4.1/§4.2/§4.4.
export function parseRef(ref) {
  if (ref.startsWith('-')) throw new InvalidRef(ref);
  if (ref === '') throw new InvalidRef(ref);
  // A bare 64-char lowercase hex string is an identifier, not a repo name.
  if (/^[a-f0-9]{64}$/.test(ref)) throw new InvalidRef(ref);

  let nameTag = ref;
  let digestHex = '';
  let hasDigest = false;
  if (ref.includes('@')) {
    const at = ref.indexOf('@');
    nameTag = ref.slice(0, at);
    const digest = ref.slice(at + 1);
    if (digest.includes('@')) throw new InvalidRef(ref);
    if (!digest.startsWith('sha256:')) throw new InvalidRef(ref);
    const hex = digest.slice('sha256:'.length);
    if (hex.length !== 64) throw new InvalidRef(ref);
    if (!/^[0-9A-Fa-f]{64}$/.test(hex)) throw new InvalidRef(ref);
    digestHex = lowerAscii(hex);
    hasDigest = true;
  }

  // NAME:TAG split uses the colon of the LAST path segment only, so a registry
  // port colon (registry:5000/ns/img) is never taken for a tag separator.
  const lastSlash = nameTag.lastIndexOf('/');
  const lastSegStart = lastSlash + 1;
  const colonInLast = nameTag.indexOf(':', lastSegStart);
  let name;
  let tag;
  if (colonInLast >= 0) {
    tag = nameTag.slice(colonInLast + 1);
    name = nameTag.slice(0, colonInLast);
    if (tag === '') throw new InvalidRef(ref);
  } else {
    name = nameTag;
    tag = 'latest';
  }

  // splitDockerDomain: no '/' => docker.io. With '/', the first element is the
  // domain when it contains '.' or ':', equals localhost, or is not all
  // lowercase (so Foo/bar is registry foo + bar, exactly like Docker.IO).
  let first = '';
  let rest = name;
  if (name.includes('/')) {
    const slash = name.indexOf('/');
    first = name.slice(0, slash);
    rest = name.slice(slash + 1);
  }
  let domain;
  let repoPath;
  if (first !== '') {
    let isDomain = first.includes('.') || first.includes(':') || first === 'localhost';
    if (!isDomain && lowerAscii(first) !== first) isDomain = true;
    if (isDomain) {
      domain = first;
      repoPath = rest;
    } else {
      domain = 'docker.io';
      repoPath = name;
    }
  } else {
    domain = 'docker.io';
    repoPath = name;
  }

  domain = lowerAscii(domain);
  if (domain === 'index.docker.io') domain = 'docker.io';
  if (!validDomain(domain)) throw new InvalidRef(ref);

  // library/ is injected ONLY for a single-segment path on docker.io.
  if (domain === 'docker.io' && !repoPath.includes('/') && repoPath !== '') {
    repoPath = 'library/' + repoPath;
  }

  if (repoPath === '') throw new InvalidRef(ref);
  if (/[A-Z]/.test(repoPath)) throw new InvalidRef(ref);
  if (repoPath.startsWith('/') || repoPath.endsWith('/') || repoPath.includes('//')) throw new InvalidRef(ref);
  for (const comp of repoPath.split('/')) {
    if (!validComponent(comp)) throw new InvalidRef(ref);
  }

  if (domain.length + 1 + repoPath.length > 255) throw new InvalidRef(ref);

  // Tag grammar [\w][\w.-]{0,127}; tags are case-sensitive so uppercase is fine.
  if (tag.length > 128) throw new InvalidRef(ref);
  if (!/^[A-Za-z0-9_]/.test(tag)) throw new InvalidRef(ref);
  if (/[^A-Za-z0-9_.-]/.test(tag)) throw new InvalidRef(ref);

  return { domain, path: repoPath, tag, digestHex, hasDigest };
}

function switchValue(env, name) {
  const raw = env[name] ?? '';
  if (raw === '' || raw === '0') return 0;
  if (raw === '1') return 1;
  throw new Error(`invalid ${name} value ${JSON.stringify(raw)} on a success row`);
}

// buildCanon implements design §4.3 + §5.4 CANON composition.
export function buildCanon(parsed, hostSwitch, digestSwitch) {
  const body = hostSwitch === 1
    ? `${parsed.domain}/${parsed.path}:${parsed.tag}`
    : `${parsed.path}:${parsed.tag}`;
  let canon = body;
  if (parsed.hasDigest && digestSwitch === 1) canon += `@sha256:${parsed.digestHex}`;
  return canon;
}

// escapeCanon implements design §5.1: a literal '_' always becomes '__' and is
// never re-read as the introducer of a following escape.
export function escapeCanon(s) {
  let out = '';
  for (const ch of s) {
    if (ch === '_') out += '__';
    else if (ch === '/') out += '_s';
    else if (ch === ':') out += '_c';
    else if (ch === '[') out += '_b';
    else if (ch === ']') out += '_e';
    else if (ch === '@') out += '_a';
    else out += ch;
  }
  return out;
}

// expectedTag applies design §5.3: <=128 keep; >128 only a digest-bearing row
// with the digest switch on may truncate from the hex tail, never below 12 hex.
export function expectedTag(canon, parsed, digestSwitch) {
  const esc = escapeCanon(canon);
  if (esc.length <= 128) return { tag: esc, truncated: false, escapedLen: esc.length };
  if (!(parsed.hasDigest && digestSwitch === 1)) {
    return { tag: null, truncated: false, escapedLen: esc.length, tooLong: esc.length };
  }
  const need = esc.length - 128;
  const hexLeft = parsed.digestHex.length - need;
  if (hexLeft < 12) return { tag: null, truncated: false, escapedLen: esc.length, tooLong: esc.length };
  return { tag: esc.slice(0, 128), truncated: true, escapedLen: esc.length, hexLeft, removed: need };
}

// decodeTag is the inverse of escapeCanon (§5.2). Longest token first: every
// escape is exactly two chars and begins with '_', so a '_' must be followed by
// one of '_ s c b e a'. A trailing or otherwise unmatched '_' is illegal.
export function decodeTag(tag) {
  let out = '';
  for (let i = 0; i < tag.length; i++) {
    const ch = tag[i];
    if (ch !== '_') {
      out += ch;
      continue;
    }
    const n = tag[i + 1];
    if (n === '_') out += '_';
    else if (n === 's') out += '/';
    else if (n === 'c') out += ':';
    else if (n === 'b') out += '[';
    else if (n === 'e') out += ']';
    else if (n === 'a') out += '@';
    else throw new Error(`illegal underscore at offset ${i} of tag ${JSON.stringify(tag)}`);
    i++;
  }
  return out;
}

// ---- verification --------------------------------------------------------

// parseSuccessStdout reads the frozen two-line success contract:
//   IMAGE=<canonical input ref>\nMIRROR=<REP:tag>\n
// exactly two LF-terminated lines in that order. Anything else is malformed.
function parseSuccessStdout(stdout) {
  if (!stdout.endsWith('\n')) throw new Error(`success stdout must end with a newline: ${JSON.stringify(stdout)}`);
  const lines = stdout.split('\n');
  // "A\nB\n" -> ['A', 'B', ''].
  if (lines.length !== 3 || lines[2] !== '') throw new Error(`expected exactly two stdout lines, got ${lines.length - 1}`);
  const [imageLine, mirrorLine] = lines;
  if (!imageLine.startsWith('IMAGE=')) throw new Error(`first stdout line does not start with IMAGE=: ${JSON.stringify(imageLine)}`);
  if (!mirrorLine.startsWith('MIRROR=')) throw new Error(`second stdout line does not start with MIRROR=: ${JSON.stringify(mirrorLine)}`);
  return { image: imageLine.slice('IMAGE='.length), mirror: mirrorLine.slice('MIRROR='.length) };
}

export function verify(rows) {
  const failures = [];
  const canonToTag = new Map();
  const tagToCanon = new Map();
  let decoded = 0;
  let truncated = 0;

  for (const row of rows) {
    if (row.expectExit !== 0) continue;
    // Only push/pull carry the IMAGE/MIRROR two-line contract; --check success
    // rows print OK and carry no CANON, so they are outside this oracle.
    if (row.argv[0] !== 'push' && row.argv[0] !== 'pull') continue;
    try {
      const sub = row.argv[0];
      const ref = row.argv[1];
      if (ref === undefined) throw new Error('success row has no REF argument');
      const parsed = parseRef(ref);
      const hostSwitch = switchValue(row.env, 'DOCKER_MIRROR_TAG_INCLUDE_HOST');
      const digestSwitch = switchValue(row.env, 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST');
      const canon = buildCanon(parsed, hostSwitch, digestSwitch);
      const model = expectedTag(canon, parsed, digestSwitch);
      if (model.tag === null) throw new Error(`model says REF ${JSON.stringify(ref)} is tag-too-long (${model.tooLong} > 128) but the row expects success`);
      const { image, mirror } = parseSuccessStdout(row.expectStdout);
      const tag = mirror.slice(mirror.lastIndexOf(':') + 1);

      // IMAGE is the canonical INPUT reference. A digest the input carried is
      // always appended, regardless of DOCKER_MIRROR_TAG_INCLUDE_DIGEST (which
      // only decides whether it enters CANON, hence the MIRROR tag body).
      const modelImage = parsed.hasDigest
        ? `${parsed.domain}/${parsed.path}:${parsed.tag}@sha256:${parsed.digestHex}`
        : `${parsed.domain}/${parsed.path}:${parsed.tag}`;
      if (image !== modelImage) {
        throw new Error(`printed IMAGE ${JSON.stringify(image)} != modelled ${JSON.stringify(modelImage)} (REF ${JSON.stringify(ref)})`);
      }

      if (tag !== model.tag) {
        throw new Error(`printed tag ${JSON.stringify(tag)} != modelled escape ${JSON.stringify(model.tag)} (CANON ${JSON.stringify(canon)}, encoded len ${model.escapedLen})`);
      }
      const back = decodeTag(tag);
      if (!model.truncated) {
        if (back !== canon) throw new Error(`decode(tag) ${JSON.stringify(back)} != CANON ${JSON.stringify(canon)}`);
      } else {
        truncated++;
        if (!canon.startsWith(back)) throw new Error(`truncated decode ${JSON.stringify(back)} is not a prefix of CANON ${JSON.stringify(canon)}`);
        const removed = canon.length - back.length;
        if (removed !== model.removed) throw new Error(`truncation removed ${removed} chars, model says ${model.removed}`);
        const tail = canon.slice(back.length);
        if (!/^[0-9a-f]*$/.test(tail)) throw new Error(`truncation dropped non-hex characters ${JSON.stringify(tail)}`);
        const retainedHex = parsed.digestHex.length - removed;
        if (retainedHex < 12) throw new Error(`retained hex ${retainedHex} < 12`);
        if (retainedHex !== model.hexLeft) throw new Error(`retained hex ${retainedHex} != modelled ${model.hexLeft}`);
      }
      decoded++;

      // distinct CANON => distinct tag, and one CANON => one tag.
      if (canonToTag.has(canon) && canonToTag.get(canon) !== tag) {
        throw new Error(`CANON ${JSON.stringify(canon)} mapped to two tags ${JSON.stringify(canonToTag.get(canon))} and ${JSON.stringify(tag)}`);
      }
      canonToTag.set(canon, tag);
      if (tagToCanon.has(tag) && tagToCanon.get(tag) !== canon) {
        throw new Error(`tag ${JSON.stringify(tag)} decoded from two CANONs ${JSON.stringify(tagToCanon.get(tag))} and ${JSON.stringify(canon)}`);
      }
      tagToCanon.set(tag, canon);
    } catch (e) {
      failures.push(`${row.id}: ${e.message}`);
    }
  }

  // F2: the two-line contract must actually have been exercised.
  if (decoded === 0) throw new Error('no success rows decoded; the two-line stdout contract is untested');

  // Mandated collision pair (design §5.1): the two CANONs that a naive
  // substitution would merge must produce two different tags.
  const pairA = 'a_b/c';
  const pairB = 'a/b_c';
  const tagA = escapeCanon(pairA);
  const tagB = escapeCanon(pairB);
  if (tagA === tagB) {
    failures.push(`collision pair: ${JSON.stringify(pairA)} and ${JSON.stringify(pairB)} both encode to ${JSON.stringify(tagA)}`);
  }
  if (decodeTag(tagA) !== pairA) failures.push(`collision pair: decode(${JSON.stringify(tagA)}) != ${JSON.stringify(pairA)}`);
  if (decodeTag(tagB) !== pairB) failures.push(`collision pair: decode(${JSON.stringify(tagB)}) != ${JSON.stringify(pairB)}`);

  return {
    decoded,
    truncated,
    canonCount: canonToTag.size,
    tagCount: tagToCanon.size,
    pairTags: [tagA, tagB],
    failures,
  };
}

// ---- main ----------------------------------------------------------------

function main() {
  const rows = loadCases();
  const result = verify(rows);

  process.stdout.write(`decoded success rows: ${result.decoded} (truncated: ${result.truncated})\n`);
  process.stdout.write(`distinct CANON: ${result.canonCount}, distinct tags: ${result.tagCount}\n`);
  process.stdout.write(`collision pair a_b/c -> ${result.pairTags[0]} ; a/b_c -> ${result.pairTags[1]} (different: ${result.pairTags[0] !== result.pairTags[1]})\n`);

  if (result.failures.length > 0) {
    for (const failure of result.failures) process.stdout.write(`DECODE-FAIL ${failure}\n`);
    process.stdout.write(`${result.failures.length} decode violation(s)\n`);
    process.exit(1);
  }
  process.stdout.write('OK: every untruncated row decoded exactly, every truncated row matched a >=12-hex prefix, zero collisions\n');
  process.exit(0);
}

if (process.argv[1] && pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url) {
  try {
    main();
  } catch (e) {
    process.stderr.write(`decode.mjs: ${e.message}\n`);
    process.exit(2);
  }
}
