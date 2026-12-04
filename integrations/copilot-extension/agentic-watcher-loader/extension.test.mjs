import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

globalThis[Symbol.for('agentic-watcher.loader.no-start')] = true;
const { readSelection, readImplementation, linkModules, startLoader } = await import('./extension.mjs');
delete globalThis[Symbol.for('agentic-watcher.loader.no-start')];

const digest = (data) => createHash('sha256').update(data).digest('hex');
const modules = ['observer-core.mjs', 'feed-writer.mjs', 'extension.mjs'];
const integration = fileURLToPath(new URL('../', import.meta.url));
const repo = fileURLToPath(new URL('../../../', import.meta.url));
const observer = path.join(integration, 'agentic-watcher-observer');
const loader = path.join(integration, 'agentic-watcher-loader', 'extension.mjs');
const payloadHelper = path.join(repo, 'macos/CopilotAgentsMonitoring/scripts/observer-payload.sh');
const license = path.join(repo, 'LICENSE');

function fixture(t) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'watcher-loader-test-')));
  t.after(() => fs.rmSync(root, { force: true, recursive: true }));
  const appData = path.join(root, 'Library/Application Support/CopilotAgentsMonitoring');
  const directory = path.join(appData, 'CopilotObserver');
  const cli = path.join(root, 'cli');
  fs.mkdirSync(directory, { mode: 0o700, recursive: true });
  fs.mkdirSync(path.join(cli, 'session-state'), { mode: 0o700, recursive: true });
  const selectionFile = path.join(directory, 'selection.json');
  const resources = path.join(root, 'Agentic Watcher.app/Contents/Resources');
  fs.mkdirSync(resources, { recursive: true });
  const payload = path.join(resources, 'CopilotObserver');
  const manifestFile = path.join(payload, 'manifest.json');
  const selection = (data) => fs.writeFileSync(selectionFile, JSON.stringify({
    format: 'agentic-watcher-observer-selection', version: 1, state: 'active', ...data,
  }), { mode: 0o600 });
  const pin = (revision, overrides = {}) => selection({
    payload, revision, highest: revision, manifest: digest(fs.readFileSync(manifestFile)), ...overrides,
  });
  return { root, appData, directory, cli, selectionFile, resources, payload, manifestFile, selection, pin };
}

function syntheticPayload(f, revision, tag = `r${revision}`, evaluationKey = null) {
  fs.mkdirSync(f.payload, { recursive: true });
  const canary = evaluationKey === null ? '' : `globalThis[${JSON.stringify(evaluationKey)}] = true;`;
  const files = {
    'observer-core.mjs': `${canary} export const tag = ${JSON.stringify(tag)};`,
    'feed-writer.mjs': `export async function summary() { return (await import('./observer-core.mjs')).tag; }`,
    'extension.mjs': `import { summary } from './feed-writer.mjs';
      export async function runObserver({ joinSession, stillSelected }) {
        await joinSession(await summary(), stillSelected);
      }`,
    'loader.mjs': '// fixed loader bytes',
    LICENSE: 'fixture only',
  };
  for (const [name, bytes] of Object.entries(files)) fs.writeFileSync(path.join(f.payload, name), bytes);
  fs.writeFileSync(f.manifestFile, JSON.stringify({
    format: 'agentic-watcher-observer-payload', version: 2, revision, entryRevision: 3,
    files: Object.fromEntries(Object.entries(files).map(([name, bytes]) => [name, digest(bytes)])),
    modules, adoptable: [digest(files['extension.mjs'])],
  }));
}

async function assertPassive(t, f, reason) {
  // startLoader intentionally catches SDK exceptions, so count invocations
  // separately instead of relying on an exception crossing that boundary.
  let resolutions = 0;
  const stderr = [];
  const write = t.mock.method(process.stderr, 'write', (line) => { stderr.push(line); return true; });
  try {
    const result = await startLoader({ directory: f.directory, importSdk: () => { resolutions += 1; } });
    assert.equal(resolutions, 0, 'A refused selection must not resolve the SDK');
    assert.match(result, reason);
    assert.equal(stderr.length, 1);
    assert.match(stderr[0], /staying passive/);
    assert.ok(!stderr[0].includes(f.root), 'Refusal diagnostics must never disclose local paths');
    assert.equal(fs.existsSync(path.join(f.appData, 'NativeFeed')), false);
  } finally { write.mock.restore(); }
}

