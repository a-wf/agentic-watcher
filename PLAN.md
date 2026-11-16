# Copilot Agents Monitoring — Implementation Plan

## 1. Summary and status

Build an original, standalone, Copilot-only monitoring product for the private, user-owned `a-wf/Copilot-agents-monitoring` repository. The primary interface is a macOS menu-bar widget backed by one local collector and shared state. An interactive terminal-native CLI/TUI may follow without a second ingestion pipeline.

**Status: planning only.** The repository exists; no application has been implemented and no feasibility result is established by this document. This document may be committed and pushed to the private repository. Authorization to author or publish documentation is not approval to implement the application. The next engineering activity requires separate approval for a bounded feasibility spike.

The product and UI should be user-owned and original. `token-monitor` is an inspiration and a future feature-inventory reference, not a source to copy wholesale. Every architecture, platform, integration, and technology choice below remains provisional until validated.

### Goals

1. Show trustworthy live Copilot agent activity grouped by session and project, including observed subtask titles, full assignments, states, and drill-down where the data supports them.
2. Provide Copilot token usage, history, and defensible pricing estimates where supported.
3. Preserve uncertainty: unavailable data must not become fabricated activity, progress, usage, or cost.
4. Keep source access read-only, local, bounded, and user-controlled.
5. Inventory all relevant `token-monitor` Copilot capabilities as a parity target without claiming that parity or implementation is already confirmed.

### Initial non-goals

- Multiple providers, cloud synchronization, account switching, or cross-device aggregation.
- Remote execution, cancellation, task submission, or other control of Copilot.
- A browser dashboard or graphical interface launched by the CLI.
- Scanning the whole home directory, collecting credentials, or modifying Copilot source logs.
- Mandatory SDK migration, instrumentation replacement, or a permanent system-wide service.
- Generated progress titles, inferred completion percentages, or unsupported billing claims.
- Export/import, configurable retention, and extensive analytics unless separately justified and approved.

## 2. Evidence, inventory, and scope

**Planned artifacts:** `docs/feature-inventory.md`, `docs/evidence-and-capabilities.md`, and `docs/decisions/`.

The following are starting observations to verify, not promises of stable or complete integration:

| Source or relationship | Current evidence | Required verification |
|---|---|---|
| `~/.copilot/session-state/<session>/events.jsonl` | Reported to contain `subagent.started` / `subagent.completed` and some duration/token self-reports | Schemas, identifiers, ordering, terminal outcomes |
| `~/.copilot/otel/copilot-otel-*.jsonl` | Chat spans may contain measured per-call usage | Availability, units, completeness, emission delay |
| Chat → `invoke_agent` | A same-trace direct `chat.parentSpanId` relationship may expose `gen_ai.agent.name` | Redacted positive and negative fixtures |
| Registry agent identity → span identity | Equality not established | Explicit mapping evidence; never assume equality |
| Full assignments, titles, model, reasoning settings | Availability and mappings not established | Field-by-field fixture verification |
| Full stdout, tool output, final response streaming | Not verified | Supported source, actual payload coverage, flushing behavior |
| Idle/wait detection and supported APIs | Not verified | Documentation and observed behavior |

During separately approved research, inventory `https://github.com/a-wf/token-monitor`:

- Record inspected version/commit, date, documentation, relevant files, and license evidence.
- Enumerate **all relevant Copilot monitoring capabilities** actually found, including views, filters, accounting, history, pricing, configuration, and operational behavior.
- Give each row evidence, applicability, proposed disposition, dependency, and an acceptance test. Classify non-Copilot/provider/account features as out of scope rather than silently omitting them.
- Treat the inventory as the basis for a parity target, not a claim that the source has already been inspected, the features are implemented, or complete parity is guaranteed.
- Prefer original code and UI; any reuse requires exact-file/version license review and retained notices. Do not select or publish a repository license without the owner's decision.

### Initial feature matrix

