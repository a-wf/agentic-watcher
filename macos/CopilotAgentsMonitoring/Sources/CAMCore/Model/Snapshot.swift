import Foundation

/// Lifecycle state derived only from explicit records joined by equal
/// `toolCallId` within one session (rule J1). There is no `running` state:
/// a start without a terminal record is `open`, nothing more.
public enum InvocationState: String, Sendable, CaseIterable {
    case open
    case completed
    case failed
    /// Both completed and failed records were observed for one invocation.
    case conflicting
    /// A terminal record without an observed start.
    case unmatchedCompleted
    case unmatchedFailed

    public var displayName: String {
        switch self {
        case .open: return "Open · completion not observed"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .conflicting: return "Conflicting terminal records"
        case .unmatchedCompleted: return "Completed · start not observed"
        case .unmatchedFailed: return "Failed · start not observed"
        }
    }

    public var shortName: String {
        switch self {
        case .open: return "Open"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .conflicting: return "Conflicting"
        case .unmatchedCompleted: return "Completed*"
        case .unmatchedFailed: return "Failed*"
        }
    }

    static func derive(starts: Int64, completions: Int64, failures: Int64) -> InvocationState {
        if completions > 0 && failures > 0 { return .conflicting }
        if starts > 0 {
            if completions > 0 { return .completed }
            if failures > 0 { return .failed }
            return .open
        }
        if completions > 0 { return .unmatchedCompleted }
        return .unmatchedFailed
    }
}

/// Main-session status derived only from explicit `session.shutdown` records
/// in the records read (retained aggregates) and, for sessions with a
/// recorded shutdown, root start/resume lifecycle evidence
/// (`MainSessionLifecycle`). Like `InvocationState` there is no
/// running/working state: freshness, age, generic later records and open
/// sub-agents never change it, and a shutdown or resume record is evidence
/// of the record only, not proof that the Copilot process has exited or is
/// running.
public enum MainSessionStatus: String, Sendable, CaseIterable {
    /// No records have been read for this session, so nothing is known.
    case notObserved
    /// Records were read and none is a `session.shutdown`.
    case openShutdownNotObserved
    /// At least one `session.shutdown` record was read, and no record with a
    /// later timestamp than the latest shutdown is known (including when
    /// either timestamp is missing).
    case shutdownObserved
    /// At least one `session.shutdown` record was read, and both the latest
    /// shutdown and the latest event have timestamps with the latest event
    /// strictly later.
    case shutdownObservedWithLaterEvents
    /// At least one `session.shutdown` record was read, but a root
    /// `session.resume`/`session.start` record is dated strictly after every
    /// recorded shutdown, lifecycle reconstruction is complete and no main
    /// shutdown is undated/uncertain (see
    /// `MainSessionLifecycle.reopensAfterRecordedShutdown`). Not a running
    /// state: the session may have ended without a recorded shutdown.
    case reopenedNoShutdownSinceOpening

    public var displayName: String {
        switch self {
        case .notObserved: return "Session status not observed"
        case .openShutdownNotObserved: return "Open · shutdown not observed"
        case .shutdownObserved: return "Shutdown observed"
        case .shutdownObservedWithLaterEvents: return "Shutdown observed · later events recorded"
        case .reopenedNoShutdownSinceOpening: return "Reopened · no shutdown since recorded resume/start"
        }
    }

    public var shortName: String {
        switch self {
        case .notObserved: return "Not observed"
        // Not "Open": a bare "Open" chip could read as a live/running state.
        case .openShutdownNotObserved: return "No shutdown"
        case .shutdownObserved: return "Shutdown"
        case .shutdownObservedWithLaterEvents: return "Shutdown*"
        case .reopenedNoShutdownSinceOpening: return "No shutdown since resume"
        }
    }

    /// Counted by the menu bar: records were read and no shutdown record
    /// applies, either because none was read or because a later recorded
    /// resume/start reopened the session. Not a working/running count.
    public var countsAsMainSessionWithoutShutdown: Bool {
        self == .openShutdownNotObserved || self == .reopenedNoShutdownSinceOpening
    }
}

/// Main-session lifecycle evidence for one session (schema v7): root
/// `session.start` / `session.resume` and `session.shutdown` records only
/// (no top-level `agentId`), timestamps and flags only.
public struct MainSessionLifecycle: Sendable, Equatable {
    public enum Reconstruction: String, Sendable, Equatable {
        /// Every record read from this session's log was lifecycle-checked.
        case complete
        /// Records read before lifecycle evidence existed are still being
        /// re-read (bounded backfill).
        case pending
        /// Records read before lifecycle evidence existed can no longer be
        /// re-read (log gone, replaced or rewritten), or no lifecycle
        /// evidence was ever recorded for this session.
        case unavailable
    }

    /// Latest validly dated root start/resume record.
    public var latestOpeningAt: Date?
    /// Latest validly dated root shutdown record.
    public var latestShutdownAt: Date?
    /// At least one root shutdown record was read.
    public var shutdownObserved: Bool
    /// A root shutdown without a valid timestamp was read, or a skipped
    /// oversize record may have been one.
    public var shutdownTimestampUncertain: Bool
    public var reconstruction: Reconstruction

    public init(
        latestOpeningAt: Date? = nil,
        latestShutdownAt: Date? = nil,
        shutdownObserved: Bool = false,
        shutdownTimestampUncertain: Bool = false,
        reconstruction: Reconstruction = .unavailable
    ) {
        self.latestOpeningAt = latestOpeningAt
        self.latestShutdownAt = latestShutdownAt
        self.shutdownObserved = shutdownObserved
        self.shutdownTimestampUncertain = shutdownTimestampUncertain
        self.reconstruction = reconstruction
    }

