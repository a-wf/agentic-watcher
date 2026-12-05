# Agentic Watcher native observer (optional Copilot CLI extension)

An optional, read-only observer that lets Agentic Watcher's pet follow the
**normal interactive terminal Copilot CLI** more precisely than session logs
allow (foreground idle, whole-session idle, an open `ask_user` question).
The packaged app carries these files and, on launch, places a small fixed
**loader** entry once in your Copilot CLI user extension folder; in each new
Copilot session that loader verifies and loads the observer bundled with the
app you opened (see *Automatic placement* below), so app updates never
change the Copilot folder. The app never runs, activates or contacts the
extension, and placement
never changes Copilot settings, experimental mode, folder trust,
extension-launch approval or organization policies: whether Copilot loads
it stays with you and Copilot. The one separate, explicit exception is
**Enable Observer Support…** (see *Activation*), which turns on two
documented settings only after you confirm it. Installed files are never
reported as "connected". Without a connected observer the app keeps working from
session logs, labelled as such.

Files (`agentic-watcher-observer/`):

- `extension.mjs` — entry point: `joinSession()` + one `session.on(...)`
  listener, in the exported `runObserver({ joinSession, stillSelected })`.
  As a manual copy it resolves the CLI-injected SDK itself and starts on
  import; when the app's loader imported it, the loader passes the SDK it
  resolved and a pause check instead. Registers no tools, hooks, commands, canvases, permission or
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

The fixed entry the packaged app places
(`agentic-watcher-loader/extension.mjs`, bundled as `loader.mjs`) is
described under *Automatic placement*. It is not needed for a manual copy.

Everything uses only built-in Node modules and the CLI-injected
`@microsoft/copilot-sdk`. There is nothing to `npm install`.

## What it writes

Up to two files per observer process, in
`~/Library/Application Support/CopilotAgentsMonitoring/NativeFeed/`:
`feed-<random>.json` (activity) and, only while there is a preview,
`usage-<random>.json` (partial usage preview; same random writer ID). Both
have directory exactly `0700`, file exactly `0600`, are replaced atomically
(exclusive no-follow temporary file, then rename), are at most 16 KiB
(activity) / 4 KiB (usage), and are removed when the observer stops;
abandoned files of either kind older than an hour are pruned by the next
observer. The directory is created only inside an
existing Agentic Watcher data directory and is never re-permissioned or
repaired; it is re-verified (real directory, owner, mode, and unchanged
identity right before publishing) on every write, cleanup and prune, so a
directory later replaced by a symlink or another folder receives nothing.
Both schemas are documented in
`macos/CopilotAgentsMonitoring/Sources/CAMCore/Pets/PetNativeFeed.swift`.
They contain only:

- fixed enums (`review` / `plan_test` / `other`), booleans, integer epoch
  milliseconds, a write counter and a heartbeat;
