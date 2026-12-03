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
// directory, and removes it on exit. A packaged Agentic Watcher may copy
// these files into the CLI's user extension folder, but never runs,
// activates or approves them; see ../README.md.
//
// The CLI loads this file eagerly (no `extension.json`: request-driven
// activation would keep a pure observer dormant). It does not attach to
// sessions that were running before it started, cannot recover events it
// missed, and is reloaded by the CLI on /clear or a foreground session
// replacement (a new writer then starts).

import { FeedWriter } from './feed-writer.mjs';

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
  const { joinSession } = await import('@microsoft/copilot-sdk/extension');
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
  // Disconnect: the CLI's stdio closed or the parent process went away.
  // The file is removed (absence or staleness is never idle or success).
  process.stdin.once('close', stop);
  const watchdog = setInterval(() => {
    if (process.ppid !== parent) {
      clearInterval(watchdog);
      stop();
    }
  }, 5_000);
  watchdog.unref();
} catch {
  // No SDK, no session or a refused join: stay silent and write nothing.
  stop();
}