    /// No lifecycle evidence recorded (never reopens).
    public static let notRecorded = MainSessionLifecycle()

    /// Whether a recorded opening reopens a session that has shutdown
    /// records. All must hold (equal or missing timestamps never reopen):
    /// reconstruction complete; a root shutdown observed with a valid
    /// timestamp and none uncertain; a valid opening strictly later than the
    /// latest root shutdown and than `accountedLastShutdownAt` (the latest
    /// dated shutdown of any kind in the accounting aggregates, when known).
    public func reopensAfterRecordedShutdown(accountedLastShutdownAt: Date?) -> Bool {
        guard reconstruction == .complete, shutdownObserved, !shutdownTimestampUncertain,
              let opening = latestOpeningAt, let shutdown = latestShutdownAt, opening > shutdown else { return false }
        if let accounted = accountedLastShutdownAt, !(opening > accounted) { return false }
        return true
    }
}

/// Values reported on a sub-agent start record, not proof of the
/// configuration in effect or of Fusion participation.
public enum ModelSelectionOrigin: String, Sendable {
    case sessionInheritance = "session_inheritance"
    case explicitOverride = "explicit_override"
    case configuredRequired = "configured_required"
    case configuredPreference = "configured_preference"
    case agentDefinitionDefault = "agent_definition_default"
    case unknown
}

public struct InvocationSnapshot: Identifiable, Sendable {
    public let id: String
    /// 1-based order within the session (by observed start time, then first
    /// storage). Display label only.
    public let ordinal: Int
    public let agentName: String?
    public let agentDisplayName: String?
    /// Valid model named in the sub-agent's terminal record (self-report),
    /// or the first reported start model until a terminal model is available.
    /// Never inferred from the parent session or requested task configuration.
    public let model: String?
    public let state: InvocationState
    /// Open, and a session shutdown record with a later timestamp exists.
    /// Timestamps must be present on both; otherwise this stays false.
    public let shutdownRecordedAfterStart: Bool
    public let repeatedLifecycleRecords: Bool
    public let startedAt: Date?
    public let endedAt: Date?
    public let selfReportedDurationMs: Int64?
    public let selfReportedTotalTokens: Int64?
    /// The spawning `tool.execution_start` with the same `toolCallId` was read
    /// during this app run (rule J2). `false` means "not observed this run".
    public let spawningToolStartObserved: Bool
    public let agentDescription: DetailText
    public let taskTitle: DetailText
    public let assignment: DetailText
    /// Follow-up overlay (resumed background agent with recent evidence;
    /// see `SubagentFollowUp`). Only on non-open invocations; `state` keeps
    /// the original lifecycle.
    public var followUp: SubagentFollowUp? = nil
    /// Both fields are from the same start record. They are separate from
    /// `model`, which a later terminal record may replace.
    public var startRecordModel: String? = nil
    public var startSelectionOrigin: ModelSelectionOrigin? = nil
    /// Whether start-event metadata was captured, including absent fields.
    /// False does not establish that no start event occurred.
    public var startMetadataObserved: Bool = false

    /// Terminal lifecycle but active again by follow-up evidence.
    public var isFollowUpActive: Bool { followUp != nil && state != .open }

    /// Belongs to the active area: open lifecycle or follow-up active.
    public var isInActiveArea: Bool { state == .open || isFollowUpActive }
}

public struct ModelObservation: Sendable, Hashable {
    public let model: String
    public let evidence: ModelEvidence
    public let lastObservedAt: Date?
}

public struct UsageLine: Identifiable, Sendable {
    public var id: String { "\(basis.rawValue)|\(sessionKey ?? "-")|\(model ?? "-")" }
    public let basis: UsageBasis
    /// Only for usage not matched to a listed session: the explicit key, or
    /// `nil` when unattributed.
    public let sessionKey: String?
    /// `nil` when the source did not name a model.
    public let model: String?
    public let totals: UsageTotals
}

/// Read progress for one session's event log.
public enum SessionReadState: Sendable, Equatable {
    /// Read to the end of the file as of the last pass.
    case caughtUp
    /// Read to the last complete record; unterminated trailing bytes wait.
    case pendingTail(bytes: Int64)
    /// More bytes remain; the next passes continue (bounded per pass).
    case backfilling(remainingBytes: Int64)
    /// Skipping a record larger than the configured bound.
    case skippingOversizeRecord
    /// The file could not be read this pass.
    case unreadable(SourceRejection)
    /// No longer present in the source root (history retained).
    case sourceNotPresent
    /// Not reached this pass because the directory listing was incomplete
    /// (entry limit or listing failure); stored history is shown.
    case notListedThisPass
}

