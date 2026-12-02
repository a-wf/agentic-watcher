// Agentic Watcher native observer — local feed file writer.
//
// Writes one private, bounded document per observer process into the
// Agentic Watcher data directory (`NativeFeed/feed-<writer>.json`, mode
// 0600, directory 0700) and removes it when the observer stops. Only
// built-in Node modules; no network, server, socket, shell or child
// process. Every path and clock is injectable for tests.

import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { ObserverState, homeDigest, homeIdentity, sessionDigest } from './observer-core.mjs';

export const FEED_DIRECTORY_NAME = 'NativeFeed';
export const MAX_FILE_BYTES = 16 * 1024;
export const HEARTBEAT_MS = 10_000;
export const WRITE_DELAY_MS = 250;
/** Abandoned feed files (a killed observer) older than this are removed. */
export const STALE_FEED_MS = 60 * 60_000;
export const STALE_TEMP_MS = 5 * 60_000;
const MAX_LISTED = 256;
const FEED_NAME = /^feed-[0-9a-f]{32}\.json$/;
const TEMP_NAME = /^\.tmp-[0-9a-f]{32}-[0-9]{1,16}$/;

/**
 * The app's data directory (`~/Library/Application Support/
 * CopilotAgentsMonitoring`), from the account database like the app.
 */
export function defaultAppDataDirectory() {
  return path.join(os.userInfo().homedir, 'Library', 'Application Support', 'CopilotAgentsMonitoring');
}

/** The Copilot `session-state` directory this CLI uses. */
export function defaultSessionStateDirectory(env = process.env) {
  const home = typeof env.COPILOT_HOME === 'string' && path.isAbsolute(env.COPILOT_HOME)
    ? env.COPILOT_HOME
    : path.join(os.homedir(), '.copilot');
  return path.join(home, 'session-state');
}

/** Canonical identity of a real `session-state` directory, else null. */
export function readHomeIdentity(sessionStateDirectory) {
  try {
    const stat = fs.lstatSync(sessionStateDirectory, { bigint: true });
    if (!stat.isDirectory() || stat.isSymbolicLink()) return null;
    return homeIdentity(stat);
  } catch {
    return null;
  }
}

function isPrivateDirectory(stat, uid) {
  return stat.isDirectory() && !stat.isSymbolicLink() && stat.uid === uid && (stat.mode & 0o777) === 0o700;
}

function isOwnedRealDirectory(stat, uid) {
  return stat.isDirectory() && !stat.isSymbolicLink() && stat.uid === uid;
}

/**
 * Verifies, without creating or changing anything, that the feed directory
 * is a real directory (not a symlink) with mode exactly 0700 owned by this
 * user inside a real app data directory owned by this user. Returns
 * `{ path, dev, ino }` or null. Called before every write, cleanup and
 * prune: a pathname validated earlier is never trusted later.
 */
export function verifyFeedDirectory(appDataDirectory, uid = process.getuid()) {
  try {
    if (!isOwnedRealDirectory(fs.lstatSync(appDataDirectory), uid)) return null;
    const feed = path.join(appDataDirectory, FEED_DIRECTORY_NAME);
    const stat = fs.lstatSync(feed, { bigint: true });
    if (!isPrivateDirectory({
      isDirectory: () => stat.isDirectory(), isSymbolicLink: () => stat.isSymbolicLink(),
      uid: Number(stat.uid), mode: Number(stat.mode),
    }, uid)) return null;
    return { path: feed, dev: stat.dev, ino: stat.ino };
  } catch {
    return null;
  }
}

/** The same directory as `verified` is still at its path (no swap since). */
function stillSameDirectory(verified, appDataDirectory, uid) {
  const again = verifyFeedDirectory(appDataDirectory, uid);
  return again !== null && again.dev === verified.dev && again.ino === verified.ino;
}

/**
 * The feed directory, created (0700) only inside an existing app data
 * directory owned by this user, then verified (`verifyFeedDirectory`).
 * Null when Agentic Watcher has no data directory or the feed directory is
 * not a private real directory (it is never re-permissioned or repaired).
 */
export function prepareFeedDirectory(appDataDirectory, uid = process.getuid()) {
  try {
    if (!isOwnedRealDirectory(fs.lstatSync(appDataDirectory), uid)) return null;
    try {
      fs.mkdirSync(path.join(appDataDirectory, FEED_DIRECTORY_NAME), { mode: 0o700 });
    } catch (error) {
      if (error?.code !== 'EEXIST') return null;
    }
    return verifyFeedDirectory(appDataDirectory, uid)?.path ?? null;
  } catch {
    return null;
  }
}

/**
 * Atomically replaces `feed-<writer>.json` (exclusive no-follow temporary
 * file, then rename). With `verified` (from `verifyFeedDirectory`) the
 * directory identity is checked again right before publishing; a swap
 * meanwhile abandons the write.
 */
export function writeFeedFile(feedDirectory, writer, seq, document, verified = null, recheck = () => true) {
  const text = JSON.stringify(document);
  if (Buffer.byteLength(text, 'utf8') > MAX_FILE_BYTES) return false;
  const temp = path.join(feedDirectory, `.tmp-${writer}-${seq}`);
  const target = path.join(feedDirectory, `feed-${writer}.json`);
  let fd = null;
  try {
    const flags = fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL | fs.constants.O_NOFOLLOW;
    fd = fs.openSync(temp, flags, 0o600);
    const opened = fs.fstatSync(fd, { bigint: true });
    if (verified !== null && opened.dev !== verified.dev) throw new Error('directory changed');
    fs.writeSync(fd, text);
    fs.closeSync(fd);
    fd = null;
    if (!recheck()) throw new Error('directory changed');
    fs.renameSync(temp, target);
    return true;
  } catch {
    if (fd !== null) {
      try { fs.closeSync(fd); } catch { /* ignored */ }
    }
    try { fs.unlinkSync(temp); } catch { /* ignored */ }
    return false;
  }
}

