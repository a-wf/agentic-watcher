import AppKit
import CAMCore
import Combine
import Foundation

/// One shown accent (refinement only; the factual status row is unchanged).
struct PetExpressionOverlay: Equatable, Identifiable {
    let id: UInt64
    let expression: PetExpression
    let expiresAt: Date

    /// Small system symbol, if the expression has one.
    var symbolName: String? {
        switch expression {
        case .none, .nod: return nil
        case .focus: return "scope"
        case .spark: return "bolt.fill"
        case .sparkle: return "sparkles"
        }
    }

    /// Whether the expression includes a brief bob (never with Reduce Motion).
    var bobs: Bool { expression == .nod || expression == .sparkle }
}

/// Everything the controller reads (injectable; `app` uses the live objects).
struct PetExpressionInputs {
    /// Each new collector snapshot as anonymous pet frames.
    var snapshots: AnyPublisher<PetExpressionSnapshot, Never>
    /// The user enabled sub-agent completion reactions.
    var completionReactions: @MainActor () -> Bool
    /// The pet is on screen: the header pet in the open popover, or the
    /// desktop pet's panel exists and is not occluded (independently).
    var surfaceVisible: @MainActor () -> Bool
    /// The desktop pet is being dragged.
    var dragging: @MainActor () -> Bool
    /// The factual status may be refined (not starting, stale or paused).
    var statusAllowsAccent: @MainActor (Date) -> Bool
    /// Any of the above may have changed.
    var changes: AnyPublisher<Void, Never>

    @MainActor
    static func app(model: AppModel, pets: PetController, floatingPet: FloatingPetCoordinator) -> PetExpressionInputs {
        PetExpressionInputs(
            snapshots: model.$snapshot
                .compactMap { snapshot in
                    snapshot.map {
                        PetExpressionSnapshot(
                            frame: $0.petActivity, generatedAt: $0.generatedAt,
                            backfillInProgress: $0.backfillInProgress
                        )
                    }
                }
                .eraseToAnyPublisher(),
            completionReactions: { [weak model] in model?.petCompletionReactions ?? false },
            surfaceVisible: { [weak pets, weak floatingPet] in
                let header = pets.map { $0.popoverVisible && $0.displaySheet != nil } ?? false
                let desktop = floatingPet.map { $0.isShowing && !$0.content.isOccluded } ?? false
                return header || desktop
            },
            dragging: { [weak floatingPet] in floatingPet?.isDragging ?? false },
            statusAllowsAccent: { [weak model] now in
                guard let model else { return false }
                let state = PetHeaderButton.presentation(model: model, now: now).state
                return state != .waiting && state != .failed
            },
            // Delivered on the next main turn (see `start()`), so every
            // recheck reads the state after the change. `$isShowing` fires on
            // each real panel add/remove (also display removal, which no pet
            // change reports) and `$isOccluded` on occlusion changes; a
            // recheck triggered earlier by a cause is followed by these.
            changes: Publishers.MergeMany(
                pets.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                floatingPet.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                floatingPet.$isShowing.map { _ in () }.eraseToAnyPublisher(),
                floatingPet.content.$isOccluded.map { _ in () }.eraseToAnyPublisher(),
                floatingPet.content.$isDragging.map { _ in () }.eraseToAnyPublisher(),
                model.objectWillChange.map { _ in () }.eraseToAnyPublisher()
            )
            .eraseToAnyPublisher()
        )
    }
}

/// Asks the selected local engine for one expression; nil on any failure.
/// Must return only after its work has actually stopped (also when the
/// calling task is cancelled). Legacy form (accent only).
typealias PetExpressionRequester = @Sendable (PetExpressionEvent, String) async -> PetExpression?
/// Asks the selected local engine for one validated choice (accent and an
/// optional animation from the query's closed lists); nil on any failure.
/// Same contract as `PetExpressionRequester`.
typealias PetExpressionChoiceRequester = @Sendable (PetExpressionQuery, String) async -> PetExpressionChoice?

/// A validated, fresh local-model animation handed to the renderer that
/// arbitrates it (the desktop pet; `FloatingPetCoordinator`).
struct PetModelAnimationRequest: Equatable {
    let animation: PetModelAnimation
    /// When the triggering event was accepted (freshness is counted from it).
    let detectedAt: Date
    /// Longest time after `detectedAt` the animation may still start.
    let freshness: TimeInterval
    /// Anonymous live tokens of the batch (activity log links only).
    let liveTokens: [UInt64]
}

