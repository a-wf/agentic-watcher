import Foundation

// Pet reactions: short, anonymous acknowledgments of a narrowly verified
// sub-agent completion, read from session logs the collector already
// ingests. Memory only (no store schema change); applied only after the
// slice's store commit succeeds; shown only when the user opts in.
//
// Evidence (record shapes verified in `SessionEventAdapter`'s follow-up
// documentation; no new event semantics):
// - `subagent.completed` with a top-level `agentId` (the sub-agent) and a
//   `data.toolCallId` (the spawning `task` call): a completion. A root
//   record (no `agentId`) or a malformed `agentId`/`toolCallId` is ignored.
// - `system.notification` whose `data.kind.type` is `agent_completed`, with
//   `data.kind.agentId`: a completion only when that agent is already
//   linked, without conflict, to an invocation of the same session (stored
//   follow-up state plus this slice); otherwise omitted (it cannot be
//   scoped). A present but malformed top-level `agentId` rejects it.
// - `agent_idle` is idle evidence only and is never a completion.
// - `tool.execution_start` of `write_agent` with `data.arguments.agent_id`
//   (a verified resume) re-arms that agent, so the completion of a resumed
//   follow-up turn may react again. Otherwise one agent reacts at most once:
//   a `subagent.completed` and an `agent_completed` for the same agent are
//   one completion, in either order.
// Only `type`, the top-level `agentId`, `data.toolCallId`, `data.kind.type`,
// `data.kind.agentId`, `data.toolName`, `data.arguments.agent_id` and
// `timestamp` are read; agent IDs are hashed per session immediately. No
// prompt, description, notification text or tool argument is kept.
//
// Not implemented as reactions: `subagent.failed` (it only ends that
// actor's activity in `PetActivity.swift`), errors and permission prompts.
// Foreground/session idle and open `ask_user` questions come only from the
// optional native feed (`PetNativeFeed.swift`), never from these logs.
// (Agent *types* of live sub-agent starts are categorized separately, by
// exact name only: `PetAgentRole.swift`.) A completion never closes, idles
// or finishes a session, and never implies all work is done; on the pet it
// queues one finite reaction (`PetVisualRhythm`).
//
// Live boundary: the collector marks a slice live only when it continues a
// read of the same file identity and generation that was verified caught up
// in this process (memory only), from exactly that offset. History,
// first reads, restarts, rewrites/rotations, rediscovered files, bootstraps
// and backfills are never live; a rolled-back slice publishes nothing and
// its retry re-derives the same signals once. A live completion also needs
// a valid timestamp at most `maxRecordAge` old. A record that was already
// present as an unterminated tail at verification time stays history when
// its newline (or the rest of it) arrives later; only the first record of a
// slice can be such a record. If that first line turns out blank, the next
// record is conservatively treated as history too. A complete listing that
// no longer contains a log, or an unavailable session root, ends its live
// proof.

/// Anonymous reaction kinds (only one is verified).
public enum PetReactionKind: String, Sendable, Equatable {
    case subagentCompleted
}

/// One acknowledgment: kind, detection time and an anonymous sequence token.
public struct PetReaction: Sendable, Equatable {
    public let kind: PetReactionKind
    /// Collector pass time when the completion was committed.
    public let at: Date
    /// Increases per reaction within one app run; carries no identity.
    public let token: UInt64

    public init(kind: PetReactionKind, at: Date, token: UInt64) {
        self.kind = kind
        self.at = at
        self.token = token
    }

    /// How long the pet acknowledges a reaction.
    public static let displayLifetime: TimeInterval = 8
}

/// Per-slice, in-order signals (staged; applied only after commit).
struct PetReactionObserver {
    enum Source: Equatable {
        case subagentCompleted
        case notificationCompleted
    }

    enum Signal: Equatable {
        case completion(agent: String, at: Date, source: Source)
        case resume(agent: String, at: Date)
    }

    /// Bound per slice; beyond it the slice reacts to nothing.
    static let maxSignals = 256

