// Agentic Watcher native observer — local feed file writer.
//
// Writes one private, bounded activity document per observer process into
// the Agentic Watcher data directory (`NativeFeed/feed-<writer>.json`, mode
// 0600, directory 0700) and, beside it, an optional partial usage preview
// (`NativeFeed/usage-<writer>.json`, same protections; ignored by older
// apps, which read `feed-*.json` only), and removes both when the observer
// stops. Only
// built-in Node modules; no network, server, socket, shell or child
// process. Every path and clock is injectable for tests.

import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { ObserverState, USAGE_TYPES, homeDigest, homeIdentity, sessionDigest } from './observer-core.mjs';

export const FEED_DIRECTORY_NAME = 'NativeFeed';
export const MAX_FILE_BYTES = 16 * 1024;
export const HEARTBEAT_MS = 10_000;
export const WRITE_DELAY_MS = 250;
/** Abandoned feed files (a killed observer) older than this are removed. */
export const STALE_FEED_MS = 60 * 60_000;
export const STALE_TEMP_MS = 5 * 60_000;
const MAX_LISTED = 256;
/** The usage document is small; anything larger is not written. */
export const MAX_USAGE_FILE_BYTES = 4 * 1024;
const FEED_NAME = /^(?:feed|usage)-[0-9a-f]{32}\.json$/;
const TEMP_NAME = /^\.tmp-[0-9a-f]{32}-u?[0-9]{1,16}$/;
/** File kinds: activity (`feed-`) and the optional usage preview (`usage-`). */
const KINDS = Object.freeze({
  feed: Object.freeze({ prefix: 'feed', temp: '', maxBytes: MAX_FILE_BYTES }),
  usage: Object.freeze({ prefix: 'usage', temp: 'u', maxBytes: MAX_USAGE_FILE_BYTES }),
});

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
 * Atomically replaces `feed-<writer>.json` (or, with `kind` `'usage'`,
 * `usage-<writer>.json`) (exclusive no-follow temporary file, then rename).
 * With `verified` (from `verifyFeedDirectory`) the directory identity is
 * checked again right before publishing; a swap meanwhile abandons the
 * write.
 */
export function writeFeedFile(feedDirectory, writer, seq, document, verified = null, recheck = () => true, kind = 'feed') {
  const spec = KINDS[kind];
  if (spec === undefined) return false;
  const text = JSON.stringify(document);
  if (Buffer.byteLength(text, 'utf8') > spec.maxBytes) return false;
  const temp = path.join(feedDirectory, `.tmp-${writer}-${spec.temp}${seq}`);
  const target = path.join(feedDirectory, `${spec.prefix}-${writer}.json`);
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
 * Removes this writer's own feed file (or, with `kind` `'usage'`, its usage
 * file; a regular file only). Callers verify the directory first
 * (`verifyFeedDirectory`).
 */
export function removeFeedFile(feedDirectory, writer, kind = 'feed') {
  const spec = KINDS[kind];
  if (spec === undefined) return;
  const target = path.join(feedDirectory, `${spec.prefix}-${writer}.json`);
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
    // The usage preview window starts when this observer joined: events
    // before it (or while it is not listening) are never seen.
    this.state = new ObserverState(sessionId, { connectedAt: Math.trunc(now()), now });
    /**
     * The `session-state` identity the usage preview belongs to, bound when
     * this observer joined. It is checked again right before every usage
     * event is processed and on every write; a missing directory or any
     * other identity (even if the original one comes back later) disables
     * the preview for the rest of this process (`disableUsage`): which root
     * a call belonged to can then no longer be established, so nothing is
     * guessed, re-attributed or restarted. Activity is unaffected.
     */
    this.usageIdentity = readHomeIdentity(sessionStateDirectory);
    if (this.usageIdentity === null) this.state.disableUsage();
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
      // Root check at processing time, before a usage event can count.
      if (event !== null && typeof event === 'object' && USAGE_TYPES.has(event.type)) {
        changed = this.checkUsageRoot(readHomeIdentity(this.sessionStateDirectory));
      }
      changed = this.state.observe(event) || changed;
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

  /**
   * Disables the usage preview unless `identity` is the bound root;
   * returns whether that changed anything (then the usage file is removed
   * by the next write).
   */
  checkUsageRoot(identity) {
    if (identity !== null && identity === this.usageIdentity) return false;
    this.usageIdentity = null;
    return this.state.disableUsage();
  }

  /** Writes the current document (heartbeat); returns whether it was written. */
  flush() {
    if (this.closed) return false;
    try {
      // The usage preview's root is checked on every flush first, even when
      // nothing can be written below (memory only; a missing or other root
      // disables the preview for good).
      const identity = readHomeIdentity(this.sessionStateDirectory);
      this.checkUsageRoot(identity);
      // Re-validated on every write: a path checked earlier may have been
      // replaced (e.g. by a symlink); then nothing is written anywhere.
      this.feedDirectory = prepareFeedDirectory(this.appDataDirectory, this.uid);
      const verified = this.feedDirectory === null ? null : verifyFeedDirectory(this.appDataDirectory, this.uid);
      if (verified === null) {
        this.feedDirectory = null;
        return false;
      }
      if (identity === null) {
        // Nothing could be matched: an old document must not stay fresh.
        removeFeedFile(verified.path, this.writer);
        removeFeedFile(verified.path, this.writer, 'usage');
        return false;
      }
      this.seq += 1;
      const header = {
        writer: this.writer,
        generation: this.generation,
        seq: this.seq,
        heartbeatAt: Math.trunc(this.now()),
        home: homeDigest(identity),
        session: sessionDigest(identity, this.sessionId),
      };
      const recheck = () => stillSameDirectory(verified, this.appDataDirectory, this.uid);
      // Activity first, in the unchanged version 1 document every app reads.
      const written = writeFeedFile(
        verified.path, this.writer, this.seq, this.state.document({ ...header, connected: true }), verified, recheck,
      );
      // Then the optional usage preview in its own file; its outcome never
      // affects the activity write. Without a preview (or when the activity
      // write failed) no usage file is left behind.
      let usage = null;
      try {
        usage = written ? this.state.usageDocument(header) : null;
      } catch {
        usage = null;
      }
      if (usage === null || !writeFeedFile(verified.path, this.writer, this.seq, usage, verified, recheck, 'usage')) {
        // Cleanup only inside the directory that still verifies now.
        if (recheck()) removeFeedFile(verified.path, this.writer, 'usage');
      }
      return written;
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
    if (verified !== null) {
      removeFeedFile(verified.path, this.writer);
      removeFeedFile(verified.path, this.writer, 'usage');
    }
    this.feedDirectory = null;
  }
}
