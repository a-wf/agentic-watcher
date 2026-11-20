import Foundation
import XCTest
@testable import CAMCore

// Presentation policy only: synthetic committed snapshots and a manual clock.
// No collector, provider, filesystem, sprite artwork or GUI is involved.
final class PetVisualRhythmC1Tests: XCTestCase {
    private func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: seconds)
    }

    private func event(_ kind: PetExpressionEvent, _ token: UInt64, at seconds: TimeInterval) -> PetLiveEvent {
        .init(kind: kind, at: date(seconds), token: token)
    }

    private func snapshot(
        _ seconds: TimeInterval, events: [PetLiveEvent] = [],
        sessions: [PetSessionActivityMarks] = [], reactions: [PetReaction] = [],
        paused: Bool = false, backfill: Bool = false
    ) -> PetExpressionSnapshot {
        .init(
            frame: .init(
                sessions: sessions, ingestionPaused: paused, reactions: reactions, liveEvents: events
            ),
            generatedAt: date(seconds), backfillInProgress: backfill
        )
    }

    private func observe(
        _ rhythm: inout PetVisualRhythm, _ snapshot: PetExpressionSnapshot?,
        state: PetAnimationState = .running, completions: Bool = false,
        canAnimate: Bool = true, now: TimeInterval
    ) {
        rhythm.observe(
            snapshot, factualState: state, completionReactions: completions,
            canAnimate: canAnimate, now: date(now)
        )
    }

    func testCalmRestDoesNotChangeWorkingCountsDetailOrHealthAndDirectionalRows() {
        let marks = PetSessionActivityMarks(rootWork: date(0), latestEvent: date(0))
        let frame = snapshot(1, sessions: [marks], reactions: [
            .init(kind: .subagentCompleted, at: date(1), token: 1)
        ]).frame
        let before = frame
        for optIn in [false, true] {
            let factual = PetActivityResolver.resolve(
                frame: frame, generatedAt: date(1), pollIntervalSeconds: 5, now: date(1),
                acknowledgesCompletions: optIn
            )
            XCTAssertEqual(factual.state, .running)
            XCTAssertEqual(factual.headline, "Working")
            XCTAssertEqual(PetVisualRhythm.restState(for: factual.state), .idle)
            XCTAssertTrue(factual.detail.contains("1 session with a turn or tool start"))
            XCTAssertEqual(factual.detail.contains("work continues"), optIn)
        }
        XCTAssertEqual(frame, before)
        XCTAssertEqual(frame.summary(now: date(1)).count(.working), 1)
        XCTAssertEqual(frame.summary(now: date(1)).count(.idle), 0)
        for state in PetAnimationState.allCases {
            let expected: PetAnimationState = [.running, .waving, .jumping].contains(state) ? .idle : state
            XCTAssertEqual(PetVisualRhythm.restState(for: state), expected, "\(state)")
        }
    }

    func testFirstSnapshotAndFactualChangesAloneNeverAnimate() {
        var rhythm = PetVisualRhythm()
        let first = event(.workStarted, 1, at: 0)
        observe(&rhythm, snapshot(0, events: [first]), now: 0)
        XCTAssertNil(rhythm.acknowledgment, "Even an eligible first snapshot is only a baseline")
        for (index, state) in [PetAnimationState.waving, .running, .jumping, .idle].enumerated() {
            let seconds = Double(index + 1)
            observe(&rhythm, snapshot(seconds, events: [first]), state: state, completions: true, now: seconds)
            XCTAssertNil(rhythm.acknowledgment, "Factual \(state) cannot invent a live trigger")
        }
        observe(&rhythm, snapshot(601), state: .idle, completions: true, now: 601)
        XCTAssertNil(rhythm.acknowledgment, "Inactivity expiry is not completion")
    }

    func testEveryFreshLiveCategoryMapsToOneCycleStartingAtAcceptanceNotWallClockPhase() throws {
        let cases: [(PetExpressionEvent, PetAnimationState, TimeInterval)] = [
            (.workStarted, .running, 0.820), (.workAdded, .running, 0.820),
            (.subagentActive, .running, 0.820), (.sessionOpened, .waving, 0.700),
            (.subagentCompleted, .jumping, 0.840)
        ]
        for (kind, row, duration) in cases {
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(40), completions: true, now: 40)
            let start = 42.137
            observe(&rhythm, snapshot(42, events: [event(kind, 1, at: 42)]), completions: true, now: start)
            let cue = try XCTUnwrap(rhythm.acknowledgment, "\(kind)")
            XCTAssertEqual(cue.row, row)
            XCTAssertEqual(cue.startedAt, date(start))
            XCTAssertEqual(cue.duration, duration)
            XCTAssertEqual(cue.frameIndex(at: date(start)), 0)
            XCTAssertEqual(cue.state(at: date(start + duration - 0.0001)), row)
            XCTAssertNil(cue.state(at: date(start + duration + 0.0001)))
        }
    }

    func testCanonicalCycleVisitsEveryFrameOnceAndNeverWrapsOrRunsBeforeAcceptance() {
        for (row, duration) in [(PetAnimationState.running, 0.820), (.waving, 0.700), (.jumping, 0.840)] {
            let cue = PetVisualAcknowledgment(row: row, startedAt: date(0))
            XCTAssertEqual(cue.duration, duration)
            XCTAssertNil(cue.state(at: date(-0.001)))
            XCTAssertEqual(cue.frameIndex(at: date(-0.001)), 0)
            for index in 0..<row.frameCount {
                let elapsed = duration * (Double(index) + 0.25) / Double(row.frameCount)
                XCTAssertEqual(cue.state(at: date(elapsed)), row)
                XCTAssertEqual(cue.frameIndex(at: date(elapsed)), index)
            }
            XCTAssertNil(cue.state(at: date(duration)), "Exact cycle end must expire")
            XCTAssertNil(cue.state(at: date(duration * 2)))
            XCTAssertEqual(cue.frameIndex(at: date(duration * 2)), row.frameCount - 1, "No looping")
            XCTAssertEqual(cue.frameIndex(at: date(.infinity)), 0)
            XCTAssertNil(cue.state(at: date(.infinity)))
        }
    }

    func testExpiredCueResolvesToRestWithoutAnotherFiveSecondPollWhileWorkingStaysFactual() throws {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(-1), now: -1)
        let committed = snapshot(
            0, events: [event(.workStarted, 1, at: 0)],
            sessions: [.init(rootWork: date(0), latestEvent: date(0))]
        )
        observe(&rhythm, committed, now: 0)
        let cue = try XCTUnwrap(rhythm.acknowledgment)
        for seconds in [0.820, 1.0, 4.999] {
            let factual = PetActivityResolver.resolve(
                frame: committed.frame, generatedAt: committed.generatedAt,
                pollIntervalSeconds: 5, now: date(seconds)
            )
            let effective = cue.state(at: date(seconds)) ?? PetVisualRhythm.restState(for: factual.state)
            XCTAssertEqual(effective, .idle)
            XCTAssertEqual(factual.state, .running)
            XCTAssertEqual(factual.headline, "Working")
        }
        XCTAssertEqual(rhythm.acknowledgment, cue, "Expiry is pure; no snapshot, timer or new event required")
    }

    func testCompletionIsOptInConsumesDisabledTokensAndKeepsOnlyMostSignificantCue() throws {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(0), now: 0)
        let disabled = event(.subagentCompleted, 1, at: 1)
        observe(&rhythm, snapshot(1, events: [disabled]), now: 1)
        XCTAssertNil(rhythm.acknowledgment)
        observe(&rhythm, snapshot(2, events: [disabled]), completions: true, now: 2)
        XCTAssertNil(rhythm.acknowledgment, "Enabling completion must not replay an opted-out event")
        let simultaneous = [
            event(.sessionOpened, 2, at: 3), event(.workStarted, 3, at: 3),
            event(.subagentCompleted, 4, at: 3)
        ]
        observe(&rhythm, snapshot(3, events: Array(simultaneous.reversed())), completions: true, now: 3)
        XCTAssertEqual(try XCTUnwrap(rhythm.acknowledgment).row, .jumping)
        observe(&rhythm, snapshot(3.1, events: simultaneous), completions: false, now: 3.1)
        XCTAssertNil(rhythm.acknowledgment, "Turning off completion cancels the jump, not into a queued work cue")
        observe(&rhythm, snapshot(18, events: simultaneous), completions: true, now: 18)
        XCTAssertNil(rhythm.acknowledgment)

        var optedOut = PetVisualRhythm()
        observe(&optedOut, snapshot(0), now: 0)
        observe(&optedOut, snapshot(3, events: simultaneous), now: 3)
        XCTAssertEqual(optedOut.acknowledgment?.row, .running, "Eligible work wins over opening with completion off")
    }

    func testNoisySnapshotsCannotExtendQueueOrReplayAndNewEventCanStartAtFifteenSecondBoundary() throws {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(-1), completions: true, now: -1)
        observe(&rhythm, snapshot(0, events: [event(.workStarted, 1, at: 0)]), completions: true, now: 0)
        let original = try XCTUnwrap(rhythm.acknowledgment)
        let duringCycle = event(.subagentCompleted, 2, at: 0.1)
        observe(&rhythm, snapshot(0.1, events: [duringCycle]), completions: true, now: 0.1)
        XCTAssertEqual(rhythm.acknowledgment, original, "Noise cannot replace or extend the cycle")
        XCTAssertNil(original.state(at: date(0.820)))
        for second in 1..<15 {
            let seconds = Double(second)
            observe(&rhythm, snapshot(seconds, events: [
                event(.subagentCompleted, UInt64(second + 2), at: seconds)
            ]), completions: true, now: seconds)
            XCTAssertNil(rhythm.acknowledgment, "Cooldown drops rather than queues at \(second) s")
        }
        let latest = event(.sessionOpened, 17, at: 14.999)
        let noisy = snapshot(14.999, events: [latest])
        observe(&rhythm, noisy, completions: true, now: 14.999)
        observe(&rhythm, noisy, completions: true, now: 15)
        XCTAssertNil(rhythm.acknowledgment, "Passing the cooldown boundary cannot replay the last noise")
        observe(&rhythm, snapshot(15, events: [latest, event(.workAdded, 18, at: 15)]),
                completions: true, now: 15)
        XCTAssertEqual(rhythm.acknowledgment?.row, .running)
        XCTAssertEqual(rhythm.acknowledgment?.startedAt, date(15))
        XCTAssertEqual(PetVisualRhythm.cooldown, 15)
    }

    func testHiddenPausedBackfillAndHealthIneligibleEventsAreDiscardedNotReplayedOnRecovery() {
        for reason in ["hidden", "paused", "backfill", "starting", "failed"] {
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(0), now: 0)
            let suppressed = event(.workStarted, 1, at: 1)
            let blocked = snapshot(
                1, events: [suppressed], paused: reason == "paused", backfill: reason == "backfill"
            )
            let state: PetAnimationState = reason == "starting" ? .waiting : (reason == "failed" ? .failed : .running)
            observe(&rhythm, blocked, state: state, canAnimate: reason != "hidden", now: 1)
            XCTAssertNil(rhythm.acknowledgment, reason)
            observe(&rhythm, snapshot(2, events: [suppressed]), now: 2)
            XCTAssertNil(rhythm.acknowledgment, "Recovery must not replay \(reason)")
            observe(&rhythm, snapshot(3, events: [event(.workAdded, 2, at: 3)]), now: 3)
            XCTAssertEqual(rhythm.acknowledgment?.row, .running, "A genuinely new event after \(reason) can play")
        }
    }

    func testSuspensionCancelsCurrentCueRetainsCooldownAndReopenedSnapshotOnlyBaselines() {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(0), now: 0)
        observe(&rhythm, snapshot(1, events: [event(.workStarted, 1, at: 1)]), now: 1)
        XCTAssertNotNil(rhythm.acknowledgment)
        rhythm.suspend()
        XCTAssertNil(rhythm.acknowledgment)
        let whileHidden = event(.sessionOpened, 2, at: 2)
        observe(&rhythm, snapshot(2, events: [whileHidden]), canAnimate: false, now: 2)
        observe(&rhythm, snapshot(3, events: [whileHidden]), now: 3)
        XCTAssertNil(rhythm.acknowledgment)
        observe(&rhythm, snapshot(4, events: [event(.workAdded, 3, at: 4)]), now: 4)
        XCTAssertNil(rhythm.acknowledgment, "Hiding must not reset the start-to-start cooldown")
        let whileAbsent = event(.workStarted, 4, at: 20)
        observe(&rhythm, snapshot(20, events: [whileAbsent]), canAnimate: false, now: 20)
        observe(&rhythm, snapshot(21, events: [whileAbsent]), now: 21)
        XCTAssertNil(rhythm.acknowledgment, "Reopened surface must consume its first snapshot even after cooldown")
        observe(&rhythm, snapshot(22, events: [event(.sessionOpened, 5, at: 22)]), now: 22)
        XCTAssertEqual(rhythm.acknowledgment?.row, .waving)
    }

    func testDuplicateOlderStaleFutureAndMissingSnapshotsCannotReplay() {
        for acceptedAt in [0.999, 31.001] {
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(0), now: 0)
            let invalid = event(.workStarted, 1, at: 1)
            observe(&rhythm, snapshot(1, events: [invalid]), now: acceptedAt)
            XCTAssertNil(rhythm.acknowledgment, "Acceptance requires snapshot age 0...30")
            observe(&rhythm, snapshot(32, events: [invalid]), now: 32)
            XCTAssertNil(rhythm.acknowledgment, "Invalid acceptance still consumes its tokens")
            observe(&rhythm, snapshot(33, events: [event(.workAdded, 2, at: 33)]), now: 33)
            XCTAssertEqual(rhythm.acknowledgment?.row, .running)
        }
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(0), now: 0)
        let live = snapshot(1, events: [event(.workStarted, 1, at: 1)])
        observe(&rhythm, live, now: 1)
        observe(&rhythm, nil, now: 2)
        XCTAssertNil(rhythm.acknowledgment, "Missing input suppresses a currently playing cue")
        observe(&rhythm, live, now: 16)
        observe(&rhythm, snapshot(0.5, events: [event(.subagentCompleted, 99, at: 0.5)]),
                completions: true, now: 16)
        observe(&rhythm, snapshot(17, events: live.frame.liveEvents), now: 17)
        XCTAssertNil(rhythm.acknowledgment, "Duplicate/older snapshots cannot replay or poison the live baseline")
        observe(&rhythm, snapshot(18, events: [event(.workAdded, 2, at: 18)]), now: 18)
        XCTAssertEqual(rhythm.acknowledgment?.row, .running)
    }

    func testSurfaceBaselinesAreIndependentAndDoNotRequireAnExpressionProvider() {
        var header = PetVisualRhythm()
        var desktop = PetVisualRhythm()
        observe(&header, snapshot(0), now: 0)
        observe(&desktop, snapshot(0), canAnimate: false, now: 0)
        let fresh = snapshot(1, events: [event(.workStarted, 1, at: 1)])
        observe(&header, fresh, now: 1)
        observe(&desktop, fresh, canAnimate: false, now: 1)
        XCTAssertEqual(header.acknowledgment?.row, .running)
        XCTAssertNil(desktop.acknowledgment)
        observe(&desktop, snapshot(2, events: fresh.frame.liveEvents), now: 2)
        XCTAssertNil(desktop.acknowledgment)
        observe(&desktop, snapshot(3, events: [event(.sessionOpened, 2, at: 3)]), now: 3)
        XCTAssertEqual(desktop.acknowledgment?.row, .waving)
        XCTAssertEqual(header.acknowledgment?.startedAt, date(1))
    }
}
