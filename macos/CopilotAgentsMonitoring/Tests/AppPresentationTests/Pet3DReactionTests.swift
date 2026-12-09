import AppKit
import CAMCore
import Combine
import XCTest
@testable import CopilotAgentsMonitoring

private let origin = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func moment(_ seconds: TimeInterval) -> Date { origin.addingTimeInterval(seconds) }

private func live(_ kind: PetExpressionEvent, _ token: UInt64, at seconds: TimeInterval,
                  role: PetAgentRole? = nil) -> PetLiveEvent {
    .init(kind: kind, at: moment(seconds), token: token, agentRole: role)
}

private func snapshot(
    _ seconds: TimeInterval, _ events: [PetLiveEvent] = [], sessions: [PetSessionActivityMarks] = [],
    paused: Bool = false, backfill: Bool = false
) -> PetExpressionSnapshot {
    .init(frame: .init(sessions: sessions, ingestionPaused: paused, liveEvents: events),
          generatedAt: moment(seconds), backfillInProgress: backfill)
}

private func placement(_ x: CGFloat, y: CGFloat = 0, display: CGDirectDisplayID? = 1) -> Pet3DScreenPlacement {
    .init(frame: CGRect(x: x, y: y, width: 100, height: 100), displayID: display)
}

final class Pet3DReactionTests: XCTestCase {
    func testWatcherUsesExactVerifiedLiveCategoriesAndSubagentCompletionOptIn() {
        var reducer = Pet3DWatcherReducer()
        var settings = Pet3DWatcherSettings.standard
        func cue(_ snap: PetExpressionSnapshot, now: TimeInterval? = nil) -> Pet3DCue? {
            reducer.cue(for: snap, settings: settings, now: now.map(moment) ?? snap.generatedAt)
        }

        XCTAssertNil(cue(snapshot(0, [live(.sessionOpened, 1, at: 0)])), "First snapshot is only a baseline")
        let expected: [(PetExpressionEvent, Pet3DCue)] = [
            (.sessionOpened, .greet), (.workStarted, .perk), (.workAdded, .perk), (.subagentActive, .look)
        ]
        for (i, item) in expected.enumerated() {
            let t = Double(i + 1)
            let event = live(item.0, UInt64(i + 2), at: t)
            XCTAssertEqual(cue(snapshot(t, [event, event])), item.1)
            XCTAssertNil(cue(snapshot(t + 0.5, [event])), "Exact token never replays in a later pass")
        }
        let completion = live(.subagentCompleted, 6, at: 5)
        XCTAssertFalse(settings.completionReactions)
        XCTAssertNil(cue(snapshot(5, [completion])))
        settings.completionReactions = true
        XCTAssertNil(cue(snapshot(6, [completion])), "Opting in must not backfill a suppressed completion")
        XCTAssertEqual(cue(snapshot(7, [live(.subagentCompleted, 7, at: 7)])), .nod)
        XCTAssertNil(cue(snapshot(8, sessions: [.init(rootWork: moment(7), rootTurnEnd: moment(8),
                                                     nativeLive: true, nativeObservedRoot: true)])),
                     "No inferred completion from root turn end")
        XCTAssertNil(cue(snapshot(9, sessions: [.init(rootShutdown: moment(9))])),
                     "No inferred completion from a root shutdown")
        let boundary = live(.workStarted, 8, at: 10)
        let alreadyStale = live(.subagentCompleted, 9, at: 9.999)
        let future = live(.subagentCompleted, 10, at: 40.001)
        XCTAssertEqual(cue(snapshot(40, [alreadyStale, future, boundary])), .perk)
        XCTAssertNil(cue(snapshot(41, [future])), "Future event must not resurrect")
        let delayed = live(.subagentCompleted, 11, at: 42)
        XCTAssertNil(cue(snapshot(42, [delayed]), now: 73), "Timely event in a delayed pass is not live")
        XCTAssertNil(cue(snapshot(43, [delayed])), "A delayed batch must not replay")
    }

    func testWatcherPosturesOnlyPromoteResolverVerifiedFacts() {
        let settings = Pet3DWatcherSettings(completionReactions: true, evidenceWindow: 15, pollIntervalSeconds: 5)
        func pose(_ snap: PetExpressionSnapshot?, at seconds: TimeInterval = 10) -> Pet3DPose {
            Pet3DWatcherReducer.pose(snapshot: snap, settings: settings, now: moment(seconds)).pose
        }
        let work = PetSessionActivityMarks(rootOpening: moment(1), rootWork: moment(2))
        let review = PetSessionActivityMarks(childActors: [.init(role: .review, work: moment(2))])
        let plan = PetSessionActivityMarks(childActors: [.init(role: .planTest, work: moment(5))])
        let input = PetSessionActivityMarks(inputRequested: moment(5), nativeLive: true)
        let idle = PetSessionActivityMarks(rootWork: moment(2), sessionIdle: moment(5),
                                           nativeLive: true, nativeObservedRoot: true)
        XCTAssertEqual(pose(snapshot(10, sessions: [work])), .work)
        XCTAssertEqual(pose(snapshot(10, sessions: [work, plan])), .planTest)
        XCTAssertEqual(pose(snapshot(10, sessions: [work, plan, review])), .review)
        XCTAssertEqual(pose(snapshot(10, sessions: [work, plan, review, input])), .input)
        XCTAssertEqual(pose(snapshot(10, sessions: [idle])), .idle)
        XCTAssertEqual(pose(snapshot(10, sessions: [review, plan]), at: 17), .planTest)
        XCTAssertEqual(pose(snapshot(10, sessions: [review, plan]), at: 20), .neutral)
        for snap in [
            nil, snapshot(10), snapshot(10, sessions: [.init(latestEvent: moment(9))]),
            snapshot(10, sessions: [.init(rootOpening: moment(9))]),
            snapshot(10, sessions: [.init(inputRequested: moment(9))]),
            snapshot(10, sessions: [work], paused: true), snapshot(10, sessions: [idle], backfill: true),
            snapshot(10, sessions: [.init(rootWork: moment(-601))]),
        ] {
            XCTAssertEqual(pose(snap), .neutral)
        }
        XCTAssertEqual(pose(snapshot(10, sessions: [idle]), at: 131), .neutral, "Stale native idle is not idle")
    }

