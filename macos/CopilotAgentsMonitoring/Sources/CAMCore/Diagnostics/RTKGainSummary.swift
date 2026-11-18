import Foundation

/// Global summary from RTK's `rtk gain --all --format json` export.
///
/// Scope: RTK's own retained command-tracking history across all projects
/// and sessions (not a lifetime total, not the Tokens tab's selected period,
/// not Copilot usage). Token figures are RTK's own estimates (about
/// bytes / 4, already in estimated tokens; never divided again here) and are
/// not billed tokens or cost savings. This type is deliberately separate from
/// every Copilot accounting type: nothing here is added to, subtracted from,
/// or distributed over Copilot sessions, tokens or costs.
public struct RTKGainSummary: Sendable, Equatable {
    /// `total_commands`: commands RTK tracked (not "commands reduced").
    public let commandsTracked: Int64
    /// `total_input`: estimated tokens of the original command output.
    public let estimatedInputTokens: Int64
    /// `total_output`: estimated tokens after RTK filtering.
    public let estimatedOutputTokens: Int64
    /// `total_saved`: estimated tokens saved, as reported (no derived
    /// cross-field invariant is assumed or enforced).
    public let estimatedSavedTokens: Int64
    /// `avg_savings_pct` as reported, 0–100. `nil` when RTK reported JSON
    /// `null` (never shown as zero).
    public let averageSavingsPercent: Double?
    /// `oversized_excluded`, when present: outputs RTK excluded as oversized.
    public let oversizedExcluded: Int64?

    public init(
        commandsTracked: Int64,
        estimatedInputTokens: Int64,
        estimatedOutputTokens: Int64,
        estimatedSavedTokens: Int64,
        averageSavingsPercent: Double?,
        oversizedExcluded: Int64?
    ) {
        self.commandsTracked = commandsTracked
        self.estimatedInputTokens = estimatedInputTokens
        self.estimatedOutputTokens = estimatedOutputTokens
        self.estimatedSavedTokens = estimatedSavedTokens
        self.averageSavingsPercent = averageSavingsPercent
        self.oversizedExcluded = oversizedExcluded
    }
}

/// Why RTK's JSON export was refused. Field names are fixed schema keys
/// (never RTK output content), so messages are safe to display.
public enum RTKGainDecodeError: Error, Sendable, Equatable {
    /// No bytes (or whitespace only).
    case empty
    /// Larger than `RTKGainDecoder.maxBytes`.
    case tooLarge
    /// Not parseable JSON.
    case notJSON
    /// Valid JSON, but the top level is not an object.
    case notObject
    /// No `summary` object.
    case missingSummary
    /// A required summary key is absent (never read as zero).
    case missingField(String)
    /// A known key has the wrong type or an out-of-range value.
    case invalidField(String)
    /// A known history section (`daily`/`weekly`/`monthly`) is not an
    /// array or exceeds `RTKGainDecoder.maxSectionCount`.
    case invalidSection(String)

    public var message: String {
        switch self {
        case .empty: return "RTK printed no output."
        case .tooLarge: return "RTK's output exceeded the size limit."
        case .notJSON, .notObject, .missingSummary:
            return "RTK's output is not the supported gain JSON summary format."
        case .missingField(let key): return "RTK's gain summary is missing \"\(key)\" (unsupported format)."
        case .invalidField(let key): return "RTK's gain summary has an invalid \"\(key)\" (unsupported format)."
        case .invalidSection(let key): return "RTK's gain export has an invalid \"\(key)\" section (unsupported format)."
        }
    }
}

/// Strict, bounded decoder for the `summary` of `rtk gain --all --format
/// json` (shape checked against the RTK 1.2.0 source; the export carries no
/// version marker, so anything not matching this shape fails as unsupported).
///
/// - Required: `summary` object with `total_commands`, `total_input`,
///   `total_output`, `total_saved` (JSON non-negative integers ≤ 2^53, not
///   booleans, strings or fractions) and `avg_savings_pct` (finite JSON
///   number 0–100, or `null` = not reported). A missing key is invalid,
///   never zero.
/// - Optional, validated when present: `oversized_excluded`, `total_time_ms`,
///   `avg_time_ms` (same integer rules; time values are not displayed).
/// - `daily`/`weekly`/`monthly`, when present, must be arrays of at most
///   `maxSectionCount` elements; their contents are not read or retained.
/// - Unknown keys are ignored (forward compatible) and never mapped to any
///   Copilot metric.
///
/// The parsed object graph and the input bytes are transient: only the
/// bounded scalars above are copied out.
public enum RTKGainDecoder {
    /// Matches the runner's stdout bound.
    public static let maxBytes = 4 << 20
    /// Upper bound for each history array's element count.
    public static let maxSectionCount = 100_000

    static let requiredCounts = ["total_commands", "total_input", "total_output", "total_saved"]
    static let optionalCounts = ["oversized_excluded", "total_time_ms", "avg_time_ms"]
    static let percentKey = "avg_savings_pct"
    static let sections = ["daily", "weekly", "monthly"]

    public static func decode(_ data: Data) throws -> RTKGainSummary {
        guard data.count <= maxBytes else { throw RTKGainDecodeError.tooLarge }
        guard data.contains(where: { !isJSONWhitespace($0) }) else { throw RTKGainDecodeError.empty }
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw RTKGainDecodeError.notJSON
        }
        guard let object = root as? [String: Any] else { throw RTKGainDecodeError.notObject }
        guard let summary = object["summary"] as? [String: Any] else { throw RTKGainDecodeError.missingSummary }

        for key in sections {
            guard let value = object[key] else { continue }
            guard let array = value as? [Any], array.count <= maxSectionCount else {
                throw RTKGainDecodeError.invalidSection(key)
            }
        }

        var counts: [String: Int64] = [:]
        for key in requiredCounts {
            guard let value = summary[key] else { throw RTKGainDecodeError.missingField(key) }
            guard let count = JSONFields.count(strictNumber(value)) else { throw RTKGainDecodeError.invalidField(key) }
            counts[key] = count
        }
        for key in optionalCounts {
            guard let value = summary[key] else { continue }
            guard let count = JSONFields.count(strictNumber(value)) else { throw RTKGainDecodeError.invalidField(key) }
            counts[key] = count
        }

        guard let percentValue = summary[percentKey] else { throw RTKGainDecodeError.missingField(percentKey) }
        let percent: Double?
        if percentValue is NSNull {
            percent = nil
        } else {
            guard let parsed = self.percent(percentValue) else { throw RTKGainDecodeError.invalidField(percentKey) }
            percent = parsed
        }

        guard let commands = counts["total_commands"], let input = counts["total_input"],
              let output = counts["total_output"], let saved = counts["total_saved"] else {
            throw RTKGainDecodeError.missingSummary
        }
        return RTKGainSummary(
            commandsTracked: commands,
            estimatedInputTokens: input,
            estimatedOutputTokens: output,
            estimatedSavedTokens: saved,
            averageSavingsPercent: percent,
            oversizedExcluded: counts["oversized_excluded"]
        )
    }

    /// JSON numbers only: `JSONFields.count` also accepts decimal strings
    /// (an OTLP convention), which this export never uses.
    private static func strictNumber(_ value: Any) -> Any? {
        value is String ? nil : value
    }

    /// Finite JSON number (not a boolean or string) in 0...100.
    private static func percent(_ value: Any) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0, double <= 100 else { return nil }
        return double
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}
