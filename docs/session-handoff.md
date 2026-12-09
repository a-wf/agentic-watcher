# Agentic Watcher: fresh-session handoff

Updated: 2026-12-09, after the local painted-cat test installation.
Read this file first. Do not load the old conversation or all checkpoints.
This is a handoff, not authorization to resume development, merge, or release.

For the full discussion scope, including rejected ideas and superseded work,
read [session-discussions.md](session-discussions.md). All 44 historical
checkpoint summaries are also preserved as individually readable files beside
the desktop backup. This handoff is a synthesis, not a verbatim chat export;
details already omitted by earlier conversation compaction cannot be recreated.

## Product overview: what Agentic Watcher is

Agentic Watcher is an independent, local-first macOS menu-bar app for observing
GitHub Copilot CLI sessions, nested sub-agents, token usage and costs. Its neutral
name is a future direction, NOT evidence of support for other AI providers.
It is not an official GitHub product or a replacement for Copilot.

The product has three connected but distinct parts:

1. **Sessions/Agents:** understand observed sessions, main-agent/sub-agent
   relationships, recorded lifecycle, recent activity and optional observer
   signals. "Session management" currently means monitoring, grouping, inspecting
   and presenting sessions, NOT starting/killing/resuming arbitrary Copilot
   sessions or managing their conversation files.
2. **Tokens:** one consistent accounting view across the header, Sessions Today
   summary and dedicated Tokens pages, with billing provenance and coverage.
3. **Companion pets:** an optional visual expression of activity, not the source
   of truth for session state or money. The original sprite-based 2D pet remains;
   the newer optional Pet3D surface is being migrated to painted 2.5D.

Native stack: Swift/SwiftUI views in an AppKit status-item/popover shell, CAMCore
collection/accounting, SQLite aggregate history, and WebKit/WebGL for the optional
painted/3D pet. Existing releases target Apple Silicon/macOS 13+ and are ad-hoc
signed, not Developer ID signed/notarized.

**Progress at a glance**

| Area | Delivered state | Remaining boundary |
|---|---|---|
| Core menu-bar app | Released through v0.7.5; pinning, refresh, settings/help, English/Chinese | Not every native accessibility/display configuration tested |
| Sessions and sub-agents | Released evidence-based lifecycle/tree, follow-up overlay, titles and details | Not a process inspector or full transcript/session controller |
| Token monitoring | Released unified totals, billing-first costs, period/model/session/tool views | Partial logs/retention are not complete account-wide billing |
| Native observer | Released optional activity overlay and separate live usage/context preview | Connection is not liveness; known deployment risks were accepted |
| Original 2D companion | Existing product feature with interactions/import/local expression options | Keep independent of the new renderer |
| Seven procedural 3D pets | Implemented and reviewed; later improvements still dirty | Visual approach rejected as the final look |
| Painted 2.5D cat | Integrated, tested and installed as a local test build | Real desktop interaction acceptance incomplete |
| Other painted species | Source artwork exists; renderer expansion path established | Not integrated; still use 3D fallback |

RTK diagnostics/integration were explored, implemented and later explicitly
REMOVED in v0.6.0 because the user found them unsuitable. Do not restore them
from historical plans. The optional pixel-office concept remains backlog only.

## 1. Start here

- Repository: `/Users/a-wf/Desktop/agentic-watcher`.
- Swift package: `macos/CopilotAgentsMonitoring`.
- Current branch: `feature/pet3d-bonus`, HEAD `e66e924`.
- Local `main`: `a7db22b` (v0.7.5 UX/release preparation).
- Both branches match their locally cached upstream refs; no fresh fetch was
  performed for this handoff. Do not assume the remote has not changed.
- There are substantial tracked AND untracked changes. Preserve all of them.
- Most recent functional request: install and test the new painted cat.
  An isolated test app was installed and launched; actual desktop interaction
  acceptance remains incomplete.
