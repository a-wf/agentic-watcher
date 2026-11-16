import Foundation

/// Approved hard ceilings for the M1 feasibility prototype.
///
/// Callers may request *lower* limits (for example, in tests), but every value
/// is clamped to the approved ceiling so production code can never exceed it.
public struct IngestLimits: Sendable, Equatable {
    /// Maximum bytes examined from one input (1 MiB).
    public static let ceilingInputBytes = 1 << 20
    /// Maximum bytes in one newline-terminated record, excluding the newline (64 KiB).
    public static let ceilingRecordBytes = 64 << 10
    /// Maximum newline-terminated records (lines) examined.
    public static let ceilingRecords = 1_000
    /// Maximum distinct sub-agent invocations tracked.
    public static let ceilingInvocations = 100

    public let maxInputBytes: Int
    public let maxRecordBytes: Int
    public let maxRecords: Int
    public let maxInvocations: Int

    public init(
        maxInputBytes: Int = IngestLimits.ceilingInputBytes,
        maxRecordBytes: Int = IngestLimits.ceilingRecordBytes,
        maxRecords: Int = IngestLimits.ceilingRecords,
        maxInvocations: Int = IngestLimits.ceilingInvocations
    ) {
        self.maxInputBytes = Self.clamp(maxInputBytes, ceiling: Self.ceilingInputBytes)
        self.maxRecordBytes = Self.clamp(maxRecordBytes, ceiling: Self.ceilingRecordBytes)
        self.maxRecords = Self.clamp(maxRecords, ceiling: Self.ceilingRecords)
        self.maxInvocations = Self.clamp(maxInvocations, ceiling: Self.ceilingInvocations)
    }

    /// The approved M1 prototype limits.
    public static let m1 = IngestLimits()

    private static func clamp(_ value: Int, ceiling: Int) -> Int {
        min(max(value, 1), ceiling)
    }
}
