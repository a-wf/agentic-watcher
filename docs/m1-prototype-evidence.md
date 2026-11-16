# M1 feasibility prototype — evidence record

**Status: prototype implemented; one live spot-check is partial.** This page records what the bounded M1 feasibility prototype in [`prototypes/m1-menubar/`](../prototypes/m1-menubar/) does by design, what the synthetic test suite covers, and what is still unknown. It does **not** pass, or partly pass, the PLAN.md M1 gate. The tester reported 61 passing synthetic tests for the core library (§6). On 2026-11-10, the owner launched the app and selected one live `events.jsonl`; the app accepted it and displayed aggregate-only results (§5). Review is complete, but live source coverage and several M1 gates remain unverified. The evidence labels **Documented**, **Source-observed**, **Proposed**, and **Unknown** follow [collector-contract.md §0](collector-contract.md#0-evidence-labels-and-pinned-sources).

## 1. Approved scope

- The owner approved fixture tests plus **one bounded live event file**.
- The app is a single-process SwiftUI `MenuBarExtra` (macOS 13+ floor for the prototype only). It has a Foundation-only core library and a thin UI target, with no third-party dependencies.
- There is no networking, credentials, database, IPC, daemon, CLI, background polling, or hook installation. App code persists nothing; framework persistence is qualified in §4.
- The prototype does not choose the M2+ architecture. In particular, the Go collector, SQLite, and Unix-socket options in [architecture-proposal.md](architecture-proposal.md) remain unselected.

## 2. What the prototype does (by design; unverified)

| Area | Behavior |
|---|---|
| Modes | **FIXTURE** parses a built-in, hand-written synthetic fixture (`SyntheticFixture.swift`) and reads no files. **LIVE** parses one `events.jsonl` that the user explicitly picks. The mode is always shown in the menu-bar title and the popover. |
| Live source guard | The file name must be `events.jsonl`. `lstat` must show a regular file, not a symlink, with exactly one link (`st_nlink == 1`, so the content cannot also be reached through a hard link elsewhere). The `realpath` of the selection must be strictly beneath the `realpath` of `<home>/.copilot/session-state`, where home comes from the user database rather than `$HOME`. The file is opened with `O_RDONLY \| O_NOFOLLOW \| O_CLOEXEC \| O_NONBLOCK`, then device, inode, and link count are re-checked with `fstat` before reading. No directory is enumerated, and `~/.copilot/otel/` and every other root are refused. Rejection reasons are fixed text with no paths. |
| Bounds | Up to 1 MiB of input is examined, with one probe byte to detect overflow. Each record may be up to 64 KiB, excluding the newline. At most 1000 newline-terminated records and 100 distinct invocations are processed. Exceeding a limit sets coverage to **partial**, health to **degraded**, and adds an issue count. The same bounds are clamped in `IngestLimits`, so callers can lower them but not raise them. |
| Parsing | Only complete `\n`-terminated records are parsed. Trailing bytes with no newline are reported as incomplete and not parsed. Each record must be a JSON object. Malformed, non-object, blank, oversize, type-less, and ID-less records are counted by category only. |
| Fields read | Only `type`, plus `data.toolCallId` for four recognized types: `subagent.started`, `subagent.completed`, `subagent.failed`, and `tool.execution_start`. Every other field is dropped along with the transient JSON object. This includes prompts, assignments, arguments, results, titles, descriptions, and session or event IDs. Other type names are counted but not kept. |
| Joins | Rule J1 links sub-agent start and terminal events with equal `toolCallId` in the single selected file. Rule J2 links that ID to an observed `tool.execution_start`, and the prototype reports only whether that start was observed. Joins never use order, timestamps, names, or any other signal. |
| States | `open` (start, no terminal), `completed`, `failed`, `unmatchedCompleted`, `unmatchedFailed`, and `conflicting` (both terminal types). **There is no `running` state.** Repeated lifecycle records are flagged. |
| Snapshot | The snapshot is in memory only. It holds the mode, source status, coverage, health, load time, aggregate counts, ephemeral labels such as `Invocation 1` assigned by order of first appearance on each load, states, a yes/no spawning-tool-start flag, and issue counts. It holds no identifiers, content, or paths. |
| UI | The menu-bar title shows a summary, for example `CAM LIVE · 2 open · 1 unmatched · partial`. The popover shows text and symbol states that do not depend on color. Controls are **Load FIXTURE**, **Select LIVE events.jsonl…**, **Reload** (manual only), **Clear**, and **Quit**. The selected location stays in memory only for Reload, and Clear, a mode switch, or Quit discards it. Superseded loads are discarded by a generation token. |

The candidate type names and the `data.toolCallId` key come from pinned source S3, the SDK documentation. They are **Documented for the SDK event stream only**. Whether the on-disk file uses them is **Unknown** until a live load is observed.

## 3. Unverified conditions

Each item below remains open until the owner records evidence:

1. The app launches and shows a menu-bar item. The owner observed the menu-bar prototype on screen, but the absence of a Dock icon has not been verified.
2. `NSOpenPanel` opens from a `.window`-style `MenuBarExtra`, and one selected file was accepted. Whether it starts in the approved root while that root is hidden is **Unknown**.
3. One owner-selected file under the approved root was accepted and read. Broader guard behavior against the real `~/.copilot/session-state` remains unverified beyond that selection; synthetic temporary-root cases are covered in §6.
4. The selected file's examined prefix contained no recognized sub-agent start, completion, or failure records, so this check does not confirm the candidate lifecycle types, top-level `type`/`data.toolCallId` mapping, or matching start/terminal IDs.
5. No sub-agent start was observed, so the relationship to `tool.execution_start` remains **Unknown**.
6. Flushing, partial-line, append, and rotation behavior is **Unknown**. The prototype reads from the beginning of the file, up to 1 MiB, on each manual reload. It has no cursor.
7. The selected file exceeded the input and per-record bounds; the app correctly reported partial coverage and skipped oversized records. Behavior on smaller files and across subsequent reloads remains unverified.
8. The screenshot showed fixed labels and aggregate counts, with no path or event content in the app UI. VoiceOver behavior remains untested.
9. Memory behavior is unmeasured. JSON objects are parsed transiently in an autorelease pool and then dropped. Each parsed record briefly holds the full content in memory, and this is not retained.

## 4. Privacy notes

- The system file picker necessarily shows paths while the user is navigating. App code does not display, log, or persist the selected path.
- App code writes no files, sets no `UserDefaults`, and does not register recent documents.
- **Unverified framework persistence:** AppKit's `NSOpenPanel` may itself persist state, such as the last visited directory, in the app's preferences. After the live load, check only the **names** of the app's preference keys, never their values, and record whether any picker-related key exists.
- `toolCallId` values exist only inside the parser while it runs. They never appear in the snapshot.
- Live evidence must be recorded as **counts and states only**. Do not paste raw records, IDs, paths, or screenshots that show the file picker.

## 5. Live spot-check (2026-11-10)

The owner launched the app, loaded FIXTURE mode, and then selected one live file through the app. No directory scan was performed. The live selection was accepted. The UI showed `LIVE`, **degraded** health, **partial** coverage, zero invocations, 141 records, 139 objects, zero recognized starts/completions/failures, 14 tool starts, 125 other types, and 1,048,576 bytes examined. It reported the 1 MiB input cap and two records over the 64 KiB record cap. No raw event values, identifiers, or source path were recorded here.

This confirms the app launched, the picker accepted a selected file, and the bounded reader returned an aggregate-only partial result. It does not establish lifecycle coverage or source completeness; the selected prefix had no recognized sub-agent lifecycle events, and the input was truncated by the configured limit. Picker preference persistence and actual source flush/rotation behavior remain unknown.

## 6. Test record

The `M1PrototypeCoreTests` target (`prototypes/m1-menubar/Tests/`) holds 61 XCTest cases. The tester reported that all 61 passed. Every input is synthetic and built inline or in temporary directories. No local Copilot data was sampled. The tests cover the core library only, not the SwiftUI app.

| File | Tests | Coverage |
|---|---|---|
| `EventLogParserTests.swift` | 20 | Empty input and incomplete EOF. CRLF and blank lines. Malformed, invalid UTF-8, array, and scalar records. Missing types and IDs. The 256-byte ID bound. Every state, with joins in every order. Duplicates and conflicts. Unrelated tool starts. No state carried between calls. |
| `IngestBoundaryTests.swift` | 16 | Clamping in `IngestLimits`. Each limit at and one above its lowered and default boundary: 1 MiB input, 64 KiB record, 1000 records (blank records included), 100 invocations. Truncation compared with genuine incomplete EOF. |
| `LiveSourceGuardTests.swift` | 18 | Temporary approved roots supplied through the `internal` `approvedRoot:` seam. Acceptance of an explicitly selected regular file. Refusal of relative paths, wrong names, missing files, directories, FIFOs, selected symlinks, hard-linked files, OTel and outside paths, a root-prefix sibling, `..` escape, and an escaping intermediate symlink. Acceptance of an in-root intermediate symlink and a symlinked root. Refusal of missing, relative, and non-directory roots. The probe byte at the byte limit. Refusal when the file is replaced during validation. |
| `SnapshotLoaderTests.swift` | 7 | Fixture counts, states, and mode. Lowered bounds. The live path through a temporary root. A refusal producing an empty unavailable snapshot. Truncation propagation. No joins across separate files. No synthetic content, IDs, or selected path retained. |

Not covered: the real `~/.copilot/session-state` root, the SwiftUI app, `NSOpenPanel`, and any live data.

## 7. Future gates

M1 remains **unmet**. It needs all of the following:

- One owner-run live load, recorded here as redacted counts and states.
- Confirmation or refutation of conditions 1–9.
- Reviewer and test-reviewer sign-off.
- An explicit owner go/no-go recorded in `docs/feasibility.md`.

Persistence, cursors, OTel spans, usage, multiple files, IPC, and the M2 collector all require separate approval.
