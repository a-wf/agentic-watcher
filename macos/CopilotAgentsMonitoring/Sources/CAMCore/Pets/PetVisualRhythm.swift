import Foundation

/// Bounds of the user's shortest Copilot reaction setting, in seconds: a
/// real minimum for finite reactions, which then finish the sprite cycle
/// they are in (`PetVisualRhythm.finiteDuration`).
public enum PetReactionDuration {
    public static let range: ClosedRange<TimeInterval> = 3...30
    public static let standard: TimeInterval = 5
    public static let step: TimeInterval = 1

    public static func clamped(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return standard }
        return min(max(seconds, range.lowerBound), range.upperBound)
    }
}

/// Presentation only: never changes factual activity, health or roaming eligibility.
/// Each surface consumes live tokens even when it cannot animate; nothing is
/// replayed from history.
///
/// Three layers, highest first (health rows outrank all of them):
/// - **Finite Copilot reactions** (`acknowledgment`, `queue`): every fresh,
///   eligible live event with a finite row joins one FIFO queue in collector
///   (token) order — no collapsing to one event per snapshot, no cooldown.
///   Only a verified sub-agent completion has a finite row (Jumping, with the
///   completion preference on). At most `maxPendingReactions` (50) wait
///   besides the one playing; a newer one beyond that is skipped (logged
///   "queue full"), and one that waited more than `maxQueueResidence` (60 s)
///   is skipped as expired (logged). With reactions of 3–30 s each, a full
///   queue cannot all play within 60 s; the rest expire, logged. Each plays at least the user's shortest reaction
///   (3–30 s, default 5 s) and then completes its current sprite cycle
///   (`finiteDuration`: Jumping 0.84 s, 5 s → 5.04 s). The next one starts
///   only after it ended: natural arbitration never cuts a reaction midway.
///   Only safety/health suppression (hidden, Reduce Motion, a press/drag,
///   busy, a new sheet, a startup/stale/paused row) cuts one at once and
///   drops the queue. Ordinary arbitration never truncates a cycle: turning
///   completion reactions off drops queued jumps but lets the one playing
///   finish; a user interaction on the desktop pet waits for the reaction's
///   end (the caller defers it) and, while it plays (`holdsReactions`),
///   queued reactions wait; a decorative cue (ambient here, a local-model
///   pose via `decorativeBoundary`) is let finish its current sprite cycle
///   before a reaction starts.
/// - **Continuous activity** is not a queue entry: work, review and
///   plan/test starts (and an open question) are the factual presentation's
///   own looping row (`PetActivityPresentation`), shown for as long as they
///   are valid and recomputed at every check, so after a finite reaction the
///   currently valid activity (not an obsolete one) shows again. Their live
///   events are logged as reconciled into the ongoing pose
///   (`continuousActivity`). A session opening has no cue (`waveReserved`).
/// - **Decorative life** (`ambient`): an optional resting Idle cue or a
///   spontaneous gesture, only while the factual row rests on Idle (never
///   during ongoing activity), with one life sampled in
///   `ambientDurationRange` (3–10 s). The Discreet/Moderate/Frequent setting
///   governs only this layer (its interval), never Copilot reactions. It
///   starts from the interval wait or only from the caller's own
///   opportunities (`startAmbientLife`), never both; a caller may defer an
///   Idle life with `idleAllowed: false` while another surface's Idle life
///   runs or is paused (`activeIdleLifeEnd`). Decorative starts of the
///   surface — resting life and gestures here, and decorations the caller
///   shows itself (local-model poses/accents via `noteDecorativeStart` at
///   their actual display start) — share one clock (`lastDecorativeStart`)
///   and are at least `minimumDecorativeSpacing` apart (the selected
///   15/8/6 s), on top of the interval. Ordinary reasons to stop decoration (ongoing
///   activity, a walk or run step, a local-model pose) let it finish its
///   current sprite cycle (`endAmbientAtCycleBoundary`); only safety
///   suppression clears it at once.
///
/// Yield, pause and resume: a queued reaction never cuts a running ambient
/// cycle and never waits longer than that cycle — it starts when the
/// ambient's sprite cycle current at its arrival ends (a higher-priority
/// factual cue; `ambientProtectedTime` no longer delays it). Having waited
/// for that boundary, the decorative life yields there (ends; it does not
/// resume). A reaction arriving exactly on a cycle boundary starts at once
/// and pauses ambient at that elapsed time `e`; ambient then resumes at
/// frame/elapsed `e` with its remaining `life - e` (`resumingCue`), unless
/// another queued reaction starts first.
///
/// Activity log (opt-in, `reportsTransitions`): every actual decision (an
/// event not used and why, queued, started, skipped, cut, an ambient start,
/// pause or clearing) is appended to `reports` at the moment it is taken,
/// for the caller to move into the `PetActivityLog` (`takeReports`).
/// Reporting never changes a decision, adds a check or samples randomness;
/// natural ends and unchanged checks report nothing.
public struct PetVisualRhythm: Sendable {
    /// Reactions that may wait besides the one playing.
    public static let maxPendingReactions = 50
    /// Longest time a reaction may wait in the queue.
    public static let maxQueueResidence: TimeInterval = 60
    /// Ambient life, sampled once per ambient cue.
    public static let ambientDurationRange: ClosedRange<TimeInterval> = 3...10
    /// Retained for compatibility; a queued reaction now waits only for the
    /// ambient's current sprite cycle (see the type comment).
    public static let ambientProtectedTime: TimeInterval = 3
    /// Shortest accepted ambient gap; shorter finite inputs are raised to it.
    public static let ambientMinimumInterval: TimeInterval = 20
    /// Longer than the slowest existing refresh (desktop 5 s activity tick
    /// plus its slack). A longer silence between ambient checks (sleep, a
    /// stalled main thread, a surface that was not refreshed) is treated as
    /// a discontinuity: the wait restarts and nothing is caught up.
    public static let ambientMaximumCheckGap: TimeInterval = 10
    /// The longest finite reaction any row can have (30 s plus its cycle).
    public static let maximumFiniteDuration: TimeInterval = PetAnimationState.allCases
        .map { PetVisualRhythm.finiteDuration(for: $0, minimum: PetReactionDuration.range.upperBound) }.max() ?? 31

