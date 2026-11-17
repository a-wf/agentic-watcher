import Foundation

/// Period shown by the shared header's token summary. Only the current local
/// calendar day or month (never Total). Raw values are the persisted
/// presentation preference (`headerTokenPeriod.v1`); anything else loads as
/// `.month`.
public enum HeaderTokenPeriod: String, CaseIterable, Sendable {
    case month
    case day

    public static let defaultValue: HeaderTokenPeriod = .month

    /// Tolerant load of a stored raw value: absent or unknown → `.month`.
    public init(storedRawValue: String?) {
        self = storedRawValue.flatMap(HeaderTokenPeriod.init(rawValue:)) ?? .defaultValue
    }

    /// Tokens-tab period with the same bounds.
    public var tokenPeriod: TokenPeriod {
        switch self {
        case .month: return .month
        case .day: return .day
        }
    }

    public init?(tokenPeriod: TokenPeriod) {
        switch tokenPeriod {
        case .month: self = .month
        case .day: self = .day
        case .total: return nil
        }
    }

    /// The other period (header click toggles between the two).
    public var toggled: HeaderTokenPeriod { self == .month ? .day : .month }

    /// Short visible label.
    public var shortLabel: String { self == .month ? "Month" : "Today" }

    /// Tooltip / accessibility title.
    public var title: String { self == .month ? "This month's tokens" : "Today's tokens" }

    /// Local calendar interval containing `now`, with the same bounds the
    /// Tokens tab uses (`TokenUsageBuilder.periodStart/periodEnd`): day =
    /// `startOfDay` … next day's `startOfDay`; month = the calendar's month
    /// interval. Calendar-based, never a fixed duration (DST, month length).
    public func interval(containing now: Date, calendar: Calendar) -> DateInterval? {
        switch self {
        case .day:
            let start = calendar.startOfDay(for: now)
            guard let next = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            let end = calendar.startOfDay(for: next)
            guard end > start else { return nil }
            return DateInterval(start: start, end: end)
        case .month:
            return calendar.dateInterval(of: .month, for: now)
        }
    }

    /// Whether a summary whose period started at `periodStart` describes the
    /// interval containing `now`. `nil` (unknown start) is never current.
    public func isCurrent(periodStart: Date?, now: Date, calendar: Calendar) -> Bool {
        guard let periodStart, let interval = interval(containing: now, calendar: calendar) else { return false }
        return periodStart >= interval.start && periodStart < interval.end
    }
}

/// Pure request bookkeeping for the shared header's token summary, used by
/// the app's `AppModel` (which only performs the side effects returned).
///
/// Rules:
/// - At most one request in flight; update-driven refreshes are spaced at
///   least `refreshInterval` apart. Refreshes arriving while in flight or
///   throttled set `pending` and are served by one follow-up request (a
///   single delayed request while throttled).
/// - `restart` (period selection change, history reset, local day/month
///   rollover) bumps `generation`: every earlier ticket and delayed refresh
///   becomes stale and can neither publish nor clear newer state; spacing is
///   reset and a request is issued immediately.
/// - A response is usable only for the latest ticket of the current
///   generation, for the selected period, and for the calendar interval
///   containing the time it is received.
public struct HeaderSummaryGate: Sendable, Equatable {
    public static let defaultRefreshInterval: TimeInterval = 10

    public struct Ticket: Sendable, Equatable {
        public let serial: Int
        public let generation: Int
        public let period: HeaderTokenPeriod
    }

    public enum RefreshDecision: Sendable, Equatable {
        /// Issue a request now (call `begin`).
        case requestNow
        /// A request is in flight; served when its response arrives.
        case queued
        /// Schedule one delayed refresh after this many seconds, then call
        /// `delayedRefreshFired(generation:)`.
        case scheduleAfter(TimeInterval, generation: Int)
        /// A delayed refresh is already scheduled.
        case alreadyScheduled
    }

    public enum ResponseDecision: Sendable, Equatable {
        /// Older ticket or generation: change nothing at all.
        case stale
        /// Latest ticket but unusable (missing, other period, or a past
        /// interval). `refetch`: call `refreshRequested` next.
        case rejected(refetch: Bool)
        /// Publish the response. `refetch`: call `refreshRequested` next.
        case accepted(refetch: Bool)
    }