- Latest request: create this durable handoff so the old session can be retired.
  No new functionality is requested by that handoff request.

Suggested opening message in the new session:

> Read `docs/session-handoff.md`. Preserve all local changes; do not commit.
> Continue from the installed painted-cat test build, without redoing completed
> implementation/reviews or loading the entire old conversation.

## 2. User decisions and boundaries

- Do NOT commit: the user currently commits themselves. Earlier explicit
  commit/release requests were task-specific, not standing authorization.
- `main` is the official product state. Official installation/versioned release
  requires approved work integrated into main. The current feature-branch build
  is explicitly only a separate local TEST installation.
- Do not modify copilot-s unless explicitly requested.
- Preserve `docs/agent-office-backlog.md`, an unrelated untracked user file.
- Prefer Chinese for current product discussion; concise, useful explanations.
- Use only necessary agents, communicate skipped stages before work, and include
  a compact final `Stages:` line. Follow currently loaded routing instructions;
  this document is not a replacement for them.
- The user wants lively, natural painted 2.5D pets, not video, stiff cutouts,
  paper flips, or a visibly rotating flat card.
- Do not repeatedly ask the user to supply artwork. The successful cat pipeline
  combined Hunyuan3D/Blender pose guides and generated painted image sheets.
- Long-term goal: replace ALL optional 3D species with painted 2.5D counterparts.
  Cat first is an accepted implementation step, not the final species scope.
- The pre-existing primary 2D pet is independent of the optional Pet3D surface.
  Do not remove or replace that original 2D feature.
- Strolling occurs INSIDE the wider pet window, not by moving its native panel
  across the whole desktop.

## 3. What the whole session accomplished

Earlier work already represented in repository history:

1. Synced repository changes while retaining local work.
2. Built/polished native macOS session monitoring, token/accounting presentation,
   billed-credit alignment, source/agent detection, menu-bar daily spend,
   settings/help/localization, and public packaging/update workflows.
3. Added the original floating companion, optional local expression models,
   movement/gestures/reactions, and Copilot observer integrations.
4. Published successive versions through v0.7.5. v0.7.4 is commit `67d66e3`;
   v0.7.5 UX/release work is `a7db22b`. Do not redo those releases.
5. Started a separate optional Three.js/WKWebView pet feature, committed as
   `e66e924` on `feature/pet3d-bonus`. Later improvements are uncommitted.

Recent, still-uncommitted work:

- Fixed Day 4 reaction deadline/ack races in subcycle
  `pet3d-deadline-fixes-c1`; tests and both review gates approved.
  The user accepted that an already in-flight keyboard pulse may remain visible
  for up to about 0.8 seconds, but not beyond its fixed expiry.
- Redesigned seven procedural species (cat, dog, wolf, tiger, dragon, spider,
  owl), improved hit geometry, privacy disclosure, and Chinese text.
  Subcycle `pet3d-visual-day5-c1` passed correctness and test-quality review.
- The user still disliked the 3D appearance. Several rigid-part, procedural 3D,
  and unguided image-flipbook prototypes were rejected or superseded.
- Built a successful painted black cat with mesh-deformed idle/typing and
  3D-guided, repainted walking/transition frames. Fixed holes/fringes, scale and
  anchor jumps, mirrored look direction, wall turns, fallback fades, and queued
  mode requests. Sped up the transitions at the user's request.
- Integrated that cat into Watcher's existing optional pet surface. Other
  species retain the existing procedural 3D renderer until artwork is ready.
- Built, signed, installed, and launched the isolated local test app.

Important historical disclosure: v0.7.4 observer deployment shipped with
user-accepted transaction/update risks and coverage gaps. The later UX and
painted-cat work do NOT establish that these were fixed. Check the actual release
notes/code before making observer safety claims. Archived checkpoint 027 lists
the accepted issues; checkpoint 030 supersedes the older Day 4 race blockers in
029. Historical checkpoint "next steps" are not all current tasks.

