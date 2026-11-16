import Foundation

/// Pure request/response bookkeeping for Tokens-tab queries, used by the
/// app's `AppModel` (which only performs the side effects it decides on).
///
/// Rules:
/// - Every request gets a new serial; only the response to the latest
///   serial is considered, so rapid period changes cannot let an older
///   response overwrite a newer one.
/// - A latest response is applied only if it exists, is for the period it
///   was requested for, and that period is still the selected one.
/// - Update-driven refreshes keep at most one request in flight (others are
///   queued and re-evaluated when the response arrives) and are spaced at
///   least `refreshInterval` apart (a single delayed refresh is scheduled
///   for the remainder). User-driven requests (`begin`) are never delayed.
/// - Nothing is refreshed while the Tokens tab is hidden.
public struct TokenRequestGate: Sendable, Equatable {
    public static let defaultRefreshInterval: TimeInterval = 2

    public enum ResponseDecision: Sendable, Equatable {
        /// A newer request superseded this one; state is unchanged.
        case discard
        /// Latest response, but unusable (missing or for another period);
        /// nothing queued.
        case ignore
        /// Latest usable response; nothing queued.
        case apply
        /// Latest response, unusable; a queued refresh should be evaluated
        /// now (`refreshRequested`).
        case refetch
        /// Apply, then evaluate the queued refresh (`refreshRequested`).
        case applyAndRefetch
    }

    public enum RefreshDecision: Sendable, Equatable {
        /// Tokens tab hidden: do nothing.
        case skip
        /// A request is in flight; the refresh is queued until its response.
        case queued
        /// Issue a request now (call `begin`).
        case requestNow
        /// Schedule one delayed refresh after this many seconds, then call
        /// `delayedRefreshFired` and `refreshRequested` again.
        case scheduleAfter(TimeInterval)
        /// A delayed refresh is already scheduled; do nothing.
        case alreadyScheduled
    }

    public let refreshInterval: TimeInterval
    public private(set) var latestSerial = 0
    public private(set) var inFlight = false
    public private(set) var refreshQueued = false
    public private(set) var delayedRefreshScheduled = false
    public private(set) var lastRequestAt: Date?

    public init(refreshInterval: TimeInterval = TokenRequestGate.defaultRefreshInterval) {
        self.refreshInterval = refreshInterval
    }

    /// Starts a request (user-driven, or after `.requestNow`). Returns its
    /// serial, or `nil` when the Tokens tab is hidden (no request).
    public mutating func begin(tabVisible: Bool, now: Date) -> Int? {
        guard tabVisible else { return nil }
        latestSerial &+= 1
        inFlight = true
        refreshQueued = false
        lastRequestAt = now
        return latestSerial
    }

    /// Decides what to do with a response.
    /// - Parameters:
    ///   - responsePeriod: period of the returned snapshot, `nil` when the
    ///     service returned none.
    ///   - requestedPeriod: period the request was issued for.
    ///   - currentPeriod: period selected now.
    public mutating func accept(
        serial: Int, responsePeriod: TokenPeriod?, requestedPeriod: TokenPeriod, currentPeriod: TokenPeriod
    ) -> ResponseDecision {
        guard serial == latestSerial else { return .discard }
        inFlight = false
        let usable = responsePeriod == requestedPeriod && requestedPeriod == currentPeriod
        let refetch = refreshQueued
        refreshQueued = false
        switch (usable, refetch) {
        case (true, true): return .applyAndRefetch
        case (true, false): return .apply
        case (false, true): return .refetch
        case (false, false): return .ignore
        }
    }

    /// Update-driven refresh request (after a collection pass).
    public mutating func refreshRequested(tabVisible: Bool, now: Date) -> RefreshDecision {
        guard tabVisible else { return .skip }
        if inFlight {
            refreshQueued = true
            return .queued
        }
        let elapsed = lastRequestAt.map { now.timeIntervalSince($0) } ?? .infinity
        // A negative elapsed time (clock moved backward) counts as ready:
        // waiting for the clock to catch up could stall for hours.
        if elapsed < 0 || elapsed >= refreshInterval { return .requestNow }
        guard !delayedRefreshScheduled else { return .alreadyScheduled }
        delayedRefreshScheduled = true
        return .scheduleAfter(max(0.1, refreshInterval - elapsed))
    }

    /// The delayed refresh fired; call `refreshRequested` again next.
    public mutating func delayedRefreshFired() {
        delayedRefreshScheduled = false
    }
}
