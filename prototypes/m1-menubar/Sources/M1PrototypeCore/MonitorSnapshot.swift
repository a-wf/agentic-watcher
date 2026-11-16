import Foundation

// Minimal in-memory snapshot model.
//
// Privacy rule: nothing in this file may carry raw payload text, user content,
// assignment/title/tool output, source identifiers (session IDs, toolCallIds,
// event IDs), absolute paths, or credentials. Labels such as "Invocation 3" are
// ephemeral display ordinals assigned per load and have no meaning across
// reloads. Snapshots are never persisted.

/// Where the snapshot came from. Always shown to the user.
public enum SourceMode: String, Sendable, Equatable {
    /// The built-in synthetic fixture (no local data read).
    case fixture = "FIXTURE"
    /// One explicitly selected local `events.jsonl` beneath the approved root.
    case live = "LIVE"
}

/// Whether every examined byte was accounted for.
public enum Coverage: String, Sendable, Equatable {
    /// Every newline-terminated record in the examined input was classified and
    /// no limit was reached. This describes one bounded read only; it is not a
    /// claim that the source format, flushing, or lifecycle semantics are verified.
    case complete
    /// Some input was skipped (malformed, oversize, incomplete, or over a limit).
    case partial
    /// No input was examined (source rejected or unreadable).
    case none
}

/// Overall prototype health for display.
public enum Health: String, Sendable, Equatable {
    case ok
    case degraded
    case unavailable
}

/// Lifecycle state derived *only* from observed event types joined by an
/// explicit session-scoped `toolCallId`. There is deliberately no `running`
/// state: no verified per-invocation running signal exists.
public enum InvocationState: String, Sendable, Equatable, CaseIterable {
    /// `subagent.started` observed; no terminal observed. Not proof of running.
    case open
    /// `subagent.started` and `subagent.completed` observed for the same ID.
    case completed
    /// `subagent.started` and `subagent.failed` observed for the same ID.
    case failed
    /// `subagent.completed` observed without an observed start for the ID.
    case unmatchedCompleted
    /// `subagent.failed` observed without an observed start for the ID.
    case unmatchedFailed
    /// Both `subagent.completed` and `subagent.failed` observed for one ID.
    case conflicting

    public var displayName: String {
        switch self {
        case .open: return "Open — no terminal observed"
        case .completed: return "Completed (observed)"
        case .failed: return "Failed (observed)"
        case .unmatchedCompleted: return "Completed — start not observed"
        case .unmatchedFailed: return "Failed — start not observed"
        case .conflicting: return "Conflicting terminals"
        }
    }

    /// Short form for compact rows and the menu-bar title.
    public var shortName: String {
        switch self {
        case .open: return "open"
        case .completed: return "completed"
        case .failed: return "failed"
        case .unmatchedCompleted: return "unmatched completed"
        case .unmatchedFailed: return "unmatched failed"
        case .conflicting: return "conflicting"
        }
    }
}

/// One sub-agent invocation, reduced to display-safe facts.
public struct InvocationSummary: Sendable, Equatable, Identifiable {
    /// Ephemeral 1-based ordinal by first observation in this load.
    public let id: Int
    public let state: InvocationState
    /// Whether a `tool.execution_start` with the same session-scoped
    /// `toolCallId` was observed. Its arguments are never read.
    public let spawningToolStartObserved: Bool
    /// Whether any lifecycle event type for this ID was seen more than once.
    public let hasDuplicateLifecycleRecords: Bool

    public var label: String { "Invocation \(id)" }

    public init(id: Int, state: InvocationState, spawningToolStartObserved: Bool, hasDuplicateLifecycleRecords: Bool) {
        self.id = id
        self.state = state
        self.spawningToolStartObserved = spawningToolStartObserved
        self.hasDuplicateLifecycleRecords = hasDuplicateLifecycleRecords
    }
}

/// Content-free ingest issues. Descriptions are fixed strings.
public enum IngestIssue: String, Sendable, Equatable, CaseIterable {
    case inputLimitExceeded
    case recordLimitExceeded
    case invocationLimitExceeded
    case oversizeRecord
    case incompleteTrailingRecord
    case malformedRecord
    case nonObjectRecord
    case missingEventType
    case missingOrInvalidToolCallId
    case conflictingTerminalRecords
    case duplicateLifecycleRecord
    case blankLine

    /// Whether this issue means some examined input was not accounted for.
    public var affectsCoverage: Bool {
        switch self {
        case .inputLimitExceeded, .recordLimitExceeded, .invocationLimitExceeded,
             .oversizeRecord, .incompleteTrailingRecord, .malformedRecord,
             .nonObjectRecord, .missingEventType, .missingOrInvalidToolCallId:
            return true
        case .conflictingTerminalRecords, .duplicateLifecycleRecord, .blankLine:
            return false
        }
    }

