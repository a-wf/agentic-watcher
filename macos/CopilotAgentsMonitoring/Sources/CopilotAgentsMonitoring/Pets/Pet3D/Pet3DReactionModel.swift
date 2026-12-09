import CAMCore
import CoreGraphics
import Foundation
import QuartzCore

// Pure, deterministic pieces of the experimental 3D pet's reactions (no
// AppKit, WebKit, timers or I/O), so every rule can be checked headlessly:
//
// - `Pet3DWatcherReducer`: verified Copilot facts → one fixed pose token and
//   at most one cue per snapshot batch. It only reuses the documented 2D
//   rules (`PetTransitionDetector` for new live events: baseline, exact
//   token de-duplication, 30 s freshness, paused/backfill and the completion
//   opt-in; `PetActivityResolver` for the current state: startup, paused
//   and stale health rows, the evidence window and the verified native
//   idle). The 30 s freshness also bounds each event's *total* age at
//   delivery (a late pass cannot stretch it). Missing, unknown, stale,
//   paused or backfilling data is `neutral`, never success, idle or finished.
// - `Pet3DCueArbiter`: one bounded cue at a time by priority; no backlog,
//   preempted or refused cues are dropped, never replayed.
// - `Pet3DProximityReducer`: 24 pt enter / 48 pt exit hysteresis between the
//   two pets' screen rectangles, one encounter per entry, 10 s cooldown.
// - `Pet3DKeyboardPulseReducer`: a *new* key-down, inferred only from a
//   meaningful decrease of the elapsed value correlated with the monotonic
//   clock → at most one boolean pulse per 5 s, never a key, text or time.
// - `Pet3DBridgeGate`: per-channel coalescing of native → page commands with
//   revisions (one outstanding call per channel; a call that times out
//   retires the gate and closes the surface); timed commands carry an
//   immutable absolute deadline and reach the page with only their
//   remaining life and that deadline; stale acknowledgements are ignored.
//
// Nothing here is persisted or logged, and no session, agent, prompt or
// file identity reaches the page: only the fixed tokens below.

/// Continuous posture of the 3D pet (fixed page tokens).
enum Pet3DPose: String, CaseIterable, Equatable, Sendable {
    /// No verified current fact (also: missing, unknown, stale, paused,
    /// backfilling or log-expired data). Ambient life only.
    case neutral
    /// Confirmed ongoing work (root or other sub-agent types).
    case work
    /// A confirmed working review-type sub-agent (`PetAgentRole.review`).
    case review
    /// A confirmed working plan/test-type sub-agent (`PetAgentRole.planTest`).
    case planTest = "plan_test"
    /// An explicit open `ask_user` question reported by a fresh native feed.
    case input
    /// A verified native idle only (never inferred from silence; not success).
    case idle
}

/// Short, bounded one-shot cues (fixed page tokens).
enum Pet3DCue: String, CaseIterable, Equatable, Sendable {
    /// A confirmed live session opening.
    case greet
    /// Live work started, or added alongside other work.
    case perk
    /// A live sub-agent became active (any agent-type category).
    case look
    /// An explicitly reported sub-agent completion, only with the user's
    /// completion-reaction opt-in (never a whole-session success).
    case nod
    /// Proximity greeting toward the desktop pet on the left (calmer).
    case waveBow = "wave_bow"
    /// Proximity greeting toward the desktop pet on the right (livelier).
    case waveBounce = "wave_bounce"

    /// No cue lasts longer (the page clamps to the same bound).
    static let maxDuration: TimeInterval = 2

    var duration: TimeInterval {
        let seconds: TimeInterval
        switch self {
        case .greet: seconds = 1.6
        case .perk: seconds = 1.2
        case .look: seconds = 1.4
        case .nod: seconds = 1.2
        case .waveBow, .waveBounce: seconds = 1.8
        }
        return min(seconds, Self.maxDuration)
    }
}

/// Interruption order (higher wins). Lifecycle and Reduce Motion are
/// enforced by the director (they stop everything below them); manual
/// pointer input cancels every non-manual cue.
enum Pet3DCuePriority: Int, Comparable, CaseIterable, Sendable {
    case ambient = 0
    case keyboard
    case proximity
    case watcher
    case manual
    case lifecycle

