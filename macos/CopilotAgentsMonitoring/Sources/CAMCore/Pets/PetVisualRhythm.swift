import Foundation

/// Bounds of the user's shortest Copilot reaction setting, in seconds.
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
/// replayed, and at most one fresh event may wait briefly (see `pending`).
///
/// Two cue kinds:
/// - `acknowledgment`: a fresh committed live Copilot event (`observe`), its
///   row looped for the configured duration (3–30 s, default 5 s), started only by a fresh
///   event (never by a clock), and rate-limited start-to-start by the event
///   cooldown (15/8/6 s; never below `minimumCooldown`, 6 s). Rows
///   (`PetVisualPendingCue.row(for:role:)`): verified completion → Jumping;
///   work started/added and other/unknown sub-agent starts → Running (Work);
///   a `review`-type sub-agent start → Review; a `plan_test`-type start →
///   Waiting, as a calm posture only (never a claim that anything waits).
///   A session opening has no cue. Waving is never an event cue: it is
///   only an occasional spontaneous gesture (below), and never stands for a
///   request for the user's attention (no verified record provides one).
/// - `ambient`: an optional resting "life" cue (`observeAmbient`): the Idle
///   row only, carrying no meaning, with one life duration sampled in
///   `ambientDurationRange` (3–10 s; random source injected). It never
///   reads snapshots or events and never touches the event cooldown. It
///   starts from the interval wait, or only from the caller's own
///   opportunities (`startAmbientLife`; the desktop companion's Frequent
///   wandering), never both. A caller may also start a short ambient
///   *gesture* (`startAmbientLife(gesture:)`, e.g. the desktop pet's wave
///   or hop after a walk): same rules, a different row, reported as a
///   gesture; it carries no meaning, is never a completion and never a
///   request for attention.
///   Across surfaces (header and desktop pet are separate rhythms), the
///   caller may defer an Idle life with `idleAllowed: false` while another
///   surface's animated Idle life runs or is paused (`activeIdleLifeEnd`),
///   so the two never overlap; gestures and event cues are not affected.
///
/// Ambient protection, pause and resume: the first `ambientProtectedTime`
/// (3 s) of ambient activity is never taken over. A fresh event arriving
/// then is held as the single `pending` event (the most recent fresh one;
/// only if the cooldown allows it when protection ends) and starts at the
/// first check after protection if still fresh (observed ≤
/// `pendingMaximumAge` ago, its pass ≤ 30 s old) and eligible. After
/// protection a fresh event pauses ambient at its exact active elapsed time
/// `e`, plays for its configured duration, then ambient resumes at frame/elapsed `e` with its
/// remaining `life - e`: `ambient` is then stored shifted, starting at
/// event end − `e`, and `resumingCue` exposes it so renderers switch at the
/// event end without a check. No time or frame is skipped while paused.
///
/// Immediate suppression (no retain/resume): a surface that cannot animate
/// (hidden/occluded, drag/hover, Reduce Motion, busy import, asset change),
/// startup/stale/paused health, an interval change, a check gap, or an
/// event cue cut by existing eligibility (paused ingestion, backfill,
/// completion reactions turned off for a jump) clears ambient as well.
///
/// Activity log (opt-in, `reportsTransitions`): every actual decision above
/// (an event not used and why, the chosen event, a held, started, skipped or
/// cut event cue, an ambient start, pause or clearing) is appended to
/// `reports` at the moment it is taken, for the caller to move into the
/// `PetActivityLog` right after the call (`takeReports`). Reporting never
/// changes a decision, adds a check or samples randomness; natural ends
/// (a cue or life running out) and unchanged checks report nothing.
public struct PetVisualRhythm: Sendable {
    public static let cooldown: TimeInterval = 15
    /// The event cooldown is never shorter than this (the Frequent level).
    public static let minimumCooldown: TimeInterval = 6
    /// Ambient life, sampled once per ambient cue.
    public static let ambientDurationRange: ClosedRange<TimeInterval> = 3...10
    /// Ambient's first active seconds that no event may take over.
    public static let ambientProtectedTime: TimeInterval = 3
    /// Longest a held fresh event may wait (3 s protection plus check
    /// latency: header 1 s timeline, desktop one-shot timer slack).
    public static let pendingMaximumAge: TimeInterval = 5
    /// Shortest accepted ambient gap; shorter finite inputs are raised to it.
    public static let ambientMinimumInterval: TimeInterval = 20
    /// Longer than the slowest existing refresh (desktop 5 s activity tick
    /// plus its slack). A longer silence between ambient checks (sleep, a
    /// stalled main thread, a surface that was not refreshed) is treated as
    /// a discontinuity: the wait restarts and nothing is caught up.
    public static let ambientMaximumCheckGap: TimeInterval = 10