    func testWatcherRanksOnlyEventsStillWithinThirtySecondsAtDelivery() {
        var reducer = Pet3DWatcherReducer()
        let settings = Pet3DWatcherSettings(completionReactions: true, evidenceWindow: 15, pollIntervalSeconds: 5)
        reducer.rebaseline(snapshot(0), settings: settings)
        let staleCompletion = live(.subagentCompleted, 1, at: 9.999)
        let atBoundary = live(.workStarted, 2, at: 10)
        XCTAssertEqual(reducer.cue(for: snapshot(25, [staleCompletion, atBoundary]), settings: settings, now: moment(40)),
                       .perk, "Only the event aged exactly 30 s is eligible; do not budget 30 s twice")
        let tooOld = live(.sessionOpened, 3, at: 11)
        XCTAssertNil(reducer.cue(for: snapshot(30, [tooOld]), settings: settings, now: moment(41.001)))
        XCTAssertNil(reducer.cue(for: snapshot(31, [tooOld]), settings: settings, now: moment(39)),
                     "Filtered token is consumed even if the delivery clock moves back")
    }

    func testArbiterExpiresWithoutQueueAndOldSerialCannotFinishReplacement() throws {
        var arbiter = Pet3DCueArbiter()
        let proximity = try XCTUnwrap(arbiter.offer(.waveBow, priority: .proximity, now: 100))
        let watcher = try XCTUnwrap(arbiter.offer(.look, priority: .watcher, now: 100.1))
        XCTAssertNil(arbiter.offer(.waveBounce, priority: .proximity, now: 100.2))
        XCTAssertFalse(arbiter.finish(serial: proximity.serial))
        XCTAssertTrue(arbiter.isBusy(atOrAbove: .keyboard, now: watcher.endsAt - 0.001))
        XCTAssertFalse(arbiter.isBusy(atOrAbove: .keyboard, now: watcher.endsAt))
        arbiter.expire(now: watcher.endsAt)
        XCTAssertNil(arbiter.playing, "Neither refused nor preempted cue resumes")
        XCTAssertNotNil(arbiter.offer(.waveBounce, priority: .proximity, now: watcher.endsAt))
    }

    func testProximityRectDistanceHysteresisDisplayAndCooldown() {
        let own = placement(0)
        var proximity = Pet3DProximityReducer()
        XCTAssertNil(proximity.sample(own: own, peer: placement(110), now: 0), "Already inside is only a baseline")
        XCTAssertNil(proximity.sample(own: own, peer: placement(148), now: 1), "48 pt is still inside")
        XCTAssertEqual(proximity.sample(own: own, peer: placement(148.01), now: 2), .separated)
        XCTAssertNil(proximity.sample(own: own, peer: placement(120, y: 120), now: 3), "Diagonal gap exceeds 24 pt")
        XCTAssertEqual(proximity.sample(own: own, peer: placement(124), now: 4), .encounter(.waveBounce))
        XCTAssertNil(proximity.sample(own: own, peer: placement(0), now: 5))
        XCTAssertEqual(proximity.sample(own: own, peer: placement(0, display: 2), now: 6), .separated)
        XCTAssertNil(proximity.sample(own: own, peer: placement(100, display: nil), now: 6.1))
        XCTAssertNil(proximity.sample(own: own, peer: placement(-149), now: 7))
        XCTAssertNil(proximity.sample(own: own, peer: placement(-124), now: 13.9), "Cooldown consumes this entry")
        XCTAssertNil(proximity.sample(own: own, peer: placement(-123), now: 14), "No delayed greeting inside")
        XCTAssertEqual(proximity.sample(own: own, peer: placement(-149), now: 14.1), .separated)
        XCTAssertEqual(proximity.sample(own: own, peer: placement(-124), now: 14.2), .encounter(.waveBow))
        XCTAssertEqual(proximity.sample(own: own, peer: nil, now: 14.3), .separated)
    }

    func testBridgeCoalescesPerChannelAndRejectsStaleAcknowledgements() throws {
        var gate = Pet3DBridgeGate()
        let start = try XCTUnwrap(gate.submit(.setPose(.work), now: 10))
        XCTAssertNil(gate.submit(.setPose(.review), now: 10.1))
        XCTAssertNil(gate.submit(.setPose(.planTest), now: 10.2))
        let cue = try XCTUnwrap(gate.submit(.playCue(.look), now: 10.25))
        let pulse = try XCTUnwrap(gate.submit(.setActivityPulse(true), now: 10.3))
        XCTAssertNil(gate.acknowledge(cue, applied: true, now: 10.31))
        XCTAssertEqual(gate.outstandingCount, 2)
        XCTAssertEqual(gate.inFlight(on: .pose), start)
        XCTAssertEqual(gate.pending(on: .pose), .setPose(.planTest))
        let arguments = try XCTUnwrap(pulse.arguments(now: 10.5, wallClock: 1_800_000_000))
        XCTAssertEqual(Set(arguments.keys), ["fn", "a", "b", "rev", "exp"])
        XCTAssertEqual(arguments["fn"] as? String, "setActivityPulse")
        XCTAssertEqual(arguments["a"] as? Bool, true)
        XCTAssertTrue((599...600).contains(try XCTUnwrap(arguments["b"] as? Int)))
        XCTAssertTrue((1_800_000_000_599...1_800_000_000_600).contains(try XCTUnwrap(arguments["exp"] as? Int)))
        XCTAssertEqual(arguments["rev"] as? Int, pulse.revision)
        XCTAssertEqual(Set(cue.command.arguments(revision: cue.revision).keys), Set(arguments.keys))
        XCTAssertEqual(cue.command.arguments(revision: cue.revision)["a"] as? String, "look")
        XCTAssertNil(gate.acknowledge(pulse, applied: true, now: 10.51))
        XCTAssertEqual(gate.nextExpiry, 12)
        XCTAssertFalse(gate.retireIfStalled(now: 11.8))
        let newest = try XCTUnwrap(gate.acknowledge(start, applied: true, now: 11.8))
        XCTAssertEqual(newest.command, .setPose(.planTest))
        XCTAssertGreaterThan(newest.revision, pulse.revision)
        XCTAssertNil(gate.submit(.setPose(.idle), now: 12.1))
        XCTAssertNil(gate.acknowledge(start, applied: true, now: 12.2))
        let idle = try XCTUnwrap(gate.acknowledge(newest, applied: true, now: 12.3))
        XCTAssertEqual(idle.command, .setPose(.idle))
        XCTAssertNil(gate.acknowledge(idle, applied: true, now: 12.4))
        XCTAssertNil(gate.submit(.setPose(.idle), now: 12.5), "Already applied state coalesces")
        gate.reset()
        let reopened = try XCTUnwrap(gate.submit(.setPose(.idle), now: 13))
        XCTAssertGreaterThan(reopened.revision, idle.revision)
        XCTAssertNil(gate.acknowledge(idle, applied: false, now: 13.1))
    }

