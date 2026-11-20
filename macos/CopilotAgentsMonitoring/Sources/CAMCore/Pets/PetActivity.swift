import Foundation

// Pet activity: a small, memory-only projection of session activity built
// from the event types, top-level `agentId` presence and timestamps of
// records the collector already reads (no `data` field, prompt, tool
// argument or result is examined; nothing is persisted; no store schema
// change). It drives the pet animation only.
//
// Semantics (documented, conservative):
// - Openness and turn activity are separate. A root (no top-level
//   `agentId`) `session.start` / `session.resume` is an *opening*. A
//   `assistant.turn_start`, `tool.execution_start` or `subagent.started`
//   (root or sub-agent) is *work*. A root `session.shutdown` is *terminal*.
// - A *verified turn end* makes an open session idle without closing it.
//   No root turn-end record type has been verified against local logs yet,
//   so `PetActivitySignals.verified.rootTurnEndTypes` is empty: a working
//   session stays working until 600 s pass without any validly dated
//   opening/work/turn-end/shutdown record (*inactivity expiry*, reported
//   separately — never as a turn end), and shutdown is never counted as a
//   turn end. Other record types are not timestamp-parsed (cost).
// - A strictly newer root opening/work record after a shutdown reopens the
//   session; ties keep it closed. Sub-agent records never open or close a
//   session. Per-kind maxima make the result independent of record order;
//   ties are resolved toward the less active state (opening/turn end over
//   work).
// - Timestamps must parse and be at most `maxFutureSkew` ahead of the
//   pass time; undated records are ignored, except an undated root
//   shutdown, which closes the session as of the latest classified record
//   read before it (when none is known, any later dated opening or work
//   record reopens it).
// - After an app restart only stored main-lifecycle times (latest dated
//   root opening and shutdown) seed the projection; the kinds of records
//   read before the restart are unknown, so work is detected again only
//   from newly read records.
// - Optional sub-agent completion reactions (`PetReactions.swift`) ride
//   along in the frame; they never change these marks or states.

/// Record types per signal. Only `verified` is used in production.
public struct PetActivitySignals: Sendable, Equatable {
    public var rootOpeningTypes: Set<String>
    public var workTypes: Set<String>
    public var rootTurnEndTypes: Set<String>
    public var rootShutdownTypes: Set<String>

    public init(rootOpeningTypes: Set<String>, workTypes: Set<String>, rootTurnEndTypes: Set<String>, rootShutdownTypes: Set<String>) {
        self.rootOpeningTypes = rootOpeningTypes
        self.workTypes = workTypes
        self.rootTurnEndTypes = rootTurnEndTypes
        self.rootShutdownTypes = rootShutdownTypes
    }

    /// Missing signal: no verified root turn-end type (see file comment).
    public static let verified = PetActivitySignals(
        rootOpeningTypes: ["session.start", "session.resume"],
        workTypes: ["assistant.turn_start", "tool.execution_start", "subagent.started"],
        rootTurnEndTypes: [],
        rootShutdownTypes: ["session.shutdown"]
    )
}

/// Latest validly dated time per signal for one session.
public struct PetSessionActivityMarks: Sendable, Equatable {
    public var rootOpening: Date?
    public var rootWork: Date?
    public var childWork: Date?
    public var rootTurnEnd: Date?
    public var rootShutdown: Date?
    /// Latest validly dated classified record (root or sub-agent).
    public var latestEvent: Date?

    public init(
        rootOpening: Date? = nil, rootWork: Date? = nil, childWork: Date? = nil,
        rootTurnEnd: Date? = nil, rootShutdown: Date? = nil, latestEvent: Date? = nil
    ) {
        self.rootOpening = rootOpening
        self.rootWork = rootWork
        self.childWork = childWork
        self.rootTurnEnd = rootTurnEnd
        self.rootShutdown = rootShutdown
        self.latestEvent = latestEvent
    }

    public static let inactivityExpiry: TimeInterval = 600

    mutating func merge(_ other: PetSessionActivityMarks) {
        rootOpening = Self.later(rootOpening, other.rootOpening)
        rootWork = Self.later(rootWork, other.rootWork)
        childWork = Self.later(childWork, other.childWork)
        rootTurnEnd = Self.later(rootTurnEnd, other.rootTurnEnd)
        rootShutdown = Self.later(rootShutdown, other.rootShutdown)
        latestEvent = Self.later(latestEvent, other.latestEvent)
    }

    /// Most recent of all marks (retention/eviction order).
    var newest: Date? {
        [rootOpening, rootWork, childWork, rootTurnEnd, rootShutdown, latestEvent].compactMap { $0 }.max()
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
    public func state(now: Date, expiry: TimeInterval = inactivityExpiry) -> PetSessionActivityState {
        if let shutdown = rootShutdown {
            guard let reopen = Self.later(rootOpening, rootWork), reopen > shutdown else { return .closed }
        }
        func afterFloor(_ date: Date?) -> Date? {
            guard let date else { return nil }
            if let floor = rootShutdown, date <= floor { return nil }
            return date
        }
        let latest = [afterFloor(latestEvent), afterFloor(rootOpening), afterFloor(rootWork),
                      afterFloor(childWork), afterFloor(rootTurnEnd)].compactMap { $0 }.max()
        guard let latest else { return .unknown }
        // Expired once `expiry` (600 s) has fully elapsed: at exactly 600 s
        // the session is `.expired`, never reported as a turn end (`.idle`).
        if now.timeIntervalSince(latest) >= expiry { return .expired }
        let opening = afterFloor(rootOpening)
        let work = afterFloor(Self.later(rootWork, childWork))
        let turnEnd = afterFloor(rootTurnEnd)
        if let work, work > (opening ?? .distantPast), work > (turnEnd ?? .distantPast) { return .working }
        if let turnEnd, turnEnd >= (opening ?? .distantPast) { return .idle }
        if opening != nil { return .opened }
        return .unknown
    }
}

public enum PetSessionActivityState: String, Sendable, CaseIterable {
    /// Turn/tool start newer than any opening or verified turn end, less than
    /// `inactivityExpiry` ago.
    case working
    /// Started/resumed; no turn or tool start since.
    case opened
    /// Verified turn end; still open.
    case idle
    /// Recent records whose kind does not decide (e.g. only usage records).
    case unknown
    /// No validly dated record for `inactivityExpiry` (not a turn end, not closed).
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

