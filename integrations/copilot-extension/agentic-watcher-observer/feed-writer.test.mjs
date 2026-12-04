import assert from 'node:assert/strict';
import * as fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { FeedWriter } from './feed-writer.mjs';

const epoch = Date.UTC(2026, 0, 1);
const writerID = 'a'.repeat(32);
const name = `feed-${writerID}.json`;
const usageName = `usage-${writerID}.json`;
function fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'watcher-native-feed-test-'));
  t.after(() => fs.rmSync(root, { force: true, recursive: true }));
  const app = path.join(root, 'app');
  const state = path.join(root, 'session-state');
  fs.mkdirSync(app, { mode: 0o700 });
  fs.mkdirSync(state, { mode: 0o700 });
  let time = epoch;
  const make = (appDataDirectory = app, uid = process.getuid(), options = {}) => {
    const writer = new FeedWriter({
      sessionId: 'synthetic-session-id', appDataDirectory, sessionStateDirectory: state,
      writer: writerID, uid, now: () => time, timers: false, ...options,
    });
    t.after(() => writer.close());
    return writer;
  };
  return { root, app, state, feed: path.join(app, 'NativeFeed'), make, advance: (ms) => { time += ms; } };
}

test('heartbeats atomically replace a private single-link file without fabricating observed work, close removes it', (t) => {
  const f = fixture(t);
  const writer = f.make();
  writer.start();
  const file = path.join(f.feed, name);
  const info = fs.lstatSync(file);
  assert.equal(fs.lstatSync(f.feed).mode & 0o777, 0o700);
  assert.equal(info.mode & 0o777, 0o600);
  assert.equal(info.nlink, 1);
  const first = fs.readFileSync(file, 'utf8');
  assert.equal(JSON.parse(first).root.work, null);
  const original = fs.openSync(file, 'r');
  try {
    f.advance(10_000);
    assert.ok(writer.flush());
    const second = JSON.parse(fs.readFileSync(file));
    assert.equal(second.heartbeatAt, epoch + 10_000);
    assert.ok(second.seq > JSON.parse(first).seq);
    assert.equal(second.root.work, null);
    assert.equal(second.root.idle, null);
    assert.equal(fs.readFileSync(original, 'utf8'), first, 'a reader holding the old file sees no partial updates');
    assert.deepEqual(fs.readdirSync(f.feed).sort(), [name, usageName]);
  } finally { fs.closeSync(original); }
  writer.close();
  assert.equal(fs.existsSync(file), false);
  assert.equal(writer.flush(), false);
});

test('abandoned owned metadata is cleaned without deleting unrelated names or following symlinks', (t) => {
  const f = fixture(t);
  fs.mkdirSync(f.feed, { mode: 0o700 });
  const abandoned = path.join(f.feed, `feed-${'b'.repeat(32)}.json`);
  const abandonedUsage = path.join(f.feed, `usage-${'b'.repeat(32)}.json`);
  const temp = path.join(f.feed, `.tmp-${'c'.repeat(32)}-2`);
  const usageTemp = path.join(f.feed, `.tmp-${'c'.repeat(32)}-u2`);
  const unrelated = path.join(f.feed, 'unrelated-test-file');
  for (const p of [abandoned, abandonedUsage, temp, usageTemp, unrelated]) {
    fs.writeFileSync(p, 'synthetic', { mode: 0o600 });
    fs.utimesSync(p, new Date(epoch - 7_200_000), new Date(epoch - 7_200_000));
  }
  const link = path.join(f.feed, `feed-${'d'.repeat(32)}.json`);
  const usageLink = path.join(f.feed, `usage-${'d'.repeat(32)}.json`);
  fs.symlinkSync(unrelated, link);
  fs.symlinkSync(unrelated, usageLink);
  f.make().start();
  for (const p of [abandoned, abandonedUsage, temp, usageTemp]) assert.equal(fs.existsSync(p), false, p);
  assert.equal(fs.readFileSync(unrelated, 'utf8'), 'synthetic');
  assert.ok(fs.lstatSync(link).isSymbolicLink());
  assert.ok(fs.lstatSync(usageLink).isSymbolicLink());
});

test('writer rejects a symlinked app parent, symlinked feed directory, wrong owner and non-private feed directory', (t) => {
  const f = fixture(t);
  const alias = path.join(f.root, 'app-alias');
  fs.symlinkSync(f.app, alias);
  for (const writer of [f.make(alias), f.make(f.app, process.getuid() + 1)]) {
    writer.start();
    assert.equal(writer.flush(), false);
    assert.equal(fs.existsSync(f.feed), false);
  }
  const other = path.join(f.root, 'other');
  fs.mkdirSync(other, { mode: 0o700 });
  fs.symlinkSync(other, f.feed);
  const throughFeed = f.make();
  throughFeed.start();
  assert.equal(throughFeed.flush(), false);
  assert.deepEqual(fs.readdirSync(other), []);
  fs.unlinkSync(f.feed);
  fs.mkdirSync(f.feed, { mode: 0o750 });
  fs.chmodSync(f.feed, 0o750);
  assert.equal(f.make().flush(), false);
  assert.deepEqual(fs.readdirSync(f.feed), []);
});