## 3A. Sessions: behavior, progress and implementation

The Sessions/Agents UI lists observed session roots with nested invocations.
Titles resolve from saved names, workspace name/summary, a bounded first-message
excerpt when available in memory, then an ID fallback. Titles/task descriptions
are display data, not evidence that roots belong together.

- Main-row selected model comes from an observed selected-model event, never
  inferred from an arbitrary model call or a sub-agent.
- First recorded event is not necessarily the actual start. Last activity can
  include tools/sub-agents; it does not prove the main agent is working.
- Main lifecycle distinguishes no records, no shutdown observed, shutdown,
  shutdown followed by other records, and a qualifying root resume/start after
  shutdown. Generic later usage/tool records must NOT reopen a session.
- Menu-bar session count counts qualifying main sessions without shutdown since
  their latest recorded opening. It excludes sub-agents and is NOT a live
  working-process count. A recency timeout is not proof of completion.
- Open/recent and earlier-session groups are presentation, not lifecycle states.
  Completed sub-agents have their own disclosure/sort; failures stay visible.
- Sub-agent start/end joins require exact session + tool-call identity, not
  guessed timing/name/model matches. Missing starts/conflicts remain explicit.
- `write_agent` can resume a completed background agent without a new lifecycle
  start. A separate persisted follow-up overlay uses linked resume/activity and
  close evidence with a bounded 5-minute timeout. `read_agent` is not a resume.
  The original Completed/Failed lifecycle remains intact.
- A fresh, exactly matched native observer adds a separate "Observer now" line
  such as working, waiting for input, or idle. It does not rewrite log lifecycle,
  menu-bar count, canonical usage or persisted history. Absent/stale/overflowed
  observer data falls back to logs; heartbeat alone is not work evidence.

Code entry points, relative to the Swift package:
`Views/SessionViews.swift` under `Sources/CopilotAgentsMonitoring/`;
`Sources/CAMCore/Adapters/SessionEventAdapter.swift`;
`Model/SubagentFollowUp.swift`, `Model/CompletedSubagentSort.swift`,
`Store/FollowUpStore.swift`, `Sources/SessionTitleReader.swift`,
`Sources/SavedSessionNamesReader.swift`, `Pets/PetNativeFeed.swift`,
`Pets/PetActivity.swift` under `Sources/CAMCore/`.
Use exact current filenames when searching; do not reimplement these mechanisms.

## 3B. Token monitoring: accounting rules that must survive future work

Data path:

`allowlisted local events -> SessionEventAdapter usage lane -> transactional
deduplication/SQLite -> TokenUsageBuilder -> immutable AccountingFrame ->
header + Sessions Today/history + Tokens`

`session.usage_record` is the canonical basis. Earlier UI discrepancies came
from displaying unrelated telemetry/self-report bases as if they were the same.
That was fixed with ONE shared accounting frame, one clock/calendar and pricing
snapshot; do not return to independent per-page accounting.

- Displayed tokens = reported input + reported output.
  Cache read/write are already included in input; reasoning is an output subset.
  Show them as "of which", never add them again.
- OTel spans, `assistant.usage`, shutdown summaries, sub-agent self-reports and
  checkpoints are diagnostics, NOT additional canonical tokens.
- Receipts use stable usage identity where available (`accounting.usageId`,
  then API-call identity, then a scoped fallback). Aggregates and cursors commit
  atomically; replay/restart must not bill/count twice.
- Attribution normally follows the owning session log. Do not invent parent
  attribution from timestamps or unverified `sourceSessionId`.
- Day/month use local-calendar boundaries; Total means retained history, not
  lifetime account usage. Storage uses 15-minute UTC buckets and query-time
  local rollups. Missing fields/source coverage remain partial/unknown, not zero.
- Costs use Copilot's final non-BYOK `copilotUsage.totalNanoAiu` when valid.
  Current implementation: credits = nano-AIU / 1e9; USD = credits * .01.
  This value already reflects the logged Copilot tariff/discount: do not reprice
  `tokenDetails` or apply an extra model multiplier.
