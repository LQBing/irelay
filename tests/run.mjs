#!/usr/bin/env node
// tests/run.mjs - dual-implementation harness for irelay.
//
// Runs tests/cases.tsv against the POSIX shell implementation (irelay.sh,
// via `wsl -e dash`) and the Windows batch implementation (irelay.bat, via
// `cmd.exe /c`). No external dependencies. See docs/irelay-design.md §9.
//
// Contract (do not weaken):
//   * cases.tsv is LF-only; a single 0x0D byte is a fixture error.
//   * Cell escapes are \n, \t and \\; a cell equal to "-" is the empty string.
//   * argv/env are space-separated; no test value may contain a space.
//   * Only \r\n -> \n is normalized before comparing; nothing else.
//   * Comparison is exact equality, never substring matching.
//   * A missing implementation file is a row FAIL, not a runner crash.
//   * Each leg gets its own fresh DOCKER_LOG: <id>.<impl>.log.
//   * The sh leg runs a generated LF-only launcher; wsl.exe env forwarding
//     is never relied on.

import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const TMP = path.join(REPO, '.omo', 'tmp');
const RUN_ROOT = path.join(TMP, 'run');
const CASES_FILE = path.join(HERE, 'cases.tsv');
const COLUMNS = ['id', 'impl', 'argv', 'env', 'expect_exit', 'expect_stdout', 'expect_stderr', 'expect_log'];
const LEG_TIMEOUT_MS = 120000;
// Every case must observe only its own environment; anything left over from
// the parent process would let e.g. a rep-missing row inherit DOCKER_MIRROR_REP
// and silently pass. These are deleted before a case's variables are applied.
const ISOLATED_ENV = [
  'DOCKER_MIRROR_REP',
  'DOCKER_TRANSPORT_SERVER_HOST',
  'DOCKER_MIRROR_TAG_INCLUDE_HOST',
  'DOCKER_MIRROR_TAG_INCLUDE_DIGEST',
  'IRELAY_CONFIG',
];

// Config-fixture tokens. Cases refer to a config path by token (@CFG_*@) in
// their env and/or expectation cells; the runner expands each token to a
// per-leg absolute path (Windows for the bat leg, /mnt/... for the sh leg).
// Every row that does not name its own IRELAY_CONFIG gets @CFG_EMPTY@, an
// empty file that exists, so the suite never reads the developer's real
// config. Content is written at run time so CRLF fixtures stay byte-exact.
const FIXTURE_TOKENS = {
  '@CFG_EMPTY@': { path: 'empty.cfg', content: '' },
  '@CFG_REP@': { path: 'rep.cfg', content: 'DOCKER_MIRROR_REP=registry.example.com/ns/img\n' },
  '@CFG_REP_ALT@': { path: 'rep_alt.cfg', content: 'DOCKER_MIRROR_REP=registry.example.com/alt/img\n' },
  '@CFG_HOST@': {
    path: 'host.cfg',
    content: 'DOCKER_MIRROR_REP=registry.example.com/ns/img\nDOCKER_TRANSPORT_SERVER_HOST=root@relay.example\n',
  },
  '@CFG_UNKNOWN@': {
    path: 'unknown.cfg',
    content: '# a comment line\n\nUNKNOWN_KEY=ignored\n   \nDOCKER_MIRROR_REP=registry.example.com/ns/img\n',
  },
  '@CFG_ALL@': {
    path: 'all.cfg',
    content: 'DOCKER_MIRROR_REP=registry.example.com/ns/img\nDOCKER_TRANSPORT_SERVER_HOST=root@relay.example\nDOCKER_MIRROR_TAG_INCLUDE_HOST=1\nDOCKER_MIRROR_TAG_INCLUDE_DIGEST=1\n',
  },
  '@CFG_DUP@': {
    path: 'dup.cfg',
    content: 'DOCKER_MIRROR_REP=registry.example.com/first/img\nDOCKER_MIRROR_REP=registry.example.com/last/img\n',
  },
  '@CFG_CRLF@': {
    path: 'crlf.cfg',
    content: 'DOCKER_MIRROR_REP=registry.example.com/ns/img\r\nDOCKER_MIRROR_TAG_INCLUDE_HOST=0\r\n',
  },
  '@CFG_BADSWITCH@': {
    path: 'badswitch.cfg',
    content: 'DOCKER_MIRROR_REP=registry.example.com/ns/img\nDOCKER_MIRROR_TAG_INCLUDE_HOST=2\n',
  },
  '@CFG_LOWER@': {
    path: 'lower.cfg',
    content: 'docker_mirror_rep=registry.example.com/ns/img\ndocker_mirror_tag_include_host=0\n',
  },
  '@CFGDIR@': { path: 'cfgdir', dir: true },
  '@CFG_MISSING@': { path: 'missing.cfg', missing: true },
};
const FIXTURE_ROOT = path.join(RUN_ROOT, 'fixtures');
const DEFAULT_CONFIG_TOKEN = '@CFG_EMPTY@';