test('an active writer fails closed when the validated feed path is replaced by a symlink', (t) => {
  const f = fixture(t);
  const writer = f.make();
  writer.start();
  const moved = path.join(f.app, 'old-feed');
  const outside = path.join(f.root, 'unrelated-destination');
  fs.mkdirSync(outside);
  fs.renameSync(f.feed, moved);
  fs.symlinkSync(outside, f.feed);
  assert.equal(writer.flush(), false, 'a cached pathname is not a verified directory');
  assert.deepEqual(fs.readdirSync(outside), []);
});

test('coalesced writes atomically publish a private numeric sidecar without changing the strict v1 feed', (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const f = fixture(t);
  const writer = f.make(f.app, process.getuid(), { timers: true });
  writer.start();
  const activityFile = path.join(f.feed, name);
  const usageFile = path.join(f.feed, usageName);
  const read = (file) => JSON.parse(fs.readFileSync(file, 'utf8'));
  const prior = fs.readFileSync(usageFile, 'utf8');
  const activityBefore = read(activityFile);
  const held = fs.openSync(usageFile, 'r');
  try {
    const timestamp = new Date(epoch).toISOString();
    const rawActor = 'PRIVATE_ACTOR_CANARY';
    const call = (index) => ({
      type: 'assistant.usage', id: `PRIVATE_EVENT_CANARY_${index}`, timestamp, agentId: rawActor,
      data: { inputTokens: 11, outputTokens: 2, cacheReadTokens: 1, cacheWriteTokens: 0, reasoningTokens: 1,
        apiCallId: 'PRIVATE_API_CANARY', model: 'PRIVATE_MODEL_CANARY', prompt: 'PRIVATE_PROMPT_CANARY',
        cost: 987_654_321, copilotUsage: { totalNanoAiu: 123_456_789 } },
    });
    writer.observe({ type: 'subagent.started', timestamp, agentId: rawActor,
      data: { agentName: 'reviewer', toolCallId: 'PRIVATE_TOOL_CANARY' } });
    for (let i = 0; i < 10; i++) writer.observe(call(i));
    writer.observe({ type: 'session.usage_info', timestamp, data: { currentTokens: 650, tokenLimit: 2000 } });
    t.mock.timers.tick(249);
    assert.equal(fs.readFileSync(usageFile, 'utf8'), prior, 'an event burst is not an immediate series of writes');
    assert.deepEqual(read(activityFile), activityBefore);
    f.advance(250);
    t.mock.timers.tick(1);
    const activity = read(activityFile);
    const sidecar = read(usageFile);
    // Frozen key sets from the released v0.7.3 activity schema, including nested records.
    const keys = (value) => Object.keys(value).sort();
    assert.deepEqual(keys(activity), [
      'children', 'connected', 'format', 'generation', 'heartbeatAt', 'home', 'input', 'overflow',
      'root', 'seq', 'session', 'version', 'writer',
    ]);
    assert.equal(activity.format, 'agentic-watcher-native-feed');
    assert.equal(activity.version, 1);
    assert.deepEqual(keys(activity.root), ['idle', 'idleAborted', 'opening', 'sessionIdle', 'shutdown', 'work']);
    assert.deepEqual(keys(activity.children[0]), ['agent', 'end', 'role', 'work']);
    assert.deepEqual(keys(activity.input), ['pending', 'since']);
    assert.equal(activity.seq, activityBefore.seq + 1, 'one publication for the entire burst');
    assert.deepEqual(keys(sidecar), ['format', 'generation', 'heartbeatAt', 'home', 'seq', 'session', 'usage', 'version', 'writer']);
    assert.equal(sidecar.format, 'agentic-watcher-native-usage');
    for (const key of ['generation', 'heartbeatAt', 'home', 'seq', 'session', 'writer']) {
      assert.equal(sidecar[key], activity[key], key);
    }
    assert.deepEqual(sidecar.usage, {
      since: epoch, calls: 10, dropped: false, input: 110, output: 20, cacheRead: 10, cacheWrite: 0,
      reasoning: 10, context: { current: 650, limit: 2000, at: epoch },
    });
    const info = fs.lstatSync(usageFile);
    assert.equal(info.mode & 0o777, 0o600);
    assert.equal(info.uid, process.getuid());
    assert.equal(info.nlink, 1);
    assert.ok(info.size <= 4096);
    assert.equal(fs.readFileSync(held, 'utf8'), prior, 'an open reader on the old inode sees no torn update');
    for (const document of [activity, sidecar]) {
      const text = JSON.stringify(document);
      assert.doesNotMatch(text, /PRIVATE_|synthetic-session-id|987654321|123456789|reviewer/);
    }
  } finally { fs.closeSync(held); }
  writer.close();
  assert.deepEqual(fs.readdirSync(f.feed), [], 'close removes both files and leaves no temporary files');
  t.mock.timers.tick(500);
  assert.deepEqual(fs.readdirSync(f.feed), []);
});

