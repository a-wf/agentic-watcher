import Foundation
import XCTest
@testable import CAMCore

final class HeaderSummaryGateTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return value
    }

    func testBackwardClockRefreshIsImmediateAndForwardClockStillThrottles() {
        var completed = HeaderSummaryGate(period: .day)
        let ticket = completed.begin(now: now)
        XCTAssertEqual(completed.complete(
            ticket, responsePeriod: .day, responsePeriodStart: calendar.startOfDay(for: now),
            now: now, calendar: calendar
        ), .accepted(refetch: false))

        var backward = completed
        let earlier = now.addingTimeInterval(-3_600)
        XCTAssertEqual(backward.refreshRequested(now: earlier), .requestNow,
                       "A one-hour clock rollback must not schedule an hour-long delay")
        XCTAssertFalse(backward.delayScheduled)
        XCTAssertFalse(backward.pending)
        XCTAssertFalse(backward.inFlight)

        var forward = completed
        XCTAssertEqual(forward.refreshRequested(now: now.addingTimeInterval(1)),
                       .scheduleAfter(9, generation: ticket.generation))
        XCTAssertTrue(forward.delayScheduled)

        // After issuing the immediate request, spacing is measured from
        // the new wall-clock time, not the pre-rollback timestamp.
        let rebased = backward.begin(now: earlier)
        XCTAssertEqual(backward.lastRequestAt, earlier)
        XCTAssertEqual(backward.complete(
            rebased, responsePeriod: .day, responsePeriodStart: calendar.startOfDay(for: earlier),
            now: earlier, calendar: calendar
        ), .accepted(refetch: false))
        XCTAssertEqual(backward.refreshRequested(now: earlier.addingTimeInterval(1)),
                       .scheduleAfter(9, generation: rebased.generation))
    }

    func testRapidMonthDayMonthRejectsOldCallbacksEvenWhenPeriodMatchesAgain() throws {
        var gate = HeaderSummaryGate(period: .month)
        let first = gate.begin(now: now)
        let day = gate.restart(period: .day, now: now.addingTimeInterval(0.1))
        let month = gate.restart(period: .month, now: now.addingTimeInterval(0.2))
        XCTAssertEqual(month.generation, first.generation + 2)
        XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(0.3)), .queued)
        let waiting = gate
        for stale in [first, day] {
            XCTAssertEqual(gate.complete(
                stale, responsePeriod: stale.period.tokenPeriod,
                responsePeriodStart: stale.period.interval(containing: now, calendar: calendar)?.start,
                now: now, calendar: calendar
            ), .stale)
            XCTAssertEqual(gate, waiting, "An old callback must not clear current in-flight or pending state")
        }
        XCTAssertEqual(gate.complete(
            month, responsePeriod: .month,
            responsePeriodStart: HeaderTokenPeriod.month.interval(containing: now, calendar: calendar)?.start,
            now: now, calendar: calendar
        ), .accepted(refetch: true))
        XCTAssertFalse(gate.inFlight)
    }

    func testInFlightRefreshesCoalesceIntoOneDelayedRequestWithTenSecondSpacing() throws {
        var gate = HeaderSummaryGate(period: .day)
        XCTAssertEqual(gate.refreshRequested(now: now), .requestNow)
        let first = gate.begin(now: now)
        for offset in [0.1, 0.2, 0.3] {
            XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(offset)), .queued)
            XCTAssertEqual(gate.latestSerial, first.serial)
        }
        XCTAssertEqual(gate.complete(
            first, responsePeriod: .day, responsePeriodStart: calendar.startOfDay(for: now),
            now: now.addingTimeInterval(1), calendar: calendar
        ), .accepted(refetch: true))
        XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(1)),
                       .scheduleAfter(9, generation: first.generation))
        for offset in [2.0, 3.0, 9.0] {
            XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(offset)), .alreadyScheduled)
        }
        XCTAssertTrue(gate.delayedRefreshFired(generation: first.generation))
        XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(10)), .requestNow)
        let second = gate.begin(now: now.addingTimeInterval(10))
        XCTAssertEqual(second.serial, first.serial + 1)
        XCTAssertFalse(gate.pending)
        XCTAssertFalse(gate.delayScheduled)
        XCTAssertEqual(gate.complete(
            second, responsePeriod: .day, responsePeriodStart: calendar.startOfDay(for: now),
            now: now.addingTimeInterval(10), calendar: calendar
        ), .accepted(refetch: false))
        XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(20)), .requestNow)
    }

    func testSharedAccountingUsesVisibleTabSpacingAndPreservesPendingPublication() {
        var gate = HeaderSummaryGate(period: .day)
        let first = gate.begin(now: now)
        for offset in [0.1, 0.2, 0.3] {
            XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(offset), interval: 2), .queued)
        }
        XCTAssertEqual(gate.complete(
            first, responsePeriod: .day, responsePeriodStart: calendar.startOfDay(for: now),
            now: now.addingTimeInterval(1), calendar: calendar
        ), .accepted(refetch: true), "Pending collector updates must not starve publication")
        var hidden = gate
        XCTAssertEqual(hidden.refreshRequested(now: now.addingTimeInterval(1), interval: 10),
                       .scheduleAfter(9, generation: first.generation))
        XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(1), interval: 2),
                       .scheduleAfter(1, generation: first.generation))
        XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(1.5), interval: 2), .alreadyScheduled)
        XCTAssertTrue(gate.delayedRefreshFired(generation: first.generation))
        XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(2), interval: 2), .requestNow)
        let second = gate.begin(now: now.addingTimeInterval(2))
        XCTAssertEqual(second.serial, first.serial + 1)
        XCTAssertEqual(gate.complete(
            second, responsePeriod: .day, responsePeriodStart: calendar.startOfDay(for: now),
            now: now.addingTimeInterval(2), calendar: calendar
        ), .accepted(refetch: false))
    }

    func testResetSamePeriodStartsImmediatelyAndInvalidatesPreviouslyScheduledWork() {
        var gate = HeaderSummaryGate(period: .month)
        let old = gate.begin(now: now)
        _ = gate.complete(
            old, responsePeriod: .month,
            responsePeriodStart: HeaderTokenPeriod.month.interval(containing: now, calendar: calendar)?.start,
            now: now, calendar: calendar
        )
        XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(1)),
                       .scheduleAfter(9, generation: old.generation))
        let reset = gate.restart(period: .month, now: now.addingTimeInterval(2))
        XCTAssertEqual(reset.generation, old.generation + 1)
        XCTAssertEqual(gate.lastRequestAt, now.addingTimeInterval(2))
        XCTAssertTrue(gate.inFlight)
        XCTAssertFalse(gate.pending)
        XCTAssertFalse(gate.delayScheduled)
        let resetState = gate
        XCTAssertFalse(gate.delayedRefreshFired(generation: old.generation))
        XCTAssertEqual(gate.complete(
            old, responsePeriod: .month, responsePeriodStart: now, now: now, calendar: calendar
        ), .stale)
        XCTAssertEqual(gate, resetState)
    }

    func testNilWrongPeriodAndUnknownOrPastIntervalResponsesNeverPublish() {
        let current = calendar.startOfDay(for: now)
        let cases: [(TokenPeriod?, Date?, Bool)] = [
            (nil, nil, false), (.month, current, false), (.total, current, false),
            (.day, nil, true), (.day, current.addingTimeInterval(-1), true),
            (.day, current, false)
        ]
        for (responsePeriod, start, intervalNeedsRefetch) in cases {
            for queued in [false, true] {
                var gate = HeaderSummaryGate(period: .day)
                let ticket = gate.begin(now: now)
                if queued { _ = gate.refreshRequested(now: now) }
                let usable = responsePeriod == .day && start == current
                let expected: HeaderSummaryGate.ResponseDecision = usable
                    ? .accepted(refetch: queued) : .rejected(refetch: queued || intervalNeedsRefetch)
                XCTAssertEqual(gate.complete(
                    ticket, responsePeriod: responsePeriod, responsePeriodStart: start,
                    now: now, calendar: calendar
                ), expected, "\(String(describing: responsePeriod)), \(String(describing: start)), queued \(queued)")
                XCTAssertFalse(gate.inFlight)
            }
        }
    }

    func testTokensTabAdoptionRequiresPeriodIntervalGenerationAndNonOlderData() throws {
        for period in HeaderTokenPeriod.allCases {
            var gate = HeaderSummaryGate(period: period)
            _ = gate.restart(period: period, now: now)
            let start = try XCTUnwrap(period.interval(containing: now, calendar: calendar)?.start)
            func adopts(
                response: TokenPeriod? = nil, startOverride: Date? = nil, generation: Int? = nil,
                generatedAt: Date? = nil, displayed: (periodStart: Date?, generatedAt: Date)? = nil
            ) -> Bool {
                gate.shouldAdopt(
                    responsePeriod: response ?? period.tokenPeriod, responsePeriodStart: startOverride ?? start,
                    responseGeneratedAt: generatedAt ?? now, requestGeneration: generation ?? gate.generation,
                    displayed: displayed, now: now, calendar: calendar
                )
            }
            XCTAssertTrue(adopts())
            XCTAssertFalse(adopts(response: period.toggled.tokenPeriod))
            XCTAssertFalse(adopts(response: .total))
            XCTAssertFalse(adopts(generation: gate.generation - 1))
            XCTAssertFalse(adopts(startOverride: start.addingTimeInterval(-1)))
            XCTAssertFalse(gate.shouldAdopt(
                responsePeriod: period.tokenPeriod, responsePeriodStart: nil, responseGeneratedAt: now,
                requestGeneration: gate.generation, displayed: nil, now: now, calendar: calendar
            ))
            let displayed = (periodStart: Optional(start), generatedAt: now)
            XCTAssertFalse(adopts(generatedAt: now.addingTimeInterval(-1), displayed: displayed))
            XCTAssertTrue(adopts(displayed: displayed), "Equal freshness is allowed")
            XCTAssertTrue(adopts(generatedAt: now.addingTimeInterval(1), displayed: displayed))
            XCTAssertTrue(adopts(
                generatedAt: now.addingTimeInterval(-1),
                displayed: (start.addingTimeInterval(-1), now.addingTimeInterval(10))
            ), "A current interval replaces a stale displayed interval regardless of its generation time")
        }
    }

    func testDSTMidnightAndMonthRolloverRejectOldIntervalsAndRestartImmediately() throws {
        let formatter = ISO8601DateFormatter()
        let cases: [(HeaderTokenPeriod, String, String, TimeInterval)] = [
            (.day, "2026-03-08T08:00:00Z", "2026-03-09T07:00:00Z", 23 * 3_600),
            (.day, "2026-11-01T07:00:00Z", "2026-11-02T08:00:00Z", 25 * 3_600),
            (.month, "2026-03-01T08:00:00Z", "2026-04-01T07:00:00Z", 743 * 3_600),
            (.month, "2026-12-01T08:00:00Z", "2027-01-01T08:00:00Z", 744 * 3_600)
        ]
        for (period, startText, endText, duration) in cases {
            let start = try XCTUnwrap(formatter.date(from: startText))
            let end = try XCTUnwrap(formatter.date(from: endText))
            let before = end.addingTimeInterval(-0.001)
            let interval = try XCTUnwrap(period.interval(containing: before, calendar: calendar))
            XCTAssertEqual(interval.start, start)
            XCTAssertEqual(interval.end, end)
            XCTAssertEqual(interval.duration, duration)
            XCTAssertFalse(HeaderSummaryGate.needsRollover(
                displayedPeriodStart: start, period: period, now: before, calendar: calendar
            ))
            XCTAssertTrue(HeaderSummaryGate.needsRollover(
                displayedPeriodStart: start, period: period, now: end, calendar: calendar
            ))
            var gate = HeaderSummaryGate(period: period)
            let old = gate.begin(now: before)
            XCTAssertEqual(gate.complete(
                old, responsePeriod: period.tokenPeriod, responsePeriodStart: start, now: end, calendar: calendar
            ), .rejected(refetch: true))
            let fresh = gate.restart(period: period, now: end)
            XCTAssertEqual(fresh.generation, old.generation + 1)
            XCTAssertEqual(gate.lastRequestAt, end, "Rollover bypasses ten-second spacing")
            XCTAssertEqual(gate.complete(
                fresh, responsePeriod: period.tokenPeriod, responsePeriodStart: end, now: end, calendar: calendar
            ), .accepted(refetch: false))
        }
    }

    func testSupersededSerialAndOldTimerCannotMutateNewerRequestOrScheduledRefresh() {
        var gate = HeaderSummaryGate(period: .day)
        let first = gate.begin(now: now)
        let second = gate.begin(now: now.addingTimeInterval(10))
        _ = gate.refreshRequested(now: now.addingTimeInterval(10))
        let waiting = gate
        XCTAssertEqual(gate.complete(
            first, responsePeriod: .day, responsePeriodStart: now, now: now, calendar: calendar
        ), .stale)
        XCTAssertEqual(gate, waiting)
        _ = gate.complete(
            second, responsePeriod: .day, responsePeriodStart: now, now: now, calendar: calendar
        )
        _ = gate.restart(period: .day, now: now.addingTimeInterval(11))
        let current = gate.begin(now: now.addingTimeInterval(12))
        _ = gate.complete(
            current, responsePeriod: .day, responsePeriodStart: now, now: now, calendar: calendar
        )
        XCTAssertEqual(gate.refreshRequested(now: now.addingTimeInterval(13)),
                       .scheduleAfter(9, generation: current.generation))
        let delayed = gate
        XCTAssertFalse(gate.delayedRefreshFired(generation: first.generation))
        XCTAssertEqual(gate, delayed, "An old timer must not clear the new generation's timer")
    }
}