    public let refreshInterval: TimeInterval
    public private(set) var period: HeaderTokenPeriod
    public private(set) var generation = 0
    public private(set) var latestSerial = 0
    public private(set) var inFlight = false
    public private(set) var pending = false
    public private(set) var delayScheduled = false
    public private(set) var lastRequestAt: Date?

    public init(period: HeaderTokenPeriod, refreshInterval: TimeInterval = HeaderSummaryGate.defaultRefreshInterval) {
        self.period = period
        self.refreshInterval = refreshInterval
    }

    /// Update-driven refresh request (collection pass, wake, refetch).
    /// `interval` overrides `refreshInterval` for this decision (the app
    /// spaces shared accounting refreshes more tightly while the Tokens tab
    /// is visible).
    public mutating func refreshRequested(now: Date, interval: TimeInterval? = nil) -> RefreshDecision {
        let spacing = interval ?? refreshInterval
        if inFlight {
            pending = true
            return .queued
        }
        if delayScheduled {
            pending = true
            return .alreadyScheduled
        }
        if let last = lastRequestAt {
            // A negative elapsed time (clock moved backward) counts as ready:
            // waiting for the clock to catch up could stall for hours.
            let elapsed = now.timeIntervalSince(last)
            if elapsed >= 0, elapsed < spacing {
                pending = true
                delayScheduled = true
                return .scheduleAfter(max(0.1, spacing - elapsed), generation: generation)
            }
        }
        return .requestNow
    }

    /// Starts a request for the current period and generation.
    public mutating func begin(now: Date) -> Ticket {
        latestSerial &+= 1
        pending = false
        inFlight = true
        lastRequestAt = now
        return Ticket(serial: latestSerial, generation: generation, period: period)
    }

    /// A delayed refresh fired. Returns whether `refreshRequested` should be
    /// evaluated now; a refresh from an older generation is ignored.
    public mutating func delayedRefreshFired(generation fired: Int) -> Bool {
        guard fired == generation else { return false }
        delayScheduled = false
        return pending
    }

    /// Invalidates all earlier tickets and delayed refreshes, resets spacing
    /// and starts a request for `period` immediately.
    public mutating func restart(period newPeriod: HeaderTokenPeriod, now: Date) -> Ticket {
        generation &+= 1
        period = newPeriod
        inFlight = false
        pending = false
        delayScheduled = false
        lastRequestAt = nil
        return begin(now: now)
    }

    /// Decides what to do with the response to `ticket`.
    public mutating func complete(
        _ ticket: Ticket, responsePeriod: TokenPeriod?, responsePeriodStart: Date?, now: Date, calendar: Calendar
    ) -> ResponseDecision {
        guard ticket.generation == generation, ticket.serial == latestSerial else { return .stale }
        inFlight = false
        let samePeriod = responsePeriod != nil && responsePeriod == ticket.period.tokenPeriod && ticket.period == period
        let current = period.isCurrent(periodStart: responsePeriodStart, now: now, calendar: calendar)
        if samePeriod && current { return .accepted(refetch: pending) }
        // A response for a past interval (request issued before a rollover)
        // is refetched even without a queued refresh.
        return .rejected(refetch: pending || (samePeriod && !current))
    }

    /// Whether another accepted response (e.g. from the Tokens tab) may
    /// replace the displayed summary: same period, the interval containing
    /// `now`, issued in the current generation, and not older than what is
    /// shown (unless what is shown is for a past interval).
    public func shouldAdopt(
        responsePeriod: TokenPeriod,
        responsePeriodStart: Date?,
        responseGeneratedAt: Date,
        requestGeneration: Int,
        displayed: (periodStart: Date?, generatedAt: Date)?,
        now: Date,
        calendar: Calendar
    ) -> Bool {
        guard requestGeneration == generation, responsePeriod == period.tokenPeriod,
              period.isCurrent(periodStart: responsePeriodStart, now: now, calendar: calendar) else { return false }
        guard let displayed else { return true }
        if !period.isCurrent(periodStart: displayed.periodStart, now: now, calendar: calendar) { return true }
        return responseGeneratedAt >= displayed.generatedAt
    }

    /// Local day/month rollover: a displayed summary no longer describes the
    /// interval containing `now` and must be cleared (never shown as current).
    public static func needsRollover(
        displayedPeriodStart: Date?, period: HeaderTokenPeriod, now: Date, calendar: Calendar
    ) -> Bool {
        !period.isCurrent(periodStart: displayedPeriodStart, now: now, calendar: calendar)
    }
}
