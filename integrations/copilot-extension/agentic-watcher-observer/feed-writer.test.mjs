import assert from 'node:assert/strict';
import * as fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { FeedWriter } from './feed-writer.mjs';

const epoch = Date.UTC(2026, 0, 1);
const writerID = 'a'.repeat(32);
const name = `feed-${writerID}.json`;
function fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'watcher-native-feed-test-'));
  t.after(() => fs.rmSync(root, { force: true, recursive: true }));
  const app = path.join(root, 'app');
  const state = path.join(root, 'session-state');
  fs.mkdirSync(app, { mode: 0o700 });
  fs.mkdirSync(state, { mode: 0o700 });
  let time = epoch;
  const make = (appDataDirectory = app, uid = process.getuid()) => {
    const writer = new FeedWriter({
      sessionId: 'synthetic-session-id', appDataDirectory, sessionStateDirectory: state,
      writer: writerID, uid, now: () => time, timers: false,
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
    assert.deepEqual(fs.readdirSync(f.feed), [name]);
  } finally { fs.closeSync(original); }
  writer.close();
  assert.equal(fs.existsSync(file), false);
  assert.equal(writer.flush(), false);
});

test('abandoned owned metadata is cleaned without deleting unrelated names or following symlinks', (t) => {
  const f = fixture(t);
  fs.mkdirSync(f.feed, { mode: 0o700 });
  const abandoned = path.join(f.feed, `feed-${'b'.repeat(32)}.json`);
  const temp = path.join(f.feed, `.tmp-${'c'.repeat(32)}-2`);
  const unrelated = path.join(f.feed, 'unrelated-test-file');
  for (const p of [abandoned, temp, unrelated]) {
    fs.writeFileSync(p, 'synthetic', { mode: 0o600 });
    fs.utimesSync(p, new Date(epoch - 7_200_000), new Date(epoch - 7_200_000));
  }
  const link = path.join(f.feed, `feed-${'d'.repeat(32)}.json`);
  fs.symlinkSync(unrelated, link);
  f.make().start();
  assert.equal(fs.existsSync(abandoned), false);
  assert.equal(fs.existsSync(temp), false);
  assert.equal(fs.readFileSync(unrelated, 'utf8'), 'synthetic');
  assert.ok(fs.lstatSync(link).isSymbolicLink());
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