public struct SessionSnapshot: Identifiable, Sendable {
    public var id: String { key }
    /// Session directory name.
    public let key: String
    /// Sanitized metadata name observed this run; never persisted. Resolved
    /// in precedence order: saved name (`~/.copilot-sessions`), then root
    /// `workspace.yaml` `name`, then root `summary`. See `titleSource`.
    public var observedTitle: BoundedText? = nil
    /// Which metadata source produced `observedTitle` (`nil` when absent).
    public var titleSource: SessionTitleSource? = nil
    /// Short excerpt (≤ 50 Unicode scalars) of the first eligible candidate
    /// `user.message` record, read during this app run only. Memory only;
    /// never persisted. See `MainTaskExcerpt`.
    public var mainTaskExcerpt: DetailText = .notCaptured
    public let firstEventAt: Date?
    public let lastEventAt: Date?
    public let records: Int64
    public let latestSelectedModel: String?
    public let models: [ModelObservation]
    public let shutdownRecords: Int64
    public let lastShutdownAt: Date?
    public let invocations: [InvocationSnapshot]
    /// Per-call usage over retained history, one line per (basis, model).
    public let perCallUsage: [UsageLine]
    /// Latest session-summary self-report, one line per model.
    public let summaryUsage: [UsageLine]
    /// Sum of the latest per-invocation `totalTokens` self-reports.
    public let subagentSelfReportedTotal: TokenStat
    public let readState: SessionReadState
    /// Root start/resume/shutdown evidence (schema v7). Only consulted when
    /// shutdown records exist; see `mainStatus`.
    public var mainLifecycle: MainSessionLifecycle = .notRecorded
    /// Native observer overlay of the latest pass (memory only): present
    /// only while a fresh, validated feed matched this session exactly.
    /// Separate from the recorded lifecycle: it never changes `mainStatus`,
    /// invocation states, usage totals or anything stored. `nil` (stale,
    /// disconnected, refused, overflowed, unmatched, off or absent feed)
    /// means the session shows log evidence only.
    public var observer: SessionObserverOverlay? = nil

    public var openInvocations: Int { invocations.filter { $0.state == .open }.count }
    /// Terminal invocations currently active by follow-up evidence.
    public var followUpActiveInvocations: Int { invocations.filter(\.isFollowUpActive).count }
    /// Open plus follow-up-active invocations (the active area).
    public var activeInvocations: Int { invocations.filter(\.isInActiveArea).count }

    /// Display title by precedence: metadata title (saved name > workspace
    /// `name` > workspace `summary`), then the first-message excerpt. `nil`
    /// means the UI falls back to the session ID. Memory-only values.
    public var resolvedTitle: (text: String, source: SessionTitleSource)? {
        if let observedTitle {
            return (observedTitle.text, titleSource ?? .workspaceName)
        }
        if case .observed(let excerpt) = mainTaskExcerpt {
            return (excerpt.text, .firstMessage)
        }
        return nil
    }

    /// The first-message excerpt only when it adds information beyond the
    /// displayed title (suppressed when it is the title or equal to it).
    public var distinctTaskExcerpt: BoundedText? {
        guard case .observed(let excerpt) = mainTaskExcerpt else { return nil }
        return resolvedTitle?.text == excerpt.text ? nil : excerpt
    }

    /// Stable partitions of the observed order; no lifecycle state is inferred.
    public var openAgents: [InvocationSnapshot] { invocations.filter { $0.state == .open } }
    /// Active area: open and follow-up-active invocations, observed order.
    public var activeAgents: [InvocationSnapshot] { invocations.filter(\.isInActiveArea) }
    /// Follow-up-active invocations are shown in the active area instead.
    public var problemAgents: [InvocationSnapshot] {
        invocations.filter {
            !$0.isFollowUpActive && ($0.state == .failed || $0.state == .conflicting || $0.state == .unmatchedFailed)
        }
    }
    /// Follow-up-active invocations are excluded while active.
    public var completedAgents: [InvocationSnapshot] {
        invocations.filter { !$0.isFollowUpActive && ($0.state == .completed || $0.state == .unmatchedCompleted) }
    }

    /// Status of the main session itself, derived only from existing
    /// aggregates (record count, shutdown records and their timestamps) and,
    /// when shutdown records exist, root lifecycle evidence. Never inferred
    /// from freshness, age, generic later records or open sub-agents; see
    /// `MainSessionStatus`.
    public var mainStatus: MainSessionStatus {
        if shutdownRecords > 0 {
            if mainLifecycle.reopensAfterRecordedShutdown(accountedLastShutdownAt: lastShutdownAt) {
                return .reopenedNoShutdownSinceOpening
            }
            if let lastShutdownAt, let lastEventAt, lastEventAt > lastShutdownAt {
                return .shutdownObservedWithLaterEvents
            }
            return .shutdownObserved
        }
        return records > 0 ? .openShutdownNotObserved : .notObserved
    }

    public func isOpenOrRecentlyUpdated(now: Date) -> Bool {
        if activeInvocations > 0 { return true }
        guard let lastEventAt else { return false }
        let age = now.timeIntervalSince(lastEventAt)
        return age >= 0 && age <= 15 * 60
    }

    /// Sessions with active (open or follow-up-active) invocations precede
    /// recent ones; newest first, then key.
    public static func grouped(
        _ sessions: [SessionSnapshot], now: Date
    ) -> (openOrRecent: [SessionSnapshot], earlier: [SessionSnapshot]) {
        let ordered = sessions.sorted { lhs, rhs in
            let leftOpen = lhs.activeInvocations > 0
            let rightOpen = rhs.activeInvocations > 0
            if leftOpen != rightOpen { return leftOpen }
            let leftDate = lhs.lastEventAt ?? .distantPast
            let rightDate = rhs.lastEventAt ?? .distantPast
            return leftDate != rightDate ? leftDate > rightDate : lhs.key < rhs.key
        }
        return (
            ordered.filter { $0.isOpenOrRecentlyUpdated(now: now) },
            ordered.filter { !$0.isOpenOrRecentlyUpdated(now: now) }
        )
    }
}

public enum CoverageLevel: String, Sendable {
    /// Every discovered in-window file was read to its end with no skipped,
    /// malformed, unrecognized, or refused input. This does not mean the
    /// source records every event (some are documented as not persisted).
    case complete
    case partial
    case unavailable
}