**Required** denotes a product requirement, not proof the underlying data exists. **Conditional** depends on a permitted, verified source.

| Capability | Classification | Delivery rule |
|---|---|---|
| macOS menu-bar summary and native detail popover | Required | Primary frontend |
| Single shared local collector/state | Required | All clients consume the same accounting |
| Sessions/projects and observed agent identities | Required | Unknown identity/group remains explicit |
| Active counts by session/project | Required | Separate confirmed activity from uncertain liveness |
| Observed subtask title and full assignment | Conditional | Display exact available source fields |
| Role/name/model/reasoning setting | Conditional | No inference from conventions or model defaults |
| Lifecycle, elapsed time, latest tool activity | Required | Evidence-qualified; unsupported fields unavailable |
| Tool logs/output, final responses, errors | Conditional | Only captured, safely rendered records |
| Prompt/output/cache/reasoning accounting | Required | Preserve metric semantics; avoid double counting |
| Model/session/project/date usage | Required | Explicit unattributed bucket where needed |
| Agent-level usage | Conditional | Explicit identifiers/verified relationships only |
| Local historical trends | Required | Show source coverage and incomplete periods |
| Official-source pricing estimates | Conditional | Partial/unpriced is never reported as zero cost |
| Quota, limits, remaining allowance | Conditional | Documented permitted sources only |
| Terminal-native CLI/TUI | Deferred | Same collector; never launch a browser or graphical UI |
| Notifications, advanced analytics, export/import | Deferred | Separate justification and approval |
| Retention configuration | Conditional | Add when persistence/volume/privacy needs justify it |
| Full stdout stream, reliable idle detection | Unverified | Not a release promise |
| Exact `token-monitor` parity | Unverified | Inventory and evidence must establish coverage |

**Exit:** inventory and capability register distinguish verified, conditional, unavailable, deferred, and out-of-scope behavior.

## 3. Bounded feasibility spike

**Planned artifacts:** `docs/feasibility.md`, `docs/decisions/0001-architecture.md`, `tests/fixtures/redacted/`.

- Inspect only approved roots and a bounded set of representative sessions. Prefer owner-supplied redacted fixtures; never commit personal raw transcripts.
- Verify title and assignment fields with representative examples such as “Assess modal test coverage,” “Validate mixed Drawer Dialog behavior,” and “Fix remaining Sonar warnings safely.” Record whether each field is observed, unavailable, truncated, or delayed.
- Observe a genuinely running task and determine whether spans flush only after completion. Measure event/span delays, duplicates, missing fields, and session restart behavior.
- Check documented integration alternatives before choosing filesystem ingestion. Prefer a supported local integration if it meets coverage, privacy, and performance needs; retain existing sources unless demonstrated gaps justify new instrumentation.

### Provisional technology options

| Option | Benefits | Costs / decision condition |
|---|---|---|
| Go collector/CLI | Deployable binary, concurrency, practical IPC and CLI ecosystem | Validate Swift integration and SQLite packaging |
| Python collector | Fast parsing experiments and flexible schema handling | Runtime/distribution overhead for a standalone desktop product |
| Rust collector | Resource control and distributable binaries | Higher complexity unless team expertise justifies it |
| Swift-only core | Simpler native packaging | Must demonstrate a clean reusable terminal-client contract |

Provisional preference is SwiftUI `MenuBarExtra`, Go collector/CLI, and SQLite, subject to packaging and IPC results. Confirm the minimum macOS version: `MenuBarExtra` suggests macOS 13+, not macOS 12 support or a final platform promise. Validate a small end-to-end path before choosing a multi-language architecture. Do not introduce HTTP or an always-running daemon merely for symmetry.

**Exit:** documented go/no-go, source limitations, minimum OS, selected integration, and a demonstrated redacted data-to-menu path.

## 4. Shared collector contract and ownership

**Planned artifacts:** `docs/collector-contract.md`, `docs/decisions/0002-process-and-ipc.md`; potentially later `collector/`, `cli/`, and `macos/`.