    static func < (lhs: Pet3DCuePriority, rhs: Pet3DCuePriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The only reaction commands the native side sends to the page.
enum Pet3DBridgeCommand: Equatable, Sendable {
    case setPose(Pet3DPose)
    /// Nil cancels the current cue.
    case playCue(Pet3DCue?)
    /// True: one brief "a key was pressed" twitch. False: clear it.
    case setActivityPulse(Bool)

    /// Coalescing lanes (latest wins within one lane).
    enum Channel: Int, CaseIterable, Hashable, Sendable {
        case pose
        case cue
        case pulse
    }

    var channel: Channel {
        switch self {
        case .setPose: return .pose
        case .playCue: return .cue
        case .setActivityPulse: return .pulse
        }
    }

    /// Fixed page function name (`window.pet3dNative[function]`).
    var function: String {
        switch self {
        case .setPose: return "setPose"
        case .playCue: return "playCue"
        case .setActivityPulse: return "setActivityPulse"
        }
    }

    /// A repeated state need not be re-sent (cues and pulses always are).
    var coalescesDuplicates: Bool { channel == .pose }

    /// Page life of the one-shot pulse (the page's `PULSE_SECONDS`).
    static let pulseLifetime: TimeInterval = 0.8

    /// Bounded life of a timed command (a cue, a pulse on); nil for states
    /// and clears. Its deadline is fixed when it is submitted to the bridge.
    var lifetime: TimeInterval? {
        switch self {
        case .playCue(let cue?): return cue.duration
        case .setActivityPulse(true): return Self.pulseLifetime
        case .setPose, .playCue(nil), .setActivityPulse(false): return nil
        }
    }

    /// Cancels the cue or ends the pulse.
    var isClear: Bool { self == .playCue(nil) || self == .setActivityPulse(false) }

    /// Structured arguments: fixed enum tokens, a boolean, the revision and,
    /// for a timed command (a cue, a pulse on), its life in milliseconds
    /// (`b`: what is left at the actual send, `remaining`, never more than
    /// its own lifetime) and the same deadline on the wall clock (`exp`:
    /// milliseconds since 1970, `wallClock` + life), so the page drops it on
    /// receipt once expired and otherwise fixes its end once, at the earlier
    /// of the two. 0 otherwise, and 0/0 (dropped by the page) for malformed
    /// or out-of-range times. For the keyboard pulse these are only the
    /// bridge deadline of its own fixed life (from the native send), never a
    /// key, key-press time or elapsed value.
    func arguments(
        revision: Int, remaining: TimeInterval? = nil, wallClock: TimeInterval = Date().timeIntervalSince1970
    ) -> [String: Any] {
        switch self {
        case .setPose(let pose):
            return ["fn": function, "a": pose.rawValue, "b": 0, "rev": revision, "exp": 0]
        case .playCue(let cue):
            let timed = timing(remaining: remaining, wallClock: wallClock)
            return [
                "fn": function, "a": cue?.rawValue ?? "none", "b": timed.life, "rev": revision, "exp": timed.deadline,
            ]
        case .setActivityPulse(let on):
            let timed = timing(remaining: remaining, wallClock: wallClock)
            return ["fn": function, "a": on, "b": timed.life, "rev": revision, "exp": timed.deadline]
        }
    }

    /// Largest integer the page represents exactly (`Number.MAX_SAFE_INTEGER`).
    private static let maxPageInteger: Double = 9_007_199_254_740_991

    /// Life and wall-clock deadline (ms) of a timed command; (0, 0) for
    /// states, clears and malformed inputs (non-finite or out of the page's
    /// exact integer range: never a trap, never a far-future deadline).
    private func timing(remaining: TimeInterval?, wallClock: TimeInterval) -> (life: Int, deadline: Int) {
        guard let lifetime else { return (0, 0) }
        let seconds = min(max(remaining ?? lifetime, 0), lifetime)
        guard seconds.isFinite, wallClock.isFinite else { return (0, 0) }
        let life = (seconds * 1000).rounded(.down)
        let deadline = ((wallClock + seconds) * 1000).rounded(.down)
        guard deadline.isFinite, deadline.magnitude <= Self.maxPageInteger else { return (0, 0) }
        return (Int(life), Int(deadline))
    }
}

// MARK: - Verified watcher facts

/// The user's existing pet settings the reactions honour (read live).
struct Pet3DWatcherSettings: Equatable, Sendable {
    /// Sub-agent completion reactions opt-in (off by default).
    var completionReactions: Bool
    /// Evidence window in seconds (`PetEvidenceWindow`).
    var evidenceWindow: TimeInterval
    /// Collector poll interval (for the stale threshold).
    var pollIntervalSeconds: Int

    static let standard = Pet3DWatcherSettings(
        completionReactions: false, evidenceWindow: PetEvidenceWindow.standard.seconds,
        pollIntervalSeconds: MonitorSettings.defaultPollIntervalSeconds
    )
}

/// Current pose plus when it must be re-evaluated (evidence window end or
/// the snapshot turning stale), even if no new snapshot arrives.
struct Pet3DPoseDecision: Equatable, Sendable {
    let pose: Pet3DPose
    let recheckAt: Date?
}

/// Verified Copilot facts → 3D pose and cue. Memory only.
struct Pet3DWatcherReducer: Sendable {
    /// A snapshot delivered this late (vs. its own pass time) is not live.
    static let maxDeliveryAge: TimeInterval = PetTransitionDetector.freshness
    /// Tolerated clock skew between pass time and the delivery clock.
    static let maxDeliverySkew: TimeInterval = 5

    private var detector = PetTransitionDetector()

    init() {}

    /// Starts over (3D shown, resumed, species changed): `snapshot`, if any,
    /// becomes the baseline, so nothing already in it reacts. Without one,
    /// the next snapshot is the baseline.
    mutating func rebaseline(_ snapshot: PetExpressionSnapshot?, settings: Pet3DWatcherSettings) {
        detector = PetTransitionDetector()
        if let snapshot { _ = detector.observeBatch(snapshot, completionReactions: settings.completionReactions) }
    }

    /// Folds a snapshot into the baseline without reacting (it was emitted
    /// before the current activation): its events can never cue later.
    mutating func absorb(_ snapshot: PetExpressionSnapshot, settings: Pet3DWatcherSettings) {
        _ = detector.observeBatch(snapshot, completionReactions: settings.completionReactions)
    }

    /// Consumes one snapshot batch and returns at most one cue: the most
    /// significant accepted, whitelisted event (`mostSignificantEvent`)
    /// that is still live at delivery. A baseline, paused, backfilling,
    /// stale or late batch gives none.
    mutating func cue(for snapshot: PetExpressionSnapshot, settings: Pet3DWatcherSettings, now: Date) -> Pet3DCue? {
        let batch = detector.observeBatch(snapshot, completionReactions: settings.completionReactions)
        guard !batch.accepted.isEmpty else { return nil }
        let delivery = now.timeIntervalSince(snapshot.generatedAt)
        guard delivery >= -Self.maxDeliverySkew, delivery <= Self.maxDeliveryAge else { return nil }
        guard !Self.isHealthRow(snapshot, settings: settings, now: now) else { return nil }
        // The detector bounds each event's age at the pass time only; a pass
        // delivered late adds to it. Bound the *total* age at delivery, from
        // the event's own authoritative time, by the same freshness.
        let live = batch.accepted.filter { Self.isLive($0, now: now) }
        guard let event = PetTransitionDetector.mostSignificantEvent(live) else { return nil }
        return Self.cue(for: event, completionReactions: settings.completionReactions)
    }

    /// Total age at delivery (`now - event.at`) within the detector's
    /// freshness, tolerating only the delivery clock skew.
    static func isLive(_ event: PetLiveEvent, now: Date) -> Bool {
        let age = now.timeIntervalSince(event.at)
        return age >= -maxDeliverySkew && age <= PetTransitionDetector.freshness
    }

    /// Whitelist of live categories (no identity is read).
    static func cue(for event: PetLiveEvent, completionReactions: Bool) -> Pet3DCue? {
        switch event.kind {
        case .sessionOpened: return .greet
        case .workStarted, .workAdded: return .perk
        case .subagentActive: return .look
        case .subagentCompleted: return completionReactions ? .nod : nil
        }
    }

    /// Startup, paused or stale watcher (the resolver's health rows).
    static func isHealthRow(_ snapshot: PetExpressionSnapshot, settings: Pet3DWatcherSettings, now: Date) -> Bool {
        PetActivityResolver.resolve(
            frame: snapshot.frame, generatedAt: snapshot.generatedAt,
            pollIntervalSeconds: settings.pollIntervalSeconds, now: now,
            acknowledgesCompletions: false, evidenceWindow: window(settings)
        ).isHealth
    }

    /// The pose for the latest snapshot, by the resolver's own order:
    /// health rows → neutral; open question → input; confirmed work →
    /// review, plan/test or work (leading pose); verified native idle →
    /// idle; anything else (opened, unconfirmed, unknown, expired, closed,
    /// no data, backfill) → neutral.
    static func pose(
        snapshot: PetExpressionSnapshot?, settings: Pet3DWatcherSettings, now: Date
    ) -> Pet3DPoseDecision {
        guard let snapshot, !snapshot.backfillInProgress else { return Pet3DPoseDecision(pose: .neutral, recheckAt: nil) }
        let window = window(settings)
        let presentation = PetActivityResolver.resolve(
            frame: snapshot.frame, generatedAt: snapshot.generatedAt,
            pollIntervalSeconds: settings.pollIntervalSeconds, now: now,
            acknowledgesCompletions: false, evidenceWindow: window
        )
        guard !presentation.isHealth else { return Pet3DPoseDecision(pose: .neutral, recheckAt: nil) }
        let staleAt = snapshot.generatedAt.addingTimeInterval(
            PetActivityResolver.staleAfter(pollIntervalSeconds: settings.pollIntervalSeconds) + 0.5
        )
        if presentation.isActivity {
            let summary = snapshot.frame.summary(now: now, freshness: window)
            let pose: Pet3DPose
            if summary.count(.inputRequested) > 0 {
                pose = .input
            } else {
                switch summary.leadingPose {
                case .some(.review): pose = .review
                case .some(.planTest): pose = .planTest
                case .some(.work), .none: pose = .work
                }
            }
            let recheck = [presentation.confirmedUntil, staleAt].compactMap { $0 }.min()
            return Pet3DPoseDecision(pose: pose, recheckAt: recheck)
        }
        if presentation.restReason == .copilotIdle {
            return Pet3DPoseDecision(pose: .idle, recheckAt: staleAt)
        }
        return Pet3DPoseDecision(pose: .neutral, recheckAt: nil)
    }

    private static func window(_ settings: Pet3DWatcherSettings) -> TimeInterval? {
        settings.evidenceWindow.isFinite && settings.evidenceWindow > 0 ? settings.evidenceWindow : nil
    }
}

// MARK: - Cue arbitration

/// One cue at a time. A cue of lower priority than the playing one is
/// dropped (never queued); an equal or higher one replaces it. Every cue
/// ends by `Pet3DCue.maxDuration`. Times are monotonic seconds.
struct Pet3DCueArbiter: Equatable, Sendable {
    struct Playing: Equatable, Sendable {
        let cue: Pet3DCue
        let priority: Pet3DCuePriority
        let serial: Int
        let endsAt: TimeInterval
    }

    private(set) var playing: Playing?
    private(set) var serial = 0

    init() {}

    /// The started cue, or nil if a higher-priority cue is playing.
    mutating func offer(_ cue: Pet3DCue, priority: Pet3DCuePriority, now: TimeInterval) -> Playing? {
        expire(now: now)
        if let current = playing, current.priority > priority { return nil }
        serial &+= 1
        let started = Playing(cue: cue, priority: priority, serial: serial, endsAt: now + cue.duration)
        playing = started
        return started
    }

    mutating func expire(now: TimeInterval) {
        if let current = playing, now >= current.endsAt { playing = nil }
    }

    /// Ends the cue started as `serial` (its own expiry); later cues stay.
    @discardableResult
    mutating func finish(serial: Int) -> Bool {
        guard playing?.serial == serial else { return false }
        playing = nil
        return true
    }

    /// Cancels the playing cue if `matching` accepts its priority. True if
    /// one was cancelled (the page must then be told).
    @discardableResult
    mutating func cancel(where matching: (Pet3DCuePriority) -> Bool = { _ in true }) -> Bool {
        guard let current = playing, matching(current.priority) else { return false }
        playing = nil
        return true
    }

    /// Whether a cue at or above `priority` plays at `now`.
    func isBusy(atOrAbove priority: Pet3DCuePriority, now: TimeInterval) -> Bool {
        guard let current = playing, now < current.endsAt else { return false }
        return current.priority >= priority
    }

    mutating func reset() {
        playing = nil
    }
}

// MARK: - Proximity

/// A pet window's live screen rectangle (AppKit global points) and the
/// display it is actually on.
struct Pet3DScreenPlacement: Equatable, Sendable {
    let frame: CGRect
    let displayID: CGDirectDisplayID?
}

/// Distance between the two pets' rectangles (0 when they touch or overlap,
/// never centre distance) with hysteresis: enter at ≤ 24 pt, leave only
/// beyond 48 pt. One encounter per entry and at most one per 10 s. The
/// first sample after a rebaseline (shown, resumed, peer reappeared) only
/// records whether they are already together: no greeting for that.
struct Pet3DProximityReducer: Equatable, Sendable {
    static let enterDistance: CGFloat = 24
    static let exitDistance: CGFloat = 48
    static let cooldown: TimeInterval = 10
    /// Sampling period while both pets are shown on screen.
    static let sampleInterval: TimeInterval = 0.25

    enum Event: Equatable, Sendable {
        /// A new entry: greet toward the desktop pet with this cue.
        case encounter(Pet3DCue)
        /// Left the encounter (past the exit distance) or became ineligible.
        case separated
    }

    /// Nil: no baseline yet.
    private(set) var inside: Bool?
    /// Monotonic time of the last encounter (cooldown only).
    private(set) var lastEncounterAt: TimeInterval?

    init() {}

    mutating func rebaseline() {
        inside = nil
    }

    mutating func sample(own: Pet3DScreenPlacement?, peer: Pet3DScreenPlacement?, now: TimeInterval) -> Event? {
        guard let own, let peer, Self.eligible(own, peer) else {
            let wasInside = inside == true
            inside = nil
            return wasInside ? .separated : nil
        }
        let distance = Self.distance(own.frame, peer.frame)
        guard let previous = inside else {
            inside = distance <= Self.enterDistance
            return nil
        }
        if previous {
            guard distance > Self.exitDistance else { return nil }
            inside = false
            return .separated
        }
        guard distance <= Self.enterDistance else { return nil }
        inside = true
        // The entry is consumed even inside the cooldown (one per entry).
        if let last = lastEncounterAt, now >= last, now - last < Self.cooldown { return nil }
        lastEncounterAt = now
        return .encounter(peer.frame.midX >= own.frame.midX ? .waveBounce : .waveBow)
    }

    /// Same actual display, finite non-empty rectangles.
    static func eligible(_ own: Pet3DScreenPlacement, _ peer: Pet3DScreenPlacement) -> Bool {
        guard let ownDisplay = own.displayID, ownDisplay == peer.displayID else { return false }
        return [own.frame, peer.frame].allSatisfy { rect in
            [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) && rect.width > 0 && rect.height > 0
        }
    }

    /// Gap between two rectangles (0 if they touch or overlap).
    static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let dx = max(0, max(a.minX - b.maxX, b.minX - a.maxX))
        let dy = max(0, max(a.minY - b.maxY, b.minY - a.maxY))
        return hypot(dx, dy)
    }
}

// MARK: - Coarse keyboard activity

/// Turns "seconds since the last key-down anywhere in this login session"
/// (`CGEventSource.secondsSinceLastEventType`) into at most one boolean pulse
/// per `minimumPulseSpacing`.
///
/// Without input that value grows with time, so between two samples `delta`
/// apart it is predicted to be `previous + delta`. A *new* key-down is
/// inferred only when all of these hold:
/// - there is a baseline from a previous sample (the first sample after an
///   opt-in, resume or rebaseline only records one) taken `0 < delta ≤
///   maximumSampleGap` earlier (a late sample rebaselines: no catch-up);
/// - the value is consistent with the monotonic clock (not above the
///   prediction by more than `tolerance`);
/// - it actually *decreased* by more than `tolerance` (so a frozen, equal,
///   slowly increasing or slightly noisy value never qualifies, and poll
///   jitter, which only changes `delta`, cannot create one);
/// - and it is below `delta` (the key went down after the previous sample).
/// Continuous typing may be missed (fail closed); nothing ever catches up.
///
/// Privacy: only this reducer holds the previous elapsed value, in memory,
/// replaced by every sample and cleared on rebaseline/stop/unavailable. It
/// never leaves the reducer: no key, character, count, elapsed value or
/// event time is logged, stored, published or sent; only the pulse is.
struct Pet3DKeyboardPulseReducer: Equatable, Sendable {
    static let sampleInterval: TimeInterval = 1
    static let minimumPulseSpacing: TimeInterval = 5
    /// Longer gaps between samples rebaseline instead of reporting.
    static let maximumSampleGap: TimeInterval = 2.5
    /// Decreases and clock deviations up to this are quantization or noise.
    static let tolerance: TimeInterval = 0.05

