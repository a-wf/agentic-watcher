import Foundation

/// Accounting basis. Values on different bases are never summed together.
public enum UsageBasis: String, CaseIterable, Sendable, Codable, Hashable {
    /// Per-call token attributes on OTel chat spans (candidate mapping).
    case otelChatSpan = "otel.chat_span"
    /// Per-call `assistant.usage` events found in the session event log
    /// (documented upstream as ephemeral; presence on disk is unknown).
    case eventAssistantUsage = "event.assistant_usage"
    /// Session summary self-report (`session.shutdown` model metrics).
    case eventSessionSummary = "event.session_summary"
    /// Sub-agent terminal self-report (`totalTokens`).
    case eventSubagentTotal = "event.subagent_total"
    /// Per-call `session.usage_record` events (key-only live check: present
    /// on disk). Used **only** by the Tokens tab, through its own replay lane
    /// and tables; never mixed into the bases above.
    case eventUsageRecord = "event.usage_record"

    /// Only OTel chat spans are treated as measured usage.
    public var isMeasured: Bool { self == .otelChatSpan }

    public var displayName: String {
        switch self {
        case .otelChatSpan: return "Measured · OTel chat spans"
        case .eventAssistantUsage: return "Event log · per-call usage"
        case .eventSessionSummary: return "Event log · session summary (self-report)"
        case .eventSubagentTotal: return "Event log · sub-agent totals (self-report)"
        case .eventUsageRecord: return "Event log · usage records"
        }
    }

    public var shortName: String {
        switch self {
        case .otelChatSpan: return "OTel"
        case .eventAssistantUsage: return "Event calls"
        case .eventSessionSummary: return "Session summary"
        case .eventSubagentTotal: return "Sub-agent self-report"
        case .eventUsageRecord: return "Usage records"
        }
    }
}

/// Sum of a token field plus how many contributing facts actually reported
/// it. `known == 0` means unknown — never zero.
public struct TokenStat: Sendable, Equatable {
    public var sum: Int64
    public var known: Int64

    public init(sum: Int64 = 0, known: Int64 = 0) {
        self.sum = sum
        self.known = known
    }

    public var isUnknown: Bool { known == 0 }

    mutating func add(_ value: Int64?) {
        guard let value else { return }
        let (result, overflow) = sum.addingReportingOverflow(value)
        sum = overflow ? Int64.max : result
        known += 1
    }

    public mutating func merge(_ other: TokenStat) {
        sum = Self.saturatingAdd(sum, other.sum)
        known = Self.saturatingAdd(known, other.known)
    }

    public static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? (rhs > 0 ? Int64.max : Int64.min) : result
    }
}

/// Aggregated usage for one (basis, scope) combination. Cache and reasoning
/// are reported as separate fields: they are "of which" breakdowns whose
/// inclusion in input/output is documented only for some bases, so they are
/// never added on top of input/output.
public struct UsageTotals: Sendable, Equatable {
    /// Number of contributing usage facts (calls, sessions, or invocations,
    /// depending on the basis).
    public var facts: Int64 = 0
    public var input = TokenStat()
    public var output = TokenStat()
    public var cacheRead = TokenStat()
    public var cacheWrite = TokenStat()
    public var reasoning = TokenStat()
    /// Only for bases that report a single total (sub-agent self-reports).
    public var total = TokenStat()

    public init() {}

    /// Same-basis merge. Callers must never merge totals of different bases.
    public mutating func merge(_ other: UsageTotals) {
        facts = TokenStat.saturatingAdd(facts, other.facts)
        input.merge(other.input)
        output.merge(other.output)
        cacheRead.merge(other.cacheRead)
        cacheWrite.merge(other.cacheWrite)
        reasoning.merge(other.reasoning)
        total.merge(other.total)
    }

    /// `input + output` only when every contributing fact reported both.
    public var inputPlusOutputIfComplete: Int64? {
        guard facts > 0, input.known == facts, output.known == facts else { return nil }
        let (sum, overflow) = input.sum.addingReportingOverflow(output.sum)
        return overflow ? Int64.max : sum
    }
}