public struct SourceCoverage: Sendable, Identifiable {
    public var id: String { kind.rawValue }
    public let kind: SourceKind
    public var rootStatus: RootStatus
    public var filesDiscovered = 0
    public var filesTracked = 0
    public var filesExcludedByWindow = 0
    public var rejected: [SourceRejection: Int] = [:]
    public var enumerationTruncated = false
    public var enumerationFailed = false
    public var directoriesWithoutEventsFile = 0
    public var ignoredEntries = 0
    public var totalBytes: Int64 = 0
    public var committedBytes: Int64 = 0
    public var pendingBackfillBytes: Int64 = 0
    public var filesWithPendingTail = 0
    public var filesSkippingOversize = 0
    public var counters = SourceCounters()
    public var generationResets = 0
    public var level: CoverageLevel = .unavailable
    public var reasons: [String] = []

    init(kind: SourceKind, rootStatus: RootStatus) {
        self.kind = kind
        self.rootStatus = rootStatus
    }

    mutating func finalize() {
        guard rootStatus == .available else {
            level = .unavailable
            reasons = ["Root \(rootStatus.displayText)"]
            return
        }
        var out: [String] = []
        if enumerationFailed { out.append("Directory listing failed") }
        if enumerationTruncated { out.append("Entry limit reached; some files not listed") }
        if filesExcludedByWindow > 0 { out.append("\(filesExcludedByWindow) file(s) older than the backfill window not read") }
        let refused = rejected.values.reduce(0, +)
        if refused > 0 { out.append("\(refused) entr(y/ies) refused") }
        if pendingBackfillBytes > 0 { out.append("Backfill in progress") }
        if filesWithPendingTail > 0 { out.append("\(filesWithPendingTail) file(s) end in an unterminated record") }
        if filesSkippingOversize > 0 || counters.oversize > 0 { out.append("\(counters.oversize) record(s) over the size bound skipped") }
        if counters.malformed + counters.nonObject > 0 { out.append("\(counters.malformed + counters.nonObject) malformed record(s)") }
        if counters.unrecognized > 0 { out.append("\(counters.unrecognized) record(s) with unrecognized shape") }
        if counters.missingIdentifier > 0 { out.append("\(counters.missingIdentifier) record(s) missing an identifier") }
        if counters.cappedRecords > 0 {
            out.append("\(counters.cappedRecords) per-record bound occurrence(s) (spans, attributes, or models); excess skipped")
        }
        if generationResets > 0 { out.append("\(generationResets) file replacement/truncation(s) re-read; totals may overlap") }
        reasons = out
        level = out.isEmpty ? .complete : .partial
    }
}

public struct DailyUsage: Identifiable, Sendable {
    public var id: Date { day }
    /// Local start of day.
    public let day: Date
    public let measured: UsageTotals
    public let eventCalls: UsageTotals
}

public enum StoreStatus: Sendable, Equatable {
    case persistent
    /// Persistent storage could not be opened; history lasts for this run.
    case inMemoryFallback(String)
    case inMemory
    case writeFailed(String)
    /// A requested reset did not delete stored history; it is unchanged.
    case resetFailed(String)
}

/// Where a session's display title came from. Display/provenance only;
/// never persisted.
public enum SessionTitleSource: String, Sendable, CaseIterable {
    /// Exact session-ID row in `~/.copilot-sessions` (copilot-s saved name).
    case savedName
    /// Root `name` in `<session>/workspace.yaml`.
    case workspaceName
    /// Root `summary` in `<session>/workspace.yaml`.
    case workspaceSummary
    /// Excerpt of the first eligible candidate `user.message` read this run.
    case firstMessage

    public var displayName: String {
        switch self {
        case .savedName: return "saved name (~/.copilot-sessions)"
        case .workspaceName: return "workspace name"
        case .workspaceSummary: return "workspace summary"
        case .firstMessage: return "first message excerpt"
        }
    }
}

/// State of the optional saved-names file `~/.copilot-sessions` as of the
/// latest pass. Counts and fixed reasons only; never names, IDs or paths.
public enum SavedNamesStatus: Error, Sendable, Equatable {
    public static let displayPath = "~/.copilot-sessions"

    /// Not attempted yet (before the first pass, or after a reset).
    case notChecked
    /// The file does not exist (normal when the toolkit is not used).
    case notPresent
    /// Read and parsed. `names` = names retained for currently eligible
    /// sessions; `skippedRows` = malformed, overlong or non-UTF-8 rows;
    /// `entryLimitReached` = further eligible names were not retained.
    case loaded(names: Int, skippedRows: Int, entryLimitReached: Bool)
    /// Larger than the byte bound; no saved names are used.
    case tooLarge
    /// Refused by the guarded open or the stable-read check; no saved names.
    case refused(SourceRejection)
    case homeUnavailable

    /// Whether saved names may be missing although the file may hold some.
    public var isDegraded: Bool {
        switch self {
        case .notChecked, .notPresent: return false
        case .loaded(_, let skipped, let limited): return skipped > 0 || limited
        case .tooLarge, .refused, .homeUnavailable: return true
        }
    }

    public var displayText: String {
        switch self {
        case .notChecked: return "not checked yet"
        case .notPresent: return "not present"
        case .loaded(let names, let skipped, let limited):
            var parts = ["\(names) saved name(s) for listed sessions"]
            if skipped > 0 { parts.append("\(skipped) unreadable row(s) skipped") }
            if limited { parts.append("entry limit reached; some names not used") }
            return parts.joined(separator: " · ")
        case .tooLarge: return "file over the size bound; saved names not used"
        case .refused(let reason): return "refused: \(reason.displayText); saved names not used"
        case .homeUnavailable: return "home directory unavailable"
        }
    }
}

