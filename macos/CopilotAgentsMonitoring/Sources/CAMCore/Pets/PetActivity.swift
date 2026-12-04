import Foundation

// Pet activity: a small, memory-only projection of session activity built
// from records the collector already reads and, optionally, from the
// bounded native observer feed (`PetNativeFeed.swift`). Nothing is
// persisted; no store schema change. It drives the pet animation only.
//
// Session log evidence (only `type`, the top-level `agentId`, `timestamp`
// and, for sub-agent starts, `data.toolCallId` presence plus an exact
// `data.agentName` comparison are read; no prompt, tool argument or result):
// - A root (no top-level `agentId`) `session.start` / `session.resume` is an
//   *opening*. `assistant.turn_start`, `tool.execution_start` or
//   `subagent.started` is *work* of its actor: the root, or the sub-agent
//   named by a well-formed top-level `agentId` (hashed per session at once,
//   `SessionEventAdapter.agentDigest`). A root `session.shutdown` is
//   *terminal*. A sub-agent's own `subagent.completed` / `subagent.failed`
//   ends that actor (never a success claim; never ends the root or other
//   actors). A sub-agent start's exact agent type (`PetAgentRole`) gives its
//   pose: review → Review, plan/test → Plan/Test, anything else → Work.
// - No session-log record verifies a root turn end or idle, so from logs
//   alone working stays working until 600 s pass without any validly dated
//   classified record (*inactivity expiry*, reported separately — never as
//   idle, finished or success); a sub-agent actor silent that long no
//   longer counts as working either.
// Native feed evidence (only when a fresh, validated feed matches a session
// under the approved root exactly; see `PetNativeFeed.swift`):
// - Root `assistant.idle` = *foreground idle*: it ends root work only;
//   other sessions and sub-agents keep their own state.
// - `session.idle` = *whole-session quiescence*: it ends root and every
//   sub-agent of that session as of its time.
// - `assistant.turn_end` is a model-turn end, not idle and not success; it
//   is not used. A later turn or tool start reopens work in every case.
// - *Input requested*: an explicit `ask_user` question (exact
//   `tool.execution_start` → `elicitation.requested` toolCallId join) that
//   the native observer has not seen closed by that same actor's exact
//   request completion/response or ask call end (or abandoned by a session
//   or sub-agent end/restart). Idle never closes it. Never inferred from
//   silence, roles, timeouts or tool starts alone, and never claimed
//   visible or answered.
// - Aborted idles are kept as such (never success). A stale, disconnected
//   or rejected feed contributes nothing: the session falls back to log
//   evidence, never to idle or finished.
// Evidence window (optional `freshness`, the app's 1/3/5-minute setting,
// `PetEvidenceWindow`): a working actor (root or sub-agent, per session)
// keeps its pose only while its own latest work record (turn or tool start,
// sub-agent start) is younger than the window, from either source. An open
// actor whose work is older is *unconfirmed* (`.unconfirmed`): never idle,
// finished or success (no idle was reported; a long silent task may still
// run). A connected feed's heartbeat is never work evidence. A verified
// native idle still ends that root/session at once, and any new work
// record makes it working again. The window is a freshness limit checked
// on the surfaces' existing refreshes, not a polling interval. An open
// `ask_user` question is an explicit state the fresh feed re-reports on
// every write, so it is not subject to the window (a stale feed drops it).
// Merging is by latest time per signal, so newer evidence of either source
// wins (old log work never overrides a newer native idle, and a newer log
// work record overrides an older native idle). Ties resolve toward the less
// active state. Timestamps must parse and be at most `maxFutureSkew` ahead
// of the pass; an undated root shutdown closes the session as of the
// latest classified record read before it. After an app restart only
// stored main-lifecycle times seed the projection; work is detected again
// only from newly read records (an earlier sub-agent's type is then
// unknown, shown as Work).

/// Record types per signal. Only `verified` is used in production.
public struct PetActivitySignals: Sendable, Equatable {
    public var rootOpeningTypes: Set<String>
    public var workTypes: Set<String>
    public var rootTurnEndTypes: Set<String>
    public var rootShutdownTypes: Set<String>
    /// A sub-agent's own end (its top-level `agentId`); ends that actor only.
    public var childEndTypes: Set<String>

    public init(
        rootOpeningTypes: Set<String>, workTypes: Set<String>, rootTurnEndTypes: Set<String>,
        rootShutdownTypes: Set<String>, childEndTypes: Set<String> = []
    ) {
        self.rootOpeningTypes = rootOpeningTypes
        self.workTypes = workTypes
        self.rootTurnEndTypes = rootTurnEndTypes
        self.rootShutdownTypes = rootShutdownTypes
        self.childEndTypes = childEndTypes
    }

    /// No session-log root turn-end/idle type is verified (see file comment).
    public static let verified = PetActivitySignals(
        rootOpeningTypes: ["session.start", "session.resume"],
        workTypes: ["assistant.turn_start", "tool.execution_start", "subagent.started"],
        rootTurnEndTypes: [],
        rootShutdownTypes: ["session.shutdown"],
        childEndTypes: ["subagent.completed", "subagent.failed"]
    )
}

/// Where the shown Copilot state comes from (labels, never colour alone).
public enum PetActivityProvenance: String, Sendable, Equatable, CaseIterable {
    /// A fresh native observer feed matched this session exactly.
    case nativeLive = "native"
    /// Session log files only (no verified idle; 10-minute expiry).
    case sessionLog = "log"