- Unbilled calls alone use fallback API-price estimates. Mixed scope is labelled
  partial estimate; missing rates are unpriced, never free. The legacy `cost`
  field is a premium-request multiplier, NOT dollars.
- Fallback prices can be manually refreshed from models.dev and cached offline.
  That is not official Copilot pricing, historical tariff reconstruction, or a
  reason to change already logged Copilot-billed amounts.
- Quota/limits are the latest locally logged snapshot with observation age,
  NOT a live account API query.
- Header, Sessions Today, 14-day strip and Tokens must agree for matching scope.
  Per-session Today lookup precedes the Tokens UI's 200-session cap.
- Tokens has Home/Models/Sessions/Tools subviews and Day/Month/Total periods;
  heatmap, trends and breakdowns reflect available retained records. Tool counts
  are not separately billed tool costs.
- Changing to an uncached period hides the previous period's numbers while
  loading. Error/unavailable must not masquerade as zero or stale new-period
  content. Pricing revision, local midnight/time-zone change and reset invalidate
  incompatible frames.
- Observer usage and context-window data are a separate partial, memory-only
  live preview. Never add that preview to totals/billing/history: ephemeral live
  events are not automatically reconcilable with persisted usage records.
  Context `currentTokens/tokenLimit` is not accumulated billed tokens.

Core files: `Engine/{Collector,CollectorService,TokenUsageBuilder}.swift`,
`Model/UsageRecordLane.swift`, `Store/TokenUsageStore.swift`,
`Pricing/{CopilotBilling,ModelPricing,ModelPricingSnapshot,ModelsDevCatalog}.swift`
under `Sources/CAMCore/`; `AppModel.swift` and
`Views/{TokensTabView,TokensSubviews,TokensDetailView,TokenFormat}.swift` under
`Sources/CopilotAgentsMonitoring/`. `HeaderSummaryGate` coordinates shared frame
requests; old TokenRequestGate code/tests are not evidence of separate UI totals.

Privacy/storage boundary: guarded read-only allowlisted Copilot roots, bounded
incremental reads and source coverage. SQLite history lives at
`~/Library/Application Support/CopilotAgentsMonitoring/history.sqlite` and
persists aggregates/identifiers/cursors, not raw conversation payloads.
Default retention is 180 days; reset clears app history/cursors, not Copilot logs.
Prompt/title/detail display text is bounded and memory-only. No telemetry upload.
Network operations are explicit features (manual pricing/update checks and
optional asset/model downloads), not background export of sessions or usage.

## 3C. How the painted 2.5D animation images were made

This is a HYBRID image/rig pipeline, not a video and not a fully 3D final render:

1. **Source style/poses:** pet artwork/turnaround and keyboard poses in `pet2-5/`;
   use the black-cat visual identity consistently across front/side/type views.
2. **Coherent motion guide:** use the Hunyuan3D-derived rigged cat in Blender.
   Render 12 in-place walking poses from its actual walk action, plus turn/stand
   guides. The 3D rig provides consistent gait and contact timing, not final fur.
3. **Painted sheets:** use the image-generation model to repaint guided poses in
   a single consistent sheet with a keyed green background. Generated images,
   not video, supply the final painted look.
4. **Frame processing:** chroma key, RGB un-matting/despill and speck removal;
   align frames to guides using silhouette overlap (IoU), common ground baseline
   and anchors. Pack WebP frames into generated JS assets.
5. **Idle/typing rig:** remove backgrounds, cut layered body/head/limb/tail/eye
   parts, fill hidden body plates, generate mesh/bone weights and eye layers.
   These poses use continuous mesh deformation instead of a flat sprite spin.
6. **Runtime animation:** WebGL2 mesh breathing, pupil/eye/blink/ear/tail motion,
   keyboard paw taps/mouse-arm movement; walking uses the painted flipbook.
   Derive translation speed from the guide cycle and apply speed/phase ramps
   together to reduce foot sliding.