test('absent, paused, unselected, corrupt and stale high-water selections are passive', async (t) => {
  const f = fixture(t);
  syntheticPayload(f, 3);
  await assertPassive(t, f, /no usable selection/);
  f.selection({ state: 'paused', payload: f.payload });
  assert.deepEqual(readSelection(f.directory), { state: 'paused' });
  await assertPassive(t, f, /observer paused/);
  f.selection({});
  await assertPassive(t, f, /no observer selected/);
  f.pin(3, { highest: 4 });
  await assertPassive(t, f, /no usable selection/);
  f.pin(3, { payload: './relative' });
  await assertPassive(t, f, /no usable selection/);
  fs.writeFileSync(f.selectionFile, '{ "revision": ');
  await assertPassive(t, f, /no usable selection/);
});

test('selection requires private owned single-link entries; refuses inaccessible selection', async (t) => {
  const f = fixture(t);
  syntheticPayload(f, 3);
  f.pin(3);
  assert.equal(readSelection(f.directory)?.revision, 3);
  assert.equal(readSelection(f.directory, process.getuid() ^ 1), null);
  fs.chmodSync(f.selectionFile, 0o640);
  await assertPassive(t, f, /no usable selection/);
  fs.chmodSync(f.selectionFile, 0o600);
  fs.chmodSync(f.directory, 0o750);
  await assertPassive(t, f, /no usable selection/);
  fs.chmodSync(f.directory, 0o700);
  const peer = path.join(f.root, 'selection-copy');
  fs.linkSync(f.selectionFile, peer);
  await assertPassive(t, f, /no usable selection/);
  fs.unlinkSync(f.selectionFile);
  fs.symlinkSync(peer, f.selectionFile);
  await assertPassive(t, f, /no usable selection/);
  fs.unlinkSync(f.selectionFile);
  f.pin(3);
  if (process.getuid() !== 0) {
    fs.chmodSync(f.selectionFile, 0o000);
    await assertPassive(t, f, /no usable selection/);
  }
});

test('manifest hash, revision, module hash and regular-file identity are checked before loading', async (t) => {
  const f = fixture(t);
  syntheticPayload(f, 3);
  f.pin(3);
  const originalManifest = fs.readFileSync(f.manifestFile);
  fs.appendFileSync(f.manifestFile, ' ');
  await assertPassive(t, f, /app bundle changed/);
  fs.writeFileSync(f.manifestFile, originalManifest);
  f.pin(4);
  await assertPassive(t, f, /manifest invalid/);
  f.pin(3);
  const source = path.join(f.payload, 'observer-core.mjs');
  const bytes = fs.readFileSync(source);
  fs.writeFileSync(source, 'export const tag = "changed";');
  await assertPassive(t, f, /app bundle changed/);
  fs.writeFileSync(source, bytes);
  const peer = path.join(f.root, 'module-copy.mjs');
  fs.linkSync(source, peer);
  await assertPassive(t, f, /app bundle changed/);
  fs.unlinkSync(source);
  fs.symlinkSync(peer, source);
  await assertPassive(t, f, /app bundle changed/);
});

test('moved App is passive even if a symlink points the old path at byte-identical files', async (t) => {
  const f = fixture(t);
  const evaluationKey = `observer-loader-test:evaluated:${f.root}`;
  t.after(() => { delete globalThis[evaluationKey]; });
  syntheticPayload(f, 3, 'moved-app', evaluationKey);
  f.pin(3);
  const app = path.join(f.root, 'Agentic Watcher.app');
  const moved = path.join(f.root, 'Moved Watcher.app');
  fs.renameSync(app, moved);
  await assertPassive(t, f, /bundle not readable/);
  assert.equal(globalThis[evaluationKey], undefined);
  fs.symlinkSync(moved, app, 'dir');
  await assertPassive(t, f, /bundle (?:not readable|changed)/);
  assert.equal(globalThis[evaluationKey], undefined, 'Refusal precedes all implementation module evaluation');
});

test('same-path equal revision replacement stays passive until freshly pinned; new sessions alone load new code', async (t) => {
  const f = fixture(t);
  syntheticPayload(f, 3);
  f.pin(3);
  const observed = [];
  const importSdk = () => ({ joinSession: (tag) => observed.push(tag) });
  assert.equal(await startLoader({ directory: f.directory, importSdk }), 'started');
  syntheticPayload(f, 3, 'equal revision, different manifest');
  await assertPassive(t, f, /bundle changed/);
  syntheticPayload(f, 4);
  f.pin(4);
  assert.equal(await startLoader({ directory: f.directory, importSdk }), 'started');
  assert.deepEqual(observed, ['r3', 'r4']);
});

