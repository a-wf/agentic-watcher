import Foundation

// Internal types of the usage-record lane (`UsageBasis.eventUsageRecord`).
//
// The lane is a second, independent incremental reader over session event
// logs with its own cursors (`usage_cursors`). It extracts only
// `session.usage_record` token counts / tool counts and
// `model.model_call_success` quota snapshots, de-duplicates usage records by a
// hashed identity receipt, and commits aggregates, receipts and its cursor in
// one transaction. The existing ingestion lane is not changed by it.

/// 15-minute UTC time bucket (`floor(epoch / 900)`).
///
/// Usage-record aggregates are stored per quarter hour in UTC and rolled up
/// into local calendar days only at query time. Every real-world UTC offset
/// (including +05:45, +08:45, +12:45 and DST shifts) is a multiple of 15
/// minutes, so local-day boundaries always fall on a bucket boundary: a time
/// zone change needs no rebuild and no stored zone identifier.
enum QuarterBucket {
    static let seconds: Int64 = 900

    static func of(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 / Double(seconds)).rounded(.down))
    }

    static func start(_ bucket: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(bucket) * TimeInterval(seconds))
    }
}

/// One accepted `session.usage_record`. Only bounded scalars; never the
/// prompt, response, raw identifiers, or the legacy `cost` field (a
/// premium-request multiplier, not dollars).
struct UsageRecordFact {
    /// Namespaced SHA-256-derived identity (first 8 bytes). The raw
    /// `usageId` / `apiCallId` is never persisted.
    let digest: Int64
    let quarter: Int64
    let observedAt: Date
    /// Sanitized provider label (e.g. "GitHub Copilot"), or `""`.
    let provider: String
    /// Sanitized model ID, or `""` when not reported.
    let model: String
    let input: Int64?
    let output: Int64?
    let cacheRead: Int64?
    let cacheWrite: Int64?
    let reasoning: Int64?
    let durationMs: Int64?
    /// Sanitized tool names (≤ 64 bytes) with positive counts.
    let tools: [(name: String, count: Int64)]
    /// Copilot's billed amount for this call in nano-AIU
    /// (`data.usage.copilotUsage.totalNanoAiu`; 1 AI credit = 10⁹ nano-AIU
    /// = $0.01). `nil` when missing, negative, non-integral, not final
    /// (`aiCreditsStatus` present and not `complete`), or the call was BYOK
    /// (`isByok == true`: not billed by Copilot). See `CopilotBilling`.
    var billedNanoAiu: Int64? = nil

    /// Displayed tokens of this call (reported input + output), the token
    /// share attributed to its billed amount.
    var displayedTokens: Int64 {
        TokenStat.saturatingAdd(input ?? 0, output ?? 0)
    }
}

/// Latest quota snapshot for one category from `model.model_call_success`.
struct QuotaFact {
    let category: String
    let entitlementRequests: Int64?
    let isUnlimited: Bool?
    let remainingPercentage: Double?
    let resetDate: Date?
    let observedAt: Date
}

struct UsageLaneDelta {
    var facts: [UsageRecordFact] = []
    /// Latest per category within the slice.
    var quotas: [String: QuotaFact] = [:]

    var isEmpty: Bool { facts.isEmpty && quotas.isEmpty }

    mutating func observe(_ quota: QuotaFact) {
        if let current = quotas[quota.category], current.observedAt > quota.observedAt { return }
        quotas[quota.category] = quota
    }
}

/// Cumulative, content-free diagnostics of the usage-record lane for one
/// file generation (or summed across files).
public struct UsageLaneCounters: Sendable, Equatable {
    /// Complete records seen by the lane (all types; most are skipped by a
    /// cheap byte pre-filter without JSON parsing).
    public var records = 0
    public var malformed = 0
    public var oversize = 0
    /// `session.usage_record` events recognized.
    public var usageRecords = 0
    /// Usage records counted into aggregates (identity not seen before).
    public var accepted = 0
    /// Usage records whose identity receipt already existed (re-read after a
    /// rewrite, or duplicated across files); not counted again.
    public var duplicates = 0
    /// Usage records without a usable timestamp (missing, unparseable, or
    /// more than a day in the future); cannot be assigned a day.
    public var undated = 0
    /// Usage records / quota snapshots older than the retention window.
    public var expired = 0
    /// Usage records without a usage object or without input/output tokens.
    public var incomplete = 0
    /// Accepted with a content-derived identity (no `usageId`/`apiCallId`).
    public var fallbackIdentity = 0
    /// Quota snapshots observed (`model.model_call_success`).
    public var quotaSnapshots = 0