7. **Natural handovers:** dedicated painted sit/stand/U-turn/reach-keyboard clips,
   matching scale/anchors and short dissolves. Requests arriving mid-clip are
   queued coherently. No rotating paper-card switch.

Files in the preserved archive explain each stage:
`pets3d/work/cat_rigged.blend` -> `pets25v3/render_poses.py` and `render_turn.py`
-> generated sheets/frames in `pets25v3/work/`
-> `process_walk.py`, `process_trans.py`, `process_totype.py`;
`pets25v2/cut2.py` + `rigs2.py` -> `pets25v3/pack_rigs.py`
-> `pets25v3/out/{rigs,walk,trans,totype}.js`
-> app importer -> bundled ES modules.

Avoid repeating failed approaches: unguided image sheets produced inconsistent
planted paws/body jitter; rigid cut-part rotations looked dead/paper-like;
the procedural 3D cat did not meet the user's appearance requirement.
The final pipeline is the approved direction, but other species need their OWN
coherent poses, cuts and transition artwork, not just a cat asset renamed.

## 3D. Exactly what "replace the 3D pets" means

Keep the existing optional surface/settings/native bridge, replace its renderer
per species. It is an incremental migration, not deleting every Pet3D file.

- **Done:** cat routes to painted engine/assets. Its wider native panel and hit
  geometry integrate with existing holds, activity, cues and lifecycle.
- **Still 3D:** dog, wolf, tiger, dragon, spider and owl.
- **Not part of this replacement:** the original separate 2D sprite companion.
- **Future migration unit:** one species' coherent front/type/walk/transition
  assets; import; register in JS + Swift; update allowlist/caps; verify geometry,
  transparency, bridge/scheduler, Reduced Motion, species switching and native
  sizing. Do not promise every species is already converted.
- **Final fallback removal:** only after every required species is migrated and
  accepted, with an explicit cleanup task. Do not delete the working fallback,
  pinned vendor or tests prematurely.

For detailed current behavior/validation/recovery, continue below. Repository
READMEs contain some older beta/schema caveats; `docs/feature-inventory.md` is a
historical reference assessment, NOT a checklist of already delivered features.

## 4. Current implementation map

Paths below are relative to `macos/CopilotAgentsMonitoring/`.

| Area | Entry points |
|---|---|
| Renderer selection | `Sources/CopilotAgentsMonitoring/Resources/Pet3D/index.html`, `pet-boot.js` in the same directory |
| Painted engine | Same resource directory: `pet25d.js` |
| Native bridge, scheduler, lifecycle | Same resource directory: `pet25d-page.js` |
| Cat assets | Same directory: `pet25d-cat-{rigs,walk,trans,totype}.js` |
| Existing 3D fallback | Same directory: `pet3d.js`, `pet3d-rigs.js`, `vendor/` |
| Species, panel sizes, message parsing | `Sources/CopilotAgentsMonitoring/Pets/Pet3D/Pet3DModel.swift` |
| Native surface creation | Same Swift directory: `Pet3DSurface.swift` |
| Resource inventory/caps/CSP | Same Swift directory: `Pet3DResources.swift` |
| Native transport/input/reactions | Same directory: `Pet3DWebHost.swift`, `Pet3DReactionModel.swift`, `Pet3DReactionDirector.swift`, `Pet3DKeyboardActivity.swift` |
| Asset import | `scripts/import-pet25d-assets.mjs` |
| JS tests | `Tests/Pet3DRendererTests/*.test.mjs`, including `pet25d.test.mjs` |
| Native/WebKit tests | `Tests/AppPresentationTests/Pet3DResourceTests.swift`, `Pet3DTests.swift`, reaction/interaction tests |
| Source harness | `Tests/AppSourceHarness/Pet3DInteractionChecks.swift` |
| Build/install | `scripts/install-app.sh` |
| Product notes | Package `README.md` |