function fixtureWinPath(token) {
  return path.join(FIXTURE_ROOT, FIXTURE_TOKENS[token].path);
}

function createFixtures() {
  fs.mkdirSync(FIXTURE_ROOT, { recursive: true });
  for (const [, spec] of Object.entries(FIXTURE_TOKENS)) {
    const target = path.join(FIXTURE_ROOT, spec.path);
    if (spec.dir) fs.mkdirSync(target, { recursive: true });
    else if (spec.missing) continue;
    else fs.writeFileSync(target, spec.content, 'utf8');
  }
}

// expandTokens replaces every @CFG_*@ token with the per-leg absolute path.
function expandTokens(text, leg) {
  let out = text;
  for (const token of Object.keys(FIXTURE_TOKENS)) {
    if (!out.includes(token)) continue;
    const win = fixtureWinPath(token);
    out = out.split(token).join(leg === 'sh' ? toWsl(win) : win);
  }
  return out;
}

// effectiveEnv adds the default empty config when the row does not name one.
function effectiveEnv(envPairs) {
  if (envPairs.some(([name]) => name === 'IRELAY_CONFIG')) return envPairs;
  return [['IRELAY_CONFIG', DEFAULT_CONFIG_TOKEN], ...envPairs];
}

function expandEnv(envPairs, leg) {
  return effectiveEnv(envPairs).map(([name, value]) => [name, expandTokens(value, leg)]);
}

function expandExpected(c, leg) {
  return {
    expectStdout: expandTokens(c.expectStdout, leg),
    expectStderr: expandTokens(c.expectStderr, leg),
    expectLog: expandTokens(c.expectLog, leg),
  };
}

function fail(msg) {
  process.stderr.write(`${msg}\n`);
  process.exit(2);
}
function fixtureError(msg) {
  fail(`fixture error: ${msg}`);
}
function usageError(msg) {
  fail(`usage error: ${msg}`);
}

// ---- arguments -----------------------------------------------------------

const opts = { impl: 'both', caseFilters: [], redBaseline: false, json: null };
const cli = process.argv.slice(2);
for (let i = 0; i < cli.length; i++) {
  const arg = cli[i];
  if (arg === '--impl') {
    const v = cli[++i];
    if (!['sh', 'bat', 'both'].includes(v)) usageError(`--impl must be sh, bat or both (got ${JSON.stringify(v)})`);
    opts.impl = v;
  } else if (arg === '--case') {
    const v = cli[++i];
    if (!v) usageError('--case needs an id (exact id or glob with *)');
    opts.caseFilters.push(v);
  } else if (arg === '--red-baseline') {
    opts.redBaseline = true;
  } else if (arg === '--json') {
    const v = cli[++i];
    if (!v) usageError('--json needs a path');
    opts.json = v;
  } else {
    usageError(`unknown argument ${JSON.stringify(arg)}`);
  }
}

// ---- fixture parsing -----------------------------------------------------

function unescapeCell(raw) {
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
      fixtureError(`unknown escape sequence \\${n === undefined ? '<end-of-cell>' : n} in cell ${JSON.stringify(raw)}`);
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
  const pairs = [];
  for (const item of splitList(cell)) {
    const eq = item.indexOf('=');
    if (eq <= 0) fixtureError(`invalid env entry ${JSON.stringify(item)} (want KEY=VALUE)`);
    const name = item.slice(0, eq);
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) fixtureError(`invalid env name ${JSON.stringify(name)}`);
    pairs.push([name, item.slice(eq + 1)]);
  }
  return pairs;
}

