import Foundation

/// Display order of a session's completed sub-agents (presentation only; one
/// global preference `completedSubagentSort.v1`, raw values below). Sorting
/// never changes an invocation's `ordinal` (its observed-start label).
public enum CompletedSubagentSort: String, CaseIterable, Sendable {
    case newestFirst
    case oldestFirst
    case mostTokensFirst
    case fewestTokensFirst

    public static let defaultValue: CompletedSubagentSort = .newestFirst

    /// Tolerant load of a stored raw value: absent or unknown → default.
    public init(storedRawValue: String?) {
        self = storedRawValue.flatMap(CompletedSubagentSort.init(rawValue:)) ?? .defaultValue
    }

    public var title: String {
        switch self {
        case .newestFirst: return "Newest first"
        case .oldestFirst: return "Oldest first"
        case .mostTokensFirst: return "Most tokens first"
        case .fewestTokensFirst: return "Fewest tokens first"
        }
    }

    /// Date used for ordering: end time, else start time, else unknown.
    public static func effectiveDate(_ invocation: InvocationSnapshot) -> Date? {
        invocation.endedAt ?? invocation.startedAt
    }

    /// Stable, total order:
    /// - Date orders: by `effectiveDate`; unknown dates last in both
    ///   directions; ties by `id` ascending.
    /// - Token orders: by `selfReportedTotalTokens` (zero is a value, `nil`
    ///   is unknown); unknown last in both directions; ties by newer
    ///   effective date (unknown dates last), then `id` ascending.
    public func sorted(_ invocations: [InvocationSnapshot]) -> [InvocationSnapshot] {
        invocations.sorted { areInIncreasingOrder($0, $1) }
    }

    public func areInIncreasingOrder(_ lhs: InvocationSnapshot, _ rhs: InvocationSnapshot) -> Bool {
        switch self {
        case .newestFirst, .oldestFirst:
            if let order = Self.compareDates(
                Self.effectiveDate(lhs), Self.effectiveDate(rhs), descending: self == .newestFirst
            ) { return order }
            return lhs.id < rhs.id
        case .mostTokensFirst, .fewestTokensFirst:
            switch (lhs.selfReportedTotalTokens, rhs.selfReportedTotalTokens) {
            case let (l?, r?) where l != r:
                return self == .mostTokensFirst ? l > r : l < r
            case (.some, nil): return true
            case (nil, .some): return false
            default: break
            }
            if let order = Self.compareDates(Self.effectiveDate(lhs), Self.effectiveDate(rhs), descending: true) {
                return order
            }
            return lhs.id < rhs.id
        }
    }

    /// `nil` when the dates tie (both unknown or equal). Unknown is last.
    private static func compareDates(_ lhs: Date?, _ rhs: Date?, descending: Bool) -> Bool? {
        switch (lhs, rhs) {
        case let (l?, r?):
            if l == r { return nil }
            return descending ? l > r : l < r
        case (.some, nil): return true
        case (nil, .some): return false
        case (nil, nil): return nil
        }
    }
}
