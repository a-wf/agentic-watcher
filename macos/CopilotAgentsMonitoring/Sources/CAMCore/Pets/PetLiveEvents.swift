import Foundation

// Live activity events for the optional pet expressions: anonymous,
// ordered categories derived only from records in *live* slices (the same
// committed live proof as `PetReactions.swift`: a slice continuing a log
// verified caught up in this process, from exactly its offset, excluding a
// record that was already present as an unterminated tail). Memory only,
// applied after the slice's store commit, never persisted.
//
// Classification reuses `PetActivitySignals.verified` (the pet activity
// types already read in the same record pass): a root `session.start` /
// `session.resume` is an opening; `assistant.turn_start`,
// `tool.execution_start` and `subagent.started` are work, root (no
// top-level `agentId`) or sub-agent (a well-formed `agentId`; a malformed
// one is ignored). Only `type`, `agentId` presence/validity and `timestamp`
// are read; the record must be dated at most `PetReactionLog.maxRecordAge`
// before the pass (and not beyond `PetActivityObserver.maxFutureSkew`).
// For a sub-agent `subagent.started` only, the presence of `data.toolCallId`
// and an exact comparison of `data.agentName` with a fixed list also yield
// an anonymous agent-type category (`PetAgentRole.swift`); the name itself
// is never kept.
//
// Categories (scoped per session inside the collector; only the category,
// pass time and an anonymous token leave it):
// - `session_opened`: a live root opening record.
// - `work_started`: live work in a session while no session had observed
//   work within `quietGap`.
// - `work_added`: live work in a session with no observed work of its own
//   within `quietGap` while another session had some (real concurrency).
// - `subagent_active`: live sub-agent work in a session with no observed
//   sub-agent work of its own within `quietGap`, or a live `subagent.started`
//   of a `review` / `plan_test` type not already reported for that session
//   within `quietGap` (a new helper of a known type joining ongoing work).
//   It carries the agent-type category (`other` = other/unknown).
// - `subagent_completed`: one per live completion reaction committed by the
//   same slice (`PetReactionLog`), after that slice's other categories.
// Observed work also includes dated work marks from non-live slices (e.g.
// history read at launch), which only suppress "started"/"added" and never
// produce an event. A first read of any log (new after launch or not),
// backfill, rewrites, rediscovery and rolled-back slices produce nothing.
// Order is exact across slices; within one slice it is record order, with
// completions last.

/// One anonymous live category (no session, agent, time of record or text).
public struct PetLiveEvent: Sendable, Equatable {
    public let kind: PetExpressionEvent
    /// Collector pass time.
    public let at: Date
    /// Increases per event within one app run; carries no identity.
    public let token: UInt64
    /// Agent-type category, only for `subagent_active` (nil otherwise).
    public let agentRole: PetAgentRole?

    public init(kind: PetExpressionEvent, at: Date, token: UInt64, agentRole: PetAgentRole? = nil) {
        self.kind = kind
        self.at = at
        self.token = token
        self.agentRole = kind == .subagentActive ? (agentRole ?? .other) : nil
    }
}

/// What a live slice could not check, reported instead of being dropped
/// silently (anonymous: a kind, a time and an in-run sequence only).
public enum PetObservationNoticeKind: String, Sendable, Equatable, CaseIterable {
    /// A live slice held more completion-related records than one slice may
    /// check (`PetReactionObserver.maxSignals`): to keep exact de-duplication
    /// none of them reacted. How many were new completions is unknown.
    case completionsUnchecked
    /// A live slice held more start/opening records than one slice may
    /// check (`PetLiveActivityObserver.maxSignals`): no start event was
    /// derived from it (ongoing activity states still are). Count unknown.
    case startsUnchecked
}

/// One anonymous notice (see `PetObservationNoticeKind`).
public struct PetObservationNotice: Sendable, Equatable {
    public let kind: PetObservationNoticeKind
    /// Collector pass time.
    public let at: Date
    /// Increases per notice within one app run; carries no identity.
    public let sequence: UInt64

    public init(kind: PetObservationNoticeKind, at: Date, sequence: UInt64) {
        self.kind = kind
        self.at = at
        self.sequence = sequence
    }
}

/// Per-live-slice, in-order classified records (staged until commit).
struct PetLiveActivityObserver {
    enum Signal: Equatable {
        case opening
        /// `role` only for a sub-agent `subagent.started` (nil otherwise).
        case work(child: Bool, role: PetAgentRole? = nil)
    }

    static let maxSignals = 256

    private(set) var signals: [Signal] = []
    private(set) var overflowed = false