/// The renderer side of model animations. It decides (and logs) whether
/// and when a request plays; it never changes status, placement or events.
@MainActor
protocol PetModelAnimationSink: AnyObject {
    /// Returns whether the animation was accepted (started or held).
    @discardableResult
    func playModelAnimation(_ request: PetModelAnimationRequest) -> Bool
    /// Drops a held or playing model animation (engine switched, surface
    /// lost, a newer accepted event replaced its context, ...). No-op when
    /// there is none.
    func cancelModelAnimation(reason: PetActivityLogReason)
}
/// Cancellable delay (returns early when the task is cancelled).
typealias PetExpressionSleeper = @Sendable (TimeInterval) async -> Void

/// Optional local-model accents for the pet (off by default; see
/// `PetExpression.swift`, `PetLocalModelCenter.swift` and
/// `OllamaExpressionClient.swift`).
///
/// - Engine choice (`PetExpressionProvider`): Off, Apple Intelligence
///   (on-device only) or the integrated Qwen model. Existing users whose
///   legacy boolean was on stay on the labelled legacy Ollama behaviour
///   until their first explicit choice; nothing is migrated silently and no
///   choice falls back to another engine. An engine that is not usable now
///   (unavailable, not installed/activated, low power, ...) starts nothing.
///
/// - Only a new reaction-worthy transition (never a timer, never an
///   unchanged snapshot) may start a request, and only while enabled, the
///   pet is on screen (header pet in the open popover, or an unoccluded
///   desktop panel), not dragged, and its status is not starting, stale or
///   paused. The factual status and completion acknowledgment are already
///   shown without the model; `none` or any failure just adds nothing.
/// - At most one request in flight: a new one starts only after the
///   previous task has actually returned, and no sooner than `cooldown`
///   after the previous start. Meanwhile only the latest event is kept and
///   dropped once older than `applyFreshness`. No retries, no visible errors.
/// - A result is applied only if its generation is current and, at that
///   moment, it is still fresh and presentable. Switching or disabling the
///   engine, the engine becoming unusable (e.g. model removal), losing the
///   surface, a drag, a starting/stale/paused status or shutdown cancels the
///   request, drops pending work and clears the accent.
/// - Memory only: the ephemeral timeline (`PetExpressionTimeline`) is
///   cleared on every switch; only the engine choice is stored.
/// - Animation (optional `animationSink`, the desktop pet): a validated
///   answer may also name one animation from the closed list allowed for
///   the event's category and anonymous agent type (`PetExpressionQuery`).
///   Only when the answer is current, its context has not been superseded
///   by newer accepted events (otherwise neither its accent nor its
///   animation shows), and it is fresh (`applyFreshness`) and presentable
///   is it handed to the sink, which plays it after any
///   reaction that is showing or drops it (never replacing a higher-priority
///   action, interaction or reaction). Invalidation also drops it there.
///   Without an engine nothing of this runs: the deterministic reactions
///   (`PetVisualRhythm`) remain the fallback.
/// - Activity log (optional `activityLog`): only actual decisions on events
///   this controller accepted (no accent attempted and why, a request
///   started, its validated answer — `none` and "no valid answer" told apart,
///   never the model's text or the prompt — an accent set on the shared
///   accent state, a cancellation, logged once, after which the late answer
///   is never shown, and an accent cleared early). Entries link only to the
///   observations of the batch that started them.
@MainActor
final class PetExpressionController: ObservableObject {
    static let cooldown: TimeInterval = 10
    static let applyFreshness: TimeInterval = 6
    static let accentLifetime: TimeInterval = 2.5

    @Published private(set) var provider: PetExpressionProvider
    @Published private(set) var overlay: PetExpressionOverlay? {
        didSet { floatingContent?.expression = overlay }
    }

    private let inputs: PetExpressionInputs
    /// On-device engines (nil in tests that inject `requester`).
    let localModels: PetLocalModelCenter?
    /// Test seam: used for any enabled provider instead of the engines.
    private let requesterOverride: PetExpressionRequester?
    /// Test seam: like `requesterOverride`, with animations.
    private let choiceRequesterOverride: PetExpressionChoiceRequester?
    private weak var animationSink: PetModelAnimationSink?
    private let sleeper: PetExpressionSleeper
    private let defaults: UserDefaults
    private let now: @MainActor () -> Date
    private weak var floatingContent: FloatingPetContent?
    private let activityLog: PetActivityLogStore?