    private(set) var signals: [Signal] = []
    private(set) var overflowed = false
    /// Signals before this index came from records whose bytes existed
    /// before live proof (see `PetLiveBoundary.historicalEnd`): they update
    /// dedup but never react, even in a live slice.
    private(set) var historicalPrefix = 0

    /// - Parameter historical: the record began in bytes that were already
    ///   present (as an unterminated tail) when the log was verified caught
    ///   up; only the first record of a slice can be.
    mutating func observe(_ object: [String: Any], sessionKey: String, now: Date, historical: Bool = false) {
        defer { if historical { historicalPrefix = signals.count } }
        guard let type = object["type"] as? String else { return }
        let signal: Signal?
        switch type {
        case SessionEventAdapter.EventType.subagentCompleted:
            signal = Self.subagentCompletion(object, sessionKey: sessionKey, now: now)
        case SessionEventAdapter.EventType.systemNotification:
            signal = Self.notificationCompletion(object, sessionKey: sessionKey, now: now)
        case SessionEventAdapter.EventType.toolExecutionStart:
            signal = Self.resume(object, sessionKey: sessionKey, now: now)
        default:
            signal = nil
        }
        guard let signal else { return }
        guard signals.count < Self.maxSignals else {
            overflowed = true
            return
        }
        signals.append(signal)
    }

    static let completedNotificationKind = "agent_completed"

    /// Valid timestamp no more than `PetActivityObserver.maxFutureSkew` ahead.
    private static func timestamp(_ object: [String: Any], now: Date) -> Date? {
        JSONFields.isoDate(object["timestamp"])
            .flatMap { $0 <= now.addingTimeInterval(PetActivityObserver.maxFutureSkew) ? $0 : nil }
    }

    private static func subagentCompletion(_ object: [String: Any], sessionKey: String, now: Date) -> Signal? {
        guard let agent = JSONFields.identifier(object["agentId"]),
              JSONFields.identifier(JSONFields.dictionary(object["data"])?["toolCallId"]) != nil,
              let at = timestamp(object, now: now) else { return nil }
        return .completion(
            agent: SessionEventAdapter.agentDigest(sessionKey: sessionKey, agentId: agent), at: at,
            source: .subagentCompleted
        )
    }

    private static func notificationCompletion(_ object: [String: Any], sessionKey: String, now: Date) -> Signal? {
        if let attribution = object["agentId"], JSONFields.identifier(attribution) == nil { return nil }
        guard let kind = JSONFields.dictionary(JSONFields.dictionary(object["data"])?["kind"]),
              kind["type"] as? String == completedNotificationKind,
              let target = JSONFields.identifier(kind["agentId"]),
              let at = timestamp(object, now: now) else { return nil }
        return .completion(
            agent: SessionEventAdapter.agentDigest(sessionKey: sessionKey, agentId: target), at: at,
            source: .notificationCompleted
        )
    }

    private static func resume(_ object: [String: Any], sessionKey: String, now: Date) -> Signal? {
        guard let data = JSONFields.dictionary(object["data"]),
              JSONFields.label(data["toolName"]) == SessionEventAdapter.FollowUpField.resumeToolName,
              let target = JSONFields.identifier(SessionEventAdapter.argumentsObject(data["arguments"])?["agent_id"]),
              let at = timestamp(object, now: now) else { return nil }
        return .resume(agent: SessionEventAdapter.agentDigest(sessionKey: sessionKey, agentId: target), at: at)
    }
}

/// Collector-owned, bounded, memory-only reaction state.
struct PetReactionLog {
    /// Completions older than this (record time) never react.
    static let maxRecordAge: TimeInterval = 90
    /// Reactions kept for snapshots.
    static let retention: TimeInterval = 30
    static let maxReactions = 8
    /// Per-agent dedup entries (digests only); older or excess are dropped.
    static let dedupLifetime: TimeInterval = 3_600
    static let dedupCapacity = 512