    enum Outcome: Equatable, Sendable {
        case pulse
        case quiet
        /// No finite, non-negative value: the source is unavailable (stop).
        case unavailable
    }

    private(set) var lastSampleAt: TimeInterval?
    /// Previous sample's elapsed value (see "Privacy" above).
    private var previousElapsed: Double?
    private(set) var lastPulseAt: TimeInterval?

    init() {}

    /// Whether the next valid sample can be compared with a baseline.
    var hasBaseline: Bool { lastSampleAt != nil && previousElapsed != nil }

    mutating func rebaseline() {
        lastSampleAt = nil
        previousElapsed = nil
    }

    mutating func observe(secondsSinceLastKeyDown elapsed: Double?, at now: TimeInterval) -> Outcome {
        guard let elapsed, elapsed.isFinite, elapsed >= 0, now.isFinite else {
            rebaseline()
            return .unavailable
        }
        let previousAt = lastSampleAt
        let previous = previousElapsed
        lastSampleAt = now
        previousElapsed = elapsed
        guard let previousAt, let previous, now > previousAt, now - previousAt <= Self.maximumSampleGap
        else { return .quiet }
        let delta = now - previousAt
        // Correlated with the monotonic clock (never faster than time).
        guard elapsed <= previous + delta + Self.tolerance else { return .quiet }
        // A meaningful decrease, to a key-down after the previous sample.
        guard elapsed + Self.tolerance < previous, elapsed < delta else { return .quiet }
        if let last = lastPulseAt, now >= last, now - last < Self.minimumPulseSpacing { return .quiet }
        lastPulseAt = now
        return .pulse
    }
}

// MARK: - Bridge coalescing

/// Per-channel delivery of native → page commands.
///
/// - At most ONE call per channel is ever outstanding (so at most three in
///   all); newer commands meanwhile replace the pending one (latest wins, no
///   backlog). Each dispatch gets a new revision (the page drops anything
///   not newer than what it applied); an acknowledgement for any other
///   revision is ignored.
/// - Timed commands (a cue, a pulse on) get an absolute native deadline when
///   submitted (monotonic `now` + their lifetime), immutable from then on. A
///   pending one released at or after it is dropped, as is one whose
///   deadline passes before the actual send (`Dispatch.arguments(now:
///   wallClock:)` is then nil). One sent earlier carries only its
///   *remaining* life and that deadline (no key or key-press time: for the
///   pulse, only the bridge deadline of its own fixed life); the page drops
///   it on receipt once expired and otherwise fixes its end once, at the
///   earlier of the two, so nothing starts or plays past it however late it
///   arrives, however long the page thread stalls.
/// - A clear (cancel the cue / end the pulse) never waits behind an
///   in-flight clear or state once every timed command dispatched on its
///   lane is past its deadline: the page already ended those itself, so the
///   clear only drops the pending command. It always waits behind an
///   unacknowledged timed call (the page may still start it before its
///   deadline) and is always released after a timed call the page reports
///   as applied: an acknowledgement never settles its own lane.
/// - WebKit cannot cancel `callAsyncJavaScript`. A call unacknowledged for
///   `acknowledgementTimeout` therefore *retires* the gate (`isRetired`, also
///   when its acknowledgement finally arrives that late): every lane is
///   dropped, nothing is ever dispatched or released again and all later
///   acknowledgements are ignored. The surface then closes; only a retry
///   (a new web view with a new gate) sends reactions again.
struct Pet3DBridgeGate: Sendable {
    static let acknowledgementTimeout: CFTimeInterval = 2