/**
 * Removes this writer's own feed file (a regular file only). Callers verify
 * the directory first (`verifyFeedDirectory`).
 */
export function removeFeedFile(feedDirectory, writer) {
  const target = path.join(feedDirectory, `feed-${writer}.json`);
  try {
    if (fs.lstatSync(target).isFile()) fs.unlinkSync(target);
  } catch { /* already gone */ }
}

/**
 * Removes abandoned feed and temporary files of this user (bounded).
 * Callers verify the directory first (`verifyFeedDirectory`).
 */
export function pruneStaleFiles(feedDirectory, now = Date.now(), uid = process.getuid()) {
  let names;
  try {
    names = fs.readdirSync(feedDirectory).slice(0, MAX_LISTED);
  } catch {
    return;
  }
  for (const name of names) {
    const limit = FEED_NAME.test(name) ? STALE_FEED_MS : TEMP_NAME.test(name) ? STALE_TEMP_MS : null;
    if (limit === null) continue;
    const file = path.join(feedDirectory, name);
    try {
      const stat = fs.lstatSync(file);
      if (stat.isFile() && stat.uid === uid && now - stat.mtimeMs > limit) fs.unlinkSync(file);
    } catch { /* ignored */ }
  }
}

/**
 * One observer process's writer: feeds SDK events to the memory-only
 * state, writes the document shortly after changes and on a heartbeat,
 * and removes its file on `close()`. Never throws to its caller.
 */
export class FeedWriter {
  constructor({
    sessionId,
    appDataDirectory = defaultAppDataDirectory(),
    sessionStateDirectory = defaultSessionStateDirectory(),
    now = () => Date.now(),
    uid = process.getuid(),
    writer = randomBytes(16).toString('hex'),
    timers = true,
  }) {
    this.state = new ObserverState(sessionId);
    this.sessionId = sessionId;
    this.appDataDirectory = appDataDirectory;
    this.sessionStateDirectory = sessionStateDirectory;
    this.now = now;
    this.uid = uid;
    this.writer = writer;
    this.generation = 1;
    this.seq = 0;
    this.timers = timers;
    this.pendingWrite = null;
    this.heartbeat = null;
    this.feedDirectory = null;
    this.closed = false;
  }

  start() {
    this.feedDirectory = prepareFeedDirectory(this.appDataDirectory, this.uid);
    const verified = this.feedDirectory === null ? null : verifyFeedDirectory(this.appDataDirectory, this.uid);
    if (verified !== null) pruneStaleFiles(verified.path, this.now(), this.uid);
    this.flush();
    if (this.timers) {
      this.heartbeat = setInterval(() => this.flush(), HEARTBEAT_MS);
      this.heartbeat.unref?.();
    }
  }

  /** One SDK event (allowlisted reads only; see `observer-core.mjs`). */
  observe(event) {
    if (this.closed) return;
    let changed = false;
    try {
      changed = this.state.observe(event);
    } catch {
      return;
    }
    if (!changed) return;
    if (!this.timers) return;
    if (this.pendingWrite === null) {
      this.pendingWrite = setTimeout(() => {
        this.pendingWrite = null;
        this.flush();
      }, WRITE_DELAY_MS);
      this.pendingWrite.unref?.();
    }
  }

  /** Writes the current document (heartbeat); returns whether it was written. */
  flush() {
    if (this.closed) return false;
    try {
      // Re-validated on every write: a path checked earlier may have been
      // replaced (e.g. by a symlink); then nothing is written anywhere.
      this.feedDirectory = prepareFeedDirectory(this.appDataDirectory, this.uid);
      const verified = this.feedDirectory === null ? null : verifyFeedDirectory(this.appDataDirectory, this.uid);
      if (verified === null) {
        this.feedDirectory = null;
        return false;
      }
      const identity = readHomeIdentity(this.sessionStateDirectory);
      if (identity === null) {
        // Nothing could be matched: an old document must not stay fresh.
        removeFeedFile(verified.path, this.writer);
        return false;
      }
      this.seq += 1;
      const document = this.state.document({
        writer: this.writer,
        generation: this.generation,
        seq: this.seq,
        heartbeatAt: Math.trunc(this.now()),
        connected: true,
        home: homeDigest(identity),
        session: sessionDigest(identity, this.sessionId),
      });
      return writeFeedFile(
        verified.path, this.writer, this.seq, document, verified,
        () => stillSameDirectory(verified, this.appDataDirectory, this.uid),
      );
    } catch {
      return false;
    }
  }

  /** Stops writing and removes this writer's file (absence is never idle). */
  close() {
    if (this.closed) return;
    this.closed = true;
    if (this.pendingWrite !== null) clearTimeout(this.pendingWrite);
    if (this.heartbeat !== null) clearInterval(this.heartbeat);
    this.pendingWrite = null;
    this.heartbeat = null;
    // Cleanup only inside a directory that verifies now (never created).
    const verified = verifyFeedDirectory(this.appDataDirectory, this.uid);
    if (verified !== null) removeFeedFile(verified.path, this.writer);
    this.feedDirectory = null;
  }
}
