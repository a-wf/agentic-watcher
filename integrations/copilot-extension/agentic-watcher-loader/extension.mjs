// Agentic Watcher observer loader — the fixed Copilot CLI extension entry a
// packaged Agentic Watcher places once, as
// `<copilot home>/extensions/agentic-watcher-observer/extension.mjs`.
//
// It does not change when the app is updated, so normal app updates never
// touch the Copilot folder. At every start (a new session, /clear, a
// foreground session replacement) it:
//
// 1. reads the selection Agentic Watcher records in its private data folder
//    (`~/Library/Application Support/CopilotAgentsMonitoring/CopilotObserver/
//    selection.json`, below the account home's canonical path: real folders
//    only, a single-link file with no group/other access in a folder with no
//    group/other access, both owned by this user). No
//    usable selection, or "paused" (automatic observer updates off), means:
//    stay passive -- no join, nothing written; the app keeps using session
//    logs;
// 2. requires the recorded app bundle folder (`CopilotObserver/`) to be
//    reached through real folders only -- no symbolic link at any path
//    component, so an app moved away whose old path now links to it (even
//    to identical bytes) is refused -- and to be the same folder after
//    everything was read; reads its `manifest.json` once and requires its
//    SHA-256 to equal the one the app recorded (the app
//    verified exactly those bytes, and every file they list, when it
//    selected itself; it never selects a lower revision than the highest it
//    selected before, and the selection carries that high-water mark), and
//    its revision to equal the recorded one;
// 3. reads every implementation module the manifest lists, each once,
//    completely, into memory (single-link regular files, no symlink at the
//    final component, bounded) and requires each SHA-256 to match the
//    manifest -- all before anything is imported. A bundle replaced or
//    modified since the app recorded it (including a half-replaced one, or
//    one replaced at the same path with the same revision) fails here, and
//    the loader stays passive until the app records it again;
// 4. imports those verified bytes from memory (`data:` URLs, the modules'
//    sibling imports pointed at each other's verified copies), so Node never
//    reads the bundle lazily afterwards and cannot mix two app versions;
//    then resolves the CLI-injected SDK itself and calls the
//    implementation's `runObserver` with it, plus a check that stops the
//    running observer (its feed file is removed) within about 5 seconds once
//    the app records "paused". A running observer never switches to other
//    code: a newer implementation loads only in a new session.
//
// Trust: the selection, its folder and the Copilot extension folder holding
// this file are writable only by this user. A process running as this same
// user could change any of them (or the bundle and the selection together),
// so this guards against accidental or partial changes (moved, replaced or
// half-copied apps, stale or older selections) and against other users --
// not against code already running as you. The app's ad-hoc code signature
// identifies no publisher and is not relied on. Nothing here asks for,
// grants or bypasses any permission: the observer registers no tools,
// hooks, commands or permission handlers (it passes no `permissions`
// option), Copilot's own extension approval and sandbox decide whether this
// runs at all, and any refusal (including a sandbox that denies reading the
// app bundle or the selection) just leaves the loader passive. Only
// built-in Node modules. stdout is never written (it is the CLI's JSON-RPC
// channel); a one-line, path-free reason goes to stderr, which the CLI
// keeps in this extension's log.

