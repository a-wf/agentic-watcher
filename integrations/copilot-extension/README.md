# Agentic Watcher native observer (optional Copilot CLI extension)

An optional, read-only observer that lets Agentic Watcher's pet follow the
**normal interactive terminal Copilot CLI** more precisely than session logs
allow (foreground idle, whole-session idle, an open `ask_user` question).
The packaged app carries these files and, on launch, **copies** them once
into your Copilot CLI user extension folder (see *Automatic placement*
below). It never runs, activates or contacts the extension, and placement
never changes Copilot settings, experimental mode, folder trust,
extension-launch approval or organization policies: whether Copilot loads
it stays with you and Copilot. The one separate, explicit exception is
**Enable Observer Support…** (see *Activation*), which turns on two
documented settings only after you confirm it. Installed files are never
reported as "connected". Without a connected observer the app keeps working from
session logs, labelled as such.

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

## Automatic placement (packaged app only)

`scripts/install-app.sh` bundles `extension.mjs`, `observer-core.mjs`,
`feed-writer.mjs`, the project `LICENSE` and a manifest (one package
revision, `scripts/observer-payload.sh`, plus each file's SHA-256) in
`Agentic Watcher.app/Contents/Resources/CopilotObserver/`;
`scripts/package-release.sh` checks the exact file set and byte parity with
this folder, in the bundle and in the extracted release ZIP. The scripts
never place anything in a Copilot folder (`--no-install` only builds), and
`swift run` has no payload, so it never places anything either.

Because a ZIP user only copies the `.app`, placement happens at the app's
launch, off the main thread, without network access or privilege escalation:

- **Folder**: the Copilot folder chosen on the Pets page (a Watcher-only
  setting), otherwise `COPILOT_HOME` if the app process can see it (an app
  opened from Finder usually cannot see a variable set only in your shell;
  shell startup files are never read), otherwise `~/.copilot`. A chosen or
  `COPILOT_HOME` folder that is missing or unsafe is refused, never replaced
  by the default; a missing `~/.copilot` is not created. Session monitoring
  still reads only `~/.copilot/session-state/`, so a feed from another
  Copilot folder shows as *Connected elsewhere*.
- **Target**: `<folder>/extensions/agentic-watcher-observer/` (a missing
  `extensions` folder is created `0700`; the files are `0600`). The folder,
  `extensions` and the target must be real folders owned by you and not
  writable by others; symlinks and other entries are refused, and existing
  folders are never re-permissioned or repaired.
- **Once, safely**: files are written to a private staging folder in Agentic
  Watcher's data folder (`~/Library/Application Support/
  CopilotAgentsMonitoring/CopilotObserver/`, never where the CLI looks) and
  published with one atomic, non-overwriting rename. A private receipt there
  records the destination, the folder identity, every file's SHA-256 and
  the exact permissions of the folder and each file. If
  anything already exists at the target without a matching receipt — your
  own copy, even a byte-identical one — it is never touched. A copy the app
  placed that later changed (files, owner or any permission bit) is never
  touched either. A Copilot folder on a
  different volume from the data folder is not supported (copy manually).
- **Your decisions stick**: a placed copy you delete is not put back
  automatically (**Install** restores it). **Remove** moves only the
  unchanged copy the app placed out of the CLI's folder into the private
  staging folder, where it is kept whole. A newer bundled revision is
  offered as **Update** (an explicit, atomic swap of the unchanged copy; the
  old copy is kept whole in the staging folder; the CLI may ask you to
  approve the extension again). Nothing downgrades: once a newer revision was placed in a folder,
  an older Agentic Watcher never puts older files back there, not even with
  **Install**. Turning off
  **Set up the observer extension automatically** stops further automatic
  placement without removing anything.
- **Interruptions**: one Agentic Watcher process at a time (a lock file); an
  interrupted placement, update or removal is finished at the next launch
  from its recorded intent, claiming files only when their identity and
  every byte match. A copy that changed during an update or removal is put
  back, or kept in the data folder, never deleted. The app never deletes or
  moves an individual file and never uses the Trash or any path-based move:
  removed or replaced copies are retired whole as `removed-…`, and every
  other leftover — a changed copy, its own unfinished setup files, anything
  of unknown origin, any empty folder (even one it created) — is
  kept whole as `kept-…` in `CopilotObserver/staging/`, each with one
  atomic, non-overwriting rename through that folder's descriptor. The app
  deletes nothing there, not even an empty folder it created.
  **Show Kept Copies** opens that folder and the Pets page counts everything
  in it; review or delete these folders yourself. While 16 entries of any
  kind (including removed or replaced copies) wait, new placements and
  updates pause (nothing is deleted; Remove still works). If its own records cannot be
  read or saved, an action that was running may have been carried out
  partly or fully; nothing is deleted, and Install/Update/Remove stay
  unavailable until the records can be saved (do not delete the data
  folder: it holds your choices and kept copies).
  Failures are retried at
  the next launch or with **Try Again** (no polling, no prompts).

The Pets page shows this placement state (installed, update available, your
own copy, changed, deleted, removed, newer revision placed before, automatic
setup off, folder problems) separately from the observer's connection
status, and never links the two: a live feed may come from any loaded copy
of the observer.

## Activation (yours; the app never activates the observer)

In Agentic Watcher, **Pets → Use the Copilot CLI native observer when
connected** is on by default. That only means the app reads the feed when an
observer Copilot loaded writes it; it never runs the extension or approves
folder-trust or extension-launch prompts. Copilot (the CLI, or Copilot
Desktop's local sessions when they use the same Copilot folder) loads
extensions only when `"experimental": true` and extensions are effectively
on in `<Copilot folder>/settings.json` (an explicit boolean
`extensions.enabled` wins; otherwise a legacy `extensions.mode` of
`disabled`/`load_only` is off; a missing `extensions` is on), and some
organizations disable extensions entirely (nothing in the app bypasses that).

**Enable Observer Support…** (Pets page, and the Getting Started & Help
guide in the app's Settings window) is the only Copilot setting change the
app can make, so no CLI installation is needed. The app *reads* the readiness
of that exact file (the Copilot folder placement uses; read-only, also at
launch) and changes it only after a native confirmation that names the file
and keys, explains that experimental features and every other installed
extension become eligible (still subject to Copilot's own approvals and
policies), and requires confirming that Copilot Desktop and every Copilot CLI
session are quit; Cancel writes nothing. It edits only an existing, safe
`settings.json` (never creates or repairs one; refuses symlinks, hard links,
files not owned by you or writable by others, read-only or oversized files,
non-strict JSON, duplicate keys and unexpected types) with a narrow byte
edit that sets `experimental` and, if needed, `extensions.enabled` to `true`,
keeping every other byte, including `disabledExtensions` (an individually
disabled observer stays disabled: re-enable it in Copilot yourself). Only the
edits shown in the confirmation are ever made (if more is needed by then,
nothing is written). The file is re-checked and swapped in atomically from a
private temporary file in the same folder; no backup is kept. A detected
last-moment change by another program is never reverted or deleted: the
current `settings.json` is left as found and any displaced version is kept
next to it, with its path shown. A client writing the file at the very
last moment is not coordinated with, which is why Copilot must be quit
first. Afterwards reopen Copilot, approve the extension if asked, and start a
new local session: configured is not connected, and only a live feed shows a
connection. The app never restarts or launches Copilot or approves anything. The Pets page shows the effective status from the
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
2. The packaged app places the files for you (above). Otherwise, or for a
   single project, copy the `agentic-watcher-observer/` folder (the three
   non-test `.mjs` files) into a Copilot CLI extension location, e.g. a
   project's `.github/extensions/agentic-watcher-observer/`, or your user
   extension directory (`~/.copilot/extensions/agentic-watcher-observer/`
   per the Copilot CLI's own extension documentation at the time of writing).
3. Use **Enable Observer Support…** (above), or enable experimental
   features and extensions yourself, for example as your Copilot CLI version
   requires (the CLI is optional; the probe used an
   isolated `settings.json` with `"extensions": { "enabled": true }` and the
   `--experimental` flag with CLI 1.0.118; that flag may save the
   experimental setting), and accept Copilot's folder-trust/extension-launch
   prompts yourself. `/extensions` in the CLI lists and manages them.
4. Reopen Copilot Desktop or start the CLI and start a new local session (or
   `/clear`): the observer does not attach to sessions that were already
   running.

To stop: **Remove** on the Pets page (moves it into Agentic Watcher's data folder; or remove the folder yourself, or
disable extensions), and turn off automatic setup if you do not want it
placed in a fresh Copilot folder again. Leftover feed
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
- Placement: `CopilotObserverDeployer(payloadDirectory:appDataDirectory:
  accountHome:environmentHome:)` in CAMCore with disposable folders standing
  in for the payload, Agentic Watcher's data folder and the account home
  (never your real `~/.copilot`).
- The Pets page shows "Native observer: …", the observer's effective
  status (Setup needed / Waiting / Connected / Disconnected) and the status
  source ("Live (native feed)" or "Session log").