    private var detector = PetTransitionDetector()
    private var lastAcknowledgedAt: Date?
    public private(set) var acknowledgment: PetVisualAcknowledgment?
    /// At most one fresh event held during ambient protection.
    public private(set) var pending: PetVisualPendingCue?
    /// The ambient cue; while `acknowledgment` is set it is the paused cue,
    /// shifted to resume exactly at the event end.
    public private(set) var ambient: PetVisualAcknowledgment?
    /// Start of the current ambient wait (eligibility start, last ambient or
    /// last event cue); nil while ineligible.
    private var ambientAnchor: Date?
    private var ambientCheckedAt: Date?
    private var ambientInterval: TimeInterval?
    /// Live tokens behind the current event cue (activity log links only).
    private var acknowledgmentTokens: [UInt64] = []

    /// Whether actual decisions are appended to `reports` (off by default).
    public let reportsTransitions: Bool
    /// Decisions since the last `takeReports` (at most `maxReports`, newest kept).
    public private(set) var reports: [PetVisualRhythmReport] = []
    public static let maxReports = 64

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

    /// An ambient life still running, or paused behind an event cue, at `date`.
    private static func isLive(_ cue: PetVisualAcknowledgment?, at date: Date) -> Bool {
        guard let cue else { return false }
        return date.timeIntervalSince(cue.startedAt) < cue.duration
    }

    /// The cue to render first: an event cue always wins over ambient.
    public var displayedCue: PetVisualAcknowledgment? { acknowledgment ?? ambient }

    /// End of this surface's animated ambient Idle life at `date` — running,
    /// or paused behind an event cue (then the shifted end, after which it
    /// would resume) — or nil: no ambient, an ended one, or a gesture. The
    /// still resting frame is never an Idle life. Used only to keep Idle
    /// lives of separate surfaces from overlapping (`idleAllowed`).
    public func activeIdleLifeEnd(at date: Date) -> Date? {
        guard let ambient, ambient.row == .idle, Self.isLive(ambient, at: date) else { return nil }
        return ambient.startedAt.addingTimeInterval(ambient.duration)
    }

    /// The paused ambient cue to render after the event cue ends (nil
    /// unless an event has paused ambient).
    public var resumingCue: PetVisualAcknowledgment? { acknowledgment == nil ? nil : ambient }

    /// The cue visible at `date`, if any (event first, then ambient).
    public func activeCue(at date: Date) -> PetVisualAcknowledgment? {
        if let acknowledgment, acknowledgment.state(at: date) != nil { return acknowledgment }
        if let ambient, ambient.state(at: date) != nil { return ambient }
        return nil
    }

