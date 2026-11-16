# Proposed collector data contract

**Contract version: `0.1.0-draft` (proposal only).** No collector, API, database, IPC, frontend, fixture, or test exists in this repository. Nothing here claims that any Copilot source emits a field on the owner's machine. All source-to-contract mappings stay provisional until redacted fixtures confirm them. The process and deployment layout is described separately in [architecture-proposal.md](architecture-proposal.md). Feasibility status is in [feasibility.md](feasibility.md).

## 0. Evidence labels and pinned sources

- **Documented** — stated in a cited public source at the pinned version below.
- **Source-observed** — directly present in this repository or a pinned public repository. This pass made no observations of local `~/.copilot` data, live sessions, stdout streaming, or macOS behavior.
- **Proposed** — a contract or product recommendation. It has not been implemented or validated.
- **Unknown** — not established by the available evidence, including assumptions that need fixtures.

| ID | Source | Version / pin (reviewed 2026-11-04) | Used for |
|---|---|---|---|
| S1 | [About GitHub Copilot session data](https://docs.github.com/en/copilot/concepts/security-governance-and-network-settings/session-data) | Continuously published page; no page version | Local session-data location and sensitivity |
| S2 | [GitHub Copilot hooks reference](https://docs.github.com/en/copilot/reference/hooks-reference) and [Using hooks with Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/use-hooks) | Continuously published pages; hook config format version `1` | Hook events, payload examples, handler limits |
| S3 | [`github/copilot-sdk` `docs/features/streaming-events.md`](https://github.com/github/copilot-sdk/blob/01a20449f83755c03d29673c73e08939317e5034/docs/features/streaming-events.md) | Commit `01a20449f83755c03d29673c73e08939317e5034` ("Update SDK snapshot for Copilot CLI 1.0.106-3", 2026-11-02) | SDK session-event envelope, persisted vs. ephemeral events, sub-agent, tool, usage, and session lifecycle events |
| S4 | [`github/copilot-sdk` `docs/observability/opentelemetry.md`](https://github.com/github/copilot-sdk/blob/01a20449f83755c03d29673c73e08939317e5034/docs/observability/opentelemetry.md) | Same commit as S3 | OpenTelemetry file exporter (JSON lines), opt-in content capture, compaction spans, and usage-metric coverage |
| S5 | [W3C Trace Context, Level 1](https://www.w3.org/TR/2021/REC-trace-context-1-20211123/) | W3C Recommendation, 23 November 2021 | `trace-id` / `parent-id` (span) identifier semantics |
| S6 | [PLAN.md §2](../PLAN.md#2-evidence-inventory-and-scope) | Current checkout | Reported starting observations only (for example `events.jsonl`, `copilot-otel-*.jsonl`, and chat → `invoke_agent`); explicitly unverified |

**Scope caveat (unknown):** S3/S4 describe the event stream and telemetry of the **SDK/CLI runtime**. S3 says persisted events are "saved to the session event log on disk." No pinned source says that log is `~/.copilot/session-state/<session>/events.jsonl`, or that the on-disk record has the same envelope and field names. Every S3 mapping below is therefore a **candidate mapping** that a fixture must confirm (§13).

## 1. Versioning and compatibility (proposed)

- Use the format `MAJOR.MINOR.PATCH[-draft]`. `0.x` means unstable, and no compatibility promise applies before M2.
- **MAJOR** covers removed or renamed fields, changed meaning, and changed identity keys. **MINOR** covers additive optional fields and enum values. **PATCH** covers wording only.
- Clients send `supported_contract_versions` and the collector picks one. If there is no overlap, the response is `incompatible_version`, and the collector does not degrade silently (see §10).
- Unknown enum values decode as `unknown`; clients never coerce them to a known state. Unknown optional fields are ignored by clients.
- Each source adapter declares an `adapter_schema` (for example, `copilot-session-events@<observed-cli-version>`). A record whose schema is unknown is kept as `parse_status = unsupported_schema` with bounded, redacted diagnostics. It is never guessed into known fields.

## 2. Entities and identity keys (proposed)

| Entity | Proposed key | Evidence for source identifiers |
|---|---|---|
| Source file | `(adapter, source_root_alias, relative_path, file_generation)` | **Proposed.** `file_generation` is collector-assigned (§5). |
| Session | `(adapter, source_root_alias, native_session_id)` | **Documented:** hooks payloads include `sessionId` (S2). The on-disk session identifier is **unknown**. |
| Event | `(session_key, native_event_id)` | **Documented (S3):** every SDK event has `id` (UUID v4), `timestamp`, and `parentId`. The on-disk equivalent is **unknown**. |
| Span | `(trace_id, span_id)` | **Documented (S4/S5):** spans are part of W3C-trace-context traces. The span fields in the local file are **unknown**. |
| Tool call | `(session_key, tool_call_id)` | **Documented (S3):** `toolCallId` appears on `tool.execution_*` events. |
| Agent invocation | `(session_key, spawning_tool_call_id)` | **Documented (S3):** `subagent.started.toolCallId` is the "parent tool call that spawned this sub-agent"; `subagent.completed`/`failed` carry the matching `toolCallId`. |
| Agent instance | `(session_key, agent_id)` | **Documented (S3):** envelope `agentId` is the "sub-agent instance ID" on sub-agent-originated events. How it relates to `toolCallId` is **unknown** (§6, J3). |
| Usage fact | `(source_record_key, metric, basis)` | **Proposed.** |

**Event IDs are not spans (rule).** An event's `id`/`parentId` is a linked list of event order (S3: "points to the previous event"). It does not encode causality, agent hierarchy, or span parentage. A span's `parent_span_id` is a trace relationship (S5). The two ID spaces stay in separate fields. They are never compared with each other, and neither is derived from the other. A `native_event_id` is never stored in `span_id`, and the reverse is also forbidden.

When there is no native event ID, the fallback identity is `(file_key, byte_start, byte_end)`. It is valid only within one `file_generation` and is marked `identity_basis = offset`. A payload digest is diagnostic only. Two equal payloads at different offsets are two records.

## 3. Session, invocation, title, and full assignment

These are four separate fields and are never substituted for one another.

| Contract field | Candidate source | Status |
|---|---|---|
| `session.title` | `session.title_changed.data.title` (S3) | **Documented** as **ephemeral** and auto-generated, so it is not persisted per S3. A file reader may never see it, making it **unknown** on disk. |
| `invocation.agent_name` / `agent_display_name` | `subagent.started.data.agentName` / `agentDisplayName` (S3); hooks `subagentStart` name/display name (S2) | **Documented** fields. They identify the agent *type*, not the task. |
| `invocation.agent_description` | `subagent.started.data.agentDescription` (S3); hooks `subagentStart` description (S2) | **Documented** as "what the sub-agent does." This is an agent-definition description. **Never display it as the assignment.** |
| `invocation.task_title` | No documented field | **Unknown.** PLAN.md example titles (S6) are targets, not evidence. A fixture must show where a short task title exists, if anywhere. |
| `invocation.assignment` (full task text) | Possibly the `arguments` of the parent `tool.execution_start` whose `toolCallId` equals `subagent.started.toolCallId` (S3) | The join key is **Documented**. Which argument key holds the assignment, and whether it is complete or truncated on disk, is **unknown**. |
| `invocation.intent` | `assistant.intent` (S3) | **Documented** as ephemeral, live-only, and short. It is not a title or assignment. |

Each text field has the form `{ status, value?, provenance_ref?, truncated?, original_length? }`. `status` is one of `observed | truncated | redacted | not_captured | not_supported | pending | unknown`. Clients render each status distinctly, and none is presented as an empty string.

## 4. Normalized record envelope (proposed, `0.1.0-draft`)

```text
NormalizedRecord {
  contract_version            // "0.1.0-draft"
  record_kind                 // event | span | lifecycle | tool | usage | metadata | parse_failure
  source {
    adapter, adapter_schema, source_root_alias   // alias, never an absolute path or credential
    file_key?, file_generation?, byte_start?, byte_end?
    native_event_id?          // event-ID space (§2); never a span ID
    native_parent_event_id?   // event order chain only; not hierarchy
    payload_digest?           // diagnostics only; never an identity
    event_time?               // source timestamp, if present and parseable
    collected_at              // collector clock
    parse_status              // ok | partial | malformed | oversize | unsupported_schema
    persistence               // persisted | ephemeral | unknown   (S3 distinction)
  }
  identity {
    session_key?, invocation_key?, agent_instance_key?, tool_call_key?
    trace_id?, span_id?, parent_span_id?          // span-ID space (§2)
    attribution               // explicit | pending | unattributed | conflicting
    join_refs[]               // rule ID (§6) + matched keys
  }
  lifecycle?  { observation (§8), evidence_ref }
  detail?     { title?, assignment?, intent?, tool_name?, redacted_arguments?, redacted_output? }  // §3 text-field shape
  usage_facts[]? (§9)
  revision    { seq, supersedes_seq? }            // §7
  unknown_fields?             // bounded, redacted key names (and safe scalar types) only
}
```

Optional (`?`), missing, malformed, unpriced, and unknown values are **not zero** and are never defaulted.

## 5. Incremental ingestion, cursors, and crash safety (proposed)

**Cursor:** `{ file_key, file_generation, dev, inode, size_at_commit, offset, head_digest, pending_tail_bytes, adapter_schema, committed_at }`. `head_digest` is a hash of the first bounded bytes and helps detect replacement when the inode is reused. The macOS file-identity semantics remain **unknown** until the local spike.

| Observation on next scan | Proposed handling |
|---|---|
| Same identity, size grows | Read from `offset`; parse only complete newline-terminated records. |
| Trailing bytes without terminator (partial EOF) | Keep them as a bounded pending tail and **do not parse them**. Do not advance `offset` past them. Re-read on the next scan. If the tail exceeds the record cap, record `oversize` and skip to the next terminator. |
| Same identity, size < offset (truncation) | Start a new `file_generation` and re-read from 0. Keep previous-generation records with their own keys. Raise a health warning. |
| Path now has a new identity (replacement or rotation) | Finish reading the old identity if it is still reachable within the allowlist. Start a new generation for the new file. Rotated siblings are read only if they match an allowlisted pattern. |
| File disappears | Keep the cursor as `missing` with no lifecycle change. Health shows `source_missing`. |
| Same identity reappears | Resume from the stored cursor if `head_digest` matches. Otherwise start a new generation. |
| Permission denied | Back off. Health shows `permission_denied`. Do not change data. |

**Transaction rule:** accepted records, parse-failure records, pending-join updates, projection deltas, the update `seq`, and the cursor advance commit in **one local transaction**. If the collector crashes before commit, the next run replays from the previous cursor. Upserts by the §2 keys make the replay idempotent. A replayed event with the same native ID becomes a no-op. A record with a different native ID but identical content is a distinct record. A record whose native ID repeats with *different* content is stored as `conflicting`, preserving both versions, and is never silently overwritten.

**Evidence:** none of the cursor, flush, rotation, or record-size behavior of local Copilot files is documented (S1–S4). It is all **unknown**.

## 6. Joins

A join is allowed only for an explicit identifier shared in the same namespace, or for a documented direct structural relationship. Every join records its rule ID.

| Rule | Relationship | Status |
|---|---|---|
| J1 | `subagent.started` ↔ `subagent.completed` / `subagent.failed` on equal `(session, toolCallId)` | **Documented (S3)** key. Must be confirmed on disk. |
| J2 | `subagent.started.toolCallId` ↔ `tool.execution_start.toolCallId` (spawning tool call) | **Documented (S3).** Used only for §3 assignment lookup. |
| J3 | Envelope `agentId` ↔ invocation (`toolCallId`) | **Unknown.** No documented mapping exists. Events with `agentId` stay attributed to the *agent instance* and remain **pending** for invocation attribution until a fixture shows an explicit link. |
| J4 | chat span → `invoke_agent` span | **Proposed, unverified (S6).** The join is allowed only when the spans have the **same `trace_id`** and `chat.parent_span_id == invoke_agent.span_id`, which means a **direct parent only**. It never walks ancestors, crosses traces, or uses siblings. |
| J5 | span ↔ session event / invocation | **Unknown.** No shared identifier is documented. The join stays pending until a fixture shows an explicit ID present on both sides. |
| J6 | hooks `subagentStart` ↔ `subagentStop` | **Unknown.** The published start example has no ID that matches the stop's `agentId` (S2). Records stay `terminal_unmatched`. |

**Pending explicit-ID joins:** when one side of J1–J5 arrives first, store `{rule, key, side, first_seen, expires_at}` in a bounded pending table. On expiry, or when the table overflows, move the fact to the visible **unattributed** bucket instead of dropping it. If the matching side arrives later, it resolves through the same key without duplicating usage (§7).

**Forbidden join signals:** timestamp proximity, ordering, model, agent or display name, title, description, `parentId` event chain, registry-to-span name equality, and cross-session coincidence.

## 7. Late updates, revisions, and incomplete snapshots (proposed)

- Canonical facts are append-only and carry a `revision.seq`. Projections such as states, totals, and counts are recomputed from facts and versioned by the highest `seq` applied.
- A late terminal, a late span, or a late join resolution produces a new revision. Prior uncertainty such as `stale` or `unattributed` is kept in history. Totals move from the unattributed bucket to the attributed bucket, so the grand measured total does not change and nothing is double-counted.
- Every snapshot includes `as_of_seq`, `generated_at`, per-source `coverage` (`complete | partial | unknown`), `pending_join_count`, and `collector_health`. Clients must show partial coverage, and must not present a snapshot as complete unless every contributing source reports `complete`.
- **Documented gaps (S3):** `assistant.usage`, `session.idle`, `session.title_changed`, `assistant.intent`, and `tool.shell_output` are **ephemeral**, meaning not persisted and not replayed. A reader that only reads files therefore cannot rely on them. Live stdout is not claimed as available to the collector.
- **Unknown:** whether spans are written only at span end (S6 asks this), so in-progress usage may be absent until completion.

## 8. Lifecycle (proposed)

Each invocation has an evidence-derived `state` and separate, independent observation qualifiers:

- `state`: `started | running | waiting_idle | completed | failed | cancelled | terminal_unmatched | orphaned | stale | unknown`
- `freshness`: `current | stale | unknown`, based on `last_evidence_at` compared with collector health
- `evidence`: `explicit | heuristic | none`, plus the `evidence_ref` of the deciding record

| Source evidence (candidate mapping) | Result | Status |
|---|---|---|
| `subagent.started` (S3) / hooks `subagentStart` (S2) | `started` | **Documented** events. A start does not prove that the invocation is still running. |
| `subagent.completed` matched by J1 | `completed` | **Documented** "finished successfully" |
| `subagent.failed` matched by J1 | `failed` | **Documented** |
| `abort` (S3) | **turn**-level `cancelled`. An invocation is `cancelled` only when explicitly linked. | **Documented** turn event. The invocation link is **unknown**. |
| `session.idle` (S3) | **session**-level `waiting_idle` | **Documented** as ephemeral and turn-scoped. It is **not** invocation completion. |
| `session.task_complete` (S3) | A session-level completion claim | It does not complete child invocations. |
| `session.shutdown` (S3) with an unmatched open child | Session `ended`; child `orphaned` | Parent termination never completes a child. |
| Terminal with no matched start | `terminal_unmatched` | Duration is unavailable. |
| Open invocation with no evidence for the configured threshold | `stale` (`evidence = heuristic`) | This is a heuristic. It is **not** a terminal state, and the threshold is **unknown** until it is measured. |
| Explicit, verified per-invocation running signal | `running` | **Unknown.** No such signal is documented in S1–S4. `running` is unreachable until a fixture shows one, and tool activity alone only updates `last_activity`. |
| No lifecycle evidence or no identity | `unknown` | — |

Session-scoped evidence (`session.idle`, `session.task_complete`, `session.shutdown`, unlinked `abort`) updates the **session** entity only. It is not propagated to invocations, because no join rule (§6) links it to a specific `invocation_key`. The only exception is `orphaned`, which marks an unmatched open child after an explicit session end.

`stale` means observation was lost, `unknown` means no evidence exists, `waiting_idle` means an explicit idle signal was received, and `completed` means an explicit terminal event was received. The contract keeps all four distinct.

## 9. Usage and pricing (proposed, with documented semantics)

```text
UsageFact { metric, value?, unit, basis, scope, inclusion, model?, source_record_key,
            attribution, price_status, price_ref? }
```

| Basis / scope | Candidate source | Documented semantics |
|---|---|---|
| `measured` / per call | `assistant.usage` (S3) | `inputTokens` **includes** `cacheReadTokens` and `cacheWriteTokens`. `reasoningTokens` is a **subset** of `outputTokens`. The event is ephemeral, so on-disk availability is **unknown**. |
| `measured` / per call | chat spans in the OTel JSONL file (S4, S6) | The pinned docs describe compaction spans and `gen_ai.client.inference.*` metrics. The exact span-attribute names in the local file are **unknown**. |
| `self_reported` / per invocation | `subagent.completed/failed.totalTokens` (S3) | Described as "total input and output tokens consumed." Cache and reasoning inclusion is **unknown**. |
| `self_reported` / per session | `session.shutdown.modelMetrics`, `session.compaction_complete.compactionTokensUsed` (S3) | The overlap with per-call facts is **unknown**. |
| `billing_units` | `cost` (multiplier), `session.usage_checkpoint.totalNanoAiu`, `totalPremiumRequests` (S3) | These are not tokens and not currency. Keep them as a separate unit family. |

These rules are proposed:

1. **Never sum across bases.** Do not add a `self_reported` total to the `measured` facts it may summarize. Show both, together with the difference.
2. **Subsets are not addends.** Displayed totals are `input + output`. Cache read/write and reasoning appear as "of which" breakdowns. If the source's inclusion rules are unknown, show components only.
3. Sum only facts with the same `metric`, `basis`, `unit`, and `scope`, after deduplication, and always report coverage with the sum.
4. Compaction usage counts once. S4 says compaction emits no extra `assistant.usage` while OTel token counters include it, so the two sources differ in coverage and must not be merged.
5. `price_status`: `priced | unpriced | not_applicable | unknown`. **Unknown or unpriced is not zero.** A currency estimate needs an official, dated price source, and partial coverage must be visible. This pass makes no pricing claim.

## 10. Client data contract: SwiftUI menu bar and terminal CLI/TUI (proposed)

Both clients consume the **same** collector DTOs over the same IPC (§11). Neither parses Copilot files or opens the store directly.

| Operation | Request | Response |
|---|---|---|
| `hello` | `client_kind` (`menubar` / `cli` / `tui`), `supported_contract_versions` | `contract_version` or `incompatible_version`, `collector_version`, `capabilities` |
| `health` | — | Per-source status, cursor lag, pending joins, last successful ingest, warnings |
| `snapshot` | `view` (`summary` / `sessions` / `agents` / `usage`), filters, `page_token`, `limit` (≤ cap) | `as_of_seq`, `coverage`, items, `next_page_token` |
| `detail` | `entity_key`, `section`, `page_token` | A bounded, redacted page using §3 text fields |
| `subscribe` | `from_seq` | Ordered `update{seq, kind, keys}`, or `resync_required` if `from_seq` has been evicted or the client fell behind |

- **Summary DTO:** `active_confirmed`, `open_unconfirmed` (stale/unknown), `waiting_idle`, `terminal_recent`, `unattributed_usage`, `coverage`, `data_age`. Confirmed and unconfirmed counts are never merged.
- **Agent DTO:** `invocation_key`, `session_key`, agent name and display name, `task_title`, `assignment` (§3 shape), `state` + `freshness` + `evidence`, `since_observed_start`, `last_activity`, usage facts by basis, and `attribution`.
- **Menu bar:** renders the DTOs and does not compute states or totals itself.
- **CLI/TUI:** `--json` output is the DTO wrapped in `{contract_version, ...}`. Diagnostics go to stderr. Exit codes follow [PLAN.md §9](../PLAN.md#9-optional-terminal-frontend). The CLI and TUI **never** launch a browser, the menu-bar app, or any graphical window. They may only connect to a collector, or start a headless one, under §11 ownership rules. `--follow` cancels only the observation, never an agent.
- **Shared rendering:** both clients render unknown, redacted, and truncated values with distinct non-color labels. Terminal output escapes control sequences (S3 notes that shell text can contain them).

## 11. Ownership, IPC, and privacy boundaries (proposed)

- **Single writer:** exactly one collector process per user owns source reads, cursors, and store writes. It is elected by an exclusive lock on a file in the app-owned state directory, and the lock (not the socket's existence) is authoritative. Clients are read-only and there can be many of them. A second collector that starts while the lock is held exits and directs clients to the owner. See [architecture-proposal.md](architecture-proposal.md#3-single-writer-ownership-and-multiple-clients).
- **Private local IPC:** a Unix-domain socket in a per-user directory with mode `0700`. The peer UID is checked and must equal the owner. There is a maximum message size, per-client bounded queues, and request timeouts. No TCP or HTTP listener. A stale socket is unlinked only by the lock holder.
- **Read-only allowlist:** only owner-approved roots, stored as aliases, are read. Each path is canonicalized and must remain under an approved root after symlink resolution. Paths containing `..` or escaping symlinks are rejected. The final path component is opened without following symlinks where the platform supports it. After open, the descriptor's identity must still match the canonical path, to limit time-of-check/time-of-use races. Credential files are never read. Nothing is written to source roots. Exact macOS APIs are **unknown** until the local spike.
- **Redaction:** the default is metadata and usage only. Assignment, tool arguments, output, and responses are persisted only after explicit owner opt-in and only redacted and bounded. S3 notes that `tool.shell_output` is secret-filtered per chunk without cross-chunk reconstruction, so the collector applies its own redaction regardless.
- **Bounded logs:** diagnostics contain codes, counts, aliases, and offsets only, never content or absolute paths. Logs have a size cap, rotate, and are written only to the app-owned state directory with restrictive permissions.
- **Limits:** record size, pending tail, pending joins, detail page size, persisted detail bytes, IPC message size, subscription queue depth, and diagnostic volume are all bounded. **The values are unknown.** They will be set from measurements after fixtures arrive and are not invented here.

## 12. Open unknowns (consolidated)

The following are **unknown**:

- The on-disk equivalence of the S3 envelope and field names.
- Whether a native event `id` is present on disk.
- The relation between `agentId` and `toolCallId` (J3).
- Span fields, flushing behavior, and the span ↔ event link (J4/J5).
- Where the task title and assignment live.
- Persistence of usage on disk, and the cache/reasoning inclusion of `totalTokens`.
- Rotation and record-size behavior.
- macOS file-identity semantics, lock semantics, and peer-credential APIs.
- Retention.
- Official pricing.

None of these is resolved by this document.

## 13. Requested redacted fixtures (smallest set; none supplied or fabricated)

These are additional to the list in [feasibility.md](feasibility.md#smallest-owner-provided-redacted-fixtures-needed). Provide only synthetic or redacted material, together with the installed Copilot CLI version:

1. Three to five consecutive on-disk session-event records, with values replaced, showing the key names of the envelope (`id`, `parentId`, `agentId`, `type`, `timestamp`). This confirms or refutes the S3 equivalence.
2. One `subagent.started` record, its spawning `tool.execution_start`, and its terminal record, with matching IDs kept consistent but anonymized. This confirms J1/J2 and where the assignment lives (§3). The assignment text should be replaced by a length marker.
3. One sub-agent-originated event carrying `agentId`, plus anything that links it to `toolCallId`. If no link exists, say so (J3).
4. One chat span and its direct-parent `invoke_agent` span, plus one negative case (a different trace, or a non-direct parent). Keep `trace_id`, `span_id`, and `parent_span_id` consistent but anonymized (J4).
5. A record showing per-call usage, if any exists on disk, together with any `totalTokens` self-report for the same invocation. Any recorded usage from a source may stand in for this (§9). Fabricated values must not.
6. File metadata only (sizes, inode-change yes/no, presence of a trailing newline) captured before and after an append, a session restart, and a rotation. No content is needed.

If an item cannot be supplied, keep it as **unknown**.

## 14. Future validation checklist (not run; no code or tests exist)

- [ ] Fixtures confirm or refute every **candidate mapping** in §3, §8, and §9. Refuted rows are removed or marked `not_supported`.
- [ ] Event IDs and span IDs never cross-populate. The event `parentId` chain is never used for hierarchy.
- [ ] Partial EOF is not parsed. Truncation, replacement, rotation, disappearance, reappearance, and permission loss behave as described in §5.
- [ ] A crash injected between parse and commit replays to identical state. Duplicate IDs are no-ops, and identical payloads with different IDs stay distinct.
- [ ] J4 joins only direct parents in the same trace. Cross-trace, ancestor, timestamp, and name-only cases stay unattributed.
- [ ] Pending joins expire into the unattributed bucket, and late resolution moves totals without double counting.
- [ ] Idle, stale, unknown, and completed remain distinct. Parent shutdown leaves children `orphaned`.
- [ ] Cache and reasoning are never added on top of input/output. Self-reported totals are never summed with measured totals. Unknown and unpriced values never render as `0`.
- [ ] The menu-bar and CLI clients show identical DTO values for the same `as_of_seq`, and the CLI never opens any UI.
- [ ] Allowlist escape, symlink, and permission tests pass. Logs contain no content or absolute paths. IPC rejects other UIDs and oversize messages.
- [ ] A second collector cannot acquire the writer lock. Multiple clients reconnect and resynchronize.
- [ ] All of the above runs locally on a supported Mac. This Linux cloud environment cannot perform it.