    struct Dispatch: Equatable, Sendable {
        let command: Pet3DBridgeCommand
        let revision: Int
        /// Absolute native (monotonic) deadline of a timed command, fixed
        /// when it was submitted; nil for states and clears.
        let expiresAt: CFTimeInterval?

        init(command: Pet3DBridgeCommand, revision: Int, expiresAt: CFTimeInterval? = nil) {
            self.command = command
            self.revision = revision
            self.expiresAt = expiresAt
        }

        /// The structured page arguments for a send at monotonic `now` (wall
        /// clock `wallClock`, seconds since 1970): a timed command carries
        /// only the life left *now*, or is nil once its deadline has passed
        /// (it must not be sent at all). A non-finite `now` or deadline fails
        /// closed: a timed command is then never sent.
        func arguments(now: CFTimeInterval, wallClock: TimeInterval) -> [String: Any]? {
            guard let expiresAt else { return command.arguments(revision: revision) }
            guard now.isFinite, expiresAt.isFinite else { return nil }
            let left = expiresAt - now
            guard left.isFinite, left > 0 else { return nil }
            return command.arguments(revision: revision, remaining: left, wallClock: wallClock)
        }
    }

    private struct Lane: Sendable {
        var inFlight: Dispatch?
        var sentAt: CFTimeInterval = 0
        var pending: Pet3DBridgeCommand?
        /// Deadline of a pending timed command (nil: none).
        var pendingExpiresAt: CFTimeInterval?
        var lastSent: Pet3DBridgeCommand?
        /// Latest deadline of any timed command dispatched on this lane:
        /// from then on the page shows nothing timed from it.
        var timedUntil: CFTimeInterval?
    }