- Separate source adapters, normalization, lifecycle/accounting, storage, and presentation. One collector owns ingestion cursors and database writes; clients consume versioned snapshots and incremental updates, never parse logs independently.
- Prefer a per-user Unix-domain socket in a private runtime directory. Validate socket ownership, peer access where supported, request limits, stale socket recovery, and protocol versions.
- If localhost HTTP proves necessary, require authentication and a narrow API; do not allow arbitrary filesystem reads.
- Restrict source roots to an explicit read-only allowlist and write only to the application's own state directory. Resolve symlinks safely to prevent root escape and scope expansion.
- Coordinate singleton ownership so concurrent clients cannot duplicate collectors or totals. Decide on-demand lifetime, attachment, idle shutdown, reconnect, and crash recovery.
- Launch at login is optional and requires consent; no privileged installation. The CLI may start a headless collector but must never launch a browser, popover, or application window.
- Contract operations should cover capabilities, health, summaries, sessions, agents, usage, bounded detail pages, and subscriptions. Subscriptions need sequence numbers, bounded queues, disconnect handling, and snapshot resynchronization.

**Exit:** two clients observe identical state through one collector, including reconnect and incompatible-version behavior.

## 5. Provenance and accounting

**Planned artifacts:** `docs/data-model.md`, `docs/accounting.md`; potentially later `collector/storage/migrations/`.

| Concept | Required identity / provenance |
|---|---|
| Source | Adapter, allowed root, file identity, schema version, coverage |
| Source record | Source-local identity or file generation/offset, payload digest, parse outcome |
| Session/project | Source identifiers, observed mapping, explicit unknown grouping |
| Agent invocation | Namespaced source invocation ID, assignment/title provenance, verified parent if available |
| Span | Trace ID + span ID, parent span ID, source reference |
| Lifecycle event | Invocation reference, event kind, source/observed times, evidence quality |
| Usage fact | Measured metric family, units, model, span/record reference, attribution quality |
| Price snapshot | Official URL, retrieval/effective dates, currency, model mapping, version/hash |
| Derived projection | Input references, derivation version, uncertainty, freshness |

- Keep source event time separate from collection time; represent missing or suspect timestamps. Namespace identifiers to avoid cross-session/file collisions.
- Preserve unknown fields needed for schema evolution without unnecessarily retaining sensitive payloads. Keep pending joins bounded and use only explicit identifiers and verified structural relationships.
- Never attribute by timestamp proximity, model, display name, or guessed registry/span equivalence. Permit later explicit evidence to resolve unattributed records without duplication; preserve conflicts and revisions instead of silently overwriting.

### Accounting rules

- Measured chat-span usage is authoritative for covered calls. Lifecycle `totalTokens` self-reports are a distinct reported metric, not additional usage; never add a self-report to spans it may summarize.
- Record whether input includes cache reads/writes and whether output includes reasoning. Treat reasoning as a subset when the source defines it that way; never blindly sum counters with unknown inclusion semantics.
- Show components separately when a non-overlapping total cannot be established. Unknown usage is unknown, not zero.
- Derive session/project/model/date totals from canonical usage facts, with visible unattributed usage. Explain date boundaries and timezone and avoid mixing incompatible windows.
- Show coverage gaps, delayed ingestion, corrections, and historical source limitations.

**Exit:** repeated ingestion, explicit late joins, and mixed measured/self-reported records produce stable, explainable totals.

## 6. Resilient ingestion and truthful lifecycle

**Potential later areas:** `collector/sources/`, `collector/ingest/`, `collector/lifecycle/`.