/// How a model identity was observed.
public enum ModelEvidence: String, CaseIterable, Sendable, Codable, Hashable {
    case sessionSelection = "session.selection"
    case assistantUsage = "event.assistant_usage"
    case sessionSummary = "event.session_summary"
    case subagentTerminal = "event.subagent_terminal"

    public var displayName: String {
        switch self {
        case .sessionSelection: return "selected (event)"
        case .assistantUsage: return "per-call usage (event)"
        case .sessionSummary: return "session summary (event)"
        case .subagentTerminal: return "sub-agent report (event)"
        }
    }
}

// MARK: - Ingest deltas (internal)

struct UsageKey: Hashable {
    /// Unix hour (`floor(epoch / 3600)`), or `-1` when the fact had no usable
    /// timestamp.
    let hourBucket: Int64
    /// Session directory name, an explicit OTel session attribute, or `""`
    /// when unattributed.
    let sessionKey: String
    /// Observed model ID, or `""` when unknown.
    let model: String
    let basis: UsageBasis

    static let undatedBucket: Int64 = -1

    static func bucket(for date: Date?) -> Int64 {
        guard let date else { return undatedBucket }
        return Int64((date.timeIntervalSince1970 / 3600).rounded(.down))
    }
}

struct InvocationKey: Hashable {
    let sessionKey: String
    /// SHA-256-derived digest of the source `toolCallId`; the raw ID is never
    /// persisted.
    let callDigest: String
}

struct SessionDelta {
    var firstEventAt: Date?
    var lastEventAt: Date?
    var records = 0
    var latestSelectedModel: String?
    var shutdownRecords = 0
    var lastShutdownAt: Date?
    var models: [ModelEvidenceKey: Date?] = [:]

    mutating func observe(at date: Date?) {
        records += 1
        guard let date else { return }
        if firstEventAt.map({ date < $0 }) ?? true { firstEventAt = date }
        if lastEventAt.map({ date > $0 }) ?? true { lastEventAt = date }
    }

    mutating func observeShutdown(at date: Date?) {
        shutdownRecords += 1
        if let date, lastShutdownAt.map({ date > $0 }) ?? true { lastShutdownAt = date }
    }

    mutating func observeModel(_ model: String, evidence: ModelEvidence, at date: Date?) {
        let key = ModelEvidenceKey(model: model, evidence: evidence)
        // `updateValue` is used because the value type is `Date?`; a plain
        // subscript assignment of `nil` would remove the entry.
        if let current = models[key] {
            if let date, current.map({ date > $0 }) ?? true {
                models.updateValue(date, forKey: key)
            }
        } else {
            models.updateValue(date, forKey: key)
        }
    }
}

/// Main-session lifecycle evidence (schema v7), lifecycle only: it never
/// changes record counts, shutdown counts, usage or any other accounting.
///
/// Built only from **root** `session.start` / `session.resume` (openings)
/// and `session.shutdown` records, i.e. records without a top-level
/// `agentId` key (any `agentId`, including `null` or a malformed value,
/// rejects the record). A timestamp is valid only when it parses and is not
/// more than `SessionEventAdapter.maxFutureSkew` after ingestion time.
///
/// Merging takes the latest valid timestamps and ORs the flags, so it is
/// idempotent and independent of order (re-reads, backfill slices and
/// normal ingestion can be merged in any order).
struct MainLifecycleEvidence: Equatable {
    /// Latest valid root start/resume timestamp. Undated or invalid openings
    /// are ignored (they can never reopen a session).
    var latestOpeningAt: Date?
    /// Latest valid root shutdown timestamp.
    var latestShutdownAt: Date?
    /// At least one root shutdown record was read (dated or not).
    var shutdownObserved = false
    /// A root shutdown without a valid timestamp was read, or a skipped
    /// oversize record could have been a shutdown. Blocks reopening.
    var shutdownUncertain = false

    var isEmpty: Bool {
        latestOpeningAt == nil && latestShutdownAt == nil && !shutdownObserved && !shutdownUncertain
    }

    /// `date` must already be validated (`nil` = undated/invalid).
    mutating func observeOpening(at date: Date?) {
        guard let date else { return }
        if latestOpeningAt.map({ date > $0 }) ?? true { latestOpeningAt = date }
    }