    private var detector = PetTransitionDetector()
    private(set) var timeline = PetExpressionTimeline()
    private var subscriptions: [AnyCancellable] = []
    private struct Candidate {
        let query: PetExpressionQuery
        var event: PetExpressionEvent { query.event }
        let prompt: String
        let detectedAt: Date
        /// Anonymous live tokens of its batch (activity log links only).
        var liveTokens: [UInt64] = []
        /// `context` when it was accepted (see `context`).
        var context: UInt64 = 0
    }
    /// Advances with every snapshot that brings new accepted live events. An
    /// answer whose candidate is older describes a superseded context:
    /// neither its accent nor its animation is shown, even if still within
    /// `applyFreshness`; the newer event gets its own request.
    private var context: UInt64 = 0
    private var pending: Candidate?
    /// Live tokens of the in-flight request until its outcome or its
    /// cancellation is logged (so a cancellation is logged once).
    private var loggedRequestTokens: [UInt64]?
    /// Set until the request task has really returned (also after cancel).
    private var inFlight: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var clearTask: Task<Void, Never>?
    private var lastStartAt: Date?
    private var generation: UInt64 = 0
    private var overlayCounter: UInt64 = 0
    private(set) var isShutDown = false
    /// Requests started (diagnostics for tests; never shown or stored).
    private(set) var requestsStarted = 0