test('sidecar publication failure does not block activity; losing the root or reconnecting clears preview', (t) => {
  const f = fixture(t);
  const writer = f.make();
  writer.start();
  const activityFile = path.join(f.feed, name);
  const usageFile = path.join(f.feed, usageName);
  const read = (file) => JSON.parse(fs.readFileSync(file, 'utf8'));
  writer.observe({
    type: 'assistant.usage', id: 'synthetic-usage', timestamp: new Date(epoch).toISOString(), data: { inputTokens: 99 },
  });
  assert.ok(writer.flush());
  assert.equal(read(usageFile).usage.input, 99);

  fs.rmSync(usageFile);
  fs.mkdirSync(usageFile, { mode: 0o700 });
  f.advance(1000);
  assert.ok(writer.flush(), 'a sidecar-specific rename failure must not block a valid activity heartbeat');
  assert.equal(read(activityFile).heartbeatAt, epoch + 1000);
  assert.deepEqual(fs.readdirSync(f.feed).sort(), [name, usageName]);
  fs.rmdirSync(usageFile);
  assert.ok(writer.flush());
  assert.equal(read(usageFile).usage.input, 99);

  fs.rmdirSync(f.state);
  assert.equal(writer.flush(), false);
  assert.deepEqual(fs.readdirSync(f.feed), []);
  writer.close();
  fs.mkdirSync(f.state, { mode: 0o700 });
  f.advance(10_000);
  const newID = 'e'.repeat(32);
  const replacement = f.make(f.app, process.getuid(), { writer: newID });
  replacement.start();
  assert.deepEqual(read(path.join(f.feed, `usage-${newID}.json`)).usage, {
    since: epoch + 11_000, calls: 0, dropped: false, input: null, output: null, cacheRead: null, cacheWrite: null,
    reasoning: null, context: null,
  });
});

function previewCall(at, inputTokens, id = `PRIVATE_USAGE_EVENT_${at}`) {
  return {
    type: 'assistant.usage', id, timestamp: new Date(epoch + at).toISOString(),
    data: { inputTokens, apiCallId: 'PRIVATE_API_CALL', model: 'PRIVATE_MODEL', cost: 987_654_321 },
  };
}
function contextReport(at, currentTokens) {
  return {
    type: 'session.usage_info', timestamp: new Date(epoch + at).toISOString(),
    data: { currentTokens, tokenLimit: 700 },
  };
}
function activityEvent(at) {
  return {
    type: 'assistant.turn_start', timestamp: new Date(epoch + at).toISOString(), data: { prompt: 'PRIVATE_PROMPT' },
  };
}
function readFeed(f, file = name) {
  return JSON.parse(fs.readFileSync(path.join(f.feed, file), 'utf8'));
}
function assertActivityOnly(f, at) {
  assert.deepEqual(fs.readdirSync(f.feed), [name], 'no usage sidecar or temporary file remains');
  const activity = readFeed(f);
  assert.equal(activity.format, 'agentic-watcher-native-feed');
  assert.equal(activity.version, 1);
  assert.equal(activity.writer, writerID);
  assert.equal(activity.heartbeatAt, epoch + at);
  assert.equal(Object.hasOwn(activity, 'usage'), false);
  assert.doesNotMatch(JSON.stringify(activity), /PRIVATE_|987654321|synthetic-session-id/);
  return activity;
}

function activePreview(t) {
  const f = fixture(t);
  const writer = f.make();
  const replay = previewCall(0, 9);
  writer.observe(previewCall(-5000, 90));
  writer.observe(replay);
  writer.observe(contextReport(-5000, 501));
  writer.start();
  const initial = readFeed(f, usageName).usage;
  assert.deepEqual([initial.since, initial.calls, initial.input, initial.context.current],
    [epoch, 2, 99, 501], 'the correct initial root allows 5 s join skew, including before the first flush');
  return { f, writer, replay, before: readFeed(f) };
}