- Bootstrap only approved roots with bounded historical discovery. Read incrementally and persist file-generation identities and byte cursors.
- Buffer incomplete EOF records until complete; cap record size and report oversize/malformed data. Support append, replacement, truncation, rotation, disappearance, permission loss, and reappearance.
- Advance durable cursors transactionally with accepted records or recorded parse failures. Replay safely after crashes and distinguish replay duplicates from distinct identical-looking calls.
- Handle out-of-order arrival, late spans, schema variants, and delayed terminal events. Use filesystem notifications where useful with bounded reconciliation polling as fallback.
- Back off on inaccessible roots and expose collector health rather than silently appearing current. Retain only raw/detail material justified by drill-down and diagnostics.

### Lifecycle transition policy

| Evidence / condition | Result | Presentation rule |
|---|---|---|
| Explicit start | Started/open | Not proof of current execution indefinitely |
| Explicit running signal, if verified | Running | Show signal and freshness |
| Verified tool activity | Latest activity updated | Not completion or proof of continued running |
| Explicit wait/idle signal, if verified | Waiting/idle | Never treated as completed |
| Explicit completion | Completed | Only for matched invocation |
| Explicit failure/cancellation | Failed/cancelled | Do not infer agent failure from every tool error |
| Terminal event without matched start | Terminal, start unknown | Duration may be unavailable |
| Insufficient lifecycle or identity | Unknown | Do not invent a relationship |
| Open invocation loses reliable observation | Stale/unconfirmed | Timeout is a heuristic, not a terminal event |
| Parent/session ends with unmatched child | Orphaned/unresolved | Parent termination does not prove child completion |
| New evidence after stale/orphaned | Reconcile projection | Preserve provenance and previous uncertainty |

Separate lifecycle state, last activity, collector freshness, and liveness confidence. Show confirmed active and unconfirmed/open counts separately. Label open elapsed time “since observed start,” not CPU/run time; calculate terminal duration only from trustworthy timestamps or qualified self-reports. Never fabricate progress percentages, titles, assignments, or missing output.

**Exit:** lifecycle fixtures cannot leave every historical start permanently “running.”

## 7. Primary native menu-bar experience

**Potential later artifacts:** `macos/CopilotAgentsMonitoring/`, `docs/ui-behavior.md`.

Proposed hierarchy:

```text
Menu bar: CAM · 2 active · 1 unconfirmed

Copilot Agents Monitoring                  Data: 3s ago
Project: example-project
  Session: observed-session
    Assess modal test coverage             Running
      reviewer · model observed · since start 01:42
      Latest tool: read_file · 4s ago
    Validate mixed Drawer Dialog behavior  Unconfirmed
      Last evidence: 6m ago · completion not observed

Usage today: measured input / output       Coverage: partial
Estimated cost: partial / unavailable      Pricing freshness shown

[Session details] [Usage history] [Settings]
```

- The native popover/detail UI is the primary workflow, not the optional terminal TUI.
- Selecting an agent reveals its full **observed** assignment, identity, state evidence, model/settings, usage attribution, and bounded event timeline. Drill down into available tool arguments, logs/output, final responses, and errors; their availability is not confirmed.
- Distinguish “not captured,” “redacted,” “truncated,” “pending,” and “not supported.”
- Safely render Markdown, ANSI controls, URLs, and local paths; never execute embedded content or open links/files automatically. Offer explicit safe copy actions.
- Provide accessible names, keyboard navigation, VoiceOver order, scalable text, and non-color state indicators. Expose permissions, last successful ingestion, and recovery guidance without revealing secrets.

**Exit:** primary workflow works without Terminal or a browser, and missing evidence remains understandable.

## 8. Pricing, history, and conditional capabilities

**Planned artifact:** `docs/pricing-policy.md`; potentially later `collector/pricing/`, history queries and UI.