    /// Reads only `type`, presence of a top-level `agentId` key, and (for
    /// classified types) `timestamp`.
    public mutating func observe(_ object: [String: Any], now: Date) {
        guard let type = object["type"] as? String, type.utf8.count <= Self.maxTypeBytes else { return }
        let isRoot = object["agentId"] == nil
        let classified = signals.workTypes.contains(type)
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
        marks.latestEvent = PetSessionActivityMarks.later(marks.latestEvent, timestamp)
        if isRoot, signals.rootOpeningTypes.contains(type) {
            marks.rootOpening = PetSessionActivityMarks.later(marks.rootOpening, timestamp)
        } else if signals.workTypes.contains(type) {
            if isRoot {
                marks.rootWork = PetSessionActivityMarks.later(marks.rootWork, timestamp)
            } else {
                marks.childWork = PetSessionActivityMarks.later(marks.childWork, timestamp)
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

    /// Anonymous (no session keys), bounded frame for the UI.
    public func frame(now: Date, seeds: [Seed], ingestionPaused: Bool) -> PetActivityFrame {
        let cutoff = now.addingTimeInterval(-Self.retention)
        var merged = sessions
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
        let recent = merged.values
            .filter { ($0.newest ?? .distantPast) >= cutoff }
            .sorted { ($0.newest ?? .distantPast) > ($1.newest ?? .distantPast) }
            .prefix(Self.maxFrameSessions)
        return PetActivityFrame(sessions: Array(recent), ingestionPaused: ingestionPaused)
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

    public init(
        sessions: [PetSessionActivityMarks], ingestionPaused: Bool, reactions: [PetReaction] = [],
        liveEvents: [PetLiveEvent] = []
    ) {
        self.sessions = sessions
        self.ingestionPaused = ingestionPaused
        self.reactions = reactions
        self.liveEvents = liveEvents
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

    public func summary(now: Date) -> PetActivitySummary {
        var summary = PetActivitySummary()
        for session in sessions {
            summary.counts[session.state(now: now), default: 0] += 1
        }
        return summary
    }
}

public struct PetActivitySummary: Sendable, Equatable {
    public var counts: [PetSessionActivityState: Int] = [:]

    public init() {}

    public func count(_ state: PetSessionActivityState) -> Int { counts[state] ?? 0 }
}

/// Factual pet activity + text. Surfaces may choose a calmer visual pose
/// via `PetVisualRhythm`, without changing this state or its health precedence.
public struct PetActivityPresentation: Sendable, Equatable {
    public let state: PetAnimationState
    public let headline: String
    public let detail: String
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
    ///   states always come first; while any session is working the work
    ///   state is kept (the reaction only adds a sentence to the detail);
    ///   otherwise a recent reaction briefly shows `jumping`.
    public static func resolve(
        frame: PetActivityFrame?, generatedAt: Date?, pollIntervalSeconds: Int, now: Date,
        acknowledgesCompletions: Bool = false
    ) -> PetActivityPresentation {
        guard let frame, let generatedAt else {
            return PetActivityPresentation(
                state: .waiting, headline: "Watcher starting", detail: "No collection pass has finished yet."
            )
        }
        if frame.ingestionPaused {
            return PetActivityPresentation(
                state: .failed, headline: "Collector paused",
                detail: "History storage could not be read or written, so activity is not being updated."
            )
        }
        let age = now.timeIntervalSince(generatedAt)
        if age > staleAfter(pollIntervalSeconds: pollIntervalSeconds) {
            return PetActivityPresentation(
                state: .waiting, headline: "Watcher data stale",
                detail: "The last collection pass finished \(Int(age)) seconds ago; activity may be out of date."
            )
        }
        let summary = frame.summary(now: now)
        let note = "Turn ends are not a verified signal yet: work counts until 10 minutes pass without a new turn or tool start."
        let reaction = acknowledgesCompletions ? frame.acknowledgedReaction(now: now) : nil
        if summary.count(.working) > 0 {
            let finished = reaction == nil ? "" : "A sub-agent reported completion just now; work continues. "
            return PetActivityPresentation(
                state: .running, headline: "Working",
                detail: "\(finished)\(sessions(summary.count(.working))) with a turn or tool start in the last 10 minutes. \(note)"
            )
        }
        if reaction != nil {
            return PetActivityPresentation(
                state: .jumping, headline: "Sub-agent finished",
                detail: "A sub-agent reported completion just now. This does not mean its session or other work is done."
            )
        }
        if summary.count(.opened) > 0 {
            return PetActivityPresentation(
                state: .waving, headline: "Session opened",
                detail: "\(sessions(summary.count(.opened))) started or resumed with no turn or tool start since."
            )
        }
        if summary.count(.idle) > 0 {
            return PetActivityPresentation(
                state: .idle, headline: "Idle",
                detail: "\(sessions(summary.count(.idle))) open with a verified turn end."
            )
        }
        if summary.count(.unknown) > 0 {
            return PetActivityPresentation(
                state: .idle, headline: "Idle",
                detail: "Recent records, but no session start, turn or tool start since the last shutdown or restart."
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
}