    func testBridgeDropsExpiredPendingCueClipsFreshCueAndReleasesCancel() throws {
        var gate = Pet3DBridgeGate()
        let inFlight = try XCTUnwrap(gate.submit(.playCue(.waveBow), now: 0))
        XCTAssertNil(gate.submit(.playCue(.perk), now: 0.25))
        var beforeDeadline = gate
        let fresh = try XCTUnwrap(beforeDeadline.acknowledge(inFlight, applied: true, now: 1.3))
        XCTAssertEqual(fresh.command, .playCue(.perk))
        XCTAssertGreaterThan(fresh.revision, inFlight.revision)
        let args = try XCTUnwrap(fresh.arguments(now: 1.4, wallClock: 1_800_000_000))
        let life = try XCTUnwrap(args["b"] as? Int)
        XCTAssertTrue((49...50).contains(life))
        let deadline = try XCTUnwrap(args["exp"] as? Int)
        XCTAssertLessThanOrEqual(abs(deadline - (1_800_000_000_000 + life)), 1, "Only bridge cue lifetime crosses")
        XCTAssertNil(fresh.arguments(now: 1.45, wallClock: 1_800_000_000), "Check again at actual WebKit dispatch")
        XCTAssertNil(beforeDeadline.submit(.playCue(nil), now: 1.41))
        XCTAssertNil(beforeDeadline.acknowledge(inFlight, applied: true, now: 1.42))
        let cancel = try XCTUnwrap(beforeDeadline.acknowledge(fresh, applied: true, now: 1.43))
        XCTAssertEqual(cancel.command, .playCue(nil))
        XCTAssertGreaterThan(cancel.revision, fresh.revision)

        XCTAssertNil(gate.acknowledge(inFlight, applied: true, now: 1.45), "Deadline is exclusive")
        XCTAssertNil(gate.nextExpiry)
        XCTAssertFalse(gate.retireIfStalled(now: 2), "Acknowledgement consumes expired pending cue")
        XCTAssertNotNil(gate.submit(.playCue(.look), now: 2.1), "Lane is reusable after dropping a cue")
    }

    func testPulseKeepsItsSubmissionDeadlineThroughQueuingAndDispatch() throws {
        var gate = Pet3DBridgeGate()
        let predecessor = try XCTUnwrap(gate.submit(.setActivityPulse(true), now: 40))
        XCTAssertNil(gate.submit(.setActivityPulse(true), now: 40.25))
        var stalled = gate
        let queued = try XCTUnwrap(gate.acknowledge(predecessor, applied: true, now: 40.75))
        let expiry = try XCTUnwrap(queued.expiresAt)
        XCTAssertEqual(expiry, 41.05, accuracy: 0.000_001)
        let first = try XCTUnwrap(queued.arguments(now: 40.75, wallClock: 1_800_000_000.75))
        let later = try XCTUnwrap(queued.arguments(now: 41, wallClock: 1_800_000_001))
        XCTAssertTrue((299...300).contains(try XCTUnwrap(first["b"] as? Int)))
        XCTAssertTrue((49...50).contains(try XCTUnwrap(later["b"] as? Int)))
        XCTAssertEqual(first["exp"] as? Int, 1_800_000_001_050)
        XCTAssertEqual(later["exp"] as? Int, first["exp"] as? Int, "Delayed dispatch must not move the deadline")
        XCTAssertNil(queued.arguments(now: expiry, wallClock: 1_800_000_001.05))
        XCTAssertNil(queued.arguments(now: expiry + 0.001, wallClock: 1_800_000_001.051))
        XCTAssertNil(stalled.acknowledge(predecessor, applied: true, now: expiry), "Expired pending pulse never dispatches")
        XCTAssertEqual(stalled.outstandingCount, 0)
        XCTAssertNil(stalled.pending(on: .pulse))
    }

    func testTimedBridgeArgumentsFailClosedForMalformedOrOutOfRangeWallClock() throws {
        // Include a finite value that fits Swift Int in ms but exceeds JS's safe integer range.
        let malformedClocks: [Double] = [
            .nan, .infinity, -.infinity, 10_000_000_000_000, -.greatestFiniteMagnitude, .greatestFiniteMagnitude,
        ]
        for command in [Pet3DBridgeCommand.playCue(.look), .setActivityPulse(true)] {
            var gate = Pet3DBridgeGate()
            let sent = try XCTUnwrap(gate.submit(command, now: 1))
            for wallClock in malformedClocks {
                if let args = sent.arguments(now: 1.25, wallClock: wallClock) {
                    XCTAssertEqual(args["b"] as? Int, 0, "\(command), wall clock \(wallClock)")
                    XCTAssertEqual(args["exp"] as? Int, 0, "\(command), wall clock \(wallClock)")
                }
            }
        }
    }

    func testTimedBridgeArgumentsFailClosedForNonfiniteDispatchClock() throws {
        let malformedClocks: [Double] = [.nan, .infinity, -.infinity]
        for command in [Pet3DBridgeCommand.playCue(.look), .setActivityPulse(true)] {
            var gate = Pet3DBridgeGate()
            let sent = try XCTUnwrap(gate.submit(command, now: 1))
            for now in malformedClocks {
                if let args = sent.arguments(now: now, wallClock: 1_800_000_000) {
                    XCTAssertEqual(args["b"] as? Int, 0, "\(command), monotonic clock \(now)")
                    XCTAssertEqual(args["exp"] as? Int, 0, "\(command), monotonic clock \(now)")
                }
            }
        }
    }

