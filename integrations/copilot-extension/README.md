# Agentic Watcher native observer (optional Copilot CLI extension)

An optional, read-only observer that lets Agentic Watcher's pet follow the
**normal interactive terminal Copilot CLI** more precisely than session logs
allow (foreground idle, whole-session idle, an open `ask_user` question).
It is **not** installed, activated or launched by the app, and nothing in
this repository is placed where the CLI discovers extensions automatically.
Without it the app keeps working from session logs, labelled as such.

Files (`agentic-watcher-observer/`):

- `extension.mjs` — entry point: `joinSession()` + one `session.on(...)`
  listener. Registers no tools, hooks, commands, canvases, permission or
  question handlers; never sends messages, context, answers or approvals.
  No `extension.json`: request-driven activation would keep a pure observer
  dormant, so the CLI starts it eagerly.

  Permission note (pinned public SDK commit
  `0057fcf340feaf44d5340f9ddbef7d66459dd178`): `joinSession()` passes
  `config.permissions?.onRequest ?? defaultJoinSessionPermissionHandler`
  (`nodejs/src/extension.ts`); this observer passes no `permissions` option,
  so no handler of ours exists. The SDK default is
  `() => ({ kind: "no-result" })` (`nodejs/src/types.ts`,
  `defaultJoinSessionPermissionHandler`). On `permission.requested` the
  session runs the handler and, for `no-result`, returns before any RPC
  (`nodejs/src/session.ts`, `_executePermissionAndRespond`:
  `if (result.kind === "no-result") { return; }`), i.e. it never calls
  `handlePendingPermissionRequest`. Requests already resolved by a hook are
  skipped before that (`if (resolvedByHook) return;`). The SDK README's
  decision table documents `"no-result"` as "Suppress this SDK client's
  response so another connected client can answer the pending request"
  (`nodejs/README.md`). So the observer never approves, denies or answers a
  permission; the CLI's native prompt flow decides. (The SDK's
  `user-not-available` fallback applies only if a handler throws or its
  response delivery fails; the default handler returns a constant and
  responds to nothing.) This is source/documentation-backed; a live
  permission prompt with the observer loaded was not tested.
- `observer-core.mjs` — pure normalization (no I/O): allowlisted reads,
  in-memory exact joins, the bounded document.
- `feed-writer.mjs` — writes/removes the private feed file (built-in Node
  modules only; no network, server, socket, shell or child process).

It uses only built-in Node modules and the CLI-injected
`@microsoft/copilot-sdk`. There is nothing to `npm install`.

## What it writes

One file per observer process:
`~/Library/Application Support/CopilotAgentsMonitoring/NativeFeed/feed-<random>.json`
(directory exactly `0700`, file exactly `0600`, replaced atomically, at most
16 KiB, removed when the observer stops; abandoned files older than an hour
are pruned by the next observer). The directory is created only inside an
existing Agentic Watcher data directory and is never re-permissioned or
repaired; it is re-verified (real directory, owner, mode, and unchanged
identity right before publishing) on every write, cleanup and prune, so a
directory later replaced by a symlink or another folder receives nothing. Schema (version 1) is
documented in `macos/CopilotAgentsMonitoring/Sources/CAMCore/Pets/PetNativeFeed.swift`.
It contains only:

- fixed enums (`review` / `plan_test` / `other`), booleans, integer epoch
  milliseconds, a write counter and a heartbeat;
