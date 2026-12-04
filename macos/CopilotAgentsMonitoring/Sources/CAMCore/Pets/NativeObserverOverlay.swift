import Foundation

// Memory-only views of the optional native observer feed for the Sessions
// list and the Tokens tab (`PetNativeFeed.swift`). Both are separate
// overlays: they never change recorded lifecycle (`MainSessionStatus`,
// `InvocationState`), usage-record totals, billing, history or anything
// stored, and they exist only for a session a fresh, validated feed matched
// exactly on the latest pass. A connected observer (fresh heartbeat) means
// only that an observer is writing for that session: it is not proof that
// the Copilot process is alive, that work is happening or that anything
// succeeded. The feed is same-user forgeable, untrusted metadata.

/// Partial, live usage preview reported by one native observer for one
/// session: cumulative counts of the `assistant.usage` model calls it saw
/// since it connected (`since`), plus the latest context-window size
/// reported by `session.usage_info`.
///
/// - Never complete: events before the observer connected, while it was
///   disconnected, or after it stopped are missing; calls of sub-agents
///   may be included. Never a total, never billing and never a cost.
/// - `input` includes cache read and cache write; `reasoning` is part of
///   `output`. Neither breakdown is ever added again.
/// - `nil` token fields are unknown (some counted call lacked a valid
///   value), never zero; with `calls == 0` every field is `nil`.
/// - `dropped`: at least one observed call could not be counted (so
///   `calls` counts *counted* calls, not every call observed).
/// - `context` is a current window size, not cumulative and not billed.
/// - Live and logged calls are never matched or deduplicated against each
///   other.
public struct NativeUsagePreview: Sendable, Equatable {
    public struct ContextWindow: Sendable, Equatable {
        public let currentTokens: Int64
        public let tokenLimit: Int64
        public let reportedAt: Date

        public init(currentTokens: Int64, tokenLimit: Int64, reportedAt: Date) {
            self.currentTokens = currentTokens
            self.tokenLimit = tokenLimit
            self.reportedAt = reportedAt
        }

        /// Share of the limit in use (0…1, capped), when the limit is known.
        public var fraction: Double? {
            guard tokenLimit > 0 else { return nil }
            return min(1, max(0, Double(currentTokens) / Double(tokenLimit)))
        }
    }

    /// When the reporting observer connected (start of the observed window).
    public let since: Date
    /// Model calls counted since then.
    public let calls: Int64
    public let dropped: Bool
    public let input: Int64?
    public let output: Int64?
    public let cacheRead: Int64?
    public let cacheWrite: Int64?
    public let reasoning: Int64?
    public let context: ContextWindow?

    public init(
        since: Date, calls: Int64, dropped: Bool, input: Int64? = nil, output: Int64? = nil,
        cacheRead: Int64? = nil, cacheWrite: Int64? = nil, reasoning: Int64? = nil, context: ContextWindow? = nil
    ) {
        self.since = since
        self.calls = calls
        self.dropped = dropped
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.reasoning = reasoning
        self.context = context
    }

    /// Anything to show: counted calls, a context window, or calls that
    /// were observed but could not be counted.
    public var hasData: Bool { calls > 0 || context != nil || dropped }
}

/// What a connected observer currently reports for one session (fused with
/// newly read log records exactly as the pet does). Separate from, and
/// never a replacement for, the recorded status.
public enum SessionObserverActivity: Sendable, Equatable {
    /// An explicit `ask_user` question is open.
    case inputRequested
    /// An actor (root or a sub-agent) has work within the evidence window.
    case working
    /// Open work older than the evidence window: not confirmed, never idle.
    case unconfirmed
    /// Started or resumed; no work since.
    case opened
    /// Root `assistant.idle`: the main agent is idle; sub-agents are not
    /// thereby confirmed quiet.
    case foregroundIdle(aborted: Bool)
    /// `session.idle`: every actor of the session was reported quiet.
    case sessionIdle(aborted: Bool)
    /// A root shutdown was recorded with no newer opening or work.
    case shutdownRecorded
    /// Nothing current to report.
    case noCurrentActivity

    /// English label (views translate it with `LD`).
    public var label: String {
        switch self {
        case .inputRequested: return "Waiting for your answer"
        case .working: return "Working"
        case .unconfirmed: return "No recent work evidence (not idle)"
        case .opened: return "Opened · no work since"
        case .foregroundIdle(let aborted):
            return aborted
                ? "Main agent idle (interrupted) · sub-agents not confirmed quiet"
                : "Main agent idle · sub-agents not confirmed quiet"
        case .sessionIdle(let aborted):
            return aborted ? "Session idle (interrupted)" : "Session idle"
        case .shutdownRecorded: return "Shutdown recorded"
        case .noCurrentActivity: return "No current activity reported"
        }
    }