    func testBridgeRetiresOnTimeoutOrLateCompletionAndNeverReleasesQueuedWork() throws {
        var gate = Pet3DBridgeGate()
        let predecessor = try XCTUnwrap(gate.submit(.playCue(.waveBow), now: 10))
        XCTAssertNil(gate.submit(.playCue(.perk), now: 10.1))
        XCTAssertNil(gate.submit(.playCue(.look), now: 11.5))
        let unrelated = try XCTUnwrap(gate.submit(.setPose(.work), now: 11.6))
        XCTAssertEqual(gate.outstandingCount, 2)
        XCTAssertEqual(gate.inFlight(on: .cue), predecessor)
        XCTAssertEqual(gate.pending(on: .cue), .playCue(.look))
        XCTAssertFalse(gate.retireIfStalled(now: 11.999))
        var lateAcknowledgement = gate
        var lateSubmit = gate
        XCTAssertTrue(gate.retireIfStalled(now: 12))
        XCTAssertTrue(gate.isRetired)
        XCTAssertNil(gate.nextExpiry)
        XCTAssertEqual(gate.outstandingCount, 0)
        XCTAssertNil(gate.pending(on: .cue))
        XCTAssertNil(gate.acknowledge(predecessor, applied: true, now: 12.01))
        XCTAssertNil(gate.acknowledge(unrelated, applied: true, now: 12.02))
        for command in [Pet3DBridgeCommand.setPose(.idle), .playCue(nil), .setActivityPulse(true)] {
            XCTAssertNil(gate.submit(command, now: 12.3))
        }
        gate.reset()
        XCTAssertTrue(gate.isRetired, "Closing a retired gate cannot reopen it")
        XCTAssertNil(gate.submit(.setPose(.idle), now: 20))
        XCTAssertNil(lateAcknowledgement.acknowledge(predecessor, applied: true, now: 12))
        XCTAssertTrue(lateAcknowledgement.isRetired)
        XCTAssertNil(lateSubmit.submit(.playCue(.nod), now: 12))
        XCTAssertTrue(lateSubmit.isRetired)
    }

    @MainActor
    func testDirectorBatchPriorityManualPreemptionAndPoseExpiry() throws {
        let h = ReactionHarness()
        let director = Pet3DReactionDirector(inputs: h.inputs, host: h)
        defer { director.shutdown() }
        h.snapshots.send(snapshot(0, [live(.workStarted, 1, at: 0)]))
        XCTAssertTrue(h.commands.isEmpty, "Hidden 3D remains silent")
        XCTAssertTrue(h.timers.isEmpty)
        director.activityChanged(active: true, generation: 1, reducedMotion: false)
        XCTAssertTrue(h.played.isEmpty, "No replay of the current snapshot")
        h.publish(snapshot(1, [live(.workStarted, 1, at: 0)]), at: 1)
        XCTAssertTrue(h.played.isEmpty)
        let review = live(.subagentActive, 4, at: 2, role: .review)
        h.publish(snapshot(2, [review, live(.workStarted, 3, at: 2), live(.sessionOpened, 2, at: 2), review],
                           sessions: [.init(rootWork: moment(2))]), at: 2)
        XCTAssertEqual(h.played, [.look], "Highest actual detector rank once, not one cue per event")
        XCTAssertEqual(director.sentPose, .work)
        let cueTimer = try h.timer(after: 1.4)
        director.manualInput(began: true, generation: 1)
        XCTAssertNil(director.arbiter.playing)
        XCTAssertEqual(h.commands.last, .playCue(nil), "Press cancels without waiting for WebKit")
        XCTAssertTrue(cueTimer.cancelled)
        h.publish(snapshot(3, [live(.workStarted, 5, at: 3)], sessions: [.init(rootWork: moment(2))]), at: 3)
        director.manualInput(began: false, generation: 1)
        h.publish(snapshot(4, [live(.workStarted, 5, at: 3)], sessions: [.init(rootWork: moment(2))]), at: 4)
        cueTimer.fire()
        XCTAssertEqual(h.played, [.look], "Neither preempted nor held-back cues resurrect")
        let poseTimer = try h.timer(after: 13)
        h.time = 17
        poseTimer.fire()
        XCTAssertEqual(h.commands.last, .setPose(.neutral), "Evidence expires with no new watcher pass")
        let paused = live(.subagentActive, 6, at: 18)
        h.publish(snapshot(18, [paused], paused: true), at: 18)
        h.publish(snapshot(19, [paused]), at: 19)
        let backfill = live(.subagentActive, 7, at: 20)
        h.publish(snapshot(20, [backfill], backfill: true), at: 20)
        h.publish(snapshot(21, [backfill]), at: 21)
        XCTAssertEqual(h.played, [.look], "Paused/backfill events cannot play or later replay")
    }

    @MainActor
    func testProximityAndWatcherBothProgressWithStalled3DSurfaceAndPeerReadOnly() async throws {
        let h = ReactionHarness()
        let coordinator = h.makeCoordinator()
        defer { coordinator.shutdown() }
        h.peer = placement(150)
        let surface = try await h.open(coordinator)
        let director = try XCTUnwrap(coordinator.reactions)
        h.publish(snapshot(0), at: 0)
        let firstTimer = try h.timer(after: 0.25)
        h.peer = placement(124)
        let peerAtEntry = h.peer
        h.time = 0.25
        firstTimer.fire()
        XCTAssertEqual(surface.played, [.waveBounce])
        XCTAssertEqual(h.peer, peerAtEntry)
        XCTAssertEqual(director.arbiter.playing?.priority, .proximity)
        let supersededCueTimer = try h.timer(after: 1.8)
        // The recording surface never acknowledges a send. Read-side peer
        // and watcher input still run, and only the 3D surface gets commands.
        h.publish(snapshot(1, [live(.workStarted, 1, at: 1)]), at: 1)
        XCTAssertEqual(surface.played, [.waveBounce, .perk])
        XCTAssertTrue(supersededCueTimer.cancelled)
        supersededCueTimer.fire()
        XCTAssertEqual(director.arbiter.playing?.cue, .perk)
        h.peer = nil
        h.peerChanges.send(())
        XCTAssertFalse(director.isTimerArmed(.proximity))
        XCTAssertEqual(director.arbiter.playing?.cue, .perk, "Removing peer must not cancel a watcher cue")
        let watcherExpiry = try h.timer(after: 1.2)
        h.time = 2.2
        watcherExpiry.fire()
        XCTAssertNil(director.arbiter.playing)
        XCTAssertEqual(surface.played, [.waveBounce, .perk], "Preempted proximity does not resume")
    }