    private var detector = PetTransitionDetector()
    /// The finite Copilot reaction playing (or just ended, until retired).
    public private(set) var acknowledgment: PetVisualAcknowledgment?
    /// Finite reactions waiting, oldest first (at most `maxPendingReactions`).
    public private(set) var queue: [PetVisualPendingCue] = []
    /// The next reaction to play, if any.
    public var pending: PetVisualPendingCue? { queue.first }
    /// The ambient cue; while `acknowledgment` is set it is the paused cue,
    /// shifted to resume exactly at the reaction end.
    public private(set) var ambient: PetVisualAcknowledgment?
    /// Start of the current ambient wait (eligibility start, last ambient or
    /// last reaction); nil while ineligible.
    private var ambientAnchor: Date?
    private var ambientCheckedAt: Date?
    private var ambientInterval: TimeInterval?
    /// Live tokens behind the reaction playing (activity log links only).
    private var acknowledgmentTokens: [UInt64] = []
    /// Category of the reaction playing (queue inspection only).
    private var acknowledgmentEvent: PetExpressionEvent?
    /// Start of the latest decorative life (ambient Idle life or gesture).
    private var lastDecorativeStartAt: Date?

    /// Whether actual decisions are appended to `reports` (off by default).
    public let reportsTransitions: Bool
    /// Decisions since the last `takeReports` (at most `maxReports`, newest kept).
    public private(set) var reports: [PetVisualRhythmReport] = []
    /// Enough for one full burst (a frame's 80 events plus the queue's own
    /// decisions) between two takes, so no decision is lost.
    public static let maxReports = 256

    public init(reportsTransitions: Bool = false) {
        self.reportsTransitions = reportsTransitions
    }

    /// Returns and clears the pending reports.
    public mutating func takeReports() -> [PetVisualRhythmReport] {
        let taken = reports
        reports = []
        return taken
    }

    private mutating func report(_ event: PetActivityLogEvent, at date: Date, tokens: [UInt64] = []) {
        guard reportsTransitions else { return }
        reports.append(PetVisualRhythmReport(event: event, at: date, liveTokens: tokens))
        if reports.count > Self.maxReports { reports.removeFirst(reports.count - Self.maxReports) }
    }

    /// An ambient life still running, or paused behind a reaction, at `date`.
    private static func isLive(_ cue: PetVisualAcknowledgment?, at date: Date) -> Bool {
        guard let cue else { return false }
        return date.timeIntervalSince(cue.startedAt) < cue.duration
    }

    /// Length of one finite reaction of `row`: at least `minimum` (clamped
    /// to `PetReactionDuration.range`), rounded up to whole sprite cycles so
    /// it always ends on a completed cycle (never a fixed number of jumps).
    public static func finiteDuration(for row: PetAnimationState, minimum: TimeInterval) -> TimeInterval {
        let cycle = max(row.loopMilliseconds, 1)
        let floor = Int((PetReactionDuration.clamped(minimum) * 1_000).rounded())
        let cycles = max(1, (floor + cycle - 1) / cycle)
        return Double(cycles * cycle) / 1_000
    }

    /// The cue to render first: a reaction always wins over ambient.
    public var displayedCue: PetVisualAcknowledgment? { acknowledgment ?? ambient }

    /// End of this surface's animated ambient Idle life at `date` — running,
    /// or paused behind a reaction (then the shifted end, after which it
    /// would resume) — or nil: no ambient, an ended one, or a gesture. The
    /// still resting frame is never an Idle life. Used only to keep Idle
    /// lives of separate surfaces from overlapping (`idleAllowed`).
    public func activeIdleLifeEnd(at date: Date) -> Date? {
        guard let ambient, ambient.row == .idle, Self.isLive(ambient, at: date) else { return nil }
        return ambient.startedAt.addingTimeInterval(ambient.duration)
    }

    /// The paused ambient cue to render after the reaction ends (nil
    /// unless a reaction has paused ambient).
    public var resumingCue: PetVisualAcknowledgment? { acknowledgment == nil ? nil : ambient }

    /// The cue visible at `date`, if any (reaction first, then ambient).
    public func activeCue(at date: Date) -> PetVisualAcknowledgment? {
        if let acknowledgment, acknowledgment.state(at: date) != nil { return acknowledgment }
        if let ambient, ambient.state(at: date) != nil { return ambient }
        return nil
    }

