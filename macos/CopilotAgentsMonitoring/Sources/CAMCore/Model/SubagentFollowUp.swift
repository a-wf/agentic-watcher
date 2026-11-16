import Foundation

// MARK: - Follow-up (resumed background) sub-agents

/// Kind of evidence that a completed sub-agent is active again.
public enum SubagentFollowUpEvidence: String, Sendable, Equatable {
    /// A `write_agent` tool start targeting the agent (resume request).
    case resume
    /// An agent-tagged event (tool start, turn start, usage record) after
    /// the agent's last close.
    case activity
}

/// Overlay on a terminal `InvocationSnapshot` whose agent shows follow-up
/// evidence (resume or later activity) newer than its latest close, within
/// `SubagentFollowUpState.defaultTimeout`, and with no shutdown recorded at
/// or after that evidence. The original lifecycle `state` is unchanged.
/// This is evidence of recent records, not proof the agent is still running.
public struct SubagentFollowUp: Sendable, Equatable {
    /// Latest accepted resume or activity evidence time.
    public let lastEvidenceAt: Date
    /// Kind of the latest evidence (resume wins on equal times).
    public let latestEvidence: SubagentFollowUpEvidence
    /// Latest counted `write_agent` resume time (after the last close).
    public let resumedAt: Date?
    /// Latest counted attributed activity time (after the last close).
    public let lastActivityAt: Date?
    /// When the overlay lapses without newer evidence.
    public let expiresAt: Date
    public let timeout: TimeInterval
}

/// Persisted follow-up state for one (session, agent) pair, keyed by a
/// one-way digest of the agent ID (never the raw ID). Content-free: digests,
/// timestamps and flags only.
///
/// Signals are folded strictly in event (file) order across slices:
/// - evidence (resume / activity) is accepted only when it is not older than
///   the latest accepted close, so re-read or late older evidence cannot
///   resurrect a closed agent;
/// - a close is accepted only when it is not older than the latest accepted
///   evidence; an undated close still clears `pending` (conservative).
struct SubagentFollowUpState: Equatable {
    /// Named default: evidence older than this no longer counts as active.
    static let defaultTimeout: TimeInterval = 5 * 60
    /// Evidence dated later than `now` by more than this does not count yet
    /// (it was already accepted at ingest within `maxFutureSkew`).
    static let futureTolerance: TimeInterval = 60
    /// Activity (not resume) evidence within this long after the terminal
    /// record does not count: records written right after completion (e.g.
    /// a trailing usage record) are not a resume.
    static let activityGraceAfterEnd: TimeInterval = 2

    /// Invocation (task tool-call) digest the agent is linked to.
    var callDigest: String?
    /// The agent was linked to two different invocations: never shown.
    var linkConflict = false
    var resumeAt: Date?
    var activityAt: Date?
    var closeAt: Date?
    /// The latest accepted signal in event order is evidence, not a close.
    var pending = false

    var evidenceAt: Date? {
        switch (resumeAt, activityAt) {
        case let (r?, a?): return max(r, a)
        case let (r?, nil): return r
        case let (nil, a?): return a
        case (nil, nil): return nil
        }
    }

    /// Returns whether the state changed.
    mutating func link(callDigest digest: String) -> Bool {
        guard !linkConflict else { return false }
        if callDigest == nil {
            callDigest = digest
            return true
        }
        if callDigest != digest {
            linkConflict = true
            return true
        }
        return false
    }

    /// `date` must already be plausibility-checked by the caller.
    mutating func observeEvidence(_ kind: SubagentFollowUpEvidence, at date: Date) -> Bool {
        if let closeAt, date < closeAt { return false }
        let before = self
        pending = true
        switch kind {
        case .resume: resumeAt = max(resumeAt ?? date, date)
        case .activity: activityAt = max(activityAt ?? date, date)
        }
        return self != before
    }

    /// `date` is `nil` when missing or implausible.
    mutating func observeClose(at date: Date?) -> Bool {
        let before = self
        if let date {
            if let evidenceAt, date < evidenceAt { return false }
            closeAt = max(closeAt ?? date, date)
        }
        pending = false
        return self != before
    }

    /// Pure derivation of the overlay for one invocation.
    ///
    /// Active iff: linked without conflict, the latest accepted signal is
    /// evidence (`pending`), that evidence is not older than the latest
    /// close and is later than the invocation's terminal record (resume:
    /// strictly later; activity: more than `activityGraceAfterEnd` later, so
    /// records trailing the terminal record are not read as a resume), it is
    /// at most `timeout` old (and not more than `futureTolerance` ahead of
    /// `now`), and no session shutdown is recorded at or after it (an undated
    /// shutdown also suppresses).
    /// - Parameters:
    ///   - invocationOpen: lifecycle `open` (already in the active area).
    ///   - endedAt: the invocation's terminal record time.
    func overlay(
        invocationOpen: Bool,
        endedAt: Date?,
        shutdownRecords: Int64,
        lastShutdownAt: Date?,
        now: Date,
        timeout: TimeInterval = SubagentFollowUpState.defaultTimeout
    ) -> SubagentFollowUp? {
        guard !invocationOpen, !linkConflict, callDigest != nil, pending else { return nil }
        func counts(_ date: Date?, grace: TimeInterval) -> Date? {
            guard let date else { return nil }
            if let closeAt, date < closeAt { return nil }
            if let endedAt, date <= endedAt.addingTimeInterval(grace) { return nil }
            return date
        }
        let resume = counts(resumeAt, grace: 0)
        let activity = counts(activityAt, grace: Self.activityGraceAfterEnd)
        let evidence: Date
        let latest: SubagentFollowUpEvidence
        switch (resume, activity) {
        case let (r?, a?): (evidence, latest) = r >= a ? (r, .resume) : (a, .activity)
        case let (r?, nil): (evidence, latest) = (r, .resume)
        case let (nil, a?): (evidence, latest) = (a, .activity)
        case (nil, nil): return nil
        }
        if shutdownRecords > 0 {
            guard let lastShutdownAt, lastShutdownAt < evidence else { return nil }
        }
        let age = now.timeIntervalSince(evidence)
        guard age >= -Self.futureTolerance, age <= timeout else { return nil }
        return SubagentFollowUp(
            lastEvidenceAt: evidence, latestEvidence: latest, resumedAt: resume, lastActivityAt: activity,
            expiresAt: evidence.addingTimeInterval(timeout), timeout: timeout
        )
    }

    /// Overlay for an invocation given every stored agent state of its
    /// session: exactly one non-conflicting agent must be linked to the
    /// invocation; several agents linked to the same invocation, or any
    /// conflicting agent claiming it, is ambiguous and yields `nil`.
    static func overlay(
        for callDigest: String,
        states: [SubagentFollowUpState],
        invocationOpen: Bool,
        endedAt: Date?,
        shutdownRecords: Int64,
        lastShutdownAt: Date?,
        now: Date,
        timeout: TimeInterval = SubagentFollowUpState.defaultTimeout
    ) -> SubagentFollowUp? {
        let linked = states.filter { $0.callDigest == callDigest }
        guard linked.count == 1, let state = linked.first else { return nil }
        return state.overlay(
            invocationOpen: invocationOpen, endedAt: endedAt, shutdownRecords: shutdownRecords,
            lastShutdownAt: lastShutdownAt, now: now, timeout: timeout
        )
    }
}

struct FollowUpKey: Hashable {
    let sessionKey: String
    /// One-way digest of the source `agentId` (see
    /// `SessionEventAdapter.agentDigest`); the raw ID is never persisted.
    let agentDigest: String
}