test('bundle replacement mid-read cannot mix modules; verified bytes survive later removal', async (t) => {
  const f = fixture(t);
  syntheticPayload(f, 3);
  f.pin(3);
  const openSync = fs.openSync;
  let replaced = false;
  const old = path.join(f.root, 'old-payload');
  const open = t.mock.method(fs, 'openSync', (file, ...args) => {
    if (!replaced && file === path.join(f.payload, 'feed-writer.mjs')) {
      replaced = true;
      fs.renameSync(f.payload, old);
      syntheticPayload(f, 4);
      // The first module was read before the swap; change the next one.
      fs.appendFileSync(file, '\n// second module from replacement');
    }
    return openSync(file, ...args);
  });
  try {
    await assertPassive(t, f, /bundle changed/);
    assert.equal(replaced, true, 'The fixture replaced the bundle between module opens');
  } finally { open.mock.restore(); }
  fs.rmSync(f.payload, { recursive: true });
  fs.renameSync(old, f.payload);
  const observed = [];
  assert.equal(await startLoader({
    directory: f.directory,
    importSdk: () => {
      fs.rmSync(f.payload, { recursive: true });
      return { joinSession: (tag) => observed.push(tag) };
    },
  }), 'started');
  assert.deepEqual(observed, ['r3'], 'Even dynamic sibling imports use the verified in-memory bytes');
});

test('linking rejects a forward dependency and passive SDK failures do not expose exception details', async (t) => {
  const f = fixture(t);
  syntheticPayload(f, 3);
  f.pin(3);
  const { sources } = readImplementation(readSelection(f.directory));
  assert.throws(() => linkModules([...modules].reverse(), sources), /module order invalid/);
  let resolutions = 0;
  const diagnostic = await startLoader({
    directory: f.directory,
    importSdk: () => { resolutions += 1; throw new Error(f.root); },
  });
  assert.match(diagnostic, /^observer could not be loaded; staying passive$/);
  assert.equal(resolutions, 1);
  assert.equal(fs.existsSync(path.join(f.appData, 'NativeFeed')), false);
});

function runHelper(f, operation) {
  const result = spawnSync('/bin/bash', [
    '-c', `set -euo pipefail
    source "$1"
    if [[ "$5" == write ]]; then write_observer_payload "$2" "$3" "$4"; fi
    verify_observer_payload "$4/CopilotObserver" "$2" "$3"`,
    'observer-helper-test', payloadHelper, observer, license, f.resources, operation,
  ], { encoding: 'utf8' });
  if (result.error) throw result.error;
  return result;
}

test('packaged loader and modules match production bytes and the committed standalone hash catalog', (t) => {
  const f = fixture(t);
  const written = runHelper(f, 'write');
  assert.equal(written.status, 0, written.stderr);
  const manifest = JSON.parse(fs.readFileSync(f.manifestFile));
  const expected = new Map([
    ['loader.mjs', loader], ['LICENSE', license],
    ...modules.map((name) => [name, path.join(observer, name)]),
  ]);
  assert.equal(manifest.format, 'agentic-watcher-observer-payload');
  assert.equal(manifest.version, 2);
  assert.ok(Number.isInteger(manifest.revision) && manifest.revision > 0);
  assert.ok(Number.isInteger(manifest.entryRevision) && manifest.entryRevision >= 2);
  assert.deepEqual(manifest.modules, modules);
  assert.deepEqual(Object.keys(manifest.files).sort(), [...expected.keys()].sort());
  assert.deepEqual(fs.readdirSync(f.payload).sort(), [...expected.keys(), 'manifest.json'].sort());
  for (const [name, source] of expected) {
    const bytes = fs.readFileSync(path.join(f.payload, name));
    assert.deepEqual(bytes, fs.readFileSync(source), name);
    assert.equal(manifest.files[name], digest(bytes), name);
  }
  assert.deepEqual(new Set(manifest.adoptable), new Set([
    digest(fs.readFileSync(path.join(observer, 'extension.mjs'))),
    // Repository revisions 3a51673 and 0d9671b, respectively.
    '002d93c9fea0962e339eacebe67c541f04c27dc36694dbc81b8eb9e9d944b74e',
    '3ba6c12b6014c50a0ef2298dd172acec5a3fe59647103c28a44064cbab653ad0',
  ]));
  fs.appendFileSync(path.join(f.payload, 'loader.mjs'), '\n// modified loader');
  const tampered = runHelper(f, 'verify');
  assert.equal(tampered.status, 1);
  assert.match(tampered.stderr, /loader differs from its source/);
});