    private(set) var revision = 0
    /// Final for this gate: a call outlived `acknowledgementTimeout`.
    private(set) var isRetired = false
    private var lanes: [Pet3DBridgeCommand.Channel: Lane] = [:]

    init() {}

    /// The dispatch to send now, or nil (pending behind the in-flight call,
    /// an unchanged state, a redundant clear, or a retired gate). Finding an
    /// in-flight call past its timeout retires the gate.
    mutating func submit(_ command: Pet3DBridgeCommand, now: CFTimeInterval) -> Dispatch? {
        guard !isRetired else { return nil }
        var lane = lanes[command.channel] ?? Lane()
        let expiresAt = command.lifetime.map { now + $0 }
        if lane.inFlight != nil {
            if Self.stalled(lane, now: now) {
                retire()
                return nil
            }
            // An unacknowledged timed call may still start on the page (up
            // to its deadline), so a clear always waits behind it.
            if command.isClear, lane.inFlight?.expiresAt == nil, Self.settled(lane, now: now) {
                lane.pending = nil
                lane.pendingExpiresAt = nil
            } else {
                lane.pending = command
                lane.pendingExpiresAt = expiresAt
            }
            lanes[command.channel] = lane
            return nil
        }
        let sent = dispatch(command, expiresAt: expiresAt, lane: &lane, now: now)
        lanes[command.channel] = lane
        return sent
    }