- First verify whether official Copilot documentation publishes applicable model/token prices at all. Keep token usage, documented request/credit consumption, quota, and estimated currency cost separate; never substitute another provider's API prices as official Copilot prices.
- Store official source URLs, retrieval date, effective date if available, units, model mapping, and cache/version metadata. Show stale, offline-cached, unsupported-model, and historically unavailable pricing.
- Do not silently apply today's price to history. Report priced subtotal plus unpriced coverage; missing price is not zero. Label estimates as estimates, never invoices or authoritative bills.
- Fetch public pricing only through an explicit disclosed policy, without user telemetry. Enable quota/limit views only via documented permitted sources, never credential scraping or private account internals.
- Add bounded historical aggregation with clear timezone, coverage, and aggregation semantics. Introduce retention/export/import only with an approved need, format, redaction policy, and deletion/import semantics.

**Exit:** fully or partially unpriced datasets cannot display a misleading complete monetary total.

## 9. Optional terminal frontend

**Potential later artifacts:** `cli/`, `docs/cli.md`. This follows the native baseline and requires separate approval. `cam` is a provisional executable name; verify naming, package, and local command collisions.

```text
cam status [--json]
cam sessions [--json]
cam agents [--session ID] [--project ID] [--json]
cam inspect agent ID [--json]
cam usage [--from DATE] [--to DATE] [--group-by model|session|project|agent|date]
cam logs agent ID [--follow] [--json]
cam doctor [--json]
cam tui
```

- Use the same collector, not a second ingestion pipeline. The CLI/TUI is genuinely terminal-native: no command launches a browser, graphical window, or menu-bar UI.
- Version JSON output; send diagnostics to stderr. Define stable IDs, filtering, pagination, output limits, and timezone behavior.
- `--follow` streams collector updates; Ctrl-C cancels observation only, never the underlying agent. Proposed exit codes: `0` success, `1` operational error, `2` invalid arguments, `3` unavailable capability, `130` interruption.
- Empty results are successful; partial coverage is explicit metadata, not necessarily failure. TUI navigation mirrors native grouping and drill-down using terminal-safe escaped text.

**Exit:** native and terminal clients agree on totals, identities, lifecycle states, and uncertainty.

## 10. Milestones, dependencies, and resource budgets

Budget milestones by bounded scope, fixture set, storage sample, and review decision, not invented calendar promises.

| Milestone | Dependencies | Scope budget and exit gate |
|---|---|---|
| M0: approved plan | Owner decisions | Documentation only; publication authorization does not approve implementation |
| M1: feasibility | M0 and explicit approval | At most two candidate integrations; representative redacted fixtures; explicit go/no-go |
| M2: collector core | M1 | One chosen adapter path, canonical schema, replay/lifecycle tests before UI expansion |
| M3: menu-bar MVP | M2 | Summary, grouping, drill-down, health; no CLI/TUI or speculative fields required |
| M4: usage/history/pricing | M2–M3 | Correct accounting and bounded history; conditional pricing may remain unavailable |
| M5: optional CLI/TUI | M3–M4 and approval | Shared contract only; no duplicate ingestion |
| M6: private release | Relevant gates passed | Signing/notarization decision, upgrade/recovery checks, owner approval |

Provisional measurement targets, to confirm or revise after M1:

- Test on a declared Mac/OS using a generated 100,000-record, 100-session dataset and up to 20 concurrent observed agents.
- Target p95 source-append-to-visible update ≤2 seconds **after data is flushed**, excluding upstream buffering; p95 warm summary response ≤250 ms and collector idle CPU <1% on the declared host.
- Initial combined idle-memory target ≤200 MiB, measuring collector and native UI separately.
- Bound record size, detail pages, pending joins, subscription queues, and diagnostic volume. Track database growth and indexing duration; publish measurements, not assumed benchmark claims.
- Stop scope expansion if correctness, privacy, or performance gates fail.

### Delivery and release gates