public struct MonitorSnapshot: Sendable {
    public let generatedAt: Date
    public let passDuration: TimeInterval
    public let lastNewDataAt: Date?
    public let sessions: [SessionSnapshot]
    /// Measured usage whose explicit session key does not match a listed
    /// session, or that carries no session key at all.
    public let unmatchedMeasuredUsage: [UsageLine]
    /// Per-call usage since local midnight (hour-bucket aligned), all
    /// sessions, one line per (basis, model). Undated facts are excluded.
    public let todayPerCall: [UsageLine]
    /// Latest per-invocation self-reports whose terminal record is dated today.
    public let todaySubagentSelfReported: TokenStat
    public let daily: [DailyUsage]
    public let coverage: [SourceCoverage]
    /// Optional saved-names file state. Naming metadata only; it does not
    /// affect `overallCoverage`, which describes event/OTel ingestion.
    public var savedNames: SavedNamesStatus = .notChecked
    public let store: StoreStatus
    public let backfillInProgress: Bool
    public let settings: MonitorSettings
    /// Memory-only pet activity projection (no session keys; see
    /// `PetActivity.swift`). Never affects counts, coverage or accounting.
    public var petActivity: PetActivityFrame = .empty

    public var openInvocations: Int { sessions.reduce(0) { $0 + $1.openInvocations } }
    public var followUpActiveInvocations: Int { sessions.reduce(0) { $0 + $1.followUpActiveInvocations } }

    /// Recorded main sessions with no observed shutdown at all, not a
    /// working/running count. Empty sessions and any session with a shutdown
    /// (including reopened ones) are excluded. Kept for compatibility; the
    /// menu bar uses `mainSessionsWithoutShutdownSinceLatestOpening`.
    public var mainSessionsWithoutObservedShutdown: Int {
        sessions.filter { $0.mainStatus == .openShutdownNotObserved }.count
    }

    /// Menu-bar count: recorded main sessions with no shutdown record, plus
    /// those reopened by a recorded resume/start after every recorded
    /// shutdown (`MainSessionStatus.countsAsMainSessionWithoutShutdown`).
    /// Not a working/running count; sub-agents are never counted.
    public var mainSessionsWithoutShutdownSinceLatestOpening: Int {
        sessions.filter { $0.mainStatus.countsAsMainSessionWithoutShutdown }.count
    }

    /// The reopened subset of `mainSessionsWithoutShutdownSinceLatestOpening`.
    public var reopenedMainSessions: Int {
        sessions.filter { $0.mainStatus == .reopenedNoShutdownSinceOpening }.count
    }

    public var overallCoverage: CoverageLevel {
        if coverage.allSatisfy({ $0.level == .unavailable }) { return .unavailable }
        return coverage.allSatisfy({ $0.level == .complete }) ? .complete : .partial
    }
}

// MARK: - Tokens tab (usage-record basis only)

/// Period selector of the Tokens tab. Day = local calendar day, Month =
/// current local calendar month, Total = all retained history.
public enum TokenPeriod: String, CaseIterable, Sendable, Codable {
    case day
    case month
    case total
}

/// Usage-record sums for any grouping. Token fields are `TokenStat`s:
/// `known == 0` means unknown, never zero. Cache and reasoning are "of
/// which" breakdowns and are never added to input/output.
///
/// `input` includes cache-read and cache-write tokens, so
/// `displayedTokens` (input + output) equals Copilot's billed token total:
/// uncached input + cached input + cache write + output.
public struct TokenCounts: Sendable, Equatable {
    /// Usage records (model calls) contributing.
    public var calls: Int64 = 0
    public var input = TokenStat()
    public var output = TokenStat()
    public var cacheRead = TokenStat()
    public var cacheWrite = TokenStat()
    public var reasoning = TokenStat()
    public var durationMs = TokenStat()
    /// Output tokens of calls that reported both output and duration, and
    /// the summed duration of those calls (throughput numerator/denominator).
    public var timedOutput: Int64 = 0
    public var timedDurationMs: Int64 = 0
    /// Calls that carried a Copilot billed amount (`totalNanoAiu`), the sum
    /// of those amounts in nano-AIU, and those calls' displayed tokens
    /// (input + output). `billedCalls ≤ calls` in stored rows.
    public var billedCalls: Int64 = 0
    public var billedNanoAiu: Int64 = 0
    public var billedTokens: Int64 = 0

    public init() {}

    /// Calls without a Copilot billed amount (older logs, BYOK, missing).
    public var unbilledCalls: Int64 { max(0, calls - min(billedCalls, calls)) }

    /// Displayed tokens: reported input + reported output only.
    public var displayedTokens: Int64 {
        max(0, TokenStat.saturatingAdd(input.sum, output.sum))
    }

    /// Every contributing call reported both input and output.
    public var isComplete: Bool { calls > 0 && input.known == calls && output.known == calls }

    /// Cache-read share of input, when both are known for every call.
    public var cacheHitRatio: Double? {
        guard calls > 0, input.known == calls, cacheRead.known == calls, input.sum > 0 else { return nil }
        return min(1, Double(cacheRead.sum) / Double(input.sum))
    }

    /// Output tokens per second over calls that reported a duration.
    public var outputTokensPerSecond: Double? {
        guard timedDurationMs > 0 else { return nil }
        return Double(timedOutput) / (Double(timedDurationMs) / 1_000)
    }