    /// Whether this issue degrades health even when coverage is complete.
    public var degradesHealth: Bool {
        switch self {
        case .blankLine: return false
        default: return true
        }
    }

    public var displayText: String {
        switch self {
        case .inputLimitExceeded: return "Input over 1 MiB; only the first 1 MiB examined"
        case .recordLimitExceeded: return "Over 1000 records; remaining records not examined"
        case .invocationLimitExceeded: return "Over 100 invocations; extra lifecycle records ignored"
        case .oversizeRecord: return "Record over 64 KiB skipped"
        case .incompleteTrailingRecord: return "Trailing record without newline not parsed"
        case .malformedRecord: return "Malformed record ignored"
        case .nonObjectRecord: return "Non-object JSON record ignored"
        case .missingEventType: return "Record without event type ignored"
        case .missingOrInvalidToolCallId: return "Lifecycle/tool record without usable call ID ignored"
        case .conflictingTerminalRecords: return "Invocation with both completed and failed records"
        case .duplicateLifecycleRecord: return "Repeated lifecycle record for same invocation"
        case .blankLine: return "Blank line ignored"
        }
    }
}

public struct IssueCount: Sendable, Equatable, Identifiable {
    public let issue: IngestIssue
    public let count: Int
    public var id: String { issue.rawValue }

    public init(issue: IngestIssue, count: Int) {
        self.issue = issue
        self.count = count
    }
}

/// Aggregate counters. No content, no identifiers.
public struct RecordCounts: Sendable, Equatable {
    public var bytesExamined = 0
    public var recordsExamined = 0
    public var objectsParsed = 0
    public var subagentStarted = 0
    public var subagentCompleted = 0
    public var subagentFailed = 0
    public var toolExecutionStart = 0
    /// Event types outside the four recognized ones. Type names are not kept.
    public var otherEventTypes = 0

    public init() {}
}

/// Why a live source was refused. Fixed, path-free descriptions.
public enum SourceRejection: String, Sendable, Equatable, Error {
    case notAbsolutePath
    case notEventsFile
    case notFound
    case symbolicLink
    case notRegularFile
    case hardLinked
    case approvedRootUnavailable
    case cannotResolve
    case outsideApprovedRoot
    case identityChanged
    case permissionDenied
    case readFailed

    public var displayText: String {
        switch self {
        case .notAbsolutePath: return "Selection rejected: not an absolute file location"
        case .notEventsFile: return "Selection rejected: file must be named events.jsonl"
        case .notFound: return "Selected file no longer exists"
        case .symbolicLink: return "Selection rejected: symbolic links are not accepted"
        case .notRegularFile: return "Selection rejected: not a regular file"
        case .hardLinked: return "Selection rejected: hard-linked files are not accepted"
        case .approvedRootUnavailable: return "Approved root (~/.copilot/session-state) unavailable"
        case .cannotResolve: return "Selection rejected: location could not be resolved"
        case .outsideApprovedRoot: return "Selection rejected: outside ~/.copilot/session-state"
        case .identityChanged: return "Selection rejected: file changed during validation"
        case .permissionDenied: return "Permission denied reading the selected file"
        case .readFailed: return "Read failed"
        }
    }
}

public enum SourceStatus: Sendable, Equatable {
    case loaded
    case rejected(SourceRejection)
}

/// The complete, display-safe, in-memory result of one load.
public struct MonitorSnapshot: Sendable, Equatable {
    public let mode: SourceMode
    public let sourceStatus: SourceStatus
    public let coverage: Coverage
    public let health: Health
    public let loadedAt: Date
    public let counts: RecordCounts
    public let invocations: [InvocationSummary]
    public let issues: [IssueCount]

    public init(
        mode: SourceMode,
        sourceStatus: SourceStatus,
        coverage: Coverage,
        health: Health,
        loadedAt: Date,
        counts: RecordCounts,
        invocations: [InvocationSummary],
        issues: [IssueCount]
    ) {
        self.mode = mode
        self.sourceStatus = sourceStatus
        self.coverage = coverage
        self.health = health
        self.loadedAt = loadedAt
        self.counts = counts
        self.invocations = invocations
        self.issues = issues
    }

    public func count(of state: InvocationState) -> Int {
        invocations.reduce(0) { $0 + ($1.state == state ? 1 : 0) }
    }

    public var unmatchedCount: Int {
        count(of: .unmatchedCompleted) + count(of: .unmatchedFailed)
    }

    /// Snapshot for a refused live source: nothing examined.
    public static func rejected(_ reason: SourceRejection, mode: SourceMode, at date: Date) -> MonitorSnapshot {
        MonitorSnapshot(
            mode: mode,
            sourceStatus: .rejected(reason),
            coverage: .none,
            health: .unavailable,
            loadedAt: date,
            counts: RecordCounts(),
            invocations: [],
            issues: []
        )
    }
}
