import Foundation

/// Result of parsing one bounded input. Display-safe: no identifiers or content.
public struct ParseResult: Sendable, Equatable {
    public let counts: RecordCounts
    public let invocations: [InvocationSummary]
    public let issues: [IssueCount]
    public let coverage: Coverage
    public let health: Health
}

/// Bounded parser for newline-terminated JSON-object records.
///
/// Recognized event types and the `data.toolCallId` key are **candidate**
/// mappings from the pinned Copilot SDK documentation (collector contract S3,
/// join rules J1/J2). They are not verified against on-disk files.
///
/// Rules enforced here:
/// - Only complete, newline (`\n`) terminated records are parsed. Trailing bytes
///   without a terminator are reported, never parsed.
/// - At most `maxInputBytes`, `maxRecords`, `maxRecordBytes` per record, and
///   `maxInvocations` distinct invocations; exceeding any marks coverage partial.
/// - Only `type` and `data.toolCallId` are read. All other fields (prompts,
///   arguments, results, titles, descriptions, session/event IDs) are ignored
///   and dropped with the transient JSON object.
/// - State comes only from observed event types joined by equal `toolCallId`
///   within this single input (one session file). Order, timestamps, names and
///   any other signal are never used to join. No `running` state is inferred.
public enum EventLogParser {
    public static let subagentStartedType = "subagent.started"
    public static let subagentCompletedType = "subagent.completed"
    public static let subagentFailedType = "subagent.failed"
    public static let toolExecutionStartType = "tool.execution_start"

    /// Upper bound on accepted `toolCallId` length (UTF-8 bytes). Longer or
    /// empty values are treated as unusable identifiers.
    static let maxToolCallIdBytes = 256

    private static let newline: UInt8 = 0x0A

    /// Parse `input`.
    /// - Parameters:
    ///   - input: Bytes to examine. Anything beyond `limits.maxInputBytes` is
    ///     not examined and the result is marked partial.
    ///   - inputWasTruncated: Set when the reader stopped early because the
    ///     source was larger than the input limit.
    public static func parse(_ input: Data, limits: IngestLimits = .m1, inputWasTruncated: Bool = false) -> ParseResult {
        var tally = IssueTally()
        let truncated = inputWasTruncated || input.count > limits.maxInputBytes
        if truncated { tally.add(.inputLimitExceeded) }

        let bytes = [UInt8](input.prefix(limits.maxInputBytes))
        var counts = RecordCounts()
        counts.bytesExamined = bytes.count

        // Session-scoped join state. Keys are source identifiers and live only
        // inside this function; they never reach the returned result.
        var lifecycle: [String: Accumulator] = [:]
        var toolStartIds = Set<String>()
        var nextOrdinal = 1

        var cursor = 0
        let end = bytes.count
        while cursor < end {
            if counts.recordsExamined >= limits.maxRecords {
                // Any further newline-terminated record (blank ones included)
                // or a non-blank unterminated tail means data was left unexamined.
                let hasMoreRecords = firstIndex(of: newline, in: bytes, from: cursor, to: end) != nil
                if hasMoreRecords || !isBlank(bytes, cursor, end) { tally.add(.recordLimitExceeded) }
                break
            }
            guard let terminator = firstIndex(of: newline, in: bytes, from: cursor, to: end) else {
                // Trailing bytes without a terminator. When the reader truncated
                // the input this tail is an artifact of the limit (already
                // reported), otherwise it is a genuinely incomplete record.
                if !truncated && !isBlank(bytes, cursor, end) { tally.add(.incompleteTrailingRecord) }
                break
            }
            let lineStart = cursor
            cursor = terminator + 1
            counts.recordsExamined += 1

            if terminator - lineStart > limits.maxRecordBytes {
                tally.add(.oversizeRecord)
                continue
            }
            if isBlank(bytes, lineStart, terminator) {
                tally.add(.blankLine)
                continue
            }

            let classified: Classified = autoreleasepool {
                classify(Data(bytes[lineStart..<terminator]))
            }

            switch classified {
            case .malformed:
                tally.add(.malformedRecord)
            case .nonObject:
                tally.add(.nonObjectRecord)
            case .missingType:
                counts.objectsParsed += 1
                tally.add(.missingEventType)
            case .missingId:
                counts.objectsParsed += 1
                tally.add(.missingOrInvalidToolCallId)
            case .other:
                counts.objectsParsed += 1
                counts.otherEventTypes += 1
            case .toolStart(let id):
                counts.objectsParsed += 1
                counts.toolExecutionStart += 1
                toolStartIds.insert(id)
            case .lifecycle(let kind, let id):
                counts.objectsParsed += 1
                switch kind {
                case .started: counts.subagentStarted += 1
                case .completed: counts.subagentCompleted += 1
                case .failed: counts.subagentFailed += 1
                }
                if lifecycle[id] == nil {
                    guard lifecycle.count < limits.maxInvocations else {
                        tally.add(.invocationLimitExceeded)
                        continue
                    }
                    lifecycle[id] = Accumulator(ordinal: nextOrdinal)
                    nextOrdinal += 1
                }
                lifecycle[id]?.record(kind)
            }
        }

        var invocations: [InvocationSummary] = []
        invocations.reserveCapacity(lifecycle.count)
        for (id, acc) in lifecycle {
            let duplicates = acc.duplicateCount
            if duplicates > 0 { tally.add(.duplicateLifecycleRecord, count: duplicates) }
            let state = acc.state
            if state == .conflicting { tally.add(.conflictingTerminalRecords) }
            invocations.append(InvocationSummary(
                id: acc.ordinal,
                state: state,
                spawningToolStartObserved: toolStartIds.contains(id),
                hasDuplicateLifecycleRecords: duplicates > 0
            ))
        }
        invocations.sort { $0.id < $1.id }

        let issues = tally.ordered()
        let coverage: Coverage = issues.contains { $0.issue.affectsCoverage } ? .partial : .complete
        let health: Health = issues.contains { $0.issue.degradesHealth } ? .degraded : .ok
        return ParseResult(counts: counts, invocations: invocations, issues: issues, coverage: coverage, health: health)
    }