    public mutating func merge(_ other: TokenCounts) {
        calls = TokenStat.saturatingAdd(calls, other.calls)
        input.merge(other.input)
        output.merge(other.output)
        cacheRead.merge(other.cacheRead)
        cacheWrite.merge(other.cacheWrite)
        reasoning.merge(other.reasoning)
        durationMs.merge(other.durationMs)
        timedOutput = TokenStat.saturatingAdd(timedOutput, other.timedOutput)
        timedDurationMs = TokenStat.saturatingAdd(timedDurationMs, other.timedDurationMs)
        billedCalls = TokenStat.saturatingAdd(billedCalls, other.billedCalls)
        billedNanoAiu = TokenStat.saturatingAdd(billedNanoAiu, other.billedNanoAiu)
        billedTokens = TokenStat.saturatingAdd(billedTokens, other.billedTokens)
    }

    mutating func add(_ fact: UsageRecordFact) {
        calls = TokenStat.saturatingAdd(calls, 1)
        input.add(fact.input)
        output.add(fact.output)
        cacheRead.add(fact.cacheRead)
        cacheWrite.add(fact.cacheWrite)
        reasoning.add(fact.reasoning)
        durationMs.add(fact.durationMs)
        if let output = fact.output, let duration = fact.durationMs, duration > 0 {
            timedOutput = TokenStat.saturatingAdd(timedOutput, output)
            timedDurationMs = TokenStat.saturatingAdd(timedDurationMs, duration)
        }
        if let billed = fact.billedNanoAiu {
            addBilled(nanoAiu: billed, tokens: fact.displayedTokens)
        }
    }

    mutating func addBilled(nanoAiu: Int64, tokens: Int64) {
        billedCalls = TokenStat.saturatingAdd(billedCalls, 1)
        billedNanoAiu = TokenStat.saturatingAdd(billedNanoAiu, max(0, nanoAiu))
        billedTokens = TokenStat.saturatingAdd(billedTokens, max(0, tokens))
    }
}

/// Cost of a set of calls: GitHub Copilot's billed amount for calls that
/// carried one (`totalNanoAiu`, exact), plus a fallback list-price estimate
/// for the calls that did not, from the query's `ModelPricingSnapshot`
/// (bundled `PriceTable` or a refreshed catalog). Billed amounts never
/// depend on the snapshot.
///
/// Uncovered-share estimate: aggregates do not keep per-call token
/// breakdowns, so for a stored row (quarter hour × session × provider ×
/// model) that mixes billed and unbilled calls, the table estimate of the
/// whole row is scaled by the unbilled calls' share of the row's displayed
/// tokens (`(displayed − billedTokens) / displayed`; by call count when the
/// row reported no tokens). Rows without any billed call are estimated in
/// full, rows billed for every call are not estimated at all. Callers merge
/// per-row results, so the approximation never spans more than one row.
public struct CostEstimate: Sendable, Equatable {
    public enum State: String, Sendable {
        /// No call billed or priced (unknown models, or no data).
        case unavailable
        /// Every call carried a Copilot billed amount: exact, no estimate.
        case billed
        /// Some calls billed by Copilot, the rest estimated (or unpriced).
        case billedPartial
        /// No call billed; every call priced from the table, all token
        /// fields reported.
        case estimate
        /// No call billed; some calls unpriced (unknown model) or token
        /// fields missing.
        case partial
    }

    /// Table-estimated USD for calls without a Copilot billed amount only
    /// (never includes `billedNanoAiu`; see `totalUSD`).
    public var usd: Double = 0
    /// Unbilled calls priced / not priced by the active rates (unknown
    /// model, or a needed cache rate missing).
    public var pricedCalls: Int64 = 0
    public var unpricedCalls: Int64 = 0
    /// A priced call lacked input/output or cache fields.
    public var incompleteFields = false
    /// Calls with a Copilot billed amount and the sum of those amounts.
    public var billedCalls: Int64 = 0
    public var billedNanoAiu: Int64 = 0

    public init() {}

    /// Calls covered by this value (billed + estimated + unpriced).
    public var calls: Int64 { TokenStat.saturatingAdd(billedCalls, unbilledCalls) }
    public var unbilledCalls: Int64 { TokenStat.saturatingAdd(pricedCalls, unpricedCalls) }
    /// Copilot billed amount in AI credits / USD (1 credit = $0.01).
    public var billedCredits: Double { CopilotBilling.credits(nanoAiu: billedNanoAiu) }
    public var billedUSD: Double { CopilotBilling.usd(nanoAiu: billedNanoAiu) }
    /// Billed USD + table estimate for unbilled calls.
    public var totalUSD: Double { billedUSD + usd }

    public var state: State {
        if billedCalls > 0 { return unbilledCalls > 0 ? .billedPartial : .billed }
        if pricedCalls == 0 { return .unavailable }
        return (unpricedCalls > 0 || incompleteFields) ? .partial : .estimate
    }

    /// Exact Copilot bill (no estimated part).
    public var isExact: Bool { state == .billed }

    public mutating func merge(_ other: CostEstimate) {
        usd += other.usd
        pricedCalls = TokenStat.saturatingAdd(pricedCalls, other.pricedCalls)
        unpricedCalls = TokenStat.saturatingAdd(unpricedCalls, other.unpricedCalls)
        incompleteFields = incompleteFields || other.incompleteFields
        billedCalls = TokenStat.saturatingAdd(billedCalls, other.billedCalls)
        billedNanoAiu = TokenStat.saturatingAdd(billedNanoAiu, other.billedNanoAiu)
    }