- Owner approves source roots, scope, feasibility work, and unresolved product decisions.
- Implementer prepares evidence fixtures and failing behavioral tests before changing behavior. Collector/accounting work passes replay, attribution, lifecycle, and privacy gates; native UI passes accessibility and missing-data review.
- An independent reviewer checks behavior against fixtures and requirements after tests pass. Release owner approves dependency/license audit, packaging, and private distribution. These are responsibilities, not a requirement to spawn agents or parallelize work.
- Architecture/source expansion requires updated decisions and tests before implementation continues.
- Use a per-user app and state directory without root. Decide Apple signing/notarization and distribution credentials outside source control; never commit private keys, signing secrets, personal logs, or account tokens.
- Test install, upgrade, database migration, collector replacement, login behavior, and uninstall. Retain user data on uninstall unless explicit deletion is chosen.
- Consider Homebrew only after naming, ownership, private distribution, and packaging are settled. Publish limitations and supported source/OS versions; do not imply official Copilot affiliation.

## 11. Risks and open questions

Resolve each before committing to the corresponding implementation:

1. **Data sufficiency:** can permitted sources expose live identity, assignments, terminal states, and useful output before tasks finish?
2. **Integration stability:** what supported APIs or documented sources exist, and what fallback is acceptable when schemas change?
3. **Product degradation:** is usage plus last-observed activity acceptable when reliable liveness or full output is unavailable?
4. **Platform:** minimum macOS version, Intel support, deployment hardware, signing, and distribution.
5. **Architecture:** confirm Go/Swift/SQLite and process lifetime only after the spike; avoid unnecessary daemon/IPC complexity.
6. **Pricing:** official Copilot pricing may not permit token-to-currency estimates; unavailable is acceptable.
7. **Privacy/storage:** approved roots, detail payload persistence, default retention, redaction guarantees, and diagnostic consent.
8. **Ownership:** repository privacy, branding, executable-name collision, license selection, and permitted reuse.
9. **Scope:** optional CLI/TUI and later features require separate approval; inventory does not make every feature an MVP obligation.
10. **Publication:** documentation can be committed and pushed to the private repository as authorized; this does not establish feasibility or authorize implementation.

## 12. Implementation routing

The eventual implementation is complex: cross-language packaging, evolving schemas, asynchronous joins, lifecycle uncertainty, and accounting correctness require coordinated architectural work. Route that work to a senior implementer after approval. Routine documentation and isolated UI tasks can follow established contracts.

## 13. Test plan and final acceptance

- **Fixtures:** redacted starts/completions, missing starts, orphaned children, duplicate IDs across namespaces, delayed spans, absent outputs, and unknown fields.
- **Attribution:** explicit same-trace parent joins succeed; missing/conflicting IDs remain unattributed; timestamp/model/name heuristics never join records.
- **Accounting:** overlapping cache/reasoning counters, measured versus reported totals, duplicates, replay, late corrections, and grouping reconcile without double counting.
- **Lifecycle:** idle is not complete; old starts become unconfirmed under documented policy; parent completion does not complete children.
- **Ingestion:** partial EOF, malformed/oversize lines, truncation, rotation, replacement, permission denial, process crash, restart, and schema evolution.
- **Persistence/IPC:** transaction recovery, migrations, concurrent clients, singleton races, stale sockets, reconnect, bounded subscriptions, and version mismatch.
- **Privacy/security:** allowlist escape, symlinks, permissions, credential-like values, ANSI/Markdown injection, path/link rendering, and absence of remote analytics.
- **Pricing/history:** stale cache, offline operation, unknown models, historical rates, partial pricing, timezones, and incomplete coverage.
- **Native UI:** keyboard/VoiceOver access, no color-only states, high-volume lists, missing details, collector failure, and stale-data indicators.
- **CLI/TUI:** JSON contracts, exit codes, safe output, follow cancellation, redirected output, and no browser/window launch.
- **Performance/release:** reproducible declared datasets, resource measurements, clean install, upgrade, login consent, signing/notarization, and uninstall behavior.

**Final acceptance:** the approved native baseline is useful without optional features; every displayed fact is traceable or explicitly qualified; all clients share one collector; no fabricated progress, attribution, totals, prices, or completion states appear. Implementation begins only after separate approval of the feasibility milestone.