    /// Whether it is an actively reported state (never success).
    public var isActive: Bool {
        switch self {
        case .inputRequested, .working: return true
        default: return false
        }
    }
}

/// The native observer overlay of one session on the latest pass (memory
/// only). Present only while a fresh feed matched this session exactly.
public struct SessionObserverOverlay: Sendable, Equatable {
    /// Latest heartbeat of the matched feeds (shown as "last heartbeat").
    public let heartbeatAt: Date
    /// Oldest heartbeat of the feeds whose marks were merged: the merged
    /// marks are current only while every contributing feed is fresh.
    public let oldestHeartbeatAt: Date
    /// Fused, anonymous activity marks (`PetActivityProjection`).
    public let marks: PetSessionActivityMarks
    /// Partial usage preview as read (nil: none reported, an older
    /// observer, or malformed/inconsistent — never shown as zero). Use
    /// `currentUsage(now:)` for display.
    public let usage: NativeUsagePreview?
    /// Heartbeat of the usage document the preview came from (its own
    /// freshness, independent of the activity feeds').
    public let usageHeartbeatAt: Date?

    /// - Parameters:
    ///   - oldestHeartbeatAt: defaults to `heartbeatAt` (one feed).
    ///   - usageHeartbeatAt: defaults to `heartbeatAt`.
    public init(
        heartbeatAt: Date, marks: PetSessionActivityMarks, usage: NativeUsagePreview?,
        oldestHeartbeatAt: Date? = nil, usageHeartbeatAt: Date? = nil
    ) {
        self.heartbeatAt = heartbeatAt
        self.oldestHeartbeatAt = min(oldestHeartbeatAt ?? heartbeatAt, heartbeatAt)
        self.marks = marks
        self.usage = usage
        self.usageHeartbeatAt = usage == nil ? nil : (usageHeartbeatAt ?? heartbeatAt)
    }

    static func isFresh(_ heartbeat: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(heartbeat)
        return age <= PetNativeFeed.freshness && age >= -PetActivityObserver.maxFutureSkew
    }

    /// Every contributing activity feed is still within its own freshness at
    /// `now` (a snapshot that is not refreshed stops showing the overlay as
    /// soon as its oldest contributing feed would have gone stale).
    public func isCurrent(now: Date) -> Bool {
        Self.isFresh(oldestHeartbeatAt, now: now) && Self.isFresh(heartbeatAt, now: now)
    }

    /// The last instant `isCurrent` holds (its oldest contributing feed's
    /// heartbeat plus the freshness). Views schedule a redraw just after it,
    /// so nothing stays visible past it.
    public var validUntil: Date {
        min(oldestHeartbeatAt, heartbeatAt).addingTimeInterval(PetNativeFeed.freshness)
    }

    /// The last instant `currentUsage` returns the preview (nil: no preview).
    public var usageValidUntil: Date? {
        guard usage != nil, let usageHeartbeatAt else { return nil }
        return min(validUntil, usageHeartbeatAt.addingTimeInterval(PetNativeFeed.freshness))
    }

    /// The usage preview while both the overlay and the usage document are
    /// still fresh at `now`; nil otherwise.
    public func currentUsage(now: Date) -> NativeUsagePreview? {
        guard let usage, let usageHeartbeatAt, isCurrent(now: now),
              Self.isFresh(usageHeartbeatAt, now: now) else { return nil }
        return usage
    }

    /// Current activity at `now`; `freshness` is the pet's evidence window.
    public func activity(now: Date, freshness: TimeInterval? = nil) -> SessionObserverActivity {
        let activity = marks.activity(now: now, freshness: freshness)
        switch activity.state {
        case .inputRequested: return .inputRequested
        case .working: return .working
        case .unconfirmed: return .unconfirmed
        case .opened: return .opened
        case .closed: return .shutdownRecorded
        case .unknown, .expired: return .noCurrentActivity
        case .idle:
            // Whole-session idle only when it is the latest idle (and after
            // the latest opening); otherwise only the main agent is idle.
            let opening = marks.rootOpening ?? .distantPast
            if let quiet = marks.sessionIdle, quiet >= opening, quiet >= (marks.rootTurnEnd ?? .distantPast) {
                return .sessionIdle(aborted: activity.aborted)
            }
            return .foregroundIdle(aborted: activity.aborted)
        }
    }
}