    mutating func observe(_ object: [String: Any], now: Date, signalTypes: PetActivitySignals = .verified) {
        guard let type = object["type"] as? String, type.utf8.count <= PetActivityObserver.maxTypeBytes else { return }
        let attribution = object["agentId"]
        let isRoot = attribution == nil
        let signal: Signal
        if isRoot, signalTypes.rootOpeningTypes.contains(type) {
            signal = .opening
        } else if signalTypes.workTypes.contains(type) {
            if !isRoot, JSONFields.identifier(attribution) == nil { return }
            signal = .work(child: !isRoot, role: isRoot ? nil : Self.role(type: type, object))
        } else {
            return
        }
        guard let timestamp = JSONFields.isoDate(object["timestamp"]),
              timestamp <= now.addingTimeInterval(PetActivityObserver.maxFutureSkew),
              now.timeIntervalSince(timestamp) <= PetReactionLog.maxRecordAge else { return }
        guard signals.count < Self.maxSignals else {
            overflowed = true
            return
        }
        signals.append(signal)
    }

    /// Agent-type category of a sub-agent `subagent.started` (nil for any
    /// other record). Known only with a linked spawning call
    /// (`data.toolCallId`) and an exact listed `data.agentName`; otherwise
    /// `other`. Nothing else is read and nothing is kept.
    static func role(type: String, _ object: [String: Any]) -> PetAgentRole? {
        guard type == SessionEventAdapter.EventType.subagentStarted else { return nil }
        let data = JSONFields.dictionary(object["data"])
        guard JSONFields.identifier(data?["toolCallId"]) != nil else { return .other }
        return PetAgentRole.classify(agentName: data?["agentName"])
    }
}

/// Collector-owned, bounded, memory-only live event sequence.
///
/// Two separately bounded windows share one token sequence: verified
/// sub-agent completions (finite reactions; `maxCompletionEvents`, more
/// than the pet's 1 playing + 50 waiting) and every other category (starts
/// and openings, reconciled into the ongoing pose; `maxEvents`). A burst of
/// starts can therefore never evict completions, and the reverse. An event
/// dropped from either window before the app read it is still counted by
/// the activity log as "not seen" (token gap), never silently invented.
struct PetLiveEventLog {
    /// Work within this long counts as ongoing (no new "started" event).
    static let quietGap: TimeInterval = 60
    /// Events kept for snapshots.
    static let retention: TimeInterval = 60
    /// Non-completion categories kept (starts, openings).
    static let maxEvents = 16
    /// Completions kept (at least 51: one playing plus 50 waiting).
    static let maxCompletionEvents = 64
    /// Most events one frame can carry.
    static let maxFrameEvents = maxEvents + maxCompletionEvents
    static let maxSessions = 512

    /// Notices kept for snapshots (same retention, except that the newest
    /// is always kept: its consecutive `sequence` lets a reader that missed
    /// earlier ones, to capacity or expiry, report exactly how many).
    static let maxNotices = 16

    private(set) var notices: [PetObservationNotice] = []
    private var nextNotice: UInt64 = 1
    private var otherEvents: [PetLiveEvent] = []
    private var completionEvents: [PetLiveEvent] = []
    /// Both windows, in token (collector) order.
    var events: [PetLiveEvent] { (otherEvents + completionEvents).sorted { $0.token < $1.token } }
    /// Latest observed work per session (pass time for live records,
    /// record time for history), only while within `quietGap`.
    private var lastWork: [String: Date] = [:]
    private var lastChildWork: [String: Date] = [:]
    /// Latest reported start per known agent type and session (pass time),
    /// only while within `quietGap`; keyed by category and session key
    /// (memory only, never an agent name).
    private var lastRoleStart: [String: Date] = [:]
    private var nextToken: UInt64 = 1

    /// A committed live slice's records, in order.
    mutating func apply(_ observer: PetLiveActivityObserver, sessionKey: String, now: Date) {
        prune(now: now)
        guard !observer.overflowed else { return }
        var opened = false
        for signal in observer.signals {
            switch signal {
            case .opening:
                guard !opened else { continue }
                opened = true
                append(.sessionOpened, now: now)
            case .work(let child, let role):
                if !Self.isRecent(lastWork[sessionKey], now: now) {
                    let othersWorking = lastWork.contains { $0.key != sessionKey && Self.isRecent($0.value, now: now) }
                    append(othersWorking ? .workAdded : .workStarted, now: now)
                }
                lastWork[sessionKey] = now
                if child {
                    // A known type (review, plan/test) is reported once per
                    // session within `quietGap`, even alongside other
                    // sub-agent work; `other` never adds an event of its own.
                    let known = role.flatMap { $0 == .other ? nil : $0 }
                    let roleKey = known.map { "\($0.rawValue)|\(sessionKey)" }
                    let newRole = roleKey.map { !Self.isRecent(lastRoleStart[$0], now: now) } ?? false
                    if !Self.isRecent(lastChildWork[sessionKey], now: now) || newRole {
                        append(.subagentActive, now: now, role: role ?? .other)
                    }
                    lastChildWork[sessionKey] = now
                    if let roleKey { lastRoleStart[roleKey] = now }
                }
            }
        }
        bound()
    }