test('a failed flush still detects a replacement root and permanently disables preview', (t) => {
  const { f, writer, before } = activePreview(t);
  const parkedApp = path.join(f.root, 'parked-app');
  const parkedRoot = path.join(f.root, 'original-state');
  const usageFile = path.join(f.feed, usageName);
  const originalUsage = fs.readFileSync(usageFile, 'utf8');

  fs.renameSync(f.app, parkedApp); // Its feed cannot be verified or recreated here.
  fs.renameSync(f.state, parkedRoot);
  fs.mkdirSync(f.state, { mode: 0o700 });
  f.advance(1000);
  const delayedBCall = previewCall(1000, 321, 'PRIVATE_DELAYED_B_EVENT');
  assert.equal(writer.flush(), false);
  assert.equal(fs.existsSync(f.app), false);

  fs.rmdirSync(f.state);
  fs.renameSync(parkedRoot, f.state);
  fs.renameSync(parkedApp, f.app);
  assert.equal(fs.readFileSync(usageFile, 'utf8'), originalUsage, 'the old sidecar survived the failed write');
  // No event was handled under B: only the failed flush could have detected it.
  writer.observe(delayedBCall);
  writer.observe(activityEvent(1000));
  assert.ok(writer.flush());
  const restored = assertActivityOnly(f, 1000);
  assert.equal(restored.home, before.home);
  assert.equal(restored.session, before.session);
  assert.ok(restored.seq > before.seq);
  assert.equal(restored.root.work, epoch + 1000);

  f.advance(1000);
  writer.observe(previewCall(2000, 19));
  assert.ok(writer.flush());
  assertActivityOnly(f, 2000);
});

for (const root of ['replaced', 'missing']) {
  test(`a ${root} root discovered at write time disables preview even when the original inode returns`, (t) => {
    const { f, writer, replay, before } = activePreview(t);
    const moved = path.join(f.root, 'original-state');
    fs.renameSync(f.state, moved);
    if (root === 'replaced') {
      fs.mkdirSync(f.state, { mode: 0o700 });
      assert.equal(writer.flush(), true);
      const current = assertActivityOnly(f, 0);
      assert.notEqual(current.home, before.home);
      assert.notEqual(current.session, before.session);
      fs.rmdirSync(f.state);
    } else {
      assert.equal(writer.flush(), false);
      assert.deepEqual(fs.readdirSync(f.feed), [], 'an absent root has no activity or preview files');
    }

    fs.renameSync(moved, f.state);
    writer.observe(replay);
    writer.observe(contextReport(0, 602));
    writer.observe(activityEvent(0));
    assert.ok(writer.flush());
    const restored = assertActivityOnly(f, 0);
    assert.equal(restored.home, before.home);
    assert.equal(restored.session, before.session);
    assert.ok(restored.seq > before.seq);
    assert.equal(restored.root.work, epoch, 'the restored root can still publish activity');
  });

  for (const [label, event] of [
    ['usage call', previewCall(0, 123, 'PRIVATE_FOREIGN_EVENT')],
    ['context report', contextReport(0, 603)],
  ]) {
    test(`a ${label} handled with a transient ${root} root disables preview before the next flush`, (t) => {
      const { f, writer, replay, before } = activePreview(t);
      const moved = path.join(f.root, 'original-state');
      fs.renameSync(f.state, moved);
      if (root === 'replaced') fs.mkdirSync(f.state, { mode: 0o700 });
      writer.observe(event); // Only this handler sees the invalid identity.
      if (root === 'replaced') fs.rmdirSync(f.state);
      fs.renameSync(moved, f.state);

      writer.observe(replay); // Exact replay at the same timestamp as detection, before any write.
      writer.observe(activityEvent(0));
      assert.ok(writer.flush());
      const restored = assertActivityOnly(f, 0);
      assert.equal(restored.home, before.home);
      assert.equal(restored.session, before.session);
      assert.ok(restored.seq > before.seq);
      assert.equal(restored.root.work, epoch);

      f.advance(1000);
      writer.observe(previewCall(1000, 19));
      writer.observe(contextReport(1000, 604));
      writer.observe(activityEvent(1000));
      assert.ok(writer.flush());
      assert.equal(assertActivityOnly(f, 1000).root.work, epoch + 1000, 'later usage cannot re-enable preview');
    });
  }
}

test('a root missing at join permanently disables preview even if it appears before the first flush', (t) => {
  const f = fixture(t);
  fs.rmdirSync(f.state);
  const writer = f.make();
  writer.observe(previewCall(0, 100));
  writer.observe(contextReport(0, 600));
  fs.mkdirSync(f.state, { mode: 0o700 });
  f.advance(1000);
  writer.start();
  const first = assertActivityOnly(f, 1000);
  writer.observe(previewCall(1000, 7));
  writer.observe(contextReport(1000, 605));
  writer.observe(activityEvent(1000));
  assert.ok(writer.flush());
  const later = assertActivityOnly(f, 1000);
  assert.ok(later.seq > first.seq);
  assert.equal(later.root.work, epoch + 1000);
});