The painted integration deliberately did NOT change `pet3d.js`,
`pet3d-rigs.js`, `pet3d.css`, or either CSP string. The first two already had
older uncommitted improvements; their current diff from HEAD is not caused by
the painted integration and must not be discarded.

Other untracked material to keep: `native-interaction-fixture.mjs`, `pet2-5/`
(about 90 MB of source artwork, walk sheets, scripts, Blender material), and the
unrelated backlog file. Run `git status --short` before touching/staging anything.

## 5. Runtime contract and non-obvious details

- `pet-boot.js` dynamically selects painted cat; other species load `pet3d.js`.
- The existing bridge stays named `window.pet3dNative`.
  Methods: `setActive`, `setReducedMotion`, `setHeld`, `poke`, `setPose`,
  `playCue`, `setActivityPulse`, `dispose`. Preserve revision/deadline guards.
- Page messages: `ready`, `hit`, `error`, `context` (lost).
  Hit payload uses sequence number, CSS viewport size and flat circle triples.
- Painted cat has THREE transparent canvases: underlay 2D, WebGL2, overlay 2D.
- Cat panel: 420 x 220 pt. Other species: 240 x 200 pt. Margin: 24 pt.
  Species switching rebuilds the surface, preserves bottom-left placement,
  clamps to display, and discards stale geometry.
- Native hits must be fresh (<=0.25 s) and match viewport. Bad/stale hits pass
  through. Painted alpha-grid colliders use >=35% coverage and <=48 circles;
  native parser limit remains 64. Geometry follows current frame/root transform.
- Asset decode: base64 WebP -> bytes -> Blob -> createImageBitmap with
  `premultiplyAlpha: 'premultiply'`. Texture unpack is premultiplied; blend is
  ONE / ONE_MINUS_SRC_ALPHA. Do not follow the older plan's `'none'` suggestion.
- CSP remains strict: no network; `img-src 'none'`; scripts/styles self only.
  Bundled resource aggregate was about 4.17 MB under the 8 MiB cap.
- Neutral/idle: sit 6-12 s, walk 3-6 s. Work/review/plan_test: typing.
  Input: attentive idle. Held: stop strolling and pause ambient scheduling.
  Reduced Motion: no stroll; short fades instead of future painted clips.
  Inactive/hidden stops animation; dispose frees GL objects/bitmaps/listeners.
- Optional keyboard signal is session-only, default off, coarse boolean plus
  ephemeral lifetime metadata. No raw keys/text, persistent key data, or network.
- Motion tuning: clipFps 20, turnFps 22, typeFps 16; dissolve .16 s,
  typeDissolve .1 s, settle .1 s, fade .3 s, stopRate 8, startRate 6.
  Sit/stand about .72 s; U-turn .65 s plus .13 s stop; idle/type about .47 s.
- `pet.x` is a rig anchor, NOT a stable visible body position across transitions.
  A ~5.48 px stand-anchor change was a false-positive movement report.
  `clipAnchor()` accounts for this. Compare rendered pixels and settled hit
  geometry, not raw x alone.

## 6. Verification evidence and limits

Completed painted integration:

- `swift build`: passed.
- New JS syntax checks: passed.
- `node --test Tests/Pet3DRendererTests/*.test.mjs`: 55 passed, 0 failed.
- `PET3D_WEBKIT_SMOKE=1 swift test --filter Pet3D`: 47 passed, 0 failed.
- Real WKWebView snapshots: cat 420 x 220, three canvases, 9,268 opaque pixels,
  transparent corners; dog fallback 240 x 200, one canvas, 6,699 opaque pixels.
- Native panel size/screen-edge clamping/species replacement/stale-hit checks
  passed. Published hit messages were compared to native-received circles and
  rendered opacity for translated, mirrored, alternate walk and idle poses.
- Code reviewer and test-reviewer approved the final integration batch.