    /// Dated work marks of a committed non-live slice: suppress later
    /// "started"/"added" while recent; never an event.
    mutating func noteObservedWork(sessionKey: String, work: Date?, childWork: Date?, now: Date) {
        prune(now: now)
        func note(_ date: Date?, into map: inout [String: Date]) {
            guard let date, date <= now.addingTimeInterval(PetActivityObserver.maxFutureSkew),
                  Self.isRecent(date, now: now) else { return }
            map[sessionKey] = PetSessionActivityMarks.later(map[sessionKey], min(date, now))
        }
        note(PetSessionActivityMarks.later(work, childWork), into: &lastWork)
        note(childWork, into: &lastChildWork)
        bound()
    }

    /// Live completion reactions just committed by the same slice (the
    /// exact count `PetReactionLog.apply` created, never a capped history).
    mutating func appendCompletions(_ count: Int, now: Date) {
        guard count > 0 else { return }
        for _ in 0..<count { append(.subagentCompleted, now: now) }
        bound()
    }

    /// Events within `retention` of `now` (oldest first).
    /// A committed live slice overflowed: reported, never silently lost.
    mutating func noteOverflow(_ kind: PetObservationNoticeKind, now: Date) {
        notices.append(PetObservationNotice(kind: kind, at: now, sequence: nextNotice))
        nextNotice &+= 1
        if notices.count > Self.maxNotices { notices.removeFirst(notices.count - Self.maxNotices) }
    }

    /// Notices within `retention` of `now` (oldest first).
    func recentNotices(now: Date) -> [PetObservationNotice] {
        var recent = notices.filter { now.timeIntervalSince($0.at) <= Self.retention && $0.at <= now.addingTimeInterval(1) }
        // The newest is always carried, so no notice can vanish unnoticed.
        if let newest = notices.last, recent.last != newest { recent.append(newest) }
        return recent
    }

    func recent(now: Date) -> [PetLiveEvent] {
        events.filter { now.timeIntervalSince($0.at) <= Self.retention && $0.at <= now.addingTimeInterval(1) }
    }

    mutating func prune(now: Date) {
        let newest = notices.last
        notices.removeAll { now.timeIntervalSince($0.at) > Self.retention && $0 != newest }
        otherEvents.removeAll { now.timeIntervalSince($0.at) > Self.retention }
        completionEvents.removeAll { now.timeIntervalSince($0.at) > Self.retention }
        lastWork = lastWork.filter { Self.isRecent($0.value, now: now) }
        lastChildWork = lastChildWork.filter { Self.isRecent($0.value, now: now) }
        lastRoleStart = lastRoleStart.filter { Self.isRecent($0.value, now: now) }
    }

    mutating func removeAll() {
        notices.removeAll()
        otherEvents.removeAll()
        completionEvents.removeAll()
        lastWork.removeAll()
        lastChildWork.removeAll()
        lastRoleStart.removeAll()
    }

    private static func isRecent(_ date: Date?, now: Date) -> Bool {
        guard let date else { return false }
        return now.timeIntervalSince(date) <= Self.quietGap
    }

    private mutating func append(_ kind: PetExpressionEvent, now: Date, role: PetAgentRole? = nil) {
        let event = PetLiveEvent(kind: kind, at: now, token: nextToken, agentRole: role)
        if kind == .subagentCompleted { completionEvents.append(event) } else { otherEvents.append(event) }
        nextToken &+= 1
    }

    private mutating func bound() {
        if otherEvents.count > Self.maxEvents { otherEvents.removeFirst(otherEvents.count - Self.maxEvents) }
        if completionEvents.count > Self.maxCompletionEvents {
            completionEvents.removeFirst(completionEvents.count - Self.maxCompletionEvents)
        }
        lastWork = Self.capped(lastWork)
        lastChildWork = Self.capped(lastChildWork)
        lastRoleStart = Self.capped(lastRoleStart, limit: Self.maxSessions * 2)
    }

    private static func capped(_ map: [String: Date], limit: Int = maxSessions) -> [String: Date] {
        guard map.count > limit else { return map }
        let keep = map.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(limit)
        return Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }
}
