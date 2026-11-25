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
        canAnimate: Bool = true, now: TimeInterval, cooldown: TimeInterval = PetVisualRhythm.cooldown,
        minimumReactionDuration: TimeInterval = PetReactionDuration.standard
    ) {
        rhythm.observe(
            snapshot, factualState: state, completionReactions: completions,
            canAnimate: canAnimate, now: date(now), reactionCooldown: cooldown,
            minimumReactionDuration: minimumReactionDuration
        )
    }

    private func observeAmbient(
        _ rhythm: inout PetVisualRhythm, interval: TimeInterval? = 20,
        state: PetAnimationState = .running, canAnimate: Bool = true, now: TimeInterval,
        startsOnInterval: Bool = true,
        random: (ClosedRange<Double>) -> Double = { $0.lowerBound }
    ) {
        rhythm.observeAmbient(
            interval: interval, factualState: state, canAnimate: canAnimate, now: date(now),
            startsOnInterval: startsOnInterval, random: random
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

    func testEveryFreshLiveCategoryLoopsForFiveSecondsByDefaultFromAcceptanceNotWallClockPhase() throws {
        let cases: [(PetExpressionEvent, PetAnimationState)] = [
            (.workStarted, .running), (.workAdded, .running),
            (.subagentActive, .running), (.subagentCompleted, .jumping)
        ]
        for (kind, row) in cases {
            let duration = 5.0
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(40), completions: true, now: 40)
            let start = 42.137
            observe(&rhythm, snapshot(42, events: [event(kind, 1, at: 42)]), completions: true, now: start)
            let cue = try XCTUnwrap(rhythm.acknowledgment, "\(kind)")
            XCTAssertEqual(cue.row, row)
            XCTAssertEqual(cue.startedAt, date(start))
            XCTAssertEqual(cue.duration, duration)
            XCTAssertEqual(cue.frameIndex(at: date(start)), 0)
            let cycle = Double(row.loopMilliseconds) / 1_000
            // Stay inside a frame, not on a boundary whose Double rounding
            // differs after adding an entire atlas cycle.
            XCTAssertEqual(cue.frameIndex(at: date(start + cycle * 0.3125)),
                           cue.frameIndex(at: date(start + cycle * 1.3125)), "The real cue loops its atlas row")
            XCTAssertEqual(cue.state(at: date(start + duration - 0.0001)), row)
            XCTAssertNil(cue.state(at: date(start + duration + 0.0001)))
        }
    }

    func testSessionOpeningsAreConsumedWithoutWaveAttentionOrCompletionAndDoNotUseCooldown() {
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        observe(&rhythm, snapshot(0), completions: true, now: 0)
        observe(&rhythm, snapshot(1, events: [event(.sessionOpened, 1, at: 1)]), completions: true, now: 1)
        XCTAssertNil(rhythm.acknowledgment)
        XCTAssertNil(rhythm.pending)
        XCTAssertEqual(rhythm.takeReports().map(\.event), [.reactionNotUsed(.waveReserved)])
        observe(&rhythm, snapshot(1.1, events: [event(.workStarted, 2, at: 1.1)]), now: 1.1)
        XCTAssertEqual(rhythm.acknowledgment?.row, .running)
        XCTAssertNil(PetVisualPendingCue.row(for: .sessionOpened, role: nil))
    }

    func testVerifiedAnonymousStartsSelectReviewWaitOrWorkWithoutChangingFactualState() throws {
        for (role, row) in [(PetAgentRole.review, PetAnimationState.review), (.planTest, .waiting), (.other, .running)] {
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(0), now: 0)
            let live = PetLiveEvent(kind: .subagentActive, at: date(1), token: 1, agentRole: role)
            let input = snapshot(1, events: [live], sessions: [.init(rootWork: date(0), latestEvent: date(0))])
            observe(&rhythm, input, now: 1)
            XCTAssertEqual(try XCTUnwrap(rhythm.acknowledgment).row, row)
            XCTAssertEqual(input.frame.summary(now: date(1)).count(.working), 1)
            XCTAssertEqual(PetVisualRhythm.restState(for: .running), .idle)
        }
    }

    func testSpontaneousWaveAndJumpUseExistingAmbientCheckAndGestureOriginOnly() throws {
        for (row, cycles) in [(PetAnimationState.waving, 1.4), (.jumping, 1.68)] {
            var rhythm = PetVisualRhythm(reportsTransitions: true)
            observe(&rhythm, snapshot(0), now: 0)
            for time in [0.0, 5, 10, 15] {
                XCTAssertFalse(rhythm.observeAmbient(
                    interval: 20, factualState: .running, canAnimate: true, now: date(time), gesture: row
                ))
            }
            XCTAssertTrue(rhythm.observeAmbient(
                interval: 20, factualState: .running, canAnimate: true, now: date(20), gesture: row,
                random: { _ in XCTFail("A gesture never samples an Idle life"); return 3 }
            ))
            let cue = try XCTUnwrap(rhythm.ambient)
            XCTAssertEqual(cue.row, row)
            XCTAssertEqual(cue.duration, cycles, accuracy: 0.000001)
            XCTAssertEqual(rhythm.takeReports().map(\.event), [.gestureStarted(row)])
            XCTAssertEqual(PetActivityLogEvent.gestureStarted(row).origin, .gesture)
            XCTAssertNil(rhythm.acknowledgment)
            XCTAssertFalse(rhythm.observeAmbient(
                interval: 20, factualState: .running, canAnimate: true, now: date(20.1), gesture: row
            ))
            observe(&rhythm, snapshot(20.2, events: [event(.workAdded, 1, at: 20.2)]), now: 20.2)
            XCTAssertEqual(rhythm.pending?.event, .workAdded, "The gesture does not consume reaction cooldown")
            observe(&rhythm, snapshot(23), now: 23)
            XCTAssertEqual(rhythm.acknowledgment?.row, .running)
        }
    }

    func testOtherSurfaceIdleBlocksIdleButNotIntervalOrCallerDrivenGestures() {
        for startsOnInterval in [true, false] {
            var rhythm = PetVisualRhythm(reportsTransitions: true)
            let noDraw: (ClosedRange<Double>) -> Double = {
                XCTFail("Refused Idle lives and accepted gestures must not draw an Idle duration")
                return $0.lowerBound
            }
            for time in [0.0, 5, 10, 15, 20] {
                XCTAssertFalse(rhythm.observeAmbient(
                    interval: 20, factualState: .idle, canAnimate: true, now: date(time),
                    startsOnInterval: startsOnInterval, idleAllowed: false, random: noDraw
                ))
                XCTAssertNil(rhythm.ambient)
            }
            if startsOnInterval {
                XCTAssertTrue(rhythm.observeAmbient(
                    interval: 20, factualState: .idle, canAnimate: true, now: date(21),
                    gesture: .waving, idleAllowed: false, random: noDraw
                ))
            } else {
                XCTAssertFalse(rhythm.startAmbientLife(now: date(21), idleAllowed: false, random: noDraw))
                XCTAssertTrue(rhythm.startAmbientLife(
                    now: date(21), gesture: .waving, idleAllowed: false, random: noDraw
                ))
            }
            XCTAssertEqual(rhythm.displayedCue?.state(at: date(21)), .waving)
            XCTAssertNil(rhythm.activeIdleLifeEnd(at: date(21)), "A running gesture does not reserve Idle")
            XCTAssertEqual(rhythm.takeReports().map(\.event), [.gestureStarted(.waving)])
        }
    }

    func testCanonicalCycleVisitsEveryFrameOnceAndNeverWrapsOrRunsBeforeAcceptance() {
        for (row, duration) in [
            (PetAnimationState.running, 0.820), (.waving, 0.700), (.jumping, 0.840), (.idle, 1.100)
        ] {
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

    func testExpiredCueResolvesToRestWithoutAnotherPollWhileWorkingStaysFactual() throws {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(-1), now: -1)
        let committed = snapshot(
            0, events: [event(.workStarted, 1, at: 0)],
            sessions: [.init(rootWork: date(0), latestEvent: date(0))]
        )
        observe(&rhythm, committed, now: 0)
        let cue = try XCTUnwrap(rhythm.acknowledgment)
        for seconds in [5.0, 5.001, 5.999] {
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
        XCTAssertNil(original.state(at: date(5)))
        for second in 1..<15 {
            let seconds = Double(second)
            observe(&rhythm, snapshot(seconds, events: [
                event(.subagentCompleted, UInt64(second + 2), at: seconds)
            ]), completions: true, now: seconds)
            if second < 5 {
                XCTAssertEqual(rhythm.acknowledgment, original, "The existing cue lasts the full five seconds")
            } else {
                XCTAssertNil(rhythm.acknowledgment, "Cooldown drops rather than queues at \(second) s")
            }
            XCTAssertNil(rhythm.pending, "Events during a real cue/cooldown cannot chain")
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
        observe(&rhythm, snapshot(22, events: [event(.workAdded, 5, at: 22)]), now: 22)
        XCTAssertEqual(rhythm.acknowledgment?.row, .running)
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
        observe(&desktop, snapshot(3, events: [event(.workAdded, 2, at: 3)]), now: 3)
        XCTAssertEqual(desktop.acknowledgment?.row, .running)
        XCTAssertEqual(header.acknowledgment?.startedAt, date(1))
    }

    func testSelectedCooldownBoundariesDropNoiseAndNeverReplayAfterCadenceChanges() throws {
        let cases: [(input: TimeInterval, gap: TimeInterval)] = [
            (15, 15), (8, 8), (6, 6), (3, 6), (0, 6), (100, 15), (.nan, 15), (.infinity, 15)
        ]
        for (input, gap) in cases {
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(-1), now: -1, cooldown: input)
            observe(&rhythm, snapshot(0, events: [event(.workStarted, 1, at: 0)]), now: 0, cooldown: input)
            let first = try XCTUnwrap(rhythm.acknowledgment)
            let noise = snapshot(gap - 0.001, events: [event(.workAdded, 2, at: gap - 0.001)])
            observe(&rhythm, noise, now: gap - 0.001, cooldown: input)
            XCTAssertNil(rhythm.acknowledgment, "\(input): cooldown consumes, rather than queues, noise")
            observe(&rhythm, noise, now: gap, cooldown: input)
            XCTAssertNil(rhythm.acknowledgment, "The exact \(gap)-second boundary cannot replay noise")
            observe(&rhythm, snapshot(gap, events: [event(.workAdded, 3, at: gap)]),
                    now: gap, cooldown: input)
            XCTAssertEqual(rhythm.acknowledgment?.row, .running)
            XCTAssertEqual(rhythm.acknowledgment?.startedAt.timeIntervalSince(first.startedAt), gap)
        }

        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(-1), now: -1)
        observe(&rhythm, snapshot(0, events: [event(.workStarted, 1, at: 0)]), now: 0)
        let dropped = snapshot(5.9, events: [event(.workAdded, 2, at: 5.9)])
        observe(&rhythm, dropped, now: 5.9)
        observe(&rhythm, dropped, now: 6, cooldown: 6)
        XCTAssertNil(rhythm.acknowledgment, "Moving the slider to Frequent must not replay a dropped event")
        observe(&rhythm, snapshot(6, events: [event(.workAdded, 3, at: 6)]), now: 6, cooldown: 6)
        XCTAssertEqual(rhythm.acknowledgment?.startedAt, date(6))
    }

    func testCallerDrivenAmbientNeverStartsFromIntervalAndSamplesOnlyOncePerAcceptedLife() throws {
        var rhythm = PetVisualRhythm()
        var samples = 0
        observe(&rhythm, snapshot(0), now: 0)
        for time in [0.0, 5, 10, 15, 20, 25] {
            observeAmbient(&rhythm, now: time, startsOnInterval: false, random: {
                samples += 1
                return $0.lowerBound
            })
            XCTAssertNil(rhythm.displayedCue, "The elapsed interval is not a companion opportunity")
        }
        XCTAssertEqual(samples, 0)
        XCTAssertTrue(rhythm.startAmbientLife(now: date(25), random: { _ in samples += 1; return 9 }))
        let life = try XCTUnwrap(rhythm.ambient)
        XCTAssertEqual(life.startedAt, date(25))
        XCTAssertEqual(life.row, .idle)
        XCTAssertEqual(life.duration, 9)
        XCTAssertNil(rhythm.acknowledgment, "Idle life is not a fabricated live reaction")
        XCTAssertFalse(rhythm.startAmbientLife(now: date(25), random: { _ in samples += 1; return 3 }))
        for time in [28.0, 33] {
            observeAmbient(&rhythm, now: time, startsOnInterval: false)
            XCTAssertEqual(rhythm.ambient, life)
        }
        for time in [34.0, 39, 44, 49] {
            observeAmbient(&rhythm, now: time, startsOnInterval: false)
            XCTAssertNil(rhythm.ambient, "Expiry and interval boundaries cannot create another life")
        }
        XCTAssertEqual(samples, 1)
        XCTAssertTrue(rhythm.startAmbientLife(now: date(49), random: { _ in samples += 1; return 9 }))
        XCTAssertEqual(samples, 2)
        XCTAssertNil(rhythm.acknowledgment)
        XCTAssertNil(rhythm.pending)
    }

    func testCallerDrivenAmbientRefusesIneligibleOrOccupiedOpportunitiesWithoutSampling() {
        for reason in ["unchecked", "off", "hidden", "health", "locomotion", "gap", "reversal", "event", "pending"] {
            var rhythm = PetVisualRhythm()
            var samples = 0
            var offeredAt = 1.0
            observe(&rhythm, snapshot(0), now: 0)
            if reason != "unchecked" {
                observeAmbient(
                    &rhythm, interval: reason == "off" ? nil : 20,
                    state: reason == "health" ? .failed : reason == "locomotion" ? .runningLeft : .running,
                    canAnimate: reason != "hidden", now: 0, startsOnInterval: false
                )
            }
            switch reason {
            case "gap": offeredAt = 10.001
            case "reversal": offeredAt = -0.001
            case "event":
                observe(&rhythm, snapshot(1, events: [event(.workStarted, 1, at: 1)]), now: 1)
                XCTAssertNotNil(rhythm.acknowledgment)
            case "pending":
                XCTAssertTrue(rhythm.startAmbientLife(now: date(0), random: { _ in samples += 1; return 9 }))
                observe(&rhythm, snapshot(1, events: [event(.workStarted, 1, at: 1)]), now: 1)
                XCTAssertNotNil(rhythm.pending)
            default: break
            }
            let before = samples
            let life = rhythm.ambient
            let acknowledgment = rhythm.acknowledgment
            let pending = rhythm.pending
            XCTAssertFalse(rhythm.startAmbientLife(now: date(offeredAt), random: {
                _ in samples += 1; return 9
            }), reason)
            XCTAssertEqual(samples, before, "\(reason): refusing an opportunity cannot sample a life")
            XCTAssertEqual(rhythm.ambient, life, reason)
            XCTAssertEqual(rhythm.acknowledgment, acknowledgment, reason)
            XCTAssertEqual(rhythm.pending, pending, reason)
        }
    }

    func testAmbientUsesBoundedIdleLifeOnExistingCheckCadencesWithoutCreatingEvents() throws {
        for (tick, interval, gap) in [(1.0, 20.0, 20.0), (5, 20, 20), (10, 20, 20),
                                      (1, 45, 45), (5, 45, 45), (5, 0.1, 20)] {
            var rhythm = PetVisualRhythm()
            observeAmbient(&rhythm, interval: interval, now: 0)
            for time in stride(from: tick, to: gap, by: tick) {
                observeAmbient(&rhythm, interval: interval, now: time)
                XCTAssertNil(rhythm.displayedCue, "\(tick)-second checks must wait the full \(gap) seconds")
            }
            observeAmbient(&rhythm, interval: interval, now: gap)
            let cue = try XCTUnwrap(rhythm.ambient)
            XCTAssertEqual(cue.row, .idle)
            XCTAssertEqual(cue.row.frameCount, 6)
            XCTAssertEqual(cue.duration, 3)
            XCTAssertEqual(cue.startedAt, date(gap))
            XCTAssertEqual(rhythm.displayedCue, cue)
            XCTAssertNil(rhythm.acknowledgment, "Ambient does not fabricate an activity acknowledgment")
            observeAmbient(&rhythm, interval: interval, now: gap + 0.1)
            XCTAssertEqual(rhythm.ambient, cue, "Repeated checks do not extend or restart the cycle")
            XCTAssertNil(cue.state(at: date(gap + 3)), "The Idle life expires independently of polling")
            for time in stride(from: gap + max(tick, 4), to: gap * 2, by: tick) {
                observeAmbient(&rhythm, interval: interval, now: time)
                XCTAssertNil(rhythm.displayedCue, "No new life before the next full gap")
            }
            observeAmbient(&rhythm, interval: interval, now: gap * 2)
            XCTAssertEqual(rhythm.ambient?.startedAt, date(gap * 2))
        }
    }

    func testAmbientOffChangesSuppressionAndClockDiscontinuitiesCancelAndRestartFullWait() throws {
        for reason in ["off", "invalid", "interval", "suppressed", "health", "roaming", "gap", "reversal", "reset"] {
            var rhythm = PetVisualRhythm()
            for time in [0.0, 5, 10, 15, 20] { observeAmbient(&rhythm, now: time) }
            XCTAssertNotNil(rhythm.ambient, reason)
            var restart = 21.0
            var interval = 20.0
            switch reason {
            case "off": observeAmbient(&rhythm, interval: nil, now: 20.1)
            case "invalid": observeAmbient(&rhythm, interval: .nan, now: 20.1)
            case "interval":
                interval = 45
                restart = 20.1
                observeAmbient(&rhythm, interval: interval, now: restart)
            case "suppressed": observeAmbient(&rhythm, canAnimate: false, now: 20.1)
            case "health": observeAmbient(&rhythm, state: .failed, now: 20.1)
            case "roaming": observeAmbient(&rhythm, state: .runningLeft, now: 20.1)
            case "gap":
                restart = 30.001
                observeAmbient(&rhythm, now: restart)
            case "reversal":
                restart = 19
                observeAmbient(&rhythm, now: restart)
            default: rhythm.resetAmbient()
            }
            XCTAssertNil(rhythm.displayedCue, "Cancel the existing cycle for \(reason)")
            observeAmbient(&rhythm, interval: interval, now: restart)
            for elapsed in stride(from: 5.0, to: interval, by: 5) {
                observeAmbient(&rhythm, interval: interval, now: restart + elapsed)
                XCTAssertNil(rhythm.displayedCue, "\(reason): recovery must not resume or catch up")
            }
            observeAmbient(&rhythm, interval: interval, now: restart + interval - 0.001)
            XCTAssertNil(rhythm.displayedCue, "\(reason): full wait is required")
            observeAmbient(&rhythm, interval: interval, now: restart + interval + 0.001)
            XCTAssertEqual(rhythm.ambient?.startedAt, date(restart + interval + 0.001), reason)
            XCTAssertNil(rhythm.acknowledgment, reason)
        }
        let invalidIntervals: [TimeInterval?] = [nil, 0, -1, .nan, .infinity]
        for invalid in invalidIntervals {
            var rhythm = PetVisualRhythm()
            for time in stride(from: 0.0, through: 100, by: 5) {
                observeAmbient(&rhythm, interval: invalid, now: time)
                XCTAssertNil(rhythm.displayedCue, "Disabled/invalid intervals never animate")
            }
        }
    }

    func testNineSecondAmbientResumesSameFrameAfterAnEightSecondReactionWithoutResampling() throws {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(0), now: 0)
        var samples = 0
        for time in [0.0, 5, 10, 15, 20] {
            observeAmbient(&rhythm, now: time, random: { range in
                XCTAssertEqual(range, 3...10)
                samples += 1
                return 9
            })
        }
        let ambient = try XCTUnwrap(rhythm.ambient)
        XCTAssertEqual(ambient.row, .idle)
        XCTAssertEqual(ambient.duration, 9)
        XCTAssertEqual(samples, 1, "Sample once, only when ambient begins")
        let fresh = snapshot(24, events: [event(.workAdded, 1, at: 24)])
        observe(&rhythm, fresh, now: 24, minimumReactionDuration: 8)
        let real = try XCTUnwrap(rhythm.acknowledgment)
        let resumed = try XCTUnwrap(rhythm.resumingCue)
        XCTAssertEqual(real.row, .running, "Ambient cannot consume the event cooldown")
        XCTAssertEqual(real.duration, 8)
        XCTAssertEqual(real.startedAt, date(24))
        XCTAssertEqual(resumed.startedAt, date(28))
        XCTAssertEqual(resumed.duration, 9)
        XCTAssertEqual(ambient.frameIndex(at: date(24)), resumed.frameIndex(at: date(32)),
                       "Resume the exact active elapsed time/frame after four seconds of Idle")
        XCTAssertEqual(rhythm.activeCue(at: date(31.999)), real)
        XCTAssertEqual(rhythm.activeCue(at: date(32)), resumed, "The handoff does not require polling")
        XCTAssertEqual(rhythm.nextDeadline(after: date(24)), date(32))
        XCTAssertEqual(rhythm.nextDeadline(after: date(32)), date(37))
        observeAmbient(&rhythm, now: 27, random: { _ in samples += 1; return 10 })
        for time in [32.0, 33, 34, 35, 36] {
            observe(&rhythm, fresh, now: time)
            observeAmbient(&rhythm, now: time, random: { _ in samples += 1; return 10 })
            XCTAssertEqual(rhythm.activeCue(at: date(time)), resumed)
            XCTAssertNil(rhythm.acknowledgment, "Polling cannot invent another real cue")
            XCTAssertNil(rhythm.pending)
        }
        XCTAssertNotNil(rhythm.activeCue(at: date(36.999)))
        XCTAssertNil(rhythm.activeCue(at: date(37)), "Nine active seconds plus the eight-second pause")
        XCTAssertEqual(samples, 1, "Resume is not a second life sample")
        let noise = snapshot(38.999, events: [event(.workAdded, 2, at: 38.999)])
        observe(&rhythm, noise, now: 38.999)
        observe(&rhythm, noise, now: 39)
        XCTAssertNil(rhythm.acknowledgment, "Dropped noise is not replayed at the event cooldown boundary")
        observe(&rhythm, snapshot(39, events: [event(.workAdded, 3, at: 39)]), now: 39)
        XCTAssertEqual(rhythm.acknowledgment?.startedAt, date(39), "Cooldown starts only from the real cue")
    }

    func testProtectedAmbientHoldsOnlyLatestFreshEventUntilThreeActiveSeconds() throws {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(0), completions: true, now: 0)
        for time in [0.0, 5, 10, 15, 20] { observeAmbient(&rhythm, now: time, random: { _ in 9 }) }
        let original = try XCTUnwrap(rhythm.ambient)
        for (time, kind, token) in [
            (20.5, PetExpressionEvent.subagentCompleted, UInt64(1)),
            (21.5, .workStarted, 2), (22.5, .workAdded, 3)
        ] {
            observe(&rhythm, snapshot(time, events: [event(kind, token, at: time)]),
                    completions: true, now: time, cooldown: 6)
            XCTAssertNil(rhythm.acknowledgment)
            XCTAssertEqual(rhythm.ambient, original)
            XCTAssertEqual(rhythm.pending?.event, kind, "The latest fresh event replaces, not queues, earlier ones")
            XCTAssertEqual(rhythm.pending?.observedAt, date(time))
            XCTAssertEqual(rhythm.pending?.notBefore, date(23))
            XCTAssertEqual(rhythm.nextDeadline(after: date(time)), date(23))
        }
        let latest = snapshot(22.5, events: [event(.workAdded, 3, at: 22.5)])
        observe(&rhythm, latest, completions: true, now: 22.999, cooldown: 6)
        XCTAssertNil(rhythm.acknowledgment, "No takeover before A + 3 active seconds")
        observe(&rhythm, latest, completions: true, now: 23, cooldown: 6, minimumReactionDuration: 30)
        XCTAssertNil(rhythm.pending)
        XCTAssertEqual(rhythm.acknowledgment?.row, .running, "Latest beats an older, higher-priority completion")
        XCTAssertEqual(rhythm.acknowledgment?.startedAt, date(23))
        XCTAssertEqual(rhythm.acknowledgment?.duration, 30, "Read the setting at playback, not when held")
        XCTAssertEqual(rhythm.resumingCue?.frameIndex(at: date(53)), original.frameIndex(at: date(23)))
    }

    func testPendingFiveSecondAgeBoundaryAndStalePassDiscardWithoutReplay() throws {
        for delay in [5.0, 5.001] {
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(0), now: 0)
            for time in [0.0, 5, 10, 15, 20] { observeAmbient(&rhythm, now: time, random: { _ in 9 }) }
            let held = snapshot(21, events: [event(.workStarted, 1, at: 21)])
            observe(&rhythm, held, now: 21)
            XCTAssertNotNil(rhythm.pending)
            observe(&rhythm, held, now: 21 + delay)
            XCTAssertNil(rhythm.pending)
            if delay == 5 {
                XCTAssertEqual(rhythm.acknowledgment?.startedAt, date(26), "Exact five-second age is still eligible")
            } else {
                XCTAssertNil(rhythm.acknowledgment, "An expired pending event is discarded, not played late")
                observe(&rhythm, held, now: 27)
                XCTAssertNil(rhythm.acknowledgment, "Polling cannot revive expired pending work")
            }
        }
        var stale = PetVisualRhythm()
        observe(&stale, snapshot(-10), now: -10)
        for time in [0.0, 5, 10, 15, 20] { observeAmbient(&stale, now: time, random: { _ in 9 }) }
        let pass = snapshot(-8.5, events: [event(.workStarted, 1, at: -8.5)])
        observe(&stale, pass, now: 21) // Pass age 29.5 s: fresh on offer.
        XCTAssertNotNil(stale.pending)
        observe(&stale, pass, now: 23) // Pass age 31.5 s: stale on promotion.
        XCTAssertNil(stale.pending)
        XCTAssertNil(stale.acknowledgment)
        observe(&stale, snapshot(24, events: pass.frame.liveEvents), now: 24)
        XCTAssertNil(stale.acknowledgment, "A later pass must not reissue the consumed token")
    }

    func testSuppressionDropsPendingAndPausedAmbientWithoutResumeOrCooldownReset() throws {
        for pausedBehindEvent in [false, true] {
            for reason in ["hidden", "failed", "paused", "backfill", "completionOff"] {
                var rhythm = PetVisualRhythm()
                observe(&rhythm, snapshot(0), completions: true, now: 0)
                for time in [0.0, 5, 10, 15, 20] { observeAmbient(&rhythm, now: time, random: { _ in 9 }) }
                let offeredAt = pausedBehindEvent ? 24.0 : 21.0
                let live = snapshot(offeredAt, events: [event(.subagentCompleted, 1, at: offeredAt)])
                observe(&rhythm, live, completions: true, now: offeredAt, cooldown: 6)
                if pausedBehindEvent {
                    XCTAssertNotNil(rhythm.resumingCue)
                } else {
                    XCTAssertNotNil(rhythm.pending)
                }
                let blockedAt = offeredAt + 0.1
                observe(
                    &rhythm,
                    snapshot(blockedAt, events: live.frame.liveEvents,
                             paused: reason == "paused", backfill: reason == "backfill"),
                    state: reason == "failed" ? .failed : .running,
                    completions: reason != "completionOff", canAnimate: reason != "hidden",
                    now: blockedAt, cooldown: 6
                )
                XCTAssertNil(rhythm.pending, reason)
                XCTAssertNil(rhythm.resumingCue, reason)
                XCTAssertNil(rhythm.acknowledgment, reason)
                if pausedBehindEvent {
                    XCTAssertNil(rhythm.ambient, "A cut real cue must discard, not resume, its paused Idle life")
                }
                observe(&rhythm, snapshot(blockedAt + 1, events: live.frame.liveEvents),
                        completions: true, now: blockedAt + 1, cooldown: 6)
                XCTAssertNil(rhythm.acknowledgment, "\(reason): recovery must not replay")
                if pausedBehindEvent {
                    observe(&rhythm, snapshot(29.999, events: [event(.workAdded, 2, at: 29.999)]),
                            now: 29.999, cooldown: 6)
                    XCTAssertNil(rhythm.acknowledgment, "Suppression preserves the real cue's six-second cooldown")
                    observe(&rhythm, snapshot(30, events: [event(.workAdded, 3, at: 30)]), now: 30, cooldown: 6)
                    XCTAssertEqual(rhythm.acknowledgment?.startedAt, date(30))
                }
            }
            let ambientCancellations: [(interval: TimeInterval?, at: TimeInterval)] = [
                (nil, 25), (45, 25), (20, 31), (20, 19)
            ]
            for (interval, time) in ambientCancellations {
                var rhythm = PetVisualRhythm()
                observe(&rhythm, snapshot(0), now: 0)
                for check in [0.0, 5, 10, 15, 20] { observeAmbient(&rhythm, now: check, random: { _ in 9 }) }
                observe(&rhythm, snapshot(24, events: [event(.workStarted, 1, at: 24)]), now: 24)
                XCTAssertNotNil(rhythm.resumingCue)
                let reaction = try XCTUnwrap(rhythm.acknowledgment)
                observeAmbient(&rhythm, interval: interval, now: time)
                XCTAssertNil(rhythm.ambient, "Off/change, >10 s check gap or reversed clock drops the paused life")
                XCTAssertNil(rhythm.resumingCue)
                // Ambient suppression does not stop the independent Copilot reaction.
                let recheck = max(time + 3, reaction.startedAt.timeIntervalSinceReferenceDate + reaction.duration)
                observeAmbient(&rhythm, interval: interval, now: recheck)
                XCTAssertNil(rhythm.activeCue(at: date(recheck)), "A cancelled life cannot resume or catch up")
            }
        }
    }

    func testAmbientLifeSamplesOnceAndClampsUntrustedRandomValues() throws {
        for (sample, expected) in [(9.0, 9.0), (-100, 3), (100, 10), (.nan, 3), (.infinity, 3)] {
            var rhythm = PetVisualRhythm()
            var calls = 0
            for time in [0.0, 5, 10, 15, 20, 21, 22] {
                observeAmbient(&rhythm, now: time, random: { _ in calls += 1; return sample })
            }
            let cue = try XCTUnwrap(rhythm.ambient)
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(cue.row, .idle)
            XCTAssertEqual(cue.duration, expected)
            XCTAssertNotNil(cue.state(at: date(20 + expected - 0.001)))
            XCTAssertNil(cue.state(at: date(20 + expected)))
        }
    }
}
