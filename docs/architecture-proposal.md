# Architecture proposal (provisional)

**Version: `0.1.0-draft`.** This targets collector contract `0.1.0-draft` ([collector-contract.md](collector-contract.md)).

**Status: proposal only.** No language, process model, storage engine, or packaging has been selected, and none will be selected before an owner-run local spike on a supported Mac. Nothing here was built, run, or checked on macOS. The labels **Documented**, **Source-observed**, **Proposed**, and **Unknown**, and the pinned sources S1–S6, follow [collector-contract.md §0](collector-contract.md#0-evidence-labels-and-pinned-sources).

## 1. Constraints carried from PLAN.md

These constraints are source-observed in [PLAN.md](../PLAN.md):

- One local collector owns ingestion and shared state. A SwiftUI `MenuBarExtra` frontend is primary, and a terminal-native CLI/TUI may come later.
- Source access is read-only, scoped to an allowlist, and bounded.
- There is no HTTP API and no always-running daemon "merely for symmetry."
- The CLI never launches a browser or graphical UI.
- Provisional preference: SwiftUI + Go collector/CLI + SQLite, "subject to packaging and IPC results."

## 2. Logical components (proposed)

```text
 approved read-only roots (aliases)
   │
   ├─ Adapter A: session event files   (candidate; S1/S3/S6 — on-disk format unknown)
   ├─ Adapter B: OTel JSONL span file  (candidate; S4/S6 — owner-enabled exporter; unevaluated in feasibility.md)
   └─ Adapter C: hooks                 (deferred; S2 — requires owner opt-in, not a transparent reader)
   ▼
 Path guard (canonicalize, allowlist, no-follow, identity re-check)
   ▼
 Incremental reader (cursor, generation, partial-EOF tail, size caps)        contract §5
   ▼
 Normalizer (adapter_schema → NormalizedRecord, redaction before persist)    contract §3–4
   ▼
 Single-writer store transaction: facts + failures + pending joins + cursor + seq
   ▼
 Projector (explicit joins, lifecycle, usage by basis, coverage)             contract §6–9
   ▼
 Query / subscription service (snapshots, detail pages, seq updates)        contract §10
   ▼
 Private per-user Unix-domain socket (peer-UID check, bounded queues)       contract §11
   ├──► SwiftUI menu-bar client   (renders DTOs only)
   └──► Terminal CLI / TUI        (renders DTOs only; never opens UI)
```

Each layer depends only on the layer above it. Clients never touch source files or the store.

## 3. Single-writer ownership and multiple clients

This design is proposed.

- **Writer election:** the collector takes an exclusive advisory lock on a file in the app-owned state directory. It holds the lock for its whole lifetime and releases it at process exit, including on a crash. A process that cannot take the lock does not ingest. It either exits or acts as a client.
- **The socket is not authority.** Only the lock holder may unlink and recreate a stale socket, so a leftover socket file never blocks recovery.
- **Clients:** any number of read-only clients connect over IPC. Each client has a bounded outbound queue. A slow client is told `resync_required` and fetches a fresh snapshot. It cannot stall ingestion or other clients.
- **Consistency:** every response carries `as_of_seq`. Two clients that show the same `as_of_seq` must render identical values ([contract §10](collector-contract.md#10-client-data-contract-swiftui-menu-bar-and-terminal-clitui-proposed)).
- **Crash recovery:** the next lock holder replays from the last committed cursor ([contract §5](collector-contract.md#5-incremental-ingestion-cursors-and-crash-safety-proposed)).
- **Unknown:** the lock primitive's behavior on the owner's macOS version and filesystem, the app state directory, and the exact peer-credential API. All are confirmed in the spike.

## 4. Process lifetime options (not selected)

| Option | Description | Benefits | Costs / risks |
|---|---|---|---|
| L1: On-demand headless collector | The first client starts it if no lock holder exists. It shuts down after an idle period with no clients. | No permanent service. The CLI can use it without any UI. | Startup latency, plus a spawn race that the lock resolves. |
| L2: Collector embedded in the menu-bar app | The app process is the writer. The CLI connects when the app is running, and otherwise falls back to L1. | Simplest packaging for a single app. | Two code paths. If the app is a separate binary, the CLI must still not launch it. |
| L3: Opt-in login item | A per-user launch-at-login collector, enabled only with consent. | Always fresh. | PLAN.md discourages a permanent service without need. Requires explicit consent. |

The current lean is L1, possibly combined with L2. It is not selected.

## 5. Deployment and language options (not selected)

These are the PLAN.md options, restated with decision criteria for the spike.

| Option | Must be demonstrated in the local spike |
|---|---|
| Go collector + CLI, SwiftUI app, SQLite | Signed or notarized bundling of the Go binary inside the app. Unix-socket peer-credential check. SQLite driver choice (CGO or pure Go) and WAL behavior. |
| Swift-only core (app + Swift CLI) | A reusable terminal client that does not link UI frameworks. The same DTO schema is shared. |
| Rust collector | A complexity budget justified by measured need. |
| Python collector | Acceptable distribution and runtime footprint for a desktop product (PLAN.md marks this as a cost). |

**Decision gate:** record the selection in a future `docs/decisions/0001-architecture.md`. That file is not created here. It is written only after the spike shows a redacted fixture flowing to the menu bar and to the CLI over the shared contract on the owner's Mac.

## 6. Storage (proposed, engine not selected)

SQLite is the PLAN.md candidate. These are the conceptual tables:

- `sources`
- `cursors`
- `records` (facts with revisions)
- `parse_failures`
- `pending_joins`
- `invocations`
- `usage_facts`
- `projections`
- `meta` (`contract_version`, migration version)

The store lives in an app-owned per-user directory with restrictive permissions. Schema migrations are versioned and run only by the writer. Content columns stay empty unless the owner opts in to content capture ([contract §11](collector-contract.md#11-ownership-ipc-and-privacy-boundaries-proposed)). The retention period is **unknown** and is an owner decision.

## 7. Security boundaries

| Boundary | Control |
|---|---|
| Source roots | Read-only allowlist of aliases. Canonicalized paths. Symlink and `..` escape is rejected. No-follow open with an identity re-check. No writes. No home-directory scan. No credential files. |
| Content | Metadata-only by default. Redaction runs before persistence. Content is opt-in, bounded, and subject to a retention policy (an **unknown** owner decision). |
| IPC | A Unix socket in a `0700` per-user directory. Peer UID must equal the owner. Message-size and queue caps. No network listener. |
| Logs and diagnostics | Codes, counts, aliases, and offsets only. Size-capped and rotated. No content and no absolute paths. |
| Clients | Render DTOs only. Terminal output escapes control sequences. Links and paths are never opened automatically. The CLI never launches UI. |
| Supply chain | No dependencies are added in this pass. Any future dependency needs owner approval and a license review. |

## 8. Failure modes (proposed handling)

| Failure | Handling |
|---|---|
| Collector crash mid-batch | The transaction rolls back. The next writer replays from the last cursor, and the result is idempotent. |
| Second collector started | It fails to take the lock and exits or becomes a client. |
| Source unreadable or missing | Health shows the condition, and records are unchanged. Lifecycle is never inferred from source loss. |
| Unknown or unsupported schema | Records are kept as `unsupported_schema` and health is shown. Nothing is guessed. |
| Client too slow or disconnected | `resync_required`, followed by a fresh snapshot. |
| Version mismatch | `incompatible_version` with both versions shown. No partial rendering. |
| Pending-join overflow | The oldest entries move to the unattributed bucket, and health is shown. |

## 9. Local spike plan (future; owner-run on a Mac; not performed)

1. Install nothing beyond what the owner approves, and read only the approved roots.
2. Confirm or refute contract §13 fixtures 1–6, and record the Copilot CLI version.
3. Prototype the smallest end-to-end path: one redacted fixture → reader → store → socket → a menu-bar stub and a CLI stub showing the same `as_of_seq`.
4. Measure append-to-visible latency after flush, idle CPU, and memory against PLAN.md §10 targets, and set the contract bounds from those measurements.
5. Exercise the lock race, a crash mid-transaction, an incompatible version, symlink escape, and peer-UID rejection.
6. Write the decision record (§5) only after steps 2–5 are complete. M1 remains unmet until then.

## 10. Unknowns blocking selection

- The on-disk source format (contract §12).
- The minimum macOS version, which PLAN.md says `MenuBarExtra` suggests is 13+.
- Intel support.
- Signing and notarization of a bundled helper binary.
- Lock and peer-credential APIs.
- Storage engine packaging.
- The process lifetime option (§4).
- Retention.

This proposal does not make any of these decisions.