function loadCases() {
  let buf;
  try {
    buf = fs.readFileSync(CASES_FILE);
  } catch (e) {
    fixtureError(`cannot read ${CASES_FILE}: ${e.message}`);
  }
  if (buf.includes(0x0d)) {
    fixtureError('tests/cases.tsv contains a 0x0D byte; the case table must be LF-only (.gitattributes pins *.tsv to eol=lf)');
  }
  let text = buf.toString('utf8');
  if (text.charCodeAt(0) === 0xfeff) text = text.slice(1);

  const cases = [];
  const seen = new Set();
  let headerChecked = false;
  const lines = text.split('\n');
  for (let ln = 0; ln < lines.length; ln++) {
    const line = lines[ln];
    if (line === '') continue;
    const cols = line.split('\t');

    if (!headerChecked) {
      headerChecked = true;
      if (cols.length === COLUMNS.length && COLUMNS.every((name, i) => cols[i] === name)) continue;
    }

    if (cols.length !== COLUMNS.length) {
      fixtureError(`line ${ln + 1} has ${cols.length} columns, expected ${COLUMNS.length} (${COLUMNS.join(', ')})`);
    }
    const id = cols[0];
    if (!/^[A-Za-z0-9._-]+$/.test(id)) fixtureError(`line ${ln + 1}: unsafe case id ${JSON.stringify(id)}`);
    if (seen.has(id)) fixtureError(`line ${ln + 1}: duplicate case id ${JSON.stringify(id)}`);
    seen.add(id);
    if (!['sh', 'bat', 'both'].includes(cols[1])) {
      fixtureError(`line ${ln + 1}: impl must be sh, bat or both (got ${JSON.stringify(cols[1])})`);
    }
    const expectExit = Number(cols[4]);
    if (!Number.isInteger(expectExit)) {
      fixtureError(`line ${ln + 1}: expect_exit must be an integer (got ${JSON.stringify(cols[4])})`);
    }

    cases.push({
      id,
      line: ln + 1,
      impl: cols[1],
      argv: splitList(cols[2]),
      env: parseEnv(cols[3]),
      expectExit,
      expectStdout: unescapeCell(cols[5]),
      expectStderr: unescapeCell(cols[6]),
      expectLog: unescapeCell(cols[7]),
    });
  }
  if (cases.length === 0) fixtureError('tests/cases.tsv contains no cases');
  return cases;
}

// ---- helpers -------------------------------------------------------------

function normalize(text) {
  return text.replace(/\r\n/g, '\n');
}