import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export const SELECTION_FORMAT = 'agentic-watcher-observer-selection';
export const SELECTION_VERSION = 1;
export const SELECTION_NAME = 'selection.json';
export const MANIFEST_FORMAT = 'agentic-watcher-observer-payload';
export const MANIFEST_VERSION = 2;
export const MANIFEST_NAME = 'manifest.json';
export const MAX_SELECTION_BYTES = 4 * 1024;
export const MAX_MANIFEST_BYTES = 8 * 1024;
export const MAX_MODULE_BYTES = 256 * 1024;
export const MAX_MODULES = 8;
export const MAX_REVISION = 1_000_000;
export const MAX_PATH_BYTES = 1024;
const MODULE_NAME = /^[a-z0-9][a-z0-9-]{0,62}\.mjs$/;
const SHA256 = /^[0-9a-f]{64}$/;
/** Static, side-effect and dynamic imports of a sibling (`'./name.mjs'`). */
const SIBLING_IMPORT = /(\bfrom\s*|\bimport\s*\(\s*|\bimport\s+)(['"])\.\/([^'"\\\r\n]*)\2/g;
/** Tells the implementation not to start itself (see its entry). */
const HOSTED = Symbol.for('agentic-watcher.observer.hosted');
/** Set only by tests, to import this file without starting it. */
const NO_START = Symbol.for('agentic-watcher.loader.no-start');

/** A refusal with a fixed, path-free reason (logged to stderr). */
export class LoaderRefusal extends Error {
  constructor(reason) {
    super(reason);
    this.reason = reason;
  }
}

function refuse(reason) {
  throw new LoaderRefusal(reason);
}

/**
 * Agentic Watcher's private deployment folder, under the canonical (real)
 * path of the account database's home folder (the one trusted ancestor
 * that may itself be reached through a link; everything below it must be a
 * real folder, see `realDirectory`).
 */
export function defaultDataDirectory() {
  let home = os.userInfo().homedir;
  try {
    home = fs.realpathSync(home);
  } catch {
    /* refused later by `realDirectory` if it is not a real path */
  }
  return path.join(home, 'Library', 'Application Support', 'CopilotAgentsMonitoring', 'CopilotObserver');
}

/**
 * `{ dev, ino }` of `absolute` if it is a normalized absolute path whose
 * every component, from the root down, is a real folder (`lstat`: no
 * symbolic link anywhere, not only at the last component); null otherwise.
 * The app records canonical paths (`F_GETPATH`, no links; firmlinks such as
 * `/Applications` are real folders), so a link anywhere -- for example the
 * old app path pointed at a moved app -- is refused here.
 */
export function realDirectory(absolute) {
  try {
    if (typeof absolute !== 'string' || !path.isAbsolute(absolute) || path.normalize(absolute) !== absolute
      || (absolute.length > 1 && absolute.endsWith(path.sep))) return null;
    const root = path.parse(absolute).root;
    let current = root;
    let stat = fs.lstatSync(current);
    for (const part of absolute.slice(root.length).split(path.sep)) {
      if (part === '') continue;
      current = path.join(current, part);
      stat = fs.lstatSync(current);
      if (stat.isSymbolicLink() || !stat.isDirectory()) return null;
    }
    return stat.isDirectory() ? { dev: stat.dev, ino: stat.ino } : null;
  } catch {
    return null;
  }
}

function sha256(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function isRevision(value) {
  return Number.isSafeInteger(value) && value >= 1 && value <= MAX_REVISION;
}

/**
 * Reads a whole regular file once through one no-follow descriptor: a
 * single-link regular file of at most `limit` bytes (with `owner`: owned by
 * that user and not accessible to group or others). Null otherwise.
 */
export function readBounded(file, limit, owner = null, device = null) {
  let fd = null;
  try {
    fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    const stat = fs.fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1 || stat.size > limit) return null;
    if (owner !== null && (stat.uid !== owner || (stat.mode & 0o077) !== 0)) return null;
    if (device !== null && BigInt(stat.dev) !== BigInt(device)) return null;
    const buffer = Buffer.alloc(limit + 1);
    let length = 0;
    for (;;) {
      const count = fs.readSync(fd, buffer, length, buffer.length - length, null);
      if (count === 0) break;
      length += count;
      if (length > limit) return null;
    }
    return buffer.subarray(0, length);
  } catch {
    return null;
  } finally {
    if (fd !== null) {
      try {
        fs.closeSync(fd);
      } catch {
        /* ignored */
      }
    }
  }
}

/**
 * The app's current selection: `{ state: 'paused' }`, `{ state: 'none' }`
 * (on, but no app selected), `{ state: 'active', payload, revision,
 * manifest }`, or null when there is no usable selection.
 */
export function readSelection(directory = defaultDataDirectory(), uid = process.getuid()) {
  try {
    // No link anywhere on the path (not just at the last component).
    if (realDirectory(directory) === null) return null;
    const parent = fs.lstatSync(path.dirname(directory));
    if (!parent.isDirectory() || parent.uid !== uid) return null;
    const own = fs.lstatSync(directory);
    if (!own.isDirectory() || own.uid !== uid || (own.mode & 0o077) !== 0) return null;
    const bytes = readBounded(path.join(directory, SELECTION_NAME), MAX_SELECTION_BYTES, uid);
    if (bytes === null) return null;
    const value = JSON.parse(bytes.toString('utf8'));
    if (value === null || typeof value !== 'object' || value.format !== SELECTION_FORMAT
      || value.version !== SELECTION_VERSION) return null;
    if (value.state === 'paused') return { state: 'paused' };
    if (value.state !== 'active') return null;
    const { payload, revision, manifest, highest } = value;
    if (payload === undefined) return { state: 'none' };
    if (typeof payload !== 'string' || !path.isAbsolute(payload) || payload.includes('\0')
      || Buffer.byteLength(payload, 'utf8') > MAX_PATH_BYTES) return null;
    // Never an implementation older than the highest one ever selected.
    if (!isRevision(revision) || !isRevision(highest) || revision < highest) return null;
    if (typeof manifest !== 'string' || !SHA256.test(manifest)) return null;
    return { state: 'active', payload, revision, manifest };
  } catch {
    return null;
  }
}

/**
 * Reads and verifies the selected implementation completely, before any
 * import: the manifest's SHA-256 and revision as recorded, then every
 * listed module's bytes against the manifest. Returns `{ modules, sources }`
 * (module names in dependency order; name -> verified source text).
 */
export function readImplementation(selection) {
  // The recorded folder itself, reached through real folders only: a moved
  // app whose old path became a link (even to identical bytes) is refused
  // here, before anything is read.
  const folder = realDirectory(selection.payload);
  if (folder === null) refuse('selected app bundle not readable (missing, or reached through a link); staying passive');
  const manifestBytes = readBounded(path.join(selection.payload, MANIFEST_NAME), MAX_MANIFEST_BYTES, null, folder.dev);
  if (manifestBytes === null) refuse('selected app bundle not readable; staying passive');
  if (sha256(manifestBytes) !== selection.manifest) {
    refuse('selected app bundle changed since Agentic Watcher recorded it; staying passive');
  }
  let manifest = null;
  try {
    manifest = JSON.parse(manifestBytes.toString('utf8'));
  } catch {
    refuse('manifest invalid; staying passive');
  }
  if (manifest === null || typeof manifest !== 'object' || manifest.format !== MANIFEST_FORMAT
    || manifest.version !== MANIFEST_VERSION || manifest.revision !== selection.revision) {
    refuse('manifest invalid; staying passive');
  }
  const { modules, files } = manifest;
  if (!Array.isArray(modules) || modules.length < 1 || modules.length > MAX_MODULES
    || files === null || typeof files !== 'object') refuse('manifest invalid; staying passive');
  const sources = new Map();
  for (const name of modules) {
    if (typeof name !== 'string' || !MODULE_NAME.test(name) || sources.has(name)) {
      refuse('manifest invalid; staying passive');
    }
    const expected = Object.hasOwn(files, name) ? files[name] : null;
    if (typeof expected !== 'string' || !SHA256.test(expected)) refuse('manifest invalid; staying passive');
    const bytes = readBounded(path.join(selection.payload, name), MAX_MODULE_BYTES, null, folder.dev);
    if (bytes === null || sha256(bytes) !== expected) {
      refuse('selected app bundle changed since Agentic Watcher recorded it; staying passive');
    }
    sources.set(name, bytes.toString('utf8'));
  }
  // Still the same real folder after every byte was read (a path swapped
  // meanwhile is refused; nothing is imported from what was read).
  const after = realDirectory(selection.payload);
  if (after === null || after.dev !== folder.dev || after.ino !== folder.ino) {
    refuse('selected app bundle changed since Agentic Watcher recorded it; staying passive');
  }
  return { modules, sources };
}

/**
 * Links verified sources into `data:` modules in manifest order: every
 * sibling import (`'./name.mjs'`) must name a module listed earlier and is
 * pointed at that module's in-memory copy. Returns the last (main) module's
 * URL. Other specifiers (`node:` built-ins) are left as they are.
 */
export function linkModules(modules, sources) {
  const urls = new Map();
  for (const name of modules) {
    const source = sources.get(name);
    if (typeof source !== 'string') refuse('manifest invalid; staying passive');
    const linked = source.replace(SIBLING_IMPORT, (match, prefix, quote, target) => {
      const url = urls.get(target);
      if (url === undefined) refuse('module order invalid; staying passive');
      return `${prefix}${quote}${url}${quote}`;
    });
    urls.set(name, `data:text/javascript;base64,${Buffer.from(linked, 'utf8').toString('base64')}`);
  }
  return urls.get(modules[modules.length - 1]);
}

function note(reason) {
  try {
    process.stderr.write(`[agentic-watcher-loader] ${reason}\n`);
  } catch {
    /* ignored */
  }
}

/**
 * Starts the selected observer, or stays passive. Returns `'started'` or the
 * fixed reason it did not. Never throws. `directory`, `uid` and `importSdk`
 * are seams for tests; in the CLI the SDK is the injected
 * `@microsoft/copilot-sdk`, resolved here (never by a path).
 */
export async function startLoader({
  directory = defaultDataDirectory(),
  uid = process.getuid(),
  importSdk = () => import('@microsoft/copilot-sdk/extension'),
} = {}) {
  try {
    const selection = readSelection(directory, uid);
    if (selection === null) refuse('no usable selection from Agentic Watcher; staying passive');
    if (selection.state === 'paused') refuse('observer paused in Agentic Watcher; staying passive');
    if (selection.state !== 'active') refuse('no observer selected in Agentic Watcher; staying passive');
    const { modules, sources } = readImplementation(selection);
    const main = linkModules(modules, sources);
    globalThis[HOSTED] = true;
    const implementation = await import(main);
    if (typeof implementation.runObserver !== 'function') refuse('selected observer has no entry point; staying passive');
    const { joinSession } = await importSdk();
    const stillSelected = () => readSelection(directory, uid)?.state === 'active';
    await implementation.runObserver({ joinSession, stillSelected });
    return 'started';
  } catch (error) {
    const reason = error instanceof LoaderRefusal ? error.reason : 'observer could not be loaded; staying passive';
    note(reason);
    return reason;
  }
}

if (globalThis[NO_START] !== true) await startLoader();