    private struct Entry {
        var lastCompletionAt: Date
        /// A verified resume newer than the last completion was seen.
        var armed: Bool
        var touchedAt: Date
    }

    private(set) var reactions: [PetReaction] = []
    private var dedup: [String: Entry] = [:]
    private var nextToken: UInt64 = 1

    var dedupCount: Int { dedup.count }

    /// Applies one committed slice's signals in record order. Returns how
    /// many new reactions it created (independent of the `maxReactions`
    /// display history, which keeps only the latest few).
    /// - Parameters:
    ///   - live: the slice continues a verified caught-up read (see file doc).
    ///   - isScoped: whether a notification target is linked, without
    ///     conflict, to an invocation of the slice's session.
    @discardableResult
    mutating func apply(
        _ observer: PetReactionObserver, live: Bool, now: Date, isScoped: (String) -> Bool
    ) -> Int {
        prune(now: now)
        guard !observer.overflowed else { return 0 }
        var created = 0
        for (index, signal) in observer.signals.enumerated() {
            let reacts = live && index >= observer.historicalPrefix
            switch signal {
            case .resume(let agent, let at):
                guard var entry = dedup[agent], at > entry.lastCompletionAt else { continue }
                entry.armed = true
                entry.touchedAt = now
                dedup[agent] = entry
            case .completion(let agent, let at, let source):
                if source == .notificationCompleted, !isScoped(agent) { continue }
                guard now.timeIntervalSince(at) <= Self.dedupLifetime else { continue }
                if let entry = dedup[agent], !(entry.armed && at > entry.lastCompletionAt) { continue }
                dedup[agent] = Entry(lastCompletionAt: at, armed: false, touchedAt: now)
                guard reacts, now.timeIntervalSince(at) <= Self.maxRecordAge else { continue }
                reactions.append(PetReaction(kind: .subagentCompleted, at: now, token: nextToken))
                nextToken &+= 1
                created += 1
            }
        }
        if reactions.count > Self.maxReactions { reactions.removeFirst(reactions.count - Self.maxReactions) }
        if dedup.count > Self.dedupCapacity {
            let keep = dedup.sorted { lhs, rhs in
                lhs.value.touchedAt != rhs.value.touchedAt ? lhs.value.touchedAt > rhs.value.touchedAt : lhs.key < rhs.key
            }.prefix(Self.dedupCapacity)
            dedup = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        return created
    }

    /// Reactions detected within `retention` of `now` (oldest first).
    func recent(now: Date) -> [PetReaction] {
        reactions.filter { now.timeIntervalSince($0.at) <= Self.retention && $0.at <= now.addingTimeInterval(1) }
    }

    mutating func prune(now: Date) {
        reactions.removeAll { now.timeIntervalSince($0.at) > Self.retention }
        let cutoff = now.addingTimeInterval(-Self.dedupLifetime)
        dedup = dedup.filter { $0.value.touchedAt >= cutoff }
    }

    mutating func removeAll() {
        reactions.removeAll()
        dedup.removeAll()
    }
}

/// Memory-only proof that a session log was read to its end in this
/// process: identity, generation and the committed offset to continue from.
/// Dropped when a complete listing no longer contains the log (or the
/// session root cannot be opened), so a rediscovered log, even with the
/// same inode, is history until it is caught up again.
struct PetLiveBoundary: Equatable {
    let identity: FileIdentity
    let generation: Int
    let offset: Int64
    /// End of the bytes that existed before live proof. When greater than
    /// `offset`, an unterminated tail at `offset` was already present (e.g.
    /// a complete JSON object still missing its newline), so the record that
    /// starts at `offset` is history even after more bytes arrive. Bytes
    /// first examined by a live slice never move it forward.
    let historicalEnd: Int64

    /// Whether the record starting at `offset` (the first of the next
    /// slice) began in historical bytes.
    var firstRecordIsHistorical: Bool { historicalEnd > offset }

    static let capacity = 4_096
}