- 128-bit SHA-256 digests needed for exact joins: the Copilot `session-state`
  directory identity (device:inode), the session (with that identity), and
  sub-agents (the app's existing per-session agent digest);
- in the usage file only, bounded unsigned token counts (see below).

Version compatibility: the activity file keeps exactly the version 1
schema every Agentic Watcher version reads, so older apps (0.7.3 and
earlier) keep their observer-based activity and never read `usage-*.json`.
The current app reads the usage file only for a writer whose activity file
it accepted, fresh and matched this pass, and requires the same writer,
generation, home and session digests and a `seq` not ahead of that
activity file (its anti-rollback record is updated only after every check
passed); anything wrong with the usage file
only removes the preview (never activity, status counts or the pet). The
activity file is written first on every write; the usage file never
delays or replaces it.

### Partial usage preview (`usage-<writer>.json`)

`usage` holds the cumulative sums of the `assistant.usage` events
this observer saw **since it connected** (`since`), plus the latest root
`session.usage_info` context window (`currentTokens` / `tokenLimit`, a
current size, not a cumulative or billed amount). Only `inputTokens`,
`outputTokens`, `cacheReadTokens`, `cacheWriteTokens` and `reasoningTokens`
(and the two context fields) are read; never `model`, `apiCallId`, `cost`,
`copilotUsage`, quota snapshots or any text. Input includes cache read and
write and reasoning is part of output (never added again). A field is
`null` (unknown, never zero) once any counted call lacked a valid value; a
call that is undated, dated more than 2 minutes ahead of the observer's
clock, unattributable, without an event `id`, without any valid count or
beyond a bound is not counted and sets `dropped` (`calls` counts counted
calls only). A repeated delivery of an already counted event (same envelope
`id`, remembered in memory only as a digest for the whole connection, never
written) is ignored. The identity set has a fixed capacity of 8,192 counted
calls and is never evicted: once it is full, every further new call is
dropped (not counted, `dropped` set) for the rest of that observer process,
so no call is ever counted twice. A context report dated more than 2 minutes
ahead makes the context unknown. The Copilot `session-state` directory
identity is bound when the observer joins and checked again before every
usage event is processed and on every write: if it is missing or differs
(even if the original comes back later), the preview is disabled for the
rest of that observer process (counts discarded, usage file removed,
nothing re-attributed); activity is unaffected. Events before the connection or
while the observer is not listening are lost, sub-agent calls may be
included, and the snapshot restarts with every new observer (random
`writer`). The app shows it as a separate, clearly partial preview in the
Tokens tab for a currently observed, exactly matched session only; it is
never added to usage-record totals, billing, history or the store, never
summed across observers, and no cost is derived from it. With no preview
(or if the activity write failed) no usage file is kept.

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
| `assistant.usage` (token counts only) | partial usage preview since the observer connected (never totals, billing or cost) | one event live-observed (CLI 1.0.120, root); sub-agent routing not verified |
| root `session.usage_info` (`currentTokens`, `tokenLimit`) | latest context-window size in the preview | one event live-observed (CLI 1.0.120) |

Not verified live: that the terminal visibly shows the question, any
end-to-end answer/completion delivery, and permission prompts. The app never
claims a human saw or answered anything. A stale or lost feed shows the
session from logs ("Session log"), not as answered, idle or finished. The
observer does not attach to sessions started before it, cannot recover events
it missed, and is reloaded by the CLI on `/clear` or a foreground session
replacement.

## Automatic placement (packaged app only)

`scripts/install-app.sh` bundles, in
`Agentic Watcher.app/Contents/Resources/CopilotObserver/`: the observer
implementation (`extension.mjs`, `observer-core.mjs`, `feed-writer.mjs`,
byte-identical to this folder), the fixed loader
(`agentic-watcher-loader/extension.mjs` as `loader.mjs`), the project
`LICENSE` and `manifest.json` (`scripts/observer-payload.sh`: the observer
implementation revision, the fixed-entry revision, each file's SHA-256, the
implementation modules in dependency order and the SHA-256s of released
standalone `extension.mjs` files). `scripts/package-release.sh` checks the
exact file set and byte parity, in the bundle and in the extracted release
ZIP. The scripts never place anything in a Copilot folder (`--no-install`
only builds), and `swift run` has no payload, so it never places or selects
anything either.

### The fixed entry and the selection

Placement happens at the app's launch, off the main thread, without network
access or privilege escalation, and does two separate things:

- **Fixed entry (once per Copilot folder)**: the loader is placed, with
  `LICENSE`, as `<folder>/extensions/agentic-watcher-observer/extension.mjs`.
  It changes only with its own entry revision, so ordinary app updates never
  touch the Copilot folder and never leave an old copy behind.
- **Selection (every launch and action)**: the app records, in
  `~/Library/Application Support/CopilotAgentsMonitoring/CopilotObserver/selection.json`
  (a `0600` file in a `0700` folder, both yours), its own verified payload
  folder (canonical path), the implementation revision and the SHA-256 of
  the manifest bytes it verified together with every file they list, plus
  the highest revision ever selected.
- **What the loader does in each new session** (a new session, `/clear` or a
  foreground replacement): it reads that selection (requiring those
  ownership and permission properties, below the account home's canonical
  path through real folders only), requires the recorded bundle folder to
  be reached through real folders only (no symbolic link at any component,
  so an app moved away whose old path now links to it is refused, even
  with identical bytes) and to be the same folder after everything was
  read, reads the selected manifest once
  and requires its SHA-256 and revision to match, reads every listed
  implementation module once, completely, into memory and checks each
  SHA-256, and only then imports them from memory (`data:` URLs whose
  sibling imports point at each other's verified copies), resolves the
  CLI-injected SDK itself and calls `runObserver`. Node never reads the
  bundle lazily, so an app being replaced at that moment cannot produce a
  mix of two versions. Anything else — no selection, "paused", a moved or
  deleted app, a bundle replaced or modified since it was recorded (even at
  the same path and revision), a revision below the recorded high-water
  mark, an unreadable file, a Copilot sandbox that does not let the
  extension read the app bundle or Agentic Watcher's data folder — leaves
  the loader passive: it does not join the session, writes nothing (one
  path-free line goes to the extension's stderr log), and the app keeps
  using session logs.
- **After an app update, replacement or move**: until the new app has been
  opened once (and has recorded itself), new sessions stay passive. Sessions
  that are already running keep the observer they loaded; nothing
  hot-reloads.
- **Never a downgrade**: an app whose bundled revision is lower than the
  highest one selected before never selects itself; the newer selection
  stays (and works while that app is still there and unchanged). An app
  running from a read-only location (a disk image, an App Translocation
  path for a quarantined download) is never selected; the previous
  selection stays.
- **Automatic observer updates** (Pets page, on by default): off requests
  a pause for the managed loader without removing its entry. The loader is
  designed to honor the recorded pause, and running managed observers are
  designed to recheck it, but neither stopped writes nor their timing is
  guaranteed. Turning updates on again selects a payload for new sessions.
  Standalone and user-managed copies can still run.

Trust basis, stated plainly: the selection pins the exact bytes the app you
opened verified, and the selection, its folder and the Copilot extension
folder are writable only by you. That protects against other users and
against accidental or partial changes (moved, replaced or half-copied apps,
stale or older selections). It does not protect against code already
running as your user, which could rewrite the selection and a bundle
together. The app's ad-hoc code signature does not identify a publisher and
is not relied on. Nothing asks for, grants or bypasses permissions: the
observer registers no tools, hooks, commands or permission handlers, and
Copilot's own extension approval and sandbox decide whether the entry runs
at all. Because the entry no longer changes with app updates, Copilot may
need to approve it less often, but that is Copilot's decision and is not
promised. Loading through the CLI's bundled resolver from an in-memory
module and running under Copilot's Protected Mode sandbox have not been
verified end to end.

### Placement rules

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
  Watcher's data folder (never where the CLI looks) and published with one
  atomic, non-overwriting rename. A private receipt records the
  destination, the folder identity, every file's SHA-256 and exact
  permissions. Anything already at the target without a matching receipt —
  your own copy, even a byte-identical one — is never touched without your
  explicit consent (below); a managed copy that later changed (files, owner
  or any permission bit) is never touched. A Copilot folder on a different
  volume from the data folder is not supported (copy manually).
- **Switching a manual copy (asks first, once)**: if a folder without a
  matching receipt holds, as `extension.mjs`, a released standalone
  observer entry (a single-link regular file owned by you, not writable by
  others, no `extension.json` beside it), the Pets page offers **Adopt This
  Copy…**. The dialog names the folder, the one file replaced and every
  other entry. Confirming replaces only `extension.mjs` with the loader, by
  one atomic swap with a staged file, and only if, under the lock, the
  folder, that file (identity, bytes, mode) and the listed entries are
  still exactly what the dialog showed; right after the swap both names are
  checked again, and on any mismatch the swap is undone (only while the
  loader is the file in place) and nothing is claimed. The replaced
  `extension.mjs` is kept whole in the staging folder as `replaced-…`;
  everything else in your folder — the old `feed-writer.mjs` and
  `observer-core.mjs`, your tests, anything else — stays exactly where and
  as it is (a missing `LICENSE` stays missing; the CLI only loads
  `extension.mjs`). From then on only that entry is managed, and only as
  the very file placed (its durable identity — device, inode and birth
  time — is recorded with its bytes and mode): **Remove** moves only it
  out, and the folder stays yours. If you replace that file, even with
  identical bytes and mode, it counts as changed and the app never removes,
  replaces or claims it. Its receipt carries no
  folder mode, so older Agentic Watcher builds never treat that folder as
  theirs.
- **Older standalone copies**: a copy placed whole by an earlier Agentic
  Watcher (all observer files) is switched to the fixed entry once — at
  launch while automatic observer updates are on, otherwise with
  **Update** — by one atomic swap; the replaced copy is kept whole as
  `replaced-…`. Later app updates leave the Copilot folder alone (the entry
  is replaced again only if its own entry revision changes).
- **Your decisions stick**: a placed entry you delete is not put back
  automatically (**Install** restores it). **Remove** moves only what the
  app manages out of the CLI's folder into the staging folder (`removed-…`),
  where it is kept whole. Nothing downgrades: once a newer entry revision
  was placed in a folder, an older Agentic Watcher never puts older files
  back there, not even with **Install**; older builds also treat the entry
  as newer and leave it alone.
- **Interruptions**: Agentic Watcher uses a lock file and attempts to recover
  interrupted placement, replacement or removal at the next launch from
  its recorded intent. Recovery is not a guarantee of completion or
  rollback. The recovery checks are intended to claim files only when their identity
  and every byte match (an interrupted folder replacement only if the
  replaced copy is found unchanged; a changed one is swapped back, anything
  else is neither claimed nor moved). While an entry swap is pending, its
  intent uses an operation older builds cannot read, so they change nothing.
  Records stay in the format older builds read.
- **Nothing is deleted**: the app never deletes or unlinks a file, never
  uses the Trash or a path-based move. Leftovers are moved whole within
  `CopilotObserver/staging/` by one atomic, non-overwriting rename through
  that folder's descriptor: `replaced-…` (a copy or entry replaced once by
  the fixed entry, or by a new entry revision), `removed-…` (Remove) and
  `kept-…` (anything unverified or unfinished, even an empty folder). These
  are exceptional, one-time items; ordinary app updates add none. **Show
  Kept Copies** opens that folder in Finder and the Pets page counts
  everything in it; cleaning up is yours. While 16 entries wait, new
  placements and replacements pause with an explanation (Remove still
  works). Darwin has no identity-conditioned rename, so another process of
  your user renaming entries at the exact instant of a check and its rename
  could substitute one; the after-checks catch it, nothing is claimed and
  whatever moved is kept, never deleted.
- **Records**: if its own records cannot be read or saved, an action that
  was running may have been carried out partly or fully; check the folder and
  kept copies rather than assuming rollback or pause. Install/Update/Remove stay unavailable until the records
  can be saved (do not delete the data folder: it holds your choices,
  selection and kept items). Failures are retried at the next launch or
  with **Try Again** (no polling, no prompts).

The Pets page shows this placement state (installed, update available,
older standalone copy, your own copy — with **Adopt This Copy…** when its
entry is a released observer entry — changed, deleted, removed, newer
revision placed before, automatic updates off, folder problems), and on a separate line
the loader selection (this app's, pause requested, a newer one kept,
read-only location), separately from the observer's connection status, and
never links them: a live feed may come from any loaded copy of the observer.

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

To request a managed-loader pause, turn off **Automatic observer updates**
on Pets. To stop Watcher reading the feed, turn off **Use the Copilot CLI
native observer when connected** instead. Neither is confirmation that
Copilot stopped running the extension. To stop it in Copilot, quit existing
sessions and disable the extension in Copilot before starting new ones.
**Remove** on Pets targets only the managed entry; check the result and
keep automatic updates off if you do not want automatic placement in a
fresh Copilot folder. Leftover
feed files are ignored after 30 s and pruned by a later observer; you may
also delete the `NativeFeed` folder. In Protected Mode or with other
filesystem restrictions the loader may be unable to read the app bundle or
the selection, or the observer unable to write; it then stays passive and
the app simply uses session logs.

## Checking it (developers)

- `node --test` against `observer-core.mjs` / `feed-writer.mjs` with
  synthetic events and a temporary directory (`FeedWriter` accepts
  `appDataDirectory`, `sessionStateDirectory`, `now`, `uid`, `writer` and
  `timers: false`).
- The app side: `PetNativeFeed.parse(_:now:)` / `PetNativeFeed.read(...)`
  in CAMCore with a test store directory (`StoreLocation.directory`).
- The loader: `agentic-watcher-loader/extension.mjs` exports
  `readSelection(directory, uid)`, `readImplementation(selection)`,
  `linkModules(modules, sources)` and `startLoader({ directory, uid,
  importSdk })`; set `globalThis[Symbol.for('agentic-watcher.loader.no-start')]
  = true` before importing it so it does not start itself, and use a
  temporary directory and payload (never your real data folder).
- Placement and selection: `CopilotObserverDeployer(payloadDirectory:
  appDataDirectory:accountHome:environmentHome:)` in CAMCore with
  disposable folders standing in for the payload, Agentic Watcher's data
  folder and the account home (never your real `~/.copilot`).
- The Pets page shows "Native observer: …", the observer's effective
  status (Setup needed / Waiting / Connected / Disconnected) and the status
  source ("Live (native feed)" or "Session log").
