# Copilot event-source feasibility

**Status: partial desk pass; blocked on owner-provided evidence.** This is a bounded documentation review, not a validated go/no-go or approval to implement. No local Copilot data, personal transcript, macOS UI, or live session was accessed or tested. A follow-up refines the [collector contract](collector-contract.md) (`0.1.0-draft`) and adds a provisional [architecture proposal](architecture-proposal.md); both remain unvalidated and do not change this status.

The Linux cloud environment cannot access the owner's local `~/.copilot` data or `<local-checkout>/token-monitor`. The public `a-wf/token-monitor` repository was consulted only to pin a version and inspect its license; its code and assets were not accessed.

## Evidence labels and scope

- **Documented** — stated in the cited public Copilot documentation.
- **Source-observed** — directly present in the repository or a pinned public repository reference.
- **Proposed** — a product or contract recommendation, not an implemented or validated behavior.
- **Unknown** — not established by the available documentation or schemas.

The evidence review was performed on 2026-11-04. The GitHub Docs pages below are continuously published and do not expose a versioned snapshot; their exact URLs and review date are pinned here rather than presenting them as immutable versions. For the hook configuration, the documented configuration format is version `1`; this is not a version of the hook payload schema.

| Source | Version/pin | Evidence used |
|---|---|---|
| [About GitHub Copilot session data](https://docs.github.com/en/copilot/concepts/security-governance-and-network-settings/session-data) | Current public page, reviewed 2026-11-04; no published page version | Local session data locations and broad data categories |
| [GitHub Copilot hooks reference](https://docs.github.com/en/copilot/reference/hooks-reference) and [Using hooks with GitHub Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/use-hooks) | Current public pages, reviewed 2026-11-04; hook config format version 1 | Supported hook events, documented example payloads and handler limits |
| [`a-wf/token-monitor` license at commit `badb48c7436054f120b70d37a9f97d5c2067911f`](https://github.com/a-wf/token-monitor/blob/badb48c7436054f120b70d37a9f97d5c2067911f/LICENSE) | Tag `v0.55.0`, tag points to the pinned commit; inspected 2026-11-04 | License only; no source or assets inspected |
| Repository [README.md](../README.md) and [PLAN.md](../PLAN.md) | Current checkout | Repository describes itself as documentation only; planned sources and gates |

**Source-observed:** the inspected `token-monitor` version's `LICENSE` is MIT. This is not a recommendation to reuse it, select a license for this project, or copy its code or assets. The public repository is reference-only; no further inspection was made.

## Candidate integrations

Exactly two candidates were considered. Neither is sufficient to pass M1 on current evidence.

### 1. Copilot CLI local session data — investigate only with redacted fixtures

**Documented:** Copilot CLI stores complete local session records under `~/.copilot/session-state/` and a subset in a local SQLite session store. Session data can include prompts, responses, tools used, and file changes. The documentation does not define an `events.jsonl` contract, event names, field-level schema, local SQLite schema, or schema compatibility policy.

The pinned Copilot SDK event documentation (source S3 in the [collector contract](collector-contract.md#0-evidence-labels-and-pinned-sources)) documents an SDK event envelope and says persisted events are saved to a session event log on disk, while usage, idle, title, and shell-output events are ephemeral; it does not establish that the local files use that format.

**Unknown:** whether the `events.jsonl` path and event kinds noted as starting observations in [PLAN.md](../PLAN.md) are stable or even present for the owner's installed version; whether subagent starts and terminals carry matching call IDs; whether title, full assignment, tool output, usage, or trace identifiers are recorded; whether records are flushed while work is in progress; and the source's record-size, rotation, or retention limits. No local `~/.copilot` data was available in this Linux cloud environment.

**Proposed disposition:** keep this as the most promising read-only source to validate, but do not parse or promise any undocumented schema. Restrict any future reader to an owner-approved local root and use version-pinned, redacted fixtures before implementation.

| Requirement | Finding |
|---|---|
| Lifecycle / idle / stale | **Unknown.** Public session-data documentation describes session history, not a live lifecycle event contract. |
| Title / assignment | **Unknown.** Broad session content is documented; field coverage, truncation, and per-subagent attribution are not. |
| Tool output | **Unknown.** Tools used are in scope for session data, but raw output, streaming, and retention are not specified. |
| Agent/session IDs | **Documented** session data exists; **unknown** event-level session, agent, and invocation ID fields or join semantics. |
| Usage | **Unknown.** No local record schema or metric semantics were documented in the reviewed page. |
| Explicit trace joins | **Unknown.** No trace/span contract or mapping to invocation IDs was documented. Never infer joins from timestamps, model, or names. |
| Buffering / flushing | **Unknown.** No write timing, cursor, or partial-record behavior documented. |
| Limits / evolution | **Unknown.** No record-size, retention, rotation, or forward-compatibility guarantees documented. |

### 2. Copilot CLI hooks — documented events, but unsuitable as a transparent collector today

**Documented:** the supported CLI hooks include session start/end, user prompt, tool pre/post/failure, agent stop, subagent start/stop, and errors. The published payload examples include a `sessionId` and timestamp; `postToolUse` includes `toolResult.textResultForLlm`; `subagentStart` includes agent name/display name/description; `subagentStop` includes `agentId` and response. Hooks running inside a subagent may include `agentId`, `agentType`, and `parentAgentId`. `sessionEnd` has a reason; `subagentStop` is described as normal completion. Notifications are asynchronous and can concern idle or completion, but do not establish a durable lifecycle stream.

The docs state the hook output cap is 10 MiB per invocation and the default command-hook timeout is 30 seconds. Those are hook-handler limits, **not** guarantees for event buffering, delivery, replay, or source log size. Hook configuration requires adding a command or HTTP hook at user/repository level; a command may affect agent behavior, block a tool, or expose prompt/tool data. An HTTP hook sends the payload to a configured endpoint.

**Unknown:** token usage/cost fields; whether `textResultForLlm` is complete raw tool output; streamed output; guaranteed durable delivery/retries/cursors; and reliable idle detection. The published `subagentStart` payload has no invocation ID, while `subagentStop` has an `agentId`; these payloads alone do not prove an explicit start-to-stop join. A main-agent stop means a turn ended, not that every child completed. No pairing by timestamp or display name is allowed.

**Proposed disposition:** do not install or configure hooks as part of this pass. Reconsider only with explicit owner opt-in and a redacted fixture demonstrating IDs, data minimization, and safe non-interfering behavior. Hooks can be a future event source, but are not a transparent read-only file collector.

| Requirement | Finding |
|---|---|
| Lifecycle / idle / stale | **Documented** session and subagent start/stop hooks; idle notification is asynchronous. **Unknown** reliable liveness and subagent failure/cancellation mapping. |
| Title / assignment | **Documented** subagent name/display name/description. Full task assignment and a safe start/terminal join are **unknown**. |
| Tool output | **Documented** `textResultForLlm` after successful tool calls and errors after failures; raw/full/streaming output is **unknown**. |
| Agent/session IDs | **Documented** session ID; subagent identity fields are event-dependent. A shared invocation ID on start and stop is **unknown**. |
| Usage | **Unknown.** No usage counters or accounting semantics in the reviewed hook payloads. |
| Explicit trace joins | **Unknown.** No trace/span IDs in the documented examples; do not infer. |
| Buffering / flushing | **Unknown.** Hooks are event callbacks, not a durable replay/cursor API. Hook timeout/output caps do not establish collector buffering. |
| Limits / evolution | **Documented** hook config version 1, 30-second default command timeout, and 10 MiB output cap. Long-term event schema compatibility and input-payload limits are **unknown**. |

## Bounded recommendation and decisions

**Proposed:** record a **partial / blocked** outcome. Do not choose an implementation source, claim implementation readiness, or claim a final go/no-go. First request the small redacted fixture set below. If local session data cannot establish the required behavior, reassess supported options only in a separately authorized scope. Do not add a dependency, install hooks, add configuration, or access personal data in this desk pass.

Open decisions for the owner:

1. Which Copilot surface(s) are in scope: local Copilot CLI only, or other local/hosted surfaces too?
2. Which exact source roots and installed Copilot version may a future collector read?
3. May any prompt, assignment, tool arguments/results, or final response be retained? What redaction and retention boundary is required?
4. Is a hook-based, opt-in adapter acceptable if it can observe otherwise unavailable lifecycle events?
5. Which metrics are required, and is session/agent usage acceptable only when an explicit measured source is available?
6. What macOS version, Intel support, app-owned state location, and private IPC policy are approved?
7. Does the owner wish to consider any code reuse or choose a project license? Neither is decided here.

## Smallest owner-provided redacted fixtures needed

No fixtures were present or invented. Supply only synthetic or carefully redacted records, never personal raw transcripts or credentials:

1. The source/version and a few representative records for one session with one subagent start and terminal event, including source-native session, invocation, parent, and trace identifiers if they exist. Include title/assignment fields and a normal, failed, cancelled, or missing terminal case where supported.
2. One successful and one failed tool event showing whether arguments, complete results, final response, and output chunks are actually recorded; redact content and paths.
3. A measured-usage example and any self-reported usage example, with units and field definitions, plus linked chat/invoke spans with trace ID, span ID, and parent span ID if available. If absent, say so; do not synthesize links.
4. Two safely redacted snapshots of the same source while a record is incomplete and after it is complete, plus one append/restart or rotation example, to establish flushing, partial-line, replay, and cursor behavior.
5. One unknown/additional-field schema example and a record-size or documented bound, if available.

If an item cannot be supplied, preserve it as **unknown**; do not fill the gap with a mock presented as observed evidence.

## Acceptance checklist and evidence map

| Acceptance item | Evidence in this pass | Status / limitation |
|---|---|---|
| Read `PLAN.md` and `README.md`; keep scope documentation-only | Repository status and this scope statement | Done; no application code, dependencies, configuration, executable, CI, or tests added |
| Use supported public docs and repository-accessible schemas; pin sources | [Evidence table](#evidence-labels-and-scope) | Partial; public docs have no immutable page version; local event schema unavailable |
| Evaluate at most two integrations | [Candidate integrations](#candidate-integrations) | Done; two evaluated |
| Cover lifecycle, title/assignment, tool output, IDs, usage, explicit joins, buffering, and limits | Candidate requirement tables and [collector contract](collector-contract.md) | Covered; unknowns remain explicit |
| Propose shared collector contract and local privacy boundaries | [Collector contract](collector-contract.md) | Proposed only; no implementation or Mac verification |
| Include redacted fixture requests | [Fixture list](#smallest-owner-provided-redacted-fixtures-needed) | Done; no fixtures available |
| Bounded recommendation and open decisions | [Recommendation](#bounded-recommendation-and-decisions) | Partial / blocked, not final go/no-go |
| Acceptance evidence, artifact links, limitations | This checklist and [README links](../README.md) | Included |
| Proposed local validation plan, tests future-only | [Local validation plan](#local-validation-plan-future-work-only) | Proposed; no test code or runnable project exists |
| Do not claim M1 passed without fixtures, demonstrated redacted data-to-menu path, and final gate | [M1 gates](#m1-gates) | Explicitly unmet |
| Follow PR template if drafting PR; no automatic merge | Repository has no PR template in this checkout; draft PR #2 is open and not merged | No template applicable; the PR is not a merge or approval |

## Local validation plan (future work only)

After the owner supplies fixtures and separately approves implementation, create tests in the chosen project's existing test framework:

- Parser/contract tests for redaction, provenance, unknown-field preservation, duplicate IDs across namespaces, partial lines, append, rotation, truncation, permission loss, and bounded records.
- Lifecycle/attribution tests for explicit joins, unjoined/conflicting IDs, idle versus completion, stale/unknown states, orphan children, and late evidence.
- Accounting tests for prompt/output/cache/reasoning overlap, self-reported versus measured totals, unknown/unpriced values, and no double counting.
- Replay tests for duplicate delivery, cursor commits, restart, and schema evolution.
- IPC/client contract tests proving the macOS frontend and terminal client read identical collector snapshots, with bounded queues and reconnect/resync.
- On a Mac, manually verify source permissions, privacy/redaction, VoiceOver/keyboard behavior, data freshness, and the redacted data-to-menu path. This cloud environment is Linux; none of those checks were performed.

**Proposed future commands, not run:** if Go is selected for the collector, `go test ./...`; if Swift packages are selected, `swift test`, followed by the macOS app's UI/accessibility checks on a supported Mac. There is no source tree or test target in this repository today, so these are not currently runnable here.

## M1 gates

**Unmet:** representative redacted fixtures; demonstrated redacted source-to-menu path; measured flushing/lifecycle/usage behavior; selected integration and platform; and an owner-approved final go/no-go. Publishing these documents does not satisfy PLAN.md M1 and does not authorize implementation.
