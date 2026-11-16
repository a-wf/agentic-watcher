import Foundation

/// User-adjustable behavior with hard ceilings.
///
/// Every value is clamped on construction, so neither the UI nor a tampered
/// preferences file can raise a bound above its ceiling.
public struct MonitorSettings: Sendable, Equatable, Codable {
    // MARK: Hard bounds (not user-adjustable)

    /// Hard bound for one newline-terminated record, excluding the newline.
    /// A live check found records larger than 64 KiB, so the default is 1 MiB.
    public static let recordBytesRange = (4 << 10)...(16 << 20)
    public static let defaultRecordBytes = 1 << 20

    /// Bytes read across all files in one pass. A single file may exceed the
    /// remaining budget by at most one record so a maximal record can always
    /// be completed (otherwise it could never make progress).
    public static let bytesPerPassRange = (256 << 10)...(256 << 20)
    public static let defaultBytesPerPass = 16 << 20

    /// Only files modified within this window are backfilled from offset 0.
    /// Files already tracked by a cursor keep being read incrementally.
    public static let backfillWindowDaysRange = 1...365
    public static let defaultBackfillWindowDays = 30

    /// Fallback polling interval; FSEvents usually triggers scans sooner.
    public static let pollIntervalSecondsRange = 2...300
    public static let defaultPollIntervalSeconds = 10

    /// Aggregate history retention. Never shorter than the backfill window,
    /// otherwise freshly backfilled history would be pruned immediately.
    public static let retentionDaysRange = 7...730
    public static let defaultRetentionDays = 180

    /// Maximum immediate entries enumerated per root per pass.
    public static let maxSessionDirectories = 10_000
    public static let maxOTelFiles = 2_000

    /// Transient (memory-only) detail text bounds.
    public static let maxTransientDetailEntries = 1_000
    public static let maxDetailTextBytes = 16 << 10

    /// Bounded in-run de-duplication of OTel span identities.
    public static let maxSpanDedupEntries = 20_000

    /// Bounded in-run memory of spawning tool-call keys (join rule J2).
    public static let maxRecentToolStarts = 4_096
    /// Tool-start text waiting for a matching sub-agent start. Kept separate
    /// from invocation details so ordinary tools cannot evict them.
    public static let maxPendingToolTexts = 256
    /// Key-only memory of invocations started this run (spawn evidence and
    /// truthful "dropped" reporting).
    public static let maxStartedInvocationKeys = 50_000

    /// Read granularity for the incremental reader.
    public static let readChunkBytes = 256 << 10

    // MARK: Adjustable values

    public private(set) var maxRecordBytes: Int
    public private(set) var maxBytesPerPass: Int
    public private(set) var backfillWindowDays: Int
    public private(set) var pollIntervalSeconds: Int
    public private(set) var retentionDays: Int

    public init(
        maxRecordBytes: Int = MonitorSettings.defaultRecordBytes,
        maxBytesPerPass: Int = MonitorSettings.defaultBytesPerPass,
        backfillWindowDays: Int = MonitorSettings.defaultBackfillWindowDays,
        pollIntervalSeconds: Int = MonitorSettings.defaultPollIntervalSeconds,
        retentionDays: Int = MonitorSettings.defaultRetentionDays
    ) {
        self.maxRecordBytes = Self.clamp(maxRecordBytes, Self.recordBytesRange)
        self.maxBytesPerPass = Self.clamp(maxBytesPerPass, Self.bytesPerPassRange)
        self.backfillWindowDays = Self.clamp(backfillWindowDays, Self.backfillWindowDaysRange)
        self.pollIntervalSeconds = Self.clamp(pollIntervalSeconds, Self.pollIntervalSecondsRange)
        let retention = Self.clamp(retentionDays, Self.retentionDaysRange)
        self.retentionDays = max(retention, self.backfillWindowDays)
    }

    public static let `default` = MonitorSettings()

    private enum CodingKeys: String, CodingKey {
        case maxRecordBytes, maxBytesPerPass, backfillWindowDays, pollIntervalSeconds, retentionDays
    }

    // Re-clamp on decode so stored preferences cannot bypass ceilings.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            maxRecordBytes: (try? c.decode(Int.self, forKey: .maxRecordBytes)) ?? Self.defaultRecordBytes,
            maxBytesPerPass: (try? c.decode(Int.self, forKey: .maxBytesPerPass)) ?? Self.defaultBytesPerPass,
            backfillWindowDays: (try? c.decode(Int.self, forKey: .backfillWindowDays)) ?? Self.defaultBackfillWindowDays,
            pollIntervalSeconds: (try? c.decode(Int.self, forKey: .pollIntervalSeconds)) ?? Self.defaultPollIntervalSeconds,
            retentionDays: (try? c.decode(Int.self, forKey: .retentionDays)) ?? Self.defaultRetentionDays
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(maxRecordBytes, forKey: .maxRecordBytes)
        try c.encode(maxBytesPerPass, forKey: .maxBytesPerPass)
        try c.encode(backfillWindowDays, forKey: .backfillWindowDays)
        try c.encode(pollIntervalSeconds, forKey: .pollIntervalSeconds)
        try c.encode(retentionDays, forKey: .retentionDays)
    }

    private static func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