Earlier seven-species regression, BEFORE the final painted integration:

- `swift test --package-path macos/CopilotAgentsMonitoring --build-system native`:
  reported 942 passed, 0 failed, 3 skipped.
- Renderer suite then had 49 passing tests; pinned Three.js 0.187.0 check passed.
- A later default-backend full Swift run hit 14 pre-existing missing
  `.build/out/Products/Debug/CAMCore.build` harness failures.
  Do not describe the final whole suite as freshly green.
  Use the native backend if a full run is justified.

Installation on 2026-12-09:

```sh
bash macos/CopilotAgentsMonitoring/scripts/install-app.sh \
  --dest "$HOME/Applications/AgenticWatcher-Test"
```

- Installed app:
  `/Users/a-wf/Applications/AgenticWatcher-Test/Agentic Watcher.app`.
- Built from the dirty feature branch, NOT an official release.
- Release build, vendor verification, all seven new resource files and
  `codesign --verify --deep --strict` passed.
- No `--release-version` was supplied; the script defaults to bundle version
  0.1.0/1. This is NOT a v0.7.5 versioned artifact.
- Build emitted existing Swift concurrency warnings for NSLock lock/unlock in
  `Pets/LocalModels/QwenExpressionEngine.swift:103,105`.
- No `--llama-runtime` was passed, so this test build does not newly embed the
  optional llama runtime. Do not assume local-model functionality is available.
- The test executable remained running for over a minute at the last check.
  The existing `/Applications/Agentic Watcher.app` was also running.
  Recheck exact paths/PIDs; old PIDs are not durable identifiers.
- Separate app path does NOT prove isolated preferences/data: both copies use
  bundle ID `com.a-wf.CopilotAgentsMonitoring`. Avoid concurrent settings changes.
- Computer Use could not bind by bundle ID because multiple installations
  matched. Binding the test app's absolute path then timed out with "application
  exposes no content window". This is an automation limitation, not proof of
  a crash. Actual on-desktop idle/walk/type, click-through, dragging and focus
  acceptance remains incomplete. Do not claim those were manually tested.
- The official installed app was not replaced. No merge/commit/push occurred.

Do not rerun every test just to recreate evidence. Run targeted validation after
relevant edits or when a concrete unresolved concern requires it.

## 7. Remaining work and deferred findings

Next useful step, when the user requests continuation: finish real desktop
acceptance of the installed TEST app. Establish which instance/window is being
inspected before changing settings. Native UI actions must use the approved
Computer Use workflow, not AppleScript or shell-based UI workarounds.

Then extend the approved 2.5D pipeline to the other species if requested.
Their existing artwork is in `pet2-5/`; finished cat assets/engine are already
bundled. Do not revert to rejected rigid paper flips or unguided inconsistent
walk sheets. Adding a species requires assets plus JS registry, Swift
`rendersPainted`, resource manifest entries/caps and dependent tests.

Non-blocking findings explicitly deferred, not promises of future fixes:

- Bone/eye-only cues may return true but be invisible during sprite clips.
- Enabling Reduce Motion does not instantly cancel an already-running
  hop/hearts/tilt; a painted clip can finish within about .7 s.
- Import script validates/writes sequentially, so a later validation failure
  can leave partial output. Front/type rig validation could be stricter.
- Default import parity test is circular without an external prototype source.
- Swift/JS painted-species registry synchronization lacks an automatic check.
- Some asynchronous hit-order/panel/reflection test mechanisms may be flaky.
- Earlier procedural dragon claws can look stubby; optional visual polish.

Old SQL todos (v2-cut/engine/page/review/flipbook and blocked 3D prototypes) are
SUPERSEDED historical bookkeeping, not unfinished current integration work.
All `p25w-*` integration todos were done. Do not blindly resume the old v2 tasks.

## 8. Review budgets: preserve continuity

Painted integration cycle: `watcher-pet25d-c1`.