    @MainActor
    func testExpiredCueCannotStartWhenStalledBridgeUnblocks() throws {
        let h = ReactionHarness()
        h.stallBridge = true
        let director = Pet3DReactionDirector(inputs: h.inputs, host: h)
        defer { director.shutdown() }
        director.activityChanged(active: true, generation: 1, reducedMotion: false)
        h.publish(snapshot(0), at: 0)
        h.acknowledgeActivation()
        let outstanding = try XCTUnwrap(h.bridge.submit(.playCue(.waveBow), now: 0))
        h.publish(snapshot(0.25, [live(.workStarted, 1, at: 0.25)]), at: 0.25)
        XCTAssertEqual(director.arbiter.playing?.cue, .perk)
        XCTAssertEqual(h.bridge.pending(on: .cue), .playCue(.perk), "The reaction is only pending")
        h.time = 1.45
        try h.timer(after: 1.2).fire()
        XCTAssertNil(director.arbiter.playing)
        XCTAssertEqual(h.commands.last, .playCue(nil), "Director must clear the expired cue on the page")
        XCTAssertEqual(h.bridge.pending(on: .cue), .playCue(nil))
        h.time = 2
        XCTAssertTrue(h.bridge.retireIfStalled(now: h.time))
        XCTAssertNil(h.bridge.acknowledge(outstanding, applied: true, now: h.time + 0.01))
        XCTAssertNil(h.bridge.pending(on: .cue))
        XCTAssertTrue(h.dispatched.map(\.command).compactMap(playedCue).isEmpty, "Retirement releases no cue")
    }

    @MainActor
    func testPriorityCueAndDisableReplacePendingPulseBeforeAcknowledgement() throws {
        for preemptWithCue in [true, false] {
            let h = ReactionHarness()
            h.stallBridge = true
            let director = Pet3DReactionDirector(inputs: h.inputs, host: h)
            defer { director.shutdown() }
            director.activityChanged(active: true, generation: 1, reducedMotion: false)
            h.publish(snapshot(0), at: 0)
            h.acknowledgeActivation()
            director.setKeyboardEnabled(true)
            let predecessor = try XCTUnwrap(h.bridge.submit(.setActivityPulse(true), now: 0.5))
            h.time = 1
            h.elapsed = 0.137
            try h.timer(after: 1).fire()
            XCTAssertEqual(h.bridge.pending(on: .pulse), .setActivityPulse(true))
            XCTAssertEqual(h.bridge.inFlight(on: .pulse), predecessor)
            if preemptWithCue {
                h.publish(snapshot(1.1, [live(.workStarted, 1, at: 1.1)]), at: 1.1)
                XCTAssertEqual(h.played, [.perk])
            } else {
                h.time = 1.1
                director.setKeyboardEnabled(false)
                XCTAssertFalse(director.isTimerArmed(.keyboard))
            }
            XCTAssertEqual(h.bridge.pending(on: .pulse), .setActivityPulse(false),
                           "The pending boolean must be overwritten before WebKit can release it")
            let clear = try XCTUnwrap(h.bridge.acknowledge(predecessor, applied: true, now: 1.2))
            XCTAssertEqual(clear.command, .setActivityPulse(false))
            let pulseArgs = try XCTUnwrap(predecessor.arguments(now: 1.2, wallClock: 1_800_000_000))
            XCTAssertEqual(pulseArgs["a"] as? Bool, true)
            XCTAssertTrue((99...100).contains(try XCTUnwrap(pulseArgs["b"] as? Int)))
            XCTAssertEqual(pulseArgs["exp"] as? Int, 1_800_000_000_100)
            let clearArgs = try XCTUnwrap(clear.arguments(now: 1.2, wallClock: 1_800_000_000))
            XCTAssertEqual(Set(clearArgs.keys), ["fn", "a", "b", "rev", "exp"])
            XCTAssertEqual(clearArgs["a"] as? Bool, false)
            XCTAssertEqual(clearArgs["b"] as? Int, 0)
            XCTAssertEqual(clearArgs["exp"] as? Int, 0)
        }
    }

    @MainActor
    func testInFlightOptOutClearFollowsAppliedPulseBeforeAndAfterItsDeadline() throws {
        let cases: [(optOut: TimeInterval, ack: TimeInterval, applied: Bool, needsClear: Bool)] = [
            (1.125, 1.25, true, true),
            (1.125, 1.8, true, true),
            (1.125, 1.9, true, true),
            (1.875, 1.9, true, true),
            (1.125, 1.9, false, false),
        ]
        for scenario in cases {
            let h = ReactionHarness()
            h.stallBridge = true
            let director = Pet3DReactionDirector(inputs: h.inputs, host: h)
            defer { director.shutdown() }
            director.activityChanged(active: true, generation: 1, reducedMotion: false)
            h.acknowledgeActivation()
            director.setKeyboardEnabled(true)
            h.time = 1
            h.elapsed = 0.137
            try h.timer(after: 1).fire()
            let inFlight = try XCTUnwrap(h.bridge.inFlight(on: .pulse))
            XCTAssertEqual(inFlight.command, .setActivityPulse(true))
            let expiry = try XCTUnwrap(inFlight.expiresAt)
            XCTAssertEqual(expiry, 1.8, "An in-flight pulse gets at most 0.8 s from submission")

            let nextPoll = try h.timer(after: 1)
            h.time = scenario.optOut
            director.setKeyboardEnabled(false)
            XCTAssertEqual(director.keyboardStatus, .off)
            XCTAssertTrue(nextPoll.cancelled)
            XCTAssertEqual(h.bridge.inFlight(on: .pulse), inFlight)
            XCTAssertEqual(h.bridge.pending(on: .pulse), .setActivityPulse(false))
            XCTAssertNil(inFlight.arguments(now: expiry, wallClock: 1_800_000_001.8))

            h.time = scenario.ack
            let released = h.bridge.acknowledge(inFlight, applied: scenario.applied, now: h.time)
            if scenario.needsClear {
                let clear = try XCTUnwrap(released)
                XCTAssertEqual(clear.command, .setActivityPulse(false))
                XCTAssertGreaterThan(clear.revision, inFlight.revision)
                XCTAssertNil(clear.expiresAt)
                XCTAssertNil(h.bridge.acknowledge(inFlight, applied: true, now: h.time))
                XCTAssertEqual(h.bridge.inFlight(on: .pulse), clear, "A stale ack cannot settle the clear")
                XCTAssertNil(h.bridge.acknowledge(clear, applied: true, now: h.time))
            } else {
                XCTAssertNil(released, "An expired pulse reported never applied needs no clear")
            }
            nextPoll.fire()
            XCTAssertEqual(h.polls, [0, 1])
            XCTAssertEqual(h.pulseTimes, [1], "Opt-out and late callbacks cannot resurrect the pulse")
            XCTAssertEqual(h.bridge.outstandingCount, 0)
            XCTAssertNil(h.bridge.pending(on: .pulse))
        }
    }

