// Agentic Watcher native observer — Copilot CLI extension entry point.
//
// A pure observer for the normal interactive terminal CLI: it joins the
// current foreground session and listens to its events. It registers no
// tools, hooks, commands, canvases, permission or question handlers, and
// never sends messages, context, answers or approvals. It passes no
// `permissions` option; the SDK's own default join handler returns
// `{ kind: "no-result" }`, for which the SDK sends no permission response at
// all (pinned SDK 0057fcf3: extension.ts `joinSession`, types.ts
// `defaultJoinSessionPermissionHandler`, session.ts
// `_executePermissionAndRespond`), so the CLI's native prompt flow decides.
// See ../README.md.
//
// It writes only the bounded metadata document described in
// `observer-core.mjs` / `feed-writer.mjs` into Agentic Watcher's data
// directory, and removes it on exit (plus, in a separate file older apps
// ignore, a partial usage preview: bounded token counts seen since this
// observer joined, never model names, IDs, text or cost).
//
// Two ways to run it, same code:
// - A manual copy of this folder runs on its own: the CLI imports this
//   file, which resolves the CLI-injected SDK itself (bottom of the file).
// - A packaged Agentic Watcher instead places a small fixed loader
//   (`../agentic-watcher-loader/extension.mjs`) that reads these modules
//   from the app bundle the app selected, verifies every byte against the
//   app's recorded manifest, imports them from memory and calls
//   `runObserver` with the SDK it resolved itself. Either way the app never
//   runs, activates or approves anything; see ../README.md.
//
// The CLI loads its entry eagerly (no `extension.json`: request-driven
// activation would keep a pure observer dormant). It does not attach to
// sessions that were running before it started, cannot recover events it
// missed, and is reloaded by the CLI on /clear or a foreground session
// replacement (a new writer then starts).

import { FeedWriter } from './feed-writer.mjs';

/** Set by the loader before it imports this module (see the loader). */
const HOSTED = Symbol.for('agentic-watcher.observer.hosted');

/**
 * Joins the current foreground session with the given `joinSession` (the
 * CLI-injected SDK's, resolved by the caller) and writes the feed until the
 * CLI disconnects, the parent process changes, or `stillSelected()` (given
 * by the loader only: false once the app paused the observer) stops
 * returning true -- checked every 5 seconds. Then the feed file is removed
 * and this process stays passive until the CLI reloads it; it never
 * resumes by itself. Never throws.
 */
export async function runObserver({ joinSession, stillSelected = null } = {}) {
  let writer = null;
  const parent = process.ppid;

  function stop() {
    try {
      writer?.close();
    } catch {
      /* never throw into the CLI */
    }
  }

  process.once('exit', stop);
  process.once('SIGTERM', () => {
    stop();
    process.exit(0);
  });

  try {
    if (typeof joinSession !== 'function') throw new Error('no SDK');
    const session = await joinSession();
    writer = new FeedWriter({ sessionId: session.sessionId });
    session.on((event) => {
      try {
        writer?.observe(event);
      } catch {
        /* ignored: the observer must never disturb the session */
      }
    });
    writer.start();
    // Disconnect: the CLI's stdio closed or the parent process went away;
    // or (loader only) the app paused the observer. The file is removed
    // (absence or staleness is never idle or success).
    process.stdin.once('close', stop);
    const watchdog = setInterval(() => {
      let keep = process.ppid === parent;
      if (keep && typeof stillSelected === 'function') {
        try {
          keep = stillSelected() === true;
        } catch {
          keep = false;
        }
      }
      if (!keep) {
        clearInterval(watchdog);
        stop();
      }
    }, 5_000);
    watchdog.unref();
  } catch {
    // No SDK, no session or a refused join: stay silent and write nothing.
    stop();
  }
}

// Standalone (a manual copy): resolve the CLI-injected SDK here. When the
// app's loader imported this module it calls `runObserver` itself.
if (globalThis[HOSTED] !== true) {
  try {
    const { joinSession } = await import('@microsoft/copilot-sdk/extension');
    await runObserver({ joinSession });
  } catch {
    /* stay silent and write nothing */
  }
}
