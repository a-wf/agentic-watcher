import Foundation
import XCTest
@testable import CAMCore

final class PetContinuityC1Tests: XCTestCase {
    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 700_000_000 + seconds) }

    func testNativeForegroundIdleAndActorCompletionAreScopedAndSessionIdleDoesNotEndOtherSession() {
        var a = PetSessionActivityMarks(rootWork: date(0), childActors: [
            .init(role: .review, work: date(1)), .init(role: .planTest, work: date(2)),
        ])
        let b = PetSessionActivityMarks(rootWork: date(1))
        func summary(_ time: TimeInterval) -> PetActivitySummary {
            PetActivityFrame(sessions: [a, b], ingestionPaused: false).summary(now: date(time))
        }
        XCTAssertEqual(summary(3).leadingPose, .review)
        var completed = PetNativeSessionMarks()
        completed.children["0"] = .init(role: .review, end: date(3))
        completed.apply(to: &a)
        XCTAssertEqual(summary(3).poses, [.work: 2, .planTest: 1])
        let plan = PetActivityResolver.resolve(frame: .init(sessions: [a, b], ingestionPaused: false),
                                               generatedAt: date(3), pollIntervalSeconds: 5, now: date(3))
        XCTAssertEqual(plan.headline, "Planning or testing")
        XCTAssertTrue(plan.isActivity)
        XCTAssertFalse(plan.isHealth)
        XCTAssertEqual(summary(3).count(.inputRequested), 0)
        PetNativeSessionMarks(rootIdle: date(4), idleAborted: true).apply(to: &a)
        XCTAssertEqual(summary(4).poses, [.work: 1, .planTest: 1])
        XCTAssertEqual(summary(4).count(.idle), 0, "root quiet is not whole-session quiet while a child works")
        PetNativeSessionMarks(sessionIdle: date(5)).apply(to: &a)
        XCTAssertEqual(summary(5).count(.idle), 1)
        XCTAssertEqual(summary(5).poses, [.work: 1], "the other session continues working")
        XCTAssertEqual(summary(5).count(.working), 1)
    }

    func testHeartbeatExtendsOnlyObservedWorkAndLogExpiryDoesNotInventIdleOrCompletion() {
        var observed = PetSessionActivityMarks(rootWork: date(0))
        PetNativeSessionMarks(rootWork: date(0)).apply(to: &observed)
        var lateJoin = PetSessionActivityMarks(rootWork: date(0))
        PetNativeSessionMarks().apply(to: &lateJoin)
        let logOnly = PetSessionActivityMarks(rootWork: date(0))
        XCTAssertEqual(observed.state(now: date(1200)), .working)
        XCTAssertEqual(lateJoin.state(now: date(601)), .expired)
        XCTAssertEqual(logOnly.state(now: date(600)), .expired)
        let status = PetActivityResolver.resolve(
            frame: .init(sessions: [lateJoin, logOnly], ingestionPaused: false),
            generatedAt: date(601), pollIntervalSeconds: 5, now: date(601), acknowledgesCompletions: true
        )
        XCTAssertEqual(status.headline, "No recent activity")
        XCTAssertNotEqual(status.state, .jumping)
    }

    func testFreshButUnobservingFeedCannotLabelLogActivityAsLive() {
        var log = PetSessionActivityMarks(rootWork: date(0))
        PetNativeSessionMarks().apply(to: &log)
        let frame = PetActivityFrame(sessions: [log], ingestionPaused: false)
        let status = PetActivityResolver.resolve(
            frame: frame, generatedAt: date(1), pollIntervalSeconds: 5, now: date(1)
        )
        XCTAssertEqual(status.state, .running)
        XCTAssertEqual(status.source, .sessionLog, "a fresh transport is not live evidence for a log-only actor")
    }

    private func offer(
        _ rhythm: inout PetVisualRhythm, at time: TimeInterval, tokens: [UInt64] = [],
        enabled: Bool = true, held: Bool = false, minimum: TimeInterval = 5
    ) {
        let now = date(time)
        let events = tokens.map { PetLiveEvent(kind: .subagentCompleted, at: now, token: $0) }
        let snapshot = PetExpressionSnapshot(
            frame: .init(sessions: [], ingestionPaused: false, liveEvents: events),
            generatedAt: now, backfillInProgress: false
        )
        rhythm.observe(snapshot, factualState: .running, statusIsHealth: false, completionReactions: enabled,
                       canAnimate: !held, holdsReactions: held, now: now, minimumReactionDuration: minimum)
    }

    func testOneBatchRetainsOneActivePlusFiftyPendingAndRejectsOnlyOverflow() throws {
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        offer(&rhythm, at: 0, tokens: [1])
        let fresh = Array(UInt64(2)...53)
        offer(&rhythm, at: 1, tokens: Array(fresh.reversed()))
        let cue = try XCTUnwrap(rhythm.activeCue(at: date(1)))
        XCTAssertEqual(cue.row, .jumping)
        XCTAssertEqual(cue.duration, 5.04, accuracy: 0.000001)
        XCTAssertEqual(rhythm.queue.flatMap(\.liveTokens), Array(3...52).map(UInt64.init),
                       "the active cue is not one of the 50 pending slots")
        let reports = rhythm.takeReports()
        XCTAssertEqual(reports.filter { $0.event == .reactionSkipped(.queueFull) }.flatMap(\.liveTokens), [53])
        XCTAssertEqual(reports.filter { if case .reactionStarted = $0.event { true } else { false } }
            .flatMap(\.liveTokens), [2], "first-read token is not replayed")
        offer(&rhythm, at: 2, tokens: fresh)
        XCTAssertEqual(rhythm.activeCue(at: date(2)), cue)
        XCTAssertTrue(rhythm.takeReports().isEmpty, "no repeat when resurfacing the same snapshot tokens")
        offer(&rhythm, at: 6.041)
        XCTAssertEqual(rhythm.activeCue(at: date(6.041))?.row, .jumping)
        XCTAssertEqual(rhythm.takeReports().filter { if case .reactionStarted = $0.event { true } else { false } }
            .flatMap(\.liveTokens), [3], "finite reactions are FIFO and are not held by decorative spacing")
    }

    func testDuplicateTokensWithinOneSnapshotDoNotCreateTwoReactions() {
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        offer(&rhythm, at: 0)
        offer(&rhythm, at: 1, tokens: [3, 2, 1, 2, 3])
        XCTAssertEqual(rhythm.queue.flatMap(\.liveTokens), [2, 3])
        XCTAssertEqual(rhythm.takeReports().filter { if case .reactionStarted = $0.event { true } else { false } }
            .flatMap(\.liveTokens), [1])
        XCTAssertEqual(rhythm.nextDeadline(after: date(2)), date(6.04),
                       "an active cue with pending work must wait for its boundary, not spin a zero-delay timer")
    }

    func testQueueAgeBoundaryAndToggleOffDoNotCutThePlayingJump() throws {
        for wait in [60.0, 60.001] {
            var rhythm = PetVisualRhythm()
            offer(&rhythm, at: 0)
            offer(&rhythm, at: 1, tokens: [1, 2], held: true)
            XCTAssertNil(rhythm.activeCue(at: date(1)))
            offer(&rhythm, at: 1 + wait)
            if wait == 60 {
                let active = try XCTUnwrap(rhythm.activeCue(at: date(61)))
                XCTAssertEqual(rhythm.queue.flatMap(\.liveTokens), [2])
                offer(&rhythm, at: 61.001, enabled: false)
                XCTAssertEqual(rhythm.activeCue(at: date(61.001)), active)
                XCTAssertTrue(rhythm.queue.isEmpty)
                offer(&rhythm, at: 66.041, tokens: [1, 2], enabled: true)
                XCTAssertNil(rhythm.activeCue(at: date(66.041)), "enabling does not replay a discarded token")
            } else {
                XCTAssertNil(rhythm.activeCue(at: date(1 + wait)))
                XCTAssertTrue(rhythm.queue.isEmpty)
            }
        }
    }
}