    @MainActor
    func testPulseWireTimingDoesNotDependOnTheKeyDownSample() throws {
        // Identical bridge clocks with different inferred key-down instants.
        for elapsed in [0.137, 0.683] {
            let h = ReactionHarness()
            h.stallBridge = true
            let director = Pet3DReactionDirector(inputs: h.inputs, host: h)
            defer { director.shutdown() }
            director.activityChanged(active: true, generation: 1, reducedMotion: false)
            h.acknowledgeActivation()
            director.setKeyboardEnabled(true)
            h.time = 1
            h.elapsed = elapsed
            try h.timer(after: 1).fire()
            let sent = try XCTUnwrap(h.bridge.inFlight(on: .pulse))
            let args = try XCTUnwrap(sent.arguments(now: 1.25, wallClock: 1_800_000_001.25))
            XCTAssertEqual(Set(args.keys), ["fn", "a", "b", "rev", "exp"])
            XCTAssertEqual(args["fn"] as? String, "setActivityPulse")
            XCTAssertEqual(args["a"] as? Bool, true)
            XCTAssertEqual(args["rev"] as? Int, sent.revision)
            XCTAssertEqual(args["b"] as? Int, 550)
            XCTAssertEqual(args["exp"] as? Int, 1_800_000_001_800, "Only submission-based expiry crosses")
        }
    }

    @MainActor
    func testQueuedSnapshotFromOldEpochUpdatesPoseAndBaselineWithoutCue() async throws {
        let h = ReactionHarness()
        h.deferSnapshots = true
        let coordinator = h.makeCoordinator()
        defer { coordinator.shutdown() }
        _ = try await h.open(coordinator)
        h.publish(snapshot(0), at: 0)
        try h.deliverNext()
        let event = live(.workStarted, 1, at: 1)
        h.publish(snapshot(1, [event], sessions: [.init(rootWork: moment(1))]), at: 1)
        coordinator.hide()
        let reopened = try await h.open(coordinator)
        XCTAssertEqual(reopened.commands.last, .setPose(.neutral))
        h.time = 2
        try h.deliverNext()
        XCTAssertEqual(reopened.commands.last, .setPose(.work), "Old epoch still contributes latest factual state")
        XCTAssertTrue(reopened.played.isEmpty, "Do not cue a snapshot emitted before hide")
        h.publish(snapshot(3, [event], sessions: [.init(rootWork: moment(1))]), at: 3)
        try h.deliverNext()
        XCTAssertTrue(reopened.played.isEmpty, "Old-epoch token remains absorbed across future snapshots")
        h.publish(snapshot(4, [live(.subagentActive, 2, at: 4)]), at: 4)
        try h.deliverNext()
        XCTAssertEqual(reopened.played, [.look], "A fresh token in the current epoch still cues")
    }

    @MainActor
    func testCoordinatorClosesFailedSurfaceAndRetryCreatesFreshBridge() async throws {
        let h = ReactionHarness()
        let coordinator = h.makeCoordinator()
        defer { coordinator.shutdown() }
        let first = try await h.open(coordinator)
        let stalled = try XCTUnwrap(first.bridge.submit(.setPose(.neutral), now: 0))
        XCTAssertTrue(first.bridge.retireIfStalled(now: 2))
        coordinator.surfaceDidFail(generation: first.generation, failure: .pageError)
        XCTAssertEqual(first.closes, 1)
        XCTAssertEqual(coordinator.state, .failed(.pageError))
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(h.surfaces.count, 1, "Timeout waits for explicit retry")
        coordinator.retry()
        let second = try await h.open(coordinator)
        XCTAssertNotEqual(first.generation, second.generation)
        XCTAssertEqual(coordinator.state, .shown)
        XCTAssertFalse(second.bridge.isRetired)
        XCTAssertNotNil(second.bridge.submit(.setPose(.work), now: 2.1))
        XCTAssertNil(first.bridge.acknowledge(stalled, applied: true, now: 2.2))
        coordinator.surfaceDidFail(generation: first.generation, failure: .pageError)
        XCTAssertEqual(coordinator.state, .shown, "Old callbacks cannot close the retried surface")
    }