    /// Cost of one model's sums (see type documentation). Unknown cache
    /// fields count as zero cache (marked incomplete).
    public static func estimate(model: String, counts: TokenCounts) -> CostEstimate {
        estimate(price: PriceTable.price(for: model), counts: counts)
    }

    /// A row whose sums need a rate the price lacks (cache-read or
    /// cache-write tokens without that rate) is unpriced, never priced at
    /// zero.
    static func estimate(price: ModelPrice?, counts: TokenCounts) -> CostEstimate {
        var out = CostEstimate()
        guard counts.calls > 0 else { return out }
        let billed = min(max(0, counts.billedCalls), counts.calls)
        if billed > 0 {
            out.billedCalls = billed
            out.billedNanoAiu = max(0, counts.billedNanoAiu)
        }
        let unbilled = counts.calls - billed
        guard unbilled > 0 else { return out }
        guard let price, let full = PriceTable.cost(
            input: counts.input.sum, output: counts.output.sum,
            cacheRead: counts.cacheRead.sum, cacheWrite: counts.cacheWrite.sum, price: price
        ) else {
            out.unpricedCalls = unbilled
            return out
        }
        out.pricedCalls = unbilled
        var share = 1.0
        if billed > 0 {
            let displayed = counts.displayedTokens
            if displayed > 0 {
                let unbilledTokens = displayed - min(max(0, counts.billedTokens), displayed)
                share = Double(unbilledTokens) / Double(displayed)
            } else {
                share = Double(unbilled) / Double(counts.calls)
            }
        }
        out.usd = full * min(max(share, 0), 1)
        out.incompleteFields = !counts.isComplete
            || counts.cacheRead.known < counts.calls || counts.cacheWrite.known < counts.calls
        return out
    }
}

public struct TokenModelRow: Identifiable, Sendable {
    public var id: String { provider + "|" + model }
    /// Provider label, `""` when not reported.
    public let provider: String
    /// Model ID, `""` when not reported.
    public let model: String
    public let counts: TokenCounts
    public let cost: CostEstimate
}

public struct TokenProviderRow: Identifiable, Sendable {
    public var id: String { provider }
    public let provider: String
    public let counts: TokenCounts
    public let cost: CostEstimate
    /// Sorted by displayed tokens, descending.
    public let models: [TokenModelRow]
}

public struct TokenSessionRow: Identifiable, Sendable {
    public var id: String { sessionKey }
    /// Session directory name.
    public let sessionKey: String
    /// Memory-only display title (saved name > workspace name/summary >
    /// first-message excerpt observed this run); `nil` = show the key.
    public let title: String?
    public let titleSource: SessionTitleSource?
    /// Distinct providers / models seen in the period, by tokens descending.
    public let providers: [String]
    public let models: [String]
    public let latestAt: Date?
    public let counts: TokenCounts
    public let cost: CostEstimate
}

public struct TokenToolRow: Identifiable, Sendable {
    public var id: String { tool }
    public let tool: String
    public let calls: Int64
}

public struct TokenDayPoint: Identifiable, Sendable, Equatable {
    public var id: Date { day }
    /// Local start of day.
    public let day: Date
    public let tokens: Int64
    public let calls: Int64
    /// Canonical billed / estimated cost from the stored usage rows for this
    /// local day, using the same pricing snapshot as the enclosing response.
    public let cost: CostEstimate

    public init(day: Date, tokens: Int64, calls: Int64, cost: CostEstimate = CostEstimate()) {
        self.day = day
        self.tokens = tokens
        self.calls = calls
        self.cost = cost
    }
}

public struct TokenTrendPoint: Identifiable, Sendable, Equatable {
    public var id: Date { start }
    public let start: Date
    public let tokens: Int64
}

public enum TokenTrendGranularity: String, Sendable {
    case hour
    case day
}

/// Latest quota snapshot per category from `model.model_call_success`.
public struct QuotaCategorySnapshot: Identifiable, Sendable, Equatable {
    public var id: String { category }
    /// `premium_interactions`, `chat`, or `completions`.
    public let category: String
    public let entitlementRequests: Int64?
    public let isUnlimited: Bool?
    /// 0…100 as reported (unit assumed percent; values outside are dropped).
    public let remainingPercentage: Double?
    public let resetDate: Date?
    /// Timestamp of the event that carried the snapshot.
    public let observedAt: Date
}

/// Progress and health of the usage-record lane as of the latest pass.
public struct TokenLaneStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case notStarted
        /// Session root unavailable this pass (stored history shown).
        case rootUnavailable
        /// Retained source files are still being replayed (bounded passes).
        case replaying
        case caughtUp
        /// The receipt bound is full: new usage records are not ingested
        /// (instead of risking double counting) until retention frees space.
        case pausedAtDedupeBound
        case writeFailed
    }

    public var state: State = .notStarted
    public var filesTracked = 0
    public var filesDiscovered = 0
    public var pendingBytes: Int64 = 0
    public var listingIncomplete = false
    public var counters = UsageLaneCounters()
    public var receipts = 0
    public var receiptCapacity = 0
    /// v6 upgrade billing backfill: listed session logs whose
    /// already-counted usage records are still being re-read for Copilot
    /// billed amounts, and their unread bytes. `0` when done (or never
    /// needed). While nonzero, older calls may still be shown as estimates.
    public var billingBackfillFiles = 0
    public var billingBackfillPendingBytes: Int64 = 0

    public init() {}

    public var isUpdatingBilling: Bool { billingBackfillFiles > 0 }
}

