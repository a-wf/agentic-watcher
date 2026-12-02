import Foundation
import XCTest
@testable import CAMCore

final class PetActivityLogRhythmC1Tests: XCTestCase {
    private func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: seconds)
    }

    private func event(_ kind: PetExpressionEvent, _ token: UInt64, _ at: TimeInterval) -> PetLiveEvent {
        .init(kind: kind, at: date(at), token: token)
    }

    private func snapshot(
        _ seconds: TimeInterval, _ events: [PetLiveEvent] = [], paused: Bool = false, backfill: Bool = false
    ) -> PetExpressionSnapshot {
        .init(frame: .init(sessions: [.init(rootWork: date(0), latestEvent: date(0))],
                           ingestionPaused: paused, liveEvents: events),
              generatedAt: date(seconds), backfillInProgress: backfill)
    }

    private func observe(
        _ rhythm: inout PetVisualRhythm, _ seconds: TimeInterval, _ events: [PetLiveEvent] = [],
        canAnimate: Bool = true, state: PetAnimationState = .running
    ) {
        rhythm.observe(snapshot(seconds, events), factualState: state, statusIsHealth: state == .waiting || state == .failed, completionReactions: true,
                       canAnimate: canAnimate, now: date(seconds))
    }

    func testBatchParityHasIndependentExpectedOracleAcrossBaselineClockStaleAndDisabledEvents() {
        let cases: [(PetExpressionSnapshot, Bool, [PetExpressionEvent], [UInt64], [PetActivityLogReason])] = [
            (snapshot(0, [event(.workStarted, 1, 0)]), true, [], [], []),
            (snapshot(31, [
                event(.workStarted, 5, 32), event(.sessionOpened, 4, 31),
                event(.subagentCompleted, 3, 31), event(.workAdded, 2, 0)
            ]), false, [.sessionOpened], [2, 3, 5], [.stale, .completionReactionsOff, .stale]),
            (snapshot(31, [event(.workStarted, 99, 31)]), true, [], [], []),
            (snapshot(30, [event(.workStarted, 99, 30)]), true, [], [], []),
            (snapshot(32, [event(.workStarted, 6, 32)], paused: true), true, [], [6], [.watcherNotCaughtUp]),
            (snapshot(33, [event(.workAdded, 7, 33)], backfill: true), true, [], [7], [.watcherNotCaughtUp]),
            (snapshot(34, [event(.workStarted, 6, 32), event(.workAdded, 7, 33)]), true, [], [], []),
            (snapshot(35, [event(.workStarted, 8, 5)]), true, [.workStarted], [], []),
            (snapshot(36, [event(.subagentCompleted, 9, 36)]), true, [.subagentCompleted], [], [])
        ]
        var legacy = PetTransitionDetector()
        var reporting = PetTransitionDetector()
        for (input, completions, expected, ignoredTokens, reasons) in cases {
            let before = input
            let batch = reporting.observeBatch(input, completionReactions: completions)
            XCTAssertEqual(legacy.observe(input, completionReactions: completions), expected)
            XCTAssertEqual(batch.accepted.map(\.kind), expected)
            XCTAssertEqual(batch.ignored.map(\.event.token), ignoredTokens)
            XCTAssertEqual(batch.ignored.map(\.reason), reasons)
            XCTAssertEqual(legacy.status, reporting.status)
            XCTAssertEqual(input, before)
        }
    }

    func testFiniteQueueReportsIndividualProvenanceWhileContinuousWorkDoesNotQueue() throws {
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        observe(&rhythm, 0)
        observe(&rhythm, 21, [event(.workAdded, 1, 21), event(.sessionOpened, 2, 21)])
        let notQueued = rhythm.takeReports()
        XCTAssertEqual(notQueued.map(\.event), [.reactionNotUsed(.continuousActivity), .reactionNotUsed(.waveReserved)])
        XCTAssertEqual(notQueued.map(\.liveTokens), [[1], [2]])
        XCTAssertNil(rhythm.acknowledgment)
        XCTAssertNil(rhythm.pending)
        observe(&rhythm, 22, [event(.subagentCompleted, 4, 22), event(.subagentCompleted, 3, 22)])
        let started = rhythm.takeReports()
        XCTAssertEqual(started.map(\.event), [
            .reactionQueued(.subagentCompleted, position: 1), .reactionQueued(.subagentCompleted, position: 2),
            .reactionStarted(.jumping),
        ])
        XCTAssertEqual(started.map(\.liveTokens), [[3], [4], [3]])
        XCTAssertEqual(try XCTUnwrap(rhythm.acknowledgment).row, .jumping)
        observe(&rhythm, 23, [event(.workStarted, 5, 23)])
        XCTAssertEqual(rhythm.takeReports().map(\.event), [.reactionNotUsed(.continuousActivity)])
        observe(&rhythm, 27.05, [event(.subagentCompleted, 4, 22)])
        let next = rhythm.takeReports()
        XCTAssertEqual(next.map(\.event), [.reactionStarted(.jumping)])
        XCTAssertEqual(next.map(\.liveTokens), [[4]])
        observe(&rhythm, 28, [event(.subagentCompleted, 4, 22)])
        XCTAssertTrue(rhythm.takeReports().isEmpty)
    }

    func testReasonsAreOnlyForConsumedEventsAndSuppressionDoesNotReplayAfterRecovery() {
        for (state, animate, expected) in [
            (PetAnimationState.running, false, PetActivityLogReason.cannotAnimate),
            (.waiting, true, .statusRow), (.failed, true, .statusRow)
        ] {
            var rhythm = PetVisualRhythm(reportsTransitions: true)
            observe(&rhythm, 0)
            let blocked = event(.workStarted, 1, 1)
            observe(&rhythm, 1, [blocked], canAnimate: animate, state: state)
            let reports = rhythm.takeReports()
            XCTAssertEqual(reports.map(\.event), [.reactionSkipped(expected)])
            XCTAssertEqual(reports.map(\.liveTokens), [[1]])
            XCTAssertNil(rhythm.acknowledgment)
            observe(&rhythm, 2, [blocked])
            XCTAssertTrue(rhythm.takeReports().isEmpty)
        }
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        observe(&rhythm, 0)
        rhythm.observe(snapshot(31, [event(.workStarted, 1, 0)]), factualState: .running, statusIsHealth: false,
                       completionReactions: false, canAnimate: true, now: date(31))
        XCTAssertEqual(rhythm.takeReports().map(\.event), [.reactionNotUsed(.stale)])
        rhythm.observe(snapshot(32, [event(.subagentCompleted, 2, 32)]), factualState: .running, statusIsHealth: false,
                       completionReactions: false, canAnimate: true, now: date(32))
        XCTAssertEqual(rhythm.takeReports().map(\.event), [.reactionNotUsed(.completionReactionsOff)])
        rhythm.observe(snapshot(33, [event(.workAdded, 3, 33)], paused: true), factualState: .running, statusIsHealth: false,
                       completionReactions: true, canAnimate: true, now: date(33))
        XCTAssertEqual(rhythm.takeReports().map(\.event), [.reactionNotUsed(.watcherNotCaughtUp)])
        observe(&rhythm, 34, [event(.workAdded, 3, 33)])
        XCTAssertTrue(rhythm.takeReports().isEmpty)
    }

    func testSuspensionAndNaturalExpiryAreFiniteAndClockDiscontinuityIsNotActivity() {
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        observe(&rhythm, 0)
        observe(&rhythm, 1, [event(.subagentCompleted, 1, 1)])
        _ = rhythm.takeReports()
        rhythm.suspend(at: date(2), reason: .pointer)
        XCTAssertEqual(rhythm.takeReports().map(\.event), [.reactionStopped(.pointer)])
        rhythm.suspend(at: date(2), reason: .pointer)
        XCTAssertTrue(rhythm.takeReports().isEmpty)
        for time in [20.0, 25, 30, 35, 40] {
            rhythm.observeAmbient(interval: 20, factualState: .idle, canAnimate: true,
                                  now: date(time), random: { _ in 9 })
        }
        XCTAssertEqual(rhythm.takeReports().map(\.event), [.restingStarted(seconds: 9)])
        rhythm.observeAmbient(interval: 20, factualState: .idle, canAnimate: true,
                              now: date(40.5), random: { _ in XCTFail("An active life cannot sample again"); return 9 })
        rhythm.observeAmbient(interval: 20, factualState: .idle, canAnimate: true,
                              now: date(40.4), random: { _ in XCTFail("Clock reversal cannot sample life"); return 9 })
        XCTAssertEqual(rhythm.takeReports().map(\.event), [.restingStopped(.discontinuity)])
        XCTAssertEqual(rhythm.ambient?.state(at: date(41.099)), .idle)
        XCTAssertNil(rhythm.ambient?.state(at: date(41.101)))
        XCTAssertEqual(rhythm.nextDeadline(after: date(40.4)), date(41.1))
        rhythm.observeAmbient(interval: 20, factualState: .idle, canAnimate: true,
                              now: date(41.101), random: { _ in XCTFail("Restarted wait cannot sample life"); return 9 })
        XCTAssertNil(rhythm.activeCue(at: date(41.101)))
    }

    func testReportingPreservesStateDeadlinesAndRandomDrawsOverMixedSequence() {
        var ordinary = PetVisualRhythm()
        var reporting = PetVisualRhythm(reportsTransitions: true)
        var ordinaryDraws = 0
        var reportingDraws = 0
        let liveEvents = [
            event(.workStarted, 1, 21), event(.subagentCompleted, 2, 22),
            event(.workAdded, 3, 27), event(.sessionOpened, 4, 50)
        ]
        for second in 0...90 {
            let time = Double(second)
            let events = liveEvents.filter { $0.at <= date(time) }
            let canAnimate = !(60...65).contains(second)
            let input = snapshot(time, events, paused: second == 30, backfill: second == 31)
            ordinary.observe(input, factualState: .idle, statusIsHealth: false, completionReactions: true,
                             canAnimate: canAnimate, now: date(time))
            reporting.observe(input, factualState: .idle, statusIsHealth: false, completionReactions: true,
                              canAnimate: canAnimate, now: date(time))
            ordinary.observeAmbient(interval: 20, factualState: .idle, canAnimate: canAnimate,
                                    now: date(time), random: { _ in ordinaryDraws += 1; return 9 })
            reporting.observeAmbient(interval: 20, factualState: .idle, canAnimate: canAnimate,
                                     now: date(time), random: { _ in reportingDraws += 1; return 9 })
            XCTAssertEqual(ordinary.acknowledgment, reporting.acknowledgment)
            XCTAssertEqual(ordinary.ambient, reporting.ambient)
            // Logging adds only correlation metadata, not pending behavior.
            XCTAssertEqual(ordinary.pending?.event, reporting.pending?.event)
            XCTAssertEqual(ordinary.pending?.notBefore, reporting.pending?.notBefore)
            XCTAssertEqual(ordinary.nextDeadline(after: date(time)), reporting.nextDeadline(after: date(time)))
            XCTAssertEqual(ordinaryDraws, reportingDraws)
            XCTAssertTrue(ordinary.reports.isEmpty)
            _ = reporting.takeReports()
        }
        XCTAssertGreaterThan(ordinaryDraws, 0, "Exercise real life starts, not a constant-only comparison")
    }

    func testIdleChecksDoNotAccumulateReportsAndUndrainedBusyReportsAreBounded() {
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        observe(&rhythm, 0)
        for second in 1...1_000 { observe(&rhythm, Double(second)) }
        XCTAssertTrue(rhythm.reports.isEmpty)
        XCTAssertNil(rhythm.nextDeadline(after: date(1_000)))
        for index in 1...300 {
            let time = Double(1_000 + index)
            observe(&rhythm, time, [event(.workAdded, UInt64(index), time)], canAnimate: false)
        }
        XCTAssertEqual(rhythm.reports.count, 256)
        XCTAssertEqual(rhythm.reports.first?.liveTokens, [45])
        XCTAssertEqual(rhythm.reports.last?.liveTokens, [300])
        XCTAssertTrue(rhythm.reports.allSatisfy { $0.event == .reactionSkipped(.cannotAnimate) })
        XCTAssertEqual(rhythm.takeReports().count, 256)
        XCTAssertTrue(rhythm.takeReports().isEmpty)
    }
}