- 128-bit SHA-256 digests needed for exact joins: the Copilot `session-state`
  directory identity (device:inode), the session (with that identity), and
  sub-agents (the app's existing per-session agent digest).

Never written: prompts, messages, question text or schema, answers, URLs,
commands or arguments, tool results, code, file paths, agent/tool/model
names, credentials, or raw session/agent/request/tool-call IDs. The observer
process **does receive full SDK event payloads in memory** (that is how the
SDK works); `observer-core.mjs` reads only the fields listed in
`READ_FIELDS` and keeps raw request/tool-call IDs in memory only to close
exactly the request they opened.

Same-user processes can write files in that directory too: the feed is a
privacy/robustness boundary, not authentication. The app fails closed on
anything malformed, oversize, stale, disconnected, rolled back, unowned or
not matching a session under its already approved `~/.copilot/session-state/`
root, and then uses session logs only (never "idle" or "finished").

## Signals and their verification status

| Signal | Meaning in the app | Status |
| --- | --- | --- |
| `assistant.turn_start`, `tool.execution_start`, `subagent.started` | work of the root or that exact sub-agent | live-observed (turn start), same records as logs |
| `assistant.turn_end` | **not used** — a model turn end, not idle or success | live-observed; turn IDs repeat across prompts |
| root `assistant.idle` | foreground idle of the root only (sub-agents and other sessions unaffected; `aborted` kept, never success) | live-observed (CLI 1.0.118) |
| `session.idle` | whole-session quiescence (every actor of that session) | live-observed (CLI 1.0.118, `mode: interactive`) |
| `subagent.completed` / `subagent.failed` | that sub-agent's actor ended (not success) | schema + existing log contract |
| `ask_user` `tool.execution_start` → `elicitation.requested` (same `toolCallId` **and the same actor** — root or the exact sub-agent `agentId` — no `elicitationSource`, form mode) | **Input requested** | open join live-observed for the root; sub-agent attribution of these events is per the schema's envelope, not live-verified |
| `elicitation.completed` / `human_response.recorded` (same `requestId` from the same actor), or that actor's own ask call `tool.execution_complete` | request closed (never "answered") | documented (pinned public SDK schema), **not live-verified**; a closure attributed to another actor (including a missing actor for a sub-agent's request) closes nothing |
| that sub-agent's `subagent.completed`/`failed`; `session.start`/`resume`/`shutdown` | request context abandoned (lifecycle termination/reset; never "answered") | schema + existing log contract |
| `assistant.idle`, `session.idle` | **never** close a question: an open question with no exact resolution stays "Input requested" (conservative) | idle live-observed; idle-with-open-question not observed |
| `permission.*` | **not used** (`permission.requested` can precede automatic approval or hooks) | not tested |

Not verified live: that the terminal visibly shows the question, any
end-to-end answer/completion delivery, and permission prompts. The app never
claims a human saw or answered anything. A stale or lost feed shows the
session from logs ("Session log"), not as answered, idle or finished. The
observer does not attach to sessions started before it, cannot recover events
it missed, and is reloaded by the CLI on `/clear` or a foreground session
replacement.

## Optional activation (manual; the app never does this)

In Agentic Watcher, **Pets → Use the Copilot CLI native observer when
connected** is on by default. That only means the app reads the feed when an
observer you set up writes it; it never copies these files, changes Copilot
CLI settings, enables experimental mode or approves folder-trust or
extension-launch prompts. The Pets page shows the effective status from the
latest pass: *Setup needed* (no `NativeFeed` folder yet), *Waiting for a
connection* (folder exists, no observer writing now), *Connected* (live feeds
for N sessions; other recent sessions without one are counted as using
session logs — sessions started before the observer loaded are never
observed), *Disconnected* or *Connected elsewhere* (session logs), or a
refused/unreadable folder. Turning the setting off makes the app ignore the
feed entirely.

Only if you want it, and at your own discretion (extensions run code inside
your CLI sessions):

1. Agentic Watcher must have run at least once (it creates
   `~/Library/Application Support/CopilotAgentsMonitoring/`).
2. Copy the `agentic-watcher-observer/` folder (the three non-test `.mjs`
   files) into a Copilot CLI extension location, e.g. a project's
   `.github/extensions/agentic-watcher-observer/`, or your user extension
   directory (`~/.copilot/extensions/agentic-watcher-observer/` per the
   Copilot CLI's own extension documentation at the time of writing).
3. Enable extensions as your Copilot CLI version requires (the probe used an
   isolated `settings.json` with `"extensions": { "enabled": true }` and the
   `--experimental` flag with CLI 1.0.118; that flag may save the
   experimental setting) and accept the CLI's folder-trust/extension-launch
   prompts yourself. `/extensions` in the CLI lists and manages them.
4. Start a new session (or `/clear`): the observer does not attach to
   sessions that were already running.

To stop: remove the copied folder (or disable extensions). Leftover feed
files are ignored after 30 s and pruned by a later observer; you may also
delete the `NativeFeed` folder. In Protected Mode or with other filesystem
restrictions the observer may be unable to write; the app then simply uses
session logs.

## Checking it (developers)

- `node --test` against `observer-core.mjs` / `feed-writer.mjs` with
  synthetic events and a temporary directory (`FeedWriter` accepts
  `appDataDirectory`, `sessionStateDirectory`, `now`, `uid`, `writer` and
  `timers: false`).
- The app side: `PetNativeFeed.parse(_:now:)` / `PetNativeFeed.read(...)`
  in CAMCore with a test store directory (`StoreLocation.directory`).
- The Pets page shows "Native observer: …", the observer's effective
  status (Setup needed / Waiting / Connected / Disconnected) and the status
  source ("Live (native feed)" or "Session log").