/// One response to a Tokens-tab query (built on the collector queue).
public struct TokenUsageSnapshot: Sendable {
    public let period: TokenPeriod
    public let generatedAt: Date
    /// Local start of the period; `nil` for Total.
    public let periodStart: Date?
    public let timeZoneIdentifier: String
    /// Any usage-record aggregate is retained (any period).
    public let hasAnyData: Bool
    public let totals: TokenCounts
    public let cost: CostEstimate
    public let providers: [TokenProviderRow]
    /// All (provider, model) rows, by displayed tokens descending.
    public let models: [TokenModelRow]
    /// Newest first, at most `TokenUsageBuilder.maxSessionRows`.
    public let sessions: [TokenSessionRow]
    public let sessionCount: Int
    /// By calls descending.
    public let tools: [TokenToolRow]
    public let toolCalls: Int64
    /// Fixed window ending today (≈ 26 weeks, week-aligned) regardless of
    /// period, one point per local day, oldest first.
    public let heatmap: [TokenDayPoint]
    public let trend: [TokenTrendPoint]
    public let trendGranularity: TokenTrendGranularity
    public let quotas: [QuotaCategorySnapshot]
    /// Earliest retained usage-record bucket start (Total label).
    public let earliestObservation: Date?
    public let lane: TokenLaneStatus
    public let retentionDays: Int
    /// Fallback pricing used for this response (calls without a Copilot
    /// billed amount): the snapshot's revision (the app discards responses
    /// built with an older one), source, date (bundled table date or catalog
    /// download date, UTC), footnote and one-line provenance.
    public let pricingRevision: Int
    public let pricingSource: ModelPricingSource
    public let pricingAsOf: String
    public let pricingNote: String
    public let pricingProvenance: String
    /// Copilot billing source note (`CopilotBilling.note`).
    public var billingNote: String { CopilotBilling.note }

    /// Days with any usage-record tokens or calls in `heatmap`.
    public var activeDays: Int { heatmap.filter { $0.tokens > 0 || $0.calls > 0 }.count }
    public var peakTrendPoint: TokenTrendPoint? { trend.max { $0.tokens < $1.tokens } }
}

// MARK: - Shared accounting frame (usage-record basis only)

/// One session's usage-record sums for one period, keyed by its exact
/// session directory key. Built before the Tokens-tab session-row cap, so a
/// lookup never depends on how many sessions the period has.
public struct SessionTokenUsage: Sendable {
    public let counts: TokenCounts
    public let cost: CostEstimate
    /// (provider, model) rows, by displayed tokens descending.
    public let models: [TokenModelRow]
    public let latestAt: Date?
}

/// One local calendar day of usage-record sums (Agents-tab history).
public struct AccountingDay: Identifiable, Sendable {
    public var id: Date { day }
    /// Local start of day.
    public let day: Date
    public let counts: TokenCounts
    public let cost: CostEstimate
    /// (provider, model) rows, by displayed tokens descending.
    public let models: [TokenModelRow]
}

/// Immutable usage-record accounting shared by the Agents tab, the header
/// and the Tokens tab. Every projection is rolled up from the **same**
/// `record_usage` rows, read once on the collector queue, with one `now`,
/// calendar and pricing snapshot, so Today, the header, the Tokens tab and
/// the history's last day agree exactly (same counts, cost and models).
///
/// Legacy bases (OTel chat spans, `assistant.usage`, shutdown summaries,
/// sub-agent self-reports) are never part of a frame.
public struct AccountingFrame: Sendable {
    public let generatedAt: Date
    public let timeZoneIdentifier: String
    /// Fallback pricing revision every projection was priced with.
    public let pricingRevision: Int
    /// Canonical Today (local calendar day containing `generatedAt`).
    public let today: TokenUsageSnapshot
    /// Projections built for this frame, keyed by period. Always contains
    /// `.day` (identical to `today`).
    public let projections: [TokenPeriod: TokenUsageSnapshot]
    /// Tokens-tab period the frame was requested for; `nil` when the tab
    /// was hidden.
    public let selectedPeriod: TokenPeriod?
    /// Last `historyDays` local days ending today, oldest first. The last
    /// element covers exactly the same rows as `today`.
    public let history: [AccountingDay]
    /// Today's usage per exact session key (uncapped). Records whose
    /// session is not listed on the Agents tab stay in `today` totals and
    /// are never re-attributed.
    public let todaySessions: [String: SessionTokenUsage]

    public static let historyDays = 14

    public init(
        generatedAt: Date, timeZoneIdentifier: String, pricingRevision: Int, today: TokenUsageSnapshot,
        projections: [TokenPeriod: TokenUsageSnapshot], selectedPeriod: TokenPeriod?,
        history: [AccountingDay], todaySessions: [String: SessionTokenUsage]
    ) {
        self.generatedAt = generatedAt
        self.timeZoneIdentifier = timeZoneIdentifier
        self.pricingRevision = pricingRevision
        self.today = today
        var projections = projections
        projections[.day] = today
        self.projections = projections
        self.selectedPeriod = selectedPeriod
        self.history = history
        self.todaySessions = todaySessions
    }

    /// The projection for `period`, if this frame built one.
    public func projection(_ period: TokenPeriod) -> TokenUsageSnapshot? { projections[period] }

    /// Lane progress/health as of the pass before the frame was built.
    public var lane: TokenLaneStatus { today.lane }

    /// Whether the frame still describes the local day containing `now`
    /// in `calendar` (same time zone, same day start). A frame that does not
    /// must never be shown as current.
    public func isCurrent(now: Date, calendar: Calendar) -> Bool {
        guard calendar.timeZone.identifier == timeZoneIdentifier, let start = today.periodStart else { return false }
        return start == calendar.startOfDay(for: now)
    }
}