    /// The next time a check is useful: the queue head's protection end or
    /// residence limit, a reaction's end (the next one or a resumed ambient
    /// starts then) or the ambient end. Never in the past; nil when nothing
    /// is shown or waiting.
    public func nextDeadline(after now: Date) -> Date? {
        var deadlines: [Date] = []
        if let head = queue.first {
            // Only a future hold (ambient protection, a decorative cycle
            // end) needs a check; behind a reaction the head waits for its
            // end (below), and a ready head that was not started is held by
            // the caller's own interaction, whose end the caller schedules.
            let playing = acknowledgment.map { $0.state(at: now) != nil } ?? false
            if !playing, head.notBefore > now { deadlines.append(head.notBefore) }
            deadlines.append(max(head.observedAt.addingTimeInterval(Self.maxQueueResidence), now))
        }
        for cue in [acknowledgment, ambient].compactMap({ $0 }) {
            let end = cue.startedAt.addingTimeInterval(cue.duration)
            if end > now { deadlines.append(end) }
        }
        return deadlines.min()
    }

    /// One ambient life sample in `ambientDurationRange`; non-finite or
    /// out-of-range random values are clamped.
    public static func ambientDuration(_ random: (ClosedRange<Double>) -> Double) -> TimeInterval {
        let range = ambientDurationRange
        let value = random(range)
        guard value.isFinite else { return range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// The row a surface shows for a factual row outside cues: finite rows
    /// (Waving for an opening, Jumping for "finished" text) rest on Idle;
    /// continuous activity rows (Running, Review, Waiting as Plan/Test or an
    /// open question) keep looping, and health rows are kept. Ongoing
    /// activity is never turned into a visual rest.
    public static func restState(for factualState: PetAnimationState) -> PetAnimationState {
        switch factualState {
        case .waving, .jumping: return .idle
        default: return factualState
        }
    }

    /// Cuts the reaction playing and drops every queued one (never
    /// replayed). An ambient cue paused behind a cut reaction is dropped too
    /// (no resume). `now` and `reason` only describe the cut for the
    /// activity log (without `now` nothing is reported).
    public mutating func suspend(at now: Date? = nil, reason: PetActivityLogReason = .unknown) {
        cutReaction(at: now, reason: reason)
        if let now, !queue.isEmpty {
            report(.reactionSkipped(reason), at: now, tokens: queue.flatMap(\.liveTokens))
        }
        queue.removeAll()
    }

    /// Cuts only the reaction playing (its paused ambient is dropped); the
    /// queue is kept.
    private mutating func cutReaction(at now: Date?, reason: PetActivityLogReason) {
        if let now, reportsTransitions {
            if let acknowledgment, acknowledgment.state(at: now) != nil {
                report(.reactionStopped(reason), at: now, tokens: acknowledgmentTokens)
            }
            if acknowledgment != nil, Self.isLive(ambient, at: now) {
                report(.restingStopped(reason), at: now)
            }
        }
        if acknowledgment != nil { ambient = nil }
        acknowledgment = nil
    }

    /// Clears any ambient cue (running or paused) and forgets the wait: the
    /// next ambient can come only a full interval after eligibility returns.
    /// `now` and `reason` only describe the clearing for the activity log.
    public mutating func resetAmbient(at now: Date? = nil, reason: PetActivityLogReason = .unknown) {
        if let now, Self.isLive(ambient, at: now) { report(.restingStopped(reason), at: now) }
        ambient = nil
        ambientAnchor = nil
        ambientCheckedAt = nil
        ambientInterval = nil
    }

    /// One check of the reaction layer. Call once with `canAnimate: false`
    /// when a surface appears: the visible snapshot becomes a baseline,
    /// including events that arrived while the surface was absent. Calling
    /// again with an unchanged snapshot only advances time (retires an ended
    /// reaction, drops expired waiting ones, starts the next one).
    ///
    /// - Parameters:
    ///   - statusIsHealth: a startup, stale or paused row shows (it
    ///     outranks every cue: everything is cut and dropped).
    ///   - canAnimate: the surface may show a cue now. False without
    ///     `holdsReactions` is an immediate safety suppression.
    ///   - holdsReactions: `canAnimate` is false only because a user
    ///     interaction on this surface plays (`holdReason`; not a safety
    ///     reason; the desktop pet no longer passes a plain hover, since
    ///     Copilot reactions go first): a reaction playing finishes,
    ///     queued reactions keep waiting and new ones are queued; nothing
    ///     is cut.
    ///   - decorativeBoundary: a decorative cue the caller shows (a
    ///     local-model pose) ends its current sprite cycle then; the queue
    ///     head waits for it (the caller ends the pose there).
    public mutating func observe(
        _ snapshot: PetExpressionSnapshot?, factualState: PetAnimationState, statusIsHealth: Bool,
        completionReactions: Bool, canAnimate: Bool, holdsReactions: Bool = false,
        holdReason: PetActivityLogReason = .interactionPlaying, now: Date,
        minimumReactionDuration: TimeInterval = PetReactionDuration.standard,
        decorativeBoundary: Date? = nil
    ) {
        let batch = snapshot.map {
            detector.observeBatch($0, completionReactions: completionReactions)
        } ?? PetTransitionBatch()
        let tokens = batch.accepted.map(\.token)
        if reportsTransitions {
            for reason in PetActivityLogReason.allCases {
                let ignored = batch.ignored.filter { $0.reason == reason }.map(\.event.token)
                if !ignored.isEmpty { report(.reactionNotUsed(reason), at: now, tokens: ignored) }
            }
        }
        // An ended reaction is retired first: a resumed ambient then belongs
        // to no reaction and only ambient rules can clear it.
        if let acknowledgment, acknowledgment.state(at: now) == nil { self.acknowledgment = nil }
        let holding = holdsReactions && !canAnimate
        guard !statusIsHealth, canAnimate || holding else {
            let reason: PetActivityLogReason = canAnimate ? .statusRow : .cannotAnimate
            suspend(at: now, reason: reason)
            resetAmbient(at: now, reason: reason)
            if !tokens.isEmpty { report(.reactionSkipped(reason), at: now, tokens: tokens) }
            return
        }
        if holding {
            // A user interaction (started only at a natural boundary) or a
            // hover: nothing visible is cut here. A running life finishes
            // its current cycle; one paused behind a reaction is dropped.
            endAmbientAtCycleBoundary(now: now, reason: holdReason)
        }
        if !completionReactions {
            // Settings change: a jump playing finishes its cycles; queued
            // jumps are dropped (never replayed).
            let jumps = queue.filter { $0.row == .jumping }
            if !jumps.isEmpty {
                report(.reactionSkipped(.completionReactionsOff), at: now, tokens: jumps.flatMap(\.liveTokens))
                queue.removeAll { $0.row == .jumping }
            }
        }
        // Capacity freed on this very check comes first, in FIFO order: an
        // expired waiting reaction is dropped (logged) and a due head starts
        // before new events are admitted, so neither is mistaken for a full
        // queue.
        pruneQueue(now: now)
        if !holding {
            promote(now: now, minimumReactionDuration: minimumReactionDuration, decorativeBoundary: decorativeBoundary)
        }
        if let snapshot {
            // The one that can start at once is not counted among the 50
            // waiting (it starts right after, in the final promotion).
            let startsNow = !holding && queue.isEmpty
                && !(acknowledgment.map { $0.state(at: now) != nil } ?? false)
                && ambientYieldPoint(queuedAt: now, now: now) == nil
                && (decorativeBoundary.map { $0 <= now } ?? true)
            enqueue(batch.accepted, snapshot: snapshot, now: now, extraSlot: startsNow)
        }
        pruneQueue(now: now)
        if !holding {
            promote(now: now, minimumReactionDuration: minimumReactionDuration, decorativeBoundary: decorativeBoundary)
        }
    }

    /// Fresh accepted events in collector order: finite ones are queued;
    /// continuous activity is reconciled into the ongoing pose.
    private mutating func enqueue(
        _ events: [PetLiveEvent], snapshot: PetExpressionSnapshot, now: Date, extraSlot: Bool
    ) {
        let capacity = Self.maxPendingReactions + (extraSlot ? 1 : 0)
        // Snapshot age gates only new events (0–30 s at acceptance); an older
        // snapshot never cuts a reaction that is already visible.
        let age = now.timeIntervalSince(snapshot.generatedAt)
        let fresh = age >= 0 && age <= PetTransitionDetector.freshness
        for event in events {
            guard let row = PetVisualPendingCue.row(for: event.kind, role: event.agentRole) else {
                report(.reactionNotUsed(.waveReserved), at: now, tokens: [event.token])
                continue
            }
            guard PetVisualPendingCue.isFinite(row) else {
                report(.reactionNotUsed(.continuousActivity), at: now, tokens: [event.token])
                continue
            }
            guard fresh else {
                report(.reactionSkipped(.stale), at: now, tokens: [event.token])
                continue
            }
            guard queue.count < capacity else {
                report(.reactionSkipped(.queueFull), at: now, tokens: [event.token])
                continue
            }
            queue.append(PetVisualPendingCue(
                event: event.kind, observedAt: now, passAt: snapshot.generatedAt, notBefore: now,
                liveTokens: [event.token], agentRole: event.agentRole
            ))
            report(.reactionQueued(event.kind, position: queue.count), at: now, tokens: [event.token])
        }
    }

    /// Drops waiting reactions older than `maxQueueResidence` (or dated
    /// after a clock that moved backwards), in order.
    private mutating func pruneQueue(now: Date) {
        let expired = queue.filter {
            let age = now.timeIntervalSince($0.observedAt)
            return !(age >= 0 && age <= Self.maxQueueResidence)
        }
        guard !expired.isEmpty else { return }
        report(.reactionSkipped(.expired), at: now, tokens: expired.flatMap(\.liveTokens))
        queue.removeAll {
            let age = now.timeIntervalSince($0.observedAt)
            return !(age >= 0 && age <= Self.maxQueueResidence)
        }
    }

    /// Starts the queue head once nothing finite plays, ambient's protected
    /// start is over and the decorative cue shown finished its sprite
    /// cycle. Never cuts a reaction or a cycle midway.
    private mutating func promote(now: Date, minimumReactionDuration: TimeInterval, decorativeBoundary: Date?) {
        guard let head = queue.first else { return }
        if let acknowledgment, acknowledgment.state(at: now) != nil { return }
        let holds = [ambientYieldPoint(queuedAt: head.observedAt, now: now), decorativeBoundary]
            .compactMap { $0 }.filter { $0 > now }
        if let hold = holds.max() {
            queue[0] = head.waiting(until: hold)
            return
        }
        // It waited for a decorative cycle end: that life yields there.
        let waited = head.notBefore > head.observedAt
        queue.removeFirst()
        let duration = Self.finiteDuration(for: head.row, minimum: minimumReactionDuration)
        let event = PetVisualAcknowledgment(row: head.row, startedAt: now, duration: duration)
        report(.reactionStarted(head.row, seconds: Int(duration.rounded())), at: now, tokens: head.liveTokens)
        if waited, Self.isLive(ambient, at: now) {
            report(.restingStopped(.reactionPlaying), at: now)
            ambient = nil
        } else if let running = ambient, running.state(at: now) != nil {
            // Pause at the exact active elapsed time; resume at the reaction end.
            let elapsed = now.timeIntervalSince(running.startedAt)
            ambient = PetVisualAcknowledgment(
                row: running.row,
                startedAt: now.addingTimeInterval(event.duration - elapsed),
                duration: running.duration
            )
            report(.restingPaused, at: now)
        } else {
            ambient = nil
        }
        acknowledgment = event
        acknowledgmentTokens = head.liveTokens
        acknowledgmentEvent = head.event
        // The ambient wait restarts from the real reaction.
        if ambientAnchor != nil { ambientAnchor = now }
    }

    /// When a reaction queued at `queuedAt` may take over the ambient cue
    /// shown now: the end of the sprite cycle that was current when it
    /// arrived (fixed, so later checks never push it to a further cycle).
    /// Nil: no ambient shown, or it may be taken over now.
    private func ambientYieldPoint(queuedAt: Date, now: Date) -> Date? {
        guard let ambient, ambient.state(at: now) != nil else { return nil }
        let boundary = ambient.nextCycleBoundary(after: max(queuedAt, ambient.startedAt))
        // On a boundary (within float error): may take over now.
        return boundary.timeIntervalSince(now) > 1e-6 ? boundary : nil
    }

    /// Ends the ambient cue for an ordinary (non-safety) reason without
    /// truncating its sprite cycle: a running one stops at the end of its
    /// current cycle (reported now); one paused behind a reaction is not
    /// visible and is dropped. Idempotent.
    public mutating func endAmbientAtCycleBoundary(now: Date, reason: PetActivityLogReason) {
        guard let running = ambient else { return }
        if let acknowledgment, acknowledgment.state(at: now) != nil {
            resetAmbientCue(at: now, reason: reason)
            return
        }
        guard running.state(at: now) != nil else {
            // Not shown (ended, or not yet started): nothing to finish.
            if !Self.isLive(running, at: now) || running.startedAt > now { ambient = nil }
            return
        }
        let boundary = running.nextCycleBoundary(after: now)
        let end = running.startedAt.addingTimeInterval(running.duration)
        guard boundary < end else { return }
        report(.restingStopped(reason), at: now)
        ambient = boundary > now ? running.ending(at: boundary) : nil
    }

    /// When the ambient cue shown now finishes its current sprite cycle
    /// (nil: none shown, e.g. paused behind a reaction).
    public func ambientCycleBoundary(at now: Date) -> Date? {
        if let acknowledgment, acknowledgment.state(at: now) != nil { return nil }
        guard let ambient, ambient.state(at: now) != nil else { return nil }
        return ambient.nextCycleBoundary(after: now)
    }

    private mutating func resetAmbientCue(at now: Date, reason: PetActivityLogReason) {
        if Self.isLive(ambient, at: now) { report(.restingStopped(reason), at: now) }
        ambient = nil
    }

    /// Decorative starts are at least `spacing` apart (a clock moving
    /// backwards allows one: nothing is caught up either way).
    private func decorativeSpacingAllows(_ spacing: TimeInterval, at now: Date) -> Bool {
        guard spacing.isFinite, spacing > 0, let last = lastDecorativeStartAt, now >= last else { return true }
        return now.timeIntervalSince(last) >= spacing
    }

    // MARK: Shared decorative start gate (one per surface)

    /// The actual display start of this surface's latest decorative cue:
    /// resting life or gesture (set here), or a decoration the caller shows
    /// itself, e.g. a local-model pose or accent (`noteDecorativeStart`).
    /// One clock for every decorative path of the surface; Copilot
    /// reactions and the user's own cues never touch it.
    public var lastDecorativeStart: Date? { lastDecorativeStartAt }

    /// Whether a decorative cue may start at `now` (at least `spacing`
    /// after the latest decorative start).
    public func allowsDecorativeStart(at now: Date, spacing: TimeInterval) -> Bool {
        decorativeSpacingAllows(spacing, at: now)
    }

    /// The earliest decorative start at or after `now`.
    public func earliestDecorativeStart(after now: Date, spacing: TimeInterval) -> Date {
        guard spacing.isFinite, spacing > 0, let last = lastDecorativeStartAt, now >= last else { return now }
        return max(now, last.addingTimeInterval(spacing))
    }

    /// Records a decoration the caller actually started showing at `date`
    /// (never a future or merely requested start). Later starts win.
    public mutating func noteDecorativeStart(at date: Date) {
        if let last = lastDecorativeStartAt, last >= date { return }
        lastDecorativeStartAt = date
    }

    /// Ambient resting cue (decorative life), checked on a surface's existing refreshes
    /// (header 1 s timeline, desktop 5 s activity tick, activity changes and
    /// the desktop one-shot cue check). `interval` nil (Discreet), non-finite
    /// or not positive means off.
    ///
    /// Eligible only while `canAnimate` (the caller's visible, unoccluded,
    /// not hovered/dragged/busy/Reduce Motion/locomotion conditions) and the
    /// factual state rests on Idle (Idle, opened or completion text; never
    /// ongoing activity — Work, Review, Plan/Test, an open question — and
    /// never startup/stale/paused health rows). While eligible and no
    /// reaction is shown or queued, one Idle-row cue (life 3–10 s, sampled
    /// once) starts on the first check at least `interval` after the anchor;
    /// the anchor then moves to that start. Any ineligibility clears the cue
    /// (also a paused one) and the wait; eligibility start, an interval
    /// change, a check gap over `ambientMaximumCheckGap` or a clock moving
    /// backwards restarts the wait from now. At most one new cue per
    /// interval, never a backlog, catch-up, chaining or continuous loop.
    ///
    /// `startsOnInterval` false (the desktop companion at Frequent with
    /// wandering on) keeps every eligibility, retirement and suppression rule
    /// but never starts a cue from the interval wait: the caller's own
    /// opportunities start them with `startAmbientLife`, so ambient has a
    /// single clock.
    ///
    /// `gesture` (e.g. the desktop pet's due spontaneous wave or hop): when this
    /// check would start an interval Idle life, that gesture plays instead
    /// (`gestureLoops` cycles, no random draw, same rules; reported as a
    /// gesture). Returns true only when such a gesture started, so the caller
    /// can restart its own gap. Same clock, never an extra start.
    ///
    /// `idleAllowed` false (another surface's animated Idle life is running
    /// or paused, see `PetAmbientIdleLease` in the app): a due interval Idle
    /// life is deferred, not consumed — the wait is kept and the next
    /// eligible check starts it once allowed (at most this one life, never
    /// a backlog). Everything else (eligibility, retirement, suppression, a
    /// due gesture, which is not an Idle life) is unchanged.
    ///
    /// `yieldsAtCycleBoundary` (with `yieldReason`): the surface could
    /// animate, but decoration must give way for an ordinary reason (a walk
    /// or run step, a local-model pose): like ongoing activity, a running
    /// life finishes its current sprite cycle and nothing new starts; the
    /// wait restarts from this check. `minimumDecorativeSpacing`: the
    /// selected 15/8/6 s minimum between decorative starts.
    @discardableResult
    public mutating func observeAmbient(
        interval: TimeInterval?, factualState: PetAnimationState, canAnimate: Bool, now: Date,
        startsOnInterval: Bool = true, gesture: PetAnimationState? = nil, idleAllowed: Bool = true,
        yieldsAtCycleBoundary: Bool = false, yieldReason: PetActivityLogReason = .unknown,
        minimumDecorativeSpacing: TimeInterval = 0,
        random: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) -> Bool {
        // Retire an ended reaction (a paused ambient then resumes exactly
        // as scheduled); never changes the queue.
        if let acknowledgment, acknowledgment.state(at: now) == nil { self.acknowledgment = nil }
        guard let interval, interval.isFinite, interval > 0, canAnimate else {
            // Safety (hidden, Reduce Motion, hover/drag, busy…) or the
            // setting turned off: cleared at once.
            let reason: PetActivityLogReason
            if let interval, interval.isFinite, interval > 0 { reason = .cannotAnimate } else { reason = .settingChanged }
            resetAmbient(at: now, reason: reason)
            return false
        }
        let gap = max(Self.ambientMinimumInterval, interval)
        if factualState == .failed {
            // The paused-collector health row: cleared at once (safety).
            resetAmbient(at: now, reason: .statusRow)
            return false
        }
        let resting = Self.restState(for: factualState) == .idle
        if !resting || yieldsAtCycleBoundary {
            // Ordinary reasons (ongoing activity, locomotion, a pose, hover):
            // the life finishes its current cycle, nothing new starts, and
            // the wait restarts in full once eligible again (no opportunity
            // is offered meanwhile).
            endAmbientAtCycleBoundary(now: now, reason: !resting ? .copilotActive : yieldReason)
            ambientCheckedAt = nil
            ambientInterval = nil
            ambientAnchor = nil
            return false
        }
        let continuous = ambientCheckedAt.map {
            now >= $0 && now.timeIntervalSince($0) <= Self.ambientMaximumCheckGap
        } ?? false
        ambientCheckedAt = now
        guard continuous, ambientInterval == gap, let anchor = ambientAnchor, now >= anchor else {
            let changed = ambientInterval != nil && ambientInterval != gap
            if changed {
                if Self.isLive(ambient, at: now) { report(.restingStopped(.settingChanged), at: now) }
                ambient = nil
            } else {
                // Not a safety reason (a check gap, a clock change, or the
                // first check after yielding): a running life only finishes
                // its current cycle; an ended or future one is dropped.
                endAmbientAtCycleBoundary(now: now, reason: .discontinuity)
            }
            ambientInterval = gap
            ambientAnchor = now
            return false
        }
        // An event cue is shown: keep a paused ambient, start nothing.
        guard acknowledgment == nil else { return false }
        if let ambient, now.timeIntervalSince(ambient.startedAt) < ambient.duration { return false }
        ambient = nil
        guard startsOnInterval, pending == nil, now.timeIntervalSince(anchor) >= gap,
              decorativeSpacingAllows(minimumDecorativeSpacing, at: now) else { return false }
        if let gesture, gesture != .idle {
            // The caller's due gesture replaces this interval's Idle life.
            startGesture(gesture, now: now)
            return true
        }
        // Deferred while another surface's Idle life is active: no draw, the
        // anchor stays, so a later check starts it (no extra or caught-up life).
        guard idleAllowed else { return false }
        let life = PetVisualAcknowledgment(row: .idle, startedAt: now, duration: Self.ambientDuration(random))
        ambient = life
        ambientAnchor = now
        lastDecorativeStartAt = now
        report(.restingStarted(seconds: Int(life.duration.rounded())), at: now)
        return false
    }

    /// Starts one ambient Idle life now, on a caller's own opportunity
    /// instead of the interval wait (used with `startsOnInterval: false`).
    /// It is the same cue as an interval one: life sampled once in
    /// `ambientDurationRange`, 3 s protection, pause/resume around an event
    /// cue and immediate suppression. Starts only when the latest
    /// `observeAmbient` check was eligible and continuous (at or before `now`,
    /// at most `ambientMaximumCheckGap` ago), no event cue is shown or
    /// pending, and no ambient life is running or paused. Returns whether it
    /// started; a refusal changes nothing (no retry, backlog or replay).
    ///
    /// `gesture` (e.g. `.jumping`): instead of an Idle life, one short
    /// meaningless gesture of that row for `gestureLoops` atlas cycles (no
    /// random draw), under exactly the same conditions and rules; reported
    /// as a gesture (never as an event, a completion or a reaction).
    ///
    /// `idleAllowed` false (another surface's animated Idle life is active):
    /// an Idle life is refused like any other refusal (nothing changes, no
    /// draw); a gesture is not an Idle life and is unaffected.
    @discardableResult
    public mutating func startAmbientLife(
        now: Date, gesture: PetAnimationState? = nil, idleAllowed: Bool = true,
        minimumDecorativeSpacing: TimeInterval = 0,
        random: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) -> Bool {
        guard mayStartAmbientLife(now: now, minimumDecorativeSpacing: minimumDecorativeSpacing) else { return false }
        if let gesture, gesture != .idle {
            startGesture(gesture, now: now)
            return true
        }
        guard idleAllowed else { return false }
        let life = PetVisualAcknowledgment(row: .idle, startedAt: now, duration: Self.ambientDuration(random))
        ambient = life
        ambientAnchor = now
        lastDecorativeStartAt = now
        report(.restingStarted(seconds: Int(life.duration.rounded())), at: now)
        return true
    }

    /// Whether `startAmbientLife(now:)` would start a life at `now` apart
    /// from `idleAllowed` (the latest ambient check eligible and continuous,
    /// no event cue shown or pending, no ambient running or paused). Pure:
    /// lets a caller tell a cross-surface deferral from any other refusal.
    public func mayStartAmbientLife(now: Date, minimumDecorativeSpacing: TimeInterval = 0) -> Bool {
        guard ambientInterval != nil, ambientAnchor != nil, let checked = ambientCheckedAt,
              now >= checked, now.timeIntervalSince(checked) <= Self.ambientMaximumCheckGap,
              acknowledgment == nil, pending == nil,
              decorativeSpacingAllows(minimumDecorativeSpacing, at: now) else { return false }
        if let ambient, now.timeIntervalSince(ambient.startedAt) < ambient.duration { return false }
        return true
    }

    /// Atlas cycles of one ambient gesture (`startAmbientLife(gesture:)`).
    public static let gestureLoops: Double = 2

    /// One meaningless ambient gesture of `row` from `now` (callers checked
    /// every condition).
    private mutating func startGesture(_ row: PetAnimationState, now: Date) {
        let cycle = Double(row.loopMilliseconds) / 1_000
        ambient = PetVisualAcknowledgment(row: row, startedAt: now, duration: cycle * Self.gestureLoops)
        ambientAnchor = now
        lastDecorativeStartAt = now
        report(.gestureStarted(row), at: now)
    }
}

extension PetVisualRhythm {
    /// When the ambient cue shown at `date` actually ends (read-only, for
    /// the schedule view): its own planned end, or — when a queued reaction
    /// waits for the end of the sprite cycle current at its arrival — that
    /// cycle end, where the life yields (`promote`). Nil: none shown.
    public func ambientEffectiveEnd(at date: Date) -> Date? {
        guard let ambient, ambient.state(at: date) != nil else { return nil }
        let end = ambient.startedAt.addingTimeInterval(ambient.duration)
        if acknowledgment.map({ $0.state(at: date) == nil }) ?? true,
           let head = queue.first, head.notBefore > date, head.notBefore < end {
            return head.notBefore
        }
        return end
    }

    /// The actual scheduler state at `now`, for read-only inspection (the
    /// Pets page): the finite reaction playing and the waiting ones in
    /// order. Never changes anything; ongoing activity is not a queue item.
    public func queueSnapshot(at now: Date) -> PetReactionQueueSnapshot {
        let playing = acknowledgment.flatMap { cue -> PetReactionQueueSnapshot.Playing? in
            guard cue.state(at: now) != nil else { return nil }
            return .init(
                event: acknowledgmentEvent ?? .subagentCompleted, row: cue.row, startedAt: cue.startedAt,
                endsAt: cue.startedAt.addingTimeInterval(cue.duration)
            )
        }
        let pending = queue.map {
            PetReactionQueueSnapshot.Pending(
                event: $0.event, row: $0.row, queuedAt: $0.observedAt,
                notBefore: $0.notBefore, expiresAt: $0.observedAt.addingTimeInterval(Self.maxQueueResidence)
            )
        }
        return PetReactionQueueSnapshot(playing: playing, pending: pending)
    }
}

/// Read-only view of one surface's finite reaction scheduler (anonymous:
/// categories, rows and times only).
public struct PetReactionQueueSnapshot: Sendable, Equatable {
    public struct Playing: Sendable, Equatable {
        public let event: PetExpressionEvent
        public let row: PetAnimationState
        public let startedAt: Date
        public let endsAt: Date
    }

    public struct Pending: Sendable, Equatable {
        public let event: PetExpressionEvent
        public let row: PetAnimationState
        public let queuedAt: Date
        /// Earliest start (a decorative cycle end); may be in the past.
        public let notBefore: Date
        /// Dropped (logged as expired) if still waiting then.
        public let expiresAt: Date
    }

    public static let pendingCapacity = PetVisualRhythm.maxPendingReactions
    public static let playingCapacity = 1
    public static let empty = PetReactionQueueSnapshot(playing: nil, pending: [])

    public let playing: Playing?
    public let pending: [Pending]

    public init(playing: Playing?, pending: [Pending]) {
        self.playing = playing
        self.pending = pending
    }
}

/// One actual rhythm decision for the activity log (see `PetVisualRhythm`).
public struct PetVisualRhythmReport: Sendable, Equatable {
    public let event: PetActivityLogEvent
    /// The `now` of the call that took the decision.
    public let at: Date
    /// Anonymous tokens of the live events it concerns (empty for ambient).
    public let liveTokens: [UInt64]
}

/// A fresh finite reaction waiting in the queue (never displayed itself).
public struct PetVisualPendingCue: Sendable, Equatable {
    public let event: PetExpressionEvent
    /// When this surface accepted (queued) the event.
    public let observedAt: Date
    /// The committed pass (snapshot) that carried it.
    public let passAt: Date
    /// Earliest start (an ambient protection end, else its arrival).
    public let notBefore: Date
    /// Anonymous token of the live event it stands for (activity log links only).
    public let liveTokens: [UInt64]
    /// Agent-type category of a sub-agent start (nil for other categories).
    public let agentRole: PetAgentRole?

    public init(
        event: PetExpressionEvent, observedAt: Date, passAt: Date, notBefore: Date, liveTokens: [UInt64] = [],
        agentRole: PetAgentRole? = nil
    ) {
        self.event = event
        self.observedAt = observedAt
        self.passAt = passAt
        self.notBefore = notBefore
        self.liveTokens = liveTokens
        self.agentRole = event == .subagentActive ? agentRole : nil
    }

    /// The cue row (only categories with a row are ever offered).
    public var row: PetAnimationState {
        Self.row(for: event, role: agentRole) ?? .idle
    }

    /// Row per category: completion → Jumping (finite); work and
    /// other/unknown sub-agent starts → Running, `review` start → Review,
    /// `plan_test` start → Waiting as the Plan/Test posture (continuous
    /// activity rows, shown by the factual presentation, never queued). A
    /// session opening → nil: Waving is only a spontaneous gesture.
    public static func row(for event: PetExpressionEvent, role: PetAgentRole?) -> PetAnimationState? {
        switch event {
        case .subagentCompleted: return .jumping
        case .workStarted, .workAdded: return .running
        case .subagentActive:
            switch role ?? .other {
            case .review: return .review
            case .planTest: return .waiting
            case .other: return .running
            }
        case .sessionOpened: return nil
        }
    }

    /// Only finite rows are queued (continuous activity loops via the
    /// factual presentation instead).
    public static func isFinite(_ row: PetAnimationState) -> Bool { row == .jumping }

    func waiting(until date: Date) -> PetVisualPendingCue {
        PetVisualPendingCue(
            event: event, observedAt: observedAt, passAt: passAt, notBefore: date, liveTokens: liveTokens,
            agentRole: agentRole
        )
    }
}

/// One row looped for `duration`, timed from (virtual) start, not wall-clock
/// phase. A resumed ambient cue has a start shifted by its pause, so elapsed
/// time and frames continue exactly. The existing SwiftUI animation
/// timeline resolves expiry without a native timer.
public struct PetVisualAcknowledgment: Sendable, Equatable {
    public let row: PetAnimationState
    public let startedAt: Date
    public let duration: TimeInterval

    /// Exactly one canonical atlas cycle.
    public init(row: PetAnimationState, startedAt: Date) {
        self.init(row: row, startedAt: startedAt, duration: Double(row.loopMilliseconds) / 1_000)
    }

    /// Non-finite or non-positive durations fall back to one atlas cycle.
    public init(row: PetAnimationState, startedAt: Date, duration: TimeInterval) {
        self.row = row
        self.startedAt = startedAt
        let cycle = Double(row.loopMilliseconds) / 1_000
        self.duration = duration.isFinite && duration > 0 ? duration : cycle
    }

    /// Shown from `startedAt` up to, not including, its end `Date`
    /// (compared as dates, so a check scheduled for the end always retires it).
    public func state(at now: Date) -> PetAnimationState? {
        now >= startedAt && now < startedAt.addingTimeInterval(duration) ? row : nil
    }

    /// The end of the sprite cycle the cue is in at `date` (at least its
    /// first cycle end, at most its own end): the natural boundary where an
    /// ordinary interruption may take over without truncating a cycle.
    public func nextCycleBoundary(after date: Date) -> Date {
        let end = startedAt.addingTimeInterval(duration)
        let cycle = Double(row.loopMilliseconds) / 1_000
        let elapsed = date.timeIntervalSince(startedAt)
        guard elapsed.isFinite, cycle > 0 else { return end }
        // A date on a boundary (within float error) is that boundary.
        let cycles = max(1, ((elapsed - 1e-6) / cycle).rounded(.up))
        return min(startedAt.addingTimeInterval(cycles * cycle), end)
    }

    /// The same cue ending at `end` (no later than its own end).
    public func ending(at end: Date) -> PetVisualAcknowledgment {
        let length = min(end.timeIntervalSince(startedAt), duration)
        return PetVisualAcknowledgment(row: row, startedAt: startedAt, duration: length)
    }

    /// Loops the row's canonical cycle from the (virtual) start; at or after
    /// the end it holds the last frame (the cue is no longer shown then).
    public func frameIndex(at now: Date) -> Int {
        let elapsed = now.timeIntervalSince(startedAt)
        guard elapsed.isFinite, elapsed > 0 else { return 0 }
        guard elapsed < duration else { return row.frameCount - 1 }
        let cycle = Double(row.loopMilliseconds) / 1_000
        let position = elapsed.truncatingRemainder(dividingBy: cycle)
        return min(max(Int(position / cycle * Double(row.frameCount)), 0), row.frameCount - 1)
    }
}