    /// Releases the lane for exactly the in-flight revision and returns its
    /// pending command, if still alive at `now` (the release's actual time).
    /// Stale acknowledgements return nil; one arriving after the timeout
    /// retires the gate instead.
    mutating func acknowledge(_ sent: Dispatch, applied: Bool, now: CFTimeInterval) -> Dispatch? {
        guard !isRetired else { return nil }
        let channel = sent.command.channel
        guard var lane = lanes[channel], lane.inFlight?.revision == sent.revision else { return nil }
        if Self.stalled(lane, now: now) {
            retire()
            return nil
        }
        lane.inFlight = nil
        // Unknown page state: an identical state may be sent again.
        if !applied { lane.lastSent = nil }
        let next = lane.pending
        let expiresAt = lane.pendingExpiresAt
        lane.pending = nil
        lane.pendingExpiresAt = nil
        // A timed call the page reports as applied is ended explicitly by a
        // waiting clear, even past its deadline: its acknowledgement never
        // settles the lane by itself (the page's own end is not trusted
        // alone). Otherwise a clear is dropped once the lane is settled.
        let appliedTimed = applied && sent.expiresAt != nil
        var released: Dispatch?
        if let next, !(next.isClear && !appliedTimed && Self.settled(lane, now: now)) {
            released = dispatch(next, expiresAt: expiresAt, lane: &lane, now: now)
        }
        lanes[channel] = lane
        return released
    }