test('production fixed entry resolves the SDK, removes a live feed on pause and never auto-resumes', (t) => {
  const f = fixture(t);
  const written = runHelper(f, 'write');
  assert.equal(written.status, 0, written.stderr);
  const { revision } = JSON.parse(fs.readFileSync(f.manifestFile));
  f.pin(revision);
  const entry = path.join(f.cli, 'extensions', 'observer', 'extension.mjs');
  fs.mkdirSync(path.dirname(entry), { recursive: true });
  fs.copyFileSync(path.join(f.payload, 'loader.mjs'), entry);
  const manual = path.join(f.cli, 'extensions', 'manual', 'extension.mjs');
  fs.mkdirSync(path.dirname(manual));
  for (const name of modules) fs.copyFileSync(path.join(observer, name), path.join(path.dirname(manual), name));
  // Node's real module resolver must find the SDK relative to the installed
  // entry, not the data: URL. This is a local stub, not a CLI/session process.
  const sdk = path.join(f.cli, 'node_modules', '@microsoft', 'copilot-sdk');
  fs.mkdirSync(sdk, { recursive: true });
  fs.writeFileSync(path.join(sdk, 'package.json'), JSON.stringify({ exports: { './extension': './stub.mjs' } }));
  fs.writeFileSync(path.join(sdk, 'stub.mjs'), 'export const joinSession = (...args) => globalThis.testJoin(...args);');
  const result = spawnSync(process.execPath, ['--input-type=module', '-e', `
    import assert from 'node:assert/strict';
    import fs from 'node:fs';
    import os from 'node:os';
    import path from 'node:path';
    import { pathToFileURL } from 'node:url';
    const [root, entry, manual, selectionFile, appData] = process.argv.slice(1);
    // Force the OS-account-home and session-state seams before loading any
    // production module. No code ever sees a real user-data location.
    os.userInfo = () => ({ homedir: root });
    let joins = 0;
    let observe;
    globalThis.testJoin = (...args) => {
      assert.deepEqual(args, [], 'No permission options or handlers');
      joins += 1;
      return { sessionId: 'tmp-only-session', on: (callback) => { observe = callback; } };
    };
    const intervals = new Set();
    globalThis.setInterval = (tick, ms) => {
      const handle = { tick, ms, unref() {} };
      intervals.add(handle);
      return handle;
    };
    globalThis.clearInterval = (handle) => intervals.delete(handle);
    const tick = (ms) => [...intervals].filter((handle) => handle.ms === ms).forEach((handle) => handle.tick());
    const feed = path.join(appData, 'NativeFeed');
    const names = () => fs.readdirSync(feed).filter((name) => name.startsWith('feed-'));
    const active = fs.readFileSync(selectionFile);
    await import(pathToFileURL(entry).href);
    assert.equal(joins, 1, 'Hosted import does not self-start a second time');
    assert.equal(names().length, 1);
    const paused = Buffer.from(JSON.stringify({ ...JSON.parse(active), state: 'paused' }));
    fs.writeFileSync(selectionFile, paused);
    assert.ok([...intervals].some((handle) => handle.ms === 5000), 'Watchdog schedules a 5 second check');
    tick(5000);
    assert.deepEqual(fs.readdirSync(feed), [], 'Pause removes all documents from this writer');
    await import(pathToFileURL(entry).href + '?paused-session');
    assert.equal(joins, 1, 'A paused new session must not join');
    fs.writeFileSync(selectionFile, active);
    observe({ type: 'session.idle' });
    tick(5000);
    tick(10000);
    assert.deepEqual(fs.readdirSync(feed), [], 'A stopped observer never resumes');
    await import(pathToFileURL(entry).href + '?new-session');
    assert.equal(joins, 2);
    assert.equal(names().length, 1);

    // A standalone copy starts by itself in a separate extension process;
    // clear the hosted flag here to model that process boundary.
    delete globalThis[Symbol.for('agentic-watcher.observer.hosted')];
    fs.writeFileSync(selectionFile, paused);
    await import(pathToFileURL(manual).href);
    assert.equal(joins, 3, 'User-managed standalone copy is unaffected');
  `, f.root, entry, manual, f.selectionFile, f.appData], {
    encoding: 'utf8', env: { ...process.env, HOME: f.root, COPILOT_HOME: f.cli }, timeout: 10_000,
  });
  if (result.error) throw result.error;
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, '', 'The CLI protocol channel is never written');
  assert.match(result.stderr, /observer paused/);
  assert.equal(fs.existsSync(path.join(f.appData, 'NativeFeed')), true);
  assert.deepEqual(fs.readdirSync(path.join(f.appData, 'NativeFeed')), [], 'Exit removes the last fixture feed');
});
