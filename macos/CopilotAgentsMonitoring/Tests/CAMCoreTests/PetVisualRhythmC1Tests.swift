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
        canAnimate: Bool = true, now: TimeInterval,
        minimumReactionDuration: TimeInterval = PetReactionDuration.standard
    ) {
        rhythm.observe(
            snapshot, factualState: state, statusIsHealth: state == .failed || state == .waiting,
            completionReactions: completions, canAnimate: canAnimate, now: date(now),
            minimumReactionDuration: minimumReactionDuration
        )
    }

    private func observeAmbient(
        _ rhythm: inout PetVisualRhythm, interval: TimeInterval? = 20,
        state: PetAnimationState = .idle, canAnimate: Bool = true, now: TimeInterval,
        startsOnInterval: Bool = true,
        random: (ClosedRange<Double>) -> Double = { $0.lowerBound }
    ) {
        rhythm.observeAmbient(
            interval: interval, factualState: state, canAnimate: canAnimate, now: date(now),
            startsOnInterval: startsOnInterval, random: random
        )
    }

    func testOngoingWorkKeepsItsRowCountsAndLogProvenance() {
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
            XCTAssertEqual(PetVisualRhythm.restState(for: factual.state), .running)
            XCTAssertEqual(factual.source, .sessionLog)
            XCTAssertEqual(factual.detail.contains("work continues"), optIn)
        }
        XCTAssertEqual(frame, before)
        XCTAssertEqual(frame.summary(now: date(1)).count(.working), 1)
        XCTAssertEqual(frame.summary(now: date(1)).count(.idle), 0)
        for state in PetAnimationState.allCases {
            let expected: PetAnimationState = [.waving, .jumping].contains(state) ? .idle : state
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

    func testOnlyCompletionIsFiniteAndLoopsForWholeCyclesFromAcceptance() throws {
        let cases: [(PetExpressionEvent, PetAnimationState)] = [
            (.workStarted, .running), (.workAdded, .running),
            (.subagentActive, .running), (.subagentCompleted, .jumping)
        ]
        for (kind, row) in cases {
            let duration = 5.04
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(40), completions: true, now: 40)
            let start = 42.137
            observe(&rhythm, snapshot(42, events: [event(kind, 1, at: 42)]), completions: true, now: start)
            if kind != .subagentCompleted {
                XCTAssertNil(rhythm.acknowledgment)
                XCTAssertNil(rhythm.pending, "\(kind) belongs to current activity, not the finite queue")
                continue
            }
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
        XCTAssertNil(rhythm.acknowledgment, "ongoing work after opening is not a finite wave or cue")
        XCTAssertNil(PetVisualPendingCue.row(for: .sessionOpened, role: nil))
    }

    func testVerifiedAnonymousActorsSelectContinuousReviewPlanTestAndWorkPoses() {
        for (role, row) in [(PetAgentRole.review, PetAnimationState.review), (.planTest, .waiting), (.other, .running)] {
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(0), now: 0)
            let live = PetLiveEvent(kind: .subagentActive, at: date(1), token: 1, agentRole: role)
            let input = snapshot(1, events: [live], sessions: [.init(
                rootWork: date(0), latestEvent: date(0), childActors: [.init(role: role, work: date(1))]
            )])
            observe(&rhythm, input, now: 1)
            let presentation = PetActivityResolver.resolve(
                frame: input.frame, generatedAt: date(40), pollIntervalSeconds: 5, now: date(40)
            )
            XCTAssertEqual(presentation.state, row)
            XCTAssertTrue(presentation.isActivity)
            XCTAssertFalse(presentation.isHealth)
            XCTAssertNil(rhythm.acknowledgment)
            XCTAssertEqual(input.frame.summary(now: date(1)).count(.working), 1)
        }
    }

    func testSpontaneousWaveAndJumpUseExistingAmbientCheckAndGestureOriginOnly() throws {
        for (row, cycles) in [(PetAnimationState.waving, 1.4), (.jumping, 1.68)] {
            var rhythm = PetVisualRhythm(reportsTransitions: true)
            observe(&rhythm, snapshot(0), now: 0)
            for time in [0.0, 5, 10, 15] {
                XCTAssertFalse(rhythm.observeAmbient(
                    interval: 20, factualState: .idle, canAnimate: true, now: date(time), gesture: row
                ))
            }
            XCTAssertTrue(rhythm.observeAmbient(
                interval: 20, factualState: .idle, canAnimate: true, now: date(20), gesture: row,
                random: { _ in XCTFail("A gesture never samples an Idle life"); return 3 }
            ))
            let cue = try XCTUnwrap(rhythm.ambient)
            XCTAssertEqual(cue.row, row)
            XCTAssertEqual(cue.duration, cycles, accuracy: 0.000001)
            XCTAssertEqual(rhythm.takeReports().map(\.event), [.gestureStarted(row)])
            XCTAssertEqual(PetActivityLogEvent.gestureStarted(row).origin, .gesture)
            XCTAssertNil(rhythm.acknowledgment)
            XCTAssertFalse(rhythm.observeAmbient(
                interval: 20, factualState: .idle, canAnimate: true, now: date(20.1), gesture: row
            ))
            let completion = event(.subagentCompleted, 1, at: 20.2)
            observe(&rhythm, snapshot(20.2, events: [completion]), completions: true, now: 20.2)
            XCTAssertEqual(rhythm.pending?.event, .subagentCompleted)
            XCTAssertEqual(rhythm.activeCue(at: date(20.3)), cue)
            observe(&rhythm, snapshot(20 + cycles + 0.001), completions: true, now: 20 + cycles + 0.001)
            XCTAssertEqual(rhythm.acknowledgment?.row, .jumping, "the decorative start does not throttle Copilot")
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

    func testExpiredCompletionReturnsToContinuousWorkWithoutAnotherPoll() throws {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(-1), completions: true, now: -1)
        let committed = snapshot(
            0, events: [event(.subagentCompleted, 1, at: 0)],
            sessions: [.init(rootWork: date(0), latestEvent: date(0))]
        )
        observe(&rhythm, committed, completions: true, now: 0)
        let cue = try XCTUnwrap(rhythm.acknowledgment)
        for seconds in [5.041, 5.999, 55] {
            let factual = PetActivityResolver.resolve(
                frame: committed.frame, generatedAt: committed.generatedAt,
                pollIntervalSeconds: 5, now: date(seconds)
            )
            let effective = cue.state(at: date(seconds)) ?? PetVisualRhythm.restState(for: factual.state)
            XCTAssertEqual(effective, .running)
            XCTAssertEqual(factual.state, .running)
            XCTAssertEqual(factual.headline, "Working")
        }
        XCTAssertEqual(rhythm.acknowledgment, cue, "Expiry is pure; no snapshot, timer or new event required")
    }

    func testCompletionIsOptInAndDisablingDoesNotCutAnActiveJump() throws {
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
        let jump = try XCTUnwrap(rhythm.acknowledgment)
        XCTAssertEqual(jump.row, .jumping)
        observe(&rhythm, snapshot(3.1, events: simultaneous), completions: false, now: 3.1)
        XCTAssertEqual(rhythm.acknowledgment, jump, "Turning off completion does not cut a jump already shown")
        observe(&rhythm, snapshot(18, events: simultaneous), completions: true, now: 18)
        XCTAssertNil(rhythm.acknowledgment)

        var optedOut = PetVisualRhythm()
        observe(&optedOut, snapshot(0), now: 0)
        observe(&optedOut, snapshot(3, events: simultaneous), now: 3)
        XCTAssertNil(optedOut.acknowledgment, "Work and opening do not invent finite cues with completion off")
    }

    func testRepeatedSnapshotsCannotExtendOrReplayFiniteWork() throws {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(-1), completions: true, now: -1)
        observe(&rhythm, snapshot(0, events: [event(.subagentCompleted, 1, at: 0)]), completions: true, now: 0)
        let original = try XCTUnwrap(rhythm.acknowledgment)
        let repeated = event(.subagentCompleted, 1, at: 0)
        observe(&rhythm, snapshot(4, events: [repeated]), completions: true, now: 4)
        XCTAssertEqual(rhythm.acknowledgment, original)
        XCTAssertNil(rhythm.pending)
        observe(&rhythm, snapshot(5.041, events: [repeated]), completions: true, now: 5.041)
        XCTAssertNil(rhythm.acknowledgment)
        observe(&rhythm, snapshot(5.05, events: [event(.subagentCompleted, 2, at: 5.05)]),
                completions: true, now: 5.05)
        XCTAssertEqual(rhythm.acknowledgment?.startedAt, date(5.05), "No 15-second gate on reactions")
    }

    func testHiddenPausedBackfillAndHealthIneligibleEventsAreDiscardedNotReplayedOnRecovery() {
        for reason in ["hidden", "paused", "backfill", "starting", "failed"] {
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(0), now: 0)
            let suppressed = event(.subagentCompleted, 1, at: 1)
            let blocked = snapshot(
                1, events: [suppressed], paused: reason == "paused", backfill: reason == "backfill"
            )
            let state: PetAnimationState = reason == "starting" ? .waiting : (reason == "failed" ? .failed : .running)
            observe(&rhythm, blocked, state: state, completions: true, canAnimate: reason != "hidden", now: 1)
            XCTAssertNil(rhythm.acknowledgment, reason)
            observe(&rhythm, snapshot(2, events: [suppressed]), completions: true, now: 2)
            XCTAssertNil(rhythm.acknowledgment, "Recovery must not replay \(reason)")
            observe(&rhythm, snapshot(3, events: [event(.subagentCompleted, 2, at: 3)]), completions: true, now: 3)
            XCTAssertEqual(rhythm.acknowledgment?.row, .jumping, "A genuinely new event after \(reason) can play")
        }
    }

    func testSuspensionCancelsCurrentCueAndReopenedSnapshotOnlyBaselines() {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(0), now: 0)
        observe(&rhythm, snapshot(1, events: [event(.subagentCompleted, 1, at: 1)]), completions: true, now: 1)
        XCTAssertNotNil(rhythm.acknowledgment)
        rhythm.suspend()
        XCTAssertNil(rhythm.acknowledgment)
        let whileHidden = event(.subagentCompleted, 2, at: 2)
        observe(&rhythm, snapshot(2, events: [whileHidden]), completions: true, canAnimate: false, now: 2)
        observe(&rhythm, snapshot(3, events: [whileHidden]), completions: true, now: 3)
        XCTAssertNil(rhythm.acknowledgment)
        observe(&rhythm, snapshot(4, events: [event(.subagentCompleted, 3, at: 4)]), completions: true, now: 4)
        XCTAssertEqual(rhythm.acknowledgment?.row, .jumping, "No cooldown on finite Copilot events")
        let whileAbsent = event(.subagentCompleted, 4, at: 20)
        observe(&rhythm, snapshot(20, events: [whileAbsent]), completions: true, canAnimate: false, now: 20)
        observe(&rhythm, snapshot(21, events: [whileAbsent]), completions: true, now: 21)
        XCTAssertNil(rhythm.acknowledgment, "Reopened surface cannot replay the hidden event")
        observe(&rhythm, snapshot(22, events: [event(.subagentCompleted, 5, at: 22)]), completions: true, now: 22)
        XCTAssertEqual(rhythm.acknowledgment?.row, .jumping)
    }

    func testDuplicateOlderStaleFutureAndMissingSnapshotsCannotReplay() {
        for acceptedAt in [0.999, 31.001] {
            var rhythm = PetVisualRhythm()
            observe(&rhythm, snapshot(0), now: 0)
            let invalid = event(.subagentCompleted, 1, at: 1)
            observe(&rhythm, snapshot(1, events: [invalid]), completions: true, now: acceptedAt)
            XCTAssertNil(rhythm.acknowledgment, "Acceptance requires snapshot age 0...30")
            observe(&rhythm, snapshot(32, events: [invalid]), completions: true, now: 32)
            XCTAssertNil(rhythm.acknowledgment, "Invalid acceptance still consumes its tokens")
            observe(&rhythm, snapshot(33, events: [event(.subagentCompleted, 2, at: 33)]), completions: true, now: 33)
            XCTAssertEqual(rhythm.acknowledgment?.row, .jumping)
        }
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(0), now: 0)
        let live = snapshot(1, events: [event(.subagentCompleted, 1, at: 1)])
        observe(&rhythm, live, completions: true, now: 1)
        let playing = rhythm.acknowledgment
        observe(&rhythm, nil, completions: true, now: 2)
        XCTAssertEqual(rhythm.acknowledgment, playing, "an absent pass is not a safety failure")
        observe(&rhythm, live, completions: true, now: 16)
        observe(&rhythm, snapshot(0.5, events: [event(.subagentCompleted, 99, at: 0.5)]),
                completions: true, now: 16)
        observe(&rhythm, snapshot(17, events: live.frame.liveEvents), completions: true, now: 17)
        XCTAssertNil(rhythm.acknowledgment, "Duplicate/older snapshots cannot replay or poison the live baseline")
        observe(&rhythm, snapshot(18, events: [event(.subagentCompleted, 2, at: 18)]), completions: true, now: 18)
        XCTAssertEqual(rhythm.acknowledgment?.row, .jumping)
    }

    func testSurfaceBaselinesAreIndependentAndDoNotRequireAnExpressionProvider() {
        var header = PetVisualRhythm()
        var desktop = PetVisualRhythm()
        observe(&header, snapshot(0), now: 0)
        observe(&desktop, snapshot(0), canAnimate: false, now: 0)
        let fresh = snapshot(1, events: [event(.subagentCompleted, 1, at: 1)])
        observe(&header, fresh, completions: true, now: 1)
        observe(&desktop, fresh, completions: true, canAnimate: false, now: 1)
        XCTAssertEqual(header.acknowledgment?.row, .jumping)
        XCTAssertNil(desktop.acknowledgment)
        observe(&desktop, snapshot(2, events: fresh.frame.liveEvents), completions: true, now: 2)
        XCTAssertNil(desktop.acknowledgment)
        observe(&desktop, snapshot(3, events: [event(.subagentCompleted, 2, at: 3)]), completions: true, now: 3)
        XCTAssertEqual(desktop.acknowledgment?.row, .jumping)
        XCTAssertEqual(header.acknowledgment?.startedAt, date(1))
    }

    func testDecorativeSpacingCoversAmbientToGestureAtEachSelectedBoundary() {
        for gap in [15.0, 8, 6] {
            var rhythm = PetVisualRhythm()
            observeAmbient(&rhythm, now: 0, startsOnInterval: false)
            XCTAssertTrue(rhythm.startAmbientLife(now: date(0), minimumDecorativeSpacing: gap, random: { _ in 3 }))
            for time in [3.4, gap - 0.001] {
                observeAmbient(&rhythm, now: time, startsOnInterval: false)
                XCTAssertFalse(rhythm.startAmbientLife(
                    now: date(time), gesture: .waving, minimumDecorativeSpacing: gap
                ))
            }
            observeAmbient(&rhythm, now: gap, startsOnInterval: false)
            XCTAssertTrue(rhythm.startAmbientLife(now: date(gap), gesture: .waving, minimumDecorativeSpacing: gap))
            XCTAssertEqual(rhythm.ambient?.row, .waving)
        }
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
                    state: reason == "health" ? .failed : reason == "locomotion" ? .runningLeft : .idle,
                    canAnimate: reason != "hidden", now: 0, startsOnInterval: false
                )
            }
            switch reason {
            case "gap": offeredAt = 10.001
            case "reversal": offeredAt = -0.001
            case "event":
                observe(&rhythm, snapshot(1, events: [event(.subagentCompleted, 1, at: 1)]), completions: true, now: 1)
                XCTAssertNotNil(rhythm.acknowledgment)
            case "pending":
                XCTAssertTrue(rhythm.startAmbientLife(now: date(0), random: { _ in samples += 1; return 9 }))
                observe(&rhythm, snapshot(1, events: [event(.subagentCompleted, 1, at: 1)]), completions: true, now: 1)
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
            case "health": observeAmbient(&rhythm, state: .failed, canAnimate: false, now: 20.1)
            case "roaming":
                observeAmbient(&rhythm, state: .runningLeft, now: 20.1)
                XCTAssertEqual(rhythm.activeCue(at: date(20.2))?.row, .idle, "normal movement cannot cut the current cycle")
                XCTAssertNil(rhythm.activeCue(at: date(21.101)), "the first Idle cycle lasts 1.1 s")
                restart = 21.101
            case "gap":
                restart = 30.001
                observeAmbient(&rhythm, now: restart)
            case "reversal":
                restart = 19
                observeAmbient(&rhythm, now: restart)
            default: rhythm.resetAmbient()
            }
            XCTAssertNil(rhythm.activeCue(at: date(restart)), "Old life must not survive the reset for \(reason)")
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

    func testDecorativeLifeYieldsAtWholeIdleCycleToFiniteReaction() throws {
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
        let fresh = snapshot(24, events: [event(.subagentCompleted, 1, at: 24)])
        observe(&rhythm, fresh, completions: true, now: 24, minimumReactionDuration: 8)
        XCTAssertEqual(rhythm.activeCue(at: date(24)), ambient)
        XCTAssertEqual(rhythm.pending?.liveTokens, [1])
        XCTAssertNil(rhythm.acknowledgment)
        observe(&rhythm, fresh, completions: true, now: 24.401, minimumReactionDuration: 8)
        let real = try XCTUnwrap(rhythm.acknowledgment)
        XCTAssertEqual(real.row, .jumping)
        XCTAssertEqual(real.duration, 8.4)
        XCTAssertEqual(samples, 1)
    }

    func testAmbientKeepsDistinctFiniteEventsInOrderUntilCurrentCycleYield() throws {
        var rhythm = PetVisualRhythm()
        observe(&rhythm, snapshot(0), completions: true, now: 0)
        for time in [0.0, 5, 10, 15, 20] { observeAmbient(&rhythm, now: time, random: { _ in 9 }) }
        let original = try XCTUnwrap(rhythm.ambient)
        for (time, kind, token) in [
            (20.5, PetExpressionEvent.subagentCompleted, UInt64(1)),
            (20.7, .workStarted, 2), (20.9, .subagentCompleted, 3)
        ] {
            observe(&rhythm, snapshot(time, events: [event(kind, token, at: time)]),
                    completions: true, now: time)
            XCTAssertNil(rhythm.acknowledgment)
            XCTAssertEqual(rhythm.ambient, original)
            XCTAssertEqual(rhythm.pending?.liveTokens, [1], "the oldest completion retains its position")
            XCTAssertEqual(rhythm.pending?.observedAt, date(20.5))
            XCTAssertEqual(try XCTUnwrap(rhythm.pending?.notBefore), date(21.1))
        }
        let latest = snapshot(20.9, events: [event(.subagentCompleted, 3, at: 20.9)])
        observe(&rhythm, latest, completions: true, now: 21.099)
        XCTAssertNil(rhythm.acknowledgment, "No takeover before the first full Idle cycle")
        observe(&rhythm, latest, completions: true, now: 21.1, minimumReactionDuration: 30)
        XCTAssertEqual(rhythm.pending?.liveTokens, [3])
        XCTAssertEqual(rhythm.acknowledgment?.row, .jumping)
        XCTAssertEqual(rhythm.acknowledgment?.duration, 30.24, "Read the setting at playback, not when held")
        XCTAssertNil(rhythm.ambient, "A waiting reaction ends the decorative life")
    }

    func testAdmissionFreshnessDoesNotReplaceQueueExpiryAndRepeatedPassDoesNotReplay() {
        var stale = PetVisualRhythm()
        observe(&stale, snapshot(-10), now: -10)
        for time in [0.0, 5, 10, 15, 20] { observeAmbient(&stale, now: time, random: { _ in 9 }) }
        let pass = snapshot(-8.5, events: [event(.subagentCompleted, 1, at: -8.5)])
        observe(&stale, pass, completions: true, now: 21) // Pass age 29.5 s: fresh on offer.
        XCTAssertNotNil(stale.pending)
        observe(&stale, pass, completions: true, now: 21.101) // Snapshot age exceeds 30 s; queue age does not.
        XCTAssertNil(stale.pending)
        XCTAssertEqual(stale.acknowledgment?.row, .jumping)
        observe(&stale, snapshot(29, events: pass.frame.liveEvents), completions: true, now: 29)
        XCTAssertNil(stale.acknowledgment, "A later pass must not reissue the consumed token")
    }

    func testSafetyDropsPendingAndDoesNotReplayOnRecovery() throws {
        for pausedBehindEvent in [false, true] {
            for reason in ["hidden", "failed", "paused", "backfill"] {
                var rhythm = PetVisualRhythm()
                observe(&rhythm, snapshot(0), completions: true, now: 0)
                for time in [0.0, 5, 10, 15, 20] { observeAmbient(&rhythm, now: time, random: { _ in 9 }) }
                let offeredAt = pausedBehindEvent ? 24.4 : 21.0
                let live = snapshot(offeredAt, events: [event(.subagentCompleted, 1, at: offeredAt)])
                observe(&rhythm, live, completions: true, now: offeredAt)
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
                    state: ["failed", "paused"].contains(reason) ? .failed : .running,
                    completions: true, canAnimate: !["hidden", "backfill"].contains(reason),
                    now: blockedAt
                )
                XCTAssertNil(rhythm.pending, reason)
                XCTAssertNil(rhythm.resumingCue, reason)
                XCTAssertNil(rhythm.acknowledgment, reason)
                if pausedBehindEvent {
                    XCTAssertNil(rhythm.ambient, "A cut real cue must discard, not resume, its paused Idle life")
                }
                observe(&rhythm, snapshot(blockedAt + 1, events: live.frame.liveEvents),
                        completions: true, now: blockedAt + 1)
                XCTAssertNil(rhythm.acknowledgment, "\(reason): recovery must not replay")
                if pausedBehindEvent {
                    observe(&rhythm, snapshot(28, events: [event(.subagentCompleted, 2, at: 28)]),
                            completions: true, now: 28)
                    XCTAssertEqual(rhythm.acknowledgment?.startedAt, date(28), "no reaction cooldown after recovery")
                }
            }
            let ambientCancellations: [(interval: TimeInterval?, at: TimeInterval)] = [
                (nil, 25), (45, 25), (20, 31), (20, 19)
            ]
            for (interval, time) in ambientCancellations {
                var rhythm = PetVisualRhythm()
                observe(&rhythm, snapshot(0), now: 0)
                for check in [0.0, 5, 10, 15, 20] { observeAmbient(&rhythm, now: check, random: { _ in 9 }) }
                observe(&rhythm, snapshot(24.4, events: [event(.subagentCompleted, 1, at: 24.4)]),
                        completions: true, now: 24.4)
                XCTAssertNotNil(rhythm.resumingCue)
                let reaction = try XCTUnwrap(rhythm.acknowledgment)
                observeAmbient(&rhythm, interval: interval, now: time)
                if time == 31 {
                    // This clock gap is observed after the reaction has
                    // ended. At 31 s the second resumed Idle cycle is
                    // playing (reaction ends at 24.4 + 5.04).
                    let boundary = 24.4 + 5.04 + 2 * 1.1
                    XCTAssertEqual(rhythm.ambient?.state(at: date(boundary - 0.001)), .idle)
                    XCTAssertNil(rhythm.ambient?.state(at: date(boundary + 0.001)))
                } else {
                    XCTAssertNil(rhythm.ambient, "Off, interval change, or a now-invisible paused life clears it")
                }
                XCTAssertNil(rhythm.resumingCue)
                // Ambient suppression does not stop the independent Copilot reaction.
                let recheck = max(time + 3, reaction.startedAt.timeIntervalSinceReferenceDate + reaction.duration + 0.001)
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