- Tester: initial + three retests used (all four invocations exhausted).
  No silent fifth round or new cycle to reset a budget. A required extra round
  on the same item needs explicit targeted authorization.
- Reviewer: broad r0 and focused r1/r2 approved; one focused round remains.
- Test-reviewer: r0/r1 required stronger evidence; r2 approved; one remains.
- Prototype cycle `pets25v3-cat-c1`: broad plus focused r1/r2, latest approved.
- Prior v2 walk experiment was superseded with unresolved review findings;
  that is not the shipped cat pipeline and should not be revived as approved.

Historical agent IDs (reference only; do not depend on old agents surviving):
implementer `38c0563f-b5e8-46a1-b0f3-cd19dfbff65d`;
tester `73532219-0476-4d3a-8082-11996c197193`;
reviewer `d28e6207-8a2c-4da4-bc2f-00e71dd93773`;
focused test-reviewer `3aaabc74-f612-4e82-a5c8-c5b2f1503306`.

Review records were recorded through the installed copilot-task-report helper,
task `UNASSIGNED`, session `43b802bd-dfc3-4442-be04-fb3c2b909eba`.
Do not fabricate historical delivery timestamps or treat archival summaries as
fresh test runs.

## 9. Offline recovery: independent of the old session

Preserved archive, OUTSIDE the retiring session and outside the repository:

`/Users/a-wf/Desktop/agentic-watcher-handoff-2026-12-09/prototypes-and-history.tar.gz`

- Approximately 208 MiB; 2,101 archive entries.
- SHA-256:
  `3ccad88828f057eb187afe58077b5eadd8f69732aebe4c29bdd2460444a0e817`.
- Contains all 44 checkpoint summaries, integration plan, `pets25`, `pets25v2`,
  `pets25v3`, `pets3d`, `cat-prototype`, `cat2d`, `pet3d-spike`.
- Includes the current prototype HTML, engines, processing scripts, generated
  frames/rigs and Blender inputs in those directories.
- It is NOT a complete backup of the old session: chat database, all raw tool
  output/review JSONs, Python virtualenv, model caches, and unrelated scratch
  artifacts are not included. Running product code is in the repository.
- A copy of this handoff is saved alongside the archive for easy discovery.
- No session or source files were deleted by the handoff task.

Extract only when needed into a NEW empty directory. Keep the archived `files/`
layout because prototype scripts use sibling-relative dependencies. Some scripts
also contain old absolute session paths; inspect/repoint before executing.

Useful recovered entry points:

- `files/pets25v3/index.html`: final standalone cat animation demo.
- `files/pets25v3/engine3.js`, `out/{rigs,walk,trans,totype}.js`: approved source.
- `files/pets25v3/render_poses.py`, `render_turn.py`, `process_walk.py`,
  `process_trans.py`, `process_totype.py`, `pack_rigs.py`: generation pipeline.
- `files/pets25v2/cut2.py`, `rigs2.py`: mesh cutter/config dependencies.
- `files/pets3d/work/cat_rigged.blend`: Hunyuan/Blender walk guide.
- `files/plan-pet25d-watcher.md`: detailed integration design; final code wins
  where implementation differs (notably premultiplied image decode).
- Checkpoints 030 and 044: recent completed native/painted milestones.
  Checkpoint 044 predates the test installation; section 6 above supersedes it.

Tooling notes: original Python environment used PIL/numpy/scipy/rembg; its venv
is intentionally not archived. The system Python had architecture-mismatched
packages; recreate an isolated environment if regeneration is needed. Blender
was `/Applications/Blender.app/Contents/MacOS/Blender`; background Python errors
could still yield exit 0, so inspect its output. Final assets can be used without
recreating that generation environment.

From the package directory, the importer is:

```sh
node scripts/import-pet25d-assets.mjs /path/to/recovered/files/pets25v3/out cat
```

This REWRITES bundled assets; it is documentation, not a command to run now.
For routine continuation, read the current bundled code and this handoff only.