    /// Retires the gate if any outstanding call has passed its timeout.
    /// True only when this call retired it.
    @discardableResult
    mutating func retireIfStalled(now: CFTimeInterval) -> Bool {
        guard !isRetired, lanes.values.contains(where: { $0.inFlight != nil && Self.stalled($0, now: now) })
        else { return false }
        retire()
        return true
    }

    /// Earliest timeout of an outstanding call (nil: none, or retired).
    var nextExpiry: CFTimeInterval? {
        guard !isRetired else { return nil }
        return lanes.values.filter { $0.inFlight != nil }.map { $0.sentAt + Self.acknowledgementTimeout }.min()
    }

    /// Calls currently outstanding (≤ one per channel; 0 once retired).
    var outstandingCount: Int { lanes.values.filter { $0.inFlight != nil }.count }

    /// The call outstanding on `channel`, if any.
    func inFlight(on channel: Pet3DBridgeCommand.Channel) -> Dispatch? { lanes[channel]?.inFlight }

    /// The command waiting on `channel`, if any.
    func pending(on channel: Pet3DBridgeCommand.Channel) -> Pet3DBridgeCommand? { lanes[channel]?.pending }

    /// Drops every lane (surface closed). A retired gate stays retired.
    mutating func reset() {
        lanes.removeAll()
    }

    private mutating func retire() {
        isRetired = true
        lanes.removeAll()
    }

    private mutating func dispatch(
        _ command: Pet3DBridgeCommand, expiresAt: CFTimeInterval?, lane: inout Lane, now: CFTimeInterval
    ) -> Dispatch? {
        if command.coalescesDuplicates, lane.lastSent == command { return nil }
        // Released at or after its own deadline: dropped, never started late.
        if let expiresAt, !(now < expiresAt) { return nil }
        revision &+= 1
        let sent = Dispatch(command: command, revision: revision, expiresAt: expiresAt)
        lane.inFlight = sent
        lane.sentAt = now
        lane.lastSent = command
        if let expiresAt { lane.timedUntil = max(lane.timedUntil ?? expiresAt, expiresAt) }
        return sent
    }

    /// Nothing timed from this lane can still show on the page.
    private static func settled(_ lane: Lane, now: CFTimeInterval) -> Bool {
        guard let until = lane.timedUntil else { return true }
        return !(now < until)
    }

    private static func stalled(_ lane: Lane, now: CFTimeInterval) -> Bool {
        let age = now - lane.sentAt
        return !(age >= 0 && age < acknowledgementTimeout)
    }
}