    public var label: String {
        switch self {
        case .nativeLive: return "Live (native feed)"
        case .sessionLog: return "Session log"
        }
    }
}

/// Latest dated marks of one sub-agent actor (anonymous outside the collector).
public struct PetChildActorMarks: Sendable, Equatable {
    /// Exact agent-type category from its start (`other` when unknown).
    public var role: PetAgentRole
    public var work: Date?
    public var end: Date?

    public init(role: PetAgentRole = .other, work: Date? = nil, end: Date? = nil) {
        self.role = role
        self.work = work
        self.end = end
    }

    var newest: Date? { PetSessionActivityMarks.later(work, end) }

    /// Later marks win; a known type is never replaced by `other`.
    mutating func merge(_ other: PetChildActorMarks) {
        if other.role != .other { role = other.role }
        work = PetSessionActivityMarks.later(work, other.work)
        end = PetSessionActivityMarks.later(end, other.end)
    }
}

/// Latest validly dated time per signal for one session.
public struct PetSessionActivityMarks: Sendable, Equatable {
    public var rootOpening: Date?
    public var rootWork: Date?
    /// Latest sub-agent work of any actor (aggregate; counts as untracked
    /// work only while no individual actor is tracked).
    public var childWork: Date?
    /// Root foreground idle (native `assistant.idle`; no log type).
    public var rootTurnEnd: Date?
    public var rootShutdown: Date?
    /// Latest validly dated classified record (root or sub-agent).
    public var latestEvent: Date?
    /// Whole-session quiescence (native `session.idle`).
    public var sessionIdle: Date?
    /// The latest native idle was aborted/interrupted (never success).
    public var idleAborted: Bool
    /// Open explicit `ask_user` question since (native, fresh feed only).
    public var inputRequested: Date?
    /// A fresh native feed matched this session.
    public var nativeLive: Bool
    /// That feed itself observed root lifecycle evidence (an opening, work
    /// or an idle) since it joined: only then does it replace the log-only
    /// inactivity expiry (a feed that joined after the last idle knows
    /// nothing about earlier work).
    public var nativeObservedRoot: Bool
    /// Individual sub-agent actors by exact per-session digest (collector
    /// only; frames carry ordinal keys).
    var children: [String: PetChildActorMarks]

    public init(
        rootOpening: Date? = nil, rootWork: Date? = nil, childWork: Date? = nil,
        rootTurnEnd: Date? = nil, rootShutdown: Date? = nil, latestEvent: Date? = nil,
        sessionIdle: Date? = nil, idleAborted: Bool = false, inputRequested: Date? = nil,
        nativeLive: Bool = false, nativeObservedRoot: Bool = false, childActors: [PetChildActorMarks] = []
    ) {
        self.rootOpening = rootOpening
        self.rootWork = rootWork
        self.childWork = childWork
        self.rootTurnEnd = rootTurnEnd
        self.rootShutdown = rootShutdown
        self.latestEvent = latestEvent
        self.sessionIdle = sessionIdle
        self.idleAborted = idleAborted
        self.inputRequested = inputRequested
        self.nativeLive = nativeLive
        self.nativeObservedRoot = nativeObservedRoot
        var keyed: [String: PetChildActorMarks] = [:]
        for (index, actor) in childActors.enumerated() { keyed[String(index)] = actor }
        self.children = keyed
    }

    public static let inactivityExpiry: TimeInterval = 600
    /// Tracked sub-agent actors per session (most recent kept).
    public static let maxChildActors = 32

    /// Anonymous sub-agent actors, most recent first.
    public var childActors: [PetChildActorMarks] {
        children.sorted { lhs, rhs in
            let l = lhs.value.newest ?? .distantPast, r = rhs.value.newest ?? .distantPast
            return l != r ? l > r : lhs.key < rhs.key
        }.map(\.value)
    }

    mutating func merge(_ other: PetSessionActivityMarks) {
        rootOpening = Self.later(rootOpening, other.rootOpening)
        rootWork = Self.later(rootWork, other.rootWork)
        childWork = Self.later(childWork, other.childWork)
        rootTurnEnd = Self.later(rootTurnEnd, other.rootTurnEnd)
        rootShutdown = Self.later(rootShutdown, other.rootShutdown)
        latestEvent = Self.later(latestEvent, other.latestEvent)
        sessionIdle = Self.later(sessionIdle, other.sessionIdle)
        for (key, actor) in other.children { mergeChild(key, actor) }
    }