    public init() {}

    public static func + (lhs: UsageLaneCounters, rhs: UsageLaneCounters) -> UsageLaneCounters {
        var out = lhs
        out.records += rhs.records
        out.malformed += rhs.malformed
        out.oversize += rhs.oversize
        out.usageRecords += rhs.usageRecords
        out.accepted += rhs.accepted
        out.duplicates += rhs.duplicates
        out.undated += rhs.undated
        out.expired += rhs.expired
        out.incomplete += rhs.incomplete
        out.fallbackIdentity += rhs.fallbackIdentity
        out.quotaSnapshots += rhs.quotaSnapshots
        return out
    }
}

/// Persisted lane cursor: file position plus lane counters. `cursor.counters`
/// (the main-lane counter type) is unused and stays empty.
struct UsageLaneCursor: Equatable {
    var cursor: SourceCursor
    var counters: UsageLaneCounters
}

/// Outcome of one atomic lane commit.
struct UsageLaneCommitResult {
    let accepted: Int
    let duplicates: Int
    let quotasUpdated: Int
}

/// v6 billing backfill progress for one session log (marker created by the
/// v4/v5 → v6 upgrade from the lane cursor that existed then). Records in
/// `[0, boundary)` were counted before billed amounts were stored; the
/// backfill re-reads them in sweeps only to resolve their receipts' billing
/// (see `AggregateStore.commitBillingSlice` for the ownership rules).
struct BillingBackfillMarker: Equatable {
    /// End of the range to sweep: the lane cursor offset at upgrade (a
    /// record boundary), or the file size when re-armed after a rewrite.
    let boundary: Int64
    /// Lane cursor generation the marker belongs to; a newer generation
    /// means the file was replaced and the marker is re-armed.
    let generation: Int
    /// Bytes of the current sweep before this offset were already read.
    var progress: Int64
    var inOversizeRecord: Bool
    /// Completed sweeps (0 = first sweep). Later sweeps re-read the file to
    /// resolve receipts deferred as ambiguous by an earlier one.
    var sweep = 0
    /// Receipts resolved with a billed amount in the current sweep.
    var claims: Int64 = 0
    /// Billing epoch observed by a sweep that ended without any change; the
    /// marker waits until a bucket it deferred is resolved after that
    /// epoch (`nil` = ready).
    var stallEpoch: Int64? = nil
    /// Deadlock fallback armed for the current/next sweep (see the store).
    var fallback = false
    /// Billing epoch observed by the first slice of the current sweep.
    var sweepEpoch: Int64 = 0
}

/// Result of committing one billing backfill slice.
struct BillingSliceResult: Equatable {
    /// Receipts resolved with a billed amount (attributed to the session).
    var claimed = 0
    /// Ambiguous candidates deferred to a later sweep.
    var deferred = 0
    /// The marker completed and was deleted.
    var markerDone = false
    /// The sweep ended without any change; the marker now waits.
    var stalled = false
}

/// Billing backfill state as of the latest pass (memory only).
struct BillingBackfillProgress {
    var bytesRead: Int64 = 0
    var committed = false
    /// Listed logs that still have a marker (including ones waiting for
    /// other logs), and the unread bytes of their current sweep.
    var pendingFiles = 0
    var pendingBytes: Int64 = 0
    /// Any marker advanced or was resolved this pass.
    var progressed = false
    /// Pass budget left after the billing backfill (handed to the v7
    /// lifecycle backfill, which only spends true leftovers).
    var budgetLeft: Int64 = 0
}

/// The receipt table would exceed its hard bound; nothing was committed.
struct UsageReceiptCapacityExceeded: Error {}