    /// `date` must already be validated (`nil` = undated/invalid).
    mutating func observeShutdown(at date: Date?) {
        shutdownObserved = true
        guard let date else {
            shutdownUncertain = true
            return
        }
        if latestShutdownAt.map({ date > $0 }) ?? true { latestShutdownAt = date }
    }

    /// A record that may have been a main shutdown could not be inspected.
    mutating func observeUncertainShutdown() {
        shutdownUncertain = true
    }

    mutating func merge(_ other: MainLifecycleEvidence) {
        if let date = other.latestOpeningAt { observeOpening(at: date) }
        if let date = other.latestShutdownAt, latestShutdownAt.map({ date > $0 }) ?? true { latestShutdownAt = date }
        shutdownObserved = shutdownObserved || other.shutdownObserved
        shutdownUncertain = shutdownUncertain || other.shutdownUncertain
    }
}

struct ModelEvidenceKey: Hashable {
    let model: String
    let evidence: ModelEvidence
}

struct InvocationDelta {
    var agentName: String?
    var displayName: String?
    /// Valid terminal self-report; always takes precedence over a start model.
    var model: String?
    /// Start-record fallback only. Never replaces an already stored model.
    var startedModel: String?
    /// Capture one start record atomically, including absent fields.
    var startMetadataObserved = false
    var startRecordModel: String?
    var startSelectionOrigin: ModelSelectionOrigin?
    var starts = 0
    var completions = 0
    var failures = 0
    var startedAt: Date?
    var endedAt: Date?
    var selfReportedTotalTokens: Int64?
    var durationMs: Int64?
    /// Join rule J2 evidence for this run only. Never persisted: the snapshot
    /// reads it from `TransientDetailCache`, so it cannot outlive a restart.
    var spawnObserved = false
}

/// Latest `session.shutdown` model-metrics summary for one session. Multiple
/// summaries for one session may be cumulative or per segment (unknown), so
/// the latest replaces earlier ones instead of being summed.
struct SessionSummaryDelta {
    var observedAt: Date?
    var models: [String: UsageTotals] = [:]
    var summaryRecords = 0
}

struct IngestDelta {
    var sessions: [String: SessionDelta] = [:]
    var invocations: [InvocationKey: InvocationDelta] = [:]
    /// Per-call facts only (OTel chat spans, event-log per-call usage).
    var usage: [UsageKey: UsageTotals] = [:]
    var sessionSummaries: [String: SessionSummaryDelta] = [:]
    /// Follow-up state per agent. The collector seeds it with the stored
    /// rows of the session being read so signals fold in event order across
    /// slices; only keys in `followUpsChanged` are written back.
    var followUps: [FollowUpKey: SubagentFollowUpState] = [:]
    var followUpsChanged: Set<FollowUpKey> = []
    /// Main-session lifecycle evidence per session key (schema v7). Kept
    /// apart from `sessions` so lifecycle-only input (e.g. an oversize
    /// record) never creates or changes a session accounting row.
    var lifecycle: [String: MainLifecycleEvidence] = [:]

    var isEmpty: Bool {
        sessions.isEmpty && invocations.isEmpty && usage.isEmpty && sessionSummaries.isEmpty && followUpsChanged.isEmpty
            && lifecycle.isEmpty
    }

    /// Merges lifecycle evidence for `sessionKey`; empty evidence adds no entry.
    mutating func addLifecycle(_ evidence: MainLifecycleEvidence, sessionKey: String) {
        guard !evidence.isEmpty else { return }
        lifecycle[sessionKey, default: MainLifecycleEvidence()].merge(evidence)
    }

    /// Applies `body` to the agent's state (fresh when unseen); records the
    /// key as changed when `body` reports a change.
    mutating func updateFollowUp(_ key: FollowUpKey, _ body: (inout SubagentFollowUpState) -> Bool) {
        var state = followUps[key] ?? SubagentFollowUpState()
        guard body(&state) else { return }
        followUps[key] = state
        followUpsChanged.insert(key)
    }

    mutating func addUsage(_ totals: UsageTotals, key: UsageKey) {
        usage[key, default: UsageTotals()].merge(totals)
    }
}