function quoteShell(value) {
  return value.replace(/'/g, "'\\''");
}

function toWsl(winPath) {
  const abs = path.resolve(winPath);
  const m = /^([A-Za-z]):[\\/]*(.*)$/.exec(abs);
  if (!m) fixtureError(`cannot map a Windows path to WSL: ${abs}`);
  return `/mnt/${m[1].toLowerCase()}/${m[2].replace(/\\/g, '/')}`;
}

function winLogPath(id, impl) {
  return path.join(RUN_ROOT, `${id}.${impl}.log`);
}

function escapeRegExp(text) {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function matchesFilter(id, filter) {
  if (filter === id) return true;
  if (!filter.includes('*')) return false;
  const pattern = filter.split('*').map(escapeRegExp).join('.*');
  return new RegExp(`^${pattern}$`).test(id);
}

function firstDiff(expected, actual) {
  if (expected === actual) return '';
  let i = 0;
  while (i < expected.length && i < actual.length && expected[i] === actual[i]) i++;
  const line = expected.slice(0, i).split('\n').length;
  const want = JSON.stringify(expected.slice(i, i + 60));
  const got = JSON.stringify(actual.slice(i, i + 60));
  return `differs at line ${line} char ${i}: expected ${want}, got ${got}`;
}

// ---- sh leg --------------------------------------------------------------

function writeShLauncher(id, argv, env, logWsl) {
  const dir = path.join(RUN_ROOT, id);
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, 'run.sh');
  const repoWsl = toWsl(REPO);

  const lines = [];
  lines.push(`cd '${quoteShell(repoWsl)}'`);
  lines.push(`unset ${ISOLATED_ENV.join(' ')}`);
  for (const [name, value] of env) lines.push(`export ${name}='${quoteShell(value)}'`);
  lines.push("export LC_ALL='C'");
  lines.push(`export DOCKER_LOG='${quoteShell(logWsl)}'`);
  lines.push(`PATH='${quoteShell(repoWsl)}/tests/shim':$PATH`);
  lines.push(`chmod +x '${quoteShell(repoWsl)}'/tests/shim/docker '${quoteShell(repoWsl)}'/tests/shim/ssh 2>/dev/null || true`);
  const args = argv.map((a) => `'${quoteShell(a)}'`).join(' ');
  lines.push(`exec dash ./irelay.sh${args ? ' ' + args : ''}`);

  const body = lines.join('\n') + '\n';
  fs.writeFileSync(file, body, { encoding: 'utf8' });
  if (fs.readFileSync(file).includes(0x0d)) throw new Error('runner bug: generated run.sh contains a 0x0D byte');
  return file;
}

function finishLeg(result, logWin) {
  if (result.error) return { error: `could not start: ${result.error.message}` };
  if (result.status === null) return { error: result.signal ? `terminated by ${result.signal}` : 'did not exit normally' };
  return {
    exit: result.status,
    stdout: result.stdout ? result.stdout.toString('utf8') : '',
    stderr: result.stderr ? result.stderr.toString('utf8') : '',
    log: fs.existsSync(logWin) ? fs.readFileSync(logWin, 'utf8') : '',
  };
}

function runSh(c) {
  const logWin = winLogPath(c.id, 'sh');
  fs.rmSync(logWin, { force: true });
  fs.rmSync(`${logWin}.once`, { force: true });

  const argv = c.argv.map((a) => expandTokens(a, 'sh'));
  const env = expandEnv(c.env, 'sh');
  const script = writeShLauncher(c.id, argv, env, toWsl(logWin));
  if (!fs.existsSync(path.join(REPO, 'irelay.sh'))) return { missing: 'irelay.sh' };

  const result = spawnSync('wsl', ['-e', 'dash', toWsl(script)], {
    cwd: REPO,
    timeout: LEG_TIMEOUT_MS,
    encoding: 'buffer',
  });
  return finishLeg(result, logWin);
}

// ---- bat leg -------------------------------------------------------------

function runBat(c) {
  const logWin = winLogPath(c.id, 'bat');
  fs.rmSync(logWin, { force: true });
  fs.rmSync(`${logWin}.once`, { force: true });

  const bat = path.join(REPO, 'irelay.bat');
  if (!fs.existsSync(bat)) return { missing: 'irelay.bat' };

  const env = { ...process.env };
  for (const key of Object.keys(env)) {
    if (key.toLowerCase() === 'path') delete env[key];
    if (ISOLATED_ENV.includes(key.toUpperCase())) delete env[key];
  }
  const shim = path.join(REPO, 'tests', 'shim');
  const inherited = process.env.Path ?? process.env.PATH ?? '';
  env.Path = inherited ? `${shim};${inherited}` : shim;
  for (const [name, value] of expandEnv(c.env, 'bat')) env[name] = value;
  env.DOCKER_LOG = logWin;

  const argv = c.argv.map((a) => expandTokens(a, 'bat'));
  const result = spawnSync('cmd.exe', ['/c', bat, ...argv], {
    cwd: REPO,
    env,
    timeout: LEG_TIMEOUT_MS,
    encoding: 'buffer',
  });
  return finishLeg(result, logWin);
}

// ---- comparison ----------------------------------------------------------

function compareLeg(c, leg, res) {
  if (!res) return [`${leg}: not run`];
  if (res.missing) return [`${leg}: missing implementation file ${res.missing}`];
  if (res.error) return [`${leg}: ${res.error}`];

  const expected = expandExpected(c, leg);
  const problems = [];
  if (res.exit !== c.expectExit) problems.push(`${leg}: exit ${res.exit} != ${c.expectExit}`);

  const wantOut = normalize(expected.expectStdout);
  const gotOut = normalize(res.stdout);
  if (gotOut !== wantOut) problems.push(`${leg}: stdout ${firstDiff(wantOut, gotOut)}`);

  const wantErr = normalize(expected.expectStderr);
  const gotErr = normalize(res.stderr);
  if (gotErr !== wantErr) problems.push(`${leg}: stderr ${firstDiff(wantErr, gotErr)}`);

  const wantLog = normalize(expected.expectLog);
  const gotLog = normalize(res.log);
  if (gotLog !== wantLog) problems.push(`${leg}: log ${firstDiff(wantLog, gotLog)}`);

  return problems;
}

function compareLegs(sh, bat) {
  const problems = [];
  const pairs = [
    ['exit', String(sh.exit), String(bat.exit)],
    ['stdout', normalize(sh.stdout), normalize(bat.stdout)],
    ['stderr', normalize(sh.stderr), normalize(bat.stderr)],
    ['log', normalize(sh.log), normalize(bat.log)],
  ];
  for (const [name, a, b] of pairs) {
    if (a !== b) problems.push(`cross: ${name} sh != bat (${firstDiff(a, b)})`);
  }
  return problems;
}

function hasFixtureTokens(text) {
  return Object.keys(FIXTURE_TOKENS).some((token) => text.includes(token));
}

function runCase(c) {
  // The row says which implementations the case is defined for; --impl says
  // which implementations this run may exercise. A leg runs only when both
  // agree, and sh/bat are cross-compared only when both actually ran.
  const wantSh = (opts.impl === 'sh' || opts.impl === 'both') && (c.impl === 'sh' || c.impl === 'both');
  const wantBat = (opts.impl === 'bat' || opts.impl === 'both') && (c.impl === 'bat' || c.impl === 'both');
  const problems = [];
  let sh = null;
  let bat = null;

  if (wantSh) {
    sh = runSh(c);
    problems.push(...compareLeg(c, 'sh', sh));
  }
  if (wantBat) {
    bat = runBat(c);
    problems.push(...compareLeg(c, 'bat', bat));
  }
  if (wantSh && wantBat) {
    // Cross-comparison demands identical bytes after CRLF folding. A row whose
    // expectations embed a fixture path is inherently platform-specific (a WSL
    // /mnt path vs a Windows drive path), so its per-leg expectations were
    // already checked exactly above; cross-comparing those paths is meaningless.
    const platformSpecific =
      hasFixtureTokens(c.expectStdout) || hasFixtureTokens(c.expectStderr) || hasFixtureTokens(c.expectLog);
    const clean = sh && bat && !sh.missing && !sh.error && !bat.missing && !bat.error;
    if (clean && !platformSpecific) problems.push(...compareLegs(sh, bat));
  }
  return { id: c.id, impl: c.impl, problems };
}

// ---- red baseline --------------------------------------------------------

const movedAside = [];

function moveAside(name) {
  const src = path.join(REPO, name);
  if (!fs.existsSync(src)) return;
  const dstDir = path.join(TMP, 'red-baseline');
  fs.mkdirSync(dstDir, { recursive: true });
  const dst = path.join(dstDir, name);
  fs.rmSync(dst, { force: true });
  fs.renameSync(src, dst);
  movedAside.push(name);
}

function restoreAside() {
  const dstDir = path.join(TMP, 'red-baseline');
  for (const name of movedAside) {
    const src = path.join(dstDir, name);
    if (fs.existsSync(src)) fs.renameSync(src, path.join(REPO, name));
  }
}

// ---- main ----------------------------------------------------------------

const allCases = loadCases();
let cases = allCases;
if (opts.caseFilters.length > 0) {
  cases = allCases.filter((c) => opts.caseFilters.some((f) => matchesFilter(c.id, f)));
  if (cases.length === 0) fixtureError(`no cases matched --case ${opts.caseFilters.join(', ')}`);
}
if (opts.impl !== 'both') {
  const before = cases.length;
  cases = cases.filter((c) => c.impl === opts.impl || c.impl === 'both');
  if (cases.length === 0) {
    fixtureError(`no ${opts.impl} cases selected (from ${before} rows after --case filtering)`);
  }
}

fs.rmSync(RUN_ROOT, { recursive: true, force: true });
fs.mkdirSync(RUN_ROOT, { recursive: true });
createFixtures();

let rows;
try {
  if (opts.redBaseline) {
    moveAside('irelay.sh');
    moveAside('irelay.bat');
  }
  rows = cases.map(runCase);
} finally {
  restoreAside();
}

let passed = 0;
let failed = 0;
let leak = false;
for (const row of rows) {
  if (row.problems.length === 0) {
    passed++;
    process.stdout.write(`PASS ${row.id}\n`);
  } else {
    failed++;
    process.stdout.write(`FAIL ${row.id}\n`);
    for (const problem of row.problems) process.stdout.write(`  ${problem}\n`);
  }
}

if (opts.redBaseline) {
  const leaked = rows.filter((row) => row.problems.length === 0);
  if (leaked.length > 0) {
    leak = true;
    process.stdout.write(`RED-BASELINE LEAK: ${leaked.map((r) => r.id).join(', ')} passed with the implementation moved aside\n`);
  }
}

process.stdout.write(`${rows.length} cases: ${passed} passed / ${failed} failed\n`);

if (opts.json) {
  const payload = {
    impl: opts.impl,
    redBaseline: opts.redBaseline,
    total: rows.length,
    passed,
    failed,
    redBaselineLeak: leak,
    rows: rows.map((row) => ({
      id: row.id,
      impl: row.impl,
      status: row.problems.length === 0 ? 'PASS' : 'FAIL',
      problems: row.problems,
    })),
  };
  const target = path.resolve(opts.json);
  fs.mkdirSync(path.dirname(target), { recursive: true });
  fs.writeFileSync(target, `${JSON.stringify(payload, null, 2)}\n`, 'utf8');
}

process.exit(failed > 0 || leak ? 1 : 0);