final class TokenRequestGateTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!

    func testBackwardClockRefreshIsImmediateAndForwardClockStillThrottles() throws {
        var completed = TokenRequestGate()
        let serial = try XCTUnwrap(completed.begin(tabVisible: true, now: now))
        XCTAssertEqual(completed.accept(
            serial: serial, responsePeriod: .day, requestedPeriod: .day, currentPeriod: .day
        ), .apply)

        var backward = completed
        let earlier = now.addingTimeInterval(-3_600)
        XCTAssertEqual(backward.refreshRequested(tabVisible: true, now: earlier), .requestNow,
                       "A one-hour clock rollback must not schedule an hour-long delay")
        XCTAssertFalse(backward.delayedRefreshScheduled)
        XCTAssertFalse(backward.refreshQueued)
        XCTAssertFalse(backward.inFlight)

        var forward = completed
        XCTAssertEqual(forward.refreshRequested(tabVisible: true, now: now.addingTimeInterval(1)),
                       .scheduleAfter(1))
        XCTAssertTrue(forward.delayedRefreshScheduled)

        let rebased = try XCTUnwrap(backward.begin(tabVisible: true, now: earlier))
        XCTAssertEqual(backward.lastRequestAt, earlier)
        XCTAssertEqual(backward.accept(
            serial: rebased, responsePeriod: .day, requestedPeriod: .day, currentPeriod: .day
        ), .apply)
        XCTAssertEqual(backward.refreshRequested(tabVisible: true, now: earlier.addingTimeInterval(1)),
                       .scheduleAfter(1))
    }

    func testHiddenTabDoesNotBeginOrRefreshOrMutateAnExistingRequest() throws {
        var gate = TokenRequestGate()
        let fresh = gate
        XCTAssertNil(gate.begin(tabVisible: false, now: now))
        XCTAssertEqual(gate.refreshRequested(tabVisible: false, now: now), .skip)
        XCTAssertEqual(gate, fresh)
        let serial = try XCTUnwrap(gate.begin(tabVisible: true, now: now))
        XCTAssertTrue(gate.inFlight)
        XCTAssertEqual(gate.lastRequestAt, now)
        XCTAssertEqual(gate.refreshRequested(tabVisible: true, now: now), .queued)
        let active = gate
        XCTAssertNil(gate.begin(tabVisible: false, now: now.addingTimeInterval(1)))
        XCTAssertEqual(gate.refreshRequested(tabVisible: false, now: now.addingTimeInterval(1)), .skip)
        XCTAssertEqual(gate, active, "Hiding the tab must not supersede or requeue an existing request")
        XCTAssertEqual(gate.latestSerial, serial)
    }

    func testSupersededResponseCannotClearNewRequestOrItsQueuedRefresh() throws {
        var gate = TokenRequestGate()
        let old = try XCTUnwrap(gate.begin(tabVisible: true, now: now))
        XCTAssertEqual(gate.refreshRequested(tabVisible: true, now: now), .queued)
        let current = try XCTUnwrap(gate.begin(tabVisible: true, now: now.addingTimeInterval(0.1)))
        XCTAssertGreaterThan(current, old)
        XCTAssertFalse(gate.refreshQueued, "A new user-driven request consumes the prior queued refresh")
        XCTAssertEqual(gate.refreshRequested(tabVisible: true, now: now.addingTimeInterval(0.2)), .queued)
        let waiting = gate
        XCTAssertEqual(gate.accept(serial: old, responsePeriod: .day, requestedPeriod: .day, currentPeriod: .month),
                       .discard)
        XCTAssertEqual(gate, waiting, "A stale response must leave all newer-request state untouched")
        XCTAssertEqual(gate.accept(serial: current, responsePeriod: .month, requestedPeriod: .month, currentPeriod: .month),
                       .applyAndRefetch)
        XCTAssertFalse(gate.inFlight)
        XCTAssertFalse(gate.refreshQueued)
        XCTAssertEqual(gate.latestSerial, current)
    }

    func testUsableMismatchedAndNilResponsesChooseApplyIgnoreOrQueuedRefetch() throws {
        let cases: [(response: TokenPeriod?, requested: TokenPeriod, current: TokenPeriod, usable: Bool)] = [
            (.day, .day, .day, true),
            (.month, .day, .day, false),
            (.day, .day, .month, false),
            (nil, .day, .day, false)
        ]
        for test in cases {
            for queued in [false, true] {
                var gate = TokenRequestGate()
                let serial = try XCTUnwrap(gate.begin(tabVisible: true, now: now))
                if queued {
                    XCTAssertEqual(gate.refreshRequested(tabVisible: true, now: now), .queued)
                }
                let expected: TokenRequestGate.ResponseDecision
                if test.usable {
                    expected = queued ? .applyAndRefetch : .apply
                } else {
                    expected = queued ? .refetch : .ignore
                }
                XCTAssertEqual(gate.accept(serial: serial, responsePeriod: test.response,
                                           requestedPeriod: test.requested, currentPeriod: test.current), expected)
                XCTAssertFalse(gate.inFlight)
                XCTAssertFalse(gate.refreshQueued, "Handling the latest response drains the queue exactly once")
                XCTAssertEqual(gate.lastRequestAt, now)
                XCTAssertEqual(gate.latestSerial, serial)
            }
        }
    }

    func testRefreshCoalescesInFlightAndSchedulesOnlyOneRemainder() throws {
        var gate = TokenRequestGate(refreshInterval: 2)
        XCTAssertEqual(gate.refreshRequested(tabVisible: true, now: now), .requestNow)
        XCTAssertFalse(gate.inFlight, "The caller performs begin after requestNow")
        let serial = try XCTUnwrap(gate.begin(tabVisible: true, now: now))
        for _ in 0..<3 {
            XCTAssertEqual(gate.refreshRequested(tabVisible: true, now: now.addingTimeInterval(0.25)), .queued)
        }
        XCTAssertEqual(gate.accept(serial: serial, responsePeriod: .day, requestedPeriod: .day, currentPeriod: .day),
                       .applyAndRefetch)
        guard case .scheduleAfter(let delay) = gate.refreshRequested(
            tabVisible: true, now: now.addingTimeInterval(0.5)
        ) else { return XCTFail("The remaining refresh interval must be scheduled") }
        XCTAssertEqual(delay, 1.5, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(delay, 0.1)
        XCTAssertTrue(gate.delayedRefreshScheduled)
        XCTAssertEqual(gate.refreshRequested(tabVisible: true, now: now.addingTimeInterval(1)), .alreadyScheduled)
        gate.delayedRefreshFired()
        XCTAssertFalse(gate.delayedRefreshScheduled)
        XCTAssertEqual(gate.refreshRequested(tabVisible: true, now: now.addingTimeInterval(2)), .requestNow)
        let next = try XCTUnwrap(gate.begin(tabVisible: true, now: now.addingTimeInterval(2)))
        XCTAssertGreaterThan(next, serial)
        XCTAssertTrue(gate.inFlight)
        XCTAssertFalse(gate.refreshQueued)
    }

    func testDelayedRefreshHasMinimumDelayAndRechecksVisibilityWhenItFires() throws {
        var gate = TokenRequestGate(refreshInterval: 1)
        let serial = try XCTUnwrap(gate.begin(tabVisible: true, now: now))
        XCTAssertEqual(gate.accept(serial: serial, responsePeriod: .total, requestedPeriod: .total, currentPeriod: .total),
                       .apply)
        guard case .scheduleAfter(let delay) = gate.refreshRequested(
            tabVisible: true, now: now.addingTimeInterval(0.99)
        ) else { return XCTFail("A near-deadline refresh should still be scheduled") }
        XCTAssertEqual(delay, 0.1, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(delay, 0.1)
        gate.delayedRefreshFired()
        XCTAssertFalse(gate.delayedRefreshScheduled)
        let fired = gate
        gate.delayedRefreshFired()
        XCTAssertEqual(gate, fired, "A duplicate timer notification is harmless")
        XCTAssertEqual(gate.refreshRequested(tabVisible: false, now: now.addingTimeInterval(1.1)), .skip)
        XCTAssertEqual(gate, fired, "A timer firing while hidden must not schedule another refresh")
        XCTAssertEqual(gate.refreshRequested(tabVisible: true, now: now.addingTimeInterval(1.1)), .requestNow)
    }
}