    /// The next time a check is useful: a pending event's protection end, an
    /// event cue's end (ambient resumes then without a check) or the ambient
    /// end (return to rest). Never in the past; nil when nothing is shown.
    public func nextDeadline(after now: Date) -> Date? {
        var deadlines: [Date] = []
        if let pending { deadlines.append(max(pending.notBefore, now)) }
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

    /// Ongoing work/openings/completion text does not imply perpetual movement.
    /// Keep health (and any intentional locomotive rows) independent of calm rest.
    public static func restState(for factualState: PetAnimationState) -> PetAnimationState {
        switch factualState {
        case .running, .waving, .jumping: return .idle
        default: return factualState
        }
    }

    /// Cuts the event cue and drops any pending event (never replayed). An
    /// ambient cue paused behind a cut event is dropped too (no resume).
    /// `now` and `reason` only describe the cut for the activity log (without
    /// `now` nothing is reported, as nothing could be proven active).
    public mutating func suspend(at now: Date? = nil, reason: PetActivityLogReason = .unknown) {
        if let now, reportsTransitions {
            if let acknowledgment, acknowledgment.state(at: now) != nil {
                report(.reactionStopped(reason), at: now, tokens: acknowledgmentTokens)
            }
            if acknowledgment != nil, Self.isLive(ambient, at: now) {
                report(.restingStopped(reason), at: now)
            }
            if let pending { report(.reactionSkipped(reason), at: now, tokens: pending.liveTokens) }
        }
        if acknowledgment != nil { ambient = nil }
        acknowledgment = nil
        pending = nil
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

    /// Call once with `canAnimate: false` when a surface appears, before allowing
    /// subsequent snapshots to play. This consumes the visible snapshot as a
    /// baseline, including events that arrived while the surface was absent.
    /// Calling again with an unchanged snapshot only advances time (retires
    /// an ended event cue, starts a pending event whose protection ended).
    public mutating func observe(
        _ snapshot: PetExpressionSnapshot?, factualState: PetAnimationState,
        completionReactions: Bool, canAnimate: Bool, now: Date,
        reactionCooldown: TimeInterval = Self.cooldown,
        minimumReactionDuration: TimeInterval = PetReactionDuration.standard
    ) {
        let batch = snapshot.map {
            detector.observeBatch($0, completionReactions: completionReactions)
        } ?? PetTransitionBatch()
        let events = batch.accepted.map(\.kind)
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
        guard canAnimate, factualState != .waiting, factualState != .failed else {
            let reason: PetActivityLogReason = canAnimate ? .statusRow : .cannotAnimate
            suspend(at: now, reason: reason)
            resetAmbient(at: now, reason: reason)
            if !events.isEmpty { report(.reactionSkipped(reason), at: now, tokens: tokens) }
            return
        }
        // Existing eligibility: no data, paused ingestion or a pending
        // backfill end event cues at once (ambient never depends on events).
        guard let snapshot, !snapshot.frame.ingestionPaused, !snapshot.backfillInProgress else {
            suspend(at: now, reason: .watcherNotCaughtUp)
            return
        }
        if !completionReactions, acknowledgment?.row == .jumping {
            // settings invalidation: no resume of a paused ambient
            suspend(at: now, reason: .completionReactionsOff)
        }
        if !completionReactions, let held = pending, held.row == .jumping {
            report(.reactionSkipped(.completionReactionsOff), at: now, tokens: held.liveTokens)
            pending = nil
        }
        // Invalid inputs retain the original cadence; no input goes below 6 s.
        let interval = reactionCooldown.isFinite
            ? min(Self.cooldown, max(Self.minimumCooldown, reactionCooldown)) : Self.cooldown
        // Snapshot age gates only new events (0–30 s at acceptance); an older
        // snapshot never cuts a cue that is already visible.
        let age = now.timeIntervalSince(snapshot.generatedAt)
        // Only categories with a cue row compete (a session opening has none).
        let cueEvents = batch.accepted.filter { PetVisualPendingCue.row(for: $0.kind, role: $0.agentRole) != nil }
        let uncued = batch.accepted.filter { PetVisualPendingCue.row(for: $0.kind, role: $0.agentRole) == nil }
        if !uncued.isEmpty { report(.reactionNotUsed(.waveReserved), at: now, tokens: uncued.map(\.token)) }
        if age >= 0, age <= PetTransitionDetector.freshness,
           let chosen = PetTransitionDetector.mostSignificantEvent(cueEvents) {
            report(.reactionChosen(chosen.kind, considered: events.count), at: now, tokens: tokens)
            offer(
                PetVisualPendingCue(
                    event: chosen.kind, observedAt: now, passAt: snapshot.generatedAt, notBefore: now,
                    liveTokens: tokens, agentRole: chosen.agentRole
                ),
                now: now, interval: interval
            )
        } else if !cueEvents.isEmpty {
            report(.reactionSkipped(.stale), at: now, tokens: cueEvents.map(\.token))
        }
        promote(now: now, interval: interval, minimumReactionDuration: minimumReactionDuration)
    }

    /// Events during an event cue or the cooldown are consumed; during
    /// ambient protection only the most recent one may wait, if the cooldown
    /// will allow it when protection ends. No chaining, retries or replay.
    private mutating func offer(_ candidate: PetVisualPendingCue, now: Date, interval: TimeInterval) {
        // A longer reaction can outlast the cooldown. Even then, events
        // arriving during it are consumed, not held until it ends.
        if let acknowledgment, acknowledgment.state(at: now) != nil {
            let end = acknowledgment.startedAt.addingTimeInterval(acknowledgment.duration)
            let reason: PetActivityLogReason = cooldownAllows(at: end, interval: interval)
                ? .reactionPlaying : .cooldown
            report(.reactionSkipped(reason), at: now, tokens: candidate.liveTokens)
            return
        }
        guard let hold = ambientProtectionEnd(now: now) else {
            if let replaced = pending { report(.reactionSkipped(.replaced), at: now, tokens: replaced.liveTokens) }
            pending = candidate
            return
        }
        guard hold.timeIntervalSince(now) <= Self.pendingMaximumAge,
              cooldownAllows(at: hold, interval: interval) else {
            let reason: PetActivityLogReason = cooldownAllows(at: hold, interval: interval) ? .expired : .cooldown
            report(.reactionSkipped(reason), at: now, tokens: candidate.liveTokens)
            return
        }
        if let replaced = pending { report(.reactionSkipped(.replaced), at: now, tokens: replaced.liveTokens) }
        pending = candidate.waiting(until: hold)
        report(.reactionHeld, at: now, tokens: candidate.liveTokens)
    }

    private mutating func promote(now: Date, interval: TimeInterval, minimumReactionDuration: TimeInterval) {
        guard let cue = pending else { return }
        let age = now.timeIntervalSince(cue.observedAt)
        let passAge = now.timeIntervalSince(cue.passAt)
        guard age >= 0, age <= Self.pendingMaximumAge,
              passAge >= 0, passAge <= PetTransitionDetector.freshness else {
            report(.reactionSkipped(.expired), at: now, tokens: cue.liveTokens)
            pending = nil
            return
        }
        if let hold = ambientProtectionEnd(now: now) {
            if hold.timeIntervalSince(cue.observedAt) > Self.pendingMaximumAge {
                report(.reactionSkipped(.expired), at: now, tokens: cue.liveTokens)
                pending = nil
            } else {
                pending = cue.waiting(until: hold)
            }
            return
        }
        pending = nil
        guard cooldownAllows(at: now, interval: interval) else {
            report(.reactionSkipped(.cooldown), at: now, tokens: cue.liveTokens)
            return
        }
        let duration = PetReactionDuration.clamped(minimumReactionDuration)
        let event = PetVisualAcknowledgment(row: cue.row, startedAt: now, duration: duration)
        report(.reactionStarted(cue.row, seconds: Int(duration.rounded())), at: now, tokens: cue.liveTokens)
        if let running = ambient, running.state(at: now) != nil {
            // Pause at the exact active elapsed time; resume at the event end.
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
        acknowledgmentTokens = cue.liveTokens
        lastAcknowledgedAt = now
        // The ambient wait restarts from the real cue.
        if ambientAnchor != nil { ambientAnchor = now }
    }

    /// End of ambient's first 3 active seconds, the only protection that
    /// may hold a fresh event for later.
    private func ambientProtectionEnd(now: Date) -> Date? {
        if let ambient, ambient.state(at: now) != nil {
            let protected = ambient.startedAt.addingTimeInterval(Self.ambientProtectedTime)
            if protected > now { return protected }
        }
        return nil
    }

    private func cooldownAllows(at date: Date, interval: TimeInterval) -> Bool {
        lastAcknowledgedAt.map { date.timeIntervalSince($0) >= interval } ?? true
    }

    /// Ambient resting cue, checked on a surface's existing refreshes
    /// (header 1 s timeline, desktop 5 s activity tick, activity changes and
    /// the desktop one-shot cue check). `interval` nil (Discreet), non-finite
    /// or not positive means off.
    ///
    /// Eligible only while `canAnimate` (the caller's visible, unoccluded,
    /// not hovered/dragged/busy/Reduce Motion/locomotion conditions) and the
    /// factual state rests on Idle (Idle or ongoing Working/opened/completion
    /// text; never startup/stale/paused health rows). While eligible and no
    /// event cue is shown or pending, one Idle-row cue (life 3–10 s, sampled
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
    @discardableResult
    public mutating func observeAmbient(
        interval: TimeInterval?, factualState: PetAnimationState, canAnimate: Bool, now: Date,
        startsOnInterval: Bool = true, gesture: PetAnimationState? = nil, idleAllowed: Bool = true,
        random: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) -> Bool {
        // Retire an ended event cue (a paused ambient then resumes exactly
        // as scheduled); never changes the event cooldown or a pending event.
        if let acknowledgment, acknowledgment.state(at: now) == nil { self.acknowledgment = nil }
        guard let interval, interval.isFinite, interval > 0, canAnimate,
              Self.restState(for: factualState) == .idle else {
            let reason: PetActivityLogReason
            if let interval, interval.isFinite, interval > 0 {
                reason = canAnimate ? .statusRow : .cannotAnimate
            } else {
                reason = .settingChanged
            }
            resetAmbient(at: now, reason: reason)
            return false
        }
        let gap = max(Self.ambientMinimumInterval, interval)
        let continuous = ambientCheckedAt.map {
            now >= $0 && now.timeIntervalSince($0) <= Self.ambientMaximumCheckGap
        } ?? false
        ambientCheckedAt = now
        guard continuous, ambientInterval == gap, let anchor = ambientAnchor, now >= anchor else {
            if Self.isLive(ambient, at: now) {
                let changed = ambientInterval != nil && ambientInterval != gap
                report(.restingStopped(changed ? .settingChanged : .discontinuity), at: now)
            }
            ambient = nil
            ambientInterval = gap
            ambientAnchor = now
            return false
        }
        // An event cue is shown: keep a paused ambient, start nothing.
        guard acknowledgment == nil else { return false }
        if let ambient, now.timeIntervalSince(ambient.startedAt) < ambient.duration { return false }
        ambient = nil
        guard startsOnInterval, pending == nil, now.timeIntervalSince(anchor) >= gap else { return false }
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
        random: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) -> Bool {
        guard mayStartAmbientLife(now: now) else { return false }
        if let gesture, gesture != .idle {
            startGesture(gesture, now: now)
            return true
        }
        guard idleAllowed else { return false }
        let life = PetVisualAcknowledgment(row: .idle, startedAt: now, duration: Self.ambientDuration(random))
        ambient = life
        ambientAnchor = now
        report(.restingStarted(seconds: Int(life.duration.rounded())), at: now)
        return true
    }

    /// Whether `startAmbientLife(now:)` would start a life at `now` apart
    /// from `idleAllowed` (the latest ambient check eligible and continuous,
    /// no event cue shown or pending, no ambient running or paused). Pure:
    /// lets a caller tell a cross-surface deferral from any other refusal.
    public func mayStartAmbientLife(now: Date) -> Bool {
        guard ambientInterval != nil, ambientAnchor != nil, let checked = ambientCheckedAt,
              now >= checked, now.timeIntervalSince(checked) <= Self.ambientMaximumCheckGap,
              acknowledgment == nil, pending == nil else { return false }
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
        report(.gestureStarted(row), at: now)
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

/// A fresh event held during ambient protection (never displayed).
public struct PetVisualPendingCue: Sendable, Equatable {
    public let event: PetExpressionEvent
    /// When this surface accepted the event as fresh.
    public let observedAt: Date
    /// The committed pass (snapshot) that carried it.
    public let passAt: Date
    /// Earliest start (the protection end).
    public let notBefore: Date
    /// Anonymous tokens of the batch it stands for (activity log links only).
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

    /// Cue row per category: completion → Jumping; work and other/unknown
    /// sub-agent starts → Running; `review` start → Review; `plan_test`
    /// start → Waiting (a posture, not a wait). A session opening → nil:
    /// Waving is only a spontaneous gesture, never an event cue.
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

    public func state(at now: Date) -> PetAnimationState? {
        let elapsed = now.timeIntervalSince(startedAt)
        return elapsed >= 0 && elapsed < duration ? row : nil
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