    init(
        inputs: PetExpressionInputs,
        floatingContent: FloatingPetContent? = nil,
        localModels: PetLocalModelCenter? = nil,
        requester: PetExpressionRequester? = nil,
        choiceRequester: PetExpressionChoiceRequester? = nil,
        animationSink: PetModelAnimationSink? = nil,
        sleeper: @escaping PetExpressionSleeper = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
        },
        defaults: UserDefaults = .standard,
        now: @escaping @MainActor () -> Date = { Date() },
        activityLog: PetActivityLogStore? = nil
    ) {
        self.inputs = inputs
        self.floatingContent = floatingContent
        self.activityLog = activityLog
        self.localModels = localModels
        requesterOverride = requester
        choiceRequesterOverride = choiceRequester
        self.animationSink = animationSink
        self.sleeper = sleeper
        self.defaults = defaults
        self.now = now
        provider = PresentationPreferences.loadPetExpressionProvider(defaults: defaults)
        localModels?.activate(provider: provider)
        if isEnabled { start() }
    }

    /// Any engine (including legacy Ollama) is chosen.
    var isEnabled: Bool { provider != .off }

    var hasRequestInFlight: Bool { inFlight != nil }

    /// Persists an explicit choice (never the legacy option, which can only
    /// be left). Every switch cancels the running request (a new one still
    /// waits until it has returned), drops pending work and the accent, and
    /// starts from a fresh baseline: nothing observed before (or while off
    /// or under another engine) can become a new event.
    func setProvider(_ value: PetExpressionProvider) {
        guard !isShutDown, value.isSelectable, value != provider else { return }
        PresentationPreferences.savePetExpressionProvider(value, defaults: defaults)
        if isEnabled { stop(reason: .settingChanged) }
        provider = value
        localModels?.activate(provider: value)
        if isEnabled { start() }
    }

    /// Idempotent; keeps the stored choice. Stops the on-device engines.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        stop(reason: .settingChanged)
        localModels?.shutdown()
    }

    // MARK: - Internals

    private func start() {
        detector = PetTransitionDetector()
        timeline.removeAll()
        var changes = inputs.changes
        if let localModels {
            changes = Publishers.Merge(changes, localModels.objectWillChange.map { _ in () })
                .eraseToAnyPublisher()
        }
        subscriptions = [
            inputs.snapshots
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.receive($0) },
            changes
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.recheck() }
        ]
    }

    /// The requester for the current choice, or nil when it may not run
    /// now. Never substitutes another engine. Every engine gets the same
    /// shared prompt and validation (`PetExpressionPrompt`/`Response`).
    private func currentRequester() -> PetExpressionChoiceRequester? {
        guard isEnabled, !isShutDown else { return nil }
        if let choiceRequesterOverride { return choiceRequesterOverride }
        if let requesterOverride {
            // Accent-only seam: never an animation.
            return { query, prompt in
                (await requesterOverride(query.event, prompt)).map { PetExpressionChoice(expression: $0) }
            }
        }
        switch provider {
        case .off: return nil
        case .legacyOllama:
            return { query, prompt in await OllamaExpressionClient().choice(for: query, prompt: prompt) }
        case .appleIntelligence, .integratedQwen:
            return localModels?.choiceRequester(for: provider)
        }
    }

    private func stop(reason: PetActivityLogReason) {
        subscriptions.forEach { $0.cancel() }
        subscriptions = []
        invalidate(reason: reason)
        timeline.removeAll()
        detector = PetTransitionDetector()
    }

    private func canPresent(at date: Date) -> Bool {
        isEnabled && !isShutDown && inputs.surfaceVisible() && !inputs.dragging() && inputs.statusAllowsAccent(date)
    }

    private func receive(_ snapshot: PetExpressionSnapshot) {
        guard isEnabled, !isShutDown else { return }
        let batch = detector.observeBatch(snapshot, completionReactions: inputs.completionReactions())
        let events = batch.accepted.map(\.kind)
        guard let chosen = PetTransitionDetector.mostSignificantEvent(batch.accepted) else { return }
        // Any new accepted events supersede earlier contexts (also when no
        // request can be made for them now, and even if the renderer shows
        // no reaction for them, e.g. during its cooldown): a model pose
        // already handed over — held behind a reaction or playing — answers
        // the old context and is dropped there too (logged as replaced).
        context &+= 1
        animationSink?.cancelModelAnimation(reason: .replaced)
        let query = PetExpressionQuery(event: chosen.kind, agentRole: chosen.agentRole)
        let tokens = batch.accepted.map(\.token)
        let at = now()
        // Collector order is kept; the timeline holds categories only.
        events.forEach { timeline.record($0, at: at) }
        guard canPresent(at: at) else {
            audit(.accentSkipped(.notPresentable), at: at, tokens: tokens)
            return
        }
        guard currentRequester() != nil else {
            audit(.accentSkipped(.modelUnavailable), at: at, tokens: tokens)
            return
        }
        guard let prompt = PetExpressionPrompt.make(
                  query: query, status: detector.status,
                  sequence: timeline.sequence(now: at), recent: timeline.buckets(now: at)
              ) else {
            audit(.accentSkipped(.unknown), at: at, tokens: tokens)
            return
        }
        if let replaced = pending { audit(.accentSkipped(.replaced), at: at, tokens: replaced.liveTokens) }
        pending = Candidate(query: query, prompt: prompt, detectedAt: at, liveTokens: tokens, context: context)
        drain()
    }

    /// One activity-log entry on the shared accent state.
    private func audit(_ event: PetActivityLogEvent, at date: Date, tokens: [UInt64] = []) {
        activityLog?.record(event, surface: .shared, at: date, liveTokens: tokens)
    }

    /// Starts the pending event when allowed, or waits for the cooldown.
    private func drain() {
        guard let candidate = pending, inFlight == nil, !isShutDown else { return }
        let at = now()
        guard at.timeIntervalSince(candidate.detectedAt) <= Self.applyFreshness, canPresent(at: at) else {
            let fresh = at.timeIntervalSince(candidate.detectedAt) <= Self.applyFreshness
            audit(.accentSkipped(fresh ? .notPresentable : .expired), at: at, tokens: candidate.liveTokens)
            pending = nil
            return
        }
        if let lastStartAt, at.timeIntervalSince(lastStartAt) < Self.cooldown {
            guard drainTask == nil else { return }
            let wait = Self.cooldown - at.timeIntervalSince(lastStartAt)
            let sleeper = self.sleeper
            drainTask = Task { [weak self] in
                await sleeper(wait)
                guard !Task.isCancelled else { return }
                self?.drainTask = nil
                self?.drain()
            }
            return
        }
        guard let requester = currentRequester() else {
            audit(.accentSkipped(.modelUnavailable), at: at, tokens: candidate.liveTokens)
            pending = nil
            return
        }
        pending = nil
        lastStartAt = at
        requestsStarted += 1
        audit(.accentRequested(candidate.event), at: at, tokens: candidate.liveTokens)
        loggedRequestTokens = candidate.liveTokens
        let current = generation
        inFlight = Task { [weak self] in
            let result = await requester(candidate.query, candidate.prompt)
            self?.finish(result, candidate: candidate, generation: current)
        }
    }

    private func finish(_ result: PetExpressionChoice?, candidate: Candidate, generation finished: UInt64) {
        inFlight = nil
        defer { drain() }
        let at = now()
        // A cancelled request was logged once by `invalidate`; its late
        // answer is never shown or logged.
        guard finished == generation else { return }
        loggedRequestTokens = nil
        let tokens = candidate.liveTokens
        // Re-validated against this request's closed lists (defence in depth).
        let validated = result.flatMap { answer -> PetExpressionChoice? in
            candidate.query.allowedExpressions.contains(answer.expression)
                && candidate.query.allowedAnimations.contains(answer.animation) ? answer : nil
        }
        let answer: PetActivityLogModelAnswer
        switch validated {
        case nil: answer = .noValidAnswer
        case .some(let value) where value.animation != .none:
            answer = .animation(value.animation, expression: value.expression)
        case .some(let value) where value.expression == .none: answer = .noAccent
        case .some(let value): answer = .accent(value.expression)
        }
        audit(.accentAnswered(answer), at: at, tokens: tokens)
        guard let choice = validated, !choice.isEmpty else { return }
        guard candidate.context == context else {
            // Newer accepted events replaced this answer's context: neither
            // its accent nor its pose may show (either would answer the wrong
            // event). The newer event keeps its own pending request; nothing
            // is replayed and no cooldown or priority changes.
            if choice.expression != .none { audit(.accentSkipped(.replaced), at: at, tokens: tokens) }
            if choice.animation != .none {
                audit(.modelAnimationSkipped(choice.animation, .replaced), at: at, tokens: tokens)
            }
            return
        }
        guard at.timeIntervalSince(candidate.detectedAt) <= Self.applyFreshness else {
            audit(.accentSkipped(.expired), at: at, tokens: tokens)
            return
        }
        guard canPresent(at: at) else {
            audit(.accentSkipped(.notPresentable), at: at, tokens: tokens)
            return
        }
        if choice.expression != .none {
            show(choice.expression, at: at)
            audit(.accentShown(choice.expression), at: at, tokens: tokens)
        }
        if choice.animation != .none {
            // The renderer arbitrates and logs it (desktop surface).
            animationSink?.playModelAnimation(PetModelAnimationRequest(
                animation: choice.animation, detectedAt: candidate.detectedAt,
                freshness: Self.applyFreshness, liveTokens: tokens
            ))
        }
    }

    private func show(_ expression: PetExpression, at: Date) {
        overlayCounter &+= 1
        let id = overlayCounter
        overlay = PetExpressionOverlay(id: id, expression: expression, expiresAt: at.addingTimeInterval(Self.accentLifetime))
        clearTask?.cancel()
        let sleeper = self.sleeper
        clearTask = Task { [weak self] in
            await sleeper(Self.accentLifetime)
            guard !Task.isCancelled, let self, self.overlay?.id == id else { return }
            self.overlay = nil
        }
    }

    /// Something changed: drop everything that is no longer presentable.
    private func recheck() {
        guard isEnabled, !isShutDown else { return }
        if !canPresent(at: now()) {
            invalidate(reason: .notPresentable)
        } else if currentRequester() == nil {
            invalidate(reason: .modelUnavailable)
        }
    }

    /// Cancels the request (its task still runs to completion before a new
    /// one may start), drops pending work and clears the accent. `reason`
    /// only describes it in the activity log.
    private func invalidate(reason: PetActivityLogReason) {
        if activityLog != nil {
            let at = now()
            if inFlight != nil, let tokens = loggedRequestTokens {
                audit(.accentCancelled(reason), at: at, tokens: tokens)
            }
            if let dropped = pending { audit(.accentSkipped(reason), at: at, tokens: dropped.liveTokens) }
            if overlay != nil { audit(.accentRemoved(reason), at: at) }
        }
        loggedRequestTokens = nil
        generation &+= 1
        inFlight?.cancel()
        pending = nil
        drainTask?.cancel()
        drainTask = nil
        clearTask?.cancel()
        clearTask = nil
        if overlay != nil { overlay = nil }
        animationSink?.cancelModelAnimation(reason: reason)
    }
}