    // MARK: - Classification

    enum LifecycleKind {
        case started, completed, failed
    }

    enum Classified {
        case malformed
        case nonObject
        case missingType
        case missingId
        case other
        case toolStart(String)
        case lifecycle(LifecycleKind, String)
    }

    /// Reads only `type` and, for recognized types, `data.toolCallId`.
    static func classify(_ line: Data) -> Classified {
        let object: Any
        do {
            // `.fragmentsAllowed` lets valid top-level scalars parse so they are
            // reported as non-object records; invalid JSON still throws.
            object = try JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed])
        } catch {
            return .malformed
        }
        guard let record = object as? [String: Any] else { return .nonObject }
        guard let type = record["type"] as? String else { return .missingType }

        let lifecycleKind: LifecycleKind?
        switch type {
        case subagentStartedType: lifecycleKind = .started
        case subagentCompletedType: lifecycleKind = .completed
        case subagentFailedType: lifecycleKind = .failed
        case toolExecutionStartType: lifecycleKind = nil
        default: return .other
        }

        guard
            let data = record["data"] as? [String: Any],
            let id = data["toolCallId"] as? String,
            isUsableId(id)
        else { return .missingId }

        if let kind = lifecycleKind { return .lifecycle(kind, id) }
        return .toolStart(id)
    }

    static func isUsableId(_ id: String) -> Bool {
        let length = id.utf8.count
        return length > 0 && length <= maxToolCallIdBytes
    }

    // MARK: - Byte helpers

    private static func firstIndex(of byte: UInt8, in bytes: [UInt8], from start: Int, to end: Int) -> Int? {
        var index = start
        while index < end {
            if bytes[index] == byte { return index }
            index += 1
        }
        return nil
    }

    /// JSON insignificant whitespace only (space, tab, CR, LF).
    private static func isBlank(_ bytes: [UInt8], _ start: Int, _ end: Int) -> Bool {
        var index = start
        while index < end {
            switch bytes[index] {
            case 0x20, 0x09, 0x0D, 0x0A: index += 1
            default: return false
            }
        }
        return true
    }
}

// MARK: - Internal accumulators

private struct Accumulator {
    let ordinal: Int
    var starts = 0
    var completions = 0
    var failures = 0

    init(ordinal: Int) { self.ordinal = ordinal }

    mutating func record(_ kind: EventLogParser.LifecycleKind) {
        switch kind {
        case .started: starts += 1
        case .completed: completions += 1
        case .failed: failures += 1
        }
    }

    /// Extra occurrences of the same lifecycle event type for one ID.
    var duplicateCount: Int {
        max(starts - 1, 0) + max(completions - 1, 0) + max(failures - 1, 0)
    }

    var state: InvocationState {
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

private struct IssueTally {
    private var counts: [IngestIssue: Int] = [:]

    mutating func add(_ issue: IngestIssue, count: Int = 1) {
        counts[issue, default: 0] += count
    }

    func ordered() -> [IssueCount] {
        IngestIssue.allCases.compactMap { issue in
            guard let count = counts[issue], count > 0 else { return nil }
            return IssueCount(issue: issue, count: count)
        }
    }
}
