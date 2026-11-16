import Foundation

/// Builds display-safe snapshots for FIXTURE and LIVE modes.
///
/// Both modes go through the same bounded parser. Nothing is cached or
/// persisted; each call is an independent, synchronous, in-memory load and is
/// intended to run off the main thread.
public enum SnapshotLoader {
    /// Parse the built-in synthetic fixture. Reads no local files.
    public static func loadFixture(limits: IngestLimits = .m1, now: Date = Date()) -> MonitorSnapshot {
        snapshot(mode: .fixture, result: EventLogParser.parse(SyntheticFixture.data, limits: limits), at: now)
    }

    /// Validate and parse one explicitly selected live `events.jsonl`.
    /// The path is used only for this call and is not retained.
    public static func loadLive(selectedPath: String, limits: IngestLimits = .m1, now: Date = Date()) -> MonitorSnapshot {
        loadLive(selectedPath: selectedPath, limits: limits, now: now, approvedRoot: LiveSourceGuard.canonicalApprovedRoot)
    }

    /// Internal seam for tests (`@testable import`) to use a disposable root.
    static func loadLive(
        selectedPath: String,
        limits: IngestLimits,
        now: Date,
        approvedRoot: () -> String?
    ) -> MonitorSnapshot {
        switch LiveSourceGuard.readBounded(selectedPath: selectedPath, limits: limits, approvedRoot: approvedRoot) {
        case .failure(let reason):
            return .rejected(reason, mode: .live, at: now)
        case .success(let read):
            let result = EventLogParser.parse(read.data, limits: limits, inputWasTruncated: read.truncated)
            return snapshot(mode: .live, result: result, at: now)
        }
    }

    private static func snapshot(mode: SourceMode, result: ParseResult, at date: Date) -> MonitorSnapshot {
        MonitorSnapshot(
            mode: mode,
            sourceStatus: .loaded,
            coverage: result.coverage,
            health: result.health,
            loadedAt: date,
            counts: result.counts,
            invocations: result.invocations,
            issues: result.issues
        )
    }
}