    @MainActor
    func testKeyboardOptInIsGatedBy3DSurfaceAndEpochsRejectCancelledCallbacks() async throws {
        let h = ReactionHarness()
        let coordinator = h.makeCoordinator()
        defer { coordinator.shutdown() }
        let director = try XCTUnwrap(coordinator.reactions)
        XCTAssertFalse(director.keyboardEnabled)
        XCTAssertEqual(director.keyboardStatus, .off)
        XCTAssertTrue(h.polls.isEmpty)
        let first = try await h.open(coordinator)
        XCTAssertFalse(director.isTimerArmed(.keyboard))
        XCTAssertTrue(h.polls.isEmpty, "Even active 3D cannot sample until explicit opt-in")
        h.elapsed = 0.5
        director.setKeyboardEnabled(true)
        XCTAssertEqual(h.polls, [0])
        XCTAssertFalse(first.commands.contains(.setActivityPulse(true)), "First sample is baseline")
        h.time = 1
        h.elapsed = 0.2
        try h.timer(after: 1).fire()
        XCTAssertEqual(first.commands.filter { $0 == .setActivityPulse(true) }.count, 1)

        func pauseAndResume(_ pause: () -> Void, _ resume: () -> Void) throws {
            let timer = try h.timer(after: 1)
            let epoch = director.epoch
            let count = h.polls.count
            pause()
            XCTAssertFalse(director.isActive)
            XCTAssertGreaterThan(director.epoch, epoch)
            XCTAssertEqual(director.keyboardStatus, .paused)
            XCTAssertTrue(timer.cancelled)
            XCTAssertTrue(Pet3DReactionDirector.TimerKind.allCases.allSatisfy { !director.isTimerArmed($0) })
            timer.fire()
            XCTAssertEqual(h.polls.count, count)
            h.time += 10
            let pulses = first.commands.filter { $0 == .setActivityPulse(true) }.count
            resume()
            XCTAssertTrue(director.isActive)
            XCTAssertEqual(director.keyboardStatus, .listening)
            XCTAssertEqual(h.polls.count, count + 1)
            XCTAssertEqual(first.commands.filter { $0 == .setActivityPulse(true) }.count, pulses)
            timer.fire()
            XCTAssertEqual(h.polls.count, count + 1, "Old timer cannot sample in a new epoch")
        }
        try pauseAndResume({
            coordinator.surfaceVisibilityChanged(generation: first.generation, visible: false)
        }, {
            coordinator.surfaceVisibilityChanged(generation: first.generation, visible: true)
        })
        for (stop, start) in [
            (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
        ] {
            try pauseAndResume({ h.workspace.post(name: stop, object: nil) },
                               { h.workspace.post(name: start, object: nil) })
        }

        let stale = try h.timer(after: 1)
        let count = h.polls.count
        coordinator.hide()
        XCTAssertEqual(coordinator.state, .hidden)
        XCTAssertEqual(director.keyboardStatus, .paused)
        stale.fire()
        XCTAssertEqual(h.polls.count, count)
        h.publish(snapshot(50, [live(.sessionOpened, 1, at: 50)]), at: 50)
        let reopened = try await h.open(coordinator)
        XCTAssertNotEqual(reopened.generation, first.generation)
        stale.fire()
        XCTAssertEqual(h.polls.count, count + 1)
        h.publish(snapshot(51, [live(.sessionOpened, 1, at: 50)]), at: 51)
        XCTAssertTrue(reopened.played.isEmpty, "Hidden events stay baselined after reopening")
        XCTAssertFalse(reopened.commands.contains(.setActivityPulse(true)))
        let disabled = try h.timer(after: 1)
        director.setKeyboardEnabled(false)
        disabled.fire()
        XCTAssertEqual(h.polls.count, count + 1)
        XCTAssertEqual(director.keyboardStatus, .off)
    }

    @MainActor
    func testKeyboardSampleAndPulseRatesAndLateBaseline() throws {
        let h = ReactionHarness()
        let director = Pet3DReactionDirector(inputs: h.inputs, host: h)
        defer { director.shutdown() }
        director.activityChanged(active: true, generation: 1, reducedMotion: false)
        h.elapsed = 8
        director.setKeyboardEnabled(true)
        for (time, elapsed) in [(1.0, 0.1), (2, 1.1), (3, 2.1), (4, 3.1), (5, 0.1), (6, 0.01), (20, 0.0)] {
            let timer = try h.timer(after: 1)
            h.time = time
            h.elapsed = elapsed
            timer.fire()
        }
        XCTAssertEqual(h.polls, [0, 1, 2, 3, 4, 5, 6, 20], "One poll per tick; no catch-up")
        XCTAssertEqual(h.pulseTimes, [1, 6], "One coarse output per five seconds; no late-sample catch-up")
        let timer = try h.timer(after: 1)
        director.reduceMotionChanged(true)
        XCTAssertEqual(director.keyboardStatus, .paused)
        XCTAssertTrue(timer.cancelled)
        timer.fire()
        XCTAssertEqual(h.polls.last, 20)
        XCTAssertEqual(h.commands.last, .setActivityPulse(false))
        h.time = 30
        director.reduceMotionChanged(false)
        XCTAssertEqual(h.polls.last, 30)
        XCTAssertEqual(h.pulseTimes, [1, 6], "Reduce Motion restart does not pulse from baseline")
    }

    @MainActor
    func testKeyboardInvalidSampleStopsPollingAndResetsOptIn() throws {
        let badSamples: [Double?] = [nil, -0.01, .nan, .infinity]
        for invalid in badSamples {
            let h = ReactionHarness()
            let director = Pet3DReactionDirector(inputs: h.inputs, host: h)
            defer { director.shutdown() }
            director.activityChanged(active: true, generation: 1, reducedMotion: false)
            director.setKeyboardEnabled(true)
            let timer = try h.timer(after: 1)
            h.time = 1
            h.elapsed = invalid
            timer.fire()
            XCTAssertEqual(director.keyboardStatus, .unavailable)
            XCTAssertFalse(director.keyboardEnabled, "Failed source \(String(describing: invalid)) must reset opt-in")
            XCTAssertFalse(director.isTimerArmed(.keyboard))
            h.elapsed = 0
            director.activityChanged(active: false, generation: 1, reducedMotion: false)
            director.activityChanged(active: true, generation: 2, reducedMotion: false)
            timer.fire()
            XCTAssertEqual(h.polls, [0, 1], "Lifecycle changes do not retry a failed source")
            XCTAssertTrue(h.pulseTimes.isEmpty)
            XCTAssertEqual(director.keyboardStatus, .unavailable)
            XCTAssertFalse(director.keyboardEnabled)
            XCTAssertFalse(director.isTimerArmed(.keyboard))

            h.time = 2
            h.elapsed = 0.35
            director.setKeyboardEnabled(true)
            XCTAssertTrue(director.keyboardEnabled)
            XCTAssertEqual(director.keyboardStatus, .listening)
            XCTAssertEqual(h.polls, [0, 1, 2], "Only explicit opt-in samples again")
            XCTAssertTrue(h.pulseTimes.isEmpty, "Invalid input discarded the old baseline")
            h.time = 3
            h.elapsed = 0.123
            try h.timer(after: 1).fire()
            XCTAssertEqual(h.pulseTimes, [3], "Fresh decrease may pulse after explicit re-opt-in")
        }
    }

    func testKeyboardNondecreasingNoisyOrFrozenElapsedIsNotActivity() {
        var pulse = Pet3DKeyboardPulseReducer()
        for (i, seconds) in [0.0, 0.0, 0.01, 0.01, 0.025, 0.1, 0.2].enumerated() {
            XCTAssertEqual(pulse.observe(secondsSinceLastKeyDown: seconds, at: Double(i)), .quiet,
                           "Nondecreasing elapsed sample \(i) (\(seconds)) cannot show a key press")
        }
    }

    func testKeyboardClockJitterAndSmallDecreaseDoNotPulseButNewEventCan() {
        var pulse = Pet3DKeyboardPulseReducer()
        func sample(_ now: Double, _ elapsed: Double) -> Pet3DKeyboardPulseReducer.Outcome {
            pulse.observe(secondsSinceLastKeyDown: elapsed, at: now)
        }
        XCTAssertEqual(sample(100, 0.4), .quiet)
        XCTAssertEqual(sample(101.1, 0.361), .quiet, "39 ms decrease is noise even when elapsed is below sample delta")
        XCTAssertEqual(sample(102.2, 1.47), .quiet, "Jitter around predicted increasing elapsed is not a key")
        XCTAssertEqual(sample(103.21, 2.65), .quiet, "Increase faster than the poll clock cannot pulse")
        XCTAssertEqual(sample(103.21, 0.9), .quiet, "Same clock reading cannot report an event")
        XCTAssertEqual(sample(103.20, 3.5), .quiet, "Reversed clock sample cannot report an event")
        XCTAssertEqual(sample(104.25, 1.20), .quiet, "Elapsed longer than delta predates previous sample")
        XCTAssertEqual(sample(105.4, 0.217), .pulse, "An unambiguous new key-down inside a jittered interval can pulse")
        XCTAssertEqual(sample(106.4, 1.217), .quiet)
        XCTAssertEqual(sample(107.4, 0.111), .quiet, "New event inside five-second cooldown is dropped")
        XCTAssertEqual(sample(110.4, 0.0), .quiet, "Gaps over 2.5 seconds only rebaseline, even once cooldown ends")
        XCTAssertEqual(sample(111.4, 1.0), .quiet)
        XCTAssertEqual(sample(112.4, 0.123), .pulse, "Normal samples recover after the gap")
    }
}

@MainActor
private final class ReactionHarness: Pet3DReactionHost {
    let snapshots = PassthroughSubject<PetExpressionSnapshot, Never>()
    let peerChanges = PassthroughSubject<Void, Never>()
    let settingsChanges = PassthroughSubject<Void, Never>()
    let workspace = NotificationCenter()
    var peer: Pet3DScreenPlacement?
    var time: TimeInterval = 0
    var elapsed: Double? = 20
    private(set) var polls: [TimeInterval] = []
    private(set) var timers: [(delay: TimeInterval, timer: Pet3DManualTimeout)] = []
    private(set) var surfaces: [ReactionSurface] = []
    private(set) var commands: [Pet3DBridgeCommand] = []
    private(set) var pulseTimes: [TimeInterval] = []
    var stallBridge = false
    var bridge = Pet3DBridgeGate()
    var deferSnapshots = false
    private var queuedSnapshots: [@MainActor () -> Void] = []
    private(set) var dispatched: [Pet3DBridgeGate.Dispatch] = []
    var played: [Pet3DCue] { commands.compactMap(playedCue) }