    mutating func mergeChild(_ key: String, _ actor: PetChildActorMarks) {
        if var existing = children[key] {
            existing.merge(actor)
            children[key] = existing
        } else {
            children[key] = actor
        }
        guard children.count > Self.maxChildActors else { return }
        let keep = children.sorted { lhs, rhs in
            let l = lhs.value.newest ?? .distantPast, r = rhs.value.newest ?? .distantPast
            return l != r ? l > r : lhs.key < rhs.key
        }.prefix(Self.maxChildActors)
        children = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    /// Most recent of all marks (retention/eviction order).
    var newest: Date? {
        ([rootOpening, rootWork, childWork, rootTurnEnd, rootShutdown, latestEvent, sessionIdle, inputRequested]
            + children.values.map(\.newest)).compactMap { $0 }.max()
    }

    static func later(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (l?, r?): return max(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }

    /// Deterministic state at `now` (see file comment).
    public func state(
        now: Date, expiry: TimeInterval = inactivityExpiry, freshness: TimeInterval? = nil
    ) -> PetSessionActivityState {
        activity(now: now, expiry: expiry, freshness: freshness).state
    }

    /// State plus the poses of every currently working actor. `freshness`
    /// (nil: none) is the evidence window: an open actor whose latest work
    /// record is at least that old is unconfirmed, not working (see the file
    /// comment).
    public func activity(
        now: Date, expiry: TimeInterval = inactivityExpiry, freshness: TimeInterval? = nil
    ) -> PetSessionActivity {
        if let shutdown = rootShutdown {
            guard let reopen = Self.later(rootOpening, rootWork), reopen > shutdown else {
                return PetSessionActivity(state: .closed)
            }
        }
        func afterFloor(_ date: Date?) -> Date? {
            guard let date else { return nil }
            if let floor = rootShutdown, date <= floor { return nil }
            return date
        }
        // Only a fresh native feed can report an open question.
        if nativeLive, afterFloor(inputRequested) != nil {
            return PetSessionActivity(state: .inputRequested)
        }
        // Actor ends are not activity: they never extend the expiry.
        let latest = ([latestEvent, rootOpening, rootWork, childWork, rootTurnEnd, sessionIdle]
            + children.values.map(\.work)).compactMap(afterFloor).max()
        guard let latest else { return PetSessionActivity(state: .unknown) }
        // Log-only evidence expires once `expiry` (600 s) has fully elapsed:
        // never reported as idle. A fresh native feed that observed the
        // root knows the actual state.
        let nativeKnows = nativeLive && nativeObservedRoot
        if !nativeKnows, now.timeIntervalSince(latest) >= expiry { return PetSessionActivity(state: .expired) }
        let opening = afterFloor(rootOpening)
        let foregroundIdle = afterFloor(rootTurnEnd)
        let quiescent = afterFloor(sessionIdle)
        var poses: Set<PetActivityPose> = []
        // Open work older than the evidence window (per actor): unconfirmed.
        var unconfirmed = false
        var latestFreshWork: Date?
        var latestByPose: [PetActivityPose: Date] = [:]
        func confirm(_ work: Date, _ pose: PetActivityPose) {
            if let freshness, now.timeIntervalSince(work) >= freshness {
                unconfirmed = true
                return
            }
            poses.insert(pose)
            latestFreshWork = Self.later(latestFreshWork, work)
            // Per pose: the latest fresh record of any actor showing it.
            latestByPose[pose] = Self.later(latestByPose[pose], work)
        }
        let rootQuiet = [opening, foregroundIdle, quiescent].compactMap { $0 }.max() ?? .distantPast
        if let work = afterFloor(rootWork), work > rootQuiet { confirm(work, .work) }
        let childQuiet = [opening, quiescent].compactMap { $0 }.max() ?? .distantPast
        for actor in children.values {
            guard let work = afterFloor(actor.work), work > max(childQuiet, actor.end ?? .distantPast) else { continue }
            // Log-only: a sub-agent silent for `expiry` no longer counts
            // (unknown, never idle), even while other actors keep working.
            if !nativeKnows, now.timeIntervalSince(work) >= expiry { continue }
            confirm(work, PetActivityPose(role: actor.role))
        }
        if children.isEmpty, let work = afterFloor(childWork), work > childQuiet { confirm(work, .work) }
        if !poses.isEmpty {
            return PetSessionActivity(
                state: .working, poses: poses, latestWork: latestFreshWork, latestWorkByPose: latestByPose
            )
        }
        if unconfirmed { return PetSessionActivity(state: .unconfirmed) }
        if let idle = PetSessionActivityMarks.later(foregroundIdle, quiescent), idle >= (opening ?? .distantPast) {
            return PetSessionActivity(state: .idle, aborted: idleAborted)
        }
        if opening != nil { return PetSessionActivity(state: .opened) }
        return PetSessionActivity(state: .unknown)
    }
}

/// One session's state and the poses of its working actors.
public struct PetSessionActivity: Sendable, Equatable {
    public let state: PetSessionActivityState
    /// Non-empty only for `.working`.
    public let poses: Set<PetActivityPose>
    /// `.idle` from an aborted/interrupted loop (never success).
    public let aborted: Bool
    /// `.working` only: the latest work record within the evidence window
    /// (nil without a window or for other states).
    public let latestWork: Date?
    /// `.working` only: per pose, the latest work record within the window
    /// of the actors (root or sub-agents) showing it (empty without a window).
    public let latestWorkByPose: [PetActivityPose: Date]

    public init(
        state: PetSessionActivityState, poses: Set<PetActivityPose> = [], aborted: Bool = false,
        latestWork: Date? = nil, latestWorkByPose: [PetActivityPose: Date] = [:]
    ) {
        self.state = state
        self.poses = state == .working ? poses : []
        self.aborted = state == .idle && aborted
        self.latestWork = state == .working ? latestWork : nil
        self.latestWorkByPose = state == .working ? latestWorkByPose : [:]
    }
}

public enum PetSessionActivityState: String, Sendable, CaseIterable {
    /// An explicit `ask_user` question is open (fresh native feed only).
    case inputRequested
    /// At least one actor has work newer than its own end, a verified idle
    /// and the latest opening (log-only: less than `inactivityExpiry` ago).
    case working
    /// Open work (no idle or end since) whose latest work record is older
    /// than the evidence window: not confirmed working, never idle.
    case unconfirmed
    /// Started/resumed; no turn or tool start since.
    case opened
    /// Verified native foreground idle or session idle; still open.
    case idle
    /// Recent records whose kind does not decide (e.g. only usage records).
    case unknown
    /// No validly dated record for `inactivityExpiry` (log-only; not idle,
    /// not closed).
    case expired
    /// Root shutdown observed with no newer root opening/work.
    case closed
}

/// Per-slice observations for one session log (applied only after the
/// slice's store commit succeeds).
public struct PetActivityObserver: Sendable {
    public private(set) var marks = PetSessionActivityMarks()
    public private(set) var undatedShutdown = false
    /// Latest dated record read in this slice before the last undated shutdown.
    public private(set) var undatedShutdownFloor: Date?
    let signals: PetActivitySignals

    /// Future timestamps beyond this are ignored for activity.
    public static let maxFutureSkew: TimeInterval = 120
    static let maxTypeBytes = 64

    public init(signals: PetActivitySignals = .verified) {
        self.signals = signals
    }

    public var isEmpty: Bool { marks == PetSessionActivityMarks() && !undatedShutdown }

    /// Reads only `type`, the top-level `agentId`, `timestamp` and, for a
    /// sub-agent `subagent.started`, `data.toolCallId` presence and an exact
    /// `data.agentName` comparison. Sub-agent actors are tracked only with
    /// `sessionKey` (their IDs are hashed with it at once).
    public mutating func observe(_ object: [String: Any], now: Date, sessionKey: String? = nil) {
        guard let type = object["type"] as? String, type.utf8.count <= Self.maxTypeBytes else { return }
        let attribution = object["agentId"]
        let isRoot = attribution == nil
        let childEnd = !isRoot && signals.childEndTypes.contains(type)
        let classified = signals.workTypes.contains(type) || childEnd
            || (isRoot && (signals.rootOpeningTypes.contains(type) || signals.rootTurnEndTypes.contains(type)
                || signals.rootShutdownTypes.contains(type)))
        guard classified else { return }
        let timestamp = JSONFields.isoDate(object["timestamp"])
            .flatMap { $0 <= now.addingTimeInterval(Self.maxFutureSkew) ? $0 : nil }
        if isRoot, signals.rootShutdownTypes.contains(type) {
            if let timestamp {
                marks.rootShutdown = PetSessionActivityMarks.later(marks.rootShutdown, timestamp)
                marks.latestEvent = PetSessionActivityMarks.later(marks.latestEvent, timestamp)
            } else {
                undatedShutdown = true
                undatedShutdownFloor = PetSessionActivityMarks.later(undatedShutdownFloor, marks.latestEvent)
            }
            return
        }
        guard let timestamp else { return }
        // A sub-agent's end is not activity: it never extends the session's
        // inactivity expiry or changes root marks (only that actor's end).
        if !childEnd { marks.latestEvent = PetSessionActivityMarks.later(marks.latestEvent, timestamp) }
        // An exact, well-formed sub-agent identity (hashed at once).
        let actor: String? = isRoot ? nil : sessionKey.flatMap { key in
            JSONFields.identifier(attribution).map { SessionEventAdapter.agentDigest(sessionKey: key, agentId: $0) }
        }
        if isRoot, signals.rootOpeningTypes.contains(type) {
            marks.rootOpening = PetSessionActivityMarks.later(marks.rootOpening, timestamp)
        } else if childEnd {
            if let actor { marks.mergeChild(actor, PetChildActorMarks(end: timestamp)) }
        } else if signals.workTypes.contains(type) {
            if isRoot {
                marks.rootWork = PetSessionActivityMarks.later(marks.rootWork, timestamp)
            } else {
                marks.childWork = PetSessionActivityMarks.later(marks.childWork, timestamp)
                if let actor {
                    let role = PetLiveActivityObserver.role(type: type, object) ?? .other
                    marks.mergeChild(actor, PetChildActorMarks(role: role, work: timestamp))
                }
            }
        } else if isRoot, signals.rootTurnEndTypes.contains(type) {
            marks.rootTurnEnd = PetSessionActivityMarks.later(marks.rootTurnEnd, timestamp)
        }
    }
}

/// Collector-owned, bounded, memory-only per-session marks.
public struct PetActivityProjection: Sendable {
    public static let maxSessions = 512
    /// Sessions whose newest mark is older than this are dropped.
    public static let retention: TimeInterval = 3_600
    /// Bound on sessions handed to the UI per snapshot (most recent first).
    public static let maxFrameSessions = 256

    private(set) var sessions: [String: PetSessionActivityMarks] = [:]

    public init() {}

    public mutating func commit(_ observer: PetActivityObserver, sessionKey: String, now: Date) {
        guard !observer.isEmpty else { return }
        var marks = sessions[sessionKey] ?? PetSessionActivityMarks()
        if observer.undatedShutdown {
            // Records read in earlier slices precede it in file order.
            let floor = PetSessionActivityMarks.later(observer.undatedShutdownFloor, marks.latestEvent) ?? .distantPast
            marks.rootShutdown = PetSessionActivityMarks.later(marks.rootShutdown, floor)
        }
        marks.merge(observer.marks)
        sessions[sessionKey] = marks
        prune(now: now)
    }

    public mutating func removeAll() {
        sessions.removeAll()
    }

    mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        sessions = sessions.filter { ($0.value.newest ?? .distantPast) >= cutoff }
        guard sessions.count > Self.maxSessions else { return }
        let keep = sessions.sorted { lhs, rhs in
            let l = lhs.value.newest ?? .distantPast, r = rhs.value.newest ?? .distantPast
            return l != r ? l > r : lhs.key < rhs.key
        }.prefix(Self.maxSessions)
        sessions = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    /// Seed from stored main-lifecycle evidence of listed sessions.
    public struct Seed: Sendable {
        public let sessionKey: String
        public let lifecycle: MainSessionLifecycle

        public init(sessionKey: String, lifecycle: MainSessionLifecycle) {
            self.sessionKey = sessionKey
            self.lifecycle = lifecycle
        }
    }

    /// Anonymous (no session keys or agent digests), bounded frame for the
    /// UI. `native` holds validated, fresh feed marks of exactly matched
    /// sessions (merged by latest time; their sessions are kept regardless
    /// of age while the feed stays fresh).
    public func frame(
        now: Date, seeds: [Seed], ingestionPaused: Bool,
        native: [String: PetNativeSessionMarks] = [:], nativeStatus: PetNativeFeedStatus = .absent
    ) -> PetActivityFrame {
        let cutoff = now.addingTimeInterval(-Self.retention)
        let merged = merged(now: now, seeds: seeds, native: native)
        let recent = merged.values
            .filter { $0.nativeLive || ($0.newest ?? .distantPast) >= cutoff }
            .sorted { lhs, rhs in
                if lhs.nativeLive != rhs.nativeLive { return lhs.nativeLive }
                return (lhs.newest ?? .distantPast) > (rhs.newest ?? .distantPast)
            }
            .prefix(Self.maxFrameSessions)
            .map(Self.anonymized)
        return PetActivityFrame(sessions: Array(recent), ingestionPaused: ingestionPaused, native: nativeStatus)
    }

    /// The same fused marks as `frame` (log evidence, stored seeds and the
    /// fresh native feed), but only for the sessions a fresh native feed
    /// matched exactly this pass, keyed by session (child actors anonymous,
    /// as in `frame`). Memory only; for the Sessions list's separate
    /// "observer" line, never for recorded lifecycle.
    func nativeSessionMarks(
        now: Date, seeds: [Seed], native: [String: PetNativeSessionMarks]
    ) -> [String: PetSessionActivityMarks] {
        guard !native.isEmpty else { return [:] }
        let liveSeeds = seeds.filter { native[$0.sessionKey] != nil }
        return merged(now: now, seeds: liveSeeds, native: native, onlyNative: true).mapValues(Self.anonymized)
    }

    /// Anonymous ordinal keys only (no agent digest leaves the collector).
    private static func anonymized(_ marks: PetSessionActivityMarks) -> PetSessionActivityMarks {
        var anonymous = marks
        anonymous.children = [:]
        for (index, actor) in marks.childActors.enumerated() { anonymous.children[String(index)] = actor }
        return anonymous
    }

    private func merged(
        now: Date, seeds: [Seed], native: [String: PetNativeSessionMarks], onlyNative: Bool = false
    ) -> [String: PetSessionActivityMarks] {
        let cutoff = now.addingTimeInterval(-Self.retention)
        var merged = onlyNative ? sessions.filter { native[$0.key] != nil } : sessions
        for seed in seeds {
            var marks = merged[seed.sessionKey] ?? PetSessionActivityMarks()
            let lifecycle = seed.lifecycle
            let dated = [lifecycle.latestOpeningAt, lifecycle.latestShutdownAt]
                .compactMap { $0 }.filter { $0 <= now.addingTimeInterval(PetActivityObserver.maxFutureSkew) }
            guard let newestSeed = dated.max(), newestSeed >= cutoff else { continue }
            marks.rootOpening = PetSessionActivityMarks.later(marks.rootOpening, lifecycle.latestOpeningAt)
            marks.rootShutdown = PetSessionActivityMarks.later(marks.rootShutdown, lifecycle.latestShutdownAt)
            if lifecycle.shutdownTimestampUncertain || (lifecycle.shutdownObserved && lifecycle.latestShutdownAt == nil) {
                // Undated (or possibly skipped) stored shutdown: closed as of
                // the newest stored time; only newer live records reopen.
                marks.rootShutdown = PetSessionActivityMarks.later(marks.rootShutdown, newestSeed)
            }
            marks.latestEvent = PetSessionActivityMarks.later(marks.latestEvent, dated.max())
            merged[seed.sessionKey] = marks
        }
        for (key, feed) in native {
            var marks = merged[key] ?? PetSessionActivityMarks()
            feed.apply(to: &marks)
            merged[key] = marks
        }
        return merged
    }
}

/// What the UI receives with each snapshot.
public struct PetActivityFrame: Sendable, Equatable {
    public var sessions: [PetSessionActivityMarks]
    /// Ingestion is paused (history store unreadable/unwritable).
    public var ingestionPaused: Bool
    /// Recent anonymous completion reactions (kind, time, token only; see
    /// `PetReactions.swift`). Never changes session states or counts.
    public var reactions: [PetReaction]
    /// Recent anonymous live categories, oldest first (visual acknowledgments
    /// and optional expression accents; see `PetLiveEvents.swift`). Never changes states.
    public var liveEvents: [PetLiveEvent]
    /// Anonymous counts about the optional native feed (no identifiers).
    public var native: PetNativeFeedStatus
    /// Recent live slices that could not be checked (see `PetLiveEvents.swift`).
    public var notices: [PetObservationNotice]

    public init(
        sessions: [PetSessionActivityMarks], ingestionPaused: Bool, reactions: [PetReaction] = [],
        liveEvents: [PetLiveEvent] = [], native: PetNativeFeedStatus = .absent,
        notices: [PetObservationNotice] = []
    ) {
        self.sessions = sessions
        self.ingestionPaused = ingestionPaused
        self.reactions = reactions
        self.liveEvents = liveEvents
        self.native = native
        self.notices = notices
    }

    /// Latest reaction detected within `PetReaction.displayLifetime` of
    /// `now` (not later than `now`).
    public func acknowledgedReaction(now: Date) -> PetReaction? {
        reactions.filter {
            let age = now.timeIntervalSince($0.at)
            return age >= 0 && age <= PetReaction.displayLifetime
        }.max { $0.at != $1.at ? $0.at < $1.at : $0.token < $1.token }
    }

    public static let empty = PetActivityFrame(sessions: [], ingestionPaused: false)

    public func summary(now: Date, freshness: TimeInterval? = nil) -> PetActivitySummary {
        var summary = PetActivitySummary()
        for session in sessions {
            let activity = session.activity(now: now, freshness: freshness)
            summary.counts[activity.state, default: 0] += 1
            for pose in activity.poses { summary.poses[pose, default: 0] += 1 }
            summary.latestWorkEvidence = PetSessionActivityMarks.later(summary.latestWorkEvidence, activity.latestWork)
            for (pose, work) in activity.latestWorkByPose {
                summary.latestWorkByPose[pose] = PetSessionActivityMarks.later(summary.latestWorkByPose[pose], work)
            }
            // Labelled live only when the fresh feed itself observed this
            // session's root lifecycle; a fresh transport that joined later
            // is not live evidence for log-only activity.
            if session.nativeLive, session.nativeObservedRoot {
                summary.nativeLive[activity.state, default: 0] += 1
            }
            if activity.aborted { summary.abortedIdle += 1 }
        }
        return summary
    }
}

public struct PetActivitySummary: Sendable, Equatable {
    public var counts: [PetSessionActivityState: Int] = [:]
    /// Working sessions per pose (one session may count for several poses).
    public var poses: [PetActivityPose: Int] = [:]
    /// Sessions per state whose fresh native feed observed their root
    /// lifecycle (opening, work or idle) itself.
    public var nativeLive: [PetSessionActivityState: Int] = [:]
    /// Idle sessions whose latest native idle was aborted/interrupted.
    public var abortedIdle = 0
    /// Latest work record of a working actor within the evidence window
    /// (nil without a window or when nothing works).
    public var latestWorkEvidence: Date?
    /// Per pose, across sessions and actors: the latest work record within
    /// the window of an actor showing that pose (empty without a window).
    public var latestWorkByPose: [PetActivityPose: Date] = [:]

    public init() {}

    public func count(_ state: PetSessionActivityState) -> Int { counts[state] ?? 0 }

    /// The highest-precedence working pose (Review, then Plan/Test, then Work).
    public var leadingPose: PetActivityPose? {
        PetActivityPose.precedence.first { (poses[$0] ?? 0) > 0 }
    }

    /// Native when any session in `state` came with a fresh native feed.
    public func provenance(_ state: PetSessionActivityState) -> PetActivityProvenance {
        (nativeLive[state] ?? 0) > 0 ? .nativeLive : .sessionLog
    }
}

/// Factual pet activity + text. Continuous activity rows (Work, Review,
/// Plan/Test, Input requested) loop for as long as they are valid; only
/// finite rows (opened, finished text) rest on Idle via `PetVisualRhythm`.
public struct PetActivityPresentation: Sendable, Equatable {
    public let state: PetAnimationState
    public let headline: String
    public let detail: String
    /// Startup, stale or paused health row: outranks every cue.
    public let isHealth: Bool
    /// Ongoing Copilot activity (or an open question): the row loops and
    /// decoration (resting life, wandering, local-model poses) never replaces it.
    public let isActivity: Bool
    /// Source of the Copilot state (nil for health rows and no data).
    public let source: PetActivityProvenance?
    /// Ongoing work only, with an evidence window: when the pose rests
    /// (unconfirmed) unless new work evidence arrives first. Nil: no such
    /// limit (an open question, no window, or no ongoing work).
    public let confirmedUntil: Date?
    /// Not ongoing activity: why no Copilot pose shows (health row, a
    /// verified idle, unconfirmed evidence or nothing current). Nil while
    /// activity loops. For the presentation history only.
    public let restReason: PetActivityLogReason?
    /// Open Copilot work exists but none is confirmed within the evidence
    /// window: the pet rests; this is never an idle claim.
    public var isUnconfirmed: Bool { restReason == .evidenceStale }

    init(
        state: PetAnimationState, headline: String, detail: String, isHealth: Bool = false,
        isActivity: Bool = false, source: PetActivityProvenance? = nil, confirmedUntil: Date? = nil,
        restReason: PetActivityLogReason? = nil
    ) {
        self.state = state
        self.headline = headline
        self.detail = detail
        self.isHealth = isHealth
        self.isActivity = isActivity
        self.source = source
        self.confirmedUntil = isActivity ? confirmedUntil : nil
        self.restReason = isActivity ? nil : (restReason ?? (isHealth ? .statusRow : .copilotEnded))
    }
}

/// The user's evidence window for Copilot animations (1, 3 or 5 minutes;
/// default 3): how long one work record keeps the activity pose (see
/// `PetSessionActivityMarks.activity(now:expiry:freshness:)`). A freshness
/// limit evaluated on every existing refresh, not a polling interval.
public enum PetEvidenceWindow: Int, Sendable, CaseIterable, Identifiable {
    case oneMinute = 60
    case threeMinutes = 180
    case fiveMinutes = 300

    public static let standard: PetEvidenceWindow = .threeMinutes

    public var id: Int { rawValue }
    public var seconds: TimeInterval { TimeInterval(rawValue) }
    public var minutes: Int { rawValue / 60 }
    /// "1 min", "3 min", "5 min".
    public var label: String { "\(minutes) min" }
    /// "1 minute", "3 minutes", "5 minutes".
    public var spelled: String { minutes == 1 ? "1 minute" : "\(minutes) minutes" }

    /// Words for an arbitrary window in seconds (whole minutes when exact).
    static func words(_ seconds: TimeInterval) -> String {
        if let known = PetEvidenceWindow(rawValue: Int(seconds.rounded())) { return known.spelled }
        return "\(Int(seconds.rounded())) seconds"
    }
}

public enum PetActivityResolver {
    /// Snapshot older than this (and older than 3 poll intervals + 30 s)
    /// is reported stale.
    public static let minimumStaleSeconds: TimeInterval = 120

    public static func staleAfter(pollIntervalSeconds: Int) -> TimeInterval {
        max(minimumStaleSeconds, TimeInterval(max(pollIntervalSeconds, 1)) * 3 + 30)
    }

    /// - Parameter acknowledgesCompletions: the user opted in to sub-agent
    ///   completion reactions (off by default). Startup, paused and stale
    ///   states always come first; then an open question, then ongoing
    ///   work (its pose: Review, then Plan/Test, then Work; the reaction
    ///   only adds a sentence to the detail); otherwise a recent reaction
    ///   briefly shows `jumping`.
    /// - Parameter evidenceWindow: the user's evidence window in seconds
    ///   (`PetEvidenceWindow`; nil: none, the 600 s log expiry only). Work
    ///   whose latest record is older rests as unconfirmed (never idle).
    public static func resolve(
        frame: PetActivityFrame?, generatedAt: Date?, pollIntervalSeconds: Int, now: Date,
        acknowledgesCompletions: Bool = false, evidenceWindow: TimeInterval? = nil
    ) -> PetActivityPresentation {
        guard let frame, let generatedAt else {
            return PetActivityPresentation(
                state: .waiting, headline: "Watcher starting", detail: "No collection pass has finished yet.",
                isHealth: true
            )
        }
        if frame.ingestionPaused {
            return PetActivityPresentation(
                state: .failed, headline: "Collector paused",
                detail: "History storage could not be read or written, so activity is not being updated.",
                isHealth: true
            )
        }
        let age = now.timeIntervalSince(generatedAt)
        if age > staleAfter(pollIntervalSeconds: pollIntervalSeconds) {
            return PetActivityPresentation(
                state: .waiting, headline: "Watcher data stale",
                detail: "The last collection pass finished \(Int(age)) seconds ago; activity may be out of date.",
                isHealth: true
            )
        }
        let window = evidenceWindow.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let summary = frame.summary(now: now, freshness: window)
        let reaction = acknowledgesCompletions ? frame.acknowledgedReaction(now: now) : nil
        if summary.count(.inputRequested) > 0 {
            return PetActivityPresentation(
                state: .waiting, headline: "Input requested",
                detail: "\(sessions(summary.count(.inputRequested))) with an open ask_user question reported by the native observer. Watcher cannot see whether the terminal shows it. It clears only when that exact request completes or that actor's ask call ends (or the session/sub-agent ends or restarts, or the feed is lost); idle alone never clears it, and clearing never means answered.",
                isActivity: true, source: .nativeLive
            )
        }
        if summary.count(.working) > 0 {
            let source = summary.provenance(.working)
            let pose = summary.leadingPose ?? .work
            let finished = reaction == nil ? "" : "A sub-agent reported completion just now; work continues. "
            let basis: String
            if let window {
                let span = PetEvidenceWindow.words(window)
                basis = source == .nativeLive
                    ? "Source: native observer (live). Shown while a new turn or tool start arrives within \(span); otherwise the pet rests as unconfirmed (not idle) until new activity."
                    : "Source: session logs (turn ends are not a verified log signal). Shown while a new turn or tool start arrives within \(span); otherwise the pet rests as unconfirmed (not idle) until new activity."
            } else {
                basis = source == .nativeLive
                    ? "Source: native observer (live)."
                    : "Source: session logs; turn ends are not a verified log signal, so work counts until 10 minutes pass without a new turn or tool start."
            }
            return PetActivityPresentation(
                state: pose.row, headline: pose.headline,
                detail: "\(finished)\(sessions(summary.count(.working))) working (\(poseList(summary))). \(basis)",
                isActivity: true, source: source,
                // The shown (leading) pose's own limit: when its last fresh
                // actor's evidence ages out (then another current pose shows,
                // or the pet rests as unconfirmed), never a newer record of
                // another pose.
                confirmedUntil: window.flatMap { span in
                    summary.latestWorkByPose[pose].map { $0.addingTimeInterval(span) }
                }
            )
        }
        if reaction != nil {
            return PetActivityPresentation(
                state: .jumping, headline: "Sub-agent finished",
                detail: "A sub-agent reported completion just now. This does not mean its session or other work is done.",
                source: .sessionLog
            )
        }
        if let window, summary.count(.unconfirmed) > 0 {
            return PetActivityPresentation(
                state: .idle, headline: "Activity unconfirmed",
                detail: "\(sessions(summary.count(.unconfirmed))) had Copilot work but no new turn or tool start in the last \(PetEvidenceWindow.words(window)). No idle was reported, so this is not idle or finished (a long silent task may still be running); the pet rests until new activity arrives.",
                source: summary.provenance(.unconfirmed), restReason: .evidenceStale
            )
        }
        if summary.count(.opened) > 0 {
            return PetActivityPresentation(
                state: .waving, headline: "Session opened",
                detail: "\(sessions(summary.count(.opened))) started or resumed with no turn or tool start since.",
                source: summary.provenance(.opened)
            )
        }
        if summary.count(.idle) > 0 {
            let aborted = summary.abortedIdle > 0 ? " The latest loop was interrupted (not a success)." : ""
            return PetActivityPresentation(
                state: .idle, headline: "Idle",
                detail: "\(sessions(summary.count(.idle))) open and idle, reported by the native observer (idle is not success).\(aborted)",
                source: .nativeLive, restReason: .copilotIdle
            )
        }
        if summary.count(.unknown) > 0 {
            // Not a verified idle (only a native idle is): the pet rests,
            // but the status never claims idle from unclassified records.
            return PetActivityPresentation(
                state: .idle, headline: "Activity unknown",
                detail: "Recent records, but no session start, turn or tool start since the last shutdown or restart. This is not a reported idle; the pet rests until activity is recognized.",
                source: summary.provenance(.unknown)
            )
        }
        return PetActivityPresentation(
            state: .idle, headline: "No recent activity",
            detail: "No session start, turn or tool start in the last 10 minutes (closed sessions and 10-minute inactivity are not counted as work)."
        )
    }

    private static func sessions(_ count: Int) -> String {
        count == 1 ? "1 session" : "\(count) sessions"
    }

    private static func poseList(_ summary: PetActivitySummary) -> String {
        PetActivityPose.precedence.compactMap { pose in
            (summary.poses[pose] ?? 0) > 0 ? pose.label.lowercased() : nil
        }.joined(separator: ", ")
    }
}

/// What a pet surface is animating now, as a visible and accessible label
/// (never colour alone). Copilot entries name their evidence source.
public enum PetShownProvenance: Sendable, Equatable {
    /// Ongoing Copilot activity or a Copilot reaction.
    case copilot(PetActivityProvenance)
    /// Spontaneous decorative life (resting animation, gesture, walk).
    case pet
    /// The user's mouse: hover wave, double-click jump, clicks (Oops), following.
    case mouse
    /// The user's Actions preview.
    case actions
    /// An optional local-model pose (secondary; never a fact).
    case localModel
    /// At rest (nothing animating).
    case none

    public var label: String {
        switch self {
        case .copilot(let source): return "Copilot sessions · \(source.label)"
        case .pet: return "Free pet life (spontaneous)"
        case .mouse: return "Mouse (your pointer)"
        case .actions: return "Your Action (manual)"
        case .localModel: return "Local model"
        case .none: return "Resting"
        }
    }

    /// Short visible badge text for the desktop pet (empty at rest).
    public var badge: String {
        switch self {
        case .copilot(.nativeLive): return "Copilot · Live"
        case .copilot(.sessionLog): return "Copilot · Log"
        case .pet: return "Pet"
        case .mouse: return "Mouse"
        case .actions: return "You"
        case .localModel: return "Model"
        case .none: return ""
        }
    }

    /// One-letter badge for the tiny header pet (empty at rest); the full
    /// `label` is its tooltip and accessibility text.
    public var compactBadge: String {
        switch self {
        case .copilot: return "C"
        case .pet: return "P"
        case .mouse: return "M"
        case .actions: return "Y"
        case .localModel: return "L"
        case .none: return ""
        }
    }

    /// A Copilot source (ongoing activity or a Copilot reaction).
    public var isCopilot: Bool {
        if case .copilot = self { return true }
        return false
    }

    /// `badge`, except that a Copilot source shows nothing when the user
    /// hid the Copilot label (other sources are unaffected; the full
    /// `label` stays available elsewhere).
    public func badge(showingCopilot: Bool) -> String {
        isCopilot && !showingCopilot ? "" : badge
    }

    /// `compactBadge` under the same rule as `badge(showingCopilot:)`.
    public func compactBadge(showingCopilot: Bool) -> String {
        isCopilot && !showingCopilot ? "" : compactBadge
    }

    /// `badge` under the single origin-badge setting: when the user hides
    /// origin badges, every source (Copilot · Live/Log, Pet, Mouse, You,
    /// Model) shows nothing; `.none` is always empty. The full `label`
    /// stays available on the Pets page, in help and accessibility text.
    public func badge(showingOrigins: Bool) -> String {
        showingOrigins ? badge : ""
    }

    /// `compactBadge` under the same rule as `badge(showingOrigins:)`.
    public func compactBadge(showingOrigins: Bool) -> String {
        showingOrigins ? compactBadge : ""
    }
}