    var inputs: Pet3DReactionInputs {
        .init(snapshots: snapshots.eraseToAnyPublisher(), settings: {
            .init(completionReactions: false, evidenceWindow: 15, pollIntervalSeconds: 5)
        }, settingsChanges: settingsChanges.eraseToAnyPublisher(), peer: { [unowned self] in peer },
        peerChanges: peerChanges.eraseToAnyPublisher(), keyboardSource: { [unowned self] in
            polls.append(time)
            return elapsed
        }, now: { [unowned self] in moment(time) }, uptime: { [unowned self] in time },
        schedule: { [unowned self] delay, action in
            let timer = Pet3DManualTimeout(action)
            timers.append((delay, timer))
            return timer
        }, deliverSnapshot: { [unowned self] delivery in
            if deferSnapshots { queuedSnapshots.append(delivery) } else { delivery() }
        })
    }

    func reactionSend(_ command: Pet3DBridgeCommand, generation: Int) {
        commands.append(command)
        if command == .setActivityPulse(true) { pulseTimes.append(time) }
        if stallBridge, let sent = bridge.submit(command, now: time) { dispatched.append(sent) }
    }

    func reactionPlacement(generation: Int) -> Pet3DScreenPlacement? { placement(0) }

    // A healthy page applies activation clears and the neutral posture before
    // the test simulates one later stalled call on a specific lane.
    func acknowledgeActivation() {
        for sent in dispatched {
            XCTAssertNil(bridge.acknowledge(sent, applied: true, now: time))
        }
        XCTAssertEqual(bridge.outstandingCount, 0)
    }

    func publish(_ snapshot: PetExpressionSnapshot, at time: TimeInterval) {
        self.time = time
        snapshots.send(snapshot)
    }

    func deliverNext() throws {
        let next = try XCTUnwrap(queuedSnapshots.first, "Expected one deferred delivery")
        queuedSnapshots.removeFirst()
        next()
    }

    func timer(after delay: TimeInterval, file: StaticString = #filePath, line: UInt = #line) throws -> Pet3DManualTimeout {
        try XCTUnwrap(timers.last { abs($0.delay - delay) < 0.0001 && !$0.timer.cancelled }?.timer,
                      "No uncancelled \(delay)s timer", file: file, line: line)
    }

    func makeCoordinator() -> Pet3DCoordinator {
        let coordinator = Pet3DCoordinator(environment: .init(
            loadResources: { .success(.init(files: [:])) },
            makeSurface: { [unowned self] request, _ in
                let surface = ReactionSurface(generation: request.generation)
                surfaces.append(surface)
                return .success(surface)
            },
            reduceMotion: { false }, workspaceCenter: workspace,
            schedule: { _, action in Pet3DManualTimeout(action) }
        ))
        coordinator.attachReactions(inputs)
        return coordinator
    }

    func open(_ coordinator: Pet3DCoordinator) async throws -> ReactionSurface {
        coordinator.show()
        let generation = coordinator.generation
        for _ in 0..<200 {
            if let surface = surfaces.last, surface.generation == generation {
                coordinator.surfaceDidBecomeReady(generation: generation)
                return surface
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        return try XCTUnwrap(nil as ReactionSurface?, "Headless 3D surface did not open")
    }
}

@MainActor
private final class ReactionSurface: Pet3DSurface {
    let generation: Int
    let isVisibleOnScreen = true
    let currentOrigin: CGPoint? = nil
    var screenPlacement: Pet3DScreenPlacement? { placement(0) }
    var bridge = Pet3DBridgeGate()
    private(set) var closes = 0
    private(set) var commands: [Pet3DBridgeCommand] = []
    var played: [Pet3DCue] { commands.compactMap(playedCue) }

    init(generation: Int) { self.generation = generation }
    func start() {}
    func close() { closes += 1; bridge.reset() }
    func setActive(_ active: Bool) {}
    func setReducedMotion(_ reduced: Bool) {}
    func send(_ command: Pet3DBridgeCommand, generation: Int) {
        XCTAssertEqual(generation, self.generation)
        commands.append(command)
    }
}

private func playedCue(_ command: Pet3DBridgeCommand) -> Pet3DCue? {
    guard case .playCue(let cue) = command else { return nil }
    return cue
}
