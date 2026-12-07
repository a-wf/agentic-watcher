import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

// Synthetic/headless only: memory library/defaults, fake screens, surfaces,
// clock and a private NotificationCenter. The forwarding test calls a
// windowless NSView directly with unposted synthetic events. Never create
// NSApplication/NSPanel, AppModel, a collector, an import dialog, artwork or a real transport.
// Desktop visibility is independent of whether the menu-bar popover is open.
// Native focus, actual click-through/event routing, drag delivery, display
// notifications and rendered animation remain pending GUI validation.
final class FloatingPetC1Tests: XCTestCase {
    @MainActor
    private func waitUntil(
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Synthetic floating-pet state did not settle", file: file, line: line)
        throw SyntheticWaitError.stateDidNotSettle
    }

    private enum SyntheticWaitError: Error { case stateDidNotSettle }

    // Drain the main-queue receive(on:) deliveries for negative assertions.
    @MainActor
    private func drain() async throws {
        try await Task.sleep(nanoseconds: 30_000_000)
    }

    @MainActor
    private func publishLive(
        _ kind: PetExpressionEvent, token: UInt64, after seconds: TimeInterval,
        in harness: FloatingPetC1Harness
    ) async throws {
        harness.time = harness.time.addingTimeInterval(seconds)
        harness.generatedAt = harness.time
        harness.frame.liveEvents.append(.init(kind: kind, at: harness.time, token: token))
        if kind == .subagentCompleted {
            harness.frame.reactions.append(.init(kind: .subagentCompleted, at: harness.time, token: token))
        }
        harness.activityChanges.send(())
        try await drain()
    }

    // Both signals really arrive in one committed snapshot. Only the
    // completion has a finite renderer cue; the model selection can opt out
    // of completions independently to test how its Work context waits.
    @MainActor
    private func publishWorkBesideCompletion(
        _ kind: PetExpressionEvent = .workStarted, role: PetAgentRole? = nil,
        in h: FloatingPetC1Harness
    ) async throws {
        h.time = h.time.addingTimeInterval(1)
        h.generatedAt = h.time
        h.frame.liveEvents = [
            .init(kind: .subagentCompleted, at: h.time, token: 1),
            .init(kind: kind, at: h.time, token: 2, agentRole: role)
        ]
        h.frame.reactions = [.init(kind: .subagentCompleted, at: h.time, token: 1)]
        h.activityChanges.send(())
        try await drain()
    }

    @MainActor
    private func tickActivity(after seconds: TimeInterval, in harness: FloatingPetC1Harness) {
        harness.time = harness.time.addingTimeInterval(seconds)
        harness.generatedAt = harness.time
        harness.tick()
    }

    @MainActor
    private func pets(
        _ store: PetLibraryStore,
        transport: AnyClass = FloatingPetC1BlockedTransport.self
    ) async throws -> PetController {
        let client = PetdexClient(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [transport]
            configuration.urlCache = nil
            return configuration
        })
        let pets = PetController(store: store, client: client)
        try await waitUntil { pets.libraryLoaded }
        return pets
    }

    private func library(
        selected: Bool = true, damaged: Bool = false, sparse: Bool = false, faintEdges: Bool = false,
        pointerRows: Bool = false
    ) async throws -> PetLibraryStore {
        let store = PetLibraryStore(location: .inMemory)
        _ = try await store.setShowsPet(false)
        _ = try await store.publish(
            FloatingPetC1Fixture.package(
                damaged: damaged, sparse: sparse, faintEdges: faintEdges, pointerRows: pointerRows
            ), source: .localArchive,
            usageConfirmedAt: FloatingPetC1Harness.epoch, select: selected
        )
        return store
    }

    @MainActor
    private func assertHidden(
        _ coordinator: FloatingPetCoordinator, _ harness: FloatingPetC1Harness,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(coordinator.isShowing, file: file, line: line)
        XCTAssertNil(coordinator.surfaceFrame, file: file, line: line)
        XCTAssertNil(coordinator.content.sheet, file: file, line: line)
        XCTAssertNil(coordinator.content.acknowledgment, file: file, line: line)
        XCTAssertNil(coordinator.content.resumingCue, file: file, line: line)
        XCTAssertTrue(harness.activeTicks.isEmpty, file: file, line: line)
        XCTAssertTrue(harness.activeMotionTicks.isEmpty, file: file, line: line)
        XCTAssertFalse(coordinator.isRoaming, file: file, line: line)
        XCTAssertFalse(coordinator.isProbingPointer, file: file, line: line)
        XCTAssertFalse(coordinator.isDragging, file: file, line: line)
        XCTAssertFalse(coordinator.capturesPointer, file: file, line: line)
        XCTAssertEqual(harness.reduceMotionSubscriptions, 0, file: file, line: line)
        XCTAssertEqual(harness.activitySubscriptions, 0, file: file, line: line)
        XCTAssertTrue(harness.surfaces.allSatisfy { $0.closeCount == 1 }, file: file, line: line)
        XCTAssertEqual(
            harness.notificationCenter.screenObserverCount,
            coordinator.isEnabled && !coordinator.isShutDown ? 1 : 0,
            "Screen observation is enabled-scoped, not shown-scoped", file: file, line: line
        )
    }

    // Actions use the same real coordinator, resolver, atlas and cue-clock
    // path as the desktop pet. Native SwiftUI rendering remains a GUI check.
    func testActionsExposeOnlyNineVerifiedRowsAndLoopForAtLeastThreeSeconds() {
        let expected: [PetAnimationState] = [
            .idle, .waving, .jumping, .runningLeft, .runningRight,
            .running, .waiting, .review, .failed
        ]
        XCTAssertEqual(FloatingPetManualAction.rows, expected)
        XCTAssertEqual(Set(expected), Set(PetAnimationState.allCases))
        XCTAssertEqual(expected.map(\.actionTitle), [
            "Rest", "Wave", "Jump", "Run left", "Run right", "Work", "Wait", "Review", "Oops"
        ])
        XCTAssertEqual(FloatingPetManualAction.duration, 3)
        for row in expected {
            let start = FloatingPetC1Harness.epoch
            let action = FloatingPetManualAction(row: row, startedAt: start, generation: 1)
            let cycle = Double(row.loopMilliseconds) / 1_000
            let expectedEnd = start.addingTimeInterval(ceil(3 / cycle) * cycle)
            XCTAssertEqual(action.endsAt, expectedEnd)
            XCTAssertFalse(action.isPlaying(at: start.addingTimeInterval(-0.001)))
            XCTAssertNil(action.cue.state(at: start.addingTimeInterval(-0.001)))
            XCTAssertTrue(action.isPlaying(at: start))
            XCTAssertEqual(action.cue.state(at: start), row)
            XCTAssertEqual(action.cue.frameIndex(at: start), 0)
            // A second cycle must loop, not hold the final frame.
            XCTAssertEqual(action.cue.frameIndex(at: start.addingTimeInterval(cycle * 1.55)),
                           row.frameCount / 2)
            XCTAssertTrue(action.isPlaying(at: start.addingTimeInterval(2.999)))
            XCTAssertEqual(action.cue.state(at: start.addingTimeInterval(2.999)), row)
            XCTAssertTrue(action.isPlaying(at: expectedEnd.addingTimeInterval(-0.001)))
            XCTAssertFalse(action.isPlaying(at: expectedEnd.addingTimeInterval(0.001)))
            XCTAssertNil(action.cue.state(at: expectedEnd.addingTimeInterval(0.001)))
            XCTAssertNil(action.cue.state(at: start.addingTimeInterval(30)))
        }
    }

    func testActionsStepUsesFortyPointsPerSecondWithoutReversalCatchUpOrPostEndMovement() {
        XCTAssertEqual(FloatingPetManualAction.runSpeed, 40)
        for (row, sign) in [(PetAnimationState.runningLeft, CGFloat(-1)), (.runningRight, 1)] {
            let start = FloatingPetC1Harness.epoch
            var action = FloatingPetManualAction(row: row, startedAt: start, generation: 1)
            let range: ClosedRange<CGFloat> = -20...20
            var shift = action.step(now: start.addingTimeInterval(0.1), shift: 0, range: range)
            XCTAssertEqual(shift, sign * 4, accuracy: 0.00001)
            XCTAssertEqual(action.step(now: start, shift: shift, range: range), shift, "Backward clock")
            shift = action.step(now: start.addingTimeInterval(1), shift: shift, range: range)
            XCTAssertEqual(shift, sign * 12, accuracy: 0.00001, "Late step is capped at 0.2 s / 8 pt")
            shift = action.step(now: start.addingTimeInterval(1.1), shift: shift, range: range)
            XCTAssertEqual(shift, sign * 16, accuracy: 0.00001, "The next step does not recover lost movement")
            shift = action.step(now: start.addingTimeInterval(2), shift: shift, range: range)
            XCTAssertEqual(shift, sign * 20, accuracy: 0.00001)
            XCTAssertEqual(action.step(now: start.addingTimeInterval(2.5), shift: shift, range: range), shift)
            XCTAssertEqual(action.step(now: start.addingTimeInterval(3), shift: shift, range: range), shift)
            XCTAssertEqual(action.step(now: start.addingTimeInterval(100), shift: shift, range: range), shift)

            var end = FloatingPetManualAction(row: row, startedAt: start, generation: 2)
            var endShift = end.step(now: end.endsAt.addingTimeInterval(-0.1), shift: 0, range: -200...200)
            endShift = end.step(now: end.endsAt.addingTimeInterval(0.1), shift: endShift, range: -200...200)
            XCTAssertEqual(endShift, sign * 12, accuracy: 0.00001, "Only the final 0.1 s may be integrated")
            XCTAssertEqual(end.step(now: start.addingTimeInterval(10), shift: endShift, range: -200...200), endShift)
        }
        for row in FloatingPetManualAction.rows where row != .runningLeft && row != .runningRight {
            var action = FloatingPetManualAction(row: row, startedAt: FloatingPetC1Harness.epoch, generation: 1)
            XCTAssertNil(action.direction, row.rawValue)
            XCTAssertEqual(action.step(now: action.endsAt, shift: 17, range: -200...200), 17, row.rawValue)
        }
    }

    func testActionsShiftRangeRespectsNegativeDisplayOriginsAndRejectsUnusableGeometry() {
        let display = CGRect(x: -1000, y: -800, width: 1000, height: 800)
        let home = CGRect(x: -120, y: -776, width: 96, height: 104)
        XCTAssertEqual(FloatingPetManualAction.shiftRange(home: home, visibleFrame: display), -880...24)
        XCTAssertEqual(FloatingPetManualAction.shiftRange(home: home, visibleFrame: home), 0...0)
        XCTAssertNil(FloatingPetManualAction.shiftRange(home: .null, visibleFrame: display))
        XCTAssertNil(FloatingPetManualAction.shiftRange(home: .infinite, visibleFrame: display))
        XCTAssertNil(FloatingPetManualAction.shiftRange(
            home: home, visibleFrame: CGRect(x: 0, y: 0, width: 95, height: 104)
        ))
        XCTAssertNil(FloatingPetManualAction.shiftRange(home: home, visibleFrame: .infinite))
    }

    @MainActor
    func testActionsAllRowsPublishRealAtlasCueUntilExactEndWithoutQueueOrPersistedChanges() async throws {
        let store = try await library()
        let pets = try await pets(store)
        let harness = FloatingPetC1Harness()
        harness.minimumReactionDuration = 30 // Actions use their own three-second minimum.
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let archive = await store.snapshot
        let defaults = harness.defaults.writes.count
        let activity = harness.frame
        let home = coordinator.surfaceFrame
        let sheet = try XCTUnwrap(coordinator.content.sheet)
        for row in FloatingPetManualAction.rows {
            let start = harness.time
            let registrations = harness.tickerIntervals.count
            XCTAssertTrue(coordinator.supportsAction(row))
            XCTAssertEqual(coordinator.actionAvailability(), .available)
            XCTAssertTrue(coordinator.playAction(row), row.rawValue)
            let cue = try XCTUnwrap(coordinator.content.acknowledgment)
            XCTAssertEqual(cue.row, row)
            XCTAssertEqual(coordinator.content.cueMark, PetCueMark.forPreview(row))
            XCTAssertNotEqual(coordinator.content.cueMark, .attention, "Wave preview is a greeting, not an alert")
            XCTAssertEqual(cue.startedAt, start)
            let cycle = Double(row.loopMilliseconds) / 1_000
            XCTAssertEqual(cue.duration, ceil(3 / cycle) * cycle, accuracy: 0.000001)
            let graffitiDates = FloatingPetGraffitiLayer.dates(
                cue: cue, mark: coordinator.content.cueMark, resuming: nil, resumingMark: nil
            )
            if row == .failed {
                XCTAssertEqual(graffitiDates.count, 8, "Oops has finite swaps plus its exact end")
                for offset in [0.0, 0.6, 1.2, 1.8, 2.4, 3.0, 3.6, 3.66] {
                    XCTAssertTrue(graffitiDates.contains {
                        abs($0.timeIntervalSince(start) - offset) < 0.000001
                    }, "Missing Oops render at +\(offset)")
                }
            } else {
                XCTAssertEqual(graffitiDates, [start, cueEnd(cue)],
                               "Non-Oops cues must not acquire swap updates")
            }
            XCTAssertNotNil(sheet.frame(cue.row, index: cue.frameIndex(at: start)), row.rawValue)
            XCTAssertEqual(coordinator.playingAction, row)
            XCTAssertEqual(coordinator.actionAvailability(), .available, "A new press can wait without overlapping")
            XCTAssertEqual(coordinator.animationSchedule(at: harness.time)?.pending, [])
            XCTAssertEqual(coordinator.content.acknowledgment, cue)
            XCTAssertNil(coordinator.content.resumingCue)
            XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(cue)])
            XCTAssertEqual(harness.activeActivityTickCount, 1)
            XCTAssertEqual(harness.tickerIntervals.count, registrations + 1)
            XCTAssertEqual(harness.activeMotionTicks.count, row == .runningLeft || row == .runningRight ? 2 : 1)
            XCTAssertEqual(harness.frame, activity, "A manual action never fabricates activity")
            XCTAssertEqual(coordinator.content.state, .running, "The underlying Working row is unchanged")
            XCTAssertNil(pets.displaySheet, "The hidden header is not enabled by Actions")
            XCTAssertEqual(coordinator.surfaceFrame, home, "No movement except an actual Run tick")
            harness.time = start.addingTimeInterval(2.999)
            harness.tick()
            XCTAssertEqual(coordinator.content.acknowledgment?.state(at: harness.time), row)
            XCTAssertEqual(coordinator.playingAction, row)
            harness.time = cueEnd(cue).addingTimeInterval(0.001)
            XCTAssertNil(cue.state(at: harness.time), "The renderer drops the cue even before the deadline callback")
            harness.tickCue()
            XCTAssertNil(coordinator.playingAction)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertNil(coordinator.content.resumingCue)
            XCTAssertEqual(coordinator.actionAvailability(), .available)
            XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
            XCTAssertEqual(harness.activeMotionTicks.count, 1, "Only the preexisting pointer probe remains")
            harness.tick()
            XCTAssertNil(coordinator.content.acknowledgment, "Finishing a single press does not fabricate a new cue")
        }
        let after = await store.snapshot
        XCTAssertEqual(after, archive, "No archive, selection or preference mutation")
        XCTAssertEqual(harness.defaults.writes.count, defaults, "No placement or action preference writes")
        XCTAssertNil(coordinator.savedPlacement)
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertTrue(coordinator.content.sheet?.image === sheet.image)
    }

    @MainActor
    func testActionsRefuseDisabledMissingSheetAndUnavailableDisplayWithoutStartingWork() async throws {
        for reason in ["disabled", "unselected", "damaged", "display"] {
            let pets = try await pets(library(selected: reason != "unselected", damaged: reason == "damaged"))
            let harness = FloatingPetC1Harness()
            harness.frame = .empty
            if reason == "display" { harness.displays = [] }
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            if reason != "disabled" { coordinator.setEnabled(true) }
            try await drain()
            let writes = harness.defaults.writes.count
            XCTAssertFalse(coordinator.isShowing, reason)
            XCTAssertFalse(coordinator.actionAvailability().isAvailable, reason)
            for row in FloatingPetManualAction.rows {
                XCTAssertFalse(coordinator.supportsAction(row), reason)
                XCTAssertFalse(coordinator.playAction(row), reason)
            }
            XCTAssertNil(coordinator.playingAction)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertTrue(harness.surfaces.isEmpty)
            XCTAssertTrue(harness.activeTicks.isEmpty)
            XCTAssertTrue(harness.activeMotionTicks.isEmpty)
            XCTAssertEqual(harness.defaults.writes.count, writes)
        }
    }

    @MainActor
    func testActionsRefuseGenuineStartupPausedAndStaleHealthAndSafetyGates() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let baseline = harness.generatedAt
        let registrations = harness.tickerIntervals.count
        for reason in ["startup", "paused", "stale", "reduceMotion", "occlusion"] {
            switch reason {
            case "startup": harness.generatedAt = nil
            case "paused": harness.frame.ingestionPaused = true
            case "stale": harness.generatedAt = harness.time.addingTimeInterval(-121)
            case "reduceMotion": harness.reducesMotion = true
            default: coordinator.content.isOccluded = true
            }
            XCTAssertFalse(coordinator.actionAvailability().isAvailable, reason)
            XCTAssertFalse(coordinator.playAction(.review), reason)
            XCTAssertNil(coordinator.playingAction)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertEqual(harness.tickerIntervals.count, registrations)
            harness.generatedAt = baseline
            harness.frame.ingestionPaused = false
            harness.reducesMotion = false
            coordinator.content.isOccluded = false
            try await drain()
        }
        XCTAssertEqual(coordinator.actionAvailability(), .available)
    }

    @MainActor
    func testActionsCannotInterruptCopilotButEachPressWithRoomWaitsAndPlaysOnce() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        try await publishLive(.subagentCompleted, token: 2, after: 0.125, in: h)
        let event = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(event.row, .jumping)
        let first = h.time
        XCTAssertTrue(c.actionAvailability().isAvailable)
        XCTAssertTrue(c.playAction(.failed))
        h.time = h.time.addingTimeInterval(0.125)
        let second = h.time
        XCTAssertTrue(c.actionAvailability().isAvailable, "A waiting Action must not disable new requests with room")
        XCTAssertTrue(c.playAction(.review), "A second actual press must not be refused just because one is waiting")
        XCTAssertEqual(c.content.acknowledgment, event, "Enqueueing must not interrupt the playing reaction")
        let pending = try XCTUnwrap(c.animationSchedule(at: h.time)).pending
        XCTAssertEqual(pending.map(\.row), [.jumping, .failed, .review])
        XCTAssertEqual(pending.map(\.source), [.copilot(.sessionLog), .actions, .actions])
        XCTAssertEqual(pending.filter { $0.source == .actions }.compactMap(\.queuedAt), [first, second])
        XCTAssertEqual(pending.filter { $0.source == .actions }.compactMap(\.expiresAt),
                       [first.addingTimeInterval(60), second.addingTimeInterval(60)])

        h.time = cueEnd(event).addingTimeInterval(0.001)
        h.tickCue()
        let nextReaction = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(nextReaction.source, .copilot(.sessionLog))
        h.time = try XCTUnwrap(nextReaction.endsAt).addingTimeInterval(0.001)
        h.tickCue()
        for (row, duration) in [(PetAnimationState.failed, 3.66), (.review, 3.09)] {
            guard let action = c.animationSchedule(at: h.time)?.current, action.source == .actions else {
                XCTFail("Expected queued Action \(row) to play"); break
            }
            XCTAssertEqual(action.row, row)
            XCTAssertEqual(action.startedAt, h.time)
            let end = try XCTUnwrap(action.endsAt)
            XCTAssertEqual(end.timeIntervalSince(h.time), duration, accuracy: 0.000001)
            h.time = end.addingTimeInterval(0.001)
            h.tickCue()
        }
        XCTAssertEqual(log.log.entries.map(\.event).filter {
            if case .manualStarted = $0 { return true }; return false
        }, [.manualStarted(.failed), .manualStarted(.review)])
        XCTAssertNil(c.content.acknowledgment, "Consumed requests never replay")
        XCTAssertEqual(c.actionAvailability(), .available)
    }

    @MainActor
    func testActionsHoldCompletionUntilPreviewEndsAndNeitherWorkNorOpeningCreatesAReaction() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.completionReactions = true
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let start = harness.time
        XCTAssertTrue(coordinator.playAction(.waving))
        let manual = try XCTUnwrap(coordinator.content.acknowledgment)
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: harness)
        try await publishLive(.workAdded, token: 2, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, manual)
        XCTAssertNil(coordinator.content.resumingCue)
        XCTAssertEqual(harness.activeCueDeadlines, [start.addingTimeInterval(3.5)])
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
        harness.tickCue(after: 1.501)
        XCTAssertNil(coordinator.playingAction)
        let jump = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(jump.row, .jumping)
        XCTAssertGreaterThanOrEqual(jump.startedAt, cueEnd(manual))
        harness.tick()
        harness.activityChanges.send(())
        try await drain()
        XCTAssertEqual(coordinator.content.acknowledgment, jump, "Reconciliation must not restart the queued jump")
        try await publishLive(.sessionOpened, token: 3, after: 0, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, jump, "Opening never becomes Wave or restarts the completion")
        XCTAssertNil(coordinator.content.resumingCue)
        try await publishLive(.workAdded, token: 4, after: 0.125, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, jump, "Fresh work does not replace the completion")
        harness.time = cueEnd(jump).addingTimeInterval(0.001)
        harness.tickCue()
        XCTAssertEqual(coordinator.content.state, .running)
        harness.time = start.addingTimeInterval(30)
        harness.generatedAt = harness.time
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment, "No completion replay or fabricated work cue")
    }

    @MainActor
    func testActionsWaitForAmbientCycleAndRequireFullNewAmbientWait() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.frame = .empty
        harness.frequency = .frequent
        harness.ambientLife = 9
        // The extra queued Action moves this scenario past the default 45 s
        // gesture gap. Isolate the ambient Idle cadence being measured here.
        harness.roamConfiguration.waveGap = 90...90
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        harness.tick()
        for _ in 0..<4 { tickActivity(after: 5, in: harness) }
        let ambient = try XCTUnwrap(coordinator.content.acknowledgment)
        tickActivity(after: 0.5, in: harness)
        let first = harness.time
        XCTAssertTrue(coordinator.playAction(.review))
        harness.time = harness.time.addingTimeInterval(0.125)
        let second = harness.time
        XCTAssertTrue(coordinator.playAction(.failed))
        let boundary = ambient.startedAt.addingTimeInterval(1.1)
        let waiting = try XCTUnwrap(coordinator.animationSchedule(at: harness.time)).pending
        XCTAssertEqual(waiting.map(\.row), [.review, .failed])
        XCTAssertEqual(waiting.map(\.queuedAt), [first, second])
        XCTAssertEqual(waiting.map(\.expiresAt), [first.addingTimeInterval(60), second.addingTimeInterval(60)])
        XCTAssertEqual(waiting.first?.notBefore, boundary)
        XCTAssertEqual(coordinator.content.acknowledgment?.state(at: harness.time), .idle)
        XCTAssertEqual(harness.activeCueDeadlines, [boundary])
        harness.time = boundary.addingTimeInterval(0.001)
        harness.tickCue()
        let preview = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(preview.row, .review)
        XCTAssertNil(coordinator.content.resumingCue)
        harness.time = cueEnd(preview).addingTimeInterval(0.001)
        harness.tickCue()
        let next = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(next.row, .failed)
        XCTAssertEqual(next.startedAt, harness.time)
        XCTAssertEqual(coordinator.animationSchedule(at: harness.time)?.pending, [])
        harness.time = cueEnd(next).addingTimeInterval(0.001)
        harness.tickCue()
        XCTAssertNil(coordinator.content.acknowledgment, "The retired ambient cue does not resume")
        harness.generatedAt = harness.time
        // Preserve the existing 5 s polling cadence: a long unchecked gap
        // intentionally restarts ambient eligibility instead of catching up.
        for _ in 0..<3 { tickActivity(after: 5, in: harness) }
        tickActivity(after: 4.999, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment)
        tickActivity(after: 0.001, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .idle, "A full new 20 s ambient wait")
        XCTAssertEqual(harness.ambientSamples, 2)
        XCTAssertTrue(harness.frame.liveEvents.isEmpty, "Ambient and Actions fabricate no records")
    }

    @MainActor
    func testActionsSafetyCancellationDropsTimersTokensAndOldGenerationCallbacks() async throws {
        for reason in ["reduceMotion", "occlusion", "startup", "paused", "stale", "display", "size", "disabled", "shutdown"] {
            let pets = try await pets(library())
            let harness = FloatingPetC1Harness()
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            XCTAssertTrue(coordinator.playAction(.runningLeft), reason)
            let oldEnd = try XCTUnwrap(harness.activeTicks[harness.tickerIntervals.count - 1])
            let oldMovement = try XCTUnwrap(harness.activeMotionTicks[harness.motionIntervals.count - 1])
            try await publishLive(.workStarted, token: 1, after: 0.5, in: harness)
            switch reason {
            case "reduceMotion":
                harness.reducesMotion = true
                harness.reduceMotionChanges.send(())
            case "occlusion": coordinator.content.isOccluded = true
            case "startup":
                harness.generatedAt = nil
                harness.activityChanges.send(())
            case "paused":
                harness.frame.ingestionPaused = true
                harness.activityChanges.send(())
            case "stale":
                harness.generatedAt = harness.time.addingTimeInterval(-121)
                harness.activityChanges.send(())
            case "display": harness.screenChanged()
            case "size": coordinator.setSize(.large)
            case "disabled": coordinator.setEnabled(false)
            default: coordinator.shutdown()
            }
            try await drain()
            XCTAssertNil(coordinator.playingAction, reason)
            XCTAssertNil(coordinator.content.acknowledgment, reason)
            XCTAssertNil(coordinator.content.resumingCue, reason)
            XCTAssertTrue(harness.activeCueDeadlines.isEmpty, reason)
            XCTAssertFalse(harness.activeMotionTicks.keys.contains { harness.motionIntervals[$0] == FloatingPetClock.roamInterval }, reason)
            harness.reducesMotion = false
            coordinator.content.isOccluded = false
            harness.frame.ingestionPaused = false
            harness.generatedAt = harness.time
            harness.reduceMotionChanges.send(())
            harness.activityChanges.send(())
            if reason == "disabled" {
                let previousSurfaceCount = harness.surfaces.count
                coordinator.setEnabled(true)
                // Re-enabling reloads the sheet asynchronously. Test the old callbacks
                // against the replacement surface, not against a pet still loading.
                try await waitUntil {
                    coordinator.isShowing && harness.surfaces.count > previousSurfaceCount
                        && coordinator.supportsAction(.review)
                }
            } else {
                try await drain()
            }
            harness.time = harness.time.addingTimeInterval(16)
            harness.generatedAt = harness.time
            harness.tick()
            XCTAssertNil(coordinator.content.acknowledgment, "No recovery replay for \(reason)")
            if reason != "shutdown" {
                XCTAssertTrue(coordinator.playAction(.review), reason)
                let current = coordinator.content.acknowledgment
                let frame = coordinator.surfaceFrame
                oldEnd()
                oldMovement()
                XCTAssertEqual(coordinator.playingAction, .review, "Late cancelled callbacks cannot end a newer generation")
                XCTAssertEqual(coordinator.content.acknowledgment, current, reason)
                XCTAssertEqual(coordinator.surfaceFrame, frame, reason)
            } else {
                oldEnd()
                oldMovement()
                XCTAssertFalse(coordinator.playAction(.review))
                assertHidden(coordinator, harness)
            }
        }
    }

    @MainActor
    func testHoverAndStationaryPressCannotCutActionButActualDragDoesNotResumeIt() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        let writes = harness.defaults.writes.count
        XCTAssertTrue(coordinator.playAction(.review))
        harness.pointer = CGPoint(x: frame.midX, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        XCTAssertTrue(coordinator.capturesPointer)
        XCTAssertEqual(coordinator.playingAction, .review)
        let review = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(review.row, .review, "Hover cannot replace the Review preview")
        XCTAssertFalse(coordinator.playAction(.jumping), "Hover blocks new starts")
        try await publishLive(.workStarted, token: 1, after: 1, in: harness)
        harness.pointer = CGPoint(x: frame.maxX + 200, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.capturesPointer)
        harness.tickCue(after: cueEnd(review).timeIntervalSince(harness.time) + 1.0 / 30)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertTrue(coordinator.playAction(.waving))
        harness.buttonDown = true
        let press = CGPoint(x: frame.midX, y: frame.midY)
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: press))
        XCTAssertEqual(coordinator.playingAction, .waving)
        coordinator.floatingPetDragMoved(to: CGPoint(x: press.x - 2, y: press.y))
        XCTAssertEqual(coordinator.playingAction, .waving, "A subthreshold movement is still a press")
        harness.pointer = CGPoint(x: press.x - 3, y: press.y)
        coordinator.floatingPetDragMoved(to: harness.pointer)
        XCTAssertNil(coordinator.playingAction)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertFalse(coordinator.playAction(.review), "Dragging blocks new starts")
        XCTAssertEqual(harness.defaults.writes.count, writes, "Neither the preview nor pickup saves placement")
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: harness.pointer)
        harness.time = harness.time.addingTimeInterval(16)
        harness.generatedAt = harness.time
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertEqual(harness.defaults.writes.count, writes + 1, "Only the actual drop saves placement")
    }

    @MainActor
    func testActionsBusyControllerPathCancelsAndConsumesWithoutRealTransport() async throws {
        let pets = try await pets(library(), transport: FloatingPetC1HeldTransport.self)
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer {
            FloatingPetC1HeldTransport.fail()
            coordinator.shutdown()
            pets.shutdown()
        }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        XCTAssertTrue(coordinator.playAction(.runningLeft))
        pets.urlText = "https://petdex.dev/pets/synthetic-pet"
        pets.lookUp()
        try await waitUntil { FloatingPetC1HeldTransport.isHolding }
        try await drain()
        XCTAssertTrue(pets.isBusy)
        XCTAssertNil(coordinator.playingAction)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertFalse(coordinator.playAction(.review))
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        try await publishLive(.workStarted, token: 1, after: 1, in: harness)
        FloatingPetC1HeldTransport.fail()
        try await waitUntil { !pets.isBusy }
        try await drain()
        harness.time = harness.time.addingTimeInterval(16)
        harness.generatedAt = harness.time
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment, "Busy recovery has no backlog")
        XCTAssertTrue(coordinator.playAction(.review))
    }

    @MainActor
    func testActionsActualSelectionChangeCancelsAndNeverResumesOnNewSheet() async throws {
        let store = try await library()
        let second = try await store.publish(
            FloatingPetC1Fixture.package(name: "Second synthetic pet"), source: .localArchive,
            usageConfirmedAt: FloatingPetC1Harness.epoch, select: false
        )
        let pets = try await pets(store)
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let oldImage = try XCTUnwrap(coordinator.content.sheet?.image)
        XCTAssertTrue(coordinator.playAction(.runningLeft))
        pets.select(second.id)
        try await waitUntil {
            pets.library.selectedID == second.id && coordinator.isShowing
                && coordinator.content.sheet != nil && coordinator.content.sheet?.image !== oldImage
        }
        XCTAssertNil(coordinator.playingAction)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        harness.time = harness.time.addingTimeInterval(4)
        harness.generatedAt = harness.time
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertTrue(coordinator.playAction(.jumping), "Only a new explicit press starts on the new pet")
    }

    @MainActor
    func testActionsDirectionalRunsMoveFortyPointsPerSecondStayOnNegativeDisplayAndStopAtEdge() async throws {
        for row in [PetAnimationState.runningLeft, .runningRight] {
            let store = try await library()
            let pets = try await pets(store)
            let harness = FloatingPetC1Harness()
            harness.displays = [FloatingPetC1Harness.display(2, x: -1000)]
            harness.mainID = 2
            harness.pointer = CGPoint(x: -500, y: 100)
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            let home = try XCTUnwrap(coordinator.surfaceFrame)
            let archive = await store.snapshot
            let writes = harness.defaults.writes.count
            let start = harness.time
            XCTAssertTrue(coordinator.playAction(row))
            var previous = home
            for step in 1...30 {
                harness.time = start.addingTimeInterval(Double(step) / 10)
                harness.tickMotion(interval: FloatingPetClock.roamInterval)
                let current = try XCTUnwrap(coordinator.surfaceFrame)
                let expected = row == .runningLeft ? home.minX - CGFloat(step) * 4
                    : min(home.minX + CGFloat(step) * 4, harness.displays[0].visibleFrame.maxX - home.width)
                XCTAssertEqual(current.minX, expected, accuracy: 0.00001)
                XCTAssertEqual(current.minY, home.minY)
                XCTAssertEqual(current.size, home.size)
                XCTAssertTrue(harness.displays[0].visibleFrame.contains(current))
                XCTAssertEqual(coordinator.retainedDisplayID, 2)
                if row == .runningLeft { XCTAssertLessThanOrEqual(current.minX, previous.minX) }
                else { XCTAssertGreaterThanOrEqual(current.minX, previous.minX) }
                if step < 30 {
                    XCTAssertEqual(coordinator.content.acknowledgment?.state(at: harness.time), row,
                                   "Reaching an edge does not end the requested row early")
                }
                previous = current
            }
            let cue = try XCTUnwrap(coordinator.content.acknowledgment)
            XCTAssertEqual(cue.duration, 3.18, accuracy: 0.000001)
            harness.time = cueEnd(cue).addingTimeInterval(0.001)
            harness.tickCue()
            XCTAssertNil(coordinator.playingAction)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
            XCTAssertEqual(harness.activeMotionTicks.count, 1)
            harness.tickMotion(after: 100, interval: FloatingPetClock.roamInterval)
            XCTAssertEqual(coordinator.surfaceFrame, previous)
            XCTAssertNil(coordinator.savedPlacement)
            XCTAssertEqual(harness.defaults.writes.count, writes)
            let after = await store.snapshot
            XCTAssertEqual(after, archive)
            coordinator.setEnabled(false)
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            XCTAssertEqual(coordinator.surfaceFrame, home, "The run shift is transient, not restored from preferences")
        }
    }

    @MainActor
    func testActionsLateMovementTicksDoNotCatchUpAndStopAtWholeCycleBoundary() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let home = try XCTUnwrap(coordinator.surfaceFrame)
        XCTAssertTrue(coordinator.playAction(.runningLeft))
        harness.tickMotion(after: 1, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(try XCTUnwrap(coordinator.surfaceFrame).minX, home.minX - 8, accuracy: 0.00001)
        harness.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(try XCTUnwrap(coordinator.surfaceFrame).minX, home.minX - 12, accuracy: 0.00001)
        harness.tickMotion(after: 2.2, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(try XCTUnwrap(coordinator.surfaceFrame).minX, home.minX - 20, accuracy: 0.00001)
        XCTAssertNil(coordinator.playingAction)
        XCTAssertNil(coordinator.content.acknowledgment)
        let ended = coordinator.surfaceFrame
        harness.tickMotion(after: 10, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(coordinator.surfaceFrame, ended)
        XCTAssertEqual(harness.activeMotionTicks.count, 1)
    }

    @MainActor
    func testActionsNeverFabricateModelRequestsAndLeaveGenuineExpressionEventsEligible() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        let probe = FloatingPetC1ExpressionProbe()
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let expressions = expressionController(pets: pets, coordinator: coordinator, harness: harness, probe: probe)
        defer {
            expressions.shutdown()
            coordinator.shutdown()
            pets.shutdown()
            probe.releaseAll()
        }
        probe.publish(frame: harness.frame, at: harness.time)
        try await drain()
        for row in [PetAnimationState.waiting, .failed, .runningRight] {
            XCTAssertTrue(coordinator.playAction(row))
            try await drain()
            XCTAssertTrue(probe.calls.isEmpty, "A visual \(row.rawValue) preview is not a model event")
            XCTAssertEqual(expressions.requestsStarted, 0)
            XCTAssertNil(coordinator.content.expression)
            let preview = try XCTUnwrap(coordinator.content.acknowledgment)
            harness.time = cueEnd(preview).addingTimeInterval(0.001)
            harness.tickCue()
            probe.publish(frame: harness.frame, at: harness.time)
            try await drain()
            XCTAssertTrue(probe.calls.isEmpty, "An unchanged real snapshot never turns a preview into a request")
        }
        XCTAssertTrue(coordinator.playAction(.waiting))
        // A genuine new committed pass has a newer generatedAt; changing
        // events on the very same snapshot timestamp must not be accepted.
        harness.time = harness.time.addingTimeInterval(0.1)
        harness.generatedAt = harness.time
        probe.publish(frame: harness.frame, at: harness.time, event: .workStarted)
        try await waitUntil { probe.calls.count == 1 }
        XCTAssertEqual(probe.calls, [.workStarted], "A manual health-looking row does not falsify the factual model gate")
        probe.reply(0, .focus)
        try await waitUntil { expressions.overlay != nil }
        XCTAssertEqual(coordinator.playingAction, .waiting)
        XCTAssertEqual(coordinator.content.expression?.expression, .focus)
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
    }

    @MainActor
    func testActionsPreemptActualRoamingWithoutJumpAndKeepOtherRowsStationary() async throws {
        for row in [PetAnimationState.review, .runningLeft] {
            let pets = try await pets(library())
            let harness = FloatingPetC1Harness()
            harness.frame = PetActivityFrame(sessions: [], ingestionPaused: false)
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            coordinator.setRoams(true)
            try await startWalking(coordinator, harness)
            let roamingFrame = try XCTUnwrap(coordinator.surfaceFrame)
            let writes = harness.defaults.writes.count
            XCTAssertNotNil(coordinator.roam.locomotion)
            XCTAssertTrue(coordinator.playAction(row))
            XCTAssertFalse(coordinator.isRoaming)
            XCTAssertEqual(coordinator.surfaceFrame, roamingFrame, "Start from the actual roaming position without a snap")
            harness.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
            let previewFrame = try XCTUnwrap(coordinator.surfaceFrame)
            XCTAssertEqual(previewFrame.minX, roamingFrame.minX - (row == .runningLeft ? 4 : 0), accuracy: 0.00001)
            XCTAssertEqual(previewFrame.minY, roamingFrame.minY)
            XCTAssertEqual(harness.defaults.writes.count, writes)
            XCTAssertNil(coordinator.savedPlacement)
        }
    }

    @MainActor
    func testActionsRunResetDuringAndAfterPreviewClearsShiftAndSavedAnchorWithOnlyResetWrite() async throws {
        for resetDuringPreview in [true, false] {
            let store = try await library()
            let pets = try await pets(store)
            let harness = FloatingPetC1Harness()
            harness.displays = [FloatingPetC1Harness.display(2, x: -1000)]
            harness.mainID = 2
            harness.pointer = CGPoint(x: -900, y: 700)
            harness.defaults.values = [
                FloatingPetPreference.enabledKey: true,
                FloatingPetPreference.placementKey: ["displayID": 2, "anchorX": 0.5, "anchorY": 0.5]
            ]
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            try await waitUntil { coordinator.isShowing }
            let saved = try XCTUnwrap(coordinator.savedPlacement)
            let visible = harness.displays[0].visibleFrame
            let anchored = try XCTUnwrap(FloatingPetPlacement.frame(
                in: visible, size: coordinator.size.points, anchor: saved.anchor
            ))
            let corner = try XCTUnwrap(FloatingPetPlacement.frame(in: visible, size: coordinator.size.points))
            let archive = await store.snapshot
            XCTAssertEqual(coordinator.surfaceFrame, anchored)
            XCTAssertNotEqual(anchored, corner)
            XCTAssertFalse(anchored.contains(harness.pointer))
            XCTAssertFalse(coordinator.capturesPointer)
            XCTAssertFalse(harness.buttonDown)
            XCTAssertFalse(pets.isBusy)
            XCTAssertTrue(coordinator.isProbingPointer)
            XCTAssertEqual(harness.activeMotionTicks.count, 1, "The pointer probe is the only initial motion tick")
            XCTAssertTrue(harness.defaults.writes.isEmpty)
            let start = harness.time
            XCTAssertTrue(coordinator.playAction(.runningLeft))
            let preview = try XCTUnwrap(coordinator.content.acknowledgment)
            let oldEnd = try XCTUnwrap(harness.activeTicks[harness.tickerIntervals.count - 1])
            let oldMovement = try XCTUnwrap(harness.activeMotionTicks[harness.motionIntervals.count - 1])
            XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(preview)])
            XCTAssertEqual(harness.activeMotionTicks.count, 2)
            harness.tickMotion(after: 0.2, interval: FloatingPetClock.roamInterval)
            let shifted = try XCTUnwrap(coordinator.surfaceFrame)
            XCTAssertEqual(shifted.minX, anchored.minX - 8, accuracy: 0.00001)
            XCTAssertEqual(coordinator.savedPlacement, saved, "A Run never replaces the saved anchor")
            if resetDuringPreview {
                XCTAssertEqual(coordinator.playingAction, .runningLeft)
            } else {
                harness.time = cueEnd(preview).addingTimeInterval(0.001)
                harness.tickCue()
                XCTAssertNil(coordinator.playingAction)
                XCTAssertEqual(coordinator.surfaceFrame, shifted, "Expiry keeps the transient Run shift until reset")
            }
            coordinator.resetPosition()
            XCTAssertNil(coordinator.playingAction)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertNil(coordinator.content.resumingCue)
            XCTAssertNil(coordinator.savedPlacement)
            XCTAssertNil(FloatingPetPreference.loadPlacement(defaults: harness.defaults))
            XCTAssertEqual(coordinator.homeFrame, corner)
            XCTAssertEqual(coordinator.surfaceFrame, corner, "Reset returns to the default corner, not the old saved anchor")
            XCTAssertEqual(coordinator.retainedDisplayID, 2)
            XCTAssertEqual(coordinator.roam.offset, 0)
            XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
            XCTAssertEqual(harness.activeMotionTicks.count, 1, "Reset discards the Run tick but keeps the pointer probe")
            XCTAssertEqual(harness.defaults.writes.map(\.key), [FloatingPetPreference.placementKey])
            // Both paths advance beyond the discarded deadline; old callbacks
            // must not revive the Run, shift the cleared home or save anything.
            harness.time = start.addingTimeInterval(3.1)
            oldEnd()
            oldMovement()
            harness.tick()
            coordinator.resetPosition()
            XCTAssertNil(coordinator.playingAction)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertEqual(coordinator.homeFrame, corner)
            XCTAssertEqual(coordinator.surfaceFrame, corner)
            XCTAssertNil(coordinator.savedPlacement)
            XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
            XCTAssertEqual(harness.defaults.writes.map(\.key), [FloatingPetPreference.placementKey])
            let after = await store.snapshot
            XCTAssertEqual(after, archive)
        }
    }

    @MainActor
    func testActionsRunTurningWanderingOffRestoresSavedHomeWithOnlySettingWrite() async throws {
        let store = try await library()
        let pets = try await pets(store)
        let harness = FloatingPetC1Harness()
        harness.frame = PetActivityFrame(sessions: [], ingestionPaused: false)
        harness.pointer = CGPoint(x: 100, y: 100)
        harness.defaults.values = [
            FloatingPetPreference.enabledKey: true,
            FloatingPetPreference.roamsKey: true,
            FloatingPetPreference.placementKey: ["displayID": 1, "anchorX": 0.5, "anchorY": 0.5]
        ]
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        try await waitUntil { coordinator.isShowing && coordinator.isRoaming }
        let saved = try XCTUnwrap(coordinator.savedPlacement)
        let home = try XCTUnwrap(coordinator.homeFrame)
        let archive = await store.snapshot
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertFalse(home.contains(harness.pointer))
        XCTAssertFalse(coordinator.capturesPointer)
        XCTAssertFalse(harness.buttonDown)
        XCTAssertFalse(pets.isBusy)
        XCTAssertEqual(harness.activeMotionTicks.count, 2, "Pointer probe and eligible wandering tick")
        XCTAssertTrue(harness.defaults.writes.isEmpty)
        let start = harness.time
        XCTAssertTrue(coordinator.playAction(.runningLeft))
        XCTAssertFalse(coordinator.isRoaming, "The preview replaces, rather than overlaps, the wandering tick")
        let oldEnd = try XCTUnwrap(harness.activeTicks[harness.tickerIntervals.count - 1])
        let oldMovement = try XCTUnwrap(harness.activeMotionTicks[harness.motionIntervals.count - 1])
        XCTAssertEqual(harness.activeMotionTicks.count, 2, "Pointer probe and Run tick")
        harness.tickMotion(after: 0.2, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(try XCTUnwrap(coordinator.surfaceFrame).minX, home.minX - 8, accuracy: 0.00001)
        coordinator.setRoams(false)
        XCTAssertFalse(coordinator.roams)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertFalse(FloatingPetPreference.loadRoams(defaults: harness.defaults))
        XCTAssertNil(coordinator.playingAction)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertEqual(coordinator.homeFrame, home)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(coordinator.roam.offset, 0)
        XCTAssertEqual(coordinator.savedPlacement, saved)
        XCTAssertEqual(FloatingPetPreference.loadPlacement(defaults: harness.defaults), saved)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertEqual(harness.activeMotionTicks.count, 1)
        XCTAssertEqual(harness.defaults.writes.map(\.key), [FloatingPetPreference.roamsKey])
        harness.time = start.addingTimeInterval(3.1)
        oldEnd()
        oldMovement()
        harness.tick()
        coordinator.setRoams(false)
        XCTAssertNil(coordinator.playingAction)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(coordinator.savedPlacement, saved)
        XCTAssertEqual(harness.defaults.writes.map(\.key), [FloatingPetPreference.roamsKey])
        let after = await store.snapshot
        XCTAssertEqual(after, archive)
    }

    @MainActor
    func testActionsRunExpiryRestartsInitialWanderingRestThenMovesFromShiftedHomeWithoutSaving() async throws {
        let store = try await library()
        let pets = try await pets(store)
        let harness = FloatingPetC1Harness()
        harness.frame = PetActivityFrame(sessions: [], ingestionPaused: false)
        harness.pointer = CGPoint(x: 100, y: 100)
        harness.defaults.values = [
            FloatingPetPreference.enabledKey: true,
            FloatingPetPreference.roamsKey: true
        ]
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        try await waitUntil { coordinator.isShowing && coordinator.isRoaming }
        let home = try XCTUnwrap(coordinator.homeFrame)
        let archive = await store.snapshot
        XCTAssertFalse(home.contains(harness.pointer))
        XCTAssertFalse(coordinator.capturesPointer)
        XCTAssertFalse(harness.buttonDown)
        XCTAssertFalse(pets.isBusy)
        XCTAssertEqual(harness.activeMotionTicks.count, 2)
        XCTAssertNil(coordinator.savedPlacement)
        XCTAssertTrue(harness.defaults.writes.isEmpty)
        try await startWalking(coordinator, harness)
        let runOrigin = try XCTUnwrap(coordinator.surfaceFrame)
        XCTAssertEqual(coordinator.roam.locomotion, .left, "Begin from genuine wandering, not an unstarted rest")
        let start = harness.time
        XCTAssertTrue(coordinator.playAction(.runningLeft))
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertEqual(coordinator.surfaceFrame, runOrigin, "Manual Run inherits the current wandering position without a jump")
        let oldEnd = try XCTUnwrap(harness.activeTicks[harness.tickerIntervals.count - 1])
        let oldMovement = try XCTUnwrap(harness.activeMotionTicks[harness.motionIntervals.count - 1])
        // Binary-exact steps avoid representational loss when rounded 0.2 s
        // Date intervals hit the 0.2 s safety cap; first measure three seconds.
        for step in 1...24 {
            harness.time = start.addingTimeInterval(Double(step) / 8)
            XCTAssertEqual(harness.activeMotionTicks.count, 2, "Pointer probe plus the current movement owner")
            harness.tickMotion(interval: FloatingPetClock.roamInterval)
        }
        let run = try XCTUnwrap(coordinator.content.acknowledgment)
        harness.time = cueEnd(run).addingTimeInterval(0.001)
        harness.tickCue()
        let shiftedHome = try XCTUnwrap(coordinator.surfaceFrame)
        XCTAssertEqual(shiftedHome.minX, runOrigin.minX - 120, accuracy: 0.00001)
        XCTAssertEqual(shiftedHome.minY, home.minY)
        XCTAssertEqual(coordinator.homeFrame, shiftedHome)
        XCTAssertNil(coordinator.playingAction)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertTrue(coordinator.isRoaming)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(coordinator.roam.offset, 0)
        XCTAssertNil(coordinator.roam.lastStep)
        oldEnd()
        oldMovement()
        XCTAssertEqual(coordinator.surfaceFrame, shiftedHome, "The old preview callbacks cannot move the new roaming home")
        // The first resumed tick only records time and starts the harness's
        // one-second initial rest. All clock assignments advance monotonically.
        harness.tickMotion(interval: FloatingPetClock.roamInterval)
        let restEnds = harness.time.addingTimeInterval(1)
        XCTAssertEqual(coordinator.roam.phase, .resting(until: restEnds))
        for offset in [-0.5, -0.001, 0.0] {
            harness.time = restEnds.addingTimeInterval(offset)
            harness.tickMotion(interval: FloatingPetClock.roamInterval)
            XCTAssertEqual(coordinator.surfaceFrame, shiftedHome, "No motion during initial rest or target selection")
            XCTAssertEqual(coordinator.roam.offset, 0)
            XCTAssertNil(coordinator.roam.locomotion)
            XCTAssertEqual(coordinator.content.state, .idle)
        }
        harness.time = restEnds.addingTimeInterval(0.1)
        harness.tickMotion(interval: FloatingPetClock.roamInterval)
        let walking = try XCTUnwrap(coordinator.surfaceFrame)
        XCTAssertEqual(walking.minX, shiftedHome.minX - 2, accuracy: 0.00001, "20 pt/s wandering starts at the run-shifted home")
        XCTAssertEqual(walking.minY, shiftedHome.minY)
        XCTAssertEqual(coordinator.homeFrame, shiftedHome, "Wandering never changes its new home")
        XCTAssertEqual(coordinator.roam.offset, -2, accuracy: 0.00001)
        XCTAssertEqual(coordinator.roam.locomotion, .left)
        XCTAssertEqual(coordinator.content.state, .runningLeft)
        XCTAssertFalse(coordinator.capturesPointer)
        XCTAssertNil(coordinator.savedPlacement)
        XCTAssertNil(FloatingPetPreference.loadPlacement(defaults: harness.defaults))
        XCTAssertTrue(harness.defaults.writes.isEmpty, "Neither expiry, initial rest nor resumed movement saves placement")
        let after = await store.snapshot
        XCTAssertEqual(after, archive)
    }

    func testMissingAndInvalidPreferencesAreOffWithoutWrites() {
        let defaults = FloatingPetC1Defaults()
        XCTAssertFalse(FloatingPetPreference.loadEnabled(defaults: defaults))
        let invalidValues: [Any] = [
            NSNumber(value: 1), NSNumber(value: 0), NSNumber(value: 1.0),
            "true", "false", Data([1]), ["enabled": true], [true]
        ]
        for invalid in invalidValues {
            defaults.values[FloatingPetPreference.enabledKey] = invalid
            XCTAssertFalse(FloatingPetPreference.loadEnabled(defaults: defaults), "\(invalid)")
        }
        defaults.values[FloatingPetPreference.enabledKey] = true
        XCTAssertTrue(FloatingPetPreference.loadEnabled(defaults: defaults))
        defaults.values[FloatingPetPreference.enabledKey] = false
        XCTAssertFalse(FloatingPetPreference.loadEnabled(defaults: defaults))
        XCTAssertTrue(defaults.writes.isEmpty, "Loading must not persist or repair preferences")
    }

    func testPreferenceSavesOnlyTheVersionedBoolean() {
        let defaults = FloatingPetC1Defaults()
        FloatingPetPreference.saveEnabled(true, defaults: defaults)
        XCTAssertTrue(FloatingPetPreference.loadEnabled(defaults: defaults))
        FloatingPetPreference.saveEnabled(false, defaults: defaults)
        XCTAssertFalse(FloatingPetPreference.loadEnabled(defaults: defaults))
        XCTAssertEqual(defaults.writes.map(\.key), [
            FloatingPetPreference.enabledKey, FloatingPetPreference.enabledKey
        ])
        XCTAssertEqual(defaults.values.count, 1, "No position, display or activity preference")
        for write in defaults.writes {
            let value = write.value as? NSNumber
            XCTAssertEqual(value.map(CFGetTypeID), CFBooleanGetTypeID())
        }
    }

    func testVisibilityRequiresEnabledAndSheetOnly() {
        for enabled in [false, true] {
            for sheet in [false, true] {
                XCTAssertEqual(
                    FloatingPetPolicy.isVisible(enabled: enabled, hasSheet: sheet),
                    enabled && sheet,
                    "enabled=\(enabled), sheet=\(sheet)"
                )
            }
        }
    }

    func testPlacementUsesVisibleAreaNegativeOriginsAndShrinksInsetsNotPet() throws {
        XCTAssertEqual(FloatingPetPlacement.size, CGSize(width: 96, height: 104))
        XCTAssertEqual(FloatingPetPlacement.frame(in: CGRect(x: 0, y: 40, width: 1000, height: 760)),
                       CGRect(x: 880, y: 64, width: 96, height: 104))
        XCTAssertEqual(FloatingPetPlacement.frame(in: CGRect(x: -1200, y: -800, width: 1200, height: 800)),
                       CGRect(x: -120, y: -776, width: 96, height: 104))
        let exact = CGRect(x: -96, y: -104, width: 96, height: 104)
        XCTAssertEqual(FloatingPetPlacement.frame(in: exact), exact)
        let tight = CGRect(x: -100, y: -110, width: 100, height: 110)
        XCTAssertEqual(FloatingPetPlacement.frame(in: tight),
                       CGRect(x: -100, y: -104, width: 96, height: 104))
        XCTAssertTrue(tight.contains(try XCTUnwrap(FloatingPetPlacement.frame(in: tight))))
    }

    func testPlacementRejectsTooSmallNegativeAndNonFiniteAreas() {
        let invalid: [CGRect] = [
            CGRect(x: 0, y: 0, width: 95, height: 104),
            CGRect(x: 0, y: 0, width: 96, height: 103),
            CGRect(x: 0, y: 0, width: 0, height: 104),
            CGRect(x: 0, y: 0, width: -200, height: 104),
            CGRect(x: 0, y: 0, width: 96, height: -200),
            CGRect(x: CGFloat.nan, y: 0, width: 96, height: 104),
            CGRect(x: 0, y: CGFloat.infinity, width: 96, height: 104),
            CGRect(x: 0, y: 0, width: CGFloat.nan, height: 104),
            CGRect(x: 0, y: 0, width: 96, height: CGFloat.infinity),
            .null, .infinite
        ]
        for area in invalid {
            XCTAssertNil(FloatingPetPlacement.frame(in: area), "\(area)")
        }
    }

    func testDisplayChoiceRetainedThenPointerThenMainThenFirst() {
        let first = FloatingPetC1Harness.display(1, x: 0)
        let second = FloatingPetC1Harness.display(2, x: -1000)
        let displays = [first, second]
        func chosen(_ retained: CGDirectDisplayID?, _ pointer: CGPoint?, _ main: CGDirectDisplayID?) -> CGDirectDisplayID? {
            FloatingPetPlacement.target(displays: displays, retained: retained, pointer: pointer, main: main)?.displayID
        }
        XCTAssertEqual(chosen(1, CGPoint(x: -500, y: 100), 2), 1)
        XCTAssertEqual(chosen(nil, CGPoint(x: -500, y: 100), 1), 2)
        XCTAssertEqual(chosen(nil, CGPoint(x: 5000, y: 100), 2), 2)
        XCTAssertEqual(chosen(nil, nil, 99), 1)
        XCTAssertEqual(chosen(99, nil, nil), 1)
        XCTAssertEqual(chosen(nil, CGPoint(x: CGFloat.nan, y: 100), 2), 2)
        // Documented closed edges: the first display wins on a shared edge.
        XCTAssertEqual(chosen(nil, CGPoint(x: 0, y: 800), 2), 1)
    }

    func testDisplayChoiceSkipsAreasThatCannotHoldTheFixedPet() {
        let tiny = FloatingPetDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                                      visibleFrame: CGRect(x: 0, y: 0, width: 95, height: 103))
        let usable = FloatingPetC1Harness.display(2, x: -1000)
        XCTAssertEqual(FloatingPetPlacement.target(
            displays: [tiny, usable], retained: 1, pointer: CGPoint(x: 100, y: 100), main: 1
        )?.displayID, 2)
        XCTAssertNil(FloatingPetPlacement.target(displays: [tiny], retained: 1, pointer: nil, main: 1))
        XCTAssertNil(FloatingPetPlacement.target(displays: [], retained: nil, pointer: nil, main: nil))
    }

    @MainActor
    func testOffByDefaultNeverDemandsSheetCreatesSurfaceOrStartsObservers() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        XCTAssertFalse(coordinator.isEnabled)
        XCTAssertFalse(pets.floatingSheetDemand)
        XCTAssertNil(pets.sheet)
        harness.activityChanges.send(())
        harness.screenChanged()
        coordinator.setEnabled(false)
        try await drain()
        assertHidden(coordinator, harness)
        XCTAssertTrue(harness.surfaces.isEmpty)
        XCTAssertTrue(harness.tickerIntervals.isEmpty)
        XCTAssertTrue(harness.presentationDates.isEmpty)
        XCTAssertEqual(harness.screenReads, 0)
        XCTAssertEqual(harness.pointerReads, 0)
        XCTAssertTrue(harness.defaults.writes.isEmpty)
    }

    @MainActor
    func testPersistedEnableSharesSelectedSheetIndependentlyOfHeaderToggle() async throws {
        let pets = try await pets(library())
        pets.setPopoverVisible(true)
        let harness = FloatingPetC1Harness()
        harness.defaults.values[FloatingPetPreference.enabledKey] = true
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        try await waitUntil { coordinator.isShowing }
        XCTAssertTrue(pets.floatingSheetDemand)
        XCTAssertNil(pets.displaySheet, "Header remains hidden")
        XCTAssertTrue(coordinator.content.sheet?.image === pets.sheet?.image)
        XCTAssertTrue(pets.floatingSheet?.image === pets.sheet?.image)
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(harness.tickerIntervals, [5])
        XCTAssertEqual(harness.activitySubscriptions, 1)
        XCTAssertTrue(harness.defaults.writes.isEmpty, "Startup only loads the saved choice")
        pets.setShowsPet(true)
        try await waitUntil { pets.library.showsPet && pets.displaySheet != nil }
        XCTAssertTrue(pets.displaySheet?.image === coordinator.content.sheet?.image)
        XCTAssertEqual(harness.surfaces.count, 1, "No separate sheet/panel for the header")
        coordinator.setEnabled(false)
        try await waitUntil { !coordinator.isShowing }
        assertHidden(coordinator, harness)
        XCTAssertFalse(pets.floatingSheetDemand)
        XCTAssertNotNil(pets.displaySheet, "Disabling the desktop must not hide the header")
        XCTAssertNotNil(pets.library.selectedID, "Disabling must not deselect the pet")
    }

    @MainActor
    func testMissing3DResourcesLeaveBoth2DPetsAndTheirSettingsIntact() async throws {
        let store = try await library()
        _ = try await store.setShowsPet(true)
        let pets = try await pets(store)
        pets.setPopoverVisible(true)
        let h = FloatingPetC1Harness()
        h.defaults.values[FloatingPetPreference.enabledKey] = true
        let desktop = h.coordinator(pets)
        let cat = Pet3DCoordinator(environment: Pet3DEnvironment(
            loadResources: { .failure(.resourcesMissing) },
            makeSurface: { _, _ in
                XCTFail("Missing files must be reported before making a surface")
                return .failure(.noDisplay)
            },
            reduceMotion: { false },
            workspaceCenter: NotificationCenter(),
            schedule: { _, action in Pet3DManualTimeout(action) }
        ))
        defer { cat.shutdown(); desktop.shutdown(); pets.shutdown() }

        try await waitUntil { desktop.isShowing && pets.displaySheet != nil }
        let originalImage = try XCTUnwrap(pets.displaySheet?.image)
        let originalLibrary = pets.library
        let originalFrame = desktop.surfaceFrame
        let surface = try XCTUnwrap(h.surfaces.first)
        XCTAssertEqual(cat.state, .hidden, "Enabling either 2D pet must not request the 3D cat")

        cat.setShown(true)
        try await waitUntil { cat.state == .failed(.resourcesMissing) }
        XCTAssertFalse(cat.state.isRequested)
        XCTAssertTrue(desktop.isShowing)
        XCTAssertEqual(desktop.surfaceFrame, originalFrame)
        XCTAssertEqual(surface.closeCount, 0)
        XCTAssertEqual(h.surfaces.count, 1)
        XCTAssertTrue(pets.displaySheet?.image === originalImage)
        XCTAssertTrue(desktop.content.sheet?.image === originalImage)
        XCTAssertEqual(pets.library, originalLibrary)
        XCTAssertTrue(h.defaults.writes.isEmpty)
    }

    @MainActor
    func testEnabledWithoutSelectionHasNoSurfaceClockOrActivityObserverUntilSelection() async throws {
        let store = try await library(selected: false)
        let pets = try await pets(store)
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await drain()
        assertHidden(coordinator, harness)
        XCTAssertTrue(pets.floatingSheetDemand)
        XCTAssertEqual(harness.screenReads, 0)
        harness.screenChanged()
        harness.activityChanges.send(())
        try await drain()
        XCTAssertEqual(harness.screenReads, 0)
        pets.select(try XCTUnwrap(pets.library.pets.first).id)
        try await waitUntil { coordinator.isShowing }
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(harness.activeTicks.count, 1)
        pets.select(nil)
        try await waitUntil { !coordinator.isShowing && pets.sheet == nil }
        assertHidden(coordinator, harness)
    }

    @MainActor
    func testUndecodableSelectionNeverCreatesSurfaceOrStartsClock() async throws {
        let pets = try await pets(library(damaged: true))
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { pets.sheetError != nil }
        try await drain()
        assertHidden(coordinator, harness)
        XCTAssertNotNil(pets.library.selectedID)
        XCTAssertTrue(harness.surfaces.isEmpty)
        XCTAssertTrue(harness.tickerIntervals.isEmpty)
        XCTAssertEqual(harness.screenReads, 0)
    }

    @MainActor
    func testScreenNotificationsAloneRecoverAfterNoUsableDisplay() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.displays = []
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { pets.floatingSheet != nil && harness.screenReads > 0 }
        try await drain()
        assertHidden(coordinator, harness)
        let sheetImage = try XCTUnwrap(pets.floatingSheet).image
        let reads = harness.screenReads
        harness.activityChanges.send(())
        try await drain()
        XCTAssertEqual(harness.screenReads, reads, "Activity is not observed while hidden")
        XCTAssertTrue(harness.presentationDates.isEmpty)
        XCTAssertTrue(harness.tickerIntervals.isEmpty)
        // No pet mutation or activity update: only the display notification
        // can recover this enabled coordinator's existing decoded sheet.
        harness.displays = [FloatingPetC1Harness.display(2, x: -1000)]
        harness.mainID = 2
        harness.screenChanged()
        try await waitUntil { coordinator.isShowing }
        XCTAssertTrue(coordinator.content.sheet?.image === sheetImage)
        XCTAssertEqual(coordinator.retainedDisplayID, 2)
        XCTAssertEqual(coordinator.surfaceFrame, CGRect(x: -120, y: 24, width: 96, height: 104))
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(harness.tickerIntervals, [FloatingPetClock.tickInterval])
        XCTAssertEqual(harness.activeTicks.count, 1)
        XCTAssertEqual(harness.activitySubscriptions, 1)
        XCTAssertEqual(harness.notificationCenter.screenObserverCount, 1)
        harness.displays = []
        harness.screenChanged()
        try await waitUntil { !coordinator.isShowing }
        assertHidden(coordinator, harness)
        let calls = harness.presentationDates.count
        harness.activityChanges.send(())
        harness.deliverOldTicks()
        try await drain()
        XCTAssertEqual(harness.presentationDates.count, calls, "Hidden activity and old ticks are inactive")
        XCTAssertEqual(harness.tickerIntervals.count, 1)
        // Recover a second time after losing a previously shown display.
        harness.displays = [FloatingPetC1Harness.display(3, x: 0)]
        harness.mainID = 3
        harness.screenChanged()
        try await waitUntil { coordinator.isShowing }
        XCTAssertEqual(coordinator.retainedDisplayID, 3)
        XCTAssertTrue(coordinator.content.sheet?.image === sheetImage)
        XCTAssertEqual(harness.surfaces.count, 2)
        XCTAssertEqual(harness.tickerIntervals.count, 2)
        XCTAssertEqual(harness.activeTicks.count, 1)
        XCTAssertEqual(harness.activitySubscriptions, 1)
        XCTAssertEqual(harness.notificationCenter.screenObserverCount, 1, "No duplicate screen observation")
    }

    @MainActor
    func testClosedPopoverActivityUsesInjectedClockAndUpdatesWithoutNewSurface() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        XCTAssertFalse(pets.popoverVisible)
        XCTAssertEqual(coordinator.content.state, .running, "Working remains visible without opening the popover")
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
        XCTAssertEqual(harness.presentationDates.last, FloatingPetC1Harness.epoch)
        harness.time = harness.time.addingTimeInterval(121)
        harness.tick()
        XCTAssertEqual(coordinator.content.state, .waiting, "Staleness changes with no new snapshot")
        harness.generatedAt = harness.time
        harness.frame = PetActivityFrame(
            sessions: [PetSessionActivityMarks(rootOpening: harness.time, latestEvent: harness.time)],
            ingestionPaused: false
        )
        harness.activityChanges.send(())
        try await drain()
        XCTAssertEqual(coordinator.content.state, .idle, "A factual opening alone is not a live wave")
        XCTAssertEqual(PetActivityResolver.resolve(
            frame: harness.frame, generatedAt: harness.generatedAt,
            pollIntervalSeconds: harness.pollInterval, now: harness.time
        ).state, .waving)
        harness.pollInterval = 1000 // Keep snapshot fresh while testing the 600-second expiry.
        harness.time = harness.time.addingTimeInterval(600)
        harness.tick()
        XCTAssertEqual(coordinator.content.state, .idle)
        harness.frame.ingestionPaused = true
        harness.activityChanges.send(())
        try await waitUntil { coordinator.content.state == .failed }
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(harness.tickerIntervals, [FloatingPetClock.tickInterval])
    }

    @MainActor
    func testPopoverOpeningAndClosingPreserveEligibleSurfaceAndClock() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let first = try XCTUnwrap(harness.surfaces.first)
        let sheetImage = try XCTUnwrap(coordinator.content.sheet).image
        let originalFrame = coordinator.surfaceFrame
        let tickIDs = Set(harness.activeTicks.keys)
        XCTAssertEqual(tickIDs.count, 1)
        pets.setPopoverVisible(true)
        try await drain()
        XCTAssertTrue(pets.popoverVisible)
        XCTAssertTrue(coordinator.isShowing)
        XCTAssertTrue(coordinator.isEnabled)
        XCTAssertTrue(pets.floatingSheetDemand)
        XCTAssertTrue(coordinator.content.sheet?.image === sheetImage)
        XCTAssertEqual(coordinator.surfaceFrame, originalFrame)
        XCTAssertTrue(harness.surfaces.last === first)
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(first.closeCount, 0)
        XCTAssertEqual(Set(harness.activeTicks.keys), tickIDs)
        XCTAssertEqual(harness.tickerIntervals, [FloatingPetClock.tickInterval])
        XCTAssertEqual(harness.activitySubscriptions, 1)
        // Both activity subscriptions and the original clock remain live
        // while the popover is open.
        harness.frame.ingestionPaused = true
        harness.activityChanges.send(())
        try await waitUntil { coordinator.content.state == .failed }
        harness.frame.ingestionPaused = false
        harness.time = harness.time.addingTimeInterval(121)
        harness.tick()
        XCTAssertEqual(coordinator.content.state, .waiting)
        pets.setPopoverVisible(false)
        try await drain()
        XCTAssertFalse(pets.popoverVisible)
        XCTAssertTrue(coordinator.isShowing)
        XCTAssertEqual(coordinator.content.state, .waiting)
        XCTAssertTrue(coordinator.content.sheet?.image === sheetImage)
        XCTAssertEqual(coordinator.surfaceFrame, originalFrame)
        XCTAssertTrue(harness.surfaces.last === first)
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(first.closeCount, 0)
        XCTAssertEqual(Set(harness.activeTicks.keys), tickIDs)
        XCTAssertEqual(harness.tickerIntervals, [FloatingPetClock.tickInterval])
        XCTAssertEqual(harness.activitySubscriptions, 1)
        XCTAssertEqual(harness.pointerReads, 2, "Only initial display choice and alpha probe read the pointer")
    }

    @MainActor
    func testScreenResizeRearrangeAndDisconnectRetainOneSurfaceAndIgnoreMovedPointer() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.displays = [
            FloatingPetC1Harness.display(1, x: 0),
            FloatingPetC1Harness.display(2, x: -1000)
        ]
        harness.pointer = CGPoint(x: -500, y: 100)
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        XCTAssertEqual(coordinator.retainedDisplayID, 2)
        XCTAssertEqual(coordinator.surfaceFrame, CGRect(x: -120, y: 24, width: 96, height: 104))
        harness.pointer = CGPoint(x: 100, y: 100)
        harness.displays[1] = FloatingPetDisplay(
            id: 2, frame: CGRect(x: -1600, y: -900, width: 1400, height: 900),
            visibleFrame: CGRect(x: -1600, y: -880, width: 1400, height: 850)
        )
        harness.screenChanged()
        try await waitUntil {
            coordinator.surfaceFrame == CGRect(x: -320, y: -856, width: 96, height: 104)
        }
        XCTAssertEqual(coordinator.retainedDisplayID, 2)
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(harness.surfaces[0].frames.count, 2)
        harness.displays = [
            FloatingPetC1Harness.display(1, x: 0),
            FloatingPetC1Harness.display(3, x: 1000)
        ]
        harness.pointer = CGPoint(x: 1500, y: 100)
        harness.screenChanged()
        try await waitUntil { coordinator.retainedDisplayID == 1 }
        XCTAssertEqual(coordinator.surfaceFrame, CGRect(x: 880, y: 24, width: 96, height: 104))
        XCTAssertEqual(harness.pointerReads, 2, "Disconnect uses main; only the initial alpha probe adds a read")
        XCTAssertEqual(harness.surfaces.count, 1)
        harness.mainID = nil
        harness.displays.removeFirst()
        harness.screenChanged()
        try await waitUntil { coordinator.retainedDisplayID == 3 }
        harness.displays = []
        harness.screenChanged()
        try await waitUntil { !coordinator.isShowing }
        assertHidden(coordinator, harness)
        XCTAssertEqual(harness.surfaces.count, 1)
    }

    @MainActor
    func testDisableReenableIsIdempotentDropsDemandAndChoosesPointerAfresh() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.displays.append(FloatingPetC1Harness.display(2, x: -1000))
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setEnabled(true)
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(harness.defaults.writes.count, 1)
        coordinator.setEnabled(false)
        try await waitUntil { pets.sheet == nil }
        coordinator.setEnabled(false)
        assertHidden(coordinator, harness)
        XCTAssertFalse(pets.floatingSheetDemand)
        XCTAssertNil(coordinator.retainedDisplayID)
        XCTAssertEqual(harness.defaults.writes.count, 2)
        let reads = harness.screenReads
        let calls = harness.presentationDates.count
        harness.screenChanged()
        harness.activityChanges.send(())
        harness.deliverOldTicks()
        try await drain()
        assertHidden(coordinator, harness)
        XCTAssertEqual(harness.screenReads, reads)
        XCTAssertEqual(harness.presentationDates.count, calls)
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(harness.tickerIntervals.count, 1)
        harness.pointer = CGPoint(x: -500, y: 100)
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        XCTAssertEqual(coordinator.retainedDisplayID, 2)
        XCTAssertEqual(harness.pointerReads, 4, "Each enable chooses a display and starts an alpha probe")
        XCTAssertEqual(harness.surfaces.count, 2)
        XCTAssertEqual(harness.activeTicks.count, 1)
    }

    @MainActor
    func testShutdownWithPendingSelectionIgnoresLateCallbacksAndPreservesPreference() async throws {
        let store = try await library()
        let second = try await store.publish(
            FloatingPetC1Fixture.package(name: "Synthetic second pet"), source: .localArchive,
            usageConfirmedAt: FloatingPetC1Harness.epoch, select: false
        )
        let pets = try await pets(store)
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let oldSelection = pets.library.selectedID
        pets.select(second.id) // Queued store mutation: no actor turn has occurred yet.
        XCTAssertEqual(pets.library.selectedID, oldSelection)
        coordinator.shutdown() // AppDelegate's required order: floating, then pet.
        pets.shutdown()
        coordinator.shutdown()
        assertHidden(coordinator, harness)
        XCTAssertTrue(coordinator.isShutDown)
        XCTAssertTrue(coordinator.isEnabled, "Shutdown must not overwrite the saved enable choice")
        XCTAssertFalse(pets.floatingSheetDemand)
        XCTAssertNil(coordinator.retainedDisplayID)
        let calls = harness.presentationDates.count
        let reads = harness.screenReads
        let writes = harness.defaults.writes.count
        harness.deliverOldTicks()
        harness.activityChanges.send(())
        harness.screenChanged()
        coordinator.setEnabled(false)
        try await waitUntil { pets.library.selectedID == second.id }
        try await drain()
        assertHidden(coordinator, harness)
        XCTAssertNil(pets.sheet, "Pending selection must not resurrect a no-demand sheet")
        XCTAssertEqual(harness.presentationDates.count, calls)
        XCTAssertEqual(harness.screenReads, reads)
        XCTAssertEqual(harness.defaults.writes.count, writes)
        XCTAssertTrue(FloatingPetPreference.loadEnabled(defaults: harness.defaults))
        XCTAssertEqual(harness.surfaces.count, 1)
    }

    func testCompanionPreferencesDefaultAndRejectMalformedValuesWithoutRepair() {
        let defaults = FloatingPetC1Defaults()
        XCTAssertEqual(FloatingPetPreference.loadSize(defaults: defaults), .medium)
        XCTAssertFalse(FloatingPetPreference.loadRoams(defaults: defaults))
        XCTAssertNil(FloatingPetPreference.loadPlacement(defaults: defaults))
        for invalid in [NSNumber(value: 0), NSNumber(value: 1), "true", Data([1]), [true]] as [Any] {
            defaults.values[FloatingPetPreference.roamsKey] = invalid
            XCTAssertFalse(FloatingPetPreference.loadRoams(defaults: defaults))
        }
        for invalid in ["XL", "extraLarge", "unknown", 1, true] as [Any] {
            defaults.values[FloatingPetPreference.sizeKey] = invalid
            XCTAssertEqual(FloatingPetPreference.loadSize(defaults: defaults), .medium)
        }
        let valid: [String: Any] = ["displayID": NSNumber(value: 2), "anchorX": 0.25, "anchorY": 0.75]
        var invalidPlacements: [[String: Any]] = [[:], valid.merging(["extra": 1]) { _, new in new }]
        for field in valid.keys {
            var missing = valid
            missing[field] = nil
            invalidPlacements.append(missing)
            for invalid in [true, "0.5", Double.nan, Double.infinity] as [Any] {
                var changed = valid
                changed[field] = invalid
                invalidPlacements.append(changed)
            }
        }
        for invalid in [-1.0, 1.5, Double(UInt32.max) + 1] {
            var changed = valid
            changed["displayID"] = invalid
            invalidPlacements.append(changed)
        }
        for field in ["anchorX", "anchorY"] {
            for invalid in [-0.01, 1.01] {
                var changed = valid
                changed[field] = invalid
                invalidPlacements.append(changed)
            }
        }
        for invalid in invalidPlacements {
            defaults.values[FloatingPetPreference.placementKey] = invalid
            XCTAssertNil(FloatingPetPreference.loadPlacement(defaults: defaults), "\(invalid)")
        }
        XCTAssertTrue(defaults.writes.isEmpty, "Malformed preferences must not be repaired on load")
    }

    func testCompanionPreferenceRoundTripsOnlySettingsAndOneNormalizedPlacement() throws {
        let defaults = FloatingPetC1Defaults()
        for size in FloatingPetSize.allCases {
            FloatingPetPreference.saveSize(size, defaults: defaults)
            XCTAssertEqual(FloatingPetPreference.loadSize(defaults: defaults), size)
            XCTAssertEqual(size.points.width / size.points.height, 12.0 / 13.0, accuracy: 0.000001)
        }
        FloatingPetPreference.saveRoams(true, defaults: defaults)
        XCTAssertTrue(FloatingPetPreference.loadRoams(defaults: defaults))
        let anchor = try XCTUnwrap(FloatingPetAnchor(x: 0, y: 1))
        for id in [CGDirectDisplayID(0), CGDirectDisplayID(UInt32.max)] {
            let saved = FloatingPetSavedPlacement(displayID: id, anchor: anchor)
            FloatingPetPreference.savePlacement(saved, defaults: defaults)
            XCTAssertEqual(FloatingPetPreference.loadPlacement(defaults: defaults), saved)
            let stored = try XCTUnwrap(defaults.values[FloatingPetPreference.placementKey] as? [String: Any])
            XCTAssertEqual(Set(stored.keys), Set(["displayID", "anchorX", "anchorY"]))
        }
        FloatingPetPreference.savePlacement(
            FloatingPetSavedPlacement(displayID: nil, anchor: anchor), defaults: defaults
        )
        XCTAssertNil(FloatingPetPreference.loadPlacement(defaults: defaults), "Unnumbered displays are session-only")
        FloatingPetPreference.savePlacement(nil, defaults: defaults)
        XCTAssertNil(FloatingPetPreference.loadPlacement(defaults: defaults))
        XCTAssertEqual(Set(defaults.writes.map(\.key)), Set([
            FloatingPetPreference.sizeKey,
            FloatingPetPreference.roamsKey, FloatingPetPreference.placementKey
        ]), "No activity, pixels or transient roaming offset is persisted")
    }

    func testNormalizedPlacementRoundTripsAllSizesOnNegativeDisplayAndClampsDrag() throws {
        let area = CGRect(x: -1600, y: -900, width: 1400, height: 850)
        for size in FloatingPetSize.allCases {
            for x in [CGFloat(0), 0.25, 1] {
                for y in [CGFloat(0), 0.75, 1] {
                    let anchor = try XCTUnwrap(FloatingPetAnchor(x: x, y: y))
                    let frame = try XCTUnwrap(FloatingPetPlacement.frame(in: area, size: size.points, anchor: anchor))
                    XCTAssertTrue(area.contains(frame))
                    XCTAssertEqual(FloatingPetPlacement.anchor(of: frame, in: area), anchor)
                }
            }
            XCTAssertEqual(
                FloatingPetPlacement.clamp(CGRect(x: -5000, y: 5000, width: size.points.width,
                                                  height: size.points.height), into: area),
                CGRect(x: area.minX, y: area.maxY - size.points.height,
                       width: size.points.width, height: size.points.height)
            )
            let exact = CGRect(origin: area.origin, size: size.points)
            XCTAssertEqual(FloatingPetPlacement.anchor(of: exact, in: exact),
                           FloatingPetAnchor(x: 0.5, y: 0.5))
        }
        XCTAssertNil(FloatingPetAnchor(x: .nan, y: 0))
        XCTAssertNil(FloatingPetAnchor(x: 0, y: .infinity))
        let display = FloatingPetDisplay(id: 2, frame: area, visibleFrame: area)
        let start = try XCTUnwrap(FloatingPetPlacement.frame(in: area))
        XCTAssertNil(FloatingPetPlacement.dragged(
            startFrame: start, startPointer: start.origin, pointer: CGPoint(x: CGFloat.nan, y: 0),
            displays: [display], current: display
        ))
    }

    func testRoamRangeTargetsStayHorizontalBoundedAndAvoidUnusableGeometry() throws {
        let area = CGRect(x: -1000, y: -800, width: 1000, height: 800)
        let home = try XCTUnwrap(FloatingPetPlacement.frame(in: area))
        let range = FloatingPetRoamState.offsetRange(home: home, visibleFrame: area, halfRange: 120)
        XCTAssertEqual(range, -120...24)
        for choice in [-1000.0, 0, 0.25, 0.5, 1, 1000, .nan, .infinity] {
            let target = try XCTUnwrap(FloatingPetRoamState.target(
                from: 0, in: range, minimumWalk: 24,
                random: { $0.lowerBound + choice * ($0.upperBound - $0.lowerBound) }
            ))
            XCTAssertTrue(range.contains(target))
            XCTAssertGreaterThanOrEqual(abs(target), 24)
            let frame = home.offsetBy(dx: target, dy: 0)
            XCTAssertTrue(area.contains(frame))
            XCTAssertEqual(frame.minY, home.minY)
        }
        XCTAssertNil(FloatingPetRoamState.target(from: 0, in: -10...10, minimumWalk: 24, random: { $0.lowerBound }))
        XCTAssertEqual(FloatingPetRoamState.target(from: 0, in: 0...24, minimumWalk: 24, random: { $0.lowerBound }), 24)
        XCTAssertEqual(FloatingPetRoamState.offsetRange(home: home, visibleFrame: area, halfRange: .nan), 0...0)
        XCTAssertEqual(FloatingPetRoamState.offsetRange(home: home, visibleFrame: .null, halfRange: 120), 0...0)
        XCTAssertEqual(FloatingPetRoamState.offsetRange(
            home: home.offsetBy(dx: 2000, dy: 0), visibleFrame: area, halfRange: 120
        ), 0...0)
    }

    func testRoamStepsRestPauseNoCatchUpLateTickBackwardClockAndReset() {
        var roam = FloatingPetRoamState()
        let configuration = FloatingPetC1Harness.roaming
        var time = FloatingPetC1Harness.epoch
        func step(_ seconds: TimeInterval) {
            time = time.addingTimeInterval(seconds)
            roam.step(now: time, range: -80...24, configuration: configuration, random: { $0.lowerBound })
        }
        step(0)
        XCTAssertEqual(roam.offset, 0)
        XCTAssertNil(roam.locomotion)
        step(1)
        XCTAssertEqual(roam.offset, 0, "Choosing a walk is not locomotion")
        XCTAssertNil(roam.locomotion)
        step(0.1)
        XCTAssertEqual(roam.offset, -2, accuracy: 0.00001)
        XCTAssertEqual(roam.locomotion, .left)
        let paused = roam.offset
        roam.pause()
        XCTAssertNil(roam.locomotion)
        XCTAssertNil(roam.lastStep)
        step(1000)
        XCTAssertEqual(roam.offset, paused, "First resumed tick must not catch up")
        XCTAssertNil(roam.locomotion)
        step(86400)
        XCTAssertEqual(roam.offset, paused - 4, accuracy: 0.00001, "Late ticks use at most maximumStep")
        let beforeBackwardTime = roam.offset
        step(-10)
        XCTAssertEqual(roam.offset, beforeBackwardTime)
        XCTAssertNil(roam.locomotion, "No directional row for a zero-distance step")
        for _ in 0..<100 { step(0.2) }
        XCTAssertGreaterThanOrEqual(roam.offset, -80)
        XCTAssertLessThanOrEqual(roam.offset, 24)
        roam.reset()
        XCTAssertEqual(roam, FloatingPetRoamState())
        var immobile = FloatingPetRoamState()
        for second in 0..<10 {
            immobile.step(now: time.addingTimeInterval(Double(second)), range: 0...0,
                          configuration: configuration, random: { $0.lowerBound })
            XCTAssertEqual(immobile.offset, 0)
            XCTAssertNil(immobile.locomotion)
        }
    }

    func testShortestWalkPreferenceValidatesWithoutWritesAndPersistsOnlyItsOwnKey() {
        let key = FloatingPetPreference.minimumWalkDurationKey
        let defaults = FloatingPetC1Defaults()
        XCTAssertEqual(FloatingPetPreference.loadMinimumWalkDuration(defaults: defaults), 3)
        XCTAssertNil(defaults.values[key], "Reading the default must not persist it")
        let invalidValues: [Any] = [1.999, 10.001, Double.nan, Double.infinity, "5", true]
        for invalid in invalidValues {
            defaults.values[key] = invalid
            XCTAssertEqual(FloatingPetPreference.loadMinimumWalkDuration(defaults: defaults), 3, "\(invalid)")
        }
        XCTAssertTrue(defaults.writes.isEmpty, "Malformed stored values are not repaired on load")

        for (requested, expected) in [(1.0, 2.0), (6.0, 6.0), (11.0, 10.0)] {
            FloatingPetPreference.saveMinimumWalkDuration(requested, defaults: defaults)
            let reloaded = FloatingPetC1Defaults(initialValues: defaults.values)
            XCTAssertEqual(FloatingPetPreference.loadMinimumWalkDuration(defaults: reloaded), expected)
        }
        XCTAssertEqual(defaults.writes.map(\.key), [key, key, key])
    }

    @MainActor
    func testShortestWalkSettingAppliesToNextPlanButNotToMovingOrPausedWalk() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.roamConfiguration.speed = 16
        h.roamConfiguration.halfRange = 40
        h.roamConfiguration.speedMultipliers = FloatingPetRoamConfiguration.standard.speedMultipliers
        h.companionCoin = 0.5 // In non-companion mode the unit draw is only used for speed.
        FloatingPetPreference.savePlacement(
            .init(displayID: 1, anchor: try XCTUnwrap(FloatingPetAnchor(x: 0.5, y: 0.5))), defaults: h.defaults
        )
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setRoams(true)
        let writesBefore = h.defaults.writes.count
        let home = try XCTUnwrap(c.homeFrame)
        XCTAssertEqual(c.minimumWalkDuration, 3)
        c.setMinimumWalkDuration(.nan)
        c.setMinimumWalkDuration(3)
        XCTAssertEqual(h.defaults.writes.count, writesBefore)

        companionStep(in: h)
        companionStep(after: 1, in: h)
        let first = c.roam.phase
        XCTAssertEqual(first, .walking(target: -72), "A 40 pt baseline walk is extended to 3 s at 24 pt/s")
        companionStep(after: 0.125, in: h)
        let moving = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(moving.minX, home.minX - 3)
        c.setMinimumWalkDuration(6)

        h.reducesMotion = true
        h.reduceMotionChanges.send(())
        try await waitUntil { !c.isRoaming }
        c.setMinimumWalkDuration(5)
        XCTAssertEqual(c.minimumWalkDuration, 5)
        XCTAssertEqual(FloatingPetPreference.loadMinimumWalkDuration(defaults: h.defaults), 5)
        companionStep(after: 30, in: h)
        XCTAssertEqual(c.surfaceFrame, moving)
        XCTAssertEqual(c.roam.phase, first)

        h.reducesMotion = false
        h.reduceMotionChanges.send(())
        try await waitUntil { c.isRoaming }
        companionStep(in: h)
        XCTAssertEqual(c.surfaceFrame, moving, "Resume must not catch up")
        for _ in 2..<24 { companionStep(after: 0.125, in: h) }
        XCTAssertEqual(c.roam.phase, first)
        companionStep(after: 0.125, in: h)
        XCTAssertEqual(c.surfaceFrame?.minX, home.minX - 72, "The original 3 s walk arrives as planned")
        guard case .resting = c.roam.phase else { return XCTFail("First walk did not finish") }
        XCTAssertEqual(h.randomRanges.filter { $0 == 0...1 }.count, 1)

        companionStep(after: 1, in: h)
        XCTAssertEqual(c.roam.phase, .walking(target: 48), "The next walk extends to 5 s at 24 pt/s")
        for _ in 1..<40 { companionStep(after: 0.125, in: h) }
        XCTAssertEqual(c.roam.phase, .walking(target: 48))
        companionStep(after: 0.125, in: h)
        XCTAssertEqual(c.surfaceFrame?.minX, home.minX + 48)
        guard case .resting = c.roam.phase else { return XCTFail("Next walk did not finish") }
        XCTAssertEqual(h.randomRanges.filter { $0 == 0...1 }.count, 2)
        XCTAssertEqual(h.defaults.writes.dropFirst(writesBefore).map(\.key), [
            FloatingPetPreference.minimumWalkDurationKey, FloatingPetPreference.minimumWalkDurationKey
        ])
    }

    func testVariableRoamSpeedUsesEqualDrawBinsAndPreservesBaselineMovingTime() {
        var config = FloatingPetRoamConfiguration.standard
        config.initialPause = 0...0
        config.maximumStep = 0.25
        let range = -config.roamingHalfRange...config.roamingHalfRange
        let start = FloatingPetC1Harness.epoch
        let bins: [(Double, CGFloat)] = [
            (0, 1), ((1.0 / 3).nextDown, 1), (1.0 / 3, 1.5),
            ((2.0 / 3).nextDown, 1.5), (2.0 / 3, 2), (1, 2)
        ]
        for (draw, multiplier) in bins {
            var roam = FloatingPetRoamState()
            var speedDraws = 0
            func step(_ seconds: TimeInterval) {
                roam.step(now: start.addingTimeInterval(seconds), range: range, configuration: config) {
                    if $0 == 0...1 {
                        speedDraws += 1
                        return draw
                    }
                    return $0 == 0...192 ? 56 : $0.lowerBound // Baseline destination -64 pt.
                }
            }
            step(0)
            step(0)
            XCTAssertEqual(roam.phase, .walking(target: -64 * multiplier))
            XCTAssertEqual(roam.offset, 0, "Planning never moves the panel")
            step(0.25)
            XCTAssertEqual(roam.offset, -4 * multiplier)
            roam.pause()
            step(100)
            XCTAssertEqual(roam.offset, -4 * multiplier, "First resumed tick moves zero")
            step(200)
            XCTAssertEqual(roam.offset, -8 * multiplier, "Late tick counts as only 0.25 s of movement")
            for tick in 1...13 { step(200 + Double(tick) / 4) }
            XCTAssertEqual(roam.phase, .walking(target: -64 * multiplier), "Not done at 3.75 moving seconds")
            XCTAssertEqual(roam.offset, -60 * multiplier)
            step(203.5)
            XCTAssertEqual(roam.offset, -64 * multiplier, "Each multiplier arrives at 4 moving seconds")
            guard case .resting = roam.phase else { return XCTFail("Walk did not finish") }
            XCTAssertEqual(speedDraws, 1, "The multiplier is not sampled again at a late tick or resume")
        }
    }

    func testVariableRoamPrefersFeasibleRaysThenDiscreteSpeedsWithoutShorteningWalk() {
        let start = FloatingPetC1Harness.epoch
        let diagonal = 72 / CGFloat(2).squareRoot()
        let cases: [(
            name: String, left: CGFloat, right: CGFloat, up: CGFloat, angle: Double, distanceDraw: Double?,
            minimum: TimeInterval, duration: TimeInterval, multiplier: CGFloat, target: CGPoint?
        )] = [
            ("opposite corner ray at 1.5×", 82, 0, 62, 7 * .pi / 4, nil, 3, 3, 1.5,
             CGPoint(x: -diagonal, y: diagonal)),
            ("narrow horizontal fallback at 1×", 0, 70, 4, .pi / 2, nil, 3, 3, 1, CGPoint(x: 48, y: 0)),
            ("opposite ray fits 2× for the full 4 s baseline", 150, 70, 60, 0, 64, 3, 4, 2, CGPoint(x: -128, y: 0)),
            ("1× keeps the 5 s baseline at an edge", 0, 100, 4, 0, 80, 3, 5, 1, CGPoint(x: 80, y: 0)),
            ("vertical-only screen fits exactly 10 s at 1×", 0, 0, 160, .pi / 2, nil, 10, 10, 1,
             CGPoint(x: 0, y: 160)),
            ("old 24 pt walk would fit but 3 s at baseline would not", 0, 47, 4, .pi / 2, nil, 3, 3, 1, nil)
        ]
        for fixture in cases {
            var config = FloatingPetRoamConfiguration.standard
            config.initialPause = 0...0
            config.maximumStep = 0.125
            config.minimumWalkDuration = fixture.minimum
            let area = CGRect(x: -300, y: -200, width: 48 + fixture.left + fixture.right, height: 48 + fixture.up)
            let home = CGRect(x: area.minX + fixture.left, y: area.minY, width: 48, height: 48)
            let range = FloatingPetRoamState.offsetRange(home: home, visibleFrame: area, halfRange: config.roamingHalfRange)
            let vertical = FloatingPetRoamState.verticalOffsetRange(
                home: home, visibleFrame: area, halfRange: config.roamingVerticalHalfRange
            )
            var roam = FloatingPetRoamState()
            var speedDraws = 0
            func step(_ seconds: TimeInterval) {
                roam.step(now: start.addingTimeInterval(seconds), range: range, verticalRange: vertical,
                          configuration: config) {
                    if $0 == 0...(2 * Double.pi) { return fixture.angle }
                    if $0 == 0...1 { speedDraws += 1; return 1 }
                    return $0.lowerBound == 24 ? (fixture.distanceDraw ?? $0.lowerBound) : $0.lowerBound
                }
            }
            step(0)
            step(0)
            guard let target = fixture.target else {
                guard case .resting = roam.phase else { return XCTFail(fixture.name) }
                for tick in 1...24 { step(Double(tick) / 8) }
                XCTAssertEqual(roam.offset, 0)
                XCTAssertEqual(roam.verticalOffset, 0)
                XCTAssertNil(roam.locomotion)
                XCTAssertEqual(speedDraws, 0, "No viable walk means no speed draw")
                continue
            }
            XCTAssertEqual(roam.walkDuration, fixture.duration, accuracy: 0.000001, fixture.name)
            XCTAssertEqual(roam.walkMultiplier, fixture.multiplier, fixture.name)
            XCTAssertEqual(roam.walkSpeed, 16 * fixture.multiplier, fixture.name)
            let ticks = Int(fixture.duration * 8)
            for tick in 1...ticks {
                step(Double(tick) / 8)
                let panel = home.offsetBy(dx: roam.offset, dy: roam.verticalOffset)
                XCTAssertTrue(area.contains(panel), fixture.name)
                XCTAssertEqual(hypot(roam.offset, roam.verticalOffset), 16 * fixture.multiplier * CGFloat(tick) / 8,
                               accuracy: 0.000001, fixture.name)
                if tick < ticks {
                    guard case .walking = roam.phase else { return XCTFail("Walk ended ahead of plan: \(fixture.name)") }
                }
            }
            XCTAssertEqual(roam.offset, target.x, accuracy: 0.000001, fixture.name)
            XCTAssertEqual(roam.verticalOffset, target.y, accuracy: 0.000001, fixture.name)
            // A rounded diagonal may need one final zero-distance settle tick.
            if case .walking = roam.phase { step(fixture.duration + 0.125) }
            guard case .resting = roam.phase else { return XCTFail("Walk did not finish: \(fixture.name)") }
            XCTAssertEqual(speedDraws, 1)
        }
    }

    func testOpacityMaskUsesThresholdFrameUnionSelectedRowAndSmallestBlock() throws {
        let image = try FloatingPetC1Fixture.atlas(pixels: [
            (0, 0, 40, 20, 27), (0, 5, 120, 140, 255),
            (0, 1, 8, 8, 26), // At the threshold: does not capture.
            (0, 6, 160, 180, 255), // Outside idle's six frames.
            (1, 0, 80, 84, 255) // Not the selected row.
        ])
        let mask = try XCTUnwrap(FloatingPetOpacityMask.make(image: image, row: 0, frameCount: 6, rows: 9))
        XCTAssertEqual(mask.opaqueBlockCount, 2)
        for size in FloatingPetSize.allCases {
            let scale = size.points.width / CGFloat(PetAtlas.cellWidth)
            func local(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * scale, y: (CGFloat(PetAtlas.cellHeight) - y) * scale)
            }
            XCTAssertTrue(mask.contains(local(40.5, 20.5), in: size.points))
            XCTAssertTrue(mask.contains(local(43.5, 23.5), in: size.points), "One visible pixel captures one 4×4 block")
            XCTAssertFalse(mask.contains(local(44.5, 20.5), in: size.points), "No larger bounding rectangle")
            XCTAssertTrue(mask.contains(local(120.5, 140.5), in: size.points), "Later animated frame contributes")
            XCTAssertFalse(mask.contains(local(8.5, 8.5), in: size.points))
            XCTAssertFalse(mask.contains(local(160.5, 180.5), in: size.points))
            XCTAssertFalse(mask.contains(local(80.5, 84.5), in: size.points))
            XCTAssertFalse(mask.contains(local(40.5, 187.5), in: size.points), "AppKit Y must be flipped to atlas Y")
        }
        let blank = try XCTUnwrap(FloatingPetOpacityMask.make(image: image, row: 2, frameCount: 8, rows: 9))
        XCTAssertEqual(blank.opaqueBlockCount, 0)
        XCTAssertFalse(blank.contains(CGPoint(x: 48, y: 52), in: FloatingPetSize.medium.points))
    }

    func testOpacityMaskRejectsInvalidAtlasAndAspectFitMarginsNonFinitePoints() throws {
        let image = try FloatingPetC1Fixture.atlas(pixels: [(0, 0, 40, 20, 255)])
        for (row, count, rows) in [(-1, 6, 9), (9, 6, 9), (0, 0, 9), (0, 9, 9), (0, 6, 11)] {
            XCTAssertNil(FloatingPetOpacityMask.make(image: image, row: row, frameCount: count, rows: rows))
        }
        let cropped = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: 96, height: 104)))
        XCTAssertNil(FloatingPetOpacityMask.make(image: cropped, row: 0, frameCount: 6, rows: 9))
        let mask = try XCTUnwrap(FloatingPetOpacityMask.make(image: image, row: 0, frameCount: 6, rows: 9))
        let wide = CGSize(width: 200, height: 104)
        XCTAssertTrue(mask.contains(CGPoint(x: 52 + 20.5, y: 93.5), in: wide))
        XCTAssertFalse(mask.contains(CGPoint(x: 20.5, y: 93.5), in: wide), "Aspect-fit side margin is transparent")
        for point in [CGPoint(x: -1, y: 0), CGPoint(x: 96, y: 104),
                      CGPoint(x: CGFloat.nan, y: 1), CGPoint(x: 1, y: CGFloat.infinity)] {
            XCTAssertFalse(mask.contains(point, in: FloatingPetSize.medium.points))
        }
        for size in [CGSize.zero, CGSize(width: -1, height: 104), CGSize(width: CGFloat.infinity, height: 104)] {
            XCTAssertFalse(mask.contains(CGPoint(x: 20.5, y: 93.5), in: size))
        }
    }

    @MainActor
    func testShownDefaultsAllowDirectDraggingAndRemainStationaryWithOnlyAlphaProbe() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        XCTAssertFalse(coordinator.roams)
        XCTAssertEqual(coordinator.size, .medium)
        XCTAssertFalse(coordinator.capturesPointer)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertTrue(coordinator.isProbingPointer)
        XCTAssertEqual(harness.activeMotionTicks.count, 1, "After work starts, only the pointer probe remains")
        XCTAssertTrue(harness.surfaces[0].captureChanges.isEmpty)
        let original = coordinator.surfaceFrame
        harness.time = harness.time.addingTimeInterval(1000)
        harness.tick()
        XCTAssertEqual(coordinator.surfaceFrame, original)
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertNil(coordinator.roam.locomotion)
        let frame = try XCTUnwrap(original)
        harness.pointer = CGPoint(x: frame.minX + 1, y: frame.minY + 1)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        XCTAssertFalse(coordinator.capturesPointer, "Default dragging does not capture transparent background")
        harness.pointer = CGPoint(x: frame.midX, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.capturesPointer, "The sprite is draggable without a setting change")
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: harness.pointer))
        coordinator.floatingPetDragEnded(at: harness.pointer)
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertEqual(coordinator.surfaceFrame, original)
        XCTAssertNil(coordinator.savedPlacement, "An unmoved press must not save a position")
        XCTAssertEqual(harness.defaults.writes.map(\.key), [FloatingPetPreference.enabledKey])
    }

    @MainActor
    func testLegacyClickThroughOnCannotDisableAlphaGatedDraggingOrChangeSavedSettings() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        let legacyKey = "floatingPetClickThrough.v1"
        harness.defaults.values = [
            FloatingPetPreference.enabledKey: true,
            legacyKey: true,
            FloatingPetPreference.placementKey: ["displayID": 1, "anchorX": 0.25, "anchorY": 0.75]
        ]
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        try await waitUntil { coordinator.isShowing }
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        XCTAssertTrue(harness.defaults.writes.isEmpty, "Upgrading does not repair/remove the legacy setting")
        XCTAssertTrue(coordinator.isProbingPointer, "Prior ON users must receive direct dragging too")
        harness.pointer = CGPoint(x: frame.minX + 1, y: frame.minY + 1)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        XCTAssertFalse(coordinator.capturesPointer, "Background remains transparent to input")
        harness.pointer = CGPoint(x: frame.midX, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.capturesPointer)
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: harness.pointer))
        let release = CGPoint(x: harness.pointer.x + 40, y: harness.pointer.y - 20)
        coordinator.floatingPetDragMoved(to: release)
        XCTAssertEqual(coordinator.surfaceFrame, frame.offsetBy(dx: 40, dy: -20))
        XCTAssertTrue(harness.defaults.writes.isEmpty, "Position is persisted only at release")
        harness.pointer = release
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: release)
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertEqual(coordinator.homeFrame, frame.offsetBy(dx: 40, dy: -20))
        XCTAssertEqual(FloatingPetPreference.loadPlacement(defaults: harness.defaults), coordinator.savedPlacement)
        XCTAssertEqual(harness.defaults.writes.map(\.key), [FloatingPetPreference.placementKey])
        XCTAssertEqual(harness.defaults.values[legacyKey] as? Bool, true)
        XCTAssertEqual(coordinator.size, .medium)
        XCTAssertFalse(coordinator.roams)
    }

    @MainActor
    func testSavedSizeAndAnchorRestoreOnNegativeDisplayThenSettingsAreIdempotent() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let area = CGRect(x: -1600, y: -900, width: 1400, height: 850)
        harness.displays.append(FloatingPetDisplay(id: 2, frame: area, visibleFrame: area))
        let saved = FloatingPetSavedPlacement(displayID: 2, anchor: try XCTUnwrap(FloatingPetAnchor(x: 0.25, y: 0.75)))
        harness.defaults.values = [
            FloatingPetPreference.enabledKey: true,
            FloatingPetPreference.sizeKey: FloatingPetSize.large.rawValue,
            FloatingPetPreference.placementKey: ["displayID": 2, "anchorX": 0.25, "anchorY": 0.75]
        ]
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        try await waitUntil { coordinator.isShowing }
        XCTAssertEqual(coordinator.savedPlacement, saved)
        XCTAssertEqual(coordinator.retainedDisplayID, 2)
        XCTAssertEqual(coordinator.surfaceFrame, FloatingPetPlacement.frame(in: area, size: .init(width: 120, height: 130),
                                                                          anchor: saved.anchor))
        XCTAssertEqual(harness.pointerReads, 1, "Saved display skips pointer choice; alpha probing still starts")
        XCTAssertTrue(harness.defaults.writes.isEmpty)
        coordinator.setSize(.extraLarge)
        coordinator.setSize(.extraLarge)
        XCTAssertEqual(coordinator.surfaceFrame, FloatingPetPlacement.frame(in: area, size: FloatingPetSize.extraLarge.points,
                                                                          anchor: saved.anchor))
        XCTAssertEqual(FloatingPetPreference.loadSize(defaults: harness.defaults), .extraLarge)
        XCTAssertEqual(coordinator.savedPlacement, saved)
        XCTAssertEqual(harness.surfaces.count, 1)
        XCTAssertEqual(harness.defaults.writes.map(\.key), [FloatingPetPreference.sizeKey])
        XCTAssertTrue(coordinator.isProbingPointer)
        coordinator.resetPosition()
        coordinator.resetPosition()
        XCTAssertNil(FloatingPetPreference.loadPlacement(defaults: harness.defaults))
        XCTAssertEqual(coordinator.surfaceFrame, FloatingPetPlacement.frame(in: area, size: coordinator.size.points))
        XCTAssertEqual(harness.defaults.writes.map(\.key), [
            FloatingPetPreference.sizeKey, FloatingPetPreference.placementKey
        ])
    }

    @MainActor
    func testDragSavesOnlyOnReleaseUsesFinalPointerCrossDisplayAndClamps() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        harness.displays.append(FloatingPetC1Harness.display(2, x: -1000))
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let start = try XCTUnwrap(coordinator.surfaceFrame)
        let pointer = CGPoint(x: start.midX, y: start.midY)
        let writes = harness.defaults.writes.count
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        coordinator.floatingPetDragMoved(to: CGPoint(x: pointer.x + 2, y: pointer.y))
        XCTAssertEqual(coordinator.surfaceFrame, start, "Sub-threshold press must not move or persist")
        coordinator.floatingPetDragEnded(at: CGPoint(x: pointer.x + 2, y: pointer.y))
        XCTAssertNil(coordinator.savedPlacement)
        XCTAssertEqual(harness.defaults.writes.count, writes)
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        coordinator.floatingPetDragMoved(to: CGPoint(x: -500, y: 200))
        XCTAssertTrue(coordinator.isDragging)
        XCTAssertEqual(harness.defaults.writes.count, writes)
        XCTAssertTrue(harness.displays[1].visibleFrame.contains(try XCTUnwrap(coordinator.surfaceFrame)))
        // A final position not delivered as a move is still applied at release.
        let release = CGPoint(x: -2500, y: 2000)
        coordinator.floatingPetDragEnded(at: release)
        let expected = CGRect(x: -1000, y: 696, width: 96, height: 104)
        XCTAssertEqual(coordinator.surfaceFrame, expected)
        XCTAssertEqual(coordinator.homeFrame, expected)
        XCTAssertEqual(coordinator.retainedDisplayID, 2)
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertEqual(coordinator.savedPlacement?.anchor, FloatingPetAnchor(x: 0, y: 1))
        XCTAssertEqual(FloatingPetPreference.loadPlacement(defaults: harness.defaults), coordinator.savedPlacement)
        XCTAssertEqual(harness.defaults.writes.count, writes + 1)
        XCTAssertEqual(harness.defaults.writes.last?.key, FloatingPetPreference.placementKey)
        coordinator.floatingPetDragEnded(at: release)
        XCTAssertEqual(harness.defaults.writes.count, writes + 1, "Duplicate release must not write")
    }

    @MainActor
    func testDisplayChangeCancelsDragAndDisconnectedSavedDisplayRestoresWithoutWrites() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let savedArea = CGRect(x: -1400, y: -900, width: 1400, height: 850)
        let fallbackArea = CGRect(x: -2800, y: -1200, width: 1200, height: 900)
        let savedDisplay = FloatingPetDisplay(id: 2, frame: savedArea, visibleFrame: savedArea)
        let fallback = FloatingPetDisplay(id: 3, frame: fallbackArea, visibleFrame: fallbackArea)
        harness.displays = [savedDisplay, fallback]
        harness.mainID = 3
        harness.defaults.values = [
            FloatingPetPreference.enabledKey: true,
            FloatingPetPreference.placementKey: ["displayID": 2, "anchorX": 0.25, "anchorY": 0.75]
        ]
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        try await waitUntil { coordinator.isShowing }
        let saved = try XCTUnwrap(coordinator.savedPlacement)
        let home = try XCTUnwrap(coordinator.homeFrame)
        harness.buttonDown = true
        let pointer = CGPoint(x: home.midX, y: home.midY)
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        coordinator.floatingPetDragMoved(to: CGPoint(x: pointer.x + 100, y: pointer.y - 100))
        XCTAssertNotEqual(coordinator.surfaceFrame, home)
        harness.screenChanged()
        try await waitUntil { !coordinator.isDragging }
        XCTAssertEqual(coordinator.surfaceFrame, home)
        coordinator.floatingPetDragEnded(at: CGPoint(x: pointer.x + 200, y: pointer.y))
        XCTAssertEqual(coordinator.savedPlacement, saved)
        XCTAssertTrue(harness.defaults.writes.isEmpty)
        harness.displays = [fallback]
        harness.pointer = CGPoint(x: 5000, y: 5000)
        harness.screenChanged()
        try await waitUntil { coordinator.retainedDisplayID == 3 }
        XCTAssertEqual(coordinator.surfaceFrame, FloatingPetPlacement.frame(in: fallbackArea))
        XCTAssertTrue(fallbackArea.contains(try XCTUnwrap(coordinator.surfaceFrame)))
        XCTAssertEqual(coordinator.savedPlacement, saved)
        XCTAssertTrue(harness.defaults.writes.isEmpty, "Disconnect fallback must not overwrite the saved home")
        harness.displays = []
        harness.screenChanged()
        try await waitUntil { !coordinator.isShowing }
        assertHidden(coordinator, harness)
        harness.displays = [fallback, savedDisplay]
        harness.screenChanged()
        try await waitUntil { coordinator.isShowing }
        XCTAssertEqual(coordinator.retainedDisplayID, 2)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(coordinator.savedPlacement, saved)
        XCTAssertTrue(harness.defaults.writes.isEmpty)
    }

    @MainActor
    func testSizeChangeCancelsDragWithoutSavingPartialPosition() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let home = try XCTUnwrap(coordinator.homeFrame)
        let pointer = CGPoint(x: home.midX, y: home.midY)
        XCTAssertFalse(coordinator.floatingPetDragBegan(at: CGPoint(x: CGFloat.nan, y: 0)))
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        XCTAssertFalse(coordinator.floatingPetDragBegan(at: pointer), "Cannot replace an active drag")
        coordinator.floatingPetDragMoved(to: CGPoint(x: pointer.x - 100, y: pointer.y))
        coordinator.setSize(.small)
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertEqual(coordinator.surfaceFrame, FloatingPetPlacement.frame(in: harness.displays[0].visibleFrame,
                                                                          size: FloatingPetSize.small.points))
        XCTAssertNil(coordinator.savedPlacement)
        XCTAssertFalse(harness.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
    }

    // Drag-animation C1: injected dates only; no NSApplication, panel,
    // artwork, event monitor, real transport or wall-clock animation.
    private func assertDragTransform(
        _ actual: CGAffineTransform, equals expected: CGAffineTransform,
        accuracy: CGFloat = 0.000001,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for (a, b) in zip(
            [actual.a, actual.b, actual.c, actual.d, actual.tx, actual.ty],
            [expected.a, expected.b, expected.c, expected.d, expected.tx, expected.ty]
        ) {
            XCTAssertEqual(a, b, accuracy: accuracy, file: file, line: line)
        }
    }

    private func assertDragBounds(
        _ bounds: CGRect, motion: FloatingPetDragMotion, at date: Date,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let transform = motion.transform(at: date)
        XCTAssertGreaterThan(abs(transform.a * transform.d - transform.b * transform.c), 0.000001,
                             "Pointer transform must remain invertible", file: file, line: line)
        for point in [
            CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
            CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY)
        ] {
            let drawn = point.applying(transform)
            XCTAssertTrue(drawn.x.isFinite && drawn.y.isFinite, file: file, line: line)
            XCTAssertGreaterThanOrEqual(drawn.x, -0.000001, file: file, line: line)
            XCTAssertLessThanOrEqual(drawn.x, motion.size.width + 0.000001, file: file, line: line)
            XCTAssertGreaterThanOrEqual(drawn.y, -0.000001, file: file, line: line)
            XCTAssertLessThanOrEqual(drawn.y, motion.size.height + 0.000001, file: file, line: line)
            // Verify the renderer's flipped coordinates match the exact
            // geometry used by the AppKit pointer probe.
            let topDown = CGPoint(x: point.x, y: motion.size.height - point.y)
                .applying(motion.swiftUITransform(at: date))
            XCTAssertEqual(topDown.x, drawn.x, accuracy: 0.000001, file: file, line: line)
            XCTAssertEqual(topDown.y, motion.size.height - drawn.y, accuracy: 0.000001, file: file, line: line)
        }
    }

    @MainActor
    func testDragMotionClickAndSubthresholdTravelNeverTransformOrSaveThenExactThresholdPicksUp() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let home = try XCTUnwrap(coordinator.surfaceFrame)
        let pointer = CGPoint(x: home.midX, y: home.minY + home.height * 0.75)
        let frames = harness.surfaces[0].frames.count
        let writes = harness.defaults.writes.count
        let state = coordinator.content.state
        let image = try XCTUnwrap(coordinator.content.sheet?.image)
        harness.buttonDown = true
        for offset in [CGPoint.zero, CGPoint(x: 2, y: 0), CGPoint(x: 2, y: 2)] {
            XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
            harness.time = harness.time.addingTimeInterval(0.5)
            let end = CGPoint(x: pointer.x + offset.x, y: pointer.y + offset.y)
            coordinator.floatingPetDragMoved(to: end)
            XCTAssertNil(coordinator.content.dragMotion)
            XCTAssertTrue(coordinator.dragMotionTransform(at: harness.time).isIdentity)
            coordinator.floatingPetDragEnded(at: end)
            XCTAssertNil(coordinator.content.dragMotion, "A click must not play a landing")
            XCTAssertFalse(coordinator.isDragging)
            XCTAssertEqual(coordinator.surfaceFrame, home)
            XCTAssertNil(coordinator.savedPlacement)
        }
        XCTAssertEqual(harness.surfaces[0].frames.count, frames)
        XCTAssertEqual(harness.defaults.writes.count, writes)
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        coordinator.floatingPetDragMoved(to: CGPoint(x: pointer.x - 2.999, y: pointer.y))
        XCTAssertNil(coordinator.content.dragMotion)
        let thresholdDate = harness.time.addingTimeInterval(0.1)
        harness.time = thresholdDate
        coordinator.floatingPetDragMoved(to: CGPoint(x: pointer.x - 3, y: pointer.y))
        let motion = try XCTUnwrap(coordinator.content.dragMotion)
        XCTAssertEqual(motion.pickedUpAt, thresholdDate, "Start at actual threshold crossing, not mouse-down")
        XCTAssertEqual(coordinator.surfaceFrame, home.offsetBy(dx: -3, dy: 0))
        XCTAssertFalse(coordinator.dragMotionTransform(at: thresholdDate).isIdentity,
                       "Horizontal hand movement produces immediate pickup sway")
        XCTAssertFalse(coordinator.dragMotionTransform(at: thresholdDate.addingTimeInterval(0.01)).isIdentity)
        XCTAssertEqual(coordinator.content.state, state, "No fabricated Jump or Copilot state")
        XCTAssertTrue(coordinator.content.sheet?.image === image, "Never swap the sprite to animate a pickup")
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertNil(coordinator.content.resumingCue)
        XCTAssertEqual(harness.defaults.writes.count, writes)
    }

    @MainActor
    func testDragMotionPickupReleaseContinuityPointerFollowingAndLandingLeaveSavedRealFrameUnchanged() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let start = try XCTUnwrap(coordinator.surfaceFrame)
        let pointer = CGPoint(x: start.midX, y: start.minY + start.height * 0.75)
        let timers = harness.tickerIntervals
        let motionTimers = harness.motionIntervals
        let activity = harness.frame
        let writes = harness.defaults.writes.count
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        XCTAssertTrue(coordinator.dragMotionTransform(at: harness.time).isIdentity, "No jump on the press")
        coordinator.floatingPetDragMoved(to: CGPoint(x: pointer.x - 12, y: pointer.y))
        XCTAssertEqual(coordinator.surfaceFrame, start.offsetBy(dx: -12, dy: 0))
        harness.time = harness.time.addingTimeInterval(0.065)
        let finalPointer = CGPoint(x: pointer.x - 52, y: pointer.y + 33)
        coordinator.floatingPetDragMoved(to: finalPointer)
        let expected = start.offsetBy(dx: -52, dy: 33)
        XCTAssertEqual(coordinator.surfaceFrame, expected, "Panel follows the pointer, not the visual sway")
        XCTAssertEqual(harness.defaults.writes.count, writes)
        let releaseDate = harness.time
        let before = coordinator.dragMotionTransform(at: releaseDate)
        XCTAssertFalse(before.isIdentity)
        harness.pointer = finalPointer
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: finalPointer)
        let landing = try XCTUnwrap(coordinator.content.dragMotion)
        XCTAssertEqual(landing.releasedAt, releaseDate)
        assertDragTransform(coordinator.dragMotionTransform(at: releaseDate), equals: before)
        assertDragTransform(coordinator.dragMotionTransform(at: releaseDate.addingTimeInterval(0.000001)),
                            equals: before, accuracy: 0.001)
        XCTAssertFalse(coordinator.isDragging)
        let saved = try XCTUnwrap(coordinator.savedPlacement)
        XCTAssertEqual(FloatingPetPreference.loadPlacement(defaults: harness.defaults), saved)
        let restored = try XCTUnwrap(FloatingPetPlacement.frame(
            in: harness.displays[0].visibleFrame, size: start.size, anchor: saved.anchor
        ))
        XCTAssertEqual(restored.minX, expected.minX, accuracy: 0.000001)
        XCTAssertEqual(restored.minY, expected.minY, accuracy: 0.000001)
        let frameCount = harness.surfaces[0].frames.count
        for elapsed in [0.02, 0.09, 0.198, 0.288, 0.359, 0.36, 1] {
            harness.time = releaseDate.addingTimeInterval(elapsed)
            harness.tick()
            let frame = try XCTUnwrap(coordinator.surfaceFrame)
            XCTAssertEqual(frame.minX, expected.minX, accuracy: 0.000001)
            XCTAssertEqual(frame.minY, expected.minY, accuracy: 0.000001)
            XCTAssertEqual(frame.size, start.size)
            XCTAssertEqual(coordinator.homeFrame, frame)
            XCTAssertEqual(coordinator.savedPlacement, saved)
            if elapsed == 0.09 || elapsed == 0.198 {
                XCTAssertFalse(coordinator.dragMotionTransform(at: harness.time).isIdentity, "Visible landing")
            } else if elapsed >= 0.36 {
                XCTAssertTrue(coordinator.dragMotionTransform(at: harness.time).isIdentity)
                XCTAssertNil(coordinator.content.dragMotion, "Retire the landing at its 0.36 s boundary")
            }
        }
        XCTAssertEqual(harness.surfaces[0].frames.count, frameCount, "No panel resizing or visual-motion frame writes")
        XCTAssertEqual(harness.defaults.writes.count, writes + 1)
        XCTAssertEqual(harness.defaults.writes.last?.key, FloatingPetPreference.placementKey)
        XCTAssertEqual(harness.frame, activity)
        XCTAssertEqual(harness.tickerIntervals, timers, "No drag/landing deadline timer")
        XCTAssertEqual(harness.motionIntervals, motionTimers, "No drag/landing motion timer")
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(harness.activeMotionTicks.count, 1, "Only the preexisting alpha probe")
        XCTAssertEqual(harness.notificationCenter.screenObserverCount, 1)
    }

    func testDragMotionSwayHasHorizontalLagSignSoftBoundDampedSettleAndNoVerticalImpulse() throws {
        let start = FloatingPetC1Harness.epoch
        let size = FloatingPetSize.medium.points
        let bounds = CGRect(x: 40, y: 40, width: 16, height: 16)
        let grab = CGPoint(x: 48, y: 80)
        var right = try XCTUnwrap(FloatingPetDragMotion(
            pickedUpAt: start, size: size, grab: grab, handX: 0, contentBounds: bounds
        ))
        var left = right
        var vertical = right
        right.handMoved(to: 60, at: start)
        left.handMoved(to: -60, at: start)
        vertical.handMoved(to: 0, at: start.addingTimeInterval(0.1))
        XCTAssertLessThan(right.pose(at: start).rotation, 0, "Body trails a right-moving hand")
        XCTAssertGreaterThan(left.pose(at: start).rotation, 0, "Left movement has the opposite sway")
        XCTAssertEqual(right.pose(at: start).rotation, -left.pose(at: start).rotation, accuracy: 0.000001)
        XCTAssertTrue(vertical.transform(at: start).isIdentity)
        XCTAssertFalse(vertical.transform(at: start.addingTimeInterval(0.072)).isIdentity, "Pickup without horizontal sway")
        XCTAssertEqual(vertical.pose(at: start.addingTimeInterval(0.072)).rotation, 0)
        XCTAssertTrue(vertical.transform(at: start.addingTimeInterval(0.24)).isIdentity)
        XCTAssertGreaterThan(right.pose(at: start.addingTimeInterval(0.3)).rotation, 0, "A stopped hand gets a small spring rebound")
        XCTAssertLessThan(abs(right.pose(at: start.addingTimeInterval(1.8)).rotation),
                          abs(right.pose(at: start).rotation) * 0.005, "Damped stationary settle, not an endless oscillation")
        right.handMoved(to: -60, at: start.addingTimeInterval(0.01))
        XCTAssertGreaterThan(right.pose(at: start.addingTimeInterval(0.01)).rotation, 0, "Sway tracks a hand reversal")
        right.handMoved(to: 100_000, at: start.addingTimeInterval(0.02))
        for index in 0...120 {
            let date = start.addingTimeInterval(0.02 + Double(index) / 60)
            XCTAssertLessThanOrEqual(abs(right.pose(at: date).rotation), CGFloat(6 * Double.pi / 180))
        }
        let releaseDate = start.addingTimeInterval(0.08)
        let before = right.transform(at: releaseDate)
        right.release(at: releaseDate)
        assertDragTransform(right.transform(at: releaseDate), equals: before)
        let released = right
        right.handMoved(to: -100_000, at: releaseDate.addingTimeInterval(0.01))
        right.release(at: releaseDate.addingTimeInterval(0.1))
        XCTAssertEqual(right, released, "Late movement and duplicate release cannot restart or extend the landing")
        XCTAssertEqual(right.pose(at: releaseDate.addingTimeInterval(0.12)).rotation, 0, "Release straightens sway")
        XCTAssertTrue(right.transform(at: releaseDate.addingTimeInterval(0.36)).isIdentity)
    }

    func testDragMotionFiniteRenderScheduleEndsAtRestForHeldSwayAndLanding() throws {
        let start = FloatingPetC1Harness.epoch
        var motion = try XCTUnwrap(FloatingPetDragMotion(
            pickedUpAt: start, size: FloatingPetSize.medium.points,
            grab: CGPoint(x: 48, y: 80), handX: 0, contentBounds: CGRect(x: 40, y: 40, width: 16, height: 16)
        ))
        motion.handMoved(to: 40, at: start)
        let held = Array(FloatingPetDragMotionSchedule(motion: motion).entries(from: start, mode: .normal))
        XCTAssertGreaterThan(held.count, 2)
        XCTAssertLessThan(held.count, 180, "A finite held-sway schedule, not a perpetual timer")
        XCTAssertEqual(held.first, start)
        XCTAssertEqual(held.last, motion.endDate)
        XCTAssertTrue(zip(held, held.dropFirst()).allSatisfy { $0 < $1 })
        XCTAssertTrue(motion.transform(at: try XCTUnwrap(held.last)).isIdentity,
                      "The final rendered held frame must straighten completely, since no more frames follow")
        XCTAssertEqual(Array(FloatingPetDragMotionSchedule(motion: motion).entries(from: motion.endDate, mode: .normal)),
                       [motion.endDate], "A settled hold has no continuing render schedule")
        motion.release(at: start.addingTimeInterval(0.07))
        let landing = Array(FloatingPetDragMotionSchedule(motion: motion).entries(
            from: try XCTUnwrap(motion.releasedAt), mode: .normal
        ))
        XCTAssertEqual(landing.last, motion.endDate)
        XCTAssertTrue(motion.transform(at: try XCTUnwrap(landing.last)).isIdentity)
        XCTAssertTrue(motion.isFinished(at: try XCTUnwrap(landing.last)))
        XCTAssertEqual(Array(FloatingPetDragMotionSchedule(motion: motion).entries(from: start, mode: .lowFrequency)),
                       [motion.endDate])
        XCTAssertEqual(Array(FloatingPetDragMotionSchedule(motion: nil).entries(from: start, mode: .normal)), [start])
    }

    func testDragMotionMovementAfterHoldSettlementStartsWithZeroResidualLagAndVelocity() throws {
        let start = FloatingPetC1Harness.epoch
        let size = FloatingPetSize.medium.points
        let grab = CGPoint(x: 48, y: 80)
        let bounds = CGRect(x: 40, y: 40, width: 16, height: 16)
        var held = try XCTUnwrap(FloatingPetDragMotion(
            pickedUpAt: start, size: size, grab: grab, handX: 0, contentBounds: bounds
        ))
        held.handMoved(to: 40, at: start)
        let settledAt = held.endDate
        XCTAssertEqual(held.pose(at: settledAt), .identity)
        held.handMoved(to: 40, at: settledAt)
        XCTAssertTrue(held.transform(at: settledAt).isIdentity, "A same-position input must not revive residual sway")
        XCTAssertEqual(held.endDate, settledAt)
        XCTAssertEqual(Array(FloatingPetDragMotionSchedule(motion: held).entries(from: settledAt, mode: .normal)),
                       [settledAt])
        let nextMovement = settledAt.addingTimeInterval(0.02)
        // Reference: a body that was already at this hand position with
        // no previous impulse. Keep the original pickup date so neither
        // comparison introduces a second pickup squash.
        var fresh = try XCTUnwrap(FloatingPetDragMotion(
            pickedUpAt: start, size: size, grab: grab, handX: 40, contentBounds: bounds
        ))
        held.handMoved(to: 46, at: nextMovement)
        fresh.handMoved(to: 46, at: nextMovement)
        XCTAssertLessThan(held.pose(at: nextMovement).rotation, 0, "New movement starts a new rightward lag")
        XCTAssertEqual(held.endDate, fresh.endDate, "No hidden previous lag or velocity may extend the new settle")
        for elapsed in [0, 0.05, 0.18, 0.4] {
            let date = nextMovement.addingTimeInterval(elapsed)
            XCTAssertEqual(held.pose(at: date), fresh.pose(at: date), "New sway must equal a zero-residual spring")
            assertDragTransform(held.transform(at: date), equals: fresh.transform(at: date), accuracy: 0.000000001)
        }
        XCTAssertTrue(held.transform(at: held.endDate).isIdentity)
    }

    func testDragMotionContainsFullPanelAndGrowingSparseVisibleBoundsAtEverySizeAndMatchesRenderer() throws {
        let start = FloatingPetC1Harness.epoch
        for size in FloatingPetSize.allCases.map(\.points) {
            let panel = CGRect(origin: .zero, size: size)
            let sparse = CGRect(x: size.width * 0.3, y: size.height * 0.35,
                                width: size.width * 0.4, height: size.height * 0.3)
            let largerRow = CGRect(x: size.width * 0.05, y: size.height * 0.1,
                                   width: size.width * 0.9, height: size.height * 0.8)
            for content in [panel, sparse] {
                for grab in [CGPoint.zero, CGPoint(x: size.width, y: size.height),
                             CGPoint(x: size.width / 2, y: size.height * 0.75)] {
                    var motion = try XCTUnwrap(FloatingPetDragMotion(
                        pickedUpAt: start, size: size, grab: grab, handX: -1000, contentBounds: content
                    ))
                    motion.handMoved(to: 10_000, at: start)
                    XCTAssertFalse(motion.transform(at: start.addingTimeInterval(0.072)).isIdentity)
                    for elapsed in [0.0, 0.01, 0.072, 0.168, 0.24, 0.3] {
                        assertDragBounds(content, motion: motion, at: start.addingTimeInterval(elapsed))
                    }
                    motion.handMoved(to: -10_000, at: start.addingTimeInterval(0.3))
                    motion.include(contentBounds: largerRow)
                    let union = content.union(largerRow)
                    XCTAssertEqual(motion.contentBounds, union, "A newly shown row's visible bounds cannot be forgotten")
                    motion.include(contentBounds: sparse)
                    XCTAssertEqual(motion.contentBounds, union, "Bounds only grow")
                    motion.release(at: start.addingTimeInterval(0.32))
                    for elapsed in [0.32, 0.34, 0.41, 0.518, 0.608, 0.68, 1] {
                        assertDragBounds(union, motion: motion, at: start.addingTimeInterval(elapsed))
                    }
                    XCTAssertTrue(motion.transform(at: start.addingTimeInterval(1)).isIdentity)
                }
            }
        }
    }

    func testDragMotionOpacityBoundsUseFrameUnionRowAndAspectFitRatherThanWholeCell() throws {
        let image = try FloatingPetC1Fixture.atlas(pixels: [
            (0, 0, 40, 20, 255), (0, 5, 120, 140, 255), (0, 6, 0, 0, 255),
            (0, 1, 0, 207, 26), (1, 0, 188, 204, 255)
        ])
        let mask = try XCTUnwrap(FloatingPetOpacityMask.make(image: image, row: 0, frameCount: 6, rows: 9))
        for size in FloatingPetSize.allCases.map(\.points) + [CGSize(width: 200, height: 104)] {
            let scale = min(size.width / 192, size.height / 208)
            let origin = CGPoint(x: (size.width - 192 * scale) / 2, y: (size.height - 208 * scale) / 2)
            let bounds = try XCTUnwrap(mask.opaqueBounds(in: size))
            XCTAssertEqual(bounds, CGRect(x: origin.x + 40 * scale, y: origin.y + 64 * scale,
                                          width: 84 * scale, height: 124 * scale))
            XCTAssertTrue(mask.contains(CGPoint(x: bounds.minX + scale, y: bounds.maxY - scale), in: size))
            XCTAssertFalse(mask.contains(CGPoint(x: bounds.midX, y: bounds.midY), in: size),
                           "A union bounding box must not turn sparse transparent interior into a hit")
        }
        let blank = try XCTUnwrap(FloatingPetOpacityMask.make(image: image, row: 2, frameCount: 6, rows: 9))
        XCTAssertNil(blank.opaqueBounds(in: FloatingPetSize.medium.points))
        XCTAssertNil(mask.opaqueBounds(in: .zero))
    }

    @MainActor
    func testDragMotionImportedFaintVisibleEdgePixelsStayInsidePanelDespitePointerAlphaThreshold() async throws {
        let pets = try await pets(library(faintEdges: true))
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        // Atlas (96,104) is inside this fixture's opaque 80..<112 × 96..<128
        // block. The faint corner pixels remain visual-only, never press targets.
        let pointer = CGPoint(x: frame.midX, y: frame.midY)
        let inputSheet = try XCTUnwrap(coordinator.content.sheet)
        let inputMask = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: inputSheet, state: coordinator.content.state))
        XCTAssertTrue(inputMask.contains(
            CGPoint(x: pointer.x - frame.minX, y: pointer.y - frame.minY), in: frame.size
        ), "The synthetic press must be on an actually opaque pixel")
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        XCTAssertTrue(coordinator.isDragging)
        coordinator.floatingPetDragMoved(to: CGPoint(x: pointer.x - 60, y: pointer.y))
        XCTAssertNotNil(coordinator.content.dragMotion, "An opaque press followed by 60 pt travel must pick up the sprite")
        let pickupDate = harness.time
        let sheet = try XCTUnwrap(coordinator.content.sheet)
        let mask = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: coordinator.content.state))
        let scale = frame.width / 192
        // The imported synthetic atlas has visible alpha=10 and alpha=26
        // corner pixels: those must not capture, but still must not clip.
        let visible = [
            CGPoint(x: 0.5 * scale, y: 207.5 * scale),
            CGPoint(x: 191.5 * scale, y: 0.5 * scale)
        ]
        XCTAssertTrue(visible.allSatisfy { !mask.contains($0, in: frame.size) })
        for elapsed in [0.072, 0.168] {
            let transform = coordinator.dragMotionTransform(at: pickupDate.addingTimeInterval(elapsed))
            XCTAssertFalse(transform.isIdentity)
            let escaped = visible.map { $0.applying(transform) }.filter {
                $0.x < -0.000001 || $0.y < -0.000001
                    || $0.x > frame.width + 0.000001 || $0.y > frame.height + 0.000001
            }
            XCTAssertTrue(escaped.isEmpty, "Visible alpha=10/26 edge pixels clipped at \(elapsed) s: \(escaped)")
        }
    }

    func testDragMotionAlphaOneExpandsVisualContainmentWithoutChangingPointerThreshold() throws {
        let image = try FloatingPetC1Fixture.atlas(pixels: [
            (0, 0, 88, 104, 27), (0, 1, 0, 0, 1), (0, 5, 191, 207, 1), (0, 2, 40, 40, 26),
            (1, 0, 80, 84, 1), (1, 0, 191, 207, 0)
        ])
        let brightImage = try FloatingPetC1Fixture.atlas(pixels: [(0, 0, 88, 104, 27)])
        let mixed = try XCTUnwrap(FloatingPetOpacityMask.make(image: image, row: 0, frameCount: 6, rows: 9))
        let bright = try XCTUnwrap(FloatingPetOpacityMask.make(image: brightImage, row: 0, frameCount: 6, rows: 9))
        let faintOnly = try XCTUnwrap(FloatingPetOpacityMask.make(image: image, row: 1, frameCount: 6, rows: 9))
        XCTAssertEqual(mixed.opaqueBlockCount, bright.opaqueBlockCount)
        XCTAssertEqual(faintOnly.opaqueBlockCount, 0)
        let start = FloatingPetC1Harness.epoch
        for size in FloatingPetSize.allCases.map(\.points) + [CGSize(width: 200, height: 104)] {
            let scale = min(size.width / 192, size.height / 208)
            let origin = CGPoint(x: (size.width - 192 * scale) / 2, y: (size.height - 208 * scale) / 2)
            func local(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: origin.x + x * scale, y: origin.y + (208 - y) * scale)
            }
            let visible = try XCTUnwrap(mixed.visibleBounds(in: size))
            XCTAssertEqual(visible, CGRect(origin: origin, size: CGSize(width: 192 * scale, height: 208 * scale)),
                           "Alpha=1 in a later frame expands visual bounds to both cell corners")
            XCTAssertNotEqual(visible, bright.visibleBounds(in: size))
            XCTAssertEqual(mixed.opaqueBounds(in: size), bright.opaqueBounds(in: size))
            XCTAssertTrue(mixed.contains(local(88.5, 104.5), in: size), "Alpha=27 still captures")
            XCTAssertFalse(mixed.contains(local(40.5, 40.5), in: size), "Alpha=26 still does not capture")
            XCTAssertFalse(mixed.contains(local(0.5, 0.5), in: size), "Alpha=1 is visual only")
            XCTAssertFalse(mixed.contains(local(191.5, 207.5), in: size))
            let faintBounds = try XCTUnwrap(faintOnly.visibleBounds(in: size))
            XCTAssertTrue(faintBounds.contains(local(80.5, 84.5)), "An alpha=1-only row must have real visual bounds")
            XCTAssertFalse(faintBounds.contains(local(191.5, 207.5)), "Alpha=0 must not enlarge those bounds")
            XCTAssertNil(faintOnly.opaqueBounds(in: size))
            XCTAssertFalse(faintOnly.contains(local(80.5, 84.5), in: size))
            var motion = try XCTUnwrap(FloatingPetDragMotion(
                pickedUpAt: start, size: size, grab: local(88.5, 104.5), handX: 0, contentBounds: visible
            ))
            motion.handMoved(to: 100, at: start)
            XCTAssertFalse(motion.transform(at: start.addingTimeInterval(0.072)).isIdentity)
            for elapsed in [0.01, 0.072, 0.168] {
                assertDragBounds(visible, motion: motion, at: start.addingTimeInterval(elapsed))
            }
        }
    }

    @MainActor
    func testDragMotionNewEventRowExpandsLandingVisualBoundsWithoutMovingSavedPanel() async throws {
        let store = PetLibraryStore(location: .inMemory)
        _ = try await store.setShowsPet(false)
        _ = try await store.publish(
            FloatingPetC1Fixture.package(rhythmRows: true), source: .localArchive,
            usageConfirmedAt: FloatingPetC1Harness.epoch, select: true
        )
        let pets = try await pets(store)
        let harness = FloatingPetC1Harness()
        harness.frame = .empty
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let startFrame = try XCTUnwrap(coordinator.surfaceFrame)
        let pointer = CGPoint(x: startFrame.midX, y: startFrame.midY)
        let sheet = try XCTUnwrap(coordinator.content.sheet)
        let restMask = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .idle))
        let eventMask = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .running))
        let restBounds = try XCTUnwrap(restMask.visibleBounds(in: startFrame.size))
        let eventBounds = try XCTUnwrap(eventMask.visibleBounds(in: startFrame.size))
        XCTAssertFalse(restBounds.contains(eventBounds), "The event row must actually add new visible geometry")
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        harness.pointer = CGPoint(x: pointer.x, y: pointer.y + 20)
        coordinator.floatingPetDragMoved(to: harness.pointer)
        XCTAssertEqual(coordinator.content.dragMotion?.contentBounds, restBounds)
        harness.time = harness.time.addingTimeInterval(0.3)
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: harness.pointer)
        let releaseDate = harness.time
        let savedFrame = try XCTUnwrap(coordinator.surfaceFrame)
        let savedPlacement = coordinator.savedPlacement
        harness.pointer = CGPoint(x: savedFrame.maxX + 300, y: savedFrame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.capturesPointer, "Leaving the sprite permits a genuine event during landing")
        harness.frame.sessions = [.init(rootWork: harness.time.addingTimeInterval(0.02))]
        try await publishLive(.workStarted, token: 1, after: 0.02, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertEqual(coordinator.content.state, .running, "Real continuing work changes the rendered row")
        let landing = try XCTUnwrap(coordinator.content.dragMotion)
        XCTAssertEqual(landing.releasedAt, releaseDate)
        let union = restBounds.union(eventBounds)
        XCTAssertEqual(landing.contentBounds, union, "Publishing the disjoint cue row grows containment immediately")
        for elapsed in [0.09, 0.198, 0.288] {
            harness.time = releaseDate.addingTimeInterval(elapsed)
            harness.tick()
            let current = try XCTUnwrap(coordinator.content.dragMotion)
            assertDragBounds(union, motion: current, at: harness.time)
            XCTAssertEqual(current.contentBounds, union)
            XCTAssertEqual(coordinator.surfaceFrame, savedFrame)
            XCTAssertEqual(coordinator.savedPlacement, savedPlacement)
        }
        harness.time = releaseDate.addingTimeInterval(0.36)
        harness.tick()
        XCTAssertNil(coordinator.content.dragMotion)
        XCTAssertEqual(coordinator.content.state, .running, "Landing retirement does not cancel ongoing work")
        XCTAssertEqual(coordinator.surfaceFrame, savedFrame)
        XCTAssertEqual(harness.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count, 1)
    }

    @MainActor
    func testDragMotionPointerProbeInvertsLandingTransformForOpaqueAndTransparentPixels() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let start = try XCTUnwrap(coordinator.surfaceFrame)
        let pointer = CGPoint(x: start.midX, y: start.midY)
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        let moved = CGPoint(x: pointer.x, y: pointer.y + 20)
        coordinator.floatingPetDragMoved(to: moved)
        let pickup = try XCTUnwrap(coordinator.content.dragMotion)
        XCTAssertEqual(pickup.pose(at: harness.time.addingTimeInterval(0.072)).rotation, 0, "Vertical pointer travel has no sway")
        XCTAssertFalse(pickup.transform(at: harness.time.addingTimeInterval(0.072)).isIdentity)
        harness.time = harness.time.addingTimeInterval(0.3)
        harness.pointer = moved
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: moved)
        let releaseDate = harness.time
        harness.time = releaseDate.addingTimeInterval(0.09)
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        let sheet = try XCTUnwrap(coordinator.content.sheet)
        let mask = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: coordinator.content.state))
        let bounds = try XCTUnwrap(mask.opaqueBounds(in: frame.size))
        let transform = coordinator.dragMotionTransform(at: harness.time)
        let opaqueSource = CGPoint(x: bounds.maxX - 0.05, y: bounds.midY)
        let drawnOpaque = opaqueSource.applying(transform)
        XCTAssertTrue(mask.contains(opaqueSource, in: frame.size))
        XCTAssertFalse(mask.contains(drawnOpaque, in: frame.size),
                       "Discriminating case: rendered opaque pixel has crossed the untransformed boundary")
        harness.pointer = CGPoint(x: frame.minX + drawnOpaque.x, y: frame.minY + drawnOpaque.y)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.capturesPointer, "Rendered opaque pixel must hit through the inverse transform")
        let nowTransparent = CGPoint(x: bounds.midX, y: bounds.maxY - 0.05)
        XCTAssertTrue(mask.contains(nowTransparent, in: frame.size), "Opaque only in the old untransformed geometry")
        harness.pointer = CGPoint(x: frame.minX + nowTransparent.x, y: frame.minY + nowTransparent.y)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.capturesPointer, "A pixel vacated by landing squash must be click-through")
        harness.pointer = CGPoint(x: frame.minX - 1, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.capturesPointer, "No transformed hit outside the panel")
        harness.time = releaseDate.addingTimeInterval(0.36)
        harness.pointer = CGPoint(x: frame.minX + nowTransparent.x, y: frame.minY + nowTransparent.y)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.capturesPointer, "Rest restores the original opaque geometry")
        XCTAssertNil(coordinator.content.dragMotion)
        XCTAssertEqual(coordinator.surfaceFrame, frame)
    }

    @MainActor
    func testDragMotionReduceMotionFromStartPreservesDraggingAndPersistenceWithoutAnyTransform() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.reducesMotion = true
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        let pointer = CGPoint(x: frame.midX, y: frame.midY)
        let writes = harness.defaults.writes.count
        let timers = harness.tickerIntervals
        let motionTimers = harness.motionIntervals
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        let release = CGPoint(x: pointer.x - 30, y: pointer.y + 20)
        coordinator.floatingPetDragMoved(to: release)
        XCTAssertTrue(coordinator.isDragging)
        XCTAssertTrue(coordinator.capturesPointer)
        XCTAssertEqual(coordinator.surfaceFrame, frame.offsetBy(dx: -30, dy: 20))
        for elapsed in [0, 0.072, 0.3, 2] {
            XCTAssertTrue(coordinator.dragMotionTransform(at: harness.time.addingTimeInterval(elapsed)).isIdentity)
        }
        XCTAssertNil(coordinator.content.dragMotion)
        XCTAssertEqual(harness.defaults.writes.count, writes)
        harness.reducesMotion = false
        harness.reduceMotionChanges.send(())
        try await drain()
        coordinator.floatingPetDragMoved(to: CGPoint(x: release.x - 10, y: release.y))
        XCTAssertNil(coordinator.content.dragMotion, "Turning motion back on cannot replay a suppressed pickup")
        harness.pointer = CGPoint(x: release.x - 10, y: release.y)
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: harness.pointer)
        let savedFrame = try XCTUnwrap(coordinator.surfaceFrame)
        // Normalized-anchor restoration can round by a few ULPs; compare
        // real position to subpixel precision, not bitwise CGRect equality.
        XCTAssertEqual(savedFrame.minX, frame.minX - 40, accuracy: 0.000001)
        XCTAssertEqual(savedFrame.minY, frame.minY + 20, accuracy: 0.000001)
        XCTAssertEqual(savedFrame.size, frame.size)
        XCTAssertNotNil(coordinator.savedPlacement)
        XCTAssertEqual(harness.defaults.writes.count, writes + 1)
        XCTAssertNil(coordinator.content.dragMotion, "No landing for a pickup suppressed from its start")
        XCTAssertEqual(harness.tickerIntervals, timers)
        XCTAssertEqual(harness.motionIntervals, motionTimers)
    }

    @MainActor
    func testDragMotionReduceMotionToggledDuringPickupHoldAndLandingCancelsWithoutResume() async throws {
        for stage in ["pickup", "hold", "landing"] {
            let pets = try await pets(library())
            let harness = FloatingPetC1Harness()
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            let frame = try XCTUnwrap(coordinator.surfaceFrame)
            let pointer = CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.75)
            harness.buttonDown = true
            XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
            harness.pointer = CGPoint(x: pointer.x - 40, y: pointer.y)
            coordinator.floatingPetDragMoved(to: harness.pointer)
            harness.time = harness.time.addingTimeInterval(stage == "hold" ? 1.8 : 0.04)
            if stage == "landing" {
                harness.buttonDown = false
                coordinator.floatingPetDragEnded(at: harness.pointer)
                harness.time = harness.time.addingTimeInterval(0.04)
            }
            XCTAssertNotNil(coordinator.content.dragMotion, stage)
            harness.reducesMotion = true
            XCTAssertTrue(coordinator.dragMotionTransform(at: harness.time).isIdentity, "Immediate Reduce Motion gate: \(stage)")
            harness.reduceMotionChanges.send(())
            try await drain()
            XCTAssertNil(coordinator.content.dragMotion, stage)
            let placed = coordinator.surfaceFrame
            harness.reducesMotion = false
            harness.reduceMotionChanges.send(())
            try await drain()
            harness.deliverOldMotionTicks()
            XCTAssertNil(coordinator.content.dragMotion, "No old-motion resume: \(stage)")
            XCTAssertEqual(coordinator.surfaceFrame, placed)
            if coordinator.isDragging {
                harness.pointer.x -= 5
                coordinator.floatingPetDragMoved(to: harness.pointer)
                XCTAssertNil(coordinator.content.dragMotion, "More travel in this same drag must not recreate it: \(stage)")
                harness.buttonDown = false
                coordinator.floatingPetDragEnded(at: harness.pointer)
            }
            harness.time = harness.time.addingTimeInterval(2)
            harness.tick()
            XCTAssertNil(coordinator.content.dragMotion, "No landing replay: \(stage)")
            XCTAssertTrue(coordinator.dragMotionTransform(at: harness.time).isIdentity)
            XCTAssertEqual(harness.activeMotionTicks.count, 1)
            XCTAssertEqual(harness.activeActivityTickCount, 1)
            XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
            XCTAssertEqual(harness.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count, 1)
        }
    }

    @MainActor
    func testDragMotionHiddenOcclusionSheetDisplaySizeAndShutdownCancelHeldOrLandingWithoutReplay() async throws {
        for released in [false, true] {
            for reason in ["hidden", "occlusion", "sheet", "display", "size", "shutdown"] {
                let store = try await library()
                let replacement = try await store.publish(
                    FloatingPetC1Fixture.package(name: "Replacement synthetic pet", sparse: true), source: .localArchive,
                    usageConfirmedAt: FloatingPetC1Harness.epoch, select: false
                )
                let pets = try await pets(store)
                let harness = FloatingPetC1Harness()
                let coordinator = harness.coordinator(pets)
                defer { coordinator.shutdown(); pets.shutdown() }
                coordinator.setEnabled(true)
                try await waitUntil { coordinator.isShowing }
                let frame = try XCTUnwrap(coordinator.surfaceFrame)
                let image = try XCTUnwrap(coordinator.content.sheet?.image)
                let pointer = CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.75)
                harness.buttonDown = true
                XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
                harness.pointer = CGPoint(x: pointer.x - 40, y: pointer.y + 12)
                coordinator.floatingPetDragMoved(to: harness.pointer)
                harness.time = harness.time.addingTimeInterval(0.04)
                if released {
                    harness.buttonDown = false
                    coordinator.floatingPetDragEnded(at: harness.pointer)
                    harness.time = harness.time.addingTimeInterval(0.04)
                }
                XCTAssertFalse(coordinator.dragMotionTransform(at: harness.time).isIdentity)
                let saved = coordinator.savedPlacement
                let placementWrites = harness.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count
                let oldMotionDate = harness.time
                switch reason {
                case "hidden": coordinator.setEnabled(false)
                case "occlusion": coordinator.content.isOccluded = true
                case "sheet":
                    pets.select(replacement.id)
                    try await waitUntil {
                        coordinator.content.sheet != nil && coordinator.content.sheet?.image !== image
                    }
                case "display":
                    harness.displays = [FloatingPetC1Harness.display(1, x: -100)]
                    harness.screenChanged()
                case "size": coordinator.setSize(.small)
                default: coordinator.shutdown()
                }
                try await drain()
                XCTAssertNil(coordinator.content.dragMotion, "\(reason), released=\(released)")
                XCTAssertTrue(coordinator.dragMotionTransform(at: oldMotionDate).isIdentity)
                XCTAssertEqual(coordinator.savedPlacement, saved, "Cancellation must not save a partial drag")
                if reason == "hidden" || reason == "shutdown" {
                    assertHidden(coordinator, harness)
                } else if reason == "display" || reason == "size" {
                    XCTAssertFalse(coordinator.isDragging)
                }
                switch reason {
                case "hidden": coordinator.setEnabled(true)
                case "occlusion": coordinator.content.isOccluded = false
                case "display":
                    harness.displays = [FloatingPetC1Harness.display(1, x: 0)]
                    harness.screenChanged()
                case "size": coordinator.setSize(.medium)
                default: break
                }
                try await drain()
                harness.time = harness.time.addingTimeInterval(2)
                harness.deliverOldTicks()
                harness.deliverOldMotionTicks()
                if !coordinator.isDragging {
                    coordinator.floatingPetDragMoved(to: .zero)
                    coordinator.floatingPetDragEnded(at: .zero)
                } else {
                    harness.pointer.x -= 5
                    coordinator.floatingPetDragMoved(to: harness.pointer)
                }
                try await drain()
                XCTAssertNil(coordinator.content.dragMotion, "Recovery/late callbacks cannot resume: \(reason), released=\(released)")
                XCTAssertTrue(coordinator.dragMotionTransform(at: harness.time).isIdentity)
                XCTAssertEqual(coordinator.savedPlacement, saved)
                XCTAssertEqual(harness.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count,
                               placementWrites, "No replay or cancelled-session placement write")
            }
        }
    }

    @MainActor
    func testDragMotionNewPressCancelsLandingAndOnlyNewThresholdStartsFreshPickup() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        let pointer = CGPoint(x: frame.midX, y: frame.midY)
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: pointer))
        harness.pointer = CGPoint(x: pointer.x - 30, y: pointer.y + 20)
        coordinator.floatingPetDragMoved(to: harness.pointer)
        harness.time = harness.time.addingTimeInterval(0.05)
        coordinator.floatingPetDragEnded(at: harness.pointer)
        harness.time = harness.time.addingTimeInterval(0.09)
        XCTAssertFalse(coordinator.dragMotionTransform(at: harness.time).isIdentity)
        let saved = coordinator.savedPlacement
        let home = coordinator.surfaceFrame
        let oldPickup = try XCTUnwrap(coordinator.content.dragMotion?.pickedUpAt)
        let nextPress = harness.pointer
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: nextPress))
        XCTAssertNil(coordinator.content.dragMotion)
        XCTAssertTrue(coordinator.dragMotionTransform(at: harness.time).isIdentity)
        coordinator.floatingPetDragMoved(to: CGPoint(x: nextPress.x - 2, y: nextPress.y))
        XCTAssertNil(coordinator.content.dragMotion, "A new click cannot resume the interrupted landing")
        XCTAssertEqual(coordinator.surfaceFrame, home)
        harness.time = harness.time.addingTimeInterval(0.01)
        coordinator.floatingPetDragMoved(to: CGPoint(x: nextPress.x - 3, y: nextPress.y))
        XCTAssertEqual(coordinator.content.dragMotion?.pickedUpAt, harness.time)
        XCTAssertNotEqual(coordinator.content.dragMotion?.pickedUpAt, oldPickup)
        XCTAssertNil(coordinator.content.dragMotion?.releasedAt)
        XCTAssertFalse(coordinator.dragMotionTransform(at: harness.time).isIdentity)
        XCTAssertEqual(coordinator.savedPlacement, saved)
        XCTAssertEqual(harness.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count, 1)
    }

    @MainActor
    private func startWalking(_ coordinator: FloatingPetCoordinator, _ harness: FloatingPetC1Harness) async throws {
        try await waitUntil { coordinator.isRoaming }
        harness.tickMotion(after: 0, interval: FloatingPetClock.roamInterval)
        XCTAssertNil(coordinator.roam.locomotion)
        harness.tickMotion(after: 1, interval: FloatingPetClock.roamInterval)
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertEqual(coordinator.content.state, .idle, "Stationary rest/target selection cannot show locomotion")
        harness.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(coordinator.roam.locomotion, .left)
        XCTAssertEqual(coordinator.content.state, .runningLeft)
    }

    @MainActor
    private func cycleAlignedWalk(
        _ pets: PetController, companion: Bool = false
    ) async throws -> (FloatingPetC1Harness, FloatingPetCoordinator, PetActivityLogStore, Date) {
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.companionExpectations = companion
        h.frequency = companion ? .frequent : .discreet
        // The real renderer phases the 1.06 s horizontal Run sprite on wall
        // time, not the beginning of each individual route. Start movement
        // at phase +0.15, well inside the established sprite cycle.
        let period = 1.06
        let epoch = FloatingPetC1Harness.epoch.timeIntervalSinceReferenceDate
        let cycle = Date(timeIntervalSinceReferenceDate: floor(epoch / period) * period)
        h.time = cycle.addingTimeInterval(0.15 - (companion ? 6.1 : 1.1))
        h.generatedAt = h.time
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        c.setEnabled(true)
        do {
            try await waitUntil { c.isShowing }
            c.setRoams(true)
            if companion { try await startCompanionWalk(c, h) }
            else { try await startWalking(c, h) }
        } catch {
            c.shutdown()
            throw error
        }
        XCTAssertEqual(h.time.timeIntervalSince(cycle), 0.15, accuracy: 0.000001)
        return (h, c, log, cycle)
    }

    @MainActor
    func testAutonomousWalkYieldsAtWallClockCycleBoundaryToLatestCopilotActor() async throws {
        for companion in [false, true] {
            let pets = try await pets(library(sparse: true))
            defer { pets.shutdown() }
            let (h, c, log, cycle) = try await cycleAlignedWalk(pets, companion: companion)
            defer { c.shutdown() }
            let arrival = cycle.addingTimeInterval(0.30)
            h.frame.sessions = [.init(rootWork: arrival)]
            try await publishLive(.workStarted, token: 1, after: arrival.timeIntervalSince(h.time), in: h)
            XCTAssertTrue(c.isRoaming)
            XCTAssertEqual(c.content.state, .runningLeft)
            XCTAssertEqual(c.content.provenance, .pet)
            XCTAssertEqual(c.reactionQueueSnapshot(at: h.time), .empty)
            var lastSample = cycle.addingTimeInterval(0.15)
            for phase in [0.34, 0.50, 0.66, 0.82, 1.00, 1.059] {
                let before = try XCTUnwrap(c.surfaceFrame)
                h.time = cycle.addingTimeInterval(phase)
                if phase == 0.66 {
                    h.frame.sessions[0].rootWork = h.time
                    try await publishLive(.workAdded, token: 2, after: 0, in: h)
                }
                h.tickMotion(interval: FloatingPetClock.roamInterval)
                let after = try XCTUnwrap(c.surfaceFrame)
                XCTAssertEqual(before.minX - after.minX, 20 * h.time.timeIntervalSince(lastSample), accuracy: 0.00001)
                XCTAssertEqual(after.minY, before.minY)
                XCTAssertEqual(c.content.state, .runningLeft)
                XCTAssertTrue(c.isRoaming)
                lastSample = h.time
            }
            XCTAssertEqual(log.log.entries.filter { $0.origin == .walk }.map(\.event), [.walkStarted])
            let pausedAt = try XCTUnwrap(c.surfaceFrame)
            let route = c.roam.phase
            // Commit a role change without a notification; a movement
            // deadline can beat the separately delivered activity callback.
            h.frame.sessions = [.init(childActors: [.init(role: .review, work: h.time)])]
            h.time = cycle.addingTimeInterval(1.061)
            h.generatedAt = h.time
            h.tickMotion(interval: FloatingPetClock.roamInterval)
            XCTAssertFalse(c.isRoaming)
            XCTAssertNil(c.roam.locomotion)
            XCTAssertEqual(c.roam.phase, route, "The walking route is paused, not finished")
            XCTAssertEqual(c.surfaceFrame, pausedAt, "The first movement tick after the cycle must not move")
            XCTAssertEqual(c.content.state, .review)
            XCTAssertEqual(c.content.provenance, .copilot(.sessionLog))
            XCTAssertEqual(log.log.entries.filter { $0.origin == .walk }.map(\.event),
                           [.walkStarted, .walkPaused(.copilotActive)])
            h.deliverOldMotionTicks()
            XCTAssertEqual(c.surfaceFrame, pausedAt)
            XCTAssertNil(c.content.acknowledgment)
        }
    }

    @MainActor
    func testWalkingContinuesWithoutPauseIfCopilotEndsBeforeItsCycleBoundary() async throws {
        for notifiedEnd in [true, false] {
            let pets = try await pets(library())
            defer { pets.shutdown() }
            let (h, c, log, cycle) = try await cycleAlignedWalk(pets)
            defer { c.shutdown() }
            let expiry = cycle.addingTimeInterval(0.70)
            h.time = cycle.addingTimeInterval(0.30)
            h.generatedAt = h.time
            // The second episode reaches the real log-only freshness
            // limit mid-cycle with no new snapshot or activity notification.
            h.frame.sessions = [.init(rootWork: notifiedEnd ? h.time : expiry.addingTimeInterval(-600))]
            h.activityChanges.send(())
            try await drain()
            XCTAssertTrue(c.isRoaming)
            XCTAssertEqual(c.content.state, .runningLeft)
            if notifiedEnd {
                h.time = expiry
                h.frame.sessions[0].rootShutdown = h.time
                h.generatedAt = h.time
                h.activityChanges.send(())
                try await drain()
            }
            var lastSample = cycle.addingTimeInterval(0.15)
            for phase in (notifiedEnd ? [0.75, 0.90, 1.03, 1.08] : [0.34, 0.50, 0.66, 0.82, 0.96, 1.08]) {
                let before = try XCTUnwrap(c.surfaceFrame)
                h.time = cycle.addingTimeInterval(phase)
                h.tickMotion(interval: FloatingPetClock.roamInterval)
                let after = try XCTUnwrap(c.surfaceFrame)
                let expected = 20 * min(0.2, h.time.timeIntervalSince(lastSample))
                XCTAssertEqual(before.minX - after.minX, expected, accuracy: 0.00001, "notifiedEnd=\(notifiedEnd), phase=\(phase)")
                XCTAssertTrue(c.isRoaming, "notifiedEnd=\(notifiedEnd), phase=\(phase)")
                XCTAssertEqual(c.content.state, .runningLeft, "notifiedEnd=\(notifiedEnd), phase=\(phase)")
                lastSample = h.time
            }
            XCTAssertEqual(log.log.entries.filter { $0.origin == .walk }.map(\.event), [.walkStarted],
                           "Work which ended before the boundary must not pause or restart an active walk")
        }
    }

    @MainActor
    func testWalkYieldStillStopsImmediatelyForReduceMotionHoverDragAndHealth() async throws {
        let cases: [(String, PetActivityLogReason)] = [
            ("reduce motion", .reduceMotion), ("hover", .pointer), ("drag", .pointer), ("health", .statusRow),
        ]
        for (gate, reason) in cases {
            let pets = try await pets(library(sparse: true))
            defer { pets.shutdown() }
            let (h, c, log, cycle) = try await cycleAlignedWalk(pets)
            defer { c.shutdown() }
            let arrival = cycle.addingTimeInterval(0.30)
            h.frame.sessions = [.init(rootWork: arrival)]
            try await publishLive(.workStarted, token: 1, after: arrival.timeIntervalSince(h.time), in: h)
            XCTAssertTrue(c.isRoaming, gate)
            let moving = try XCTUnwrap(c.surfaceFrame)
            h.time = cycle.addingTimeInterval(0.47) // still before the qualified walk boundary
            switch gate {
            case "reduce motion":
                h.reducesMotion = true
                h.reduceMotionChanges.send(())
                try await drain()
            case "hover":
                h.pointer = CGPoint(x: moving.midX, y: moving.midY)
                // Click-through hover (button pressed elsewhere): exercise
                // the hit probe without triggering a greeting or a drag.
                h.setNonPrimaryButton(1, down: true)
                h.probe()
                XCTAssertFalse(c.capturesPointer)
            case "drag":
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: CGPoint(x: moving.midX, y: moving.midY)))
                XCTAssertTrue(c.isDragging)
            default:
                h.frame.ingestionPaused = true
                h.generatedAt = h.time
                h.activityChanges.send(())
                try await drain()
                XCTAssertTrue(c.content.isHealthRow)
                XCTAssertEqual(c.content.state, .failed)
            }
            XCTAssertFalse(c.isRoaming, "Safety cannot wait for the sprite boundary: \(gate)")
            XCTAssertNil(c.roam.locomotion, gate)
            XCTAssertEqual(c.content.state, gate == "health" ? .failed : .running, gate)
            XCTAssertEqual(log.log.entries.filter { $0.origin == .walk }.map(\.event),
                           [.walkStarted, .walkPaused(reason)], gate)
            if gate == "health" {
                let schedule = try XCTUnwrap(c.animationSchedule(at: h.time))
                XCTAssertNil(schedule.current)
                XCTAssertNil(schedule.underlying)
                XCTAssertNil(schedule.next)
                XCTAssertEqual(schedule.pending, [])
                XCTAssertEqual(schedule.paused.map(\.row), [.runningLeft])
                XCTAssertEqual(schedule.paused.map(\.source), [.pet])
            }
            h.deliverOldMotionTicks()
            XCTAssertEqual(c.surfaceFrame, moving, gate)
        }
    }

    // Companion tests opt in explicitly; the Beta.7 interval/legacy fixtures
    // above and below still exercise the activity source's default false flag.
    @MainActor
    func testCombinedActionsDuringCompanionWalkRestartFreshRestAtShiftedHomeWithoutSaving() async throws {
        for pause in [6.0, 10.0] {
            for row in [PetAnimationState.waving, .runningLeft] {
                let store = try await library()
                let pets = try await pets(store)
                let harness = FloatingPetC1Harness()
                harness.frame = .empty
                harness.companionExpectations = true
                harness.frequency = .frequent
                harness.companionPause = pause
                harness.defaults.values = [
                    FloatingPetPreference.enabledKey: true,
                    FloatingPetPreference.roamsKey: true
                ]
                let coordinator = harness.coordinator(pets)
                defer { coordinator.shutdown(); pets.shutdown() }
                try await waitUntil { coordinator.isShowing && coordinator.isRoaming }
                let home = try XCTUnwrap(coordinator.homeFrame)
                let archive = await store.snapshot
                let activity = harness.frame
                companionStep(in: harness)
                companionStep(after: pause, in: harness)
                XCTAssertEqual(coordinator.surfaceFrame, home, "Choosing a walk is stationary")
                companionStep(after: 0.125, in: harness)
                let walking = try XCTUnwrap(coordinator.surfaceFrame)
                XCTAssertEqual(walking.minX, home.minX - 2.5, accuracy: 0.00001)
                XCTAssertEqual(coordinator.roam.locomotion, .left)
                XCTAssertEqual(coordinator.content.state, .runningLeft)
                XCTAssertEqual(harness.companionDrawCount, 1)
                XCTAssertEqual(harness.randomRanges, [6...10, 0...1, 0...56])
                XCTAssertEqual(harness.activeMotionTicks.count, 2)
                let interruptedTickID = try XCTUnwrap(harness.activeMotionTicks.keys.first {
                    harness.motionIntervals[$0] == FloatingPetClock.roamInterval
                })
                let interruptedTick = try XCTUnwrap(harness.activeMotionTicks[interruptedTickID])
                let start = harness.time
                let draws = harness.randomRanges
                let runs = row == .runningLeft
                XCTAssertTrue(coordinator.playAction(row))
                XCTAssertEqual(coordinator.surfaceFrame, walking, "Preview starts at the actual walking offset")
                XCTAssertFalse(coordinator.isRoaming)
                XCTAssertNil(harness.activeMotionTicks[interruptedTickID], "The old movement owner is cancelled")
                let oldEnd = try XCTUnwrap(harness.activeTicks[harness.tickerIntervals.count - 1])
                let oldRunTick = runs ? harness.activeMotionTicks[harness.motionIntervals.count - 1] : nil
                let preview = try XCTUnwrap(coordinator.content.acknowledgment)
                XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(preview)])
                // Binary-exact dates exercise all three seconds without rounding
                // through the manual Run's 0.2 s maximum-step cap.
                for step in 1...24 {
                    harness.time = start.addingTimeInterval(Double(step) / 8)
                    interruptedTick()
                    harness.tickMotion(interval: FloatingPetClock.roamInterval)
                    let frame = try XCTUnwrap(coordinator.surfaceFrame)
                    XCTAssertEqual(frame.minX, walking.minX - (runs ? CGFloat(step) * 5 : 0), accuracy: 0.00001)
                    XCTAssertEqual(frame.minY, home.minY)
                    XCTAssertEqual(frame.size, home.size)
                    XCTAssertTrue(harness.displays[0].visibleFrame.contains(frame))
                    XCTAssertEqual(harness.randomRanges, draws, "Preview never decides or resumes the interrupted walk")
                    if step < 24 {
                        XCTAssertEqual(coordinator.playingAction, row)
                        XCTAssertEqual(coordinator.content.acknowledgment?.state(at: harness.time), row)
                        XCTAssertEqual(harness.activeMotionTicks.count, runs ? 2 : 1, "Pointer probe plus at most one movement owner")
                        XCTAssertEqual(harness.activeMotionTicks.keys.filter {
                            harness.motionIntervals[$0] == FloatingPetClock.roamInterval
                        }.count, runs ? 1 : 0)
                    }
                }
                harness.time = cueEnd(preview).addingTimeInterval(0.001)
                harness.tickCue()
                let endedAt = harness.time
                let shiftedHome = try XCTUnwrap(coordinator.surfaceFrame)
                XCTAssertEqual(shiftedHome.minX, walking.minX - (runs ? 120 : 0), accuracy: 0.00001)
                XCTAssertNotEqual(shiftedHome, home)
                XCTAssertEqual(coordinator.homeFrame, shiftedHome, "Even Wave folds the unsaved walk into the transient home")
                XCTAssertEqual(coordinator.roam.offset, 0)
                XCTAssertEqual(coordinator.roam.phase, .resting(until: nil))
                XCTAssertNil(coordinator.roam.lastStep)
                XCTAssertNil(coordinator.roam.locomotion)
                XCTAssertNil(coordinator.playingAction)
                XCTAssertNil(coordinator.content.acknowledgment)
                XCTAssertNil(coordinator.content.resumingCue)
                XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
                XCTAssertTrue(coordinator.isRoaming)
                XCTAssertEqual(harness.activeActivityTickCount, 1)
                XCTAssertEqual(harness.activeMotionTicks.count, 2)
                oldEnd()
                oldRunTick?()
                XCTAssertEqual(coordinator.surfaceFrame, shiftedHome, "Cancelled preview callbacks cannot snap or catch up")
                companionStep(in: harness)
                let opportunity = endedAt.addingTimeInterval(pause)
                XCTAssertEqual(coordinator.roam.phase, .resting(until: opportunity))
                XCTAssertEqual(harness.randomRanges, draws + [6...10], "One fresh 6–10 s rest, with no new choice")
                for elapsed in [1.0, 3.0, pause - 0.125] {
                    harness.time = endedAt.addingTimeInterval(elapsed)
                    harness.generatedAt = harness.time
                    harness.tick()
                    harness.tickMotion(interval: FloatingPetClock.roamInterval)
                    XCTAssertEqual(coordinator.surfaceFrame, shiftedHome)
                    XCTAssertEqual(coordinator.roam.offset, 0)
                    XCTAssertNil(coordinator.roam.locomotion)
                    XCTAssertEqual(coordinator.content.state, .idle)
                    XCTAssertNil(coordinator.content.acknowledgment)
                    XCTAssertEqual(harness.companionDrawCount, 1)
                    XCTAssertEqual(harness.randomRanges, draws + [6...10])
                    XCTAssertEqual(harness.activeMotionTicks.count, 2)
                    XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
                }
                harness.time = opportunity
                companionStep(in: harness)
                XCTAssertEqual(harness.companionDrawCount, 2, "Only the exact fresh-rest boundary takes the next draw")
                XCTAssertEqual(harness.randomRanges.count, draws.count + 3, "One rest, one coin, one new target")
                XCTAssertEqual(coordinator.surfaceFrame, shiftedHome, "The new decision is stationary")
                XCTAssertNil(coordinator.roam.locomotion)
                companionStep(after: 0.125, in: harness)
                XCTAssertEqual(try XCTUnwrap(coordinator.surfaceFrame).minX, shiftedHome.minX - 2.5, accuracy: 0.00001)
                XCTAssertEqual(coordinator.homeFrame, shiftedHome)
                XCTAssertEqual(coordinator.roam.locomotion, .left)
                XCTAssertEqual(harness.frame, activity)
                XCTAssertNil(coordinator.savedPlacement)
                XCTAssertNil(FloatingPetPreference.loadPlacement(defaults: harness.defaults))
                XCTAssertTrue(harness.defaults.writes.isEmpty)

                // A new-sized home must end the next preview before dropping its
                // old shift; the companion restart helper must not restore it.
                let cancelStart = harness.time
                XCTAssertTrue(coordinator.playAction(row))
                let cancelledEnd = try XCTUnwrap(harness.activeTicks[harness.tickerIntervals.count - 1])
                let cancelledRun = runs ? harness.activeMotionTicks[harness.motionIntervals.count - 1] : nil
                harness.tickMotion(after: 0.125, interval: FloatingPetClock.roamInterval)
                coordinator.setSize(.large)
                let newHome = try XCTUnwrap(FloatingPetPlacement.frame(
                    in: harness.displays[0].visibleFrame, size: FloatingPetSize.large.points
                ))
                XCTAssertEqual(coordinator.homeFrame, newHome)
                XCTAssertEqual(coordinator.surfaceFrame, newHome, "New geometry discards every old unsaved shift")
                XCTAssertEqual(coordinator.roam.offset, 0)
                XCTAssertNil(coordinator.playingAction)
                XCTAssertNil(coordinator.content.acknowledgment)
                XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
                XCTAssertEqual(harness.activeMotionTicks.count, 2, "Only the new companion clock and pointer probe")
                harness.time = cancelStart.addingTimeInterval(3)
                cancelledEnd()
                cancelledRun?()
                XCTAssertEqual(coordinator.surfaceFrame, newHome)
                XCTAssertEqual(harness.defaults.writes.map(\.key), [FloatingPetPreference.sizeKey])
                XCTAssertFalse(harness.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
                let after = await store.snapshot
                XCTAssertEqual(after, archive)
            }
        }
    }

    @MainActor
    private func companionStep(after seconds: TimeInterval = 0, in harness: FloatingPetC1Harness) {
        harness.time = harness.time.addingTimeInterval(seconds)
        harness.generatedAt = harness.time // A committed heartbeat, not a new live event.
        harness.tickMotion(interval: FloatingPetClock.roamInterval)
    }

    @MainActor
    private func startCompanionWalk(
        _ coordinator: FloatingPetCoordinator, _ harness: FloatingPetC1Harness
    ) async throws {
        try await waitUntil { coordinator.isRoaming }
        companionStep(in: harness)
        companionStep(after: 6, in: harness)
        XCTAssertEqual(coordinator.content.state, .idle, "The decision step is stationary")
        XCTAssertNil(coordinator.roam.locomotion)
        companionStep(after: 0.1, in: harness)
        XCTAssertEqual(coordinator.roam.locomotion, .left)
        XCTAssertEqual(coordinator.content.state, .runningLeft)
        XCTAssertEqual(harness.companionDrawCount, 1)
    }

    func testCompanionChoiceBoundaryUsesOneCoinOnlyAfterSixToTenSecondPause() {
        for pause in [6.0, 10.0] {
            for coin in [0.0, 0.499_999, 0.5, 1.0] {
                var roam = FloatingPetRoamState()
                var draws: [ClosedRange<Double>] = []
                let origin = FloatingPetC1Harness.epoch
                func step(_ seconds: Double) -> FloatingPetLifeChoice? {
                    roam.step(
                        now: origin.addingTimeInterval(seconds), range: -80...24,
                        configuration: FloatingPetC1Harness.roaming, companion: true,
                        random: { range in
                            draws.append(range)
                            if range == 6...10 { return pause }
                            return range == 0...1 ? coin : range.lowerBound
                        }
                    )
                }
                XCTAssertNil(step(0))
                XCTAssertEqual(draws, [6...10])
                XCTAssertFalse(roam.isOpportunityDue(at: origin.addingTimeInterval(pause - 0.001)))
                XCTAssertNil(step(pause - 0.001))
                XCTAssertEqual(draws, [6...10], "No coin during the rest")
                XCTAssertTrue(roam.isOpportunityDue(at: origin.addingTimeInterval(pause)))
                XCTAssertEqual(step(pause), coin < 0.5 ? .walk : .idle)
                XCTAssertEqual(roam.offset, 0, "Choosing never moves")
                XCTAssertNil(roam.locomotion)
                XCTAssertEqual(draws, coin < 0.5 ? [6...10, 0...1, 0...56] : [6...10, 0...1])
                XCTAssertNil(step(pause + 0.1))
                XCTAssertEqual(draws.filter { $0 == 0...1 }.count, 1)
                if coin < 0.5 {
                    XCTAssertEqual(roam.offset, -2, accuracy: 0.00001)
                    XCTAssertEqual(roam.locomotion, .left)
                } else {
                    XCTAssertEqual(roam.phase, .living)
                    XCTAssertEqual(roam.offset, 0)
                    roam.endLife(now: origin.addingTimeInterval(pause + 3), random: {
                        draws.append($0)
                        return pause
                    })
                    let count = draws.count
                    roam.endLife(now: origin.addingTimeInterval(pause + 3), random: {
                        draws.append($0)
                        return pause
                    })
                    XCTAssertEqual(draws.count, count, "Ending an Idle life is idempotent")
                    XCTAssertEqual(roam.phase, .resting(until: origin.addingTimeInterval(pause * 2 + 3)))
                }
            }
        }
    }

    func testCompanionNoWalkRoomFallsBackToIdleWithoutDestinationOrRepeatedDraws() {
        let ranges: [ClosedRange<CGFloat>] = [0...0, -10...10]
        for range in ranges {
            var roam = FloatingPetRoamState()
            var draws: [ClosedRange<Double>] = []
            for seconds in [0.0, 6, 6.1, 7, 9] {
                let choice = roam.step(
                    now: FloatingPetC1Harness.epoch.addingTimeInterval(seconds), range: range,
                    companion: true, random: { draws.append($0); return $0.lowerBound }
                )
                XCTAssertEqual(choice, seconds == 6 ? .idle : nil)
                XCTAssertEqual(roam.offset, 0)
                XCTAssertNil(roam.locomotion)
            }
            XCTAssertEqual(draws, [6...10, 0...1], "No room consumes the opportunity, without a destination draw")
            XCTAssertEqual(roam.phase, .living)
        }
    }

    @MainActor
    func testCompanionIdleWalkIsRealBoundedAndDecisionRestDoesNotFabricateActivity() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.frame = .empty
        harness.companionExpectations = true
        harness.frequency = .frequent
        harness.companionCoin = 0.499_999
        let before = harness.frame
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        let home = try XCTUnwrap(coordinator.homeFrame)
        companionStep(in: harness)
        companionStep(after: 5.999, in: harness)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertEqual(harness.companionDrawCount, 0)
        let presentations = harness.presentationDates.count
        companionStep(after: 0.001, in: harness)
        XCTAssertEqual(harness.presentationDates.count, presentations + 1, "Re-resolve factual activity before deciding")
        XCTAssertEqual(harness.companionDrawCount, 1)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(coordinator.content.state, .idle)
        for _ in 0..<40 {
            let previous = try XCTUnwrap(coordinator.surfaceFrame)
            companionStep(after: 0.2, in: harness)
            let moved = try XCTUnwrap(coordinator.surfaceFrame)
            XCTAssertEqual(moved.minY, home.minY)
            XCTAssertEqual(moved.size, home.size)
            XCTAssertTrue(harness.displays[0].visibleFrame.contains(moved))
            XCTAssertLessThanOrEqual(abs(moved.minX - home.minX), 80.00001)
            XCTAssertLessThanOrEqual(abs(moved.minX - previous.minX), 4.00001)
            XCTAssertEqual(coordinator.content.state, moved == previous ? .idle : .runningLeft)
            XCTAssertNil(coordinator.content.acknowledgment)
        }
        XCTAssertNotEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(harness.companionDrawCount, 1, "No second opportunity during walking or the following short rest")
        XCTAssertEqual(harness.frame, before, "Movement cannot mutate status, marks, reactions or live events")
        let factual = PetActivityResolver.resolve(
            frame: harness.frame, generatedAt: harness.generatedAt,
            pollIntervalSeconds: harness.pollInterval, now: harness.time
        )
        XCTAssertEqual(factual.state, .idle)
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 0)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(harness.activeMotionTicks.count, 2, "One movement clock plus the existing pointer probe")
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertNil(coordinator.savedPlacement)
        XCTAssertEqual(harness.defaults.writes.map(\.key), [
            FloatingPetPreference.enabledKey, FloatingPetPreference.roamsKey
        ])
    }

    @MainActor
    func testCompanionDueMovementTickObservesUnannouncedVerifiedEventBeforeRandomChoice() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.frame = .empty
        harness.completionReactions = true
        harness.companionExpectations = true
        harness.frequency = .frequent
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        let home = try XCTUnwrap(coordinator.homeFrame)
        companionStep(in: harness)
        XCTAssertEqual(harness.randomRanges, [6...10])

        // Commit the fresh token without publishing activityChanges or
        // firing the activity clock: only the due movement tick can see it.
        harness.time = harness.time.addingTimeInterval(6)
        harness.generatedAt = harness.time
        harness.frame.liveEvents.append(.init(kind: .subagentCompleted, at: harness.time, token: 1))
        harness.frame.reactions.append(.init(kind: .subagentCompleted, at: harness.time, token: 1))
        XCTAssertTrue(coordinator.roam.isOpportunityDue(at: harness.time))
        XCTAssertNil(coordinator.content.acknowledgment)
        let presentations = harness.presentationDates.count
        harness.tickMotion(interval: FloatingPetClock.roamInterval)

        let cue = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(harness.presentationDates.count, presentations + 1)
        XCTAssertEqual(cue.row, .jumping)
        XCTAssertEqual(cue.startedAt, harness.time)
        XCTAssertEqual(cue.duration, 3.36, accuracy: 0.000001)
        XCTAssertEqual(harness.randomRanges, [6...10], "The verified event wins before the 0...1 draw")
        XCTAssertEqual(harness.companionDrawCount, 0)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(coordinator.roam.offset, 0)
        XCTAssertEqual(coordinator.roam.phase, .resting(until: cue.startedAt))
        XCTAssertNotEqual(coordinator.roam.phase, .living)
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertNil(coordinator.roam.lastStep)
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertEqual(harness.activeMotionTicks.count, 1, "Only the pointer probe survives the event")
        XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(cue)])
        XCTAssertEqual(cue.state(at: cueEnd(cue).addingTimeInterval(-0.001)), .jumping)
        XCTAssertNil(cue.state(at: cueEnd(cue)))

        harness.tickCue(after: 3.361)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertTrue(coordinator.isRoaming)
        companionStep(after: 1, in: harness)
        XCTAssertEqual(coordinator.surfaceFrame, home, "A late first resumed tick only records time")
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertEqual(harness.companionDrawCount, 0)
        companionStep(after: 0.1, in: harness)
        XCTAssertEqual(harness.randomRanges, [6...10, 0...1, 0...56])
        XCTAssertEqual(harness.companionDrawCount, 1, "Exactly one new eligible opportunity after recovery")
        XCTAssertEqual(coordinator.surfaceFrame, home, "The new walk decision is stationary")
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertNotEqual(coordinator.roam.phase, .living)
        XCTAssertNil(coordinator.content.acknowledgment, "The same committed token cannot replay")
        companionStep(after: 0.1, in: harness)
        let moved = try XCTUnwrap(coordinator.surfaceFrame)
        XCTAssertEqual(moved.minX, home.minX - 2, accuracy: 0.00001)
        XCTAssertEqual(moved.minY, home.minY)
        XCTAssertEqual(coordinator.roam.locomotion, .left)
        XCTAssertTrue(harness.displays[0].visibleFrame.contains(moved))
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertEqual(harness.companionDrawCount, 1)
        XCTAssertEqual(harness.frame.liveEvents.count, 1)
        XCTAssertEqual(harness.frame.reactions.count, 1, "The renderer never mutates the source batch")
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 0)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(harness.activeMotionTicks.count, 2)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertFalse(harness.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
    }

    @MainActor
    func testCompanionFactualIdleWalkThenStationaryLifeHasSingleClockAndChoicePerOpportunity() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.companionExpectations = true
        harness.frequency = .frequent
        harness.frame = .empty // Real resolver Idle; no synthetic status override.
        harness.companionCoin = 0
        harness.ambientLife = 3
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        let home = try XCTUnwrap(coordinator.homeFrame)
        XCTAssertNil(harness.statusOverride)
        XCTAssertEqual(PetActivityResolver.resolve(
            frame: harness.frame, generatedAt: harness.generatedAt,
            pollIntervalSeconds: harness.pollInterval, now: harness.time
        ).state, .idle)
        try await startCompanionWalk(coordinator, harness)
        for _ in 0..<20 {
            let before = try XCTUnwrap(coordinator.surfaceFrame)
            companionStep(after: 0.2, in: harness)
            let moved = try XCTUnwrap(coordinator.surfaceFrame)
            XCTAssertEqual(moved.minY, home.minY)
            XCTAssertEqual(moved.size, home.size)
            XCTAssertTrue(harness.displays[0].visibleFrame.contains(moved))
            XCTAssertLessThanOrEqual(abs(moved.minX - home.minX), 80.00001)
            XCTAssertLessThanOrEqual(abs(moved.minX - before.minX), 4.00001)
            XCTAssertLessThan(moved.minX, before.minX)
            XCTAssertEqual(coordinator.content.state, .runningLeft)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertEqual(harness.companionDrawCount, 1)
        }
        let stationary = try XCTUnwrap(coordinator.surfaceFrame)
        XCTAssertEqual(stationary.minX, home.minX - 80, accuracy: 0.00001)
        guard case .resting(let opportunity?) = coordinator.roam.phase else {
            XCTFail("The completed bounded walk must begin the next companion rest")
            return
        }
        companionStep(in: harness)
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertEqual(coordinator.content.state, .idle)
        harness.companionCoin = 0.5
        harness.time = opportunity.addingTimeInterval(-0.001)
        harness.generatedAt = harness.time
        harness.tickMotion(interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(harness.companionDrawCount, 1)
        XCTAssertNil(coordinator.content.acknowledgment)
        harness.time = opportunity
        harness.generatedAt = harness.time
        harness.tickMotion(interval: FloatingPetClock.roamInterval)
        let life = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(life.row, .idle)
        XCTAssertEqual(life.startedAt, opportunity)
        XCTAssertEqual(life.duration, 3)
        XCTAssertEqual(coordinator.roam.phase, .living)
        XCTAssertEqual(coordinator.surfaceFrame, stationary)
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertEqual(harness.randomRanges, [6...10, 0...1, 0...56, 6...10, 0...1, 3...10])
        companionStep(after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, life)
        XCTAssertEqual(coordinator.surfaceFrame, stationary)
        XCTAssertEqual(harness.companionDrawCount, 2)
        XCTAssertEqual(harness.ambientSamples, 1)

        harness.time = life.startedAt.addingTimeInterval(life.duration)
        harness.generatedAt = harness.time
        harness.tickCue()
        companionStep(in: harness)
        guard case .resting(let nextOpportunity?) = coordinator.roam.phase else {
            XCTFail("The ended Idle life must begin one new companion rest")
            return
        }
        XCTAssertEqual(nextOpportunity, harness.time.addingTimeInterval(6))
        let oldIntervalBoundary = FloatingPetC1Harness.epoch.addingTimeInterval(20)
        XCTAssertLessThan(harness.time, oldIntervalBoundary)
        XCTAssertLessThan(oldIntervalBoundary, nextOpportunity)
        harness.time = oldIntervalBoundary
        harness.generatedAt = harness.time
        harness.tick() // Exercise the old 20 s ambient interval's activity check.
        harness.tickMotion(interval: FloatingPetClock.roamInterval)
        XCTAssertNil(coordinator.content.acknowledgment, "The old interval cannot start a parallel life during companion rest")
        XCTAssertEqual(coordinator.surfaceFrame, stationary)
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertEqual(harness.companionDrawCount, 2)
        XCTAssertEqual(harness.ambientSamples, 1)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertEqual(harness.activeTicks.count, 1)
        XCTAssertEqual(harness.tickerIntervals, [5, 3], "Only the existing activity clock and one life deadline")
        harness.time = nextOpportunity
        harness.generatedAt = harness.time
        harness.tickMotion(interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(harness.companionDrawCount, 3)
        XCTAssertEqual(harness.ambientSamples, 2)
        XCTAssertEqual(coordinator.content.acknowledgment?.startedAt, nextOpportunity)
        XCTAssertEqual(coordinator.roam.phase, .living)
        XCTAssertEqual(coordinator.surfaceFrame, stationary)
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(harness.activeMotionTicks.count, 2)
        XCTAssertEqual(harness.activeCueDeadlines, [nextOpportunity.addingTimeInterval(3)])
        XCTAssertEqual(harness.frame, .empty, "Companion life cannot fabricate any Copilot activity")
        XCTAssertNil(coordinator.savedPlacement)
        XCTAssertFalse(harness.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
    }

    @MainActor
    func testCompanionVerifiedEightSecondReactionsPauseWalkingAndResumeWithoutCatchUpOrDraw() async throws {
        for minimum in [8.0, 5.0] {
            let pets = try await pets(library())
            defer { pets.shutdown() }
            let (harness, coordinator, _, cycle) = try await cycleAlignedWalk(pets, companion: true)
            defer { coordinator.shutdown() }
            harness.minimumReactionDuration = minimum
            harness.completionReactions = true
            let phase = coordinator.roam.phase
            let draws = harness.randomRanges
            try await publishLive(.subagentCompleted, token: 1, after: 0.4, in: harness)
            let boundary = cycle.addingTimeInterval(1.06)
            XCTAssertEqual(harness.activeCueDeadlines.count, 1)
            // At this wall-clock date, (cycle + period) and the next
            // cycle index times the period can round one Date ULP apart.
            XCTAssertEqual(try XCTUnwrap(harness.activeCueDeadlines.first).timeIntervalSince(boundary),
                           0, accuracy: 0.000001)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertEqual(coordinator.content.provenance, .pet)
            let earlier = try XCTUnwrap(coordinator.surfaceFrame)
            harness.time = boundary.addingTimeInterval(-0.001)
            companionStep(in: harness)
            XCTAssertTrue(coordinator.isRoaming, "Copilot must not cut the still-visible walking cycle")
            XCTAssertEqual(coordinator.content.state, .runningLeft)
            let paused = try XCTUnwrap(coordinator.surfaceFrame)
            XCTAssertLessThan(paused.minX, earlier.minX)
            harness.time = boundary.addingTimeInterval(0.001)
            harness.generatedAt = harness.time
            harness.tickCue()
            let event = try XCTUnwrap(coordinator.content.acknowledgment)
            XCTAssertEqual(event.row, .jumping)
            XCTAssertEqual(event.startedAt, harness.time)
            XCTAssertEqual(event.duration, minimum == 8 ? 8.4 : 5.04, accuracy: 0.000001)
            XCTAssertFalse(coordinator.isRoaming)
            XCTAssertNil(coordinator.roam.locomotion)
            XCTAssertEqual(coordinator.content.state, .idle)
            XCTAssertEqual(coordinator.roam.phase, phase)
            XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(event)])
            companionStep(after: event.duration - 0.001, in: harness)
            XCTAssertEqual(event.state(at: harness.time), .jumping)
            XCTAssertEqual(coordinator.surfaceFrame, paused)
            XCTAssertEqual(harness.randomRanges, draws)
            harness.tickCue(after: 0.002)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertTrue(coordinator.isRoaming)
            companionStep(after: 0.2, in: harness)
            XCTAssertEqual(coordinator.surfaceFrame, paused, "First resumed step only records time")
            XCTAssertNil(coordinator.roam.locomotion)
            companionStep(after: 0.1, in: harness)
            XCTAssertEqual(coordinator.surfaceFrame?.minX ?? 0, paused.minX - 2, accuracy: 0.00001)
            XCTAssertEqual(coordinator.content.state, .runningLeft)
            XCTAssertEqual(harness.randomRanges, draws, "Resume keeps the target and never redraws")
            harness.tick()
            XCTAssertNil(coordinator.content.acknowledgment, "An unchanged token cannot replay")
            XCTAssertEqual(harness.frame.liveEvents.count, 1)
            XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 0)
            XCTAssertEqual(harness.activeMotionTicks.count, 2)
            XCTAssertFalse(harness.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
        }
    }

    @MainActor
    func testCompanionIdleLifeUsesSingleOpportunityAndResumesBetaSevenLifeWithoutRedraw() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.frame = .empty
        harness.completionReactions = true
        harness.companionExpectations = true
        harness.frequency = .frequent
        harness.companionCoin = 0.5
        harness.ambientLife = 9
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        companionStep(in: harness)
        companionStep(after: 6, in: harness)
        let start = harness.time
        let idle = try XCTUnwrap(coordinator.content.acknowledgment)
        let home = coordinator.surfaceFrame
        XCTAssertEqual(idle.row, .idle)
        XCTAssertEqual(idle.duration, 9)
        XCTAssertEqual(coordinator.roam.phase, .living)
        XCTAssertEqual(harness.randomRanges, [6...10, 0...1, 3...10])
        try await publishLive(.subagentCompleted, token: 1, after: 4.4, in: harness)
        let event = try XCTUnwrap(coordinator.content.acknowledgment)
        let resumed = try XCTUnwrap(coordinator.content.resumingCue)
        XCTAssertEqual(event.row, .jumping)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertEqual(resumed.frameIndex(at: cueEnd(event)), idle.frameIndex(at: event.startedAt))
        XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(event)])
        harness.tickCue(after: 3.361)
        XCTAssertEqual(coordinator.content.acknowledgment, resumed)
        XCTAssertTrue(coordinator.isRoaming)
        companionStep(in: harness)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(harness.randomRanges, [6...10, 0...1, 3...10], "Paused life resumes without any new random sample")
        let expiry = cueEnd(resumed)
        tickActivity(after: expiry.timeIntervalSince(harness.time) - 0.001, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, resumed)
        harness.tickCue(after: 0.002)
        XCTAssertEqual(harness.time.timeIntervalSince(start), 12.361, accuracy: 0.000001)
        XCTAssertNil(coordinator.content.acknowledgment)
        companionStep(in: harness)
        XCTAssertEqual(coordinator.roam.phase, .resting(until: harness.time.addingTimeInterval(6)))
        tickActivity(after: 2, in: harness) // The old 20-second ambient clock must not start a life.
        XCTAssertNil(coordinator.content.acknowledgment)
        companionStep(after: 3.999, in: harness)
        XCTAssertEqual(harness.companionDrawCount, 1)
        companionStep(after: 0.001, in: harness)
        XCTAssertEqual(harness.companionDrawCount, 2)
        XCTAssertEqual(harness.ambientSamples, 2)
        XCTAssertEqual(coordinator.content.acknowledgment?.startedAt, harness.time)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(harness.activeMotionTicks.count, 2)
        XCTAssertEqual(harness.activeCueDeadlines, [harness.time.addingTimeInterval(9)])
        XCTAssertEqual(harness.frame.liveEvents.count, 1)
        XCTAssertEqual(harness.frame.reactions.count, 1)
        XCTAssertNil(coordinator.savedPlacement)
        XCTAssertFalse(harness.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
    }

    @MainActor
    func testCompanionIdleSuppressionDropsBlockedEventsAndResumesSafelyWithoutPlacementWrites() async throws {
        // Hover effects are covered separately: unlike these safety gates,
        // hover never suppresses a factual completion after the mouse cycle.
        for reason in ["reduceMotion", "occlusion", "drag", "busy", "hidden", "paused", "stale", "startup"] {
            let pets = try await pets(
                library(sparse: true),
                transport: reason == "busy" ? FloatingPetC1HeldTransport.self : FloatingPetC1BlockedTransport.self
            )
            let harness = FloatingPetC1Harness()
            harness.frame = .empty
            harness.completionReactions = true
            harness.companionExpectations = true
            harness.frequency = .frequent
            let coordinator = harness.coordinator(pets)
            defer {
                if reason == "busy" { FloatingPetC1HeldTransport.fail() }
                coordinator.shutdown()
                pets.shutdown()
            }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            coordinator.setRoams(true)
            try await startCompanionWalk(coordinator, harness)
            let paused = try XCTUnwrap(coordinator.surfaceFrame)
            switch reason {
            case "reduceMotion":
                harness.reducesMotion = true
                harness.reduceMotionChanges.send(())
            case "occlusion": coordinator.content.isOccluded = true
            case "drag":
                harness.pointer = CGPoint(x: paused.midX, y: paused.midY)
                harness.buttonDown = true
                XCTAssertTrue(coordinator.floatingPetDragBegan(at: harness.pointer))
                harness.pointer.x -= 8
                coordinator.floatingPetDragMoved(to: harness.pointer)
                XCTAssertTrue(coordinator.content.isCarried)
            case "busy":
                pets.urlText = "https://petdex.dev/pets/synthetic-pet"
                pets.lookUp()
                try await waitUntil { FloatingPetC1HeldTransport.isHolding }
            case "hidden": coordinator.setEnabled(false)
            case "paused": harness.frame.ingestionPaused = true
            case "stale":
                // A stale watcher keeps its last committed pass; it does not
                // manufacture a pass timestamp older than the prior one.
                harness.time = harness.time.addingTimeInterval(121)
            default: harness.generatedAt = nil
            }
            harness.tick()
            try await waitUntil { !coordinator.isRoaming }
            XCTAssertNil(coordinator.roam.locomotion, reason)
            XCTAssertNil(coordinator.content.acknowledgment, reason)
            if reason == "hidden" {
                assertHidden(coordinator, harness)
            } else {
                XCTAssertEqual(coordinator.surfaceFrame, reason == "drag" ? paused.offsetBy(dx: -8, dy: 0) : paused, reason)
            }
            let draws = harness.companionDrawCount
            harness.time = harness.time.addingTimeInterval(30)
            harness.deliverOldMotionTicks()
            XCTAssertEqual(harness.companionDrawCount, draws, "\(reason): late callbacks cannot decide")
            // Startup/stale have no new committed pass, so no new live token.
            // Other blocked surfaces consume an advancing committed pass.
            if reason != "startup" && reason != "stale" {
                harness.frame.liveEvents.append(.init(kind: .subagentCompleted, at: harness.time, token: 1))
                harness.frame.reactions.append(.init(kind: .subagentCompleted, at: harness.time, token: 1))
            }
            if reason != "startup" && reason != "stale" { harness.generatedAt = harness.time }
            harness.activityChanges.send(())
            try await drain()
            XCTAssertNil(coordinator.content.acknowledgment, reason)
            switch reason {
            case "reduceMotion":
                harness.reducesMotion = false
                harness.reduceMotionChanges.send(())
            case "occlusion": coordinator.content.isOccluded = false
            case "drag":
                // Cancel the real pickup before a drop, which would
                // legitimately save placement. The late release saves none.
                harness.buttonDown = false
                harness.pointer = CGPoint(x: paused.maxX + 300, y: paused.midY)
                harness.screenChanged()
                try await waitUntil { !coordinator.isDragging }
                coordinator.floatingPetDragEnded(at: harness.pointer)
                harness.probe()
                XCTAssertFalse(coordinator.capturesPointer, reason)
            case "hidden": coordinator.setEnabled(true)
            case "busy":
                FloatingPetC1HeldTransport.fail()
                try await waitUntil { !pets.isBusy }
            case "paused": harness.frame.ingestionPaused = false
            default: break
            }
            harness.generatedAt = harness.time
            harness.activityChanges.send(())
            try await waitUntil { coordinator.isShowing && coordinator.isRoaming }
            harness.tick()
            let recovered = coordinator.surfaceFrame
            companionStep(in: harness)
            XCTAssertEqual(coordinator.surfaceFrame, recovered, "\(reason): no catch-up on resume")
            XCTAssertNil(coordinator.roam.locomotion, reason)
            XCTAssertNil(coordinator.content.acknowledgment, "\(reason): no replay of the blocked token")
            XCTAssertEqual(harness.companionDrawCount, draws)
            XCTAssertEqual(harness.activeActivityTickCount, 1)
            XCTAssertEqual(harness.activeMotionTicks.count, 2)
            XCTAssertNil(coordinator.savedPlacement)
            XCTAssertFalse(harness.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey }, reason)
        }
    }

    @MainActor
    func testEveryCompanionPreferenceCombinationYieldsToWorking() async throws {
        for (frequency, roams, companion) in [
            (PetReactionFrequency.discreet, true, true), (.moderate, true, true),
            (.frequent, false, true), (.frequent, true, false), (.frequent, true, true)
        ] {
            let pets = try await pets(library())
            let harness = FloatingPetC1Harness()
            harness.frequency = frequency
            harness.companionExpectations = companion
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            coordinator.setRoams(roams)
            let home = coordinator.surfaceFrame
            companionStep(after: 6, in: harness)
            harness.tick()
            XCTAssertFalse(coordinator.isRoaming)
            XCTAssertEqual(coordinator.surfaceFrame, home)
            XCTAssertEqual(coordinator.content.state, .running)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertEqual(harness.companionDrawCount, 0)
            XCTAssertEqual(harness.activeMotionTicks.count, 1, "Only the pointer probe in non-companion Working")
            XCTAssertTrue(harness.frame.liveEvents.isEmpty)
            XCTAssertTrue(harness.frame.reactions.isEmpty)
            XCTAssertNil(coordinator.savedPlacement)
        }
    }

    @MainActor
    func testCoordinatorRoamingIsBoundedTransientHorizontalAndOffReturnsHome() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let home = try XCTUnwrap(coordinator.homeFrame)
        coordinator.setRoams(true)
        coordinator.setRoams(true)
        try await startWalking(coordinator, harness)
        XCTAssertEqual(coordinator.surfaceFrame?.minX ?? 0, home.minX - 2, accuracy: 0.00001)
        for _ in 0..<120 {
            let before = try XCTUnwrap(coordinator.surfaceFrame)
            harness.tickMotion(after: 0.2, interval: FloatingPetClock.roamInterval)
            let after = try XCTUnwrap(coordinator.surfaceFrame)
            XCTAssertEqual(after.minY, home.minY)
            XCTAssertEqual(after.size, home.size)
            XCTAssertTrue(harness.displays[0].visibleFrame.contains(after))
            XCTAssertLessThanOrEqual(abs(after.minX - home.minX), 80.00001)
            XCTAssertLessThanOrEqual(abs(after.minX - before.minX), 4.00001)
            if after == before {
                XCTAssertNil(coordinator.roam.locomotion)
                XCTAssertEqual(coordinator.content.state, .idle)
            } else {
                XCTAssertEqual(coordinator.content.state, after.minX < before.minX ? .runningLeft : .runningRight)
            }
        }
        XCTAssertNil(coordinator.savedPlacement)
        XCTAssertEqual(harness.defaults.writes.map(\.key), [
            FloatingPetPreference.enabledKey, FloatingPetPreference.roamsKey
        ])
        coordinator.setRoams(false)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(coordinator.roam.offset, 0)
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertEqual(harness.reduceMotionSubscriptions, 1, "Shown cues still observe Reduce Motion with roaming off")
        XCTAssertEqual(harness.activeMotionTicks.count, 1, "The alpha probe survives disabling roaming")
        XCTAssertTrue(coordinator.isProbingPointer)
    }

    @MainActor
    func testMovedRoamingDragReleasedAtUnchangedClampedHomeClearsOldOffset() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        // An edge anchor gives an exactly representable old home. Flinging
        // right clamps back to it, without a geometry change masking the bug.
        harness.defaults.values[FloatingPetPreference.placementKey] = [
            "displayID": 1, "anchorX": 1.0, "anchorY": 0.0
        ]
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        let home = try XCTUnwrap(coordinator.homeFrame)
        try await startWalking(coordinator, harness)
        XCTAssertLessThan(coordinator.roam.offset, 0, "Start with a real nonzero roaming offset")
        let wandering = try XCTUnwrap(coordinator.surfaceFrame)
        XCTAssertNotEqual(wandering, home)
        harness.pointer = CGPoint(x: wandering.midX, y: wandering.midY)
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: harness.pointer))
        coordinator.floatingPetDragMoved(to: CGPoint(x: harness.pointer.x - 40, y: harness.pointer.y))
        XCTAssertNotEqual(coordinator.surfaceFrame, wandering, "The drag must exceed the movement threshold")
        let release = CGPoint(x: harness.displays[0].visibleFrame.maxX + 500, y: harness.pointer.y)
        let writes = harness.defaults.writes.count
        harness.pointer = release
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: release)
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertEqual(coordinator.homeFrame, home, "This release deliberately preserves the old home")
        XCTAssertEqual(coordinator.savedPlacement?.displayID, 1)
        XCTAssertEqual(coordinator.savedPlacement?.anchor, FloatingPetAnchor(x: 1, y: 0))
        XCTAssertEqual(FloatingPetPreference.loadPlacement(defaults: harness.defaults), coordinator.savedPlacement)
        XCTAssertEqual(harness.defaults.writes.count, writes + 1)
        XCTAssertEqual(coordinator.surfaceFrame, home, "Release must stay at the intended clamped home, not snap back")
        XCTAssertEqual(coordinator.roam.offset, 0, "A completed moved drag must clear the previous roaming offset")
    }

    @MainActor
    func testEveryNonIdleStatusPausesRoamingAndResumeHasNoJump() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        try await startWalking(coordinator, harness)
        for status in [PetAnimationState.running, .waving, .jumping, .failed, .waiting, .review] {
            harness.statusOverride = status
            harness.statusOverrideIsHealth = status == .failed
            harness.activityChanges.send(())
            try await drain()
            if harness.statusOverrideIsHealth {
                XCTAssertFalse(coordinator.isRoaming, "Health must pause immediately")
            } else if coordinator.isRoaming {
                // Valid ordinary status may finish the current Run cycle.
                harness.tickMotion(after: 1.061, interval: FloatingPetClock.roamInterval)
            }
            XCTAssertFalse(coordinator.isRoaming)
            let pausedFrame = coordinator.surfaceFrame
            XCTAssertNil(coordinator.roam.locomotion)
            XCTAssertEqual(coordinator.content.state, PetVisualRhythm.restState(for: status))
            harness.time = harness.time.addingTimeInterval(1000)
            harness.deliverOldMotionTicks()
            XCTAssertEqual(coordinator.surfaceFrame, pausedFrame)
            harness.statusOverride = .idle
            harness.statusOverrideIsHealth = false
            harness.activityChanges.send(())
            try await waitUntil { coordinator.isRoaming }
            harness.tickMotion(after: 0, interval: FloatingPetClock.roamInterval)
            XCTAssertEqual(coordinator.surfaceFrame, pausedFrame, "No catch-up after \(status)")
            XCTAssertNil(coordinator.roam.locomotion)
            XCTAssertEqual(coordinator.content.state, .idle)
            harness.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
            XCTAssertEqual(coordinator.content.state, .runningLeft)
        }
    }

    @MainActor
    func testReduceMotionAndOcclusionPauseKeepOffsetAndResumeWithoutCatchUp() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        harness.reducesMotion = true
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertEqual(harness.reduceMotionSubscriptions, 1)
        harness.reducesMotion = false
        harness.reduceMotionChanges.send(())
        try await startWalking(coordinator, harness)
        let paused = coordinator.surfaceFrame
        harness.reducesMotion = true
        harness.reduceMotionChanges.send(())
        try await waitUntil { !coordinator.isRoaming }
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertEqual(coordinator.content.state, .idle)
        harness.time = harness.time.addingTimeInterval(1000)
        harness.deliverOldMotionTicks()
        XCTAssertEqual(coordinator.surfaceFrame, paused)
        harness.reducesMotion = false
        harness.reduceMotionChanges.send(())
        try await waitUntil { coordinator.isRoaming }
        harness.tickMotion(after: 0, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(coordinator.surfaceFrame, paused)
        XCTAssertNil(coordinator.roam.locomotion)
        harness.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
        let beforeOcclusion = coordinator.surfaceFrame
        coordinator.content.isOccluded = true
        try await waitUntil { !coordinator.isRoaming }
        XCTAssertEqual(coordinator.content.state, .idle)
        harness.time = harness.time.addingTimeInterval(1000)
        harness.deliverOldMotionTicks()
        XCTAssertEqual(coordinator.surfaceFrame, beforeOcclusion)
        coordinator.content.isOccluded = false
        try await waitUntil { coordinator.isRoaming }
        harness.tickMotion(after: 0, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(coordinator.surfaceFrame, beforeOcclusion)
        XCTAssertNil(coordinator.roam.locomotion)
    }

    @MainActor
    func testSyntheticBusyImportPausesMotionUntilWorkerUnwindsWithoutTransport() async throws {
        let pets = try await pets(library(), transport: FloatingPetC1HeldTransport.self)
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        let coordinator = harness.coordinator(pets)
        defer {
            FloatingPetC1HeldTransport.fail()
            coordinator.shutdown()
            pets.shutdown()
        }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        try await startWalking(coordinator, harness)
        let paused = coordinator.surfaceFrame
        // URLProtocol holds this synthetic request in-process. No network,
        // archive access, import dialog or user data is involved.
        pets.urlText = "https://petdex.dev/pets/synthetic-pet"
        pets.lookUp()
        XCTAssertTrue(pets.isBusy)
        harness.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertEqual(coordinator.surfaceFrame, paused)
        XCTAssertNil(coordinator.roam.locomotion)
        XCTAssertEqual(coordinator.content.state, .idle)
        try await waitUntil { FloatingPetC1HeldTransport.isHolding }
        harness.time = harness.time.addingTimeInterval(1000)
        harness.deliverOldMotionTicks()
        XCTAssertEqual(coordinator.surfaceFrame, paused)
        FloatingPetC1HeldTransport.fail()
        try await waitUntil { !pets.isBusy && coordinator.isRoaming }
        harness.tickMotion(after: 0, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(coordinator.surfaceFrame, paused)
        XCTAssertNil(coordinator.roam.locomotion)
    }

    @MainActor
    func testPointerProbeCapturesOnlyOpaqueRegionAdaptsRateAndDoesNotStealHeldPress() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let surface = try XCTUnwrap(harness.surfaces.first)
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        XCTAssertFalse(coordinator.capturesPointer)
        XCTAssertEqual(harness.motionIntervals.last, FloatingPetClock.probeFarInterval)
        harness.pointer = CGPoint(x: frame.minX + 1, y: frame.minY + 1)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        XCTAssertFalse(coordinator.capturesPointer, "Transparent part of the panel does not capture")
        XCTAssertEqual(harness.motionIntervals.last, FloatingPetClock.probeNearInterval)
        harness.buttonDown = true
        harness.pointer = CGPoint(x: frame.midX, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.capturesPointer, "A press begun behind the pet must not be stolen")
        harness.buttonDown = false
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.capturesPointer)
        XCTAssertEqual(surface.captureChanges, [true])
        harness.pointer = CGPoint(x: frame.maxX + 200, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.capturesPointer)
        XCTAssertEqual(surface.captureChanges, [true, false])
        XCTAssertEqual(harness.motionIntervals.last, FloatingPetClock.probeFarInterval)
        coordinator.setEnabled(false)
        let reads = harness.pointerReads
        harness.deliverOldMotionTicks()
        XCTAssertEqual(harness.pointerReads, reads)
        XCTAssertFalse(coordinator.isProbingPointer)
        XCTAssertTrue(harness.activeMotionTicks.isEmpty)
    }

    @MainActor
    func testPointerApproachStartsFastProbingBeforeReachingSprite() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        harness.pointer = CGPoint(x: frame.maxX + 150, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        let reads = harness.pointerReads
        // Keep the pointer outside the panel. Deliver only an active fast
        // probe: the old 64-point approach zone leaves no such callback.
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertEqual(
            harness.pointerReads, reads + 1,
            "At 150 points away, fast probing must already sample the approaching pointer before it reaches the sprite"
        )
    }

    @MainActor
    func testHoverAndDragPauseRoamCaptureLatchesAndProbeRecoversMissedRelease() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        try await startWalking(coordinator, harness)
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        harness.pointer = CGPoint(x: frame.midX, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        XCTAssertTrue(coordinator.capturesPointer)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertNil(coordinator.roam.locomotion)
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: harness.pointer))
        let writes = harness.defaults.writes.count
        let moved = CGPoint(x: harness.pointer.x - 40, y: harness.pointer.y + 20)
        coordinator.floatingPetDragMoved(to: moved)
        harness.pointer = CGPoint(x: -5000, y: 5000)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.isDragging)
        XCTAssertTrue(coordinator.capturesPointer, "Drag remains captured even outside the opaque region")
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertEqual(harness.defaults.writes.count, writes)
        harness.buttonDown = false
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.isDragging, "Polling recovers a missed mouse-up")
        XCTAssertFalse(coordinator.capturesPointer)
        XCTAssertTrue(coordinator.isRoaming)
        XCTAssertEqual(harness.defaults.writes.count, writes + 1)
        XCTAssertEqual(harness.defaults.writes.last?.key, FloatingPetPreference.placementKey)
        let released = coordinator.surfaceFrame
        harness.tickMotion(after: 1000, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(coordinator.surfaceFrame, released)
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertNil(coordinator.roam.locomotion)
    }

    @MainActor
    func testHideAndShutdownCancelAllMotionProbeSubscriptionsAndIgnoreLateCallbacks() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.statusOverride = .idle
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        try await startWalking(coordinator, harness)
        XCTAssertEqual(harness.activeMotionTicks.count, 2)
        XCTAssertEqual(harness.reduceMotionSubscriptions, 1)
        harness.displays = []
        harness.screenChanged()
        try await waitUntil { !coordinator.isShowing }
        assertHidden(coordinator, harness)
        XCTAssertEqual(coordinator.roam.offset, 0)
        let reads = harness.pointerReads
        harness.deliverOldMotionTicks()
        harness.reduceMotionChanges.send(())
        try await drain()
        XCTAssertEqual(harness.pointerReads, reads)
        harness.displays = [FloatingPetC1Harness.display(1, x: 0)]
        harness.screenChanged()
        try await waitUntil { coordinator.isShowing && coordinator.isRoaming }
        harness.tickMotion(after: 1000, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(coordinator.surfaceFrame, coordinator.homeFrame)
        XCTAssertEqual(coordinator.content.state, .idle)
        let home = try XCTUnwrap(coordinator.homeFrame)
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: CGPoint(x: home.midX, y: home.midY)))
        coordinator.floatingPetDragMoved(to: CGPoint(x: home.midX - 50, y: home.midY))
        let writes = harness.defaults.writes.count
        coordinator.shutdown()
        coordinator.shutdown()
        assertHidden(coordinator, harness)
        XCTAssertNil(coordinator.savedPlacement, "Shutdown must not commit a partial drag")
        let screenReads = harness.screenReads
        let pointerReads = harness.pointerReads
        let presentations = harness.presentationDates.count
        harness.deliverOldMotionTicks()
        harness.deliverOldTicks()
        harness.activityChanges.send(())
        harness.reduceMotionChanges.send(())
        harness.screenChanged()
        coordinator.content.isOccluded = true
        coordinator.floatingPetDragMoved(to: .zero)
        coordinator.floatingPetDragEnded(at: .zero)
        XCTAssertFalse(coordinator.floatingPetDragBegan(at: .zero))
        coordinator.setSize(.small)
        coordinator.setRoams(false)
        coordinator.resetPosition()
        try await drain()
        assertHidden(coordinator, harness)
        XCTAssertEqual(harness.defaults.writes.count, writes)
        XCTAssertEqual(harness.screenReads, screenReads)
        XCTAssertEqual(harness.pointerReads, pointerReads)
        XCTAssertEqual(harness.presentationDates.count, presentations)
    }

    // Standard rhythm integration: real controller/coordinator predicates,
    // fake surface and committed snapshots. No expression controller is created.
    @MainActor
    func testDesktopLifeYieldsAtCycleEndWithoutRestartingOrQueuingContinuousWork() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.frame = .empty
        harness.frequency = .frequent
        harness.ambientLife = 9
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        harness.tick()
        for _ in 0..<4 { tickActivity(after: 5, in: harness) }
        let start = harness.time
        let idle = try XCTUnwrap(coordinator.content.acknowledgment)
        let panelFrame = coordinator.surfaceFrame
        XCTAssertEqual(idle.row, .idle)
        XCTAssertEqual(idle.duration, 9)
        XCTAssertEqual(harness.ambientSamples, 1)
        XCTAssertEqual(harness.activeCueDeadlines, [start.addingTimeInterval(9)])
        harness.frame.sessions = [.init(rootWork: start.addingTimeInterval(4))]
        try await publishLive(.workStarted, token: 1, after: 4, in: harness)
        let retiring = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(retiring.row, .idle)
        XCTAssertEqual(retiring.startedAt, start)
        XCTAssertEqual(retiring.frameIndex(at: harness.time), idle.frameIndex(at: harness.time))
        let boundary = start.addingTimeInterval(4.4)
        XCTAssertEqual(harness.activeCueDeadlines, [boundary])
        XCTAssertEqual(harness.activeTicks.count, 2)
        let registrations = harness.tickerIntervals.count
        harness.tick()
        XCTAssertEqual(harness.tickerIntervals.count, registrations, "An unchanged activity pass cannot extend/rearm a cue")
        harness.time = boundary.addingTimeInterval(-0.001)
        XCTAssertEqual(retiring.state(at: harness.time), .idle)
        harness.time = boundary.addingTimeInterval(0.001)
        XCTAssertNil(retiring.state(at: harness.time), "Renderer can hand off without another Activity poll")
        harness.tickCue()
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertNil(coordinator.content.resumingCue)
        XCTAssertEqual(coordinator.content.state, .running)
        XCTAssertEqual(coordinator.content.provenance, .copilot(.sessionLog))
        XCTAssertEqual(coordinator.reactionQueueSnapshot(at: harness.time), .empty)
        XCTAssertEqual(harness.ambientSamples, 1, "Old decorative life never resumes over work")
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(coordinator.surfaceFrame, panelFrame)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertFalse(coordinator.capturesPointer)
        XCTAssertEqual(harness.frame.liveEvents.count, 1, "The only activity is the injected fresh committed event")
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
    }

    @MainActor
    func testPlayingLocalModelYieldsAtCurrentCycleEndToNewFactualReview() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        XCTAssertTrue(c.playModelAnimation(.init(animation: .work, detectedAt: h.time, freshness: 6, liveTokens: [])))
        let pose = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(c.content.provenance, .localModel)
        let started = h.time.addingTimeInterval(0.35)
        h.frame.sessions = [.init(childActors: [.init(role: .review, work: started)])]
        try await publishLive(.subagentActive, token: 1, after: 0.35, in: h)
        let boundary = pose.startedAt.addingTimeInterval(0.82)
        let retiring = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(retiring.startedAt, pose.startedAt)
        XCTAssertEqual(retiring.state(at: boundary.addingTimeInterval(-0.001)), .running)
        XCTAssertNil(retiring.state(at: boundary.addingTimeInterval(0.001)))
        XCTAssertEqual(h.activeCueDeadlines, [boundary])
        XCTAssertEqual(c.reactionQueueSnapshot(at: h.time), .empty)
        h.time = boundary.addingTimeInterval(0.001)
        h.tickCue()
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertNil(c.content.resumingCue)
        XCTAssertEqual(c.content.state, .review)
        XCTAssertEqual(c.content.provenance, .copilot(.sessionLog))
        XCTAssertEqual(modelEntries(log, includeEnds: true).map(\.event),
                       [.modelAnimationStarted(.work), .modelAnimationEnded(.work, .copilotActive)])
        tickActivity(after: 10, in: h)
        XCTAssertEqual(c.content.state, .review)
        XCTAssertNil(c.content.acknowledgment, "No model replay or finite cue for ongoing review")
    }

    @MainActor
    func testQueueBoardProjectsIndependentHeaderAndDesktopSchedulersDuringAnAction() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let c = h.coordinator(pets)
        let board = PetQueueBoard()
        var header = PetHeaderRhythm()
        func checkHeader() {
            let presentation = PetActivityResolver.resolve(
                frame: h.frame, generatedAt: h.generatedAt, pollIntervalSeconds: h.pollInterval, now: h.time
            )
            header.observe(
                .init(frame: h.frame, generatedAt: h.generatedAt ?? h.time, backfillInProgress: false),
                factualState: .running, statusIsHealth: false, completionReactions: true, canAnimate: true,
                now: h.time, minimumReactionDuration: 3, ambientInterval: nil, log: nil, presentation: presentation
            )
            board.updateHeader(
                header.rhythm.queueSnapshot(at: h.time), schedule: header.schedule(presentation: presentation, at: h.time)
            )
        }
        defer { c.shutdown(); pets.shutdown() }
        XCTAssertNil(c.reactionQueueSnapshot(at: h.time))
        XCTAssertNil(board.header)
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        checkHeader()
        XCTAssertEqual(board.header, .empty)
        XCTAssertEqual(c.reactionQueueSnapshot(at: h.time), .empty, "Looping Work is not a finite queue entry")
        XCTAssertTrue(c.playAction(.waving))
        let action = try XCTUnwrap(c.content.acknowledgment)
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        let first = h.time
        checkHeader()
        try await publishLive(.subagentCompleted, token: 2, after: 1, in: h)
        let second = h.time
        checkHeader()
        let desktop = try XCTUnwrap(c.reactionQueueSnapshot(at: h.time))
        let headerProjection = try XCTUnwrap(board.header)
        XCTAssertNil(desktop.playing, "An Actions preview is not a playing Copilot reaction")
        XCTAssertEqual(c.content.acknowledgment, action)
        XCTAssertEqual(desktop.pending.map(\.queuedAt), [first, second])
        XCTAssertEqual(desktop.pending.map(\.notBefore), [first, second])
        XCTAssertEqual(desktop.pending.map(\.expiresAt), [first, second].map { $0.addingTimeInterval(60) })
        XCTAssertEqual(desktop.pending.map(\.event), [.subagentCompleted, .subagentCompleted])
        XCTAssertEqual(desktop.pending.map(\.row), [.jumping, .jumping])
        XCTAssertEqual(headerProjection.pending, Array(desktop.pending.dropFirst()))
        XCTAssertEqual(headerProjection.playing?.event, .subagentCompleted)
        XCTAssertEqual(headerProjection.playing?.row, .jumping)
        XCTAssertEqual(headerProjection.playing?.startedAt, first)
        XCTAssertEqual(headerProjection.playing?.endsAt, first.addingTimeInterval(3.36))
        let desktopSchedule = try XCTUnwrap(c.animationSchedule(at: h.time))
        let headerSchedule = try XCTUnwrap(board.headerSchedule)
        XCTAssertEqual(desktopSchedule.playingCount, 1, "The board now includes the playing Actions preview")
        XCTAssertEqual(headerSchedule.playingCount, 1)
        XCTAssertEqual(desktopSchedule.pending.map(\.queuedAt), [first, second])
        XCTAssertEqual(headerSchedule.pending.map(\.queuedAt), [second])
        XCTAssertEqual(desktopSchedule.current?.source, .actions)
        XCTAssertEqual(desktopSchedule.underlying?.source, .copilot(.sessionLog))
        XCTAssertEqual(headerSchedule.current?.title, "Jumping for “a sub-agent finished”")
        XCTAssertEqual(headerSchedule.current?.source, .copilot(.sessionLog))
        XCTAssertEqual(headerSchedule.current?.endsAt, first.addingTimeInterval(3.36))
        XCTAssertTrue(PetAnimationScheduleSection.summary(desktopSchedule).hasSuffix(" · waiting 2/50"))
        XCTAssertTrue(PetAnimationScheduleSection.summary(headerSchedule).hasSuffix(" · waiting 1/50"))

        h.time = cueEnd(action).addingTimeInterval(0.001)
        h.tickCue()
        checkHeader()
        let advanced = try XCTUnwrap(c.reactionQueueSnapshot(at: h.time))
        XCTAssertEqual(advanced.playing?.startedAt, h.time)
        XCTAssertEqual(advanced.pending, headerProjection.pending)
        XCTAssertEqual(board.header, headerProjection, "The desktop deadline cannot advance the header")
        header.disappear(now: h.time, log: nil)
        board.updateHeader(nil)
        XCTAssertNil(board.header)
        XCTAssertNil(board.headerSchedule)
        XCTAssertEqual(c.reactionQueueSnapshot(at: h.time), advanced)
        c.setEnabled(false)
        XCTAssertNil(c.reactionQueueSnapshot(at: h.time))
    }

    @MainActor
    func testDesktopLifeYieldsToFirstCompletionAtCycleBoundaryThenSecondCompletion() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.frame = .empty
        harness.frequency = .frequent
        harness.ambientLife = 9
        harness.completionReactions = true
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        harness.tick()
        for _ in 0..<4 { tickActivity(after: 5, in: harness) }
        let start = harness.time
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .idle)
        let freeLife = try XCTUnwrap(coordinator.animationSchedule(at: start))
        XCTAssertEqual(freeLife.current?.source, .pet)
        XCTAssertEqual(freeLife.current?.endsAt, start.addingTimeInterval(9))
        XCTAssertEqual(freeLife.playingCount, 1)
        try await publishLive(.subagentCompleted, token: 1, after: 0.5, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .idle)
        XCTAssertNil(coordinator.content.resumingCue)
        let boundary = start.addingTimeInterval(1.1)
        XCTAssertEqual(harness.activeCueDeadlines, [boundary])
        let registrations = harness.tickerIntervals.count
        try await publishLive(.subagentCompleted, token: 2, after: 0.25, in: harness)
        XCTAssertEqual(harness.activeCueDeadlines, [boundary])
        XCTAssertEqual(harness.tickerIntervals.count, registrations, "Second completion does not add a competing timer")
        let waiting = try XCTUnwrap(coordinator.animationSchedule(at: harness.time))
        XCTAssertEqual(waiting.current?.source, .pet)
        XCTAssertEqual(waiting.current?.endsAt, boundary)
        XCTAssertEqual(waiting.pending.map(\.source), [.copilot(.sessionLog), .copilot(.sessionLog)])
        XCTAssertEqual(waiting.pending.first?.notBefore, boundary)
        XCTAssertNil(waiting.underlying)
        harness.time = boundary.addingTimeInterval(-0.001)
        XCTAssertEqual(coordinator.content.acknowledgment?.state(at: harness.time), .idle)
        harness.time = boundary.addingTimeInterval(0.001)
        harness.tickCue()
        let event = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(event.row, .jumping)
        XCTAssertEqual(event.startedAt, harness.time)
        XCTAssertEqual(event.duration, 3.36, accuracy: 0.000001)
        let playing = try XCTUnwrap(coordinator.animationSchedule(at: harness.time))
        XCTAssertEqual(playing.playingCount, 1)
        XCTAssertEqual(playing.current?.source, .copilot(.sessionLog))
        XCTAssertEqual(playing.current?.endsAt, cueEnd(event))
        XCTAssertEqual(playing.pending.count, 1)
        XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(event)])
        XCTAssertNil(coordinator.content.resumingCue)
        harness.time = cueEnd(event).addingTimeInterval(0.001)
        harness.tickCue()
        let second = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(second.row, .jumping)
        XCTAssertEqual(second.startedAt, harness.time)
        harness.time = cueEnd(second).addingTimeInterval(0.001)
        harness.tickCue()
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment, "Polling cannot repeat either consumed event")
        XCTAssertEqual(harness.ambientSamples, 1)
    }

    @MainActor
    func testDesktopCancellationDropsHeldOrPausedLifeAndIgnoresOldDeadlineCallbacks() async throws {
        for pausedBehindEvent in [false, true] {
            for reason in ["occlusion", "reduceMotion", "drag", "hidden", "sheet"] {
                let pets = try await pets(library(sparse: true))
                let selected = try XCTUnwrap(pets.library.selectedID)
                let harness = FloatingPetC1Harness()
                harness.frame = .empty
                harness.completionReactions = true
                harness.frequency = .frequent
                harness.ambientLife = 9
                let log = PetActivityLogStore()
                let coordinator = harness.coordinator(pets, activityLog: log)
                defer { coordinator.shutdown(); pets.shutdown() }
                coordinator.setEnabled(true)
                try await waitUntil { coordinator.isShowing }
                harness.tick()
                for _ in 0..<4 { tickActivity(after: 5, in: harness) }
                let frame = try XCTUnwrap(coordinator.surfaceFrame)
                try await publishLive(.subagentCompleted, token: 1, after: pausedBehindEvent ? 4.4 : 0.5, in: harness)
                XCTAssertEqual(coordinator.content.acknowledgment?.row, pausedBehindEvent ? .jumping : .idle)
                XCTAssertEqual(coordinator.content.resumingCue != nil, pausedBehindEvent)
                XCTAssertEqual(harness.activeCueDeadlines.count, 1)
                switch reason {
                case "occlusion": coordinator.content.isOccluded = true
                case "reduceMotion":
                    harness.reducesMotion = true
                    harness.reduceMotionChanges.send(())
                case "drag":
                    harness.pointer = CGPoint(x: frame.midX, y: frame.midY)
                    harness.buttonDown = true
                    XCTAssertTrue(coordinator.floatingPetDragBegan(at: harness.pointer))
                    harness.pointer.x -= 8
                    coordinator.floatingPetDragMoved(to: harness.pointer)
                    XCTAssertTrue(coordinator.content.isCarried)
                case "hidden": coordinator.setEnabled(false)
                default:
                    pets.select(nil)
                    try await waitUntil { !coordinator.isShowing }
                }
                try await drain()
                XCTAssertNil(coordinator.content.acknowledgment, reason)
                XCTAssertNil(coordinator.content.resumingCue, reason)
                XCTAssertTrue(harness.activeCueDeadlines.isEmpty, "\(reason) cancels the one-shot check")
                let calls = harness.presentationDates.count
                harness.time = harness.time.addingTimeInterval(4)
                harness.deliverOldTicks()
                XCTAssertNil(coordinator.content.acknowledgment, "\(reason): old deadlines cannot resurrect a cue")
                XCTAssertNil(coordinator.content.resumingCue)
                if reason == "hidden" || reason == "sheet" {
                    XCTAssertEqual(harness.presentationDates.count, calls, "Hidden callbacks perform no activity work")
                }
                switch reason {
                case "occlusion": coordinator.content.isOccluded = false
                case "reduceMotion":
                    harness.reducesMotion = false
                    harness.reduceMotionChanges.send(())
                case "drag":
                    harness.buttonDown = false
                    harness.pointer = CGPoint(x: frame.maxX + 300, y: frame.midY)
                    harness.screenChanged()
                    try await waitUntil { !coordinator.isDragging }
                    coordinator.floatingPetDragEnded(at: harness.pointer)
                    harness.probe()
                case "hidden":
                    coordinator.setEnabled(true)
                    try await waitUntil { coordinator.isShowing }
                default:
                    pets.select(selected)
                    try await waitUntil { coordinator.isShowing }
                }
                harness.generatedAt = harness.time
                harness.activityChanges.send(())
                try await drain()
                harness.tick()
                XCTAssertNil(coordinator.content.acknowledgment, "\(reason): recovery cannot replay pending/paused work")
                XCTAssertNil(coordinator.content.resumingCue)
                XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
                XCTAssertEqual(coordinator.surfaceFrame, frame)
                XCTAssertNil(coordinator.savedPlacement)
                if reason == "drag" {
                    let link = try XCTUnwrap(log.log.entries.first { $0.event == .observed(.subagentCompleted) }).sequence
                    let decisions = log.log.entries.filter { $0.surface == .desktop && $0.links == [link] }
                    let expected: PetActivityLogEvent = pausedBehindEvent
                        ? .reactionStopped(.cannotAnimate) : .reactionSkipped(.cannotAnimate)
                    let cancellations = decisions.filter { $0.event == expected }
                    XCTAssertEqual(cancellations.count, 1, "Pickup, stale deadline and recovery account for a token once")
                    let starts = decisions.filter { if case .reactionStarted = $0.event { return true }; return false }
                    XCTAssertEqual(starts.count, pausedBehindEvent ? 1 : 0, "Drag never starts or replays this token")
                }
            }
        }
    }

    @MainActor
    func testDecorativeFrequencyNeverDelaysQueuedCopilotReactions() async throws {
        for (frequency, gap) in [(PetReactionFrequency.discreet, 15.0), (.moderate, 8), (.frequent, 6)] {
            let pets = try await pets(library())
            let harness = FloatingPetC1Harness()
            harness.frequency = frequency
            harness.completionReactions = true
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            let frame = coordinator.surfaceFrame
            try await publishLive(.subagentCompleted, token: 1, after: 1, in: harness)
            let first = try XCTUnwrap(coordinator.content.acknowledgment)
            try await publishLive(.subagentCompleted, token: 2, after: 1, in: harness)
            XCTAssertEqual(coordinator.content.acknowledgment, first, "\(frequency)")
            XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(first)])
            harness.time = cueEnd(first).addingTimeInterval(0.001)
            harness.tickCue()
            let second = try XCTUnwrap(coordinator.content.acknowledgment)
            XCTAssertEqual(second.row, .jumping, "\(frequency)")
            XCTAssertEqual(second.startedAt, harness.time)
            XCTAssertLessThan(second.startedAt.timeIntervalSince(first.startedAt), gap)
            XCTAssertEqual(coordinator.surfaceFrame, frame)
            XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
            XCTAssertEqual(harness.activeActivityTickCount, 1)
            XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(second)])
            XCTAssertEqual(harness.activeTicks.count, 2, "One activity ticker and at most one bounded cue deadline")
            XCTAssertEqual(harness.motionIntervals, [FloatingPetClock.probeFarInterval])
            XCTAssertEqual(harness.surfaces.count, 1)
        }
    }

    @MainActor
    func testSharedAmbientFrequencyUsesActivityTicksAndYieldsToCurrentCopilotWorkAtCycleEnd() async throws {
        for (frequency, gap) in [(PetReactionFrequency.discreet, 0.0), (.moderate, 45), (.frequent, 20)] {
            let pets = try await pets(library())
            let harness = FloatingPetC1Harness()
            harness.frame = .empty
            harness.frequency = frequency
            harness.ambientLife = 9
            // Isolate the existing Idle pause/resume contract; the new default
            // gesture cadence is exercised separately below.
            harness.roamConfiguration.waveGap = 450...900
            harness.roamConfiguration.gestureGap = 900...1800
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            coordinator.setRoams(true)
            harness.tick() // First eligible ambient check starts the wait, not a cycle.
            let frame = coordinator.surfaceFrame
            let wait = gap == 0 ? 50 : gap
            for elapsed in stride(from: 5.0, through: wait, by: 5) {
                tickActivity(after: 5, in: harness)
                if elapsed < wait || gap == 0 {
                    XCTAssertNil(coordinator.content.acknowledgment, "\(frequency) at \(elapsed) s")
                }
            }
            if gap > 0 {
                let ambient = try XCTUnwrap(coordinator.content.acknowledgment)
                XCTAssertEqual(ambient.row, .idle)
                XCTAssertEqual(ambient.duration, 9)
                XCTAssertEqual(ambient.startedAt, harness.time)
                XCTAssertTrue(harness.frame.liveEvents.isEmpty, "Ambient never invents activity")
                XCTAssertTrue(harness.frame.reactions.isEmpty)
                harness.frame.sessions = [.init(rootWork: harness.time.addingTimeInterval(4))]
                try await publishLive(.workAdded, token: 1, after: 4, in: harness)
                XCTAssertEqual(coordinator.content.acknowledgment?.state(at: harness.time), .idle,
                               "Current decorative cycle is not cut")
                harness.time = ambient.startedAt.addingTimeInterval(4.401)
                harness.tickCue()
                XCTAssertNil(coordinator.content.acknowledgment, "The retired ambient does not resume")
                XCTAssertNil(coordinator.content.resumingCue)
                XCTAssertEqual(coordinator.content.state, .running)
            } else {
                harness.frame.sessions = [.init(rootWork: harness.time)]
                harness.tick()
            }
            let factual = PetActivityResolver.resolve(
                frame: harness.frame, generatedAt: harness.generatedAt,
                pollIntervalSeconds: harness.pollInterval, now: harness.time
            )
            XCTAssertEqual(factual.headline, "Working")
            XCTAssertEqual(factual.state, .running)
            XCTAssertEqual(coordinator.content.state, .running)
            XCTAssertFalse(coordinator.isRoaming, "Working is not roam-eligible")
            XCTAssertFalse(coordinator.isDragging)
            XCTAssertFalse(coordinator.capturesPointer)
            XCTAssertEqual(coordinator.surfaceFrame, frame)
            XCTAssertNil(coordinator.savedPlacement)
            XCTAssertEqual(harness.activeActivityTickCount, 1, "Ambient retains the preexisting activity timer")
            XCTAssertTrue(harness.activeCueDeadlines.isEmpty, "Every bounded cue deadline retires")
            XCTAssertEqual(harness.activeMotionTicks.count, 1, "Only the pointer probe remains after entering work")
            XCTAssertEqual(harness.surfaces.count, 1)
        }
    }

    @MainActor
    func testAmbientSuppressionAndPreferenceChangesRestartWaitWithoutSurfaceOrEventBacklog() async throws {
        for reason in ["off", "interval", "occlusion", "reduceMotion", "hover", "drag", "hidden", "sheet", "busy", "paused"] {
            let pets = try await pets(
                library(sparse: true),
                transport: reason == "busy" ? FloatingPetC1HeldTransport.self : FloatingPetC1BlockedTransport.self
            )
            let selected = try XCTUnwrap(pets.library.selectedID)
            let harness = FloatingPetC1Harness()
            harness.frame = .empty
            harness.frequency = .frequent
            let coordinator = harness.coordinator(pets)
            defer {
                if reason == "busy" { FloatingPetC1HeldTransport.fail() }
                coordinator.shutdown()
                pets.shutdown()
            }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            var shownAt = harness.time
            harness.tick()
            let frame = try XCTUnwrap(coordinator.surfaceFrame)
            for _ in 0..<4 { tickActivity(after: 5, in: harness) }
            XCTAssertEqual(coordinator.content.acknowledgment?.row, .idle, reason)
            switch reason {
            case "off": harness.frequency = .discreet
            case "interval": harness.frequency = .moderate
            case "occlusion": coordinator.content.isOccluded = true
            case "reduceMotion":
                harness.reducesMotion = true
                harness.reduceMotionChanges.send(())
            case "hover":
                harness.pointer = CGPoint(x: frame.midX, y: frame.midY)
                harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
            case "drag":
                harness.buttonDown = true
                XCTAssertTrue(coordinator.floatingPetDragBegan(at: CGPoint(x: frame.midX, y: frame.midY)))
            case "hidden": coordinator.setEnabled(false)
            case "sheet":
                pets.select(nil)
                try await waitUntil { !coordinator.isShowing }
            case "busy":
                pets.urlText = "https://petdex.dev/pets/synthetic-pet"
                pets.lookUp()
                try await waitUntil { FloatingPetC1HeldTransport.isHolding }
            default: harness.frame.ingestionPaused = true
            }
            harness.activityChanges.send(())
            try await drain()
            if reason == "hover" {
                XCTAssertEqual(coordinator.content.acknowledgment?.state(at: harness.time), .idle,
                               "Hover must finish the current decorative cycle")
            } else {
                XCTAssertNil(coordinator.content.acknowledgment, "\(reason) clears the current ambient life")
            }
            tickActivity(after: 5, in: harness)
            if reason != "off" && reason != "interval" {
                // This is a new committed pass while still blocked, not an
                // event appended to the pass tickActivity already consumed.
                try await publishLive(.workAdded, token: 1, after: 0.001, in: harness)
                XCTAssertNil(coordinator.content.acknowledgment, "\(reason) drops events while blocked")
            }
            switch reason {
            case "off", "interval": harness.frequency = .frequent
            case "occlusion": coordinator.content.isOccluded = false
            case "reduceMotion":
                harness.reducesMotion = false
                harness.reduceMotionChanges.send(())
            case "hover":
                harness.pointer = CGPoint(x: frame.maxX + 200, y: frame.midY)
                harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
            case "drag":
                harness.buttonDown = false
                coordinator.floatingPetDragEnded(at: CGPoint(x: frame.midX, y: frame.midY))
                harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
            case "hidden":
                coordinator.setEnabled(true)
                try await waitUntil { coordinator.isShowing }
                shownAt = harness.time
            case "sheet":
                pets.select(selected)
                try await waitUntil { coordinator.isShowing }
                shownAt = harness.time
            case "busy":
                FloatingPetC1HeldTransport.fail()
                try await waitUntil { !pets.isBusy }
            default: harness.frame.ingestionPaused = false
            }
            harness.activityChanges.send(())
            try await drain()
            harness.tick()
            XCTAssertNil(coordinator.content.acknowledgment, "\(reason) recovery cannot replay a cue")
            for _ in 0..<3 {
                tickActivity(after: 5, in: harness)
                XCTAssertNil(coordinator.content.acknowledgment, "\(reason) needs a full new wait")
            }
            tickActivity(after: 5, in: harness)
            // The 20 s life wait is unchanged. A greeting replaces Idle when
            // 45 s have elapsed since this appearance; hide/sheet start a new
            // appearance and therefore a new first-gesture delay.
            let expected: PetAnimationState = harness.time.timeIntervalSince(shownAt) >= 45 ? .waving : .idle
            let duration = expected == .waving ? 1.4 : 3.0
            let cue = try XCTUnwrap(coordinator.content.acknowledgment, reason)
            XCTAssertEqual(cue.row, expected, reason)
            XCTAssertEqual(cue.duration, duration, accuracy: 0.000001, reason)
            XCTAssertEqual(cue.startedAt, harness.time, reason)
            XCTAssertEqual(coordinator.content.cueMark, expected == .waving ? .greeting : nil, reason)
            XCTAssertNotEqual(coordinator.content.cueMark, .attention, reason)
            XCTAssertNil(coordinator.content.resumingCue, "No blocked event may resume over the new life")
            XCTAssertEqual(coordinator.surfaceFrame, frame)
            XCTAssertNil(coordinator.savedPlacement)
            XCTAssertTrue(coordinator.isEnabled)
            XCTAssertFalse(coordinator.roams)
            XCTAssertEqual(coordinator.size, .medium)
            XCTAssertEqual(harness.activeActivityTickCount, 1, "No accumulated activity timers after \(reason)")
            XCTAssertEqual(harness.activeCueDeadlines, [harness.time.addingTimeInterval(duration)], reason)
            XCTAssertEqual(harness.activeTicks.count, 2, "One activity ticker plus one bounded deadline after \(reason)")
            XCTAssertEqual(harness.activeMotionTicks.count, 1, "Only one alpha probe after \(reason)")
            XCTAssertEqual(cue.state(at: cue.startedAt.addingTimeInterval(duration - 0.001)), expected, reason)
            XCTAssertNil(cue.state(at: cue.startedAt.addingTimeInterval(duration + 0.001)), reason)
            harness.tickCue(after: duration + 0.001)
            XCTAssertNil(coordinator.content.acknowledgment, "\(reason): no replay after the new life's own expiry")
            XCTAssertNil(coordinator.content.resumingCue)
            XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        }
    }

    @MainActor
    func testActualRoamingPreemptsAmbientAndRestartsFullWaitWithoutChangingPlacement() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.frequency = .frequent
        harness.statusOverride = .idle
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        harness.tick()
        let home = coordinator.homeFrame
        for _ in 0..<4 { tickActivity(after: 5, in: harness) }
        let life = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(life.row, .idle)
        coordinator.setRoams(true)
        XCTAssertEqual(coordinator.content.acknowledgment, life, "Enabling roaming does not cut a stationary life")
        try await startWalking(coordinator, harness)
        XCTAssertEqual(harness.time.timeIntervalSince(life.startedAt), 1.1, accuracy: 0.000001,
                       "The first movement falls exactly on the first Idle cycle end")
        XCTAssertNil(coordinator.content.acknowledgment?.state(at: harness.time),
                     "A decorative cycle can yield to movement at its end")
        XCTAssertEqual(coordinator.content.state, .runningLeft)
        tickActivity(after: 5, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment, "Actual locomotion cannot start an ambient cycle")
        coordinator.setRoams(false)
        XCTAssertEqual(coordinator.surfaceFrame, home)
        XCTAssertEqual(coordinator.homeFrame, home)
        for _ in 0..<3 {
            tickActivity(after: 5, in: harness)
            XCTAssertNil(coordinator.content.acknowledgment, "No ambient backlog after walking stops")
        }
        tickActivity(after: 5, in: harness)
        // The full post-walk wait ends beyond the first 45 s greeting delay.
        // It may greet, but it must not recover the interrupted Idle life.
        let cue = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(cue.row, .waving)
        XCTAssertEqual(cue.duration, 1.4, accuracy: 0.000001)
        XCTAssertEqual(cue.startedAt, harness.time)
        XCTAssertEqual(coordinator.content.cueMark, .greeting)
        XCTAssertNil(coordinator.content.resumingCue)
        XCTAssertEqual(harness.activeCueDeadlines, [harness.time.addingTimeInterval(1.4)])
        XCTAssertNil(coordinator.savedPlacement, "Neither roaming nor ambient persists a new position")
        XCTAssertTrue(harness.frame.liveEvents.isEmpty)
        XCTAssertTrue(harness.frame.reactions.isEmpty)
        harness.tickCue(after: 1.401)
        XCTAssertNil(coordinator.content.acknowledgment, "No walk or old-life backlog after the greeting expires")
        XCTAssertNil(coordinator.content.resumingCue)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertEqual(coordinator.surfaceFrame, home)
    }

    @MainActor
    func testShortestReactionAppliesOnBothSurfacesAtNextWholeCycleStart() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        h.minimumReactionDuration = 30
        let log = PetActivityLogStore()
        let desktop = h.coordinator(pets, activityLog: log)
        var header = PetHeaderRhythm()
        func checkHeader() {
            header.observe(
                .init(frame: h.frame, generatedAt: h.generatedAt ?? h.time, backfillInProgress: false),
                factualState: .running, statusIsHealth: false, completionReactions: true, canAnimate: true,
                now: h.time, minimumReactionDuration: h.minimumReactionDuration, ambientInterval: nil,
                decorativeSpacing: h.frequency.decorativeSpacing, log: log
            )
        }
        defer { desktop.shutdown(); pets.shutdown() }
        desktop.setEnabled(true)
        try await waitUntil { desktop.isShowing }
        h.tick()
        checkHeader()

        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        checkHeader()
        let cue = try XCTUnwrap(desktop.content.acknowledgment)
        let end = h.time.addingTimeInterval(30.24)
        XCTAssertEqual(cue.duration, 30.24, accuracy: 0.000001)
        XCTAssertEqual(header.displayedCue, cue)
        XCTAssertEqual(h.activeCueDeadlines, [end])

        h.minimumReactionDuration = 3
        tickActivity(after: 1, in: h)
        checkHeader()
        XCTAssertEqual(desktop.content.acknowledgment, cue)
        XCTAssertEqual(header.displayedCue, cue)
        XCTAssertEqual(h.activeCueDeadlines, [end], "The existing deadline must not move")

        try await publishLive(.subagentCompleted, token: 2, after: 29, in: h)
        checkHeader()
        XCTAssertEqual(desktop.content.acknowledgment, cue)
        XCTAssertEqual(header.displayedCue, cue)
        XCTAssertEqual(header.rhythm.pending?.liveTokens, [2])
        h.time = end.addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        checkHeader()
        let next = try XCTUnwrap(desktop.content.acknowledgment)
        XCTAssertEqual(next.startedAt, h.time, "No decorative cooldown between queued reactions")
        XCTAssertEqual(next.duration, 3.36, accuracy: 0.000001)
        XCTAssertEqual(header.displayedCue, next)
        h.tickCue(after: 3.361)
        checkHeader()
        XCTAssertNil(desktop.content.acknowledgment)
        XCTAssertNil(header.displayedCue)
        for surface in [PetActivityLogSurface.header, .desktop] {
            let decisions = log.log.entries.filter { entry in
                guard entry.surface == surface else { return false }
                if case .reactionStarted = entry.event { return true }
                return false
            }.map(\.event)
            XCTAssertEqual(decisions, [.reactionStarted(.jumping, seconds: 30), .reactionStarted(.jumping, seconds: 3)])
            XCTAssertTrue(decisions.first?.detail.contains("30 s") == true, "Explains the planned duration")
        }
    }

    @MainActor
    func testWorkingStaysVisibleAcrossNewEvidenceAndManyCyclesWithoutRoamingOrFiniteCue() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        XCTAssertEqual(coordinator.content.state, .running)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertEqual(coordinator.content.provenance, .copilot(.sessionLog))
        XCTAssertFalse(coordinator.isRoaming)
        try await publishLive(.workStarted, token: 1, after: 1, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment, "Fresh evidence is not a new sprite cue")
        XCTAssertEqual(coordinator.content.state, .running)
        let frame = coordinator.surfaceFrame
        for _ in 0..<18 {
            tickActivity(after: 5, in: harness)
            XCTAssertEqual(coordinator.content.state, .running)
            XCTAssertNil(coordinator.content.acknowledgment)
            XCTAssertEqual(coordinator.surfaceFrame, frame)
            XCTAssertFalse(coordinator.isRoaming)
        }
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
    }

    @MainActor
    func testFiniteCompletionSurvivesActionsAndPointerThenShowsCurrentActorAndSource() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        h.minimumReactionDuration = 5
        h.frame.sessions[0] = .init(rootWork: h.time, childActors: [.init(role: .review, work: h.time)])
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        XCTAssertEqual(c.content.state, .review)
        XCTAssertEqual(c.content.provenance.badge, "Copilot · Log")
        h.frame.sessions[0].children["0"]?.end = h.time.addingTimeInterval(1)
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        let jump = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(jump.row, .jumping)
        XCTAssertEqual(jump.duration, 5.04, accuracy: 0.000001)
        XCTAssertTrue(c.playAction(.waving), "A manual preview can wait, but must not cut a finite Copilot cue")
        XCTAssertEqual(c.content.acknowledgment, jump)
        // A primary click outside the pet resets the click sequence, not a finite sprite.
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.pointer = CGPoint(x: frame.minX - 20, y: frame.midY)
        h.buttonDown = true
        h.probe(after: 0.125)
        h.buttonDown = false
        h.probe(after: 0.125)
        XCTAssertEqual(c.content.acknowledgment, jump)
        h.completionReactions = false
        h.activityChanges.send(())
        try await drain()
        XCTAssertEqual(c.content.acknowledgment, jump, "opting out cannot stop the playing jump")
        h.time = cueEnd(jump).addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        let preview = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(preview.source, .actions)
        XCTAssertEqual(preview.row, .waving)
        h.time = try XCTUnwrap(preview.endsAt).addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertEqual(c.content.state, .running, "finished review does not resume after the cue")
        XCTAssertEqual(c.content.provenance, .copilot(.sessionLog))
    }

    @MainActor
    func testAmbientAndActualLocalModelStartsObeyOneDecorativeSpacingWindow() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.frequency = .frequent
        h.ambientLife = 9
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        let delays = ManualExpressionDelays()
        let controller = PetExpressionController(
            inputs: .init(
                snapshots: h.activityChanges.map { [unowned h] _ in
                    PetExpressionSnapshot(frame: h.frame, generatedAt: h.generatedAt ?? h.time, backfillInProgress: false)
                }.eraseToAnyPublisher(),
                completionReactions: { false },
                surfaceVisible: { [unowned c] in c.isShowing }, dragging: { [unowned c] in c.isDragging },
                statusAllowsAccent: { _ in true }, changes: h.activityChanges.eraseToAnyPublisher(),
                decorativeSpacing: { [unowned h] in h.frequency.decorativeSpacing }
            ),
            floatingContent: c.content,
            choiceRequester: { query, _ in
                PetExpressionResponse.choice(fromModelText: #"{"expression":"none","animation":"work"}"#, query: query)
            },
            animationSink: c, sleeper: { await delays.sleep($0) },
            defaults: FloatingPetC1Defaults(initialValues: [PresentationPreferences.petExpressionsKey: true]),
            now: { [unowned h] in h.time }, activityLog: log
        )
        defer { controller.shutdown(); delays.wakeAll(); c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        h.activityChanges.send(())
        try await drain()
        h.tick()
        for _ in 0..<4 { tickActivity(after: 5, in: h) }
        let ambient = try XCTUnwrap(log.log.entries.first { $0.event == .restingStarted(seconds: 9) })
        XCTAssertEqual(c.content.provenance.badge, "Pet")
        // A committed token can remain as expression context after current activity ends.
        try await publishLive(.workStarted, token: 1, after: 0.125, in: h)
        for seconds in [1.0, 2, 3, 4, 5.9] {
            h.time = ambient.at.addingTimeInterval(seconds)
            h.generatedAt = h.time
            h.tickCue()
            h.tick()
            try await drain()
        }
        XCTAssertTrue(log.log.entries.contains { $0.event == .accentRequested(.workStarted) },
                      "the real expression controller must receive the injected context in this scenario")
        let early = log.log.entries.filter {
            $0.event == .modelAnimationStarted(.work) && $0.at.timeIntervalSince(ambient.at) < 6
        }
        XCTAssertTrue(early.isEmpty, "A rendered local-model cue began \(early.map { $0.at.timeIntervalSince(ambient.at) })s after ambient; Frequent requires 6s across paths")
    }

    @MainActor
    func testVisibleDesktopAccentCountsEvenWhenItsRequestedPoseIsDeclined() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frequency = .frequent
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        let delays = ManualExpressionDelays()
        let controller = PetExpressionController(
            inputs: .init(
                snapshots: h.activityChanges.map { [unowned h] _ in
                    PetExpressionSnapshot(frame: h.frame, generatedAt: h.generatedAt ?? h.time, backfillInProgress: false)
                }.eraseToAnyPublisher(),
                completionReactions: { false },
                surfaceVisible: { [unowned c] in c.isShowing }, dragging: { false },
                statusAllowsAccent: { _ in true }, changes: h.activityChanges.eraseToAnyPublisher(),
                decorativeSpacing: { 6 }
            ),
            floatingContent: c.content,
            choiceRequester: { query, _ in
                PetExpressionResponse.choice(fromModelText: #"{"expression":"nod","animation":"work"}"#, query: query)
            },
            animationSink: c, sleeper: { await delays.sleep($0) },
            defaults: FloatingPetC1Defaults(initialValues: [PresentationPreferences.petExpressionsKey: true]),
            now: { [unowned h] in h.time }, activityLog: log
        )
        defer { controller.shutdown(); delays.wakeAll(); c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        h.activityChanges.send(())
        try await drain()
        XCTAssertEqual(c.content.state, .running)
        try await publishLive(.workStarted, token: 1, after: 1, in: h)
        try await waitUntil { c.content.expression?.expression == .nod }
        let accentStart = try XCTUnwrap(log.log.entries.last { $0.event == .accentShown(.nod) }).at
        XCTAssertTrue(log.log.entries.contains { $0.event == .modelAnimationSkipped(.work, .copilotActive) })
        XCTAssertNil(c.content.acknowledgment)

        h.frame.sessions = []
        tickActivity(after: 2, in: h)
        XCTAssertEqual(c.content.state, .idle)
        let accepted = c.playModelAnimation(.init(animation: .work, detectedAt: h.time, freshness: 6, liveTokens: [2]))
        if accepted {
            h.tickCue(after: 3.9)
            XCTAssertNotEqual(c.content.acknowledgment?.state(at: h.time), .running)
            h.tickCue(after: 0.101)
        }
        let early = log.log.entries.filter {
            $0.event == .modelAnimationStarted(.work) && $0.at.timeIntervalSince(accentStart) < 6
        }
        XCTAssertTrue(early.isEmpty, "A visible accent counts even though its requested companion pose was declined")
    }

    func testProvenanceExposesTextForDesktopAndCompactHeaderWithoutColor() {
        for (source, desktop, header, accessibility) in [
            (PetShownProvenance.copilot(.nativeLive), "Copilot · Live", "C", "Live"),
            (.copilot(.sessionLog), "Copilot · Log", "C", "Session log"),
            (.pet, "Pet", "P", "spontaneous"), (.mouse, "Mouse", "M", "Mouse"),
            (.actions, "You", "Y", "Your Action"), (.localModel, "Model", "L", "Local model"),
            (.none, "", "", "Resting"),
        ] {
            XCTAssertEqual(source.badge(showingOrigins: true), desktop)
            XCTAssertEqual(source.compactBadge(showingOrigins: true), header)
            XCTAssertEqual(source.badge(showingOrigins: false), "", source.label)
            XCTAssertEqual(source.compactBadge(showingOrigins: false), "", source.label)
            XCTAssertTrue(source.label.contains(accessibility))
        }
    }

    @MainActor
    func testRhythmFirstAndReopenedDesktopBaselineHiddenEventsRatherThanReplay() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.completionReactions = true
        harness.frame.liveEvents = [.init(kind: .subagentCompleted, at: harness.time, token: 1)]
        harness.frame.reactions = [.init(kind: .subagentCompleted, at: harness.time, token: 1)]
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment, "Initial eligible live data is still a baseline")
        try await publishLive(.subagentCompleted, token: 2, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .jumping)
        coordinator.setEnabled(false)
        assertHidden(coordinator, harness)
        XCTAssertNil(coordinator.content.acknowledgment, "Closing cancels the in-progress cycle")
        try await publishLive(.subagentCompleted, token: 3, after: 20, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment)
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment, "An event arriving while absent is not replayed")
        harness.activityChanges.send(())
        harness.tick()
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment, "Duplicate callbacks do not make an acknowledgment")
        try await publishLive(.subagentCompleted, token: 4, after: 1, in: harness)
        let next = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(next.row, .jumping)
        XCTAssertEqual(harness.surfaces.count, 2)
        XCTAssertEqual(harness.surfaces.first?.closeCount, 1)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(harness.activeCueDeadlines, [cueEnd(next)])
    }

    @MainActor
    func testRhythmCompletionOptOutDropsPendingButPreservesPlayingCycleAndUnderlyingWork() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.minimumReactionDuration = 5
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment)
        harness.completionReactions = true
        harness.activityChanges.send(())
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment, "Enabling must not replay the consumed completion")
        try await publishLive(.subagentCompleted, token: 2, after: 1, in: harness)
        let jump = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(jump.row, .jumping)
        XCTAssertEqual(jump.duration, 5.04, accuracy: 0.000001)
        let factual = PetActivityResolver.resolve(
            frame: harness.frame, generatedAt: harness.generatedAt,
            pollIntervalSeconds: 5, now: harness.time, acknowledgesCompletions: true
        )
        XCTAssertEqual(factual.state, .running)
        XCTAssertEqual(factual.headline, "Working")
        XCTAssertTrue(factual.detail.contains("work continues"))
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.idle), 0)
        try await publishLive(.subagentCompleted, token: 3, after: 0.1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, jump, "A waiting completion must not replace the playing jump")
        harness.completionReactions = false
        harness.activityChanges.send(())
        try await drain()
        XCTAssertEqual(coordinator.content.acknowledgment, jump)
        harness.time = cueEnd(jump).addingTimeInterval(0.001)
        harness.tickCue()
        XCTAssertNil(coordinator.content.acknowledgment, "Opt-out drops waiting completion")
        harness.completionReactions = true
        harness.time = harness.time.addingTimeInterval(16)
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment, "Neither the completion nor work cue can replay")
        try await publishLive(.subagentCompleted, token: 4, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .jumping)
        XCTAssertEqual(coordinator.content.state, .running)
    }

    @MainActor
    func testReduceMotionAndOcclusionCutWhileBackfillDoesNotStartOrCutExistingCompletion() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.completionReactions = true
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        XCTAssertFalse(coordinator.roams)
        XCTAssertEqual(harness.reduceMotionSubscriptions, 1)
        var token: UInt64 = 0
        for reason in ["reduceMotion", "occlusion", "backfill"] {
            token += 1
            try await publishLive(.subagentCompleted, token: token, after: 16, in: harness)
            let playing = try XCTUnwrap(coordinator.content.acknowledgment, reason)
            switch reason {
            case "reduceMotion":
                harness.reducesMotion = true
                harness.reduceMotionChanges.send(())
            case "occlusion": coordinator.content.isOccluded = true
            default:
                harness.backfillInProgress = true
                harness.activityChanges.send(())
            }
            try await drain()
            XCTAssertEqual(coordinator.content.acknowledgment, reason == "backfill" ? playing : nil, reason)
            token += 1
            try await publishLive(.subagentCompleted, token: token, after: 1, in: harness)
            XCTAssertEqual(coordinator.content.acknowledgment, reason == "backfill" ? playing : nil, reason)
            harness.reducesMotion = false
            coordinator.content.isOccluded = false
            harness.backfillInProgress = false
            harness.reduceMotionChanges.send(())
            harness.activityChanges.send(())
            try await drain()
            harness.time = harness.time.addingTimeInterval(16)
            harness.tick()
            XCTAssertNil(coordinator.content.acknowledgment, "Recovery/cooldown cannot replay \(reason)")
        }
        XCTAssertEqual(coordinator.content.state, .running)
        XCTAssertEqual(harness.tickerIntervals.first, 5)
        XCTAssertTrue(harness.tickerIntervals.dropFirst().allSatisfy { abs($0 - 3.36) < 0.000001 },
                      "Only bounded event end checks")
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertEqual(harness.motionIntervals, [FloatingPetClock.probeFarInterval])
    }

    @MainActor
    func testRhythmHoverCannotCutPlayingCompletionButDragCancelsWithoutReplay() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        harness.completionReactions = true
        let log = PetActivityLogStore()
        let coordinator = harness.coordinator(pets, activityLog: log)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: harness)
        let jump = try XCTUnwrap(coordinator.content.acknowledgment)
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        harness.pointer = CGPoint(x: frame.midX, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        XCTAssertTrue(coordinator.capturesPointer)
        XCTAssertEqual(coordinator.content.acknowledgment, jump, "Hover must not cut or replace a finite jump")
        try await publishLive(.subagentCompleted, token: 2, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, jump, "A new reaction cannot cut the jumping cycle")
        XCTAssertEqual(coordinator.reactionQueueSnapshot(at: harness.time)?.pending.count, 1)
        let pendingLink = try XCTUnwrap(log.log.entries.last { $0.event == .observed(.subagentCompleted) }).sequence
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: harness.pointer))
        XCTAssertTrue(coordinator.isDragging)
        XCTAssertFalse(coordinator.content.isCarried)
        tickActivity(after: 0.125, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, jump, "A stationary press does not cut the playing jump")
        XCTAssertEqual(coordinator.reactionQueueSnapshot(at: harness.time)?.pending.count, 1)
        XCTAssertFalse(log.log.entries.contains { $0.event == .reactionSkipped(.cannotAnimate) })
        harness.pointer.x -= 8
        coordinator.floatingPetDragMoved(to: harness.pointer)
        XCTAssertTrue(coordinator.content.isCarried, "Move beyond the threshold, not just press")
        try await publishLive(.subagentCompleted, token: 3, after: 1, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment, "Dragging consumes live tokens")
        XCTAssertEqual(coordinator.reactionQueueSnapshot(at: harness.time)?.pending, [])
        let cancellation = try XCTUnwrap(log.log.entries.first {
            $0.surface == .desktop && $0.event == .reactionSkipped(.cannotAnimate) && $0.links == [pendingLink]
        })
        XCTAssertEqual(cancellation.unlinkedSources, 0, "The drag accounts for the completion that was already waiting")
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: harness.pointer)
        harness.pointer = CGPoint(x: frame.maxX + 200, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertFalse(coordinator.capturesPointer)
        harness.time = harness.time.addingTimeInterval(16)
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment, "Release/hover exit cannot replay")
        try await publishLive(.subagentCompleted, token: 4, after: 1, in: harness)
        XCTAssertNotNil(coordinator.content.acknowledgment)
        try await publishLive(.subagentCompleted, token: 5, after: 0.125, in: harness)
        XCTAssertEqual(coordinator.reactionQueueSnapshot(at: harness.time)?.pending.count, 1)
        let lastLink = try XCTUnwrap(log.log.entries.last { $0.event == .observed(.subagentCompleted) }).sequence
        // A genuine pickup and drop can both occur before the next activity
        // refresh. Safety must not depend on which callback wins that race.
        let relocated = try XCTUnwrap(coordinator.surfaceFrame)
        harness.pointer = CGPoint(x: relocated.midX, y: relocated.midY)
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: harness.pointer))
        harness.pointer.x -= 8
        coordinator.floatingPetDragMoved(to: harness.pointer)
        XCTAssertTrue(coordinator.content.isCarried)
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: harness.pointer)
        let afterDrop = try XCTUnwrap(coordinator.reactionQueueSnapshot(at: harness.time))
        XCTAssertNil(afterDrop.playing)
        XCTAssertEqual(afterDrop.pending, [], "A quick actual drag cannot keep a stale completion")
        XCTAssertTrue(log.log.entries.contains {
            $0.surface == .desktop && $0.event == .reactionSkipped(.cannotAnimate) && $0.links == [lastLink]
        }, "A quick drag must account for the waiting completion too")
    }

    @MainActor
    func testRhythmBusyImportDiscardsCuesUntilSyntheticWorkerUnwinds() async throws {
        let pets = try await pets(library(), transport: FloatingPetC1HeldTransport.self)
        let harness = FloatingPetC1Harness()
        harness.completionReactions = true
        let coordinator = harness.coordinator(pets)
        defer {
            FloatingPetC1HeldTransport.fail()
            coordinator.shutdown()
            pets.shutdown()
        }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: harness)
        XCTAssertNotNil(coordinator.content.acknowledgment)
        // Existing in-process URLProtocol sentinel; no transport reaches a provider.
        pets.urlText = "https://petdex.dev/pets/synthetic-pet"
        pets.lookUp()
        XCTAssertTrue(pets.isBusy)
        try await waitUntil { FloatingPetC1HeldTransport.isHolding }
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment, "Busy cancels the active cycle")
        try await publishLive(.subagentCompleted, token: 2, after: 1, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment)
        FloatingPetC1HeldTransport.fail()
        try await waitUntil { !pets.isBusy }
        try await drain()
        harness.time = harness.time.addingTimeInterval(16)
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment, "Worker recovery must not replay blocked tokens")
        try await publishLive(.subagentCompleted, token: 3, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .jumping)
    }

    @MainActor
    func testRhythmPointerMaskUsesRestAndEffectiveCueRowAndExpiresWithoutActivityPoll() async throws {
        let store = PetLibraryStore(location: .inMemory)
        _ = try await store.setShowsPet(false)
        _ = try await store.publish(
            FloatingPetC1Fixture.package(rhythmRows: true), source: .localArchive,
            usageConfirmedAt: FloatingPetC1Harness.epoch, select: true
        )
        let pets = try await pets(store)
        let harness = FloatingPetC1Harness()
        harness.frame = .empty
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        // Disjoint opaque blocks: Running at atlas x=16...47, Idle at x=80...111.
        let runningOnly = CGPoint(x: frame.minX + 16, y: frame.midY)
        let idleOnly = CGPoint(x: frame.minX + 48, y: frame.midY)
        harness.pointer = runningOnly
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        XCTAssertFalse(coordinator.capturesPointer, "This pixel is outside the Idle mask")
        harness.pointer = CGPoint(x: frame.minX - 40, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.playAction(.running))
        let cue = try XCTUnwrap(coordinator.content.acknowledgment)
        harness.pointer = runningOnly
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.capturesPointer, "The displayed preview owns the opaque pixels")
        XCTAssertEqual(coordinator.content.acknowledgment, cue, "Hover must not cut that preview")
        harness.time = cueEnd(cue).addingTimeInterval(0.001)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.capturesPointer, "Expired cue mask reverts before the five-second activity tick")
        harness.pointer = idleOnly
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.capturesPointer, "Rest keeps its own opaque region")
        let wave = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(wave.row, .waving, "Moving from the expired Running-only pixel onto opaque rest starts a Wave")
        XCTAssertEqual(wave.startedAt, harness.time)
        XCTAssertGreaterThan(wave.startedAt, cue.startedAt, "The Wave is a fresh cue, not the expired live cue")
    }

    // AppModel.init starts the real collector and has no headless initializer,
    // so PetExpressionInputs.app cannot safely be called here. This bridge uses
    // the real pet/coordinator predicates and publishers from that factory;
    // snapshots/status/requester/timing alone are synthetic. In particular,
    // removal is a real private surface release, not an injected visibility bit.
    @MainActor
    private func expressionController(
        pets: PetController, coordinator: FloatingPetCoordinator,
        harness: FloatingPetC1Harness, probe: FloatingPetC1ExpressionProbe
    ) -> PetExpressionController {
        harness.defaults.values[PresentationPreferences.petExpressionsKey] = true
        return PetExpressionController(
            inputs: .init(
                snapshots: probe.snapshots.eraseToAnyPublisher(),
                completionReactions: { true },
                surfaceVisible: {
                    (pets.popoverVisible && pets.displaySheet != nil)
                        || (coordinator.isShowing && !coordinator.content.isOccluded)
                },
                dragging: { coordinator.isDragging },
                statusAllowsAccent: { date in
                    !PetActivityResolver.resolve(
                        frame: harness.frame, generatedAt: harness.generatedAt,
                        pollIntervalSeconds: harness.pollInterval, now: date
                    ).isHealth
                },
                changes: Publishers.MergeMany(
                    pets.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                    coordinator.$isShowing.map { _ in () }.eraseToAnyPublisher(),
                    coordinator.content.$isOccluded.map { _ in () }.eraseToAnyPublisher()
                ).eraseToAnyPublisher()
            ),
            floatingContent: coordinator.content,
            requester: { event, _ in await probe.request(event) },
            sleeper: { seconds in await probe.sleep(seconds) },
            defaults: harness.defaults, now: { harness.time }
        )
    }

    @MainActor
    func testExpressionCancellationAndAccentDropFollowActualDesktopOcclusionAndSurfaceRemoval() async throws {
        for removeSurface in [false, true] {
            for replyBeforeHiding in [false, true] {
                let pets = try await pets(library())
                let harness = FloatingPetC1Harness()
                let coordinator = harness.coordinator(pets)
                let probe = FloatingPetC1ExpressionProbe()
                coordinator.setEnabled(true)
                try await waitUntil { coordinator.isShowing }
                let expressions = expressionController(
                    pets: pets, coordinator: coordinator, harness: harness, probe: probe
                )
                defer { expressions.shutdown(); coordinator.shutdown(); pets.shutdown(); probe.releaseAll() }
                XCTAssertFalse(pets.popoverVisible)
                XCTAssertNil(pets.displaySheet)
                XCTAssertNotNil(coordinator.content.sheet)
                XCTAssertEqual(harness.surfaces.count, 1)
                var showing: [Bool] = []
                let presence = coordinator.$isShowing.sink { showing.append($0) }
                defer { presence.cancel() }
                probe.publish(frame: harness.frame, at: harness.time)
                try await drain()
                harness.time = harness.time.addingTimeInterval(1)
                probe.publish(frame: harness.frame, at: harness.time, event: .workStarted)
                try await waitUntil { probe.calls.count == 1 }
                XCTAssertEqual(probe.calls, [.workStarted], "The shown desktop must actually launch a request")
                if replyBeforeHiding {
                    probe.reply(0, .focus)
                    try await waitUntil { expressions.overlay != nil }
                    XCTAssertEqual(coordinator.content.expression?.expression, .focus)
                }

                if removeSurface {
                    harness.displays = []
                    harness.screenChanged()
                    try await waitUntil { !coordinator.isShowing }
                    XCTAssertTrue(coordinator.isEnabled, "Removal is not an enabled-preference change")
                    XCTAssertEqual(showing, [true, false], "Private surface removal must publish its presence")
                    XCTAssertEqual(harness.surfaces.first?.closeCount, 1)
                } else {
                    coordinator.content.isOccluded = true
                    XCTAssertTrue(coordinator.isShowing, "Occlusion changes visibility, not surface presence")
                }
                try await drain() // Receives real publishers on the next main turn.
                XCTAssertNil(expressions.overlay)
                XCTAssertNil(coordinator.content.expression)
                harness.time = harness.time.addingTimeInterval(1)
                probe.publish(frame: harness.frame, at: harness.time, event: .workAdded)
                try await drain()
                XCTAssertEqual(expressions.requestsStarted, 1, "Meaningful events while hidden start nothing")
                if !replyBeforeHiding {
                    XCTAssertTrue(expressions.hasRequestInFlight)
                    probe.reply(0, .focus) // An uncooperative requester delivers after cancellation.
                    try await waitUntil { !expressions.hasRequestInFlight }
                    XCTAssertEqual(probe.cancelledAtReturn, [true])
                    XCTAssertNil(expressions.overlay)
                    XCTAssertNil(coordinator.content.expression)
                }

                if removeSurface {
                    harness.displays = [FloatingPetC1Harness.display(1, x: 0)]
                    harness.screenChanged()
                    try await waitUntil { coordinator.isShowing }
                    XCTAssertEqual(showing, [true, false, true])
                } else {
                    coordinator.content.isOccluded = false
                }
                harness.time = harness.time.addingTimeInterval(11)
                probe.releaseSleeps()
                probe.publish(frame: harness.frame, at: harness.time)
                try await drain()
                XCTAssertEqual(expressions.requestsStarted, 1, "Restoration must not replay hidden work")
                XCTAssertNil(expressions.overlay, "Neither late results nor clear tasks may resurrect an accent")
                harness.time = harness.time.addingTimeInterval(1)
                probe.publish(frame: harness.frame, at: harness.time, event: .workStarted)
                try await waitUntil { probe.calls.count == 2 }
                probe.reply(1, .focus)
                try await waitUntil { expressions.overlay != nil }
                XCTAssertEqual(coordinator.content.expression?.expression, .focus,
                               "A fresh meaningful event works after the real surface becomes visible again")
                expressions.shutdown()
                probe.releaseAll()
                try await drain()
                XCTAssertNil(coordinator.content.expression)
            }
        }
    }

    @MainActor
    func testVisibleHeaderStillPermitsExpressionsWithOccludedOrRemovedDesktop() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        let probe = FloatingPetC1ExpressionProbe()
        coordinator.setEnabled(true)
        pets.setShowsPet(true)
        pets.setPopoverVisible(true)
        try await waitUntil { coordinator.isShowing && pets.displaySheet != nil }
        coordinator.content.isOccluded = true
        let expressions = expressionController(
            pets: pets, coordinator: coordinator, harness: harness, probe: probe
        )
        defer { expressions.shutdown(); coordinator.shutdown(); pets.shutdown(); probe.releaseAll() }
        probe.publish(frame: harness.frame, at: harness.time)
        try await drain()
        harness.time = harness.time.addingTimeInterval(1)
        probe.publish(frame: harness.frame, at: harness.time, event: .workStarted)
        try await waitUntil { probe.calls.count == 1 }
        harness.displays = []
        harness.screenChanged()
        try await waitUntil { !coordinator.isShowing }
        try await drain()
        probe.reply(0, .focus)
        try await waitUntil { expressions.overlay != nil }
        XCTAssertEqual(probe.cancelledAtReturn, [false],
                       "A visible header independently permits the request despite occlusion and removal")
        XCTAssertEqual(expressions.overlay?.expression, .focus)
        pets.setPopoverVisible(false)
        try await drain()
        XCTAssertNil(expressions.overlay)
        harness.time = harness.time.addingTimeInterval(1)
        probe.publish(frame: harness.frame, at: harness.time, event: .workAdded)
        try await drain()
        XCTAssertEqual(expressions.requestsStarted, 1, "Closing the only visible surface launches nothing")
        pets.setPopoverVisible(true)
        harness.time = harness.time.addingTimeInterval(11)
        probe.publish(frame: harness.frame, at: harness.time)
        try await drain()
        XCTAssertNil(expressions.overlay)
        XCTAssertEqual(expressions.requestsStarted, 1)
        harness.time = harness.time.addingTimeInterval(1)
        probe.publish(frame: harness.frame, at: harness.time, event: .workStarted)
        try await waitUntil { probe.calls.count == 2 }
        probe.reply(1, .focus)
        try await waitUntil { expressions.overlay != nil }
        expressions.shutdown()
        probe.releaseAll()
        try await drain()
    }
}

extension FloatingPetC1Tests {
    @MainActor
    private func publishCompletionBurst(_ range: ClosedRange<UInt64>, in h: FloatingPetC1Harness) async throws {
        h.generatedAt = h.time
        h.frame.liveEvents.append(contentsOf: range.map { .init(kind: .subagentCompleted, at: h.time, token: $0) })
        h.activityChanges.send(())
        try await drain()
    }

    @MainActor
    func testUnifiedScheduleObservesCompletionAtHandoffBeforeUserCuesAndNeverCutsAnAction() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        let first = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(first.source, .copilot(.sessionLog))
        let actionAt = h.time
        XCTAssertTrue(c.playAction(.review))
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)
        h.probe(after: 0.125)
        let waveAt = h.time
        let before = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(before.pending.map(\.row), [.review, .waving])
        XCTAssertEqual(before.pending.map(\.queuedAt), [actionAt, waveAt])

        h.time = try XCTUnwrap(first.endsAt)
        // The freshly committed snapshot is already available at the old cue's
        // exact deadline. It must be observed before any waiting user cue starts.
        try await publishLive(.subagentCompleted, token: 2, after: 0, in: h)
        let atHandoff = try XCTUnwrap(c.animationSchedule(at: h.time))
        let second = try XCTUnwrap(atHandoff.current)
        XCTAssertEqual(second.source, .copilot(.sessionLog))
        XCTAssertEqual(second.startedAt, h.time)
        XCTAssertEqual(atHandoff.pending, before.pending)
        XCTAssertFalse(log.log.entries.contains { $0.event == .manualStarted(.review) || $0.event == .pointerCueStarted(.waving) })

        h.pointer.x = frame.minX - 200
        h.probe()
        h.time = try XCTUnwrap(second.endsAt)
        h.generatedAt = h.time
        h.tickCue()
        let action = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(action.row, .review)
        XCTAssertEqual(action.source, .actions)
        XCTAssertEqual(action.startedAt, h.time)
        XCTAssertTrue(c.playAction(.failed))
        try await publishLive(.subagentCompleted, token: 3, after: 0.125, in: h)
        let held = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(held.current, action)
        XCTAssertEqual(held.pending.map(\.source), [.copilot(.sessionLog), .actions])
        XCTAssertEqual(held.pending.map(\.row), [.jumping, .failed])
        let actionEnd = try XCTUnwrap(action.endsAt)
        h.time = actionEnd.addingTimeInterval(-0.001)
        h.tick()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current, action)
        XCTAssertEqual(h.activeCueDeadlines, [actionEnd])
        h.time = actionEnd
        h.generatedAt = h.time
        h.tickCue()
        let third = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(third.source, .copilot(.sessionLog))
        XCTAssertEqual(third.startedAt, actionEnd)
        XCTAssertTrue(log.log.entries.contains { $0.event == .manualFinished(.review) })
        XCTAssertFalse(log.log.entries.contains { if case .manualStopped(.review, _) = $0.event { true } else { false } })
        h.time = try XCTUnwrap(third.endsAt)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.row, .failed)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.source, .actions)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
    }

    @MainActor
    func testUnifiedScheduleHoverHoldsOldestActionAndPreservesCopilotPriorityAndUserOrder() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        let first = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(first.source, .copilot(.sessionLog))
        let reviewAt = h.time
        XCTAssertTrue(c.playAction(.review))
        h.time = h.time.addingTimeInterval(0.125)
        let idleAt = h.time
        XCTAssertTrue(c.playAction(.idle))

        let frame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.setNonPrimaryButton(1, down: true) // Enter without requesting an unrelated Wave.
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)
        h.probe()
        h.setNonPrimaryButton(1, down: false)
        h.probe()
        for _ in 1...4 { try click(c, h, clickCount: 1) }
        let oopsAt = h.time
        let requested = [reviewAt, idleAt, oopsAt]
        let waiting = try XCTUnwrap(c.animationSchedule(at: h.time)?.pending)
        XCTAssertEqual(waiting.map(\.row), [.review, .idle, .failed])
        XCTAssertEqual(waiting.map(\.source), [.actions, .actions, .mouse])
        XCTAssertEqual(waiting.compactMap(\.queuedAt), requested)
        XCTAssertEqual(waiting.compactMap(\.expiresAt), requested.map { $0.addingTimeInterval(60) })
        XCTAssertEqual(h.activeCueDeadlines, [try XCTUnwrap(first.endsAt)])
        func userDecisions() -> [PetActivityLogEntry] {
            log.log.entries.filter { $0.origin == .manual || $0.origin == .interaction || $0.origin == .pointer }
        }

        h.time = try XCTUnwrap(first.endsAt)
        h.generatedAt = h.time
        h.tickCue()
        let held = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertTrue(c.capturesPointer, "The pointer never left during the reaction")
        XCTAssertEqual(held.playingCount, 0)
        XCTAssertEqual(held.pending, waiting, "A waiting Oops must not bypass the blocked Action")
        XCTAssertEqual(h.activeCueDeadlines, [reviewAt.addingTimeInterval(60)])
        XCTAssertTrue(userDecisions().isEmpty, "A request still waiting has neither started nor been refused")

        try await publishLive(.subagentCompleted, token: 2, after: 0.125, in: h)
        let second = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(second.source, .copilot(.sessionLog))
        XCTAssertEqual(second.startedAt, h.time)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, waiting)
        XCTAssertEqual(h.activeCueDeadlines, [try XCTUnwrap(second.endsAt)])
        h.time = try XCTUnwrap(second.endsAt)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, waiting)
        XCTAssertTrue(userDecisions().isEmpty)

        h.pointer.x = frame.minX - 200
        h.probe(after: 0.125)
        XCTAssertFalse(c.capturesPointer)
        let departure = h.time
        let expected: [(PetAnimationState, PetShownProvenance, PetActivityLogEvent)] = [
            (.review, .actions, .manualStarted(.review)),
            (.idle, .actions, .manualStarted(.idle)),
            (.failed, .mouse, .oopsStarted)
        ]
        var startDates: [Date] = []
        func userStarts() -> [PetActivityLogEntry] {
            userDecisions().filter {
                switch $0.event { case .manualStarted, .oopsStarted, .pointerCueStarted: true; default: false }
            }
        }
        for (index, (row, source, _)) in expected.enumerated() {
            let schedule = try XCTUnwrap(c.animationSchedule(at: h.time))
            let playing = try XCTUnwrap(schedule.current)
            XCTAssertEqual(playing.row, row)
            XCTAssertEqual(playing.source, source)
            XCTAssertEqual(playing.startedAt, h.time)
            XCTAssertEqual(schedule.pending, Array(waiting.dropFirst(index + 1)))
            startDates.append(h.time)
            XCTAssertEqual(userStarts().map(\.at), startDates)
            XCTAssertEqual(userStarts().map(\.event), expected.prefix(index + 1).map { $0.2 })
            h.time = try XCTUnwrap(playing.endsAt).addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
        }
        XCTAssertEqual(startDates.first, departure)
        h.deliverOldTicks()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
        XCTAssertEqual(userStarts().map(\.at), startDates)
        XCTAssertEqual(userDecisions().map(\.event),
                       [.manualStarted(.review), .manualFinished(.review),
                        .manualStarted(.idle), .manualFinished(.idle), .oopsStarted])
        XCTAssertEqual(log.log.entries.filter { if case .reactionStarted = $0.event { true } else { false } }.map(\.at),
                       [try XCTUnwrap(first.startedAt), try XCTUnwrap(second.startedAt)])
    }

    @MainActor
    func testUnifiedScheduleHoverLeavesOnlyOriginalActionExpiryDeadlineAndLogsExpiryOnce() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        let completionEnd = try XCTUnwrap(c.animationSchedule(at: h.time)?.current?.endsAt)
        h.time = h.time.addingTimeInterval(0.25)
        let requested = h.time
        let expires = requested.addingTimeInterval(60)
        XCTAssertTrue(c.playAction(.review))
        let waiting = try XCTUnwrap(c.animationSchedule(at: h.time)?.pending.first)
        XCTAssertEqual(waiting.queuedAt, requested)
        XCTAssertEqual(waiting.expiresAt, expires)
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.setNonPrimaryButton(1, down: true)
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)
        h.probe()
        h.setNonPrimaryButton(1, down: false)
        h.probe()

        h.time = completionEnd
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [waiting])
        let registrations = h.tickerIntervals.count
        for _ in 1...3 {
            tickActivity(after: 0.125, in: h)
            h.probe()
            XCTAssertEqual(h.activeCueDeadlines, [expires])
            XCTAssertEqual(h.tickerIntervals.count, registrations, "No recurring start checks while the pointer holds it")
        }
        h.time = try XCTUnwrap(h.activeCueDeadlines.first)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertEqual(h.time, expires)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [waiting], "The limit is inclusive at 60 seconds")
        XCTAssertFalse(log.log.entries.contains { $0.origin == .manual })

        XCTAssertEqual(h.activeCueDeadlines, [expires.addingTimeInterval(FloatingPetClock.cueCheckMinimumWait)])
        h.time = try XCTUnwrap(h.activeCueDeadlines.first)
        h.generatedAt = h.time
        h.tickCue()
        let expiredAt = h.time
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
        XCTAssertEqual(h.activeCueDeadlines, [])
        h.pointer.x = frame.minX - 200
        h.probe(after: 0.125)
        h.deliverOldTicks()
        XCTAssertFalse(c.capturesPointer)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0)
        let decisions = log.log.entries.filter { $0.origin == .manual }
        XCTAssertEqual(decisions.map(\.event), [.manualNotStarted(.review, .expired)])
        XCTAssertEqual(decisions.map(\.at), [expiredAt])
    }

    @MainActor
    func testUnifiedScheduleCycleEndDeferredActionWaitsUnderHoverAndStartsOnExit() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.frequency = .frequent
        h.ambientLife = 9
        h.roamConfiguration.waveGap = 90...90
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        h.tick()
        for _ in 1...4 { tickActivity(after: 5, in: h) }
        let ambient = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(ambient.source, .pet)
        XCTAssertEqual(ambient.row, .idle)
        tickActivity(after: 0.25, in: h)
        let requested = h.time
        XCTAssertTrue(c.playAction(.review))
        let waiting = try XCTUnwrap(c.animationSchedule(at: h.time)?.pending.first)
        let boundary = try XCTUnwrap(ambient.startedAt).addingTimeInterval(1.1)
        XCTAssertEqual(waiting.queuedAt, requested)
        XCTAssertEqual(waiting.notBefore, boundary)
        XCTAssertEqual(waiting.expiresAt, requested.addingTimeInterval(60))
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.setNonPrimaryButton(1, down: true)
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)
        h.probe(after: 0.125)
        h.setNonPrimaryButton(1, down: false)
        h.probe()
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.row, .idle)
        XCTAssertEqual(h.activeCueDeadlines, [boundary])

        h.time = boundary.addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [waiting])
        XCTAssertEqual(h.activeCueDeadlines, [requested.addingTimeInterval(60)])
        XCTAssertFalse(log.log.entries.contains { $0.origin == .manual })

        h.pointer.x = frame.minX - 200
        h.probe(after: 0.125)
        XCTAssertFalse(c.capturesPointer)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.source, .actions)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.row, .review)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
        let decisions = log.log.entries.filter { $0.origin == .manual }
        XCTAssertEqual(decisions.map(\.event), [.manualStarted(.review)])
        XCTAssertEqual(decisions.map(\.at), [h.time])
    }

    @MainActor
    func testUnifiedScheduleCycleEndDeferredOopsSurvivesOcclusionLoadingAndHealth() async throws {
        for blocker in ["occlusion", "loading", "starting", "paused", "stale"] {
            let pets = try await pets(library(sparse: true), transport: FloatingPetC1HeldTransport.self)
            let h = FloatingPetC1Harness()
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer {
                if blocker == "loading" { FloatingPetC1HeldTransport.fail() }
                c.shutdown()
                pets.shutdown()
            }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            for _ in 1...4 { try click(c, h, clickCount: 1) }
            let requested = h.time
            let schedule = try XCTUnwrap(c.animationSchedule(at: h.time))
            XCTAssertEqual(schedule.current?.row, .waving, blocker)
            XCTAssertEqual(schedule.pending.map(\.row), [.failed], blocker)
            let waiting = try XCTUnwrap(schedule.pending.first)
            XCTAssertEqual(waiting.source, .mouse, blocker)
            XCTAssertEqual(waiting.queuedAt, requested, blocker)
            XCTAssertEqual(waiting.expiresAt, requested.addingTimeInterval(60), blocker)
            let boundary = try XCTUnwrap(waiting.notBefore)
            XCTAssertEqual(schedule.current?.endsAt, boundary, blocker)
            XCTAssertGreaterThan(boundary, requested, blocker)
            switch blocker {
            case "occlusion":
                c.content.isOccluded = true // The same adapter flag covers display sleep and screen lock.
            case "loading":
                pets.urlText = "https://petdex.dev/pets/synthetic-pet"
                pets.lookUp()
                try await waitUntil { pets.isBusy && FloatingPetC1HeldTransport.isHolding }
            case "starting": h.generatedAt = nil
            case "paused": h.frame.ingestionPaused = true
            default: h.generatedAt = h.time.addingTimeInterval(-121)
            }
            h.activityChanges.send(())
            try await drain()
            XCTAssertFalse(c.actionAvailability().isAvailable, blocker)
            h.time = boundary.addingTimeInterval(0.125)
            h.tick()
            let held = try XCTUnwrap(c.animationSchedule(at: h.time))
            XCTAssertEqual(held.playingCount, 0, blocker)
            XCTAssertEqual(held.pending, [waiting], blocker)
            let healthHeadlines = ["starting": "Watcher starting", "paused": "Collector paused", "stale": "Watcher data stale"]
            if let headline = healthHeadlines[blocker] {
                XCTAssertTrue(c.content.isHealthRow, blocker)
                XCTAssertNil(held.current, blocker)
                XCTAssertNil(held.underlying, blocker)
                XCTAssertNil(held.next, blocker)
                XCTAssertEqual(held.pendingCopilot, 0, blocker)
                XCTAssertTrue(held.note?.hasPrefix("\(headline): a status row shows; no animation plays") == true, blocker)
                XCTAssertTrue(PetAnimationScheduleSection.summary(held).hasSuffix(" · waiting 1/50"), blocker)
            }
            XCTAssertEqual(h.activeCueDeadlines, [requested.addingTimeInterval(60)], blocker)
            XCTAssertFalse(log.log.entries.contains { $0.origin == .interaction }, blocker)

            h.time = h.time.addingTimeInterval(0.125)
            switch blocker {
            case "occlusion": c.content.isOccluded = false
            case "loading":
                FloatingPetC1HeldTransport.fail()
                try await waitUntil { !pets.isBusy }
            default:
                h.generatedAt = h.time
                h.frame.ingestionPaused = false
                h.activityChanges.send(())
            }
            try await drain()
            let recovered = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
            XCTAssertEqual(recovered.row, .failed, blocker)
            XCTAssertEqual(recovered.source, .mouse, blocker)
            XCTAssertEqual(recovered.startedAt, h.time, blocker)
            XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [], blocker)
            let started = h.time
            h.time = try XCTUnwrap(recovered.endsAt).addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            h.deliverOldTicks()
            let decisions = log.log.entries.filter { $0.origin == .interaction }
            XCTAssertEqual(decisions.map(\.event), [.oopsStarted], blocker)
            XCTAssertEqual(decisions.map(\.at), [started], blocker)
        }
    }

    @MainActor
    func testUnifiedScheduleHealthCutsActiveAndQueuedCopilotButRetainsWaitingAction() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        try await publishLive(.subagentCompleted, token: 2, after: 0.125, in: h)
        let requested = h.time
        XCTAssertTrue(c.playAction(.review))
        let before = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(before.current?.source, .copilot(.sessionLog))
        XCTAssertEqual(before.underlying?.row, .running)
        XCTAssertEqual(before.pending.map(\.source), [.copilot(.sessionLog), .actions])
        let waiting = try XCTUnwrap(before.pending.last)
        XCTAssertEqual(waiting.queuedAt, requested)
        XCTAssertEqual(waiting.expiresAt, requested.addingTimeInterval(60))
        let links = log.log.entries.filter { $0.event == .observed(.subagentCompleted) }.map(\.sequence)
        XCTAssertEqual(links.count, 2)

        h.frame.ingestionPaused = true
        tickActivity(after: 0.125, in: h)
        let pausedAt = h.time
        XCTAssertTrue(c.content.isHealthRow)
        XCTAssertLessThan(h.time, try XCTUnwrap(before.current?.endsAt))
        let held = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertNil(held.current)
        XCTAssertNil(held.underlying)
        XCTAssertNil(held.next)
        XCTAssertEqual(held.pending, [waiting])
        XCTAssertEqual(held.pendingCopilot, 0)
        XCTAssertTrue(PetAnimationScheduleSection.summary(held).hasSuffix(" · waiting 1/50"))
        let reactions = try XCTUnwrap(c.reactionQueueSnapshot(at: h.time))
        XCTAssertNil(reactions.playing)
        XCTAssertEqual(reactions.pending, [])
        func cuts() -> [PetActivityLogEntry] {
            log.log.entries.filter {
                switch $0.event {
                case .reactionStopped, .reactionSkipped: return true
                default: return false
                }
            }
        }
        XCTAssertEqual(cuts().map(\.event), [.reactionStopped(.statusRow), .reactionSkipped(.statusRow)])
        XCTAssertEqual(cuts().flatMap(\.links), links)
        XCTAssertEqual(cuts().map(\.at), [pausedAt, pausedAt])
        XCTAssertTrue(cuts().allSatisfy { $0.surface == .desktop && $0.unlinkedSources == 0 })
        XCTAssertFalse(log.log.entries.contains { $0.origin == .manual })

        h.frame.ingestionPaused = false
        tickActivity(after: 0.125, in: h)
        let recovered = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(recovered.current?.source, .actions)
        XCTAssertEqual(recovered.current?.row, .review)
        XCTAssertEqual(recovered.current?.startedAt, h.time)
        XCTAssertEqual(recovered.pending, [])
        XCTAssertEqual(log.log.entries.filter { $0.origin == .manual }.map(\.event), [.manualStarted(.review)])
        h.time = try XCTUnwrap(recovered.current?.endsAt).addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        h.deliverOldTicks()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
        XCTAssertEqual(cuts().map(\.at), [pausedAt, pausedAt], "No duplicate cut decisions")
        XCTAssertEqual(log.log.entries.filter { if case .reactionStarted = $0.event { true } else { false } }.count,
                       1, "The cleared completion does not play on recovery")
    }

    @MainActor
    func testUnifiedScheduleHeldModelUsesOneSlotAndItsOwnFreshnessAndYieldsAtCapacity() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        let playing = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(playing.source, .copilot(.sessionLog))
        let detected = h.time
        XCTAssertTrue(c.playModelAnimation(.init(animation: .work, detectedAt: detected, freshness: 6, liveTokens: [])))
        let model = try XCTUnwrap(c.animationSchedule(at: h.time)?.pending.first)
        XCTAssertEqual(model.row, .running)
        XCTAssertEqual(model.source, .localModel)
        XCTAssertEqual(model.notBefore, playing.endsAt)
        XCTAssertEqual(model.expiresAt, detected.addingTimeInterval(6))
        XCTAssertTrue(PetAnimationScheduleSection.describe(model, now: h.time).contains("expires in 6 s"))

        var dates: [Date] = []
        for index in 0..<49 {
            h.time = h.time.addingTimeInterval(0.01)
            dates.append(h.time)
            XCTAssertTrue(c.playAction(index == 48 ? .failed : .review), "Actual press \(index + 1)")
        }
        let filled = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(filled.current, playing)
        XCTAssertEqual(filled.pending.count, 50)
        XCTAssertEqual(filled.pending.filter { $0.source == .actions }.compactMap(\.queuedAt), dates)
        XCTAssertEqual(filled.pending.last, model)
        XCTAssertFalse(c.playAction(.waving))
        XCTAssertTrue(log.log.entries.contains { $0.event == .manualNotStarted(.waving, .queueFull) })

        try await publishCompletionBurst(2...3, in: h)
        let displaced = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(displaced.current, playing)
        XCTAssertEqual(displaced.pending.count, 50)
        XCTAssertEqual(displaced.pendingCopilot, 2)
        XCTAssertEqual(displaced.pending.filter { $0.source == .actions }.compactMap(\.queuedAt), Array(dates.dropLast()))
        XCTAssertFalse(displaced.pending.contains { $0.source == .localModel })
        let losses = log.log.entries.map(\.event).filter {
            switch $0 {
            case .modelAnimationSkipped, .manualNotStarted, .reactionSkipped: return true
            default: return false
            }
        }
        XCTAssertEqual(losses, [.manualNotStarted(.waving, .queueFull),
                                .modelAnimationSkipped(.work, .displacedByCopilot),
                                .manualNotStarted(.failed, .displacedByCopilot)])
    }

    @MainActor
    func testUnifiedScheduleRealClicksQueueBehindAnActionWithoutInterruptingIt() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        XCTAssertTrue(c.playAction(.review))
        let action = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)
        h.probe(after: 0.125)
        let waveAt = h.time
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current, action)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.row), [.waving])

        try click(c, h, clickCount: 1)
        guard c.animationSchedule(at: h.time)?.current == action else {
            XCTFail("An ordinary opaque click ended Review before its deadline: \(log.log.entries.map(\.event))")
            return
        }
        try click(c, h, clickCount: 2)
        let jumpAt = h.time
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.row), [.waving, .jumping])
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.queuedAt), [waveAt, jumpAt])
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current, action)
        var end = try XCTUnwrap(action.endsAt)
        for row in [PetAnimationState.waving, .jumping] {
            h.time = end.addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            let shown = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
            XCTAssertEqual(shown.source, .mouse)
            XCTAssertEqual(shown.row, row)
            end = try XCTUnwrap(shown.endsAt)
        }
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
        let starts = log.log.entries.map(\.event).filter { event in
            switch event {
            case .manualFinished(.review), .pointerCueStarted(.waving), .pointerCueStarted(.jumping): return true
            default: return false
            }
        }
        XCTAssertEqual(starts, [.manualFinished(.review), .pointerCueStarted(.waving), .pointerCueStarted(.jumping)])
    }

    @MainActor
    func testUnifiedSchedulePlainPressAndReleasePreserveAlreadyWaitingCopilotCompletion() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        XCTAssertTrue(c.playAction(.review))
        let action = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        let end = try XCTUnwrap(action.endsAt)
        XCTAssertTrue(c.playAction(.failed))
        try await publishLive(.subagentCompleted, token: 1, after: 0.5, in: h)
        let completionAt = h.time
        let completionLink = try XCTUnwrap(log.log.entries.last { $0.event == .observed(.subagentCompleted) }).sequence
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)
        h.probe(after: 0.125)
        let waiting = try XCTUnwrap(c.animationSchedule(at: h.time)?.pending)
        XCTAssertEqual(waiting.map(\.row), [.jumping, .failed, .waving])
        XCTAssertEqual(waiting.map(\.source), [.copilot(.sessionLog), .actions, .mouse])
        XCTAssertEqual(waiting.first?.queuedAt, completionAt)
        XCTAssertEqual(waiting.first?.expiresAt, completionAt.addingTimeInterval(60))

        h.buttonDown = true
        XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer, clickCount: 1))
        XCTAssertFalse(c.content.isCarried)
        // A normal collector/activity refresh while the pointer is stationary
        // must not treat a short click as the safety cancellation of a drag.
        tickActivity(after: 0.125, in: h)
        let during = try XCTUnwrap(c.animationSchedule(at: h.time))
        h.buttonDown = false
        c.floatingPetDragEnded(at: h.pointer)
        let released = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(during.current, action)
        XCTAssertEqual(released.current, action)
        guard during.pending == waiting, released.pending == waiting else {
            let decisions = log.log.entries.filter { $0.surface == .desktop && $0.links.contains(completionLink) }.map(\.event)
            XCTFail("Stationary press/release changed waiting rows \(waiting.map(\.row)) → \(during.pending.map(\.row)) → \(released.pending.map(\.row)); completion decisions: \(decisions)")
            return
        }

        // A second stationary press spans the Action's natural end. A new
        // completion joins the older completion, ahead of any waiting user cues.
        h.time = end.addingTimeInterval(-0.125)
        h.generatedAt = h.time
        h.buttonDown = true
        XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer, clickCount: 1))
        try await publishLive(.subagentCompleted, token: 2, after: 0.0625, in: h)
        let newAt = h.time
        let newLink = try XCTUnwrap(log.log.entries.last { $0.event == .observed(.subagentCompleted) }).sequence
        let duringSecondPress = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(duringSecondPress.current, action)
        XCTAssertEqual(duringSecondPress.pending.map(\.row), [.jumping, .jumping, .failed, .waving])
        let new = try XCTUnwrap(duringSecondPress.pending.dropFirst().first)
        XCTAssertEqual(new.source, .copilot(.sessionLog))
        XCTAssertEqual(new.queuedAt, newAt)
        XCTAssertEqual(new.expiresAt, newAt.addingTimeInterval(60))
        let ordered = Array(waiting.prefix(1)) + [new] + Array(waiting.dropFirst())
        XCTAssertEqual(duringSecondPress.pending, ordered)
        h.time = end
        h.generatedAt = h.time
        h.tickCue()
        let heldAtEnd = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(heldAtEnd.playingCount, 0)
        XCTAssertEqual(heldAtEnd.pending, ordered)
        XCTAssertTrue(log.log.entries.contains { $0.event == .manualFinished(.review) })
        h.buttonDown = false
        c.floatingPetDragEnded(at: h.pointer)
        let promoted = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(promoted.current?.source, .copilot(.sessionLog))
        XCTAssertEqual(promoted.current?.startedAt, end)
        XCTAssertEqual(promoted.pending, Array(ordered.dropFirst()))
        h.time = try XCTUnwrap(promoted.current?.endsAt).addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        let next = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(next.current?.source, .copilot(.sessionLog))
        XCTAssertEqual(next.pending, Array(waiting.dropFirst()))
        let started: PetActivityLogEvent = .reactionStarted(.jumping, seconds: 3)
        let starts = log.log.entries.filter { $0.surface == .desktop && $0.event == started }
        XCTAssertEqual(starts.map(\.links), [[completionLink], [newLink]])
        XCTAssertFalse(log.log.entries.contains { $0.event == .reactionSkipped(.cannotAnimate) })
    }

    @MainActor
    func testUnifiedScheduleLongStationaryPressKeepsPlayingTimelineAndExpiresOriginalQueue() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
        let playing = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(playing.source, .copilot(.sessionLog))
        let end = try XCTUnwrap(playing.endsAt)
        try await publishLive(.subagentCompleted, token: 2, after: 0.25, in: h)
        let oldest = try XCTUnwrap(c.animationSchedule(at: h.time)?.pending.first)
        let firstExpiry = h.time.addingTimeInterval(60)
        XCTAssertEqual(oldest.expiresAt, firstExpiry)
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)

        h.buttonDown = true
        XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer, clickCount: 1))
        tickActivity(after: 0.125, in: h)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current, playing, "A press does not restart or cut the playing jump")
        h.buttonDown = false
        c.floatingPetDragEnded(at: h.pointer)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current, playing, "Release leaves the same cue and original end")
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [oldest])

        h.buttonDown = true
        XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer, clickCount: 1))
        h.time = h.time.addingTimeInterval(0.25)
        let burstAt = h.time
        let burstExpiry = burstAt.addingTimeInterval(60)
        try await publishCompletionBurst(3...52, in: h)
        let full = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(full.current, playing)
        XCTAssertEqual(full.pendingCopilot, 50)
        XCTAssertEqual(full.pending.count, 50)
        XCTAssertEqual(full.pending.first, oldest)
        XCTAssertTrue(full.pending.dropFirst().allSatisfy { $0.queuedAt == burstAt && $0.expiresAt == burstExpiry })
        let observations = log.log.entries.filter { $0.event == .observed(.subagentCompleted) }.map(\.sequence)
        XCTAssertEqual(observations.count, 52)
        XCTAssertEqual(log.log.entries.filter { $0.event == .reactionSkipped(.queueFull) }.flatMap(\.links),
                       Array(observations.suffix(1)))
        XCTAssertEqual(h.activeCueDeadlines, [end])

        h.time = end.addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertFalse(c.content.isCarried)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0, "The original jump finished naturally during the hold")
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, full.pending, "No waiting cue starts while the press is held")
        XCTAssertEqual(h.activeCueDeadlines, [firstExpiry])
        h.time = firstExpiry
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, full.pending, "The 60 s boundary is inclusive")
        let recheck = try XCTUnwrap(h.activeCueDeadlines.first)
        XCTAssertGreaterThan(recheck, firstExpiry)
        XCTAssertLessThan(recheck, burstExpiry)
        h.time = recheck
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, Array(full.pending.dropFirst()))
        XCTAssertEqual(h.activeCueDeadlines, [burstExpiry])
        h.time = burstExpiry.addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
        let expired = log.log.entries.filter { $0.event == .reactionSkipped(.expired) }
        XCTAssertEqual(expired.map(\.links), [Array(observations.dropFirst().prefix(1)), Array(observations.dropFirst(2).prefix(49))])
        XCTAssertTrue(expired.allSatisfy { $0.surface == .desktop && $0.unlinkedSources == 0 })
        h.buttonDown = false
        c.floatingPetDragEnded(at: h.pointer)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0, "Releasing after expiry never replays")
        let finishedLog = log.log.entries
        for _ in 0..<20 { h.tick() }
        XCTAssertEqual(log.log.entries, finishedLog)
        XCTAssertFalse(finishedLog.contains { entry in
            switch entry.event {
            case .reactionStopped, .reactionSkipped(.cannotAnimate): return true
            default: return false
            }
        })
    }

    @MainActor
    func testUnifiedScheduleOopsKeepsDistinctActionsAndMouseWaitingWithoutInventingGestures() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.setNonPrimaryButton(1, down: true)
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)
        h.probe()
        h.setNonPrimaryButton(1, down: false)
        h.probe()
        for _ in 1...4 { try click(c, h, clickCount: 1) }
        let oops = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(oops.row, .failed)
        XCTAssertEqual(oops.source, .mouse)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
        h.pointer.x = frame.minX - 200
        h.probe(after: 0.125)
        let first = h.time
        XCTAssertTrue(c.playAction(.review))
        h.time = h.time.addingTimeInterval(0.125)
        let second = h.time
        XCTAssertTrue(c.playAction(.idle))
        h.pointer.x = frame.midX
        h.probe(after: 0.125)
        let waiting = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(waiting.current, oops)
        XCTAssertEqual(waiting.pending.map(\.row), [.review, .idle, .waving])
        XCTAssertEqual(waiting.pending.map(\.queuedAt), [first, second, h.time])
        h.pointer.x = frame.minX - 200
        h.probe(after: 0.125)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.row), [.review, .idle])
        XCTAssertTrue(log.log.entries.contains { $0.event == .pointerCueNotStarted(.waving, .pointerLeft) })
        var end = try XCTUnwrap(oops.endsAt)
        for row in [PetAnimationState.review, .idle] {
            h.time = end.addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            let shown = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
            XCTAssertEqual(shown.row, row)
            XCTAssertEqual(shown.source, .actions)
            XCTAssertEqual(shown.startedAt, h.time)
            end = try XCTUnwrap(shown.endsAt)
        }
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
        XCTAssertEqual(log.log.entries.map(\.event).filter {
            switch $0 { case .oopsStarted, .pointerCueStarted, .manualStarted: true; default: false }
        }, [.oopsStarted, .manualStarted(.review), .manualStarted(.idle)])
    }

    @MainActor
    func testUnifiedScheduleMouseExitOrDragDropsOnlyPointerCuesAndOopsReplacesOnlyItsOwnJump() async throws {
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for drag in [false, true] {
            let h = FloatingPetC1Harness()
            h.completionReactions = true
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            h.minimumReactionDuration = 12
            try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
            let playing = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
            let frame = try XCTUnwrap(c.surfaceFrame)
            h.probe()
            h.pointer = CGPoint(x: frame.midX, y: frame.midY)
            h.probe(after: 0.125)
            let waveAt = h.time
            try click(c, h, clickCount: 1)
            try click(c, h, clickCount: 2)
            let earlierJump = h.time
            tickActivity(after: 2.125, in: h) // A separate physical click burst.
            try click(c, h, clickCount: 1)
            try click(c, h, clickCount: 2)
            XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.row), [.waving, .jumping, .jumping])
            try click(c, h, clickCount: 1)
            try click(c, h, clickCount: 1)
            let oopsAt = h.time
            let afterBurst = try XCTUnwrap(c.animationSchedule(at: h.time))
            XCTAssertEqual(afterBurst.current, playing)
            XCTAssertEqual(afterBurst.pending.map(\.row), [.waving, .jumping, .failed])
            XCTAssertEqual(afterBurst.pending.map(\.queuedAt), [waveAt, earlierJump, oopsAt])
            let waitingOops = try XCTUnwrap(afterBurst.pending.last)
            XCTAssertEqual(waitingOops.source, .mouse)
            XCTAssertEqual(waitingOops.expiresAt, oopsAt.addingTimeInterval(60))
            let completionEnd = try XCTUnwrap(playing.endsAt)
            func gestureStarts() -> [PetActivityLogEntry] {
                log.log.entries.filter { entry in
                    switch entry.event {
                    case .oopsStarted, .pointerCueStarted: return true
                    default: return false
                    }
                }
            }

            let expectedStart: Date
            if drag {
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer))
                h.pointer.x -= 20
                c.floatingPetDragMoved(to: h.pointer)
                XCTAssertTrue(c.content.isCarried)
                XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0)
                XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [waitingOops])
                XCTAssertTrue(gestureStarts().isEmpty, "Pickup drops Wave/Jump, not the completed Oops request")
                tickActivity(after: 0.25, in: h)
                XCTAssertTrue(c.content.isCarried)
                XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0)
                XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [waitingOops], "Oops keeps its original dates while carried")
                XCTAssertTrue(gestureStarts().isEmpty, "A refresh while carried cannot start the waiting Oops")
                h.time = h.time.addingTimeInterval(0.125)
                h.generatedAt = h.time
                expectedStart = h.time
                XCTAssertLessThan(expectedStart, completionEnd, "The canceled Copilot reaction's timer cannot delay Oops")
                h.buttonDown = false
                c.floatingPetDragEnded(at: h.pointer)
                XCTAssertFalse(c.content.isCarried)
            } else {
                h.pointer.x = frame.minX - 200
                h.probe()
                XCTAssertFalse(c.capturesPointer)
                XCTAssertEqual(c.animationSchedule(at: h.time)?.current, playing, "A pointer exit is not a drag")
                XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [waitingOops])
                XCTAssertTrue(gestureStarts().isEmpty)
                XCTAssertEqual(h.activeCueDeadlines, [completionEnd])
                h.time = completionEnd.addingTimeInterval(0.001)
                h.generatedAt = h.time
                expectedStart = h.time
                h.tickCue()
            }
            let reason: PetActivityLogReason = drag ? .pointer : .pointerLeft
            XCTAssertEqual(log.log.entries.map(\.event).filter {
                if case .pointerCueNotStarted = $0 { return true }; return false
            }, [.pointerCueNotStarted(.jumping, .replaced),
                .pointerCueNotStarted(.waving, reason), .pointerCueNotStarted(.jumping, reason)])
            let oops = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
            XCTAssertEqual(oops.row, .failed)
            XCTAssertEqual(oops.source, .mouse)
            XCTAssertEqual(oops.startedAt, expectedStart)
            XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
            let starts = gestureStarts()
            XCTAssertEqual(starts.map(\.event), [.oopsStarted])
            XCTAssertEqual(starts.map(\.at), [expectedStart])
            let oopsEnd = try XCTUnwrap(oops.endsAt)
            XCTAssertEqual(h.activeCueDeadlines, [oopsEnd])
            h.time = oopsEnd.addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0)
            h.time = max(h.time, completionEnd.addingTimeInterval(0.001))
            h.generatedAt = h.time
            h.deliverOldTicks()
            h.tick()
            XCTAssertEqual(c.reactionQueueSnapshot(at: h.time), .empty)
            XCTAssertEqual(c.animationSchedule(at: h.time)?.playingCount, 0)
            XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
            XCTAssertEqual(gestureStarts(), starts, "Neither abandoned gestures nor stale deadlines replay")
            let copilotStarts = log.log.entries.filter { if case .reactionStarted = $0.event { return true }; return false }
            XCTAssertEqual(copilotStarts.map(\.at), [try XCTUnwrap(playing.startedAt)])
            XCTAssertEqual(log.log.entries.filter { $0.event == .reactionStopped(.cannotAnimate) }.count, drag ? 1 : 0)
        }
    }

    @MainActor
    func testUnifiedScheduleHideClearsOnlyDesktopWaitingCuesWithReasonsAndNoReplay() async throws {
        let pets = try await pets(library())
        defer { pets.shutdown() }
        for holdModel in [false, true] {
            let h = FloatingPetC1Harness()
            h.frame = .empty
            h.completionReactions = true
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            var header = PetHeaderRhythm()
            func headerSchedule() -> PetAnimationSchedule {
                let presentation = PetActivityResolver.resolve(
                    frame: h.frame, generatedAt: h.generatedAt, pollIntervalSeconds: h.pollInterval, now: h.time
                )
                header.observe(
                    .init(frame: h.frame, generatedAt: h.time, backfillInProgress: false),
                    factualState: presentation.state, statusIsHealth: presentation.isHealth, completionReactions: true,
                    canAnimate: true, now: h.time, ambientInterval: nil, log: log, presentation: presentation
                )
                return header.schedule(presentation: presentation, at: h.time)
            }
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            _ = headerSchedule() // Baseline, before the live completion(s).
            var expected: [PetActivityLogEvent] = [.manualNotStarted(.failed, .hidden)]
            if holdModel {
                try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
                XCTAssertTrue(c.playModelAnimation(.init(animation: .work, detectedAt: h.time, freshness: 6, liveTokens: [])))
                XCTAssertTrue(c.playAction(.failed))
                XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.source), [.actions, .localModel])
                expected += [.modelAnimationSkipped(.work, .hidden), .reactionStopped(.hidden)]
            } else {
                XCTAssertTrue(c.playAction(.review))
                XCTAssertTrue(c.playAction(.failed))
                h.time = h.time.addingTimeInterval(1) // A newer collector pass, not a rewrite of the baseline.
                try await publishCompletionBurst(1...2, in: h)
                let frame = try XCTUnwrap(c.surfaceFrame)
                h.probe()
                h.pointer = CGPoint(x: frame.midX, y: frame.midY)
                h.probe(after: 0.125)
                XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.source),
                               [.copilot(.sessionLog), .copilot(.sessionLog), .actions, .mouse])
                // The rhythm logs one cancellation decision linking both
                // pending completions, not two copies of that decision.
                expected += [.pointerCueNotStarted(.waving, .hidden), .manualStopped(.review, .hidden),
                             .reactionSkipped(.hidden)]
            }
            let before = headerSchedule()
            XCTAssertEqual(before.current?.source, .copilot(.sessionLog))
            XCTAssertEqual(before.pending.count, holdModel ? 0 : 1)
            let logCount = log.log.entries.count
            c.setEnabled(false)
            XCTAssertNil(c.animationSchedule(at: h.time))
            let cancelled = Array(log.log.entries.dropFirst(logCount))
            XCTAssertTrue(cancelled.allSatisfy { $0.surface == .desktop })
            XCTAssertEqual(cancelled.map(\.event), expected)
            let completionLinks = log.log.entries.filter { $0.event == .observed(.subagentCompleted) }.map(\.sequence)
            XCTAssertEqual(completionLinks.count, holdModel ? 1 : 2)
            XCTAssertEqual(cancelled.flatMap(\.links), completionLinks)
            XCTAssertTrue(cancelled.allSatisfy { $0.unlinkedSources == 0 })
            XCTAssertEqual(headerSchedule(), before, "Hiding the desktop does not touch the live Header schedule")
            h.pointer = CGPoint(x: 100, y: 100)
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            h.tick()
            XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
            XCTAssertNil(c.animationSchedule(at: h.time)?.current, "The same tokens and user requests cannot replay")
            XCTAssertEqual(headerSchedule(), before)
            XCTAssertEqual(log.log.entries.count, logCount + expected.count)
        }
    }

    @MainActor
    func testUnifiedScheduleWorkReplacedUnderCoverShowsNewPoseOnceAndResumesOnlySamePose() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.evidenceWindow = 60
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let first = h.time
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.row, .running)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.startedAt, first)
        XCTAssertTrue(c.playAction(.idle))
        let cover = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        h.time = h.time.addingTimeInterval(1)
        let evidence = h.time
        h.generatedAt = h.time
        h.frame.sessions.append(.init(childActors: [.init(role: .review, work: evidence)]))
        h.tick()
        let replaced = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(replaced.current, cover)
        XCTAssertEqual(replaced.underlying?.row, .review)
        XCTAssertNil(replaced.underlying?.startedAt, "New Review has evidence but has not been shown")
        XCTAssertEqual(replaced.underlying?.endsAt, evidence.addingTimeInterval(60))
        func poses() -> [PetActivityLogEvent] {
            log.log.entries.map(\.event).filter {
                switch $0 {
                case .poseShown, .poseInterrupted, .poseResumed, .poseReplaced, .poseEnded: true
                default: false
                }
            }
        }
        let covered: [PetActivityLogEvent] = [
            .poseShown(.running, .sessionLog), .poseInterrupted(.running, by: .actions), .poseEnded(.running, .replaced)
        ]
        XCTAssertEqual(poses(), covered)
        h.time = try XCTUnwrap(cover.endsAt).addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        let review = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(review.row, .review)
        XCTAssertEqual(review.startedAt, h.time)
        XCTAssertGreaterThan(try XCTUnwrap(review.startedAt), evidence)
        XCTAssertEqual(poses(), covered + [.poseShown(.review, .sessionLog)])
        XCTAssertTrue(c.playAction(.idle))
        XCTAssertEqual(c.animationSchedule(at: h.time)?.underlying, review)
        h.time = try XCTUnwrap(c.animationSchedule(at: h.time)?.current?.endsAt).addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current, review, "Same-row resume keeps the original first-show time")
        h.tick()
        XCTAssertEqual(poses(), covered + [.poseShown(.review, .sessionLog),
                                           .poseInterrupted(.review, by: .actions), .poseResumed(.review)])
    }

    @MainActor
    func testUnifiedScheduleSharesCapacityAndLogsCopilotDisplacementAndPointerOverflow() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        h.time = h.time.addingTimeInterval(1)
        try await publishCompletionBurst(1...49, in: h)
        let playing = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(playing.source, .copilot(.sessionLog))
        XCTAssertTrue(c.playAction(.review))
        let actionAt = h.time
        let petFrame = try XCTUnwrap(c.surfaceFrame)
        h.probe() // Establish the off-pet baseline.
        h.pointer = CGPoint(x: petFrame.midX, y: petFrame.midY)
        h.probe(after: 0.125)
        let waveAt = h.time
        let filled = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(filled.current, playing)
        XCTAssertEqual(filled.playingCount, 1)
        XCTAssertEqual(filled.pending.count, 50)
        XCTAssertEqual(filled.pendingCopilot, 48)
        XCTAssertEqual(filled.underlying?.kind, .continuous)
        XCTAssertEqual(filled.pending.suffix(2).map(\.source), [.actions, .mouse])
        XCTAssertEqual(filled.pending.suffix(2).map(\.row), [.review, .waving])
        XCTAssertEqual(filled.pending.suffix(2).compactMap(\.queuedAt), [actionAt, waveAt])
        XCTAssertTrue(PetAnimationScheduleSection.summary(filled).hasSuffix(" · waiting 50/50"))

        h.time = h.time.addingTimeInterval(0.125)
        try await publishCompletionBurst(50...50, in: h)
        let afterWave = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(afterWave.pending.count, 50)
        XCTAssertEqual(afterWave.pending.last?.source, .actions, "Only the newest waiting user request loses its slot")
        XCTAssertEqual(afterWave.pending.last?.queuedAt, actionAt)
        h.time = h.time.addingTimeInterval(0.125)
        try await publishCompletionBurst(51...52, in: h)
        let afterAction = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(afterAction.pendingCopilot, 50)
        XCTAssertEqual(afterAction.pending.count, 50)
        XCTAssertEqual(afterAction.current, playing)

        h.pointer.x = petFrame.minX - 20
        h.probe(after: 0.125)
        XCTAssertFalse(c.playAction(.failed))
        h.pointer.x = petFrame.midX
        h.probe(after: 0.125)
        XCTAssertTrue(c.capturesPointer, "The new hover is a real entry while the queue is full")
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, afterAction.pending)
        let dispositions = log.log.entries.filter { $0.surface == .desktop }.map(\.event).filter {
            switch $0 {
            case .pointerCueNotStarted, .manualNotStarted, .reactionSkipped: return true
            default: return false
            }
        }
        let expected: [PetActivityLogEvent] = [
            .pointerCueNotStarted(.waving, .displacedByCopilot),
            .reactionSkipped(.queueFull),
            .manualNotStarted(.review, .displacedByCopilot),
            .manualNotStarted(.failed, .queueFull),
            .pointerCueNotStarted(.waving, .queueFull)
        ]
        XCTAssertEqual(dispositions.count, expected.count)
        for event in expected {
            XCTAssertEqual(dispositions.filter { $0 == event }.count, 1, "Missing or duplicated \(event)")
        }
    }

    @MainActor
    func testUnifiedScheduleOriginalManualAndHoverTimestampsExpireWhileThirdReactionPlays() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        h.minimumReactionDuration = 24
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        h.time = h.time.addingTimeInterval(1)
        try await publishCompletionBurst(1...3, in: h)
        h.time = h.time.addingTimeInterval(1)
        let actionAt = h.time
        XCTAssertTrue(c.playAction(.review))
        let petFrame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.pointer = CGPoint(x: petFrame.midX, y: petFrame.midY)
        h.probe(after: 1)
        let waveAt = h.time
        let actionExpiry = actionAt.addingTimeInterval(60)
        let waveExpiry = waveAt.addingTimeInterval(60)

        for _ in 0..<2 {
            let current = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
            XCTAssertEqual(current.source, .copilot(.sessionLog))
            let end = try XCTUnwrap(current.endsAt)
            h.time = end.addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            h.probe()
        }
        let third = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(third.source, .copilot(.sessionLog))
        XCTAssertGreaterThan(try XCTUnwrap(third.endsAt), waveExpiry)
        h.time = actionExpiry
        h.generatedAt = h.time
        h.tick()
        let atLimit = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(atLimit.current, third)
        XCTAssertEqual(atLimit.pending.map(\.row), [.review, .waving])
        XCTAssertEqual(atLimit.pending.compactMap(\.queuedAt), [actionAt, waveAt])
        XCTAssertEqual(atLimit.pending.compactMap(\.expiresAt), [actionExpiry, waveExpiry])
        tickActivity(after: 0.125, in: h)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.row), [.waving])
        h.time = waveExpiry.addingTimeInterval(0.125)
        h.generatedAt = h.time
        h.probe()
        h.tick()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current, third)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
        h.time = try XCTUnwrap(third.endsAt).addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tick()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.kind, .continuous)
        let expired = log.log.entries.map(\.event).filter {
            $0 == .manualNotStarted(.review, .expired) || $0 == .pointerCueNotStarted(.waving, .expired)
        }
        XCTAssertEqual(expired, [.manualNotStarted(.review, .expired), .pointerCueNotStarted(.waving, .expired)])
    }

    @MainActor
    func testUnifiedScheduleRetainsEachDistinctMouseRequestBehindCopilot() async throws {
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for isOops in [false, true] {
            let h = FloatingPetC1Harness()
            h.completionReactions = true
            h.minimumReactionDuration = 24
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            h.time = h.time.addingTimeInterval(1)
            try await publishCompletionBurst(1...1, in: h)
            let completion = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
            XCTAssertEqual(completion.source, .copilot(.sessionLog))
            XCTAssertEqual(completion.row, .jumping)
            // Move in while a nonprimary button held elsewhere suppresses
            // hover greeting. Releasing without moving permits the clicks.
            let petFrame = try XCTUnwrap(c.surfaceFrame)
            h.probe()
            h.setNonPrimaryButton(1, down: true)
            h.pointer = CGPoint(x: petFrame.midX, y: petFrame.midY)
            h.probe()
            h.setNonPrimaryButton(1, down: false)
            h.probe()
            XCTAssertTrue(c.capturesPointer)
            XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
            var requests: [Date] = []
            let requestedRow: PetAnimationState = isOops ? .failed : .jumping
            for burst in 1...2 {
                if isOops {
                    for _ in 1...4 { try click(c, h, clickCount: 1) }
                } else {
                    try click(c, h, clickCount: 1)
                    try click(c, h, clickCount: 2)
                }
                requests.append(h.time)
                let schedule = try XCTUnwrap(c.animationSchedule(at: h.time))
                XCTAssertEqual(schedule.current, completion, "Real clicks must not interrupt the playing reaction")
                let matching = schedule.pending.filter { $0.source == .mouse && $0.row == requestedRow }
                XCTAssertEqual(matching.count, burst, "A distinct \(requestedRow) mouse request fits; it is not a replacement")
                XCTAssertEqual(matching.compactMap(\.queuedAt), requests)
                XCTAssertEqual(matching.compactMap(\.expiresAt), requests.map { $0.addingTimeInterval(60) })
                // More than both the Oops cooldown and the double-click window.
                if burst == 1 { tickActivity(after: 11, in: h) }
            }
            var end = try XCTUnwrap(completion.endsAt)
            for remaining in [1, 0] {
                h.time = end.addingTimeInterval(0.001)
                h.generatedAt = h.time
                h.tickCue()
                let schedule = try XCTUnwrap(c.animationSchedule(at: h.time))
                let shown = try XCTUnwrap(schedule.current)
                XCTAssertEqual(shown.source, .mouse, "Each accepted mouse request eventually starts")
                XCTAssertEqual(shown.row, requestedRow)
                XCTAssertEqual(shown.startedAt, h.time)
                XCTAssertEqual(schedule.pending.count, remaining)
                end = try XCTUnwrap(shown.endsAt)
            }
            h.time = end.addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.kind, .continuous)
            let started: PetActivityLogEvent = isOops ? .oopsStarted : .pointerCueStarted(.jumping)
            XCTAssertEqual(log.log.entries.filter { $0.event == started }.count, 2)
        }
    }

    @MainActor
    func testUnifiedScheduleHoverYieldsAtMouseCycleAndNeverHoldsCompletionsUntilExit() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)
        h.probe(after: 0.125)
        XCTAssertTrue(c.capturesPointer)
        let wave = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(wave.row, .waving)
        XCTAssertEqual(wave.duration, 1.4, accuracy: 0.000001)
        let boundary = wave.startedAt.addingTimeInterval(0.7)
        h.time = h.time.addingTimeInterval(0.125)
        try await publishCompletionBurst(1...2, in: h)
        let waiting = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(waiting.current?.source, .mouse)
        XCTAssertEqual(waiting.current?.endsAt, boundary)
        XCTAssertEqual(waiting.pending.map(\.row), [.jumping, .jumping])
        XCTAssertEqual(h.activeCueDeadlines, [boundary])
        h.time = boundary.addingTimeInterval(-0.001)
        h.tick()
        XCTAssertEqual(c.content.acknowledgment?.state(at: h.time), .waving)
        XCTAssertEqual(c.content.cueMark, .greeting)
        var end = boundary
        for remaining in [1, 0] {
            h.time = end.addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            let schedule = try XCTUnwrap(c.animationSchedule(at: h.time))
            XCTAssertTrue(c.capturesPointer, "Neither completion needs a pointer exit")
            XCTAssertEqual(schedule.current?.source, .copilot(.sessionLog))
            XCTAssertEqual(schedule.current?.row, .jumping)
            XCTAssertEqual(schedule.current?.startedAt, h.time)
            XCTAssertEqual(schedule.pending.count, remaining)
            XCTAssertEqual(c.content.cueMark, .celebrate)
            end = try XCTUnwrap(schedule.current?.endsAt)
            XCTAssertEqual(h.activeCueDeadlines, [end])
        }
        h.time = end.addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.row, .running)
        XCTAssertEqual(c.content.stateMark, .work)
        XCTAssertNil(c.content.cueMark)
        let events = log.log.entries.map(\.event)
        XCTAssertEqual(events.filter { $0 == .pointerCueStopped(.waving, .copilotPriority) }.count, 1)
        XCTAssertEqual(events.filter { $0 == .reactionStarted(.jumping, seconds: 3) }.count, 2)
    }

    @MainActor
    func testUnifiedScheduleUnconfirmedWorkAllowsRealFreeLifeAndWalkUntilNewEvidence() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frequency = .frequent
        h.companionExpectations = true
        h.companionCoin = 0.5
        h.evidenceWindow = 60
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setRoams(true)
        let initial = try XCTUnwrap(c.animationSchedule(at: h.time)?.current)
        XCTAssertEqual(initial.source, .copilot(.sessionLog))
        XCTAssertEqual(initial.kind, .continuous)
        XCTAssertFalse(c.isRoaming)
        h.time = try XCTUnwrap(initial.endsAt)
        h.generatedAt = h.time
        h.tick()
        let quiet = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertNil(quiet.current)
        XCTAssertTrue(quiet.note?.contains("Activity unconfirmed") == true)
        XCTAssertTrue(quiet.pending.isEmpty)
        XCTAssertTrue(c.isRoaming)
        XCTAssertEqual(log.log.entries.map(\.event), [.poseShown(.running, .sessionLog), .poseEnded(.running, .evidenceStale)])

        companionStep(in: h)
        companionStep(after: 6, in: h)
        let life = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(life.current?.row, .idle)
        XCTAssertEqual(life.current?.source, .pet)
        XCTAssertEqual(life.playingCount, 1)
        XCTAssertTrue(life.pending.isEmpty)
        XCTAssertNil(life.underlying)
        XCTAssertEqual(h.companionDrawCount, 1)
        XCTAssertEqual(h.ambientSamples, 1)
        let status = PetActivityResolver.resolve(frame: h.frame, generatedAt: h.generatedAt, pollIntervalSeconds: 1,
                                                 now: h.time, evidenceWindow: 60)
        XCTAssertEqual(status.headline, "Activity unconfirmed")
        XCTAssertEqual(h.frame.summary(now: h.time, freshness: 60).count(.idle), 0)

        h.time = try XCTUnwrap(life.current?.endsAt).addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        h.companionCoin = 0
        companionStep(in: h)
        companionStep(after: 6, in: h)
        companionStep(after: 0.125, in: h)
        let walk = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(walk.current?.source, .pet)
        XCTAssertEqual(walk.current?.kind, .locomotion)
        XCTAssertEqual(walk.current?.row, .runningLeft)
        XCTAssertEqual(walk.playingCount, 0)
        XCTAssertTrue(walk.pending.isEmpty)
        XCTAssertEqual(h.companionDrawCount, 2)

        h.frame.sessions[0].rootWork = h.time
        try await publishLive(.workStarted, token: 1, after: 0, in: h)
        let wallTime = h.time.timeIntervalSinceReferenceDate
        let boundary = Date(timeIntervalSinceReferenceDate: (floor(wallTime / 1.06) + 1) * 1.06)
        h.time = boundary.addingTimeInterval(0.001)
        companionStep(in: h)
        let resumed = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(resumed.current?.row, .running)
        XCTAssertEqual(resumed.current?.source, .copilot(.sessionLog))
        XCTAssertEqual(resumed.current?.kind, .continuous)
        XCTAssertTrue(resumed.pending.isEmpty, "A new work mark resumes the pose, not a finite cue")
        XCTAssertFalse(c.isRoaming)
        XCTAssertEqual(log.log.entries.filter {
            switch $0.event {
            case .poseShown, .poseEnded, .poseInterrupted, .poseReplaced, .poseResumed: return true
            default: return false
            }
        }.map(\.event), [
            .poseShown(.running, .sessionLog), .poseEnded(.running, .evidenceStale), .poseShown(.running, .sessionLog)
        ])
    }

    @MainActor
    func testUnifiedScheduleRecordsMouseInterruptionAndResumeOnlyOnTheAffectedSurface() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        let suite = "FloatingPetOriginBadgeTests.\(UUID().uuidString)"
        let badgeDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { badgeDefaults.removePersistentDomain(forName: suite) }
        h.originBadges = { PresentationPreferences.loadPetShowsOriginBadges(defaults: badgeDefaults) }
        h.evidenceWindow = 60
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        var header = PetHeaderRhythm()
        func checkHeader() -> PetAnimationSchedule {
            let presentation = PetActivityResolver.resolve(
                frame: h.frame, generatedAt: h.generatedAt, pollIntervalSeconds: h.pollInterval,
                now: h.time, evidenceWindow: 60
            )
            header.observe(
                .init(frame: h.frame, generatedAt: h.time, backfillInProgress: false),
                factualState: presentation.state, statusIsHealth: presentation.isHealth, completionReactions: true,
                canAnimate: true, now: h.time, ambientInterval: nil, log: log, presentation: presentation
            )
            return header.schedule(presentation: presentation, at: h.time)
        }
        func poses(on surface: PetActivityLogSurface) -> [PetActivityLogEvent] {
            log.log.entries.filter { $0.surface == surface }.map(\.event).filter {
                switch $0 {
                case .poseShown, .poseInterrupted, .poseResumed, .poseReplaced, .poseEnded: return true
                default: return false
                }
            }
        }
        func headerBadge(for schedule: PetAnimationSchedule) -> String? {
            schedule.current?.source.compactBadge(showingOrigins: h.originBadges())
        }
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let began = h.time
        let initial = checkHeader()
        XCTAssertEqual(initial.current?.startedAt, began)
        XCTAssertEqual(initial.current?.endsAt, began.addingTimeInterval(59))
        XCTAssertEqual(initial.current?.kind, .continuous)
        XCTAssertEqual(initial.playingCount, 0)
        XCTAssertEqual(initial.pending, [])
        XCTAssertEqual(c.content.stateMark, .work)
        XCTAssertTrue(c.content.showsCopilotBadge)
        XCTAssertEqual(c.content.provenance.badge(showingOrigins: c.content.showsCopilotBadge), "Copilot · Log")
        XCTAssertEqual(headerBadge(for: initial), "C")
        let historyBeforeToggle = log.log.entries
        PresentationPreferences.savePetShowsOriginBadges(false, defaults: badgeDefaults)
        h.activityChanges.send(())
        try await waitUntil { !c.content.showsCopilotBadge }
        XCTAssertEqual(c.content.provenance.badge(showingOrigins: c.content.showsCopilotBadge), "")
        XCTAssertEqual(headerBadge(for: initial), "")
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current?.source, .copilot(.sessionLog))
        XCTAssertEqual(log.log.entries, historyBeforeToggle, "Badge changes must not rewrite provenance or history")

        let petFrame = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        h.pointer = CGPoint(x: petFrame.midX, y: petFrame.midY)
        h.probe(after: 0.125)
        let wave = try XCTUnwrap(c.animationSchedule(at: h.time))
        XCTAssertEqual(wave.current?.row, .waving)
        XCTAssertEqual(wave.current?.source, .mouse)
        XCTAssertEqual(wave.current?.startedAt, h.time)
        let waveEnd = try XCTUnwrap(wave.current?.endsAt)
        XCTAssertEqual(waveEnd.timeIntervalSince(h.time), 1.4, accuracy: 0.000001)
        XCTAssertEqual(c.content.cueMark, .greeting)
        XCTAssertEqual(c.content.provenance, .mouse)
        XCTAssertEqual(c.content.provenance.badge(showingOrigins: c.content.showsCopilotBadge), "",
                       "The migrated setting hides mouse badges too")
        let historyDuringWave = log.log.entries
        PresentationPreferences.savePetShowsOriginBadges(true, defaults: badgeDefaults)
        h.activityChanges.send(())
        try await waitUntil { c.content.showsCopilotBadge }
        XCTAssertEqual(headerBadge(for: initial), "C")
        XCTAssertEqual(c.content.provenance.badge(showingOrigins: c.content.showsCopilotBadge), "Mouse")
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current, wave.current, "Toggling must not restart the pose")
        XCTAssertEqual(log.log.entries, historyDuringWave)
        XCTAssertEqual(wave.underlying?.row, .running)
        XCTAssertEqual(wave.underlying?.startedAt, began)
        XCTAssertEqual(wave.pending, [], "Underlying work is not a fabricated waiting entry")
        XCTAssertEqual(checkHeader(), initial, "Desktop interactions must not change Header history or scheduling")

        h.time = waveEnd.addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertEqual(c.animationSchedule(at: h.time)?.current, initial.current)
        XCTAssertNil(c.content.cueMark)
        XCTAssertEqual(c.content.stateMark, .work)
        XCTAssertEqual(c.content.provenance, .copilot(.sessionLog))
        h.tick()
        XCTAssertEqual(poses(on: .desktop), [
            .poseShown(.running, .sessionLog), .poseInterrupted(.running, by: .mouse), .poseResumed(.running)
        ])
        XCTAssertEqual(poses(on: .header), [.poseShown(.running, .sessionLog)])

        h.time = began.addingTimeInterval(59)
        h.generatedAt = h.time
        h.tick()
        XCTAssertNil(checkHeader().current)
        XCTAssertNil(c.animationSchedule(at: h.time)?.current)
        XCTAssertNil(c.content.stateMark)
        XCTAssertEqual(poses(on: .desktop).last, .poseEnded(.running, .evidenceStale))
        XCTAssertEqual(poses(on: .header), [.poseShown(.running, .sessionLog), .poseEnded(.running, .evidenceStale)])
    }
}

@MainActor
private final class FloatingPetC1ExpressionProbe {
    let snapshots = PassthroughSubject<PetExpressionSnapshot, Never>()
    private(set) var calls: [PetExpressionEvent] = []
    private(set) var cancelledAtReturn: [Bool] = []
    private var events: [PetLiveEvent] = []
    private var requests: [Int: CheckedContinuation<PetExpression?, Never>] = [:]
    private var sleeps: [UUID: CheckedContinuation<Void, Never>] = [:]

    func publish(frame: PetActivityFrame, at: Date, event: PetExpressionEvent? = nil) {
        if let event { events.append(.init(kind: event, at: at, token: UInt64(events.count + 1))) }
        var frame = frame
        frame.liveEvents = events
        snapshots.send(.init(frame: frame, generatedAt: at, backfillInProgress: false))
    }

    // Held intentionally after cancellation, to exercise the generation check.
    func request(_ event: PetExpressionEvent) async -> PetExpression? {
        let index = calls.count
        calls.append(event)
        let result: PetExpression? = await withCheckedContinuation { requests[index] = $0 }
        cancelledAtReturn.append(Task.isCancelled)
        return result
    }

    func reply(_ index: Int, _ expression: PetExpression) {
        guard let continuation = requests.removeValue(forKey: index) else {
            XCTFail("Expected held expression request \(index), observed \(calls.count) calls")
            return
        }
        continuation.resume(returning: expression)
    }

    func sleep(_ seconds: TimeInterval) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(); return }
                sleeps[id] = continuation
            }
        } onCancel: {
            Task { @MainActor in self.sleeps.removeValue(forKey: id)?.resume() }
        }
    }

    func releaseSleeps() {
        let held = Array(sleeps.values)
        sleeps.removeAll()
        held.forEach { $0.resume() }
    }

    func releaseAll() {
        let held = Array(requests.values)
        requests.removeAll()
        held.forEach { $0.resume(returning: nil) }
        releaseSleeps()
    }
}

// Override every used persistence operation. The fresh suite is never read
// or written; this dictionary is the sole preference backend.
private final class FloatingPetC1Defaults: UserDefaults {
    var values: [String: Any] = [:]
    var writes: [(key: String, value: Any?)] = []

    init(initialValues: [String: Any] = [:]) {
        values = initialValues
        super.init(suiteName: "FloatingPetC1-unused-\(UUID().uuidString)")!
    }

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }

    override func set(_ value: Any?, forKey defaultName: String) {
        values[defaultName] = value
        writes.append((defaultName, value))
    }
}

private final class FloatingPetC1BlockedTransport: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("Floating-pet operations must never request a network transport")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

// A single in-process stalled request for the busy-import gate test. The
// fixture fails it explicitly, never calls a real transport, and releases it.
private final class FloatingPetC1HeldTransport: URLProtocol {
    private static let lock = NSLock()
    private static var held: FloatingPetC1HeldTransport?

    static var isHolding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return held != nil
    }

    static func fail() {
        lock.lock()
        let request = held
        held = nil
        lock.unlock()
        if let request {
            request.client?.urlProtocol(request, didFailWithError: URLError(.badServerResponse))
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.held = self
        Self.lock.unlock()
    }
    override func stopLoading() {
        Self.lock.lock()
        if Self.held === self { Self.held = nil }
        Self.lock.unlock()
    }
}

// Count real registrations on this private, synthetic center so cancellation
// is verified directly, not merely inferred from callbacks doing no work.
private final class FloatingPetC1NotificationCenter: NotificationCenter, @unchecked Sendable {
    private let trackedName: Notification.Name
    private let lock = NSLock()
    private var screenTokens = Set<ObjectIdentifier>()

    init(trackedName: Notification.Name) {
        self.trackedName = trackedName
        super.init()
    }

    var screenObserverCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return screenTokens.count
    }

    override func addObserver(
        forName name: Notification.Name?, object obj: Any?, queue: OperationQueue?,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> NSObjectProtocol {
        let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
        if name == trackedName {
            lock.lock()
            screenTokens.insert(ObjectIdentifier(token))
            lock.unlock()
        }
        return token
    }

    override func removeObserver(_ observer: Any) {
        forget(observer)
        super.removeObserver(observer)
    }

    override func removeObserver(_ observer: Any, name: Notification.Name?, object obj: Any?) {
        if name == nil || name == trackedName { forget(observer) }
        super.removeObserver(observer, name: name, object: obj)
    }

    private func forget(_ observer: Any) {
        lock.lock()
        screenTokens.remove(ObjectIdentifier(observer as AnyObject))
        lock.unlock()
    }
}

@MainActor
private final class FloatingPetC1Surface: FloatingPetSurface {
    var frames: [CGRect]
    var closeCount = 0
    var captureChanges: [Bool] = []
    init(frame: CGRect) { frames = [frame] }
    func setFrame(_ frame: CGRect) { frames.append(frame) }
    func setCapturesPointer(_ captures: Bool) { captureChanges.append(captures) }
    func close() { closeCount += 1 }
}

extension FloatingPetC1Tests {
    func testEightDirectionWalkingUsesVectorNormBoundsAndNoLateTickCatchUp() throws {
        let config = FloatingPetRoamConfiguration(
            speed: 20, halfRange: 120, verticalHalfRange: 80,
            minimumWalk: 24, speedMultipliers: [1], pause: 10...10, initialPause: 0...0, maximumStep: 0.2
        )
        for direction in 0..<8 {
            var roam = FloatingPetRoamState()
            let angle = Double(direction) * .pi / 4
            let random: (ClosedRange<Double>) -> Double = { range in
                range == 0...(2 * Double.pi) ? angle : range.upperBound
            }
            let range: ClosedRange<CGFloat> = -120...120
            let vertical: ClosedRange<CGFloat> = -80...80
            let start = FloatingPetC1Harness.epoch
            roam.step(now: start, range: range, verticalRange: vertical, configuration: config, random: random)
            roam.step(now: start, range: range, verticalRange: vertical, configuration: config, random: random)
            guard case .walking(let x) = roam.phase else { return XCTFail("No walk for direction \(direction)") }
            let y = roam.verticalTarget
            XCTAssertTrue(range.contains(x))
            XCTAssertTrue(vertical.contains(y))
            XCTAssertGreaterThanOrEqual(hypot(x, y), 24 - 0.000001)
            let targetLength = hypot(x, y)
            XCTAssertEqual(x / targetLength, CGFloat(cos(angle)), accuracy: 0.000001)
            XCTAssertEqual(y / targetLength, CGFloat(sin(angle)), accuracy: 0.000001)
            var position = CGPoint.zero
            for (time, expectedStride) in [(0.125, 2.5), (10.0, 4.0), (10.125, 2.5)] {
                roam.step(now: start.addingTimeInterval(time), range: range, verticalRange: vertical,
                          configuration: config, random: random)
                let next = CGPoint(x: roam.offset, y: roam.verticalOffset)
                XCTAssertEqual(hypot(next.x - position.x, next.y - position.y), expectedStride, accuracy: 0.000001)
                XCTAssertTrue(roam.isInside(range, vertical: vertical))
                position = next
            }
            roam.pause()
            roam.step(now: start.addingTimeInterval(100), range: range, verticalRange: vertical,
                      configuration: config, random: random)
            XCTAssertEqual(CGPoint(x: roam.offset, y: roam.verticalOffset), position, "Resume records time, not accumulated travel")
            for step in 1...100 {
                roam.step(now: start.addingTimeInterval(100 + Double(step) / 8),
                          range: range, verticalRange: vertical, configuration: config, random: random)
                XCTAssertTrue(roam.isInside(range, vertical: vertical))
                if case .resting = roam.phase { break }
            }
            XCTAssertEqual(roam.offset, x, accuracy: 0.000001)
            XCTAssertEqual(roam.verticalOffset, y, accuracy: 0.000001)
            roam.reset()
            XCTAssertEqual(roam.offset, 0)
            XCTAssertEqual(roam.verticalOffset, 0)
        }
    }

    func testTwoDimensionalRangesContainEntirePanelForEverySizeAndSmallNegativeScreen() throws {
        for size in FloatingPetSize.allCases {
            let screen = CGRect(x: -1000, y: -800, width: 1000, height: 800)
            let home = try XCTUnwrap(FloatingPetPlacement.frame(in: screen, size: size.points))
            let x = FloatingPetRoamState.offsetRange(home: home, visibleFrame: screen, halfRange: 120)
            let y = FloatingPetRoamState.verticalOffsetRange(home: home, visibleFrame: screen, halfRange: 80)
            for dx in [x.lowerBound, 0, x.upperBound] {
                for dy in [y.lowerBound, 0, y.upperBound] {
                    let moved = home.offsetBy(dx: dx, dy: dy)
                    XCTAssertTrue(screen.contains(moved))
                    XCTAssertEqual(moved.size, size.points)
                    XCTAssertLessThanOrEqual(abs(dx), 120)
                    XCTAssertLessThanOrEqual(abs(dy), 80)
                }
            }
            let tiny = CGRect(origin: CGPoint(x: -500, y: -500), size: size.points)
            XCTAssertEqual(FloatingPetRoamState.offsetRange(home: tiny, visibleFrame: tiny, halfRange: 120), 0...0)
            XCTAssertEqual(FloatingPetRoamState.verticalOffsetRange(home: tiny, visibleFrame: tiny, halfRange: 80), 0...0)
            let tooSmall = CGRect(x: tiny.minX, y: tiny.minY, width: size.points.width - 1, height: size.points.height)
            XCTAssertNil(FloatingPetPlacement.frame(in: tooSmall, size: size.points), "Do not shrink the pet to force a fit")
            XCTAssertEqual(FloatingPetRoamState.verticalOffsetRange(home: tiny, visibleFrame: tooSmall, halfRange: 80), 0...0)
            XCTAssertEqual(FloatingPetRoamState.verticalOffsetRange(home: home, visibleFrame: .infinite, halfRange: 80), 0...0)
            XCTAssertEqual(FloatingPetRoamState.verticalOffsetRange(home: home, visibleFrame: screen, halfRange: .nan), 0...0)
        }
    }

    @MainActor
    func testDiagonalCoordinatorPreservesTwoOffsetsThroughReduceMotionActionAndDrag() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.roamConfiguration.verticalHalfRange = 80
        h.walkAngle = .pi / 4
        FloatingPetPreference.savePlacement(
            .init(displayID: 1, anchor: try XCTUnwrap(FloatingPetAnchor(x: 0.5, y: 0.5))), defaults: h.defaults
        )
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let home = try XCTUnwrap(c.homeFrame)
        c.setRoams(true)
        h.tickMotion(interval: FloatingPetClock.roamInterval)
        h.tickMotion(after: 1, interval: FloatingPetClock.roamInterval)
        h.tickMotion(after: 0.125, interval: FloatingPetClock.roamInterval)
        let moved = try XCTUnwrap(c.surfaceFrame)
        XCTAssertGreaterThan(moved.minX, home.minX)
        XCTAssertGreaterThan(moved.minY, home.minY)
        XCTAssertEqual(hypot(moved.minX - home.minX, moved.minY - home.minY), 2.5, accuracy: 0.000001)
        let writes = h.defaults.writes.count
        h.reducesMotion = true
        h.reduceMotionChanges.send(())
        try await drain()
        XCTAssertFalse(c.isRoaming)
        h.time = h.time.addingTimeInterval(100)
        h.generatedAt = h.time
        h.reducesMotion = false
        h.reduceMotionChanges.send(())
        try await drain()
        h.tickMotion(interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(c.surfaceFrame, moved, "No catch-up on Reduce Motion recovery")
        XCTAssertTrue(c.playAction(.runningLeft))
        h.tickMotion(after: 0.125, interval: FloatingPetClock.roamInterval)
        let preview = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(preview.minX, moved.minX - 5, accuracy: 0.000001)
        XCTAssertEqual(preview.minY, moved.minY, accuracy: 0.000001)
        XCTAssertEqual(h.defaults.writes.count, writes)
        h.tickCue(after: 2.875)
        XCTAssertEqual(c.homeFrame, preview, "Action folds both transient offsets into its new unsaved home")
        XCTAssertEqual(c.roam.verticalOffset, 0)
        let pointer = CGPoint(x: preview.midX, y: preview.midY)
        h.buttonDown = true
        XCTAssertTrue(c.floatingPetDragBegan(at: pointer))
        let release = CGPoint(x: pointer.x - 10, y: pointer.y + 10)
        c.floatingPetDragMoved(to: release)
        h.buttonDown = false
        c.floatingPetDragEnded(at: release)
        XCTAssertEqual(c.surfaceFrame?.minY ?? 0, preview.minY + 10, accuracy: 0.000001)
        XCTAssertEqual(c.roam.verticalOffset, 0)
        XCTAssertEqual(h.defaults.writes.count, writes + 1, "Only the completed drag saves placement")
    }

    func testClickCounterRequiresFourRealShortPressesWithinTwoSecondsAndTenSecondCooldown() {
        let start = FloatingPetC1Harness.epoch
        var clicks = FloatingPetClickCounter()
        for (offset, outcome) in [(0.0, FloatingPetClickCounter.Outcome.counted(1)), (0.5, .counted(2)), (1, .counted(3)), (2, .reached)] {
            let date = start.addingTimeInterval(offset)
            XCTAssertEqual(clicks.click(at: date, pressedAt: date.addingTimeInterval(-0.5)), outcome)
        }
        XCTAssertEqual(clicks.click(at: start.addingTimeInterval(11.999), pressedAt: start.addingTimeInterval(11.9)), .coolingDown)
        XCTAssertTrue(clicks.clicks.isEmpty)
        XCTAssertEqual(clicks.click(at: start.addingTimeInterval(12), pressedAt: start.addingTimeInterval(12)), .counted(1))
        XCTAssertEqual(clicks.click(at: start.addingTimeInterval(12.6), pressedAt: start.addingTimeInterval(12)), .ignored)
        XCTAssertTrue(clicks.clicks.isEmpty, "A long press breaks the sequence")
        XCTAssertEqual(clicks.click(at: start.addingTimeInterval(13), pressedAt: start.addingTimeInterval(13.1)), .ignored)
        var expired = FloatingPetClickCounter()
        for offset in [0.0, 0.5, 1] {
            _ = expired.click(at: start.addingTimeInterval(offset), pressedAt: start.addingTimeInterval(offset))
        }
        XCTAssertEqual(expired.click(at: start.addingTimeInterval(2.001), pressedAt: start.addingTimeInterval(2.001)), .counted(3))
    }

    @MainActor
    private func click(
        _ c: FloatingPetCoordinator, _ h: FloatingPetC1Harness, xOffset: CGFloat = 0, clickCount: Int? = nil
    ) throws {
        let frame = try XCTUnwrap(c.surfaceFrame)
        h.pointer = CGPoint(x: frame.midX + xOffset, y: frame.midY)
        h.buttonDown = false
        h.tickMotion(interval: FloatingPetClock.probeFarInterval)
        h.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(c.capturesPointer, "Only the opaque synthetic sprite gets a delivered click")
        h.buttonDown = true
        if let clickCount {
            XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer, clickCount: clickCount))
        } else {
            XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer))
        }
        h.time = h.time.addingTimeInterval(0.125)
        h.generatedAt = h.time
        h.buttonDown = false
        c.floatingPetDragEnded(at: h.pointer)
    }

    @MainActor
    func testFourOpaqueClicksRenderOopsWithSeparateJournalAndOnlyRealQueuedJumps() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let home = c.surfaceFrame
        let writes = h.defaults.writes.count
        for _ in 0..<3 {
            try click(c, h)
            XCTAssertNotEqual(c.content.acknowledgment?.row, .failed, "No Oops before the fourth click")
        }
        try click(c, h)
        XCTAssertEqual(c.content.acknowledgment?.state(at: h.time), .waving, "Oops waits for the Wave cycle")
        finishDisplayedPointerCycle(c, h)
        let cue = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(cue.row, .failed)
        XCTAssertEqual(cue.duration, 2.44, accuracy: 0.000001)
        XCTAssertEqual(c.content.cueMark, .oops)
        XCTAssertEqual(log.log.entries.filter { $0.origin == .interaction }.map(\.event), [.oopsStarted])
        XCTAssertEqual(c.surfaceFrame, home)
        XCTAssertEqual(h.defaults.writes.count, writes)
        let afterOops = log.log.entries
        for count in [1, 2, 1, 2] { try click(c, h, clickCount: count) }
        XCTAssertEqual(c.content.acknowledgment, cue, "Cooldown does not extend an Oops")
        XCTAssertEqual(log.log.entries, afterOops)
        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.row), [.jumping, .jumping])
        var end = cueEnd(cue)
        for remaining in [1, 0] {
            h.time = end.addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            let jump = try XCTUnwrap(c.content.acknowledgment)
            XCTAssertEqual(jump.row, .jumping)
            XCTAssertEqual(jump.startedAt, h.time)
            XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.count, remaining)
            end = cueEnd(jump)
        }
        h.time = cue.startedAt.addingTimeInterval(10)
        h.tickCue()
        XCTAssertNil(c.content.acknowledgment)
        for expected in [nil, PetAnimationState.jumping, .jumping] {
            try click(c, h)
            XCTAssertEqual(c.content.acknowledgment?.row, expected, "Cooldown expiry still requires four new clicks")
        }
        try click(c, h)
        finishDisplayedPointerCycle(c, h)
        XCTAssertEqual(log.log.entries.filter { $0.origin == .interaction }.map(\.event), [.oopsStarted, .oopsStarted])
    }

    @MainActor
    func testDragHoldHideAndOutsideProbeBreakClickSequenceAndMissedMouseUpNeverCounts() async throws {
        for interruption in ["drag", "hold", "hide", "outside", "missed"] {
            let pets = try await pets(library(sparse: true))
            let h = FloatingPetC1Harness()
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            let count = interruption == "missed" ? 2 : 3
            for _ in 0..<count { try click(c, h) }
            switch interruption {
            case "hide":
                c.setEnabled(false)
                c.setEnabled(true)
                try await waitUntil { c.isShowing }
            case "outside":
                let frame = try XCTUnwrap(c.surfaceFrame)
                h.pointer = CGPoint(x: frame.minX + 1, y: frame.minY + 1)
                h.tickMotion(interval: FloatingPetClock.probeNearInterval)
                XCTAssertFalse(c.capturesPointer)
            default:
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer))
                if interruption == "drag" {
                    h.pointer.x -= 3
                    c.floatingPetDragMoved(to: h.pointer)
                } else if interruption == "hold" {
                    h.time = h.time.addingTimeInterval(0.625)
                }
                h.buttonDown = false
                if interruption == "missed" {
                    h.tickMotion(interval: FloatingPetClock.probeNearInterval)
                    XCTAssertFalse(c.isDragging)
                } else {
                    c.floatingPetDragEnded(at: h.pointer)
                }
            }
            try click(c, h)
            XCTAssertNotEqual(c.content.acknowledgment?.row, .failed, interruption)
            XCTAssertFalse(log.log.entries.contains { $0.event == .oopsStarted }, interruption)
        }
    }

    @MainActor
    func testTransparentPressDeliveredBetweenProbesCannotCountAsOpaqueClick() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let frame = try XCTUnwrap(c.surfaceFrame)
        for _ in 0..<4 {
            // Probe over an opaque pixel, then a press arrives over transparent
            // padding before the next probe (the actual view targets the panel).
            h.pointer = CGPoint(x: frame.midX, y: frame.midY)
            h.buttonDown = false
            h.tickMotion(interval: FloatingPetClock.probeFarInterval)
            h.tickMotion(interval: FloatingPetClock.probeNearInterval)
            XCTAssertTrue(c.capturesPointer)
            h.pointer = CGPoint(x: frame.minX + 1, y: frame.minY + 1)
            h.buttonDown = true
            let accepted = c.floatingPetDragBegan(at: h.pointer)
            XCTAssertFalse(accepted, "A stale capture latch is not evidence of an opaque press")
            XCTAssertFalse(c.capturesPointer, "Rejecting transparent input drops the stale capture")
            XCTAssertFalse(c.isDragging)
            h.time = h.time.addingTimeInterval(0.125)
            h.buttonDown = false
            if accepted { c.floatingPetDragEnded(at: h.pointer) }
        }
        XCTAssertNotEqual(c.content.acknowledgment?.row, .failed, "Transparent presses cannot trigger Oops")
    }

    @MainActor
    func testOpaquePressAtNewPositionAfterStaleProbeStillCountsWithoutDraggingOrSaving() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let frame = try XCTUnwrap(c.surfaceFrame)
        let writes = h.defaults.writes.count
        for count in 1...4 {
            h.pointer = CGPoint(x: frame.midX - 2, y: frame.midY)
            h.buttonDown = false
            h.tickMotion(interval: FloatingPetClock.probeFarInterval)
            h.tickMotion(interval: FloatingPetClock.probeNearInterval)
            XCTAssertTrue(c.capturesPointer)
            // No new probe: the press is at a different, still opaque pixel.
            h.pointer.x = frame.midX + 2
            h.buttonDown = true
            XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer), "Revalidation must accept a genuine opaque press")
            XCTAssertNil(c.content.dragMotion)
            h.time = h.time.addingTimeInterval(0.125)
            h.generatedAt = h.time
            h.buttonDown = false
            c.floatingPetDragEnded(at: h.pointer)
            XCTAssertFalse(c.isDragging)
            XCTAssertEqual(c.surfaceFrame, frame)
            XCTAssertNil(c.savedPlacement)
            XCTAssertEqual(h.defaults.writes.count, writes)
            if count < 4 { XCTAssertNotEqual(c.content.acknowledgment?.row, .failed) }
        }
        finishDisplayedPointerCycle(c, h)
        XCTAssertEqual(c.content.acknowledgment?.row, .failed)
        XCTAssertEqual(c.content.cueMark, .oops)
        XCTAssertEqual(log.log.entries.filter { $0.origin == .interaction }.map(\.event), [.oopsStarted])
    }

    @MainActor
    func testOopsSafetyGatesSuppressAndRecoveryNeverReplaysClicks() async throws {
        for (gate, reason) in [("reduceMotion", PetActivityLogReason.reduceMotion), ("health", .statusRow), ("occlusion", .hidden)] {
            let pets = try await pets(library(sparse: true))
            let h = FloatingPetC1Harness()
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            if gate == "reduceMotion" { h.reducesMotion = true; h.reduceMotionChanges.send(()) }
            if gate == "health" { h.statusOverride = .waiting; h.statusOverrideIsHealth = true }
            if gate == "occlusion" { c.content.isOccluded = true }
            try await drain()
            for _ in 0..<4 { try click(c, h) }
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertEqual(log.log.entries.filter { $0.origin == .interaction }.map(\.event), [.oopsNotStarted(reason)])
            h.reducesMotion = false
            h.statusOverride = nil
            c.content.isOccluded = false
            h.reduceMotionChanges.send(())
            h.activityChanges.send(())
            try await drain()
            XCTAssertNil(c.content.acknowledgment, "Recovery cannot replay clicks suppressed by \(gate)")
        }
    }

    @MainActor
    func testMouseHoverWavesOncePerOpaqueEntryAndExpiresThroughCueTicker() async throws {
        let pets = try await pets(library(pointerRows: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let frame = try XCTUnwrap(c.surfaceFrame)
        let writes = h.defaults.writes.count
        h.pointer = CGPoint(x: frame.minX + 4, y: frame.midY)
        h.probe()
        XCTAssertFalse(c.capturesPointer)
        XCTAssertNil(c.content.acknowledgment)
        h.pointer.x = frame.midX + 2 // opaque in both rest and wave
        h.buttonDown = true
        h.probe()
        XCTAssertFalse(c.capturesPointer, "An already-held click belongs to the underlying app")
        XCTAssertNil(c.content.acknowledgment)
        h.buttonDown = false
        h.probe()
        XCTAssertTrue(c.capturesPointer)
        XCTAssertNil(c.content.acknowledgment, "Releasing behind the pet without moving is not a hover arrival")
        h.pointer.x = frame.minX - 10
        h.probe()
        h.pointer.x = frame.midX + 2
        h.probe()
        let wave = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(wave.row, .waving)
        XCTAssertEqual(wave.startedAt, h.time)
        XCTAssertEqual(wave.duration, 1.4, accuracy: 0.000001)
        XCTAssertEqual(h.activeCueDeadlines, [cueEnd(wave)])
        XCTAssertEqual(c.content.cueMark, .greeting)
        XCTAssertEqual(c.content.state, .idle)
        h.pointer.x = frame.midX + 12 // opaque only on the cue row
        h.probe()
        XCTAssertTrue(c.capturesPointer)
        h.tickCue(after: wave.duration - 0.125)
        XCTAssertEqual(c.content.acknowledgment, wave)
        h.tickCue(after: 0.125)
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertTrue(h.activeCueDeadlines.isEmpty)
        h.probe()
        XCTAssertFalse(c.capturesPointer, "At the same point the returning rest row is transparent")
        h.probe(after: FloatingPetClock.probeNearInterval)
        XCTAssertNil(c.content.acknowledgment, "A subsequent probe must also retire an overdue cue")
        XCTAssertFalse(c.capturesPointer)
        let first = try XCTUnwrap(log.log.entries.first)
        XCTAssertEqual(log.log.entries, [first], "Row churn and stationary probes alone do not start a wave")
        XCTAssertEqual(first.event, .pointerCueStarted(.waving))
        XCTAssertEqual(first.origin, .pointer)
        XCTAssertEqual(first.origin.label, "Mouse")
        XCTAssertEqual(first.surface, .desktop)
        XCTAssertEqual(first.at, wave.startedAt)
        XCTAssertTrue(first.links.isEmpty)
        XCTAssertEqual(first.unlinkedSources, 0)
        for detourThroughTransparentPixel in [false, true] {
            if detourThroughTransparentPixel {
                h.pointer.x = frame.minX + 4
                XCTAssertTrue(frame.contains(h.pointer), "The detour stays in the panel")
                h.probe(after: 0.125)
                XCTAssertFalse(c.capturesPointer)
                XCTAssertNil(c.content.acknowledgment)
            }
            h.pointer.x = frame.midX + 2
            h.probe(after: 0.125)
            let reentered = try XCTUnwrap(c.content.acknowledgment, "Fresh entry from a currently transparent pixel")
            XCTAssertEqual(reentered.row, .waving)
            XCTAssertEqual(reentered.startedAt, h.time)
            XCTAssertEqual(c.content.cueMark, .greeting)
            XCTAssertTrue(c.capturesPointer)
            XCTAssertEqual(h.activeCueDeadlines, [cueEnd(reentered)])
            for _ in 0..<3 { h.probe(after: 0.125) }
            XCTAssertEqual(c.content.acknowledgment, reentered, "A stationary pointer cannot restart the cue")
            if !detourThroughTransparentPixel {
                h.pointer.x = frame.midX + 12 // again park on the Wave-only opaque pixel
                h.probe()
                XCTAssertTrue(c.capturesPointer)
                h.time = cueEnd(reentered)
                h.tickCue()
                for _ in 0..<2 { h.probe(after: FloatingPetClock.probeNearInterval) }
                XCTAssertFalse(c.capturesPointer)
                XCTAssertNil(c.content.acknowledgment)
                XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving), .pointerCueStarted(.waving)])
            }
        }
        h.reducesMotion = true
        h.reduceMotionChanges.send(())
        try await drain()
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertTrue(h.activeCueDeadlines.isEmpty)
        XCTAssertEqual(log.log.entries.map(\.event), [
            .pointerCueStarted(.waving), .pointerCueStarted(.waving), .pointerCueStarted(.waving),
            .pointerCueStopped(.waving, .reduceMotion)
        ])
        XCTAssertEqual(c.surfaceFrame, frame)
        XCTAssertEqual(h.defaults.writes.count, writes)
    }

    @MainActor
    func testMouseWaveJumpAndFollowRunReconcileCurrentActorOnProbeWithoutActivityNotification() async throws {
        for interaction in ["wave", "jump", "follow run"] {
            for outcome in ["same work", "ended", "new reviewer"] {
                let context = "\(interaction) / \(outcome)"
                let pets = try await pets(library(sparse: true))
                let h = FloatingPetC1Harness() // default has actual root work; no presentation overrides
                let c = h.coordinator(pets)
                defer { c.shutdown(); pets.shutdown() }
                c.setEnabled(true)
                try await waitUntil { c.isShowing }
                let frame = try XCTUnwrap(c.surfaceFrame)
                XCTAssertEqual(c.content.state, .running, context)
                XCTAssertEqual(c.content.provenance, .copilot(.sessionLog), context)
                let oldCue = c.content.acknowledgment
                XCTAssertNil(oldCue, context)
                let handoff: Date
                if interaction == "follow run" {
                    c.setFollowsCursor(true)
                    h.pointer = CGPoint(x: frame.midX - 200, y: frame.midY + 300)
                    h.probe()
                    h.pointer = CGPoint(x: frame.midX - 350, y: frame.midY + 300)
                    h.probe()
                    h.probe(after: 0.125)
                    XCTAssertLessThan(try XCTUnwrap(c.surfaceFrame).minX, frame.minX, context)
                    XCTAssertEqual(c.content.state, .runningLeft, context)
                    handoff = h.time.addingTimeInterval(0.125)
                    h.pointer = CGPoint(x: -500, y: -500) // probe stops following outside its display
                } else {
                    h.pointer = CGPoint(x: frame.minX - 10, y: frame.midY)
                    h.probe()
                    h.probe(after: 0.05)
                    h.pointer = CGPoint(x: frame.midX, y: frame.midY)
                    h.probe()
                    XCTAssertEqual(c.content.acknowledgment?.state(at: h.time), .waving, context)
                    if interaction == "jump" {
                        try click(c, h)
                        try click(c, h)
                        finishDisplayedPointerCycle(c, h)
                    }
                    let cue = try XCTUnwrap(c.content.acknowledgment, context)
                    XCTAssertEqual(cue.state(at: h.time), interaction == "wave" ? .waving : .jumping, context)
                    handoff = cueEnd(cue).addingTimeInterval(0.001)
                    h.pointer = CGPoint(x: frame.minX - 10, y: frame.midY)
                }
                XCTAssertEqual(c.content.provenance, .mouse, context)
                XCTAssertEqual(c.reactionQueueSnapshot(at: h.time), .empty, context)
                // Advance only the collector fixture's published facts. No
                // activity signal, activity tick, or deadline is delivered;
                // the pointer probe must not reuse the pre-interaction row.
                let evidenceTime = h.time.addingTimeInterval(0.01)
                if outcome != "same work" {
                    h.frame.sessions[0].rootShutdown = evidenceTime
                    if outcome == "new reviewer" {
                        h.frame.sessions.append(.init(childActors: [.init(role: .review, work: evidenceTime)]))
                    }
                }
                h.time = handoff
                h.generatedAt = handoff
                h.probe()
                let expected: PetAnimationState = outcome == "same work" ? .running
                    : outcome == "new reviewer" ? .review : .idle
                XCTAssertEqual(c.content.state, expected, context)
                XCTAssertEqual(c.content.provenance, outcome == "ended" ? .none : .copilot(.sessionLog), context)
                XCTAssertNil(c.content.acknowledgment, context)
                XCTAssertNil(c.content.resumingCue, context)
                XCTAssertEqual(c.reactionQueueSnapshot(at: h.time), .empty, context)
                h.tick()
                XCTAssertEqual(c.content.state, expected, "The next poll also must not revive obsolete work: \(context)")
            }
        }
    }

    @MainActor
    func testMouseDoubleClickUsesInjectedSystemIntervalAndRealReleaseThenNeverReplays() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        h.doubleClickInterval = 0.25
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let frame = try XCTUnwrap(c.surfaceFrame)
        try click(c, h)
        let wave = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(wave.row, .waving)
        h.time = h.time.addingTimeInterval(0.375)
        try click(c, h)
        XCTAssertEqual(c.content.acknowledgment, wave, "0.375 s misses the injected 0.25 s interval")
        h.probe(after: 0.25)
        h.buttonDown = true
        XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer))
        h.probe(after: 0.125)
        XCTAssertEqual(c.content.acknowledgment, wave, "A second down alone cannot trigger the jump")
        h.buttonDown = false
        c.floatingPetDragEnded(at: h.pointer)
        let release = h.time
        XCTAssertEqual(c.content.acknowledgment?.state(at: release), .waving)
        finishDisplayedPointerCycle(c, h)
        let jump = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(jump.row, .jumping, "The second press was exactly within the injected interval")
        XCTAssertGreaterThan(jump.startedAt, release, "The jump waits until the active Wave cycle has finished")
        XCTAssertEqual(jump.startedAt.timeIntervalSince(wave.startedAt), 1.4, accuracy: 0.002)
        XCTAssertEqual(jump.duration, 0.84, accuracy: 0.000001)
        XCTAssertNil(c.content.resumingCue)
        XCTAssertEqual(c.content.cueMark, .celebrate)
        XCTAssertEqual(h.activeCueDeadlines, [cueEnd(jump)])
        h.pointer.x = frame.minX - 10
        h.probe()
        h.pointer.x = frame.midX
        h.probe()
        XCTAssertEqual(c.content.acknowledgment, jump, "A fresh hover cannot replace an active jump")
        h.time = cueEnd(jump)
        h.tickCue()
        h.probe(after: 0.125)
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertTrue(h.activeCueDeadlines.isEmpty)
        XCTAssertEqual(c.surfaceFrame, frame)
        XCTAssertNil(c.savedPlacement)
        XCTAssertEqual(log.log.entries.map(\.event), [
            .pointerCueStarted(.waving), .pointerCueStarted(.jumping)
        ])
        XCTAssertTrue(log.log.entries.allSatisfy {
            $0.surface == .desktop && $0.origin == .pointer && $0.links.isEmpty && $0.unlinkedSources == 0
        })
    }

    @MainActor
    func testMouseDoubleClickRequiresNativeRepeatOrSyntheticPressesWithinFourPoints() async throws {
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        let cases: [(name: String, distance: CGFloat, secondCount: Int?, gap: TimeInterval, expected: Bool)] = [
            ("native far singles", 12, 1, 0.125, false),
            ("native nearby singles", 0, 1, 0.125, false),
            ("native repeat", 0, 2, 0.25, true),
            ("native repeat too late", 0, 2, 0.375, false),
            ("synthetic boundary", 4, nil, 0.125, true),
            ("synthetic beyond boundary", 4.125, nil, 0.125, false)
        ]
        for scenario in cases {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            h.doubleClickInterval = 0.25
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            // Both positions are opaque even though the furthest pair spans most of the sprite.
            try click(c, h, xOffset: -6, clickCount: scenario.secondCount.map { _ in 1 })
            XCTAssertNotEqual(c.content.acknowledgment?.row, .jumping, scenario.name)
            h.probe(after: scenario.gap)
            try click(c, h, xOffset: -6 + scenario.distance, clickCount: scenario.secondCount)
            XCTAssertFalse(log.log.entries.contains { $0.event == .pointerCueStarted(.jumping) },
                           "Even an eligible double-click cannot cut the Wave cycle")
            finishDisplayedPointerCycle(c, h)
            XCTAssertEqual(c.content.acknowledgment?.row == .jumping, scenario.expected, scenario.name)
            XCTAssertEqual(log.log.entries.filter { $0.event == .pointerCueStarted(.jumping) }.count,
                           scenario.expected ? 1 : 0, scenario.name)
            XCTAssertTrue(log.log.entries.allSatisfy {
                $0.origin == .pointer && $0.surface == .desktop && $0.links.isEmpty && $0.unlinkedSources == 0
            })
        }
    }

    @MainActor
    func testMouseDoubleClickDoesNotCountHoldDragMissingUpOutsideOrReversedClock() async throws {
        enum Interruption: CaseIterable { case hold, drag, missedUp, outsidePress, transparentRelease, reversedClock }
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for interruption in Interruption.allCases {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            try click(c, h, clickCount: 1)
            let frame = try XCTUnwrap(c.surfaceFrame)
            if interruption == .reversedClock { h.time = h.time.addingTimeInterval(-0.25) }
            if interruption == .transparentRelease {
                // Default 96×104 panel: opaque starts at x=40 (atlas x=80).
                h.pointer.x = frame.minX + 40.5
            } else if interruption == .outsidePress {
                h.pointer.x = frame.minX + 4
            }
            let start = h.pointer
            h.buttonDown = true
            let accepted = c.floatingPetDragBegan(at: start, clickCount: 2)
            XCTAssertEqual(accepted, interruption != .outsidePress, "\(interruption)")
            switch interruption {
            case .hold: h.time = h.time.addingTimeInterval(0.625)
            case .drag:
                h.pointer.x -= 8
                c.floatingPetDragMoved(to: h.pointer)
                XCTAssertTrue(c.content.isCarried)
            case .transparentRelease:
                h.pointer.x -= 1 // misses opaque mask, but below the drag threshold
            default: h.time = h.time.addingTimeInterval(0.125)
            }
            h.buttonDown = false
            if interruption == .missedUp { h.probe() }
            else if accepted { c.floatingPetDragEnded(at: h.pointer) }
            XCTAssertFalse(c.isDragging)
            XCTAssertFalse(log.log.entries.contains { $0.event == .pointerCueStarted(.jumping) },
                           "\(interruption) is not a second click")
            switch interruption {
            case .hold, .drag, .missedUp, .outsidePress: // the missed/invalid press must also break the pair
                try click(c, h)
                XCTAssertFalse(log.log.entries.contains { $0.event == .pointerCueStarted(.jumping) }, "\(interruption)")
            case .transparentRelease:
                try click(c, h)
                XCTAssertFalse(log.log.entries.contains { $0.event == .pointerCueStarted(.jumping) },
                               "A transparent release resets the double-click count")
                for _ in 0..<2 { try click(c, h) }
                XCTAssertNil(c.interactionCue, "Three new clicks after a transparent release are not enough for Oops")
                try click(c, h)
                finishDisplayedPointerCycle(c, h)
                XCTAssertEqual(c.interactionCue?.row, .failed, "Four new clicks still produce Oops")
            case .reversedClock: break
            }
        }
    }

    @MainActor
    func testMouseWaveAndJumpNeverCapturePixelsTransparentInTheDisplayedRow() async throws {
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for row in [PetAnimationState.waving, .jumping] {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let c = h.coordinator(pets)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            let frame = try XCTUnwrap(c.surfaceFrame)
            let sheet = try XCTUnwrap(c.content.sheet)
            let visible = CGPoint(x: frame.midX + 2, y: frame.midY)
            h.pointer = visible
            h.probe()
            if row == .jumping {
                for _ in 0..<2 { try click(c, h) }
                finishDisplayedPointerCycle(c, h)
            }
            XCTAssertEqual(c.content.acknowledgment?.row, row)
            let restOnly = CGPoint(x: frame.midX - 6, y: frame.midY)
            let local = CGPoint(x: restOnly.x - frame.minX, y: restOnly.y - frame.minY)
            XCTAssertTrue(try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .idle))
                .contains(local, in: frame.size))
            XCTAssertFalse(try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: row))
                .contains(local, in: frame.size), "Fixture is actually transparent now")
            h.pointer = restOnly
            h.probe()
            XCTAssertFalse(c.capturesPointer, "\(row): a rest-only pixel must not hold the panel's capture")
            h.buttonDown = true
            XCTAssertFalse(c.floatingPetDragBegan(at: restOnly), "\(row): even a stale panel delivery must reject it")
            XCTAssertFalse(c.isDragging)
        }
    }

    @MainActor
    func testMouseHoverWavesImmediatelyOnRestOnlyPixelAndRearmsOnRealInPanelExit() async throws {
        let pets = try await pets(library(pointerRows: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let frame = try XCTUnwrap(c.surfaceFrame)
        try waitForRestEdgeAfterImmediateWave(c, h)
        XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving)],
                       "A stationary pointer across the Wave/rest row changes does not start a second visit")
        h.pointer.x = frame.minX + 4
        XCTAssertTrue(frame.contains(h.pointer), "Exit the sprite without exiting its panel")
        h.probe(after: 0.125)
        XCTAssertFalse(c.capturesPointer)
        XCTAssertNil(c.content.acknowledgment)
        h.pointer.x = frame.midX + 2
        h.probe(after: 0.125)
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(c.content.acknowledgment?.row, .waving)
        XCTAssertEqual(c.content.acknowledgment?.startedAt, h.time)
        XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving), .pointerCueStarted(.waving)])
        XCTAssertTrue(log.log.entries.allSatisfy {
            $0.origin == .pointer && $0.surface == .desktop && $0.links.isEmpty && $0.unlinkedSources == 0
        })
    }

    @MainActor
    func testMouseLeavingDisplayedWaveForRestOnlyPixelRearmsOnMovementAfterExpiry() async throws {
        let pets = try await pets(library(pointerRows: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let frame = try XCTUnwrap(c.surfaceFrame)
        let sheet = try XCTUnwrap(c.content.sheet)
        let waveMask = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .waving))
        let restMask = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .idle))
        let waveOnly = CGPoint(x: frame.width / 2 + 12, y: frame.height / 2)
        let restOnly = CGPoint(x: frame.width / 2 - 6, y: frame.height / 2)
        XCTAssertTrue(waveMask.contains(waveOnly, in: frame.size))
        XCTAssertFalse(restMask.contains(waveOnly, in: frame.size))
        XCTAssertFalse(waveMask.contains(restOnly, in: frame.size))
        XCTAssertTrue(restMask.contains(restOnly, in: frame.size))

        h.pointer = CGPoint(x: frame.midX + 2, y: frame.midY)
        h.probe()
        let first = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(first.row, .waving)
        h.pointer.x = frame.minX + waveOnly.x
        h.probe(after: 0.125)
        XCTAssertTrue(c.capturesPointer, "The arm is opaque in the displayed Wave")
        h.pointer.x = frame.minX + restOnly.x
        XCTAssertTrue(frame.contains(h.pointer), "The pointer never left the panel")
        h.probe(after: 0.125)
        XCTAssertEqual(c.content.acknowledgment, first, "A visual exit does not cut short the current Wave")
        XCTAssertFalse(c.capturesPointer, "Rest alpha must not capture through the displayed Wave")

        h.time = cueEnd(first)
        h.tickCue()
        XCTAssertNil(c.content.acknowledgment)
        let exitPoint = h.pointer
        let firstVisitEvents = log.log.entries
        for _ in 0..<3 {
            h.probe(after: FloatingPetClock.probeNearInterval)
            XCTAssertEqual(h.pointer, exitPoint)
            XCTAssertTrue(c.capturesPointer, "The returning rest row is opaque")
            XCTAssertNil(c.content.acknowledgment, "A stationary probe must not wave")
            XCTAssertEqual(log.log.entries, firstVisitEvents)
        }
        h.pointer.x = frame.midX + 2
        XCTAssertNotEqual(h.pointer, exitPoint)
        h.probe(after: 0.125)
        let nextWave = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(nextWave.row, .waving)
        XCTAssertEqual(nextWave.startedAt, h.time, "The real exit during Wave rearmed the next movement")
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving), .pointerCueStarted(.waving)])
        h.time = cueEnd(nextWave)
        h.tickCue()
        XCTAssertNil(c.content.acknowledgment)
        h.pointer.x = frame.minX + waveOnly.x
        h.probe(after: 0.125)
        XCTAssertFalse(c.capturesPointer, "The Wave-only pixel is transparent under the current rest row")
        h.pointer.x = frame.midX + 2
        h.probe(after: 0.125)
        XCTAssertEqual(c.content.acknowledgment?.row, .waving, "A current transparent-to-opaque crossing starts a Wave")
        XCTAssertEqual(c.content.acknowledgment?.startedAt, h.time)
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(log.log.entries.map(\.event), Array(repeating: .pointerCueStarted(.waving), count: 3))
    }

    @MainActor
    func testMouseInitialStationaryShowDoesNotWaveAndOpaquePressCanBeginVisitAfterExit() async throws {
        let pets = try await pets(library(pointerRows: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let display = try XCTUnwrap(h.displays.first)
        let expectedFrame = try XCTUnwrap(FloatingPetPlacement.frame(in: display.visibleFrame))
        h.pointer = CGPoint(x: expectedFrame.midX + 2, y: expectedFrame.midY)
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let frame = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(frame, expectedFrame)
        for _ in 0..<2 { h.probe(after: FloatingPetClock.probeNearInterval) }
        XCTAssertTrue(c.capturesPointer, "Initial show is under an already stationary opaque point")
        XCTAssertNil(c.content.acknowledgment)
        h.pointer.x += 2
        h.probe()
        XCTAssertTrue(c.capturesPointer)
        XCTAssertNil(c.content.acknowledgment, "Movement between two opaque points is not a new arrival")
        XCTAssertTrue(log.log.entries.isEmpty)

        h.pointer.x = frame.minX - 10
        h.probe()
        h.pointer.x = frame.midX + 2
        h.probe()
        let wave = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(wave.row, .waving)
        h.pointer.x = frame.midX + 12 // Wave-only
        h.probe(after: 0.125)
        XCTAssertTrue(c.capturesPointer)
        h.pointer.x = frame.midX - 1 // rest-only, so a real exit from the displayed Wave
        h.probe(after: 0.125)
        XCTAssertFalse(c.capturesPointer)
        h.time = cueEnd(wave)
        h.tickCue()
        h.probe()
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertTrue(c.capturesPointer)

        try click(c, h, xOffset: -1, clickCount: 1)
        XCTAssertNil(c.content.acknowledgment, "A real press is not a hover arrival")
        XCTAssertFalse(c.isDragging)
        h.pointer.x = frame.midX + 1
        h.probe(after: 0.125)
        XCTAssertNil(c.content.acknowledgment, "Moving between opaque pixels after the press must not wave")
        try click(c, h, xOffset: 1, clickCount: 2)
        XCTAssertEqual(c.content.acknowledgment?.row, .jumping, "The opaque press and release counted as the first click")
        XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving), .pointerCueStarted(.jumping)])
    }

    @MainActor
    func testMouseStationaryPointerDoesNotWaveWhenDisplayResizeMovesPetAwayOrBack() async throws {
        let pets = try await pets(library(pointerRows: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let display = try XCTUnwrap(h.displays.first)
        let home = try XCTUnwrap(FloatingPetPlacement.frame(in: display.visibleFrame))
        let expanded = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let shifted = try XCTUnwrap(FloatingPetPlacement.frame(in: expanded))
        let stationary = CGPoint(x: home.midX + 2, y: home.midY)
        XCTAssertTrue(expanded.contains(stationary), "The pointer stays on the same display")
        XCTAssertFalse(shifted.contains(stationary), "The shifted panel leaves the old pointer position")
        h.pointer = stationary
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.surfaceFrame == home }
        h.probe()
        XCTAssertTrue(c.capturesPointer)
        XCTAssertNil(c.content.acknowledgment)

        for (area, frame, captures) in [
            (expanded, shifted, false), (display.visibleFrame, home, true), (expanded, shifted, false)
        ] {
            h.displays = [.init(id: display.id, frame: area, visibleFrame: area)]
            h.screenChanged()
            try await waitUntil { c.surfaceFrame == frame }
            for _ in 0..<3 { h.probe(after: FloatingPetClock.probeNearInterval) }
            XCTAssertEqual(h.pointer, stationary)
            XCTAssertEqual(c.capturesPointer, captures, "Capture follows the repositioned sprite's actual geometry")
            XCTAssertNil(c.content.acknowledgment, "Pet motion under or away from a still pointer is not a hover entry")
            XCTAssertTrue(log.log.entries.isEmpty)
        }

        h.pointer = CGPoint(x: shifted.midX + 2, y: shifted.midY)
        h.probe(after: 0.125)
        let wave = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(wave.row, .waving)
        XCTAssertEqual(wave.startedAt, h.time)
        XCTAssertTrue(c.capturesPointer)
        h.time = cueEnd(wave)
        h.tickCue()
        for _ in 0..<3 { h.probe(after: FloatingPetClock.probeNearInterval) }
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving)], "Only real off-to-on pointer motion waves")
        XCTAssertEqual(c.surfaceFrame, shifted)
        XCTAssertEqual(h.surfaces.count, 1)
        XCTAssertNil(c.savedPlacement)
    }

    @MainActor
    func testMouseOffPetMotionAfterDisplayMovesPetAwayDoesNotArmAFalseWave() async throws {
        enum Path: CaseIterable { case unrelatedEmptyMotion, exitBeforeResize, petMovesAwayFirst }
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for path in Path.allCases {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let display = try XCTUnwrap(h.displays.first)
            let home = try XCTUnwrap(FloatingPetPlacement.frame(in: display.visibleFrame))
            let expanded = CGRect(x: 0, y: 0, width: 1200, height: 800)
            let expandedDisplay = FloatingPetDisplay(id: display.id, frame: expanded, visibleFrame: expanded)
            let shifted = try XCTUnwrap(FloatingPetPlacement.frame(in: expanded))
            let parked = CGPoint(x: home.midX - 7, y: home.midY)
            let movedInside = CGPoint(x: parked.x + 2, y: parked.y)
            let startsAtHome = path == .petMovesAwayFirst
            h.displays = [startsAtHome ? display : expandedDisplay]
            switch path {
            case .unrelatedEmptyMotion: h.pointer = CGPoint(x: parked.x - 12, y: parked.y)
            case .exitBeforeResize: h.pointer = CGPoint(x: shifted.midX - 7, y: parked.y)
            case .petMovesAwayFirst: h.pointer = CGPoint(x: home.midX - 2, y: parked.y)
            }
            XCTAssertTrue(expanded.contains(h.pointer))
            XCTAssertFalse(shifted.contains(parked))
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.surfaceFrame == (startsAtHome ? home : shifted) }
            h.probe()
            XCTAssertEqual(c.capturesPointer, path != .unrelatedEmptyMotion, "Verify actual starting opacity: \(path)")
            XCTAssertNil(c.content.acknowledgment)

            if startsAtHome {
                let stationary = h.pointer
                XCTAssertFalse(shifted.contains(stationary))
                h.displays = [expandedDisplay]
                h.screenChanged()
                try await waitUntil { c.surfaceFrame == shifted }
                for _ in 0..<3 { h.probe(after: FloatingPetClock.probeNearInterval) }
                XCTAssertEqual(h.pointer, stationary)
                XCTAssertFalse(c.capturesPointer, "The pet moved away before there was any pointer motion")
                XCTAssertNil(c.content.acknowledgment)
            }

            h.pointer = parked
            h.probe(after: 0.125)
            XCTAssertFalse(c.capturesPointer)
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertEqual(c.surfaceFrame, shifted, "Pointer motion occurred while the pet was still elsewhere")
            h.displays = [display]
            h.screenChanged()
            try await waitUntil { c.surfaceFrame == home }
            let sheet = try XCTUnwrap(c.content.sheet)
            let rest = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .idle))
            let wave = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .waving))
            for point in [parked, movedInside] {
                let local = CGPoint(x: point.x - home.minX, y: point.y - home.minY)
                XCTAssertTrue(rest.contains(local, in: home.size))
                XCTAssertFalse(wave.contains(local, in: home.size), "An unintended Wave would release capture here")
            }
            for _ in 0..<3 {
                h.probe(after: FloatingPetClock.probeNearInterval)
                XCTAssertTrue(c.capturesPointer)
                XCTAssertNil(c.content.acknowledgment, "Display motion and stationary probes never wave")
            }
            XCTAssertEqual(h.pointer, parked)
            XCTAssertTrue(log.log.entries.isEmpty)

            let surface = try XCTUnwrap(h.surfaces.first)
            let transitions = surface.captureChanges.count
            h.pointer = movedInside
            h.probe(after: 0.125)
            XCTAssertTrue(c.capturesPointer, "Moving within opaque rest must retain capture: \(path)")
            XCTAssertEqual(surface.captureChanges.count, transitions, "There was no transient capture release: \(path)")
            XCTAssertNil(c.content.acknowledgment, "The repositioned pet is already under both opaque points: \(path)")
            XCTAssertTrue(log.log.entries.isEmpty)

            if startsAtHome {
                // Positive control: this time the pointer actually crosses onto the
                // relocated sprite instead of moving between pixels already opaque.
                h.displays = [expandedDisplay]
                h.screenChanged()
                try await waitUntil { c.surfaceFrame == shifted }
                h.probe(after: 0.125)
                XCTAssertEqual(h.pointer, movedInside)
                XCTAssertFalse(c.capturesPointer)
                XCTAssertNil(c.content.acknowledgment)
                let beforeEntry = surface.captureChanges.count
                h.pointer = CGPoint(x: shifted.midX - 5, y: shifted.midY)
                h.probe(after: 0.125)
                let cue = try XCTUnwrap(c.content.acknowledgment, "True off-to-on pointer motion still waves")
                XCTAssertEqual(cue.row, .waving)
                XCTAssertEqual(cue.startedAt, h.time)
                XCTAssertEqual(Array(surface.captureChanges.dropFirst(beforeEntry)), [true, false],
                               "Opaque rest captures and the Wave's transparent pixel releases immediately")
                XCTAssertFalse(c.capturesPointer)
                XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving)])
            }
            XCTAssertEqual(h.surfaces.count, 1)
        }
    }

    @MainActor
    func testMouseStillPointerOrSmallMotionWithinRestOnlyAreaDoesNotRearmWave() async throws {
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for xOffsets: [CGFloat] in [[-6, -6, -6], [-5, -7, -5]] {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            let frame = try XCTUnwrap(c.surfaceFrame)
            h.pointer = CGPoint(x: frame.midX - 6, y: frame.midY)
            h.probe()
            let wave = try XCTUnwrap(c.content.acknowledgment)
            XCTAssertEqual(wave.row, .waving)
            for offset in xOffsets {
                h.pointer.x = frame.midX + offset
                h.probe(after: 0.125)
                XCTAssertEqual(c.content.acknowledgment, wave)
                XCTAssertFalse(c.capturesPointer, "These nearby rest-only pixels are all transparent during Wave")
            }
            h.time = cueEnd(wave)
            h.tickCue()
            XCTAssertNil(c.content.acknowledgment)
            // Move on the first sample after expiry, so a false re-arm cannot be
            // hidden by a stationary probe that silently consumes a new visit.
            h.pointer.x = frame.midX + 2
            h.probe(after: 0.125)
            XCTAssertTrue(c.capturesPointer)
            XCTAssertNil(c.content.acknowledgment, "No new Wave without physically crossing an opaque outline: \(xOffsets)")
            XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving)])
        }
    }

    @MainActor
    private func waitForRestEdgeAfterImmediateWave(_ c: FloatingPetCoordinator, _ h: FloatingPetC1Harness) throws {
        let frame = try XCTUnwrap(c.surfaceFrame)
        let surface = try XCTUnwrap(h.surfaces.first)
        let transitions = surface.captureChanges.count
        h.pointer = CGPoint(x: frame.midX - 6, y: frame.midY) // opaque only on the rest row
        h.probe()
        let wave = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(wave.row, .waving)
        XCTAssertEqual(wave.startedAt, h.time, "A genuine hover does not defer a Wave for its alpha mask")
        XCTAssertEqual(Array(surface.captureChanges.dropFirst(transitions)), [true, false],
                       "The opaque rest pixel captures, but the now-transparent Wave pixel releases synchronously")
        h.probe(after: 0.125)
        XCTAssertFalse(c.capturesPointer)
        XCTAssertEqual(c.content.acknowledgment, wave)
        h.time = cueEnd(wave)
        h.tickCue()
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertFalse(c.capturesPointer, "Publishing rest does not acquire capture without a probe")
        h.probe()
        XCTAssertTrue(c.capturesPointer, "Only the now-opaque rest pixel may receive the subsequent presses")
        XCTAssertNil(c.content.acknowledgment, "The stationary pointer did not leave and reenter")
    }

    @MainActor
    func testMouseDeferredJumpWaitsUntilClickingStopsAndNeverRetainsRestOnlyCapture() async throws {
        let pets = try await pets(library(pointerRows: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        h.doubleClickInterval = 0.25
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try waitForRestEdgeAfterImmediateWave(c, h)
        for _ in 0..<2 { try click(c, h, xOffset: -6) }
        let secondRelease = h.time
        h.probe(after: 0.375)
        XCTAssertNil(c.content.acknowledgment, "A double click on a rest-only pixel waits past the system interval")
        XCTAssertTrue(c.capturesPointer)
        try click(c, h, xOffset: -6)
        let thirdRelease = h.time
        h.time = secondRelease.addingTimeInterval(2)
        h.probe()
        XCTAssertNil(c.content.acknowledgment, "The third click postpones the full 2 s deadline")
        XCTAssertTrue(c.capturesPointer)
        XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving)])

        h.time = thirdRelease.addingTimeInterval(2)
        h.probe()
        XCTAssertEqual(c.content.acknowledgment?.row, .jumping)
        XCTAssertEqual(c.content.acknowledgment?.startedAt, h.time)
        XCTAssertFalse(c.capturesPointer, "The probe that shows Jump must release a now-transparent pixel")
        XCTAssertEqual(h.surfaces[0].captureChanges.last, false)
        h.probe(after: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(c.capturesPointer, "Rest-only pixels remain click-through on subsequent probes")
        XCTAssertFalse(c.floatingPetDragBegan(at: h.pointer), "Even a stale press delivery cannot begin a drag")
        XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving), .pointerCueStarted(.jumping)])
    }

    @MainActor
    func testMouseFourRestOnlyClicksStillReachOopsBeforeTheDeferredJump() async throws {
        let pets = try await pets(library(pointerRows: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        h.doubleClickInterval = 0.25
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try waitForRestEdgeAfterImmediateWave(c, h)
        try click(c, h, xOffset: -6)
        let first = h.time
        try click(c, h, xOffset: -6)
        h.probe(after: 0.875)
        XCTAssertNil(c.content.acknowledgment, "Keep the rest pixel opaque even after the double-click interval")
        XCTAssertTrue(c.capturesPointer)
        try click(c, h, xOffset: -6)
        XCTAssertNil(c.content.acknowledgment)
        h.time = first.addingTimeInterval(1.875)
        h.probe()
        XCTAssertTrue(c.capturesPointer)
        try click(c, h, xOffset: -6)
        XCTAssertEqual(h.time.timeIntervalSince(first), 2)
        XCTAssertEqual(c.content.acknowledgment?.row, .failed)
        XCTAssertEqual(c.content.cueMark, .oops)
        h.probe(after: 0.5)
        h.tickCue(after: 2)
        h.probe()
        XCTAssertNil(c.content.acknowledgment, "Oops cancels the deferred Jump; it must not replay")
        XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving), .oopsStarted])

        for _ in 0..<2 { try click(c, h, xOffset: -6) }
        h.probe(after: 0.125)
        XCTAssertNil(c.content.acknowledgment)
        h.probe(after: 0.125)
        XCTAssertEqual(c.content.acknowledgment?.row, .jumping, "During Oops cooldown only the system interval applies")
        XCTAssertFalse(c.capturesPointer)
        XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving), .oopsStarted, .pointerCueStarted(.jumping)])
    }

    @MainActor
    func testMouseDisplayedWaveExitBreaksOopsSequenceAndCancelsDeferredJump() async throws {
        enum Outcome: CaseIterable { case returnToWaveArm, waitAtRestOnlyPixel, waitOutsidePanel, waitWithoutExit }
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for outcome in Outcome.allCases {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            h.doubleClickInterval = 0.625
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            let frame = try XCTUnwrap(c.surfaceFrame)
            let sheet = try XCTUnwrap(c.content.sheet)
            let jumps = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .jumping))
            let lastArmPixel = CGPoint(x: frame.width / 2 + 12, y: frame.height / 2)
            XCTAssertFalse(jumps.contains(lastArmPixel, in: frame.size), "An arm click defers Jump, rather than playing it")
            h.pointer = CGPoint(x: frame.midX + 2, y: frame.midY)
            h.probe()
            let wave = try XCTUnwrap(c.content.acknowledgment)
            XCTAssertEqual(wave.row, .waving)
            h.probe(after: 0.25)
            for count in [1, 2, 1] {
                try click(c, h, xOffset: 12, clickCount: count)
                XCTAssertEqual(c.content.acknowledgment, wave)
                XCTAssertTrue(c.capturesPointer, "Each arm press and release was opaque during Wave")
                XCTAssertFalse(c.isDragging)
            }
            let thirdRelease = h.time
            if outcome != .waitWithoutExit {
                h.pointer.x = outcome == .waitOutsidePanel ? frame.minX - 10 : frame.midX - 6
                XCTAssertEqual(frame.contains(h.pointer), outcome != .waitOutsidePanel)
                h.probe(after: 0.0625)
                XCTAssertFalse(c.capturesPointer)
                XCTAssertEqual(c.content.acknowledgment, wave, "The probe must see the exit while Wave is still displayed")
            }

            if outcome == .returnToWaveArm {
                // Return to the very same visible pixel. Without the reset these
                // four releases make an Oops, well within its two-second window.
                try click(c, h, xOffset: 12, clickCount: 1)
                XCTAssertLessThan(h.time.timeIntervalSince(thirdRelease), 0.625)
                XCTAssertNil(c.interactionCue, "Three pre-exit arm clicks cannot carry into the new visit")
                XCTAssertEqual(c.content.acknowledgment, wave)
                for _ in 0..<2 { try click(c, h, xOffset: 12, clickCount: 1) }
                XCTAssertNil(c.interactionCue, "The new visit still needs four clicks")
                try click(c, h, xOffset: 12, clickCount: 1)
                finishDisplayedPointerCycle(c, h)
                XCTAssertEqual(c.interactionCue?.row, .failed)
                XCTAssertFalse(c.capturesPointer, "Oops no longer draws the Wave-only arm pixel")
                XCTAssertEqual(log.log.entries.filter { $0.origin == .interaction }.map(\.event), [.oopsStarted])
                XCTAssertFalse(log.log.entries.contains { $0.event == .pointerCueStarted(.jumping) })
            } else {
                h.time = cueEnd(wave)
                h.tickCue()
                XCTAssertNil(c.content.acknowledgment)
                h.time = thirdRelease.addingTimeInterval(2)
                h.probe()
                let expected: PetAnimationState? = outcome == .waitWithoutExit ? .jumping : nil
                XCTAssertEqual(c.content.acknowledgment?.row, expected,
                               "\(outcome): a pending Jump survives only when there was no visual exit")
                var events: [PetActivityLogEvent] = [.pointerCueStarted(.waving)]
                events.append(outcome == .waitWithoutExit
                    ? .pointerCueStarted(.jumping) : .pointerCueNotStarted(.jumping, .pointerLeft))
                XCTAssertEqual(log.log.entries.map(\.event), events)
            }
            XCTAssertEqual(c.surfaceFrame, frame)
            XCTAssertFalse(c.isDragging)
            XCTAssertNil(c.savedPlacement)
            XCTAssertFalse(h.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
        }
    }

    @MainActor
    private func clickRestEdgeThenMovePointerAndFrameBetweenProbes(
        _ c: FloatingPetCoordinator, _ h: FloatingPetC1Harness, clickCounts: [Int], exits: Bool
    ) async throws -> (firstRelease: Date, lastRelease: Date, frame: CGRect) {
        let display = try XCTUnwrap(h.displays.first)
        let home = try XCTUnwrap(FloatingPetPlacement.frame(in: display.visibleFrame))
        let restOffset: CGFloat = -7
        let initialPointer = CGPoint(x: home.midX + restOffset, y: home.midY)
        h.pointer = initialPointer
        c.setEnabled(true)
        try await waitUntil { c.surfaceFrame == home }
        h.probe()
        XCTAssertTrue(c.capturesPointer)
        XCTAssertNil(c.content.acknowledgment, "Initial show with a still pointer does not Wave")

        let sheet = try XCTUnwrap(c.content.sheet)
        let rest = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .idle))
        let jump = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: .jumping))
        func local(_ point: CGPoint, in frame: CGRect) -> CGPoint {
            CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        }
        XCTAssertTrue(rest.contains(local(initialPointer, in: home), in: home.size))
        XCTAssertFalse(jump.contains(local(initialPointer, in: home), in: home.size),
                       "Two valid clicks here hold back Jump rather than playing it immediately")
        var releases: [Date] = []
        for count in clickCounts {
            try click(c, h, xOffset: restOffset, clickCount: count)
            releases.append(h.time)
            XCTAssertTrue(c.capturesPointer, "The rest edge stays opaque through each press and release")
            XCTAssertFalse(c.isDragging)
            XCTAssertNil(c.content.acknowledgment)
        }
        let first = try XCTUnwrap(releases.first)
        let last = try XCTUnwrap(releases.last)
        XCTAssertFalse(h.buttonDown)
        XCTAssertEqual(h.pointer, initialPointer)
        let surface = try XCTUnwrap(h.surfaces.first)
        let reads = h.pointerReads
        let captures = surface.captureChanges.count

        // Expanding the same display moves its default corner by two points.
        // Both pointer paths move 2 pt: enough to be sampled as motion but
        // below the empty-space exit tolerance. Both destinations stay in
        // the panel, so only an opaque pixel in the prior frame proves exit.
        let expanded = CGRect(
            origin: display.visibleFrame.origin,
            size: CGSize(width: display.visibleFrame.width + 2, height: display.visibleFrame.height)
        )
        let shifted = try XCTUnwrap(FloatingPetPlacement.frame(in: expanded))
        let destination = CGPoint(x: initialPointer.x + (exits ? -2 : 2), y: initialPointer.y)
        XCTAssertEqual(shifted, home.offsetBy(dx: 2, dy: 0))
        XCTAssertTrue(home.contains(destination) && shifted.contains(destination))
        XCTAssertFalse(rest.contains(local(initialPointer, in: shifted), in: shifted.size),
                       "Checking the old pointer against the new frame cannot prove the exit")
        XCTAssertEqual(rest.contains(local(destination, in: home), in: home.size), !exits)
        XCTAssertEqual(rest.contains(local(destination, in: shifted), in: shifted.size), !exits)

        h.pointer = destination
        h.displays = [.init(id: display.id, frame: expanded, visibleFrame: expanded)]
        h.screenChanged()
        try await waitUntil { c.surfaceFrame == shifted }
        XCTAssertEqual(surface.frames, [home, shifted], "The notification actually moves the existing panel")
        XCTAssertEqual(h.pointerReads, reads, "The display update did not sample either change early")
        XCTAssertEqual(surface.captureChanges.count, captures)
        XCTAssertTrue(c.capturesPointer, "The panel still reflects the old sample until the probe")

        h.probe(after: 0.125)
        XCTAssertEqual(h.pointerReads, reads + 1, "This one probe observes the changed pointer and frame")
        XCTAssertEqual(c.capturesPointer, !exits)
        XCTAssertEqual(Array(surface.captureChanges.dropFirst(captures)), exits ? [false] : [])
        XCTAssertFalse(c.isDragging)
        XCTAssertNil(c.content.acknowledgment)
        return (first, last, shifted)
    }

    @MainActor
    func testMouseExitDuringFrameChangeCancelsDeferredJumpBeforeOrAfterReturn() async throws {
        enum Path: CaseIterable { case staysOpaque, returnsBeforeDeadline, returnsAfterDeadline }
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for path in Path.allCases {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            let exits = path != .staysOpaque
            let visit = try await clickRestEdgeThenMovePointerAndFrameBetweenProbes(
                c, h, clickCounts: [1, 2], exits: exits
            )
            let deadline = visit.lastRelease.addingTimeInterval(2)
            var returnDate: Date?
            for offset in [-0.125, 0, 0.125] {
                h.time = deadline.addingTimeInterval(offset)
                if (path == .returnsBeforeDeadline && offset < 0) || (path == .returnsAfterDeadline && offset > 0) {
                    // This pixel is opaque in both rest and Wave.
                    h.pointer = CGPoint(x: visit.frame.midX + 2, y: visit.frame.midY)
                    returnDate = h.time
                }
                h.probe()
                if let returnDate {
                    XCTAssertEqual(c.content.acknowledgment?.row, .waving, "\(path): a real return can Wave, never Jump")
                    XCTAssertEqual(c.content.acknowledgment?.startedAt, returnDate)
                    XCTAssertTrue(c.capturesPointer)
                } else if !exits && offset >= 0 {
                    XCTAssertEqual(c.content.acknowledgment?.row, .jumping, "Without an exit the same double-click was pending")
                    XCTAssertEqual(c.content.acknowledgment?.startedAt, deadline)
                    XCTAssertFalse(c.capturesPointer, "The rest-only pixel passes through while Jump plays")
                } else {
                    XCTAssertNil(c.content.acknowledgment, "\(path): no cue while off the sprite, or Jump before its deadline")
                    XCTAssertEqual(c.capturesPointer, !exits)
                }
            }
            h.tickCue(after: 3)
            h.probe()
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertTrue(c.capturesPointer)
            let expected: [PetActivityLogEvent] = exits
                ? [.pointerCueNotStarted(.jumping, .pointerLeft), .pointerCueStarted(.waving)]
                : [.pointerCueStarted(.jumping)]
            XCTAssertEqual(log.log.entries.map(\.event), expected, "\(path): no delayed Jump or cue replay")
            XCTAssertNil(c.savedPlacement)
        }
    }

    @MainActor
    func testMouseExitDuringFrameChangeBreaksFourClickOopsSequence() async throws {
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for exits in [false, true] {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            let visit = try await clickRestEdgeThenMovePointerAndFrameBetweenProbes(
                c, h, clickCounts: [1, 2, 1], exits: exits
            )
            let target: CGFloat = exits ? 2 : -7
            h.pointer = CGPoint(x: visit.frame.midX + target, y: visit.frame.midY)
            h.probe(after: 0.125)
            XCTAssertEqual(c.content.acknowledgment?.row, exits ? .waving : nil)
            XCTAssertTrue(c.capturesPointer, "The fourth click's pixel is opaque in the displayed row")
            try click(c, h, xOffset: target, clickCount: 1)
            let fourthRelease = h.time
            XCTAssertLessThan(fourthRelease.timeIntervalSince(visit.firstRelease), 2)
            XCTAssertFalse(c.isDragging)
            XCTAssertEqual(c.interactionCue?.row, exits ? nil : .failed,
                           "Only four qualifying clicks in one visit may trigger Oops")
            XCTAssertEqual(c.content.acknowledgment?.row, exits ? .waving : .failed)
            let expected: [PetActivityLogEvent] = exits
                ? [.pointerCueNotStarted(.jumping, .pointerLeft), .pointerCueStarted(.waving)]
                : [.oopsStarted]
            XCTAssertEqual(log.log.entries.map(\.event), expected)
            for deadline in [visit.lastRelease, fourthRelease].map({ $0.addingTimeInterval(2) }) {
                h.time = deadline
                h.probe()
                XCTAssertEqual(log.log.entries.map(\.event), expected, "No held Jump at either deadline")
            }
            h.tickCue(after: 3)
            h.probe()
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertEqual(log.log.entries.map(\.event), expected)
            XCTAssertNil(c.savedPlacement)
            XCTAssertFalse(h.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
        }
    }

    @MainActor
    private func expireWaveAfterOpaqueArmClicks(
        _ c: FloatingPetCoordinator, _ h: FloatingPetC1Harness, frame: CGRect, clickCounts: [Int]
    ) throws -> (first: Date, last: Date) {
        let sheet = try XCTUnwrap(c.content.sheet)
        let arm = CGPoint(x: frame.width / 2 + 12, y: frame.height / 2)
        let empty = CGPoint(x: frame.width / 2 + 18, y: frame.height / 2)
        for row in [PetAnimationState.idle, .waving, .jumping] {
            let mask = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: row))
            XCTAssertEqual(mask.contains(arm, in: frame.size), row == .waving)
            XCTAssertFalse(mask.contains(empty, in: frame.size))
        }
        h.pointer = CGPoint(x: frame.midX + 2, y: frame.midY)
        h.probe()
        let wave = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(wave.row, .waving)
        h.probe(after: 0.875)
        var releases: [Date] = []
        for count in clickCounts {
            try click(c, h, xOffset: 12, clickCount: count)
            releases.append(h.time)
            XCTAssertTrue(c.capturesPointer, "The displayed arm is opaque across each press and release")
            XCTAssertFalse(c.isDragging)
            XCTAssertEqual(c.content.acknowledgment, wave, "An arm double-click holds its Jump without displacing Wave")
        }
        let armPointer = h.pointer
        h.time = cueEnd(wave)
        h.tickCue()
        for _ in 0..<2 { h.probe(after: FloatingPetClock.probeNearInterval) }
        XCTAssertEqual(h.pointer, armPointer)
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertFalse(c.capturesPointer, "Expiry makes the stationary arm pixel click-through")
        return (try XCTUnwrap(releases.first), try XCTUnwrap(releases.last))
    }

    @MainActor
    func testMouseArmDoubleClickSurvivesWaveExpiryAndDirectReturnButNotRealExit() async throws {
        enum Path: CaseIterable { case direct, jitter, exit }
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for path in Path.allCases {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            let frame = try XCTUnwrap(c.surfaceFrame)
            let releases = try expireWaveAfterOpaqueArmClicks(c, h, frame: frame, clickCounts: [1, 2])
            if path != .direct {
                for offset: CGFloat in (path == .exit ? [18] : [13, 14, 12]) {
                    h.pointer.x = frame.midX + offset
                    XCTAssertTrue(frame.contains(h.pointer), "This is movement within panel margins")
                    h.probe(after: 0.03125)
                    XCTAssertNil(c.content.acknowledgment)
                    XCTAssertFalse(c.capturesPointer)
                }
            }
            h.pointer.x = frame.midX + (path == .exit ? 2 : -6)
            h.probe(after: 0.0625)
            XCTAssertTrue(c.capturesPointer)
            var expected: [PetActivityLogEvent] = [.pointerCueStarted(.waving)]
            let deadline = releases.last.addingTimeInterval(2)
            if path == .exit {
                let wave = try XCTUnwrap(c.content.acknowledgment, "A genuine exit clears the burst and permits a fresh Wave")
                XCTAssertEqual(wave.row, .waving)
                XCTAssertEqual(wave.startedAt, h.time)
                expected.append(.pointerCueNotStarted(.jumping, .pointerLeft))
                expected.append(.pointerCueStarted(.waving))
                h.time = deadline
                h.probe()
            } else {
                XCTAssertNil(c.content.acknowledgment, "\(path): the click burst suppresses hover at the opaque rest pixel")
                h.time = deadline.addingTimeInterval(-0.125)
                h.probe()
                XCTAssertNil(c.content.acknowledgment, "\(path): no early Jump or additional Wave")
                XCTAssertEqual(log.log.entries.map(\.event), expected)
                h.time = deadline
                h.probe()
                let jump = try XCTUnwrap(c.content.acknowledgment, "\(path): the deferred Jump must survive the return")
                XCTAssertEqual(jump.row, .jumping)
                XCTAssertEqual(jump.startedAt, deadline)
                XCTAssertFalse(c.capturesPointer, "The rest-only pixel is transparent while Jump plays")
                expected.append(.pointerCueStarted(.jumping))
                h.time = cueEnd(jump)
                h.tickCue()
            }
            h.tickCue(after: 1.5)
            h.probe()
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertEqual(log.log.entries.map(\.event), expected, "\(path): no duplicate or queued cue")
        }
    }

    @MainActor
    func testMouseReturningAfterStallWavesOnlyIfDeferredJumpIsTooLate() async throws {
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for lateness in [0.0, 0.5, 0.625] {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            let frame = try XCTUnwrap(c.surfaceFrame)
            let releases = try expireWaveAfterOpaqueArmClicks(c, h, frame: frame, clickCounts: [1, 2])
            XCTAssertEqual(log.log.entries.map(\.event), [.pointerCueStarted(.waving)])
            let arrival = CGPoint(x: frame.midX - 6, y: frame.midY)
            let local = CGPoint(x: arrival.x - frame.minX, y: arrival.y - frame.minY)
            let sheet = try XCTUnwrap(c.content.sheet)
            for row in [PetAnimationState.idle, .waving, .jumping] {
                let mask = try XCTUnwrap(FloatingPetOpacityMask.make(sheet: sheet, state: row))
                XCTAssertEqual(mask.contains(local, in: frame.size), row == .idle)
            }
            let surface = try XCTUnwrap(h.surfaces.first)
            let transitions = surface.captureChanges.count
            let firstProbeAfterStall = releases.last.addingTimeInterval(2 + lateness)
            h.time = firstProbeAfterStall
            // First sample since the stall: directly from the now-empty arm
            // pixel to opaque rest. No intervening exit canceled the jump.
            h.pointer = arrival
            h.probe()
            let expected: PetAnimationState = lateness > 0.5 ? .waving : .jumping
            let cue = try XCTUnwrap(c.content.acknowledgment, "Expected \(expected) at \(lateness) s past the deadline")
            XCTAssertEqual(cue.row, expected)
            XCTAssertEqual(cue.startedAt, firstProbeAfterStall)
            XCTAssertEqual(Array(surface.captureChanges.dropFirst(transitions)), [true, false],
                           "Opaque rest captures; the actual cue's transparent pixel passes through")
            XCTAssertFalse(c.capturesPointer)
            let expectedEvents: [PetActivityLogEvent] = [.pointerCueStarted(.waving), .pointerCueStarted(expected)]
            XCTAssertEqual(log.log.entries.map(\.event), expectedEvents)

            h.time = cueEnd(cue)
            h.tickCue()
            for _ in 0..<3 { h.probe(after: FloatingPetClock.probeNearInterval) }
            XCTAssertTrue(c.capturesPointer)
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertEqual(log.log.entries.map(\.event), expectedEvents, "No deferred Jump or hover replays")
        }
    }

    @MainActor
    func testMouseFourthClickAfterWaveExpiryReachesOopsOnlyWithoutRealExit() async throws {
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for reallyExits in [false, true] {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            let frame = try XCTUnwrap(c.surfaceFrame)
            let releases = try expireWaveAfterOpaqueArmClicks(c, h, frame: frame, clickCounts: [1, 2, 1])
            var expected: [PetActivityLogEvent] = [.pointerCueStarted(.waving)]
            let target: CGFloat
            if reallyExits {
                h.pointer.x = frame.midX + 18
                XCTAssertTrue(frame.contains(h.pointer))
                h.probe(after: 0.0625)
                XCTAssertFalse(c.capturesPointer, "The pointer moved more than 3 pt into a transparent part of the panel")
                target = 2 // remains opaque when the new entry starts Wave
            } else {
                target = -6 // opaque only in rest
            }
            h.pointer.x = frame.midX + target
            h.probe(after: 0.0625)
            XCTAssertTrue(c.capturesPointer)
            if reallyExits {
                XCTAssertEqual(c.content.acknowledgment?.row, .waving, "A new entry after a genuine exit waves")
                XCTAssertEqual(c.content.acknowledgment?.startedAt, h.time)
                expected.append(.pointerCueNotStarted(.jumping, .pointerLeft))
                expected.append(.pointerCueStarted(.waving))
            } else {
                for offset: CGFloat in [-5, -7, -6] {
                    h.pointer.x = frame.midX + offset
                    h.probe(after: 0.03125)
                    XCTAssertTrue(c.capturesPointer, "Jitter inside the rest-only band stays on the opaque rest sprite")
                    XCTAssertNil(c.content.acknowledgment, "No extra Wave during the click sequence")
                }
            }
            try click(c, h, xOffset: target, clickCount: 1)
            XCTAssertLessThan(h.time.timeIntervalSince(releases.first), 2)
            XCTAssertFalse(c.isDragging)
            if reallyExits {
                XCTAssertNil(c.interactionCue, "A fourth click across a real exit cannot reuse the previous three")
            } else {
                XCTAssertEqual(c.interactionCue?.row, .failed, "All four clicks count when the pointer never left")
                expected.append(.oopsStarted)
            }
            h.time = releases.last.addingTimeInterval(2)
            h.probe()
            h.tickCue(after: 3)
            h.probe()
            XCTAssertEqual(log.log.entries.map(\.event), expected, "No replay of the held-back Jump")
            XCTAssertNil(c.savedPlacement)
        }
    }

    @MainActor
    func testMouseRealExitAndOffPetPrimaryPressClearBothSequencesAndPendingJumpAfterCaptureReleased() async throws {
        enum Interruption: CaseIterable { case realExit, primaryPressOffSprite }
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for interruption in Interruption.allCases {
            for thenWait in [true, false] {
                let h = FloatingPetC1Harness()
                h.statusOverride = .idle
                h.doubleClickInterval = 0.625
                let log = PetActivityLogStore()
                let c = h.coordinator(pets, activityLog: log)
                defer { c.shutdown() }
                c.setEnabled(true)
                try await waitUntil { c.isShowing }
                let frame = try XCTUnwrap(c.surfaceFrame)
                h.pointer = CGPoint(x: frame.midX + 2, y: frame.midY)
                h.probe()
                let wave = try XCTUnwrap(c.content.acknowledgment)
                XCTAssertEqual(wave.row, .waving)
                h.probe(after: 0.875)
                // In this fixture x=+12 is opaque only for Wave. The second release
                // defers Jump; the third starts a new pair and leaves an Oops one click away.
                for count in [1, 2, 1] { try click(c, h, xOffset: 12, clickCount: count) }
                let thirdRelease = h.time
                XCTAssertEqual(c.content.acknowledgment, wave)
                XCTAssertTrue(c.capturesPointer)
                h.time = cueEnd(wave)
                h.tickCue()
                XCTAssertNil(c.content.acknowledgment)
                XCTAssertFalse(c.capturesPointer, "The row change released capture before any input interruption")
                switch interruption {
                case .realExit:
                    h.pointer.x = frame.minX + 4
                    XCTAssertTrue(frame.contains(h.pointer))
                    h.probe(after: 0.125)
                case .primaryPressOffSprite:
                    // No movement at all: the primary-button probe must see
                    // the off-sprite press even though capture is already off.
                    h.buttonDown = true
                    h.probe(after: 0.125)
                    h.buttonDown = false
                }
                XCTAssertFalse(c.capturesPointer)
                XCTAssertFalse(c.isDragging)
                if thenWait {
                    h.time = thirdRelease.addingTimeInterval(2)
                    h.probe()
                    XCTAssertNil(c.content.acknowledgment, "\(interruption): pending Jump cannot replay")
                    XCTAssertEqual(log.log.entries.map(\.event),
                                   [.pointerCueStarted(.waving), .pointerCueNotStarted(.jumping, .pointerLeft)])
                } else {
                    try click(c, h, xOffset: 2, clickCount: 2)
                    XCTAssertLessThan(h.time.timeIntervalSince(thirdRelease), 0.625)
                    XCTAssertNil(c.interactionCue, "\(interruption): prior Oops clicks were cleared")
                    XCTAssertFalse(log.log.entries.contains { $0.event == .pointerCueStarted(.jumping) },
                                   "\(interruption): native count 2 alone does not pair across an interruption")
                    for _ in 0..<2 { try click(c, h, xOffset: 2, clickCount: 1) }
                    XCTAssertNil(c.interactionCue, "\(interruption): three new clicks are not enough")
                    try click(c, h, xOffset: 2, clickCount: 1)
                    finishDisplayedPointerCycle(c, h)
                    XCTAssertEqual(c.interactionCue?.row, .failed, "\(interruption): four new clicks still produce Oops")
                }
            }
        }
    }

    @MainActor
    func testMouseDeferredJumpDropsOnHoldPickupMissedReleaseOrLateProbe() async throws {
        enum Interruption: CaseIterable { case hold, pickup, missedRelease, late }
        let pets = try await pets(library(pointerRows: true))
        defer { pets.shutdown() }
        for interruption in Interruption.allCases {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            h.doubleClickInterval = 0.25
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            try waitForRestEdgeAfterImmediateWave(c, h)
            for count in [1, 2] { try click(c, h, xOffset: -6, clickCount: count) }
            let secondRelease = h.time
            h.probe(after: 0.375)
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertTrue(c.capturesPointer, "\(interruption): the waiting Jump preserves the opaque rest row")
            if interruption != .late {
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer, clickCount: 1))
                if interruption == .hold { h.probe(after: 0.625) }
                if interruption == .pickup {
                    h.pointer.x -= 8
                    c.floatingPetDragMoved(to: h.pointer)
                    XCTAssertTrue(c.content.isCarried)
                }
                h.buttonDown = false
                if interruption == .missedRelease { h.probe() }
                else { c.floatingPetDragEnded(at: h.pointer) }
                XCTAssertFalse(c.isDragging)
            }
            h.time = secondRelease.addingTimeInterval(interruption == .late ? 2.625 : 2)
            h.probe()
            XCTAssertNil(c.content.acknowledgment, "\(interruption): no queued Jump")
            h.probe(after: 0.125)
            var expected: [PetActivityLogEvent] = [.pointerCueStarted(.waving)]
            if interruption == .pickup { expected.append(.pointerCueNotStarted(.jumping, .pointer)) }
            XCTAssertEqual(log.log.entries.map(\.event), expected)
        }
    }

    @MainActor
    func testMouseSafetyGatesDiscardWaveAndJumpRatherThanQueuingThem() async throws {
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for gate in ["Reduce Motion", "occlusion", "health"] {
            let h = FloatingPetC1Harness()
            h.statusOverride = gate == "health" ? .waiting : .idle
            h.statusOverrideIsHealth = gate == "health"
            h.reducesMotion = gate == "Reduce Motion"
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            c.content.isOccluded = gate == "occlusion"
            try await drain()
            try click(c, h)
            try click(c, h)
            XCTAssertNil(c.content.acknowledgment, gate)
            h.reducesMotion = false
            h.statusOverride = .idle
            h.statusOverrideIsHealth = false
            c.content.isOccluded = false
            h.reduceMotionChanges.send(())
            h.activityChanges.send(())
            try await drain()
            h.probe(after: 2)
            XCTAssertNil(c.content.acknowledgment, "\(gate): a stationary pointer cannot replay blocked gestures")
            XCTAssertTrue(h.activeCueDeadlines.isEmpty)
            XCTAssertFalse(log.log.entries.contains { $0.origin == .pointer }, gate)
        }
    }

    @MainActor
    func testMouseFollowIsOptInAndRoundTripsOnlyItsOwnBoolean() async throws {
        let pets = try await pets(library())
        defer { pets.shutdown() }
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let key = "floatingPetFollowsCursor.v1"
        for value: Any? in [nil, "true", 1, 1.0, Data([1]), false] {
            h.defaults.values[key] = value
            let c = h.coordinator(pets)
            XCTAssertFalse(c.followsCursor, "\(String(describing: value))")
            XCTAssertTrue(h.defaults.writes.isEmpty, "Loading invalid values does not repair or write defaults")
            c.shutdown()
        }
        h.defaults.values[key] = nil
        let c = h.coordinator(pets)
        defer { c.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let home = try XCTUnwrap(c.surfaceFrame)
        h.pointer = CGPoint(x: home.midX - 240, y: home.midY + 150)
        h.probe(after: 0.125)
        h.pointer.x -= 50
        h.probe(after: 0.125)
        h.probe(after: 0.125)
        XCTAssertEqual(c.surfaceFrame, home, "Mouse movement with default preferences stays stationary")
        h.buttonDown = true
        h.pointer.x -= 50
        h.probe(after: 0.125)
        h.pointer.x -= 50
        h.probe(after: 0.125)
        XCTAssertEqual(c.surfaceFrame, home, "An off-pet drag does not opt in to following")
        h.buttonDown = false
        XCTAssertFalse(c.roams)
        let writes = h.defaults.writes.count
        c.setFollowsCursor(true)
        c.setFollowsCursor(true)
        h.probe(after: 0.125)
        h.probe(after: 0.125)
        XCTAssertEqual(c.surfaceFrame, home, "Opt-in does not pursue a stale target")
        XCTAssertEqual(h.defaults.writes.dropFirst(writes).map(\.key), [key])
        XCTAssertFalse(c.roams)
        c.shutdown()
        let reopened = h.coordinator(pets)
        defer { reopened.shutdown() }
        XCTAssertTrue(reopened.followsCursor)
        XCTAssertFalse(reopened.roams)
        reopened.setFollowsCursor(false)
        XCTAssertEqual(h.defaults.writes.dropFirst(writes).map(\.key), [key, key])
        XCTAssertEqual(h.defaults.values[key] as? Bool, false)
    }

    @MainActor
    func testMouseFollowKeepsPursuingNewSamplesInTwoDimensionsPastEightSeconds() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .running // genuine activity appearance does not require idle or wandering
        let area = CGRect(x: -1200, y: 0, width: 4000, height: 2200)
        h.displays = [.init(id: 1, frame: area, visibleFrame: area)]
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setFollowsCursor(true)
        let home = try XCTUnwrap(c.surfaceFrame)
        let writes = h.defaults.writes.count
        let activity = h.frame
        h.pointer = CGPoint(x: home.midX - 200, y: home.midY + 300)
        h.probe()
        h.pointer = CGPoint(x: area.minX + 100, y: 1700)
        h.probe()
        XCTAssertEqual(c.surfaceFrame, home, "Target acquisition does not teleport")
        let start = h.time
        for step in 1...105 {
            if step == 50 { h.pointer.y = 25 } // switch targets while already in flight
            let before = try XCTUnwrap(c.surfaceFrame)
            h.probe(after: 0.1)
            let after = try XCTUnwrap(c.surfaceFrame)
            XCTAssertLessThan(after.minX, before.minX)
            if step < 50 { XCTAssertGreaterThan(after.minY, before.minY) }
            else { XCTAssertLessThan(after.minY, before.minY, "Pursue the new target rather than the old trajectory") }
            let distance = hypot(after.minX - before.minX, after.minY - before.minY)
            XCTAssertEqual(distance, 6, accuracy: 0.001, "A 0.1 s follow step toward a distant cursor travels about 6 pt")
            XCTAssertTrue(area.contains(after))
            XCTAssertFalse(c.capturesPointer)
        }
        XCTAssertGreaterThan(h.time.timeIntervalSince(start), 8)
        XCTAssertEqual(c.content.state, .runningLeft)
        XCTAssertFalse(c.isRoaming)
        XCTAssertEqual(h.activeMotionTicks.count, 1)
        XCTAssertEqual(h.activeActivityTickCount, 1)
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertNil(c.savedPlacement)
        XCTAssertEqual(h.defaults.writes.count, writes)
        XCTAssertEqual(h.frame, activity)
        XCTAssertTrue(log.log.entries.isEmpty, "Neither samples nor follow steps enter the activity log")
    }

    @MainActor
    func testMouseFollowKeepsChasingThroughOffPetClickAndHeldButtons() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setFollowsCursor(true)
        let home = try XCTUnwrap(c.surfaceFrame)
        let visible = h.displays[0].visibleFrame
        let writes = h.defaults.writes.count

        func safeFrame(_ phase: String) throws -> CGRect {
            let frame = try XCTUnwrap(c.surfaceFrame, phase)
            XCTAssertTrue(visible.contains(frame), phase)
            XCTAssertGreaterThanOrEqual(frame.minX - h.pointer.x, 23.999, phase)
            XCTAssertFalse(c.capturesPointer, phase)
            return frame
        }

        func expectLeftStep(_ phase: String, after seconds: TimeInterval = 0.1, distance: CGFloat = 6) throws {
            let before = try XCTUnwrap(c.surfaceFrame, phase)
            h.probe(after: seconds)
            let after = try safeFrame(phase)
            XCTAssertEqual(before.minX - after.minX, distance, accuracy: 0.001, phase)
            XCTAssertEqual(before.minY, after.minY, phase)
        }

        h.pointer = CGPoint(x: home.minX - 240, y: home.midY)
        h.probe()
        h.pointer.x -= 20
        h.probe()
        try expectLeftStep("Chase is already in progress")

        // Sample both halves of a quick click without moving the pointer.
        h.buttonDown = true
        try expectLeftStep("Quick click: primary held", after: 0.05, distance: 3)
        h.buttonDown = false
        try expectLeftStep("Quick click: primary released", after: 0.05, distance: 3)

        h.buttonDown = true
        try expectLeftStep("Primary press before moving")
        for _ in 0..<2 {
            h.pointer.x -= 15
            try expectLeftStep("Primary still held while dragging off-pet")
        }
        h.buttonDown = false
        try expectLeftStep("Drag release needs no new pointer movement")

        for button in [1, 2] {
            h.setNonPrimaryButton(button, down: true)
            try expectLeftStep("Button \(button) held on its own")
            h.pointer.x -= 12
            try expectLeftStep("Button \(button) still held as the pointer moves")
            h.setNonPrimaryButton(button, down: false)
            try expectLeftStep("Button \(button) release needs no new pointer movement")
        }

        h.buttonDown = true
        for _ in 0..<50 {
            h.probe(after: 0.1)
            _ = try safeFrame("A held press never brings the pet inside its clearance")
        }
        let stopped = try safeFrame("The pet reached its stopping gap while the button was still down")
        XCTAssertEqual(stopped.minX - h.pointer.x, 24, accuracy: 0.001)
        XCTAssertTrue(h.surfaces[0].captureChanges.isEmpty)
        XCTAssertFalse(c.isDragging)
        XCTAssertNil(c.savedPlacement)
        XCTAssertEqual(h.defaults.writes.count, writes)
    }

    @MainActor
    func testMouseFollowNeverCapturesOffPetPrimaryDragAcrossSprite() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setFollowsCursor(true)
        let home = try XCTUnwrap(c.surfaceFrame)
        let writes = h.defaults.writes.count
        h.pointer = CGPoint(x: home.minX - 200, y: home.midY)
        h.probe()
        h.pointer.x -= 20
        h.probe()
        h.probe(after: 0.1)
        let chasing = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(home.minX - chasing.minX, 6, accuracy: 0.001)

        h.buttonDown = true
        h.probe(after: 0.1)
        XCTAssertFalse(c.floatingPetDragBegan(at: h.pointer), "Reject a stale delivered press outside the pet")
        let outside = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(chasing.minX - outside.minX, 6, accuracy: 0.001)
        h.pointer.x = outside.minX - 60
        h.probe(after: 0.1)
        let approach = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(outside.minX - approach.minX, 6, accuracy: 0.001)

        // The middle strip of the sparse fixture is opaque in both Run and Idle.
        let spriteOffsets: [CGFloat] = [-4, 0, 4]
        for dx in spriteOffsets {
            h.pointer = CGPoint(x: approach.midX + dx, y: approach.midY)
            h.probe(after: 0.1)
            XCTAssertEqual(c.surfaceFrame, approach, "Even a click-through hover pauses following")
            XCTAssertFalse(c.capturesPointer, "Crossing the sprite cannot take over an already-held external press")
            XCTAssertFalse(c.isDragging)
        }

        h.pointer = CGPoint(x: approach.midX, y: approach.maxY + 160)
        h.probe(after: 0.1)
        h.probe(after: 0.1)
        XCTAssertEqual(c.surfaceFrame, approach, "Leaving the sprite establishes a new baseline, not a queued chase")
        h.pointer.y += 15
        h.probe(after: 0.1)
        XCTAssertEqual(c.surfaceFrame, approach, "Fresh motion starts a new chase without snapping")
        h.probe(after: 0.1)
        let resumed = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(resumed.minY - approach.minY, 6, accuracy: 0.001, "Follow can resume during the same held press")
        h.buttonDown = false
        h.probe(after: 0.1)
        let released = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(released.minY - resumed.minY, 6, accuracy: 0.001)
        XCTAssertTrue(h.surfaces[0].captureChanges.isEmpty, "The surface never became the event target")
        XCTAssertFalse(c.isDragging)
        XCTAssertNil(c.savedPlacement)
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertEqual(h.defaults.writes.count, writes)
        XCTAssertTrue(log.log.entries.isEmpty)
    }

    @MainActor
    func testExternalNonPrimaryDragOverSpriteBlocksRoamWithoutCapturingOrWaving() async throws {
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for button in [1, 2] {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let c = h.coordinator(pets)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            c.setRoams(true)
            try await startWalking(c, h)
            let frame = try XCTUnwrap(c.surfaceFrame)
            let center = CGPoint(x: frame.midX, y: frame.midY)
            let outside = CGPoint(x: frame.minX - 100, y: frame.midY)
            let surface = try XCTUnwrap(h.surfaces.first)
            let interaction = try XCTUnwrap(c.content.interaction)
            let writes = h.defaults.writes.count

            h.pointer = outside
            h.setNonPrimaryButton(button, down: true)
            h.probe(after: 0.1)
            XCTAssertTrue(c.isRoaming, "Button \(button) down away from the pet does not stop wandering")
            let offsets: [CGFloat] = [-4, 0, 4]
            for dx in offsets {
                h.pointer = CGPoint(x: center.x + dx, y: center.y)
                h.probe(after: 0.1)
                XCTAssertFalse(c.capturesPointer, "External button \(button) over an opaque pixel")
                XCTAssertNil(c.content.acknowledgment, "A held external button must not trigger Wave")
                XCTAssertFalse(c.isRoaming, "Opaque hover must block wandering even without capture")
            }
            h.tickMotion(after: 0.2, interval: FloatingPetClock.roamInterval)
            XCTAssertEqual(c.surfaceFrame, frame)

            h.buttonDown = true
            // Simulate panel routing for a new primary press while the external button is still held.
            if surface.captureChanges.last == true {
                _ = interaction.floatingPetDragBegan(at: h.pointer, clickCount: 1)
            }
            h.probe(after: 0.1)
            XCTAssertFalse(c.isDragging, "The overlapping primary press must not reach the pet")
            XCTAssertTrue(surface.captureChanges.isEmpty)
            h.buttonDown = false

            h.reducesMotion = true
            h.reduceMotionChanges.send(())
            try await drain()
            h.pointer = outside
            h.probe(after: 0.1)
            XCTAssertFalse(c.isRoaming, "Leaving the sprite does not override Reduce Motion")
            h.reducesMotion = false
            h.reduceMotionChanges.send(())
            try await drain()
            XCTAssertTrue(c.isRoaming, "Wandering can resume off-sprite while the external button is still down")
            h.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
            XCTAssertEqual(c.surfaceFrame, frame, "The resumed walk does not catch up")
            h.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
            XCTAssertLessThan(try XCTUnwrap(c.surfaceFrame).minX, frame.minX)

            let beforeRelease = try XCTUnwrap(c.surfaceFrame)
            h.pointer = CGPoint(x: beforeRelease.midX, y: beforeRelease.midY)
            h.probe(after: 0.1)
            XCTAssertTrue(surface.captureChanges.isEmpty)
            XCTAssertNil(c.content.acknowledgment)
            h.setNonPrimaryButton(button, down: false)
            h.probe(after: 0.1)
            XCTAssertEqual(surface.captureChanges, [true], "Without a held button this same opaque pixel captures")
            XCTAssertNil(c.content.acknowledgment, "A stationary release is not a hover entry")
            h.pointer = outside
            h.probe(after: 0.1)
            XCTAssertFalse(c.capturesPointer)
            h.pointer = CGPoint(x: beforeRelease.midX, y: beforeRelease.midY)
            h.probe(after: 0.1)
            XCTAssertEqual(c.content.acknowledgment?.row, .waving, "A fresh button-up hover can wave")
            XCTAssertNil(c.savedPlacement)
            XCTAssertEqual(h.defaults.writes.count, writes)
        }
    }

    @MainActor
    func testExternalNonPrimaryHoverHoldsRunInPlaceAndQueuesCompletionWithoutCapture() async throws {
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for button in [1, 2] {
            let h = FloatingPetC1Harness()
            h.completionReactions = true
            h.statusOverride = .idle
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            c.setFollowsCursor(true)
            c.setRoams(true)
            let home = try XCTUnwrap(c.surfaceFrame)
            let surface = try XCTUnwrap(h.surfaces.first)
            let writes = h.defaults.writes.count
            h.pointer = CGPoint(x: home.minX - 220, y: home.midY)
            h.probe()
            XCTAssertTrue(c.isRoaming)
            XCTAssertTrue(c.playAction(.runningLeft))
            let oldRun = try XCTUnwrap(h.activeMotionTicks[h.motionIntervals.count - 1])
            h.setNonPrimaryButton(button, down: true)
            h.probe(after: 0.1) // The down sample is outside the pet.
            XCTAssertEqual(c.playingAction, .runningLeft)
            h.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
            let running = try XCTUnwrap(c.surfaceFrame)
            XCTAssertLessThan(running.minX, home.minX, "The preview was actually moving before the crossing")

            h.pointer = CGPoint(x: running.midX, y: running.midY)
            let activityBeforeEntry = h.presentationDates.count
            h.probe(after: 0.1)
            XCTAssertEqual(h.presentationDates.count, activityBeforeEntry + 1, "Click-through hover refreshes activity once")
            XCTAssertEqual(c.playingAction, .runningLeft, "The probe must not cut the playing Run")
            XCTAssertFalse(c.capturesPointer)
            let run = try XCTUnwrap(c.content.acknowledgment)
            XCTAssertEqual(run.row, .runningLeft, "A held-button crossing must not Wave")
            XCTAssertFalse(c.isRoaming)
            XCTAssertFalse(c.actionAvailability().isAvailable)
            XCTAssertFalse(c.playAction(.jumping))
            XCTAssertFalse(log.log.entries.contains { $0.event == .manualStopped(.runningLeft, .pointer) })

            let activityWhileHovered = h.presentationDates.count
            h.pointer.x += 2 // Still on the opaque middle of the sparse fixture.
            h.probe(after: 0.1)
            h.probe(after: 0.1)
            XCTAssertEqual(h.presentationDates.count, activityWhileHovered, "Steady hover does not refresh again")
            XCTAssertEqual(c.surfaceFrame, running, "Neither preview, follow, nor roaming moves the hovered pet")
            h.tickMotion(after: 0.125, interval: FloatingPetClock.roamInterval)
            XCTAssertEqual(c.surfaceFrame, running, "A scheduled Run movement tick while hovered must not move")
            XCTAssertEqual(c.content.acknowledgment, run)

            XCTAssertFalse(c.playModelAnimation(.init(animation: .work, detectedAt: h.time, freshness: 6, liveTokens: [])))
            XCTAssertEqual(modelEntries(log).map(\.event), [.modelAnimationSkipped(.work, .pointer)])
            try await publishLive(.subagentCompleted, token: 1, after: 0.1, in: h)
            let observed = try XCTUnwrap(log.log.entries.first { $0.event == .observed(.subagentCompleted) })
            let queued = try XCTUnwrap(log.log.entries.first { $0.event == .reactionQueued(.subagentCompleted, position: 1) })
            XCTAssertEqual(queued.links, [observed.sequence], "Only a genuine completion enters the queue")
            XCTAssertEqual(c.content.acknowledgment, run)
            XCTAssertNil(c.content.resumingCue)

            h.pointer = CGPoint(x: running.minX - 220, y: running.midY)
            let activityBeforeExit = h.presentationDates.count
            h.probe() // The same external button remains held.
            XCTAssertEqual(h.presentationDates.count, activityBeforeExit + 1)
            XCTAssertEqual(c.playingAction, .runningLeft)
            XCTAssertFalse(c.isRoaming)
            h.tickMotion(after: 0.125, interval: FloatingPetClock.roamInterval)
            let resumed = try XCTUnwrap(c.surfaceFrame)
            XCTAssertLessThanOrEqual(resumed.minX, running.minX)
            XCTAssertLessThanOrEqual(running.minX - resumed.minX, 5.00001, "Leaving hover cannot catch up its pause")
            h.time = cueEnd(run).addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            XCTAssertNil(c.playingAction)
            let jump = try XCTUnwrap(c.content.acknowledgment)
            XCTAssertEqual(jump.row, .jumping)
            XCTAssertGreaterThanOrEqual(jump.startedAt, cueEnd(run))
            oldRun()
            XCTAssertEqual(c.surfaceFrame, resumed)
            h.time = cueEnd(jump).addingTimeInterval(0.001)
            h.generatedAt = h.time
            h.tickCue()
            XCTAssertNil(c.content.acknowledgment)
            try await publishLive(.workAdded, token: 2, after: 0.1, in: h)
            XCTAssertNil(c.content.acknowledgment, "A work token is not a finite cue")
            XCTAssertTrue(surface.captureChanges.isEmpty)
            XCTAssertEqual(h.defaults.writes.count, writes)
        }
    }

    @MainActor
    func testPlainHoverCaptureTransitionDoesNotDuplicateActivityRefresh() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setRoams(true)
        let frame = try XCTUnwrap(c.surfaceFrame)
        let surface = try XCTUnwrap(h.surfaces.first)
        let outside = h.pointer
        let beforeEntry = h.presentationDates.count
        h.pointer = CGPoint(x: frame.midX, y: frame.midY)
        h.probe(after: 0.1)
        XCTAssertEqual(surface.captureChanges, [true])
        XCTAssertEqual(c.content.acknowledgment?.row, .waving)
        XCTAssertEqual(h.presentationDates.count, beforeEntry + 3, "One capture refresh plus the Wave's eligibility read and refresh")
        XCTAssertFalse(c.actionAvailability().isAvailable)
        XCTAssertFalse(c.isRoaming)
        let whileHovered = h.presentationDates.count
        h.probe(after: 0.1)
        XCTAssertEqual(h.presentationDates.count, whileHovered)
        h.pointer = outside
        h.probe(after: 0.1)
        XCTAssertEqual(surface.captureChanges, [true, false])
        XCTAssertEqual(h.presentationDates.count, whileHovered + 1, "One capture refresh on exit, not a second hover refresh")
        XCTAssertEqual(c.actionAvailability(), .available)
    }

    @MainActor
    func testPointerProbeSamplesButtonMaskOrPrimaryFallbackExactlyOnceWithFollowOff() async throws {
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for suppliesMask in [true, false] {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let c = h.coordinator(pets, suppliesButtonMask: suppliesMask)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            XCTAssertFalse(c.followsCursor, "Input sampling must be correct with the default opt-out")
            let frame = try XCTUnwrap(c.surfaceFrame)
            let center = CGPoint(x: frame.midX, y: frame.midY)
            let outside = h.pointer
            let surface = try XCTUnwrap(h.surfaces.first)

            func sample(file: StaticString = #filePath, line: UInt = #line) {
                let before = (h.pointerReads, h.buttonMaskReads, h.primaryButtonReads)
                h.probe(after: 0.1)
                XCTAssertEqual(h.pointerReads, before.0 + 1, "One real pointer probe ran", file: file, line: line)
                XCTAssertEqual(h.buttonMaskReads, before.1 + (suppliesMask ? 1 : 0), file: file, line: line)
                XCTAssertEqual(h.primaryButtonReads, before.2 + (suppliesMask ? 0 : 1), file: file, line: line)
            }

            if suppliesMask {
                h.setNonPrimaryButton(2, down: true)
                sample() // Press away from the sprite, then cross onto the opaque center.
                h.pointer = center
                sample()
                XCTAssertFalse(c.capturesPointer, "The sampled other-button bit prevents capture")
                XCTAssertNil(c.content.acknowledgment)
                h.pointer = outside
                sample()
                h.setNonPrimaryButton(2, down: false)
            }
            h.buttonDown = true
            sample()
            h.pointer = center
            sample()
            XCTAssertFalse(c.capturesPointer, "A held primary is honored through either input seam")
            XCTAssertNil(c.content.acknowledgment)
            h.buttonDown = false
            sample()
            XCTAssertEqual(surface.captureChanges, [true], "Releasing primary allows capture at the same opaque pixel")
            XCTAssertEqual(c.surfaceFrame, frame)
        }
    }

    @MainActor
    func testInteractionViewForwardsRightAndOtherPressesAndReleasesButIgnoresUntrackedPrimaryUp() async throws {
        let pets = try await pets(library())
        defer { pets.shutdown() }

        func makeEvent(
            _ type: CGEventType, as expectedType: NSEvent.EventType, button: CGMouseButton, number: Int
        ) throws -> NSEvent {
            // NSEvent.mouseEvent can give synthetic right events button 0.
            let cgEvent = try XCTUnwrap(CGEvent(
                mouseEventSource: nil, mouseType: type,
                mouseCursorPosition: CGPoint(x: -100_000, y: -100_000), mouseButton: button
            ))
            cgEvent.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
            let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
            XCTAssertEqual(event.type, expectedType)
            XCTAssertEqual(event.buttonNumber, number)
            return event
        }

        for number in [1, 4] {
            let isRight = number == 1
            let button: CGMouseButton = isRight ? .right : .center
            let down = try makeEvent(isRight ? .rightMouseDown : .otherMouseDown,
                                     as: isRight ? .rightMouseDown : .otherMouseDown, button: button, number: number)
            let up = try makeEvent(isRight ? .rightMouseUp : .otherMouseUp,
                                   as: isRight ? .rightMouseUp : .otherMouseUp, button: button, number: number)
            let h = centeredPointerHarness()
            let c = h.coordinator(pets)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            c.setRoams(true)
            let view = FloatingPetInteractionView(frame: .zero)
            view.content = c.content
            XCTAssertNil(view.window, "The fixture does not create or order a window")

            // Use the real coordinator as the delegate: its setter is file-private.
            // Recenter only the fake display, not the real cursor. The event's own
            // location is outside the sprite, so using it instead would reject the press.
            let cursor = NSEvent.mouseLocation
            let area = CGRect(x: cursor.x - 500, y: cursor.y - 400, width: 1000, height: 800)
            h.displays = [.init(id: 1, frame: area, visibleFrame: area)]
            h.pointer = cursor
            c.setSize(.extraLarge)
            h.probe()
            let frame = try XCTUnwrap(c.surfaceFrame)
            XCTAssertTrue(frame.contains(NSEvent.mouseLocation))
            XCTAssertFalse(frame.contains(down.locationInWindow))
            XCTAssertTrue(c.capturesPointer, "The screen cursor is over the opaque sprite")

            h.setNonPrimaryButton(number, down: true)
            if isRight { view.rightMouseDown(with: down) }
            else { view.otherMouseDown(with: down) }
            h.pointer.x -= 250
            h.probe(after: 0.1)
            XCTAssertFalse(c.capturesPointer)
            XCTAssertFalse(c.isDragging, "Button \(number) is not forwarded as primary")
            XCTAssertFalse(c.isRoaming, "Only the held bit \(number) can keep the screen-coordinate press owned after leaving")

            h.setNonPrimaryButton(number, down: false)
            if isRight { view.rightMouseUp(with: up) }
            else { view.otherMouseUp(with: up) }
            XCTAssertTrue(c.isRoaming, "The button \(number) up callback clears ownership before another probe")

            // Give an erroneous mouse-up something observable to end, without
            // ever starting tracking on this view.
            let primaryUp = try makeEvent(.leftMouseUp, as: .leftMouseUp, button: .left, number: 0)
            let interaction = try XCTUnwrap(c.content.interaction)
            h.buttonDown = true
            XCTAssertTrue(interaction.floatingPetDragBegan(at: cursor, clickCount: 1))
            view.mouseUp(with: primaryUp)
            XCTAssertTrue(c.isDragging, "An untracked primary mouse-up is not forwarded")
        }
    }

    @MainActor
    func testPetOwnedNonPrimaryPressPausesMotionUntilHandlerOrProbeSeesRelease() async throws {
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for button in [1, 2] {
            for releaseByHandler in [false, true] {
                let h = centeredPointerHarness()
                let c = h.coordinator(pets)
                defer { c.shutdown() }
                c.setEnabled(true)
                try await waitUntil { c.isShowing }
                c.setFollowsCursor(true)
                c.setRoams(true)
                let home = try XCTUnwrap(c.surfaceFrame)
                let interaction = try XCTUnwrap(c.content.interaction)
                let writes = h.defaults.writes.count
                XCTAssertTrue(c.capturesPointer, "The initial pointer is on an opaque pixel")
                XCTAssertNil(c.content.acknowledgment)
                h.setNonPrimaryButton(button, down: true)
                interaction.floatingPetButtonPressed(button, at: h.pointer)

                h.pointer.x = home.minX - 200
                for _ in 0..<3 {
                    h.pointer.x -= 20
                    h.probe(after: 0.1)
                    XCTAssertFalse(c.capturesPointer)
                    XCTAssertFalse(c.isRoaming, "Button \(button) originated on the pet and is still down")
                    XCTAssertEqual(c.surfaceFrame, home, "Fresh off-pet motion cannot restart following yet")
                }
                h.tickMotion(after: 0.2, interval: FloatingPetClock.roamInterval)
                XCTAssertEqual(c.surfaceFrame, home)

                // Overlap an external other-button hold with a pet-owned secondary release.
                if button == 1 && releaseByHandler {
                    h.setNonPrimaryButton(2, down: true)
                    h.probe(after: 0.1)
                    XCTAssertFalse(c.isRoaming)
                }
                h.setNonPrimaryButton(button, down: false)
                if releaseByHandler {
                    interaction.floatingPetButtonReleased(button)
                    XCTAssertTrue(c.isRoaming, "The actual mouse-up delegate releases the blocker before any probe")
                } else {
                    XCTAssertFalse(c.isRoaming, "Without a mouse-up callback the mask has not yet been sampled")
                    h.probe(after: 0.1)
                    XCTAssertTrue(c.isRoaming, "A probe clears a missed mouse-up")
                }
                try assertFreshLeftFollow(c, h, from: home)
                XCTAssertFalse(c.isRoaming, "Following takes over once fresh motion starts a chase")
                XCTAssertNil(c.content.acknowledgment)
                XCTAssertEqual(h.defaults.writes.count, writes)
            }
        }
    }

    @MainActor
    func testOtherButtonDeliveredUnderStaleCaptureOnTransparentPixelIsNotPetOwned() async throws {
        let pets = try await pets(library(sparse: true))
        let h = centeredPointerHarness()
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setFollowsCursor(true)
        let home = try XCTUnwrap(c.surfaceFrame)
        let surface = try XCTUnwrap(h.surfaces.first)
        let interaction = try XCTUnwrap(c.content.interaction)
        let writes = h.defaults.writes.count
        XCTAssertEqual(surface.captureChanges, [true])
        h.pointer = CGPoint(x: home.minX + 1, y: home.minY + 1)
        h.setNonPrimaryButton(2, down: true)
        interaction.floatingPetButtonPressed(2, at: h.pointer) // No intervening probe: capture is stale.
        XCTAssertEqual(surface.captureChanges, [true, false])
        XCTAssertFalse(c.isDragging)
        h.pointer = CGPoint(x: home.minX - 220, y: home.midY)
        try assertFreshLeftFollow(c, h, from: home)
        XCTAssertEqual(surface.captureChanges, [true, false], "The still-held button neither owns nor recaptures the pet")
        XCTAssertEqual(h.defaults.writes.count, writes)
    }

    @MainActor
    func testPetButtonOwnershipIsForgottenOnHideAndLateInputCannotActAfterShutdown() async throws {
        let pets = try await pets(library(sparse: true))
        let h = centeredPointerHarness()
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setFollowsCursor(true)
        c.setRoams(true)
        let home = try XCTUnwrap(c.surfaceFrame)
        let interaction = try XCTUnwrap(c.content.interaction)
        XCTAssertTrue(c.capturesPointer)
        h.setNonPrimaryButton(1, down: true)
        interaction.floatingPetButtonPressed(1, at: h.pointer)
        h.pointer.x = home.minX - 200
        h.probe(after: 0.1)
        XCTAssertFalse(c.isRoaming)

        c.setEnabled(false)
        assertHidden(c, h)
        let hiddenReads = h.pointerReads
        h.deliverOldMotionTicks()
        XCTAssertEqual(h.pointerReads, hiddenReads)
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        XCTAssertTrue(c.isRoaming, "Reopening forgets the old pet-owned press even if still physically down")
        try assertFreshLeftFollow(c, h, from: home)

        let reopened = try XCTUnwrap(c.surfaceFrame)
        h.pointer = CGPoint(x: reopened.midX, y: reopened.midY)
        h.probe(after: 0.1)
        XCTAssertFalse(c.capturesPointer, "The pre-hide button is now external")
        h.setNonPrimaryButton(1, down: false)
        h.probe(after: 0.1)
        XCTAssertTrue(c.capturesPointer)
        h.setNonPrimaryButton(2, down: true)
        interaction.floatingPetButtonPressed(2, at: h.pointer)
        h.pointer.x -= 220
        h.probe(after: 0.1)
        XCTAssertFalse(c.isRoaming)

        c.shutdown()
        assertHidden(c, h)
        let reads = h.pointerReads
        let writes = h.defaults.writes.count
        interaction.floatingPetButtonReleased(2)
        interaction.floatingPetButtonPressed(2, at: CGPoint(x: reopened.midX, y: reopened.midY))
        h.deliverOldMotionTicks()
        c.setEnabled(true)
        assertHidden(c, h)
        XCTAssertEqual(h.pointerReads, reads)
        XCTAssertEqual(h.defaults.writes.count, writes)
    }

    @MainActor
    func testCancelledPetPrimaryDragKeepsMotionPausedUntilTheHeldPressEnds() async throws {
        enum Change: CaseIterable { case display, size, resetPosition }
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for change in Change.allCases {
            let h = centeredPointerHarness()
            let c = h.coordinator(pets)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            c.setFollowsCursor(true)
            c.setRoams(true)
            let interaction = try XCTUnwrap(c.content.interaction)
            XCTAssertTrue(c.capturesPointer)
            h.buttonDown = true
            XCTAssertTrue(interaction.floatingPetDragBegan(at: h.pointer, clickCount: 1))
            h.pointer.x -= 40
            interaction.floatingPetDragMoved(to: h.pointer)
            XCTAssertTrue(c.content.isCarried)

            switch change {
            case .display:
                h.displays = [FloatingPetC1Harness.display(1, x: -100)]
                h.screenChanged()
                try await waitUntil { !c.isDragging }
            case .size: c.setSize(.small)
            case .resetPosition: c.resetPosition()
            }
            XCTAssertFalse(c.isDragging, "\(change) cancelled the drag, not the physical press")
            let cancelled = try XCTUnwrap(c.surfaceFrame)
            let writes = h.defaults.writes.count
            h.pointer = CGPoint(x: cancelled.minX - 180, y: cancelled.midY)
            for _ in 0..<3 {
                h.pointer.x -= 20
                h.probe(after: 0.1)
                XCTAssertFalse(c.capturesPointer)
                XCTAssertFalse(c.isRoaming, "\(change): the original press is still down")
                XCTAssertEqual(c.surfaceFrame, cancelled, "\(change): fresh motion still must not start a chase")
            }
            h.buttonDown = false
            if change == .size {
                interaction.floatingPetDragEnded(at: h.pointer)
                XCTAssertTrue(c.isRoaming, "The mouse-up handler also releases an already-cancelled press")
            } else {
                h.probe(after: 0.1)
                XCTAssertTrue(c.isRoaming, "A missed release ends the original press at the next probe")
            }
            try assertFreshLeftFollow(c, h, from: cancelled)
            XCTAssertEqual(h.defaults.writes.count, writes, "\(change): release cannot save the cancelled drag")
        }
    }

    @MainActor
    private func centeredPointerHarness() -> FloatingPetC1Harness {
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        h.defaults.values[FloatingPetPreference.placementKey] = ["displayID": 1, "anchorX": 0.5, "anchorY": 0.5]
        h.pointer = CGPoint(x: 500, y: 400) // First probe lands on the sparse sprite's opaque center without an entry.
        return h
    }

    @MainActor
    private func assertFreshLeftFollow(
        _ c: FloatingPetCoordinator, _ h: FloatingPetC1Harness, from frame: CGRect,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        h.probe(after: 0.1)
        h.probe(after: 0.1)
        XCTAssertEqual(c.surfaceFrame, frame, "A still pointer does not resume a stale chase", file: file, line: line)
        h.pointer.x -= 20
        h.probe(after: 0.1)
        XCTAssertEqual(c.surfaceFrame, frame, "Fresh target acquisition does not snap", file: file, line: line)
        h.probe(after: 0.1)
        let followed = try XCTUnwrap(c.surfaceFrame, file: file, line: line)
        XCTAssertEqual(frame.minX - followed.minX, 6, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(followed.minY, frame.minY, file: file, line: line)
    }

    @MainActor
    func testMouseFollowStaysOnCurrentDisplayStopsAtVisibleEdgeAndLeavesSafeClearance() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let full = CGRect(x: -1000, y: 0, width: 1000, height: 800)
        let visible = CGRect(x: -1000, y: 0, width: 900, height: 800)
        h.displays = [.init(id: 1, frame: full, visibleFrame: visible), FloatingPetC1Harness.display(2, x: 0)]
        h.pointer = CGPoint(x: -200, y: 100)
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setFollowsCursor(true)
        let home = try XCTUnwrap(c.surfaceFrame)
        h.probe()
        for x in [80.0, 130, 300] {
            h.pointer.x = x
            h.probe(after: 0.125)
        }
        XCTAssertEqual(c.surfaceFrame, home, "A pointer on display 2 cannot relocate or move the pet on display 1")
        h.pointer = CGPoint(x: -240, y: home.midY)
        h.probe()
        h.pointer.x = -1 // on the same display but outside its visible area
        h.probe()
        for _ in 0..<20 { h.probe(after: 0.125) }
        let edge = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(edge.maxX, visible.maxX, accuracy: 0.001)
        XCTAssertTrue(visible.contains(edge))
        XCTAssertEqual(c.content.state, .idle, "No running row while pressed against the edge")
        let framesAtEdge = h.surfaces[0].frames.count
        h.probe(after: 1)
        XCTAssertEqual(h.surfaces[0].frames.count, framesAtEdge)

        h.pointer = CGPoint(x: -450, y: edge.midY)
        for _ in 0..<50 {
            h.probe(after: 0.125)
            XCTAssertFalse(try XCTUnwrap(c.surfaceFrame).contains(h.pointer))
            XCTAssertFalse(c.capturesPointer, "Follow alone must not capture an unrelated click")
        }
        let resting = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(resting.minX - h.pointer.x, 24, accuracy: 0.02)
        h.buttonDown = true
        h.probe()
        XCTAssertFalse(c.capturesPointer)
        XCTAssertFalse(c.floatingPetDragBegan(at: h.pointer), "Even if a stale press is delivered, do not consume it")
        XCTAssertEqual(c.surfaceFrame, resting)
        XCTAssertEqual(h.surfaces.count, 1)
        XCTAssertNil(c.savedPlacement)
        XCTAssertFalse(h.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
    }

    @MainActor
    func testMouseFollowPausesAndRequiresNewMovementAfterGuardsClear() async throws {
        enum Gate: CaseIterable { case press, reduceMotion, occlusion, hoverCue, drag, health }
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for gate in Gate.allCases {
            let h = FloatingPetC1Harness()
            h.statusOverride = .idle
            let c = h.coordinator(pets)
            defer { c.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            c.setFollowsCursor(true)
            let start = try XCTUnwrap(c.surfaceFrame)
            h.probe()
            h.pointer = CGPoint(x: start.midX - 360, y: start.midY + 200)
            h.probe()
            h.probe(after: 0.125)
            let moving = try XCTUnwrap(c.surfaceFrame)
            XCTAssertNotEqual(moving, start, "\(gate): chase must have started")
            switch gate {
            case .press:
                h.pointer = CGPoint(x: moving.midX, y: moving.midY)
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer))
                XCTAssertTrue(c.capturesPointer)
                XCTAssertFalse(c.content.isCarried)
            case .reduceMotion: h.reducesMotion = true; h.reduceMotionChanges.send(())
            case .occlusion: c.content.isOccluded = true
            case .hoverCue:
                h.pointer = CGPoint(x: moving.midX, y: moving.midY)
                h.probe()
                XCTAssertEqual(c.content.acknowledgment?.row, .waving)
            case .drag:
                h.pointer = CGPoint(x: moving.midX, y: moving.midY)
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer))
                h.pointer.x -= 8
                c.floatingPetDragMoved(to: h.pointer)
                XCTAssertTrue(c.content.isCarried)
            case .health: h.statusOverride = .waiting; h.statusOverrideIsHealth = true; h.activityChanges.send(())
            }
            try await drain()
            let paused = try XCTUnwrap(c.surfaceFrame)
            // Stay on the sprite for an unmoved press; other gates must not queue motion.
            if gate != .press { h.pointer = CGPoint(x: paused.midX - 300, y: paused.midY + 150) }
            h.probe(after: 0.5)
            if gate != .press { h.pointer.x -= 30 }
            h.probe(after: 0.5)
            XCTAssertEqual(c.surfaceFrame, paused, "\(gate)")
            switch gate {
            case .press:
                XCTAssertTrue(c.capturesPointer, "A valid pet press keeps capture until release")
                h.buttonDown = false
                c.floatingPetDragEnded(at: h.pointer)
                XCTAssertFalse(c.isDragging)
                XCTAssertNil(c.savedPlacement, "An unmoved press does not save placement")
                h.pointer = CGPoint(x: paused.midX - 330, y: paused.midY + 150)
            case .reduceMotion: h.reducesMotion = false; h.reduceMotionChanges.send(())
            case .occlusion: c.content.isOccluded = false
            case .hoverCue:
                let wave = try XCTUnwrap(c.content.acknowledgment)
                h.time = cueEnd(wave)
                h.tickCue()
            case .drag:
                h.buttonDown = false
                let end = CGPoint(x: moving.midX - 8, y: moving.midY)
                c.floatingPetDragEnded(at: end)
                XCTAssertFalse(c.isDragging)
                XCTAssertEqual(h.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count, 1,
                               "Only the explicit drag release saves placement")
            case .health: h.statusOverride = .idle; h.statusOverrideIsHealth = false; h.activityChanges.send(())
            }
            try await drain()
            h.probe(after: 2)
            h.probe(after: 2)
            XCTAssertEqual(c.surfaceFrame, paused, "\(gate): no stale sample or queued travel on recovery")
            h.pointer.x -= 40
            h.probe(after: 0.125)
            XCTAssertEqual(c.surfaceFrame, paused, "\(gate): fresh run starts from rest and does not snap")
            h.probe(after: 0.125)
            let resumed = try XCTUnwrap(c.surfaceFrame)
            let distance = hypot(resumed.minX - paused.minX, resumed.minY - paused.minY)
            XCTAssertGreaterThan(distance, 0, "\(gate): fresh mouse movement restarts following")
            XCTAssertLessThanOrEqual(distance, 6.001, "\(gate): no catch-up beyond the 0.1 s step cap")
        }
    }

    @MainActor
    func testMouseFollowSuspensionAndBackwardClockDoNotContinueAnOldChase() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setFollowsCursor(true)
        for gap in [3600.0, -30] {
            let home = try XCTUnwrap(c.surfaceFrame)
            h.pointer = CGPoint(x: home.midX - 280, y: home.midY + 260)
            h.probe()
            h.pointer.x -= 40
            h.probe(after: 0.125)
            h.probe(after: 0.125)
            let beforeGap = try XCTUnwrap(c.surfaceFrame)
            XCTAssertNotEqual(beforeGap, home)
            h.probe(after: gap)
            let afterGap = try XCTUnwrap(c.surfaceFrame)
            XCTAssertLessThanOrEqual(hypot(afterGap.minX - beforeGap.minX, afterGap.minY - beforeGap.minY), 6.001,
                                     "A delayed tick must never apply elapsed backlog")
            if gap < 0 { XCTAssertEqual(afterGap, beforeGap, "Negative delta must not move the pet") }
            h.probe(after: 0.125)
            XCTAssertEqual(c.surfaceFrame, afterGap, "\(gap): a stationary cursor must not resume a stale chase")
            c.setFollowsCursor(false)
            c.setFollowsCursor(true)
        }
    }

    @MainActor
    func testMouseFollowHandoffDoesNotSnapAndOldProbesCannotActAfterDisableOrShutdown() async throws {
        let pets = try await pets(library(sparse: true))
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setRoams(true)
        try await startWalking(c, h)
        let wandering = try XCTUnwrap(c.surfaceFrame)
        c.setFollowsCursor(true)
        h.probe()
        h.pointer = CGPoint(x: wandering.midX - 390, y: wandering.midY + 250)
        h.probe(after: 0.125)
        XCTAssertEqual(c.surfaceFrame, wandering, "Arbitration retains the actual roaming offset")
        XCTAssertFalse(c.isRoaming)
        h.probe(after: 0.125)
        let following = try XCTUnwrap(c.surfaceFrame)
        XCTAssertNotEqual(following, wandering)
        c.setRoams(false)
        XCTAssertTrue(c.followsCursor)
        XCTAssertEqual(c.surfaceFrame, following, "Turning roaming off does not snap a following pet home")
        h.probe(after: 0.125)
        let later = try XCTUnwrap(c.surfaceFrame)
        XCTAssertNotEqual(later, following)
        c.setFollowsCursor(false)
        let off = try XCTUnwrap(c.surfaceFrame)
        XCTAssertEqual(off, later, "Turning following off keeps the transient position")
        h.probe(after: 1)
        XCTAssertEqual(c.surfaceFrame, off)
        XCTAssertEqual(c.content.state, .idle)
        c.setFollowsCursor(true)
        let oldProbeIDs = h.activeMotionTicks.keys
        let oldProbes = oldProbeIDs.compactMap { h.activeMotionTicks[$0] }
        c.setEnabled(false)
        assertHidden(c, h)
        let readsWhileHidden = h.pointerReads
        h.deliverOldMotionTicks()
        XCTAssertEqual(h.pointerReads, readsWhileHidden)
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let reopened = c.surfaceFrame
        XCTAssertNotEqual(reopened, off, "Transient follow position must not survive panel removal")
        let readsAfterReopen = h.pointerReads
        h.pointer.x -= 50
        h.time = h.time.addingTimeInterval(0.125)
        oldProbes.forEach { $0() }
        XCTAssertEqual(h.pointerReads, readsAfterReopen, "A canceled probe from the old surface must not read input on the new one")
        XCTAssertEqual(c.surfaceFrame, reopened)
        c.shutdown()
        assertHidden(c, h)
        let readsAfterShutdown = h.pointerReads
        let writes = h.defaults.writes.count
        h.deliverOldTicks()
        h.deliverOldMotionTicks()
        c.setFollowsCursor(false)
        XCTAssertEqual(h.pointerReads, readsAfterShutdown)
        XCTAssertEqual(h.defaults.writes.count, writes)
        XCTAssertFalse(h.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
    }

    @MainActor
    func testMouseFollowRebasesOnDisplayChangesWithoutChasingAnUnavailableDisplay() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.statusOverride = .idle
        h.displays = [FloatingPetC1Harness.display(1, x: 0), FloatingPetC1Harness.display(2, x: -1000)]
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setFollowsCursor(true)
        h.probe()
        h.pointer = CGPoint(x: 450, y: 300)
        h.probe(after: 0.125)
        let home = c.surfaceFrame
        h.probe(after: 0.125)
        XCTAssertNotEqual(c.surfaceFrame, home)
        h.displays.removeFirst()
        h.mainID = 2
        h.screenChanged()
        try await waitUntil { (c.surfaceFrame?.maxX ?? 1) <= 0 }
        let relocated = try XCTUnwrap(c.surfaceFrame)
        h.probe(after: 10)
        XCTAssertEqual(c.surfaceFrame, relocated, "The old run cannot move the pet on the replacement display")
        h.pointer = CGPoint(x: -500, y: 400)
        h.probe()
        h.probe(after: 0.125)
        XCTAssertEqual(c.surfaceFrame, relocated, "First pointer sample on the replacement display is a baseline")
        h.pointer.y += 15
        h.probe()
        h.probe(after: 0.125)
        let recovered = try XCTUnwrap(c.surfaceFrame)
        let step = hypot(recovered.minX - relocated.minX, recovered.minY - relocated.minY)
        XCTAssertGreaterThan(step, 0)
        XCTAssertLessThanOrEqual(step, 6.001)
        XCTAssertTrue(h.displays[0].visibleFrame.contains(recovered))
        XCTAssertNil(c.savedPlacement)
        XCTAssertFalse(h.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
    }

    func testGraffitiMappingsNeverProduceAttentionForWaveOrAnyCurrentCueAndFocusIsUnchanged() {
        XCTAssertEqual(PetCueMark.forPreview(.waving), .greeting)
        XCTAssertEqual(PetCueMark.forGesture(.waving), .greeting)
        for map in [PetCueMark.forReaction, PetCueMark.forPreview, PetCueMark.forGesture] {
            XCTAssertEqual(map(.jumping), .celebrate)
            for row in PetAnimationState.allCases { XCTAssertNotEqual(map(row), .attention) }
        }
        for row in [PetAnimationState.idle, .runningLeft, .runningRight] {
            XCTAssertNil(PetCueMark.forPreview(row))
            XCTAssertNil(PetCueMark.forGesture(row))
        }
        XCTAssertEqual(PetCueMark.forReaction(.running), .work)
        XCTAssertEqual(PetCueMark.forReaction(.review), .review)
        XCTAssertEqual(PetCueMark.forReaction(.waiting), .wait)
        XCTAssertEqual(PetCueMark.forPreview(.failed), .oops)
        XCTAssertFalse(PetCueMark.celebrate.accessibilityDescription.contains("completion"))
        let focus = PetExpressionOverlay(id: 1, expression: .focus, expiresAt: FloatingPetC1Harness.epoch)
        XCTAssertEqual(focus.symbolName, "scope")
        XCTAssertFalse(focus.bobs)
    }

    private func cueEnd(_ cue: PetVisualAcknowledgment) -> Date {
        cue.startedAt.addingTimeInterval(cue.duration)
    }

    @MainActor
    private func finishDisplayedPointerCycle(_ c: FloatingPetCoordinator, _ h: FloatingPetC1Harness) {
        guard let cue = c.content.acknowledgment, [.waving, .jumping].contains(cue.row),
              cue.state(at: h.time) != nil else { return }
        let period = cue.row == .waving ? 0.7 : 0.84
        let elapsed = h.time.timeIntervalSince(cue.startedAt)
        let boundary = min(cue.duration, max(1, ceil(elapsed / period)) * period)
        h.time = cue.startedAt.addingTimeInterval(boundary + 0.001)
        h.generatedAt = h.time
        h.tickCue()
    }

    @MainActor
    func testOopsGraffitiRealClicksScheduleAndExpiryPreservePanelSpriteAndTransparentSides() async throws {
        for size in FloatingPetSize.allCases {
            let pets = try await pets(library(sparse: true))
            let h = FloatingPetC1Harness()
            h.frame = .empty
            // A negative-origin display with exactly enough room for the pet.
            let area = CGRect(x: -500, y: -300, width: size.points.width, height: size.points.height)
            h.displays = [.init(id: 1, frame: area, visibleFrame: area)]
            let c = h.coordinator(pets)
            defer { c.shutdown(); pets.shutdown() }
            c.setSize(size)
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            let frame = try XCTUnwrap(c.surfaceFrame)
            let sheet = try XCTUnwrap(c.content.sheet)
            let writes = h.defaults.writes.count
            let surfaceFrames = h.surfaces[0].frames
            for _ in 0..<4 { try click(c, h) }
            finishDisplayedPointerCycle(c, h)
            let cue = try XCTUnwrap(c.content.acknowledgment)
            XCTAssertEqual(cue.row, .failed)
            let dates = FloatingPetGraffitiLayer.dates(
                cue: cue, mark: c.content.cueMark, resuming: c.content.resumingCue,
                resumingMark: c.content.resumingMark
            )
            let end = cueEnd(cue)
            XCTAssertEqual(dates.first, cue.startedAt)
            XCTAssertEqual(dates.last, end)
            XCTAssertEqual(dates.count, 6)
            for (date, offset) in zip(dates.dropLast(), [0.0, 0.6, 1.2, 1.8, 2.4]) {
                XCTAssertEqual(date.timeIntervalSince(cue.startedAt), offset, accuracy: 0.000001)
            }
            let registrations = h.tickerIntervals
            XCTAssertEqual(h.activeCueDeadlines, [end], "Swaps do not add coordinator timers")
            XCTAssertNil(FloatingPetGraffitiLayer.visibleCue(
                cue: cue, mark: c.content.cueMark, resuming: nil, resumingMark: nil,
                at: cue.startedAt.addingTimeInterval(-0.001)
            ))
            for offset in [0.0, 0.6, 1.2, 1.8, 2.4, cue.duration - 0.001] {
                h.time = cue.startedAt.addingTimeInterval(offset)
                let visible = FloatingPetGraffitiLayer.visibleCue(
                    cue: c.content.acknowledgment, mark: c.content.cueMark,
                    resuming: c.content.resumingCue, resumingMark: c.content.resumingMark, at: h.time
                )
                XCTAssertEqual(visible?.cue, cue)
                XCTAssertEqual(visible?.mark, .oops)
                // Both left/right upper/lower transparent regions must remain
                // click-through, independent of the drawing's current phase.
                for x in [frame.minX + frame.width / 4, frame.maxX - frame.width / 4] {
                    for y in [frame.minY + frame.height / 4, frame.maxY - frame.height / 4] {
                        h.pointer = CGPoint(x: x, y: y)
                        h.tickMotion(interval: FloatingPetClock.probeFarInterval)
                        h.tickMotion(interval: FloatingPetClock.probeNearInterval)
                        XCTAssertFalse(c.capturesPointer, "Graffiti must not enlarge the sprite mask")
                    }
                }
                XCTAssertEqual(c.surfaceFrame, frame)
                XCTAssertEqual(c.content.sheet?.image === sheet.image, true)
                XCTAssertEqual(c.content.state, .idle, "Oops is a cue, not factual error status")
                XCTAssertTrue(area.contains(try XCTUnwrap(c.surfaceFrame)))
                XCTAssertNil(c.content.dragMotion)
            }
            h.time = end
            XCTAssertNil(FloatingPetGraffitiLayer.visibleCue(
                cue: c.content.acknowledgment, mark: c.content.cueMark,
                resuming: c.content.resumingCue, resumingMark: c.content.resumingMark, at: h.time
            ), "The mark expires even before the coordinator's deadline callback")
            XCTAssertEqual(h.tickerIntervals, registrations)
            h.tickCue()
            XCTAssertNil(c.content.cueMark)
            XCTAssertTrue(FloatingPetGraffitiLayer.dates(
                cue: c.content.acknowledgment, mark: c.content.cueMark,
                resuming: c.content.resumingCue, resumingMark: c.content.resumingMark
            ).isEmpty)
            XCTAssertEqual(h.surfaces[0].frames, surfaceFrames, "No panel movement or expansion")
            XCTAssertEqual(h.defaults.writes.count, writes)
        }
    }

    func testGraffitiWithoutCuesHasNoScheduleOrVisibleDrawing() {
        XCTAssertTrue(FloatingPetGraffitiLayer.dates(
            cue: nil, mark: .oops, resuming: nil, resumingMark: .work
        ).isEmpty, "Orphan marks cannot keep animation running")
        XCTAssertNil(FloatingPetGraffitiLayer.visibleCue(
            cue: nil, mark: .oops, resuming: nil, resumingMark: .work,
            at: FloatingPetC1Harness.epoch
        ))
    }

    @MainActor
    func testSpontaneousWaveAndJumpWithoutWalkingUseExistingLifeChecksCadenceAndGestureJournal() async throws {
        for frequency in [PetReactionFrequency.moderate, .frequent] {
            let pets = try await pets(library())
            let h = FloatingPetC1Harness()
            h.frame = .empty
            h.frequency = frequency
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            let shown = h.time
            h.tick() // First eligible life check at appearance, not the poll at +5 s.
            let frame = c.surfaceFrame
            let writes = h.defaults.writes.count
            for _ in 0..<36 {
                tickActivity(after: 5, in: h)
                if let row = c.content.acknowledgment?.state(at: h.time), row == .waving || row == .jumping {
                    XCTAssertEqual(c.content.cueMark, PetCueMark.forGesture(row))
                    XCTAssertNotEqual(c.content.cueMark, .attention)
                }
                XCTAssertEqual(h.activeActivityTickCount, 1)
                XCTAssertEqual(h.activeMotionTicks.count, 1, "Only the existing pointer probe, no gesture timer")
                XCTAssertLessThanOrEqual(h.activeCueDeadlines.count, 1)
                XCTAssertFalse(c.isRoaming)
                XCTAssertEqual(c.surfaceFrame, frame)
            }
            let gestures = log.log.entries.filter { $0.origin == .gesture }
            let firstWave = try XCTUnwrap(gestures.first { $0.event == .gestureStarted(.waving) })
            let firstJump = try XCTUnwrap(gestures.first { $0.event == .gestureStarted(.jumping) })
            XCTAssertGreaterThanOrEqual(firstWave.at.timeIntervalSince(shown), 45)
            XCTAssertLessThanOrEqual(firstWave.at.timeIntervalSince(shown), 90)
            XCTAssertGreaterThanOrEqual(firstJump.at.timeIntervalSince(shown), 90)
            for pair in zip(gestures, gestures.dropFirst()) {
                XCTAssertGreaterThanOrEqual(pair.1.at.timeIntervalSince(pair.0.at), 20)
            }
            if frequency == .moderate {
                // The injected gap sampler picks the lower bounds. With the
                // initial life check at t=0, these are feasible 45 s life checks.
                XCTAssertEqual(gestures.map(\.event), [
                    .gestureStarted(.waving), .gestureStarted(.jumping),
                    .gestureStarted(.waving), .gestureStarted(.jumping)
                ], "Both due at 90/180 s: Jump wins a tie, with no double start")
                XCTAssertEqual(gestures.map { $0.at.timeIntervalSince(shown) }, [45, 90, 135, 180])
            }
            XCTAssertFalse(log.log.entries.contains { $0.origin == .copilot || $0.origin == .interaction })
            XCTAssertTrue(h.frame.liveEvents.isEmpty)
            XCTAssertTrue(h.frame.reactions.isEmpty)
            XCTAssertEqual(h.defaults.writes.count, writes)
        }
    }

    @MainActor
    func testSpontaneousGesturesSuppressedBySafetyGatesAndNoCatchUpAfterLongCheckGap() async throws {
        for gate in ["reduceMotion", "occlusion", "hover", "health", "action", "model"] {
            let pets = try await pets(library(sparse: true))
            let h = FloatingPetC1Harness()
            h.frame = .empty
            h.frequency = .moderate
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            for _ in 0..<8 { tickActivity(after: 5, in: h) }
            switch gate {
            case "reduceMotion": h.reducesMotion = true; h.reduceMotionChanges.send(())
            case "occlusion": c.content.isOccluded = true
            case "hover":
                let frame = try XCTUnwrap(c.surfaceFrame)
                h.pointer = CGPoint(x: frame.midX, y: frame.midY)
                h.tickMotion(interval: FloatingPetClock.probeFarInterval)
            case "health": h.statusOverride = .waiting; h.statusOverrideIsHealth = true
            case "action": XCTAssertTrue(c.playAction(.review))
            default:
                XCTAssertTrue(c.playModelAnimation(.init(animation: .review, detectedAt: h.time, freshness: 6, liveTokens: [])))
            }
            try await drain()
            // A late refresh crosses multiple due dates. It may retire a
            // short Actions/model cue but must first restart the life wait.
            tickActivity(after: 1000, in: h)
            XCTAssertFalse(log.log.entries.contains { $0.origin == .gesture }, gate)
            XCTAssertNotEqual(c.content.acknowledgment?.row, .waving, gate)
        }
    }

    @MainActor
    func testOldestDueGestureWinsAfterSuppressionAndSecondWaitsTwentySecondsWithoutBacklog() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.frequency = .frequent
        h.reducesMotion = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        for _ in 0..<20 { tickActivity(after: 5, in: h) }
        XCTAssertFalse(log.log.entries.contains { $0.origin == .gesture })
        h.reducesMotion = false
        h.reduceMotionChanges.send(())
        try await drain()
        for _ in 0..<4 { tickActivity(after: 5, in: h) }
        XCTAssertEqual(log.log.entries.filter { $0.origin == .gesture }.map(\.event), [.gestureStarted(.waving)],
                       "Wave was due longest: no simultaneous Jump or catch-up burst")
        for _ in 0..<4 { tickActivity(after: 5, in: h) }
        let gestures = log.log.entries.filter { $0.origin == .gesture }
        XCTAssertEqual(gestures.map(\.event), [.gestureStarted(.waving), .gestureStarted(.jumping)])
        let first = try XCTUnwrap(gestures.first)
        XCTAssertEqual(gestures.last?.at.timeIntervalSince(first.at), 20)
    }

    @MainActor
    func testFrequentWanderingGesturesOnlyStartAtWalkArrivalWithOneMovementOwner() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.companionExpectations = true
        h.frequency = .frequent
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setRoams(true)
        companionStep(in: h)
        for step in 1...900 {
            companionStep(after: 0.2, in: h)
            if h.activeCueDeadlines.first.map({ $0 <= h.time }) ?? false { h.tickCue() }
            if step.isMultiple(of: 25) { h.tick() }
            XCTAssertLessThanOrEqual(h.activeMotionTicks.count, 2, "Pointer probe and at most one movement owner")
            if let row = c.content.acknowledgment?.state(at: h.time), row == .waving || row == .jumping {
                XCTAssertEqual(c.content.cueMark, PetCueMark.forGesture(row))
                XCTAssertNil(c.roam.locomotion)
            }
        }
        let gestures = log.log.entries.filter { $0.origin == .gesture }
        XCTAssertTrue(gestures.contains { $0.event == .gestureStarted(.waving) })
        XCTAssertTrue(gestures.contains { $0.event == .gestureStarted(.jumping) })
        for gesture in gestures {
            XCTAssertTrue(log.log.entries.contains { $0.event == .walkFinished && $0.at == gesture.at },
                          "Frequent wandering gestures are arrivals, never mid-walk starts")
        }
        XCTAssertTrue(h.frame.liveEvents.isEmpty)
        XCTAssertTrue(h.frame.reactions.isEmpty)
    }

    @MainActor
    func testValidatedModelChoiceActuallyReachesCoordinatorAfterReactionAndIsCancelledOnHealthChange() async throws {
        let cases: [(PetExpressionEvent, PetAgentRole?, PetModelAnimation, PetAnimationState, PetCueMark, TimeInterval?)] = [
            (.workStarted, nil, .work, .running, .work, 15),
            (.subagentActive, .review, .review, .review, .review, 30),
            (.subagentActive, .planTest, .wait, .waiting, .wait, 22),
            (.subagentCompleted, nil, .jump, .jumping, .celebrate, nil)
        ]
        for (kind, role, animation, row, mark, focusLifetime) in cases {
            for cancelBeforeStart in [false, true] {
                let pets = try await pets(library())
                let h = FloatingPetC1Harness()
                h.frame = .empty
                h.completionReactions = true
                let log = PetActivityLogStore()
                let c = h.coordinator(pets, activityLog: log)
                let delays = ManualExpressionDelays()
                var draws: [ClosedRange<Double>] = []
                let defaults = FloatingPetC1Defaults(initialValues: [PresentationPreferences.petExpressionsKey: true])
                let controller = PetExpressionController(
                    inputs: .init(
                        snapshots: h.activityChanges.map { [unowned h] _ in
                            PetExpressionSnapshot(frame: h.frame, generatedAt: h.generatedAt ?? h.time, backfillInProgress: false)
                        }.eraseToAnyPublisher(),
                        completionReactions: { focusLifetime == nil }, surfaceVisible: { [unowned c] in c.isShowing },
                        dragging: { [unowned c] in c.isDragging },
                        statusAllowsAccent: { [unowned h] _ in !h.statusOverrideIsHealth },
                        changes: h.activityChanges.eraseToAnyPublisher()
                    ),
                    floatingContent: c.content,
                    choiceRequester: { query, _ in
                        // A model that picks Focus alone has not specified a row.
                        let text = focusLifetime != nil ? #"{"expression":"focus"}"# : #"{"expression":"none","animation":"jump"}"#
                        return PetExpressionResponse.choice(fromModelText: text, query: query)
                    },
                    animationSink: c, sleeper: { await delays.sleep($0) },
                    defaults: defaults, now: { [unowned h] in h.time }, activityLog: log,
                    random: { range in
                        draws.append(range)
                        return draws.count == 1 ? (focusLifetime ?? 15) : 17
                    }
                )
                defer { controller.shutdown(); delays.wakeAll(); c.shutdown(); pets.shutdown() }
                c.setEnabled(true)
                try await waitUntil { c.isShowing }
                h.activityChanges.send(())
                try await drain()
                if kind == .subagentCompleted {
                    try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
                } else {
                    try await publishWorkBesideCompletion(kind, role: role, in: h)
                }
                try await waitUntil { c.content.resumingCue != nil && !controller.hasRequestInFlight }
                let event = try XCTUnwrap(c.content.acknowledgment)
                let held = try XCTUnwrap(c.content.resumingCue)
                XCTAssertEqual(event.row, .jumping)
                XCTAssertEqual(held.row, row)
                XCTAssertEqual(c.content.resumingMark, mark)
                XCTAssertEqual(held.startedAt, cueEnd(event))
                XCTAssertEqual(held.duration, focusLifetime ?? 3)
                XCTAssertEqual(draws, focusLifetime == nil ? [] : [15...30])
                XCTAssertNil(controller.overlay)
                XCTAssertNil(c.content.expression)
                XCTAssertFalse(log.log.entries.contains { $0.event == .accentShown(.focus) })
                XCTAssertNotNil(c.content.sheet?.frame(row, index: held.frameIndex(at: held.startedAt)))
                let dates = FloatingPetGraffitiLayer.dates(
                    cue: event, mark: c.content.cueMark, resuming: held, resumingMark: c.content.resumingMark
                )
                XCTAssertEqual(dates, [event.startedAt, held.startedAt, held.startedAt, cueEnd(held)],
                               "Held non-Oops poses need only start/end render dates")
                for date in [event.startedAt, held.startedAt.addingTimeInterval(-0.001)] {
                    let visible = FloatingPetGraffitiLayer.visibleCue(
                        cue: event, mark: c.content.cueMark, resuming: held,
                        resumingMark: c.content.resumingMark, at: date
                    )
                    XCTAssertEqual(visible?.cue, event, "A future held pose cannot render early")
                    XCTAssertEqual(visible?.mark, .celebrate)
                }
                let resumed = FloatingPetGraffitiLayer.visibleCue(
                    cue: event, mark: c.content.cueMark, resuming: held,
                    resumingMark: c.content.resumingMark, at: held.startedAt
                )
                XCTAssertEqual(resumed?.cue, held, "Handoff is exact without another activity snapshot")
                XCTAssertEqual(resumed?.mark, mark)
                XCTAssertNil(FloatingPetGraffitiLayer.visibleCue(
                    cue: event, mark: c.content.cueMark, resuming: held,
                    resumingMark: c.content.resumingMark, at: cueEnd(held)
                ))
                let saved = c.surfaceFrame
                if cancelBeforeStart {
                    h.statusOverride = .waiting
                    h.statusOverrideIsHealth = true
                    h.activityChanges.send(())
                    try await drain()
                    XCTAssertNil(c.content.resumingCue)
                    XCTAssertNil(c.content.cueMark)
                    h.statusOverride = nil
                    h.statusOverrideIsHealth = false
                }
                h.time = held.startedAt
                h.generatedAt = h.time
                h.tickCue()
                h.activityChanges.send(())
                try await drain()
                if cancelBeforeStart {
                    XCTAssertNil(c.content.acknowledgment, "A held model pose must never reappear after health recovery")
                    XCTAssertFalse(log.log.entries.contains { $0.event == .modelAnimationStarted(animation) })
                } else {
                    XCTAssertEqual(c.content.acknowledgment, held, "Admissible pose is published by the actual coordinator")
                    XCTAssertEqual(c.content.acknowledgment?.state(at: h.time), row)
                    XCTAssertEqual(c.content.cueMark, mark)
                    XCTAssertEqual(c.content.state, .idle, "A contextual pose does not change the factual row")
                    XCTAssertEqual(modelEntries(log).map(\.event), [.modelAnimationHeld(animation), .modelAnimationStarted(animation)])
                    if let focusLifetime {
                        try await waitUntil { delays.hasWait(focusLifetime) }
                        let overlay = try XCTUnwrap(controller.overlay)
                        XCTAssertEqual(overlay.expression, .focus)
                        XCTAssertEqual(overlay.symbolName, "scope")
                        XCTAssertFalse(overlay.bobs)
                        XCTAssertEqual(c.content.expression, overlay)
                        XCTAssertEqual(overlay.expiresAt, cueEnd(held))
                        XCTAssertEqual(log.log.entries.first { $0.event == .accentShown(.focus) }?.at, held.startedAt)
                        XCTAssertEqual(modelEntries(log).last?.at, held.startedAt)
                        XCTAssertEqual(h.activeCueDeadlines, [overlay.expiresAt])

                        h.time = overlay.expiresAt.addingTimeInterval(-0.125)
                        h.generatedAt = h.time
                        h.tick()
                        XCTAssertEqual(c.content.acknowledgment?.state(at: h.time), row)
                        XCTAssertEqual(c.content.expression, overlay, "Both survived past the old short lifetimes")
                        h.time = overlay.expiresAt
                        h.generatedAt = h.time
                        h.tickCue()
                        XCTAssertNil(c.content.expression, "The coordinator ending the pose clears Focus at the shared deadline")
                        delays.wake(focusLifetime)
                    } else {
                        XCTAssertNil(c.content.expression)
                        h.tickCue(after: 3)
                    }
                    XCTAssertNil(c.content.acknowledgment)
                    XCTAssertNil(c.content.cueMark)
                    XCTAssertNil(c.content.resumingMark)
                    XCTAssertEqual(modelEntries(log).map(\.event), [.modelAnimationHeld(animation), .modelAnimationStarted(animation)],
                                   "All four validated animations end normally without a cancellation")
                }
                XCTAssertNil(c.content.expression)
                XCTAssertNil(controller.overlay)
                XCTAssertEqual(draws.count, focusLifetime == nil ? 0 : 1, "One Focus draw, even across the handoff")
                XCTAssertEqual(c.surfaceFrame, saved)
            }
        }
    }

    @MainActor
    private func observeIdleHeader(
        _ header: inout PetHeaderRhythm, in h: FloatingPetC1Harness, lease: PetAmbientIdleLease,
        frame: PetActivityFrame? = nil,
        random: (ClosedRange<Double>) -> Double = { _ in 9 }
    ) {
        header.observe(
            .init(frame: frame ?? h.frame, generatedAt: h.time, backfillInProgress: h.backfillInProgress),
            factualState: .idle, statusIsHealth: false, completionReactions: h.completionReactions, canAnimate: true,
            now: h.time, minimumReactionDuration: h.minimumReactionDuration, ambientInterval: h.frequency.ambientInterval,
            decorativeSpacing: h.frequency.decorativeSpacing, log: nil, idleLease: lease, random: random
        )
    }

    @MainActor
    func testSharedIdleDefersWhileHeaderPausesAndResumesThenHandsOffAtExactExpiry() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.completionReactions = true
        h.frequency = .frequent
        h.ambientLife = 9
        let lease = PetAmbientIdleLease()
        let desktop = h.coordinator(pets, idleLease: lease)
        var header = PetHeaderRhythm()
        var headerSamples = 0
        func checkHeader(event token: UInt64? = nil) {
            // These refreshes are intentionally independent: accepting the event on both
            // surfaces would also restart the desktop's interval, masking the lease check.
            let frame = token.map {
                PetActivityFrame(sessions: [], ingestionPaused: false,
                                 liveEvents: [.init(kind: .subagentCompleted, at: h.time, token: $0)])
            }
            observeIdleHeader(&header, in: h, lease: lease, frame: frame, random: { _ in headerSamples += 1; return 9 })
        }
        defer { desktop.shutdown(); pets.shutdown() }
        desktop.setEnabled(true)
        try await waitUntil { desktop.isShowing }
        h.tick() // Make the first eligible desktop check at t=0, not the t=5 poll.
        checkHeader()
        for _ in 0..<3 {
            tickActivity(after: 5, in: h)
            checkHeader()
        }
        h.time = h.time.addingTimeInterval(5)
        checkHeader()
        tickActivity(after: 0, in: h)
        let original = try XCTUnwrap(header.displayedCue)
        XCTAssertEqual(original.row, .idle, "The desktop's still Idle frame cannot block the header")
        XCTAssertNil(desktop.content.acknowledgment)
        XCTAssertEqual(h.ambientSamples, 0)

        tickActivity(after: 4.4, in: h)
        checkHeader(event: 1)
        let event = try XCTUnwrap(header.displayedCue)
        let eventEnd = cueEnd(event)
        let paused = try XCTUnwrap(header.resumingCue)
        XCTAssertEqual(event.row, .jumping)
        XCTAssertNil(desktop.content.acknowledgment, "Pausing Idle does not release the header's hold")
        XCTAssertEqual(paused.frameIndex(at: eventEnd), original.frameIndex(at: h.time))
        let shiftedEnd = cueEnd(paused)
        XCTAssertEqual(lease.idleEnd(of: .header, at: h.time), shiftedEnd)
        tickActivity(after: event.duration, in: h)
        checkHeader()
        XCTAssertEqual(header.displayedCue, paused, "The event resumes the same Idle life, not a new random one")
        XCTAssertNil(desktop.content.acknowledgment)
        for date in [cueEnd(original), shiftedEnd.addingTimeInterval(-0.125)] {
            tickActivity(after: date.timeIntervalSince(h.time), in: h)
            checkHeader()
            XCTAssertEqual(header.displayedCue?.state(at: h.time), .idle)
            XCTAssertNil(desktop.content.acknowledgment)
        }
        XCTAssertEqual(h.ambientSamples, 0, "Deferring doesn't draw or stack up Idle cues")
        tickActivity(after: 0.125, in: h)
        XCTAssertEqual(h.time, shiftedEnd)
        XCTAssertNil(header.displayedCue?.state(at: h.time), "No header check is needed to expire its stale hold")
        XCTAssertEqual(desktop.content.acknowledgment?.row, .idle)
        XCTAssertEqual(desktop.content.acknowledgment?.startedAt, shiftedEnd)
        XCTAssertEqual(h.ambientSamples, 1)

        tickActivity(after: 4, in: h)
        checkHeader(event: 2)
        XCTAssertEqual(header.displayedCue?.row, .jumping, "The desktop's hold cannot block a header event")
        XCTAssertEqual(desktop.content.acknowledgment?.state(at: h.time), .idle)
        XCTAssertEqual(headerSamples, 1, "The header resumed the original life without an extra draw")
        desktop.setEnabled(false)
        XCTAssertNil(lease.idleEnd(of: .desktop, at: h.time), "Hide releases before natural expiry")
        h.deliverOldTicks()
        XCTAssertNil(desktop.content.acknowledgment, "Late callbacks from the hidden surface cannot revive Idle")
        XCTAssertEqual(h.ambientSamples, 1)
    }

    @MainActor
    func testSharedIdleInterruptedDesktopCannotResumeOldLifeAfterHeaderAcquires() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.completionReactions = true
        h.frequency = .frequent
        h.ambientLife = 9
        let lease = PetAmbientIdleLease()
        let desktop = h.coordinator(pets, idleLease: lease)
        var header = PetHeaderRhythm()
        defer { desktop.shutdown(); pets.shutdown() }
        desktop.setEnabled(true)
        try await waitUntil { desktop.isShowing }
        h.tick()
        observeIdleHeader(&header, in: h, lease: lease)
        for _ in 0..<4 {
            tickActivity(after: 5, in: h)
            observeIdleHeader(&header, in: h, lease: lease)
        }
        XCTAssertEqual(desktop.content.acknowledgment?.row, .idle)
        XCTAssertNil(header.displayedCue)
        try await publishLive(.subagentCompleted, token: 1, after: 4.4, in: h)
        // Keep the header's snapshot event-free so it stays due throughout the
        // desktop's pause and interruption instead of resetting its own wait.
        observeIdleHeader(&header, in: h, lease: lease, frame: .empty)
        XCTAssertEqual(desktop.content.resumingCue?.row, .idle)
        XCTAssertNil(header.displayedCue, "A paused desktop still reserves Idle")
        let oldCueDeadline = try XCTUnwrap(h.oldTicks.last)
        tickActivity(after: 1, in: h)
        h.reducesMotion = true
        h.reduceMotionChanges.send(())
        try await waitUntil { desktop.content.resumingCue == nil }
        XCTAssertNil(lease.idleEnd(of: .desktop, at: h.time), "Interrupting an event also releases its paused Idle")
        observeIdleHeader(&header, in: h, lease: lease, frame: .empty)
        XCTAssertEqual(header.displayedCue?.state(at: h.time), .idle, "No stale desktop hold may delay the header")

        tickActivity(after: 2, in: h)
        h.reducesMotion = false
        h.reduceMotionChanges.send(())
        try await drain()
        oldCueDeadline()
        tickActivity(after: 1, in: h)
        XCTAssertNil(desktop.content.acknowledgment)
        XCTAssertNil(desktop.content.resumingCue, "Recovery must not replay the previously paused life or event")
        XCTAssertNil(lease.idleEnd(of: .desktop, at: h.time))
        XCTAssertEqual(header.displayedCue?.state(at: h.time), .idle)
        XCTAssertEqual(h.ambientSamples, 1)
        try await publishLive(.subagentCompleted, token: 2, after: 2, in: h)
        XCTAssertEqual(desktop.content.acknowledgment?.row, .jumping,
                       "A header Idle life cannot block a later desktop event")
        XCTAssertEqual(header.displayedCue?.state(at: h.time), .idle)
    }

    @MainActor
    private func startDeferredCompanionIdle(
        _ desktop: FloatingPetCoordinator, in h: FloatingPetC1Harness, lease: PetAmbientIdleLease
    ) async throws -> PetHeaderRhythm {
        h.frame = .empty
        h.completionReactions = true
        h.frequency = .frequent
        h.companionExpectations = true
        h.companionCoin = 0.5
        var header = PetHeaderRhythm()
        desktop.setEnabled(true)
        try await waitUntil { desktop.isShowing }
        observeIdleHeader(&header, in: h, lease: lease)
        for delta in [5.0, 5, 5, 1] {
            tickActivity(after: delta, in: h)
            observeIdleHeader(&header, in: h, lease: lease)
        }
        desktop.setRoams(true)
        companionStep(in: h)
        tickActivity(after: 4, in: h)
        observeIdleHeader(&header, in: h, lease: lease)
        let original = try XCTUnwrap(header.displayedCue)
        XCTAssertEqual(original.row, .idle)
        companionStep(after: 2, in: h)
        XCTAssertNil(desktop.content.acknowledgment)
        XCTAssertEqual(h.companionDrawCount, 1)
        XCTAssertEqual(h.ambientSamples, 0)
        XCTAssertEqual(desktop.roam.phase, .living)
        XCTAssertTrue(desktop.deferredIdleLife)
        return header
    }

    @MainActor
    func testSharedIdleStartsExactlyOneDeferredCompanionLifeAtExpiryOrHeaderDisappearance() async throws {
        let pets = try await pets(library())
        defer { pets.shutdown() }
        for disappears in [false, true] {
            let h = FloatingPetC1Harness()
            let lease = PetAmbientIdleLease()
            let desktop = h.coordinator(pets, idleLease: lease)
            defer { desktop.shutdown() }
            var header = try await startDeferredCompanionIdle(desktop, in: h, lease: lease)
            let draws = h.randomRanges
            tickActivity(after: 2.4, in: h)
            let event = PetLiveEvent(kind: .subagentCompleted, at: h.time, token: 1)
            observeIdleHeader(&header, in: h, lease: lease, frame: .init(
                sessions: [], ingestionPaused: false, liveEvents: [event]
            ))
            let paused = try XCTUnwrap(header.resumingCue)
            let expiry = paused.startedAt.addingTimeInterval(paused.duration)
            for delta in [1.0, 3, expiry.timeIntervalSince(h.time) - 4.125] {
                tickActivity(after: delta, in: h)
                observeIdleHeader(&header, in: h, lease: lease)
                companionStep(in: h)
                XCTAssertNil(desktop.content.acknowledgment)
                XCTAssertTrue(desktop.deferredIdleLife)
                XCTAssertEqual(h.randomRanges, draws, "The blocked opportunity never draws again")
                if disappears { break }
            }
            if disappears {
                header.disappear(now: h.time, log: nil, idleLease: lease)
                XCTAssertNil(header.displayedCue)
                XCTAssertNil(lease.idleEnd(of: .header, at: h.time))
                XCTAssertLessThan(h.time, expiry)
                companionStep(in: h)
            } else {
                companionStep(after: 0.125, in: h)
                XCTAssertEqual(h.time, expiry)
                XCTAssertNil(header.displayedCue?.state(at: h.time), "No refresh required to release the expired hold")
            }
            XCTAssertEqual(desktop.content.acknowledgment?.startedAt, h.time, "No catch-up or extra rest")
            XCTAssertEqual(desktop.content.acknowledgment?.row, .idle)
            XCTAssertFalse(desktop.deferredIdleLife)
            XCTAssertEqual(h.companionDrawCount, 1)
            XCTAssertEqual(h.ambientSamples, 1)
            companionStep(after: 0.125, in: h)
            XCTAssertEqual(h.companionDrawCount, 1)
            XCTAssertEqual(h.ambientSamples, 1)
            desktop.shutdown()
            XCTAssertNil(lease.idleEnd(of: .desktop, at: h.time), "Teardown releases an unexpired idle")
        }
    }

    @MainActor
    func testSharedIdleDropsWaitingCompanionLifeWhenRoamingIsInterrupted() async throws {
        enum Interruption: CaseIterable { case event, action, hidden, reduceMotion, hover, stopsWandering }
        let pets = try await pets(library(sparse: true))
        defer { pets.shutdown() }
        for interruption in Interruption.allCases {
            let h = FloatingPetC1Harness()
            let lease = PetAmbientIdleLease()
            let desktop = h.coordinator(pets, idleLease: lease)
            defer { desktop.shutdown() }
            var header = try await startDeferredCompanionIdle(desktop, in: h, lease: lease)
            switch interruption {
            case .event:
                try await publishLive(.subagentCompleted, token: 1, after: 0.125, in: h)
                XCTAssertEqual(desktop.content.acknowledgment?.row, .jumping)
            case .action:
                XCTAssertTrue(desktop.playAction(.waving))
                XCTAssertEqual(desktop.content.acknowledgment?.row, .waving)
            case .hidden:
                desktop.setEnabled(false)
                XCTAssertFalse(desktop.isShowing)
            case .reduceMotion:
                h.reducesMotion = true
                h.reduceMotionChanges.send(())
            case .hover:
                let frame = try XCTUnwrap(desktop.surfaceFrame)
                h.pointer = CGPoint(x: frame.midX, y: frame.midY)
                h.tickMotion(interval: FloatingPetClock.probeFarInterval)
                XCTAssertTrue(desktop.capturesPointer)
            case .stopsWandering:
                desktop.setRoams(false)
            }
            try await waitUntil { !desktop.isRoaming }
            XCTAssertFalse(desktop.deferredIdleLife, "\(interruption)")
            header.disappear(now: h.time, log: nil, idleLease: lease)
            switch interruption {
            case .event, .action:
                let cue = try XCTUnwrap(desktop.content.acknowledgment)
                h.tickCue(after: cue.duration + 0.001)
            case .hidden:
                desktop.setEnabled(true)
                try await waitUntil { desktop.isShowing }
            case .reduceMotion:
                h.reducesMotion = false
                h.reduceMotionChanges.send(())
            case .hover:
                h.pointer = CGPoint(x: -5000, y: 5000)
                h.tickMotion(interval: FloatingPetClock.probeNearInterval)
                XCTAssertFalse(desktop.capturesPointer)
                let wave = try XCTUnwrap(desktop.content.acknowledgment)
                XCTAssertEqual(wave.row, .waving)
                h.tickCue(after: cueEnd(wave).timeIntervalSince(h.time) + 1.0 / 30)
            case .stopsWandering:
                desktop.setRoams(true)
            }
            try await waitUntil { desktop.isRoaming }
            companionStep(in: h)
            companionStep(after: 5.875, in: h)
            XCTAssertNil(desktop.content.acknowledgment, "\(interruption): no replay before a fresh rest")
            XCTAssertEqual(h.ambientSamples, 0, "\(interruption)")
            XCTAssertEqual(h.companionDrawCount, 1, "\(interruption)")
            companionStep(after: 0.125, in: h)
            XCTAssertEqual(desktop.content.acknowledgment?.startedAt, h.time, "\(interruption): a fresh opportunity works")
            XCTAssertEqual(desktop.content.acknowledgment?.row, .idle, "\(interruption)")
            XCTAssertEqual(h.ambientSamples, 1, "\(interruption)")
            XCTAssertEqual(h.companionDrawCount, 2, "\(interruption)")
        }
    }

    @MainActor
    func testSharedIdleDeferredStartChecksFreshEventAtLeaseExpiryBeforeAnimating() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        let lease = PetAmbientIdleLease()
        let desktop = h.coordinator(pets, idleLease: lease)
        defer { desktop.shutdown(); pets.shutdown() }
        let header = try await startDeferredCompanionIdle(desktop, in: h, lease: lease)
        tickActivity(after: 3, in: h)
        let cue = try XCTUnwrap(header.displayedCue)
        h.time = cue.startedAt.addingTimeInterval(cue.duration)
        h.generatedAt = h.time
        h.frame.liveEvents.append(.init(kind: .subagentCompleted, at: h.time, token: 1))
        h.frame.reactions.append(.init(kind: .subagentCompleted, at: h.time, token: 1))
        // Only the movement tick runs, just as on an ordinary due opportunity.
        h.tickMotion(interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(desktop.content.acknowledgment?.row, .jumping, "The fresh completion wins before the deferred Idle starts")
        XCTAssertEqual(desktop.content.acknowledgment?.startedAt, h.time)
        XCTAssertFalse(desktop.deferredIdleLife)
        XCTAssertEqual(h.ambientSamples, 0, "A fresh verified event must not wait behind new Idle protection")
        XCTAssertEqual(h.companionDrawCount, 1)
    }

    @MainActor
    func testSharedIdleDeferredStartDropsLifeIfCollectorPausesAtLeaseExpiry() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        let lease = PetAmbientIdleLease()
        let desktop = h.coordinator(pets, idleLease: lease)
        defer { desktop.shutdown(); pets.shutdown() }
        let header = try await startDeferredCompanionIdle(desktop, in: h, lease: lease)
        let cue = try XCTUnwrap(header.displayedCue)
        h.time = cue.startedAt.addingTimeInterval(cue.duration)
        h.generatedAt = h.time
        h.frame.ingestionPaused = true
        // The movement tick sees the fresh health snapshot before any activity notification.
        h.tickMotion(interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(desktop.content.state, .failed)
        XCTAssertNil(desktop.content.acknowledgment)
        XCTAssertFalse(desktop.isRoaming)
        XCTAssertFalse(desktop.deferredIdleLife)
        XCTAssertEqual(h.ambientSamples, 0)
        XCTAssertEqual(h.companionDrawCount, 1)
    }

    @MainActor
    func testSharedIdleClockReversalPreservesOnlyUnexpiredTimeIncludingPausedLife() throws {
        let lease = PetAmbientIdleLease()
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.completionReactions = true
        h.frequency = .frequent
        var header = PetHeaderRhythm()
        for _ in 0..<4 {
            observeIdleHeader(&header, in: h, lease: lease)
            h.time = h.time.addingTimeInterval(5)
        }
        observeIdleHeader(&header, in: h, lease: lease)
        let cue = try XCTUnwrap(header.displayedCue)
        h.time = h.time.addingTimeInterval(4.4)
        let event = PetLiveEvent(kind: .subagentCompleted, at: h.time, token: 1)
        observeIdleHeader(&header, in: h, lease: lease, frame: .init(
            sessions: [], ingestionPaused: false, liveEvents: [event]
        ))
        XCTAssertEqual(header.resumingCue?.row, .idle)
        h.time = cue.startedAt.addingTimeInterval(cue.duration)
        XCTAssertFalse(lease.allowsIdle(for: .desktop, at: h.time), "Old expiry does not cut paused life")
        XCTAssertEqual(try XCTUnwrap(lease.idleEnd(of: .header, at: h.time)).timeIntervalSince(h.time),
                       3.36, accuracy: 0.000001)

        h.time = h.time.addingTimeInterval(-100)
        let shiftedEnd = h.time.addingTimeInterval(3.36)
        XCTAssertEqual(lease.idleEnd(of: .header, at: h.time), shiftedEnd)
        XCTAssertFalse(lease.allowsIdle(for: .desktop, at: shiftedEnd.addingTimeInterval(-0.125)))
        XCTAssertTrue(lease.allowsIdle(for: .desktop, at: shiftedEnd))
        h.time = shiftedEnd.addingTimeInterval(-1)
        XCTAssertNil(lease.idleEnd(of: .header, at: h.time), "A reached deadline cannot be crossed backwards")
        XCTAssertTrue(lease.allowsIdle(for: .desktop, at: h.time))
    }

    @MainActor
    func testSharedIdleBoundsStaleReportFromBeforeClockReversal() {
        let lease = PetAmbientIdleLease()
        var rhythm = PetVisualRhythm()
        var now = FloatingPetC1Harness.epoch
        rhythm.observeAmbient(interval: 20, factualState: .idle, canAnimate: true, now: now, startsOnInterval: false)
        XCTAssertTrue(rhythm.startAmbientLife(now: now, random: { _ in 9 }))
        lease.update(.header, rhythm: rhythm, at: now)
        now = now.addingTimeInterval(-100)
        // Re-report the old rhythm before its owner notices the jump.
        lease.update(.header, rhythm: rhythm, at: now)
        // A 30-second minimum rounded up for a 1.03-second Review row
        // yields the longest supported rounded duration (30.9 s).
        let cap = now.addingTimeInterval(40.9)
        XCTAssertEqual(lease.idleEnd(of: .header, at: now), cap, "At most one full Idle life and one event pause")
        XCTAssertFalse(lease.allowsIdle(for: .desktop, at: cap.addingTimeInterval(-0.125)))
        XCTAssertTrue(lease.allowsIdle(for: .desktop, at: cap))
    }

    @MainActor
    func testActivityLogRealHeaderDesktopAndAccentShareOnlyTheActualObservation() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.minimumReactionDuration = PetReactionDuration.standard
        let log = PetActivityLogStore()
        let desktop = h.coordinator(pets, activityLog: log)
        let requests = HeaderActivityExpressionRequests()
        let defaults = FloatingPetC1Defaults(initialValues: [PresentationPreferences.petExpressionsKey: true])
        let expressions = PetExpressionController(
            inputs: .init(
                snapshots: h.activityChanges.map { [unowned h] _ in
                    PetExpressionSnapshot(frame: h.frame, generatedAt: h.generatedAt ?? h.time,
                                          backfillInProgress: h.backfillInProgress)
                }.eraseToAnyPublisher(),
                completionReactions: { [unowned h] in h.completionReactions },
                surfaceVisible: { [unowned desktop] in desktop.isShowing },
                dragging: { [unowned desktop] in desktop.isDragging },
                statusAllowsAccent: { [unowned h] date in
                    let state = PetActivityResolver.resolve(
                        frame: h.frame, generatedAt: h.generatedAt, pollIntervalSeconds: h.pollInterval, now: date
                    ).state
                    return state != .waiting && state != .failed
                },
                changes: h.activityChanges.eraseToAnyPublisher()
            ),
            floatingContent: desktop.content,
            requester: { event, _ in await requests.request(event) },
            defaults: defaults, now: { [unowned h] in h.time }, activityLog: log
        )
        defer { expressions.shutdown(); desktop.shutdown(); pets.shutdown() }
        desktop.setEnabled(true)
        try await waitUntil { desktop.isShowing }
        var header = PetHeaderRhythm()
        let baseline = PetExpressionSnapshot(
            frame: h.frame, generatedAt: h.time, backfillInProgress: false
        )
        let work = PetActivityResolver.resolve(frame: h.frame, generatedAt: h.time, pollIntervalSeconds: 5, now: h.time)
        header.observe(
            baseline, factualState: .running, statusIsHealth: false, completionReactions: false, canAnimate: false,
            now: h.time, ambientInterval: nil, decorativeSpacing: 15, log: log,
            random: { _ in XCTFail("A baseline cannot sample resting life"); return 9 }, presentation: work
        )
        h.activityChanges.send(())
        try await drain()
        let shown: PetActivityLogEvent = .poseShown(.running, .sessionLog)
        XCTAssertEqual(log.log.entries.map(\.event), [shown, shown])
        XCTAssertEqual(log.log.entries.map(\.surface), [.desktop, .header])
        XCTAssertTrue(log.log.entries.allSatisfy { $0.links.isEmpty && $0.unlinkedSources == 0 })
        XCTAssertEqual(requests.calls.count, 0)
        try await publishLive(.workStarted, token: 1, after: 1, in: h)
        let live = PetExpressionSnapshot(frame: h.frame, generatedAt: h.time, backfillInProgress: false)
        let tickRegistrations = h.tickerIntervals
        let motionRegistrations = h.motionIntervals
        header.observe(
            live, factualState: .running, statusIsHealth: false, completionReactions: false, canAnimate: true,
            now: h.time, ambientInterval: nil, decorativeSpacing: 15, log: log,
            random: { _ in XCTFail("An activity cue cannot invent resting life"); return 9 }, presentation: work
        )
        try await drain()
        let observations = log.log.entries.filter { $0.stage == .observed }
        XCTAssertEqual(observations.count, 1)
        let observation = try XCTUnwrap(observations.first)
        XCTAssertEqual(observation.event, .observed(.workStarted))
        XCTAssertEqual(observation.surface, .watcher)
        for surface in [PetActivityLogSurface.header, .desktop, .shared] {
            let entries = log.log.entries.filter { $0.surface == surface }
            let expected: [PetActivityLogEvent] = surface == .shared
                ? [.accentRequested(.workStarted), .accentAnswered(.accent(.focus)), .accentShown(.focus)]
                : [shown, .reactionNotUsed(.continuousActivity)]
            XCTAssertEqual(entries.map(\.event), expected, "\(surface)")
            XCTAssertTrue(entries.filter { $0.event != shown }.allSatisfy {
                $0.sequence > observation.sequence && $0.links == [observation.sequence] && $0.unlinkedSources == 0
            }, "Async consumers link to the observation already recorded, without imposing consumer order")
        }
        XCTAssertNil(header.displayedCue)
        let desktopCue = desktop.content.acknowledgment
        XCTAssertNil(desktopCue)
        XCTAssertEqual(desktop.content.state, .running)
        XCTAssertEqual(expressions.overlay?.expression, .focus)
        XCTAssertEqual(requests.calls, [.workStarted])
        let saved = log.log.entries
        header.disappear(now: h.time.addingTimeInterval(0.5), log: log)
        let hidden = try XCTUnwrap(log.log.entries.last)
        XCTAssertEqual(log.log.entries, saved + [hidden])
        XCTAssertEqual(hidden.event, .poseEnded(.running, .hidden))
        XCTAssertEqual(hidden.surface, .header)
        XCTAssertEqual(hidden.at, h.time.addingTimeInterval(0.5))
        XCTAssertTrue(hidden.links.isEmpty)
        for _ in 0..<20 {
            header.observe(
                live, factualState: .running, statusIsHealth: false, completionReactions: false, canAnimate: false,
                now: h.time.addingTimeInterval(0.6), ambientInterval: nil, decorativeSpacing: 15, log: log,
                presentation: work, visible: false
            )
        }
        try await drain()
        XCTAssertEqual(log.log.entries, saved + [hidden])
        XCTAssertNil(header.displayedCue)
        XCTAssertTrue(header.rhythm.reports.isEmpty, "The real header seam drains its reports")
        XCTAssertEqual(desktop.content.acknowledgment, desktopCue, "Header disappearance cannot stop the desktop")
        XCTAssertEqual(expressions.overlay?.expression, .focus)
        XCTAssertEqual(requests.calls.count, 1)
        XCTAssertEqual(h.tickerIntervals, tickRegistrations)
        XCTAssertEqual(h.motionIntervals, motionRegistrations)
        XCTAssertEqual(h.frame, live.frame)
    }

    @MainActor
    func testActivityLogRealHeaderDisappearanceClearsPausedRestAndActiveCueExactlyOnce() throws {
        let log = PetActivityLogStore()
        var header = PetHeaderRhythm()
        var draws = 0
        let origin = FloatingPetC1Harness.epoch
        let empty = PetActivityFrame(sessions: [], ingestionPaused: false)
        for seconds in [0.0, 5, 10, 15, 20] {
            let now = origin.addingTimeInterval(seconds)
            header.observe(
                .init(frame: empty, generatedAt: now, backfillInProgress: false), factualState: .idle, statusIsHealth: false,
                completionReactions: false, canAnimate: true, now: now,
                ambientInterval: 20, decorativeSpacing: 15, log: log,
                random: { _ in draws += 1; return 9 }
            )
        }
        XCTAssertEqual(log.log.entries.map(\.event), [.restingStarted(seconds: 9)])
        let at = origin.addingTimeInterval(24.4)
        let event = PetLiveEvent(kind: .subagentCompleted, at: at, token: 1)
        log.observeLiveEvents([event])
        let observation = try XCTUnwrap(log.log.entries.last)
        let snapshot = PetExpressionSnapshot(
            frame: .init(sessions: [], ingestionPaused: false, liveEvents: [event]),
            generatedAt: at, backfillInProgress: false
        )
        header.observe(
            snapshot, factualState: .idle, statusIsHealth: false, completionReactions: true, canAnimate: true,
            now: at, ambientInterval: 20, decorativeSpacing: 15, log: log,
            random: { _ in draws += 1; return 9 }
        )
        XCTAssertEqual(header.displayedCue?.row, .jumping)
        XCTAssertNotNil(header.resumingCue)
        XCTAssertEqual(log.log.entries.last?.event, .restingPaused)
        header.disappear(now: at.addingTimeInterval(1), log: log)
        XCTAssertEqual(log.log.entries.suffix(2).map(\.event), [
            .reactionStopped(.hidden), .restingStopped(.hidden)
        ])
        XCTAssertEqual(log.log.entries.suffix(2).map(\.links), [[observation.sequence], []])
        XCTAssertTrue(log.log.entries.suffix(2).allSatisfy { $0.surface == .header && $0.unlinkedSources == 0 })
        let saved = log.log.entries
        header.disappear(now: at.addingTimeInterval(1), log: log)
        header.observe(
            snapshot, factualState: .running, statusIsHealth: false, completionReactions: false, canAnimate: false,
            now: at.addingTimeInterval(2), ambientInterval: 20, decorativeSpacing: 15, log: log
        )
        XCTAssertEqual(log.log.entries, saved)
        XCTAssertNil(header.displayedCue)
        XCTAssertNil(header.resumingCue)
        XCTAssertNil(header.rhythm.nextDeadline(after: at.addingTimeInterval(2)))
        XCTAssertEqual(draws, 1)
    }

    @MainActor
    func testActivityLogWalkDragRoamOffAndRelocationGiveOneExactReason() async throws {
        let cases: [(String, PetActivityLogEvent)] = [
            ("drag", .walkPaused(.pointer)),
            ("roam-off", .walkStopped(.settingChanged)),
            ("relocation", .walkStopped(.placementChanged))
        ]
        for (gate, expected) in cases {
            let pets = try await pets(library())
            let h = FloatingPetC1Harness()
            h.frame = .empty
            h.companionExpectations = true
            h.frequency = .frequent
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            c.setRoams(true)
            try await startCompanionWalk(c, h)
            let activity = h.frame
            let ticks = h.tickerIntervals
            let motionTicks = h.motionIntervals
            let writes = h.defaults.writes.count
            let oldMovement = try XCTUnwrap(h.activeMotionTicks.first {
                h.motionIntervals[$0.key] == FloatingPetClock.roamInterval
            }?.value)
            switch gate {
            case "drag":
                let frame = try XCTUnwrap(c.surfaceFrame)
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: CGPoint(x: frame.midX, y: frame.midY)))
            case "roam-off": c.setRoams(false)
            default: c.setSize(.large)
            }
            try await drain()
            XCTAssertEqual(log.log.entries.map(\.event), [.walkStarted, expected], gate)
            let settled = c.surfaceFrame
            for _ in 0..<3 { oldMovement(); h.tick(); h.activityChanges.send(()) }
            try await drain()
            XCTAssertEqual(log.log.entries.map(\.event), [.walkStarted, expected], "No repeat reason for \(gate)")
            XCTAssertEqual(c.surfaceFrame, settled, "No stale-tick movement at the unchanged policy time")
            XCTAssertEqual(h.frame, activity, "A walk gate cannot fabricate Copilot categories")
            XCTAssertTrue(log.log.entries.allSatisfy {
                $0.origin == .walk && $0.surface == .desktop && $0.links.isEmpty && $0.unlinkedSources == 0
            })
            XCTAssertEqual(h.tickerIntervals, ticks)
            XCTAssertEqual(h.motionIntervals, motionTicks)
            XCTAssertEqual(h.defaults.writes.count, writes + (gate == "drag" ? 0 : 1))
            XCTAssertTrue(h.activeCueDeadlines.isEmpty)
        }
    }

    @MainActor
    func testActivityLogManualDragRoamOffAndStartingStatusCancelExactlyOnce() async throws {
        let cases: [(String, PetActivityLogReason)] = [
            ("drag", .pointer), ("roam-off", .settingChanged), ("starting", .statusRow)
        ]
        for (gate, reason) in cases {
            let pets = try await pets(library())
            let h = FloatingPetC1Harness()
            h.frame = .empty
            h.companionExpectations = true
            h.frequency = .frequent
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            c.setRoams(true)
            XCTAssertTrue(c.playAction(.review))
            let frame = try XCTUnwrap(c.surfaceFrame)
            let activity = h.frame
            let oldEnd = try XCTUnwrap(h.oldTicks.last)
            let ticks = h.tickerIntervals
            let motionTicks = h.motionIntervals
            switch gate {
            case "drag":
                h.pointer = CGPoint(x: frame.midX, y: frame.midY)
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer))
                XCTAssertEqual(c.playingAction, .review)
                h.pointer.x -= 8
                c.floatingPetDragMoved(to: h.pointer)
                XCTAssertTrue(c.content.isCarried)
            case "roam-off": c.setRoams(false)
            default:
                h.generatedAt = nil // The genuine starting-health resolver path.
                h.activityChanges.send(())
            }
            try await drain()
            let expected: [PetActivityLogEvent] = [.manualStarted(.review), .manualStopped(.review, reason)]
            XCTAssertEqual(log.log.entries.map(\.event), expected, gate)
            XCTAssertNil(c.playingAction)
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertEqual(c.content.state, gate == "starting" ? .waiting : .idle)
            for _ in 0..<3 { oldEnd(); h.tick(); h.activityChanges.send(()) }
            try await drain()
            XCTAssertEqual(log.log.entries.map(\.event), expected, "Cancelled end callbacks cannot fabricate a finish")
            XCTAssertEqual(c.surfaceFrame, gate == "drag" ? frame.offsetBy(dx: -8, dy: 0) : frame)
            XCTAssertEqual(h.frame, activity)
            XCTAssertTrue(log.log.entries.allSatisfy {
                $0.origin == .manual && $0.links.isEmpty && $0.unlinkedSources == 0
            })
            XCTAssertEqual(h.tickerIntervals, ticks)
            XCTAssertEqual(h.motionIntervals, motionTicks)
            XCTAssertTrue(h.activeCueDeadlines.isEmpty)
        }
    }

    @MainActor
    func testActivityLogRefusedActionsReportBusyPointerStatusAndFullQueueWithoutSideEffects() async throws {
        let cases: [(String, PetActivityLogReason)] = [
            ("busy", .busy), ("pointer", .pointer),
            ("starting", .statusRow), ("full queue", .queueFull)
        ]
        // `.unsupported` cannot be reached with valid app input: every
        // PetAnimationState is an Actions row 0...8 and both atlas versions
        // contain those rows. Do not fabricate an invalid enum/sheet here.
        for (gate, reason) in cases {
            let pets = try await pets(
                library(), transport: gate == "busy" ? FloatingPetC1HeldTransport.self : FloatingPetC1BlockedTransport.self
            )
            let h = FloatingPetC1Harness()
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer {
                if gate == "busy" { FloatingPetC1HeldTransport.fail() }
                c.shutdown()
                pets.shutdown()
            }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            switch gate {
            case "busy":
                pets.urlText = "https://petdex.dev/pets/synthetic-pet"
                pets.lookUp() // Intercepted by the existing in-process held URLProtocol.
                try await waitUntil { FloatingPetC1HeldTransport.isHolding && pets.isBusy }
            case "pointer":
                let frame = try XCTUnwrap(c.surfaceFrame)
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: CGPoint(x: frame.midX, y: frame.midY)))
            case "starting":
                h.generatedAt = nil
                h.activityChanges.send(())
            default:
                h.completionReactions = true
                h.time = h.time.addingTimeInterval(1)
                try await publishCompletionBurst(1...51, in: h)
                XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.count, 50)
            }
            try await drain()
            let previous = log.log.entries
            let cue = c.content.acknowledgment
            let frame = c.surfaceFrame
            let activity = h.frame
            let ticks = h.tickerIntervals
            let motionTicks = h.motionIntervals
            let defaults = h.defaults.values as NSDictionary
            XCTAssertFalse(c.playAction(.review), gate)
            let refusal = try XCTUnwrap(log.log.entries.last)
            XCTAssertEqual(refusal.event, .manualNotStarted(.review, reason))
            XCTAssertEqual(refusal.surface, .desktop)
            XCTAssertTrue(refusal.links.isEmpty, "A refused manual press must not attach to a nearby Copilot cue")
            XCTAssertEqual(refusal.unlinkedSources, 0)
            for _ in 0..<20 { _ = c.actionAvailability(); h.tick() }
            h.activityChanges.send(())
            try await drain()
            XCTAssertEqual(log.log.entries, previous + [refusal], "One press, one refusal, no repeated polling log")
            XCTAssertNil(c.playingAction)
            XCTAssertEqual(c.content.acknowledgment, cue)
            XCTAssertEqual(c.surfaceFrame, frame)
            XCTAssertEqual(h.frame, activity)
            XCTAssertEqual(h.tickerIntervals, ticks)
            XCTAssertEqual(h.motionIntervals, motionTicks)
            XCTAssertEqual(h.defaults.values as NSDictionary, defaults)
            XCTAssertEqual(log.log.entries.filter { $0.stage == .observed }.count, gate == "full queue" ? 51 : 0)
        }
    }

    @MainActor
    func testActivityLogManualStartRefusalFinishAndEarlyCancelHaveNoPerTickRows() async throws {
        let store = try await library()
        let pets = try await pets(store)
        let h = FloatingPetC1Harness()
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        XCTAssertFalse(c.playAction(.review))
        XCTAssertEqual(log.log.entries.map(\.event), [.manualNotStarted(.review, .hidden)])
        XCTAssertTrue(h.activeTicks.isEmpty)
        XCTAssertTrue(h.activeMotionTicks.isEmpty)
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let archive = await store.snapshot
        log.clearEntries()
        XCTAssertTrue(c.playAction(.review))
        XCTAssertEqual(c.content.acknowledgment?.row, .review)
        h.time = h.time.addingTimeInterval(0.125)
        let requested = h.time
        XCTAssertTrue(c.playAction(.jumping))
        let pending = try XCTUnwrap(c.animationSchedule(at: h.time)?.pending.first)
        XCTAssertEqual(pending.row, .jumping)
        XCTAssertEqual(pending.queuedAt, requested)
        XCTAssertEqual(pending.expiresAt, requested.addingTimeInterval(60))
        let registrations = h.tickerIntervals.count
        let writes = h.defaults.writes.count
        let before = log.log.entries
        for _ in 0..<100 { h.tick(); h.tickMotion(interval: FloatingPetClock.probeFarInterval) }
        XCTAssertEqual(log.log.entries, before)
        XCTAssertEqual(h.tickerIntervals.count, registrations)
        h.tickCue(after: 2.966)
        let jump = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertEqual(jump.row, .jumping)
        XCTAssertEqual(jump.startedAt, h.time)
        h.time = cueEnd(jump).addingTimeInterval(0.001)
        h.tickCue()
        XCTAssertEqual(log.log.entries.map(\.event), [
            .manualStarted(.review), .poseInterrupted(.running, by: .actions),
            .manualFinished(.review), .manualStarted(.jumping),
            .manualFinished(.jumping), .poseResumed(.running)
        ])
        XCTAssertNil(c.playingAction)
        XCTAssertTrue(h.activeCueDeadlines.isEmpty)
        h.reducesMotion = true
        XCTAssertFalse(c.playAction(.runningLeft))
        XCTAssertEqual(log.log.entries.last?.event, .manualNotStarted(.runningLeft, .reduceMotion))
        h.reducesMotion = false
        XCTAssertTrue(c.playAction(.runningLeft))
        let home = try XCTUnwrap(c.surfaceFrame)
        let oldEnd = try XCTUnwrap(h.oldTicks.last)
        let beforeMove = log.log.entries
        XCTAssertEqual(beforeMove.suffix(2).map(\.event),
                       [.manualStarted(.runningLeft), .poseInterrupted(.running, by: .actions)])
        h.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
        XCTAssertEqual(c.surfaceFrame?.minX ?? 0, home.minX - 4, accuracy: 0.00001)
        XCTAssertEqual(log.log.entries, beforeMove, "Movement frames are not log events")
        let running = c.playingAction
        log.clearEntries()
        XCTAssertEqual(c.playingAction, running, "Clear only clears history, not Actions")
        XCTAssertEqual(h.defaults.writes.count, writes)
        c.setEnabled(false)
        let hidden = log.log.entries
        XCTAssertEqual(hidden.map(\.event), [.poseEnded(.running, .hidden), .manualStopped(.runningLeft, .hidden)],
                       "Hiding ends Work once; teardown must never log it as shown again")
        h.time = h.time.addingTimeInterval(10)
        oldEnd()
        h.deliverOldTicks()
        h.deliverOldMotionTicks()
        XCTAssertEqual(log.log.entries, hidden, "Cancelled callbacks must log neither a finish nor a new pose")
        XCTAssertEqual(hidden.map(\.origin), [.copilot, .manual])
        XCTAssertTrue(hidden.allSatisfy { $0.links.isEmpty })
        let after = await store.snapshot
        XCTAssertEqual(after, archive)
        assertHidden(c, h)
    }

    @MainActor
    func testActivityLogDesktopRoutingDeduplicatesClearAndReportsContinuousActivityAndSafety() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try await publishLive(.workStarted, token: 1, after: 1, in: h)
        XCTAssertEqual(log.log.entries.map(\.event), [
            .poseShown(.running, .sessionLog), .observed(.workStarted), .reactionNotUsed(.continuousActivity)
        ])
        let observation = try XCTUnwrap(log.log.entries.first { $0.event == .observed(.workStarted) })
        XCTAssertEqual(log.log.entries.last?.links, [observation.sequence])
        XCTAssertTrue(try XCTUnwrap(log.log.entries.first).links.isEmpty, "A pose is not a fabricated live token")
        XCTAssertEqual(c.content.state, .running)
        XCTAssertNil(c.content.acknowledgment)
        let cue = c.content.acknowledgment
        let registrations = h.tickerIntervals.count
        let saved = log.log.entries
        for _ in 0..<100 { h.activityChanges.send(()) }
        try await drain()
        XCTAssertEqual(log.log.entries, saved)
        XCTAssertEqual(h.tickerIntervals.count, registrations)
        log.clearEntries()
        XCTAssertEqual(c.content.acknowledgment, cue)
        h.tickCue(after: 3)
        h.activityChanges.send(())
        try await drain()
        XCTAssertTrue(log.log.entries.isEmpty, "Retained source token cannot replay after Clear or cue expiry")
        try await publishLive(.workAdded, token: 2, after: 1, in: h)
        XCTAssertEqual(log.log.entries.map(\.event), [
            .observed(.workAdded), .reactionNotUsed(.continuousActivity)
        ])
        XCTAssertNil(c.content.acknowledgment)
        h.reducesMotion = true
        h.completionReactions = true
        try await publishLive(.subagentCompleted, token: 3, after: 1, in: h)
        XCTAssertEqual(log.log.entries.suffix(2).map(\.event), [
            .observed(.subagentCompleted), .reactionSkipped(.cannotAnimate)
        ])
        h.reducesMotion = false
        h.time = h.time.addingTimeInterval(20)
        h.generatedAt = h.time
        h.tick()
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertEqual(log.log.entries.filter { $0.stage == .applied }.count, 0, "Recovery cannot apply a refused event")
        XCTAssertEqual(h.activeActivityTickCount, 1)
        XCTAssertTrue(h.activeCueDeadlines.isEmpty)
    }

    @MainActor
    func testActivityLogRealWalkPauseResumeAndArrivalOnlyLogTransitionsNotMovementFrames() async throws {
        let pets = try await pets(library())
        defer { pets.shutdown() }
        let (h, c, log, cycle) = try await cycleAlignedWalk(pets, companion: true)
        defer { c.shutdown() }
        h.completionReactions = true
        XCTAssertEqual(log.log.entries.map(\.event), [.walkStarted])
        XCTAssertEqual(c.content.state, .runningLeft)
        let target = c.roam.phase
        let draws = h.randomRanges
        try await publishLive(.subagentCompleted, token: 1, after: 0.4, in: h)
        let waiting: [PetActivityLogEvent] = [
            .walkStarted, .observed(.subagentCompleted), .reactionQueued(.subagentCompleted, position: 1)
        ]
        let boundary = cycle.addingTimeInterval(1.06)
        XCTAssertEqual(h.activeCueDeadlines.count, 1)
        XCTAssertEqual(try XCTUnwrap(h.activeCueDeadlines.first).timeIntervalSince(boundary),
                       0, accuracy: 0.000001)
        XCTAssertEqual(log.log.entries.map(\.event), waiting)
        h.time = boundary.addingTimeInterval(-0.001)
        companionStep(in: h)
        XCTAssertTrue(c.isRoaming)
        XCTAssertEqual(log.log.entries.map(\.event), waiting, "A movement frame is not a pause or reaction start")
        let paused = c.surfaceFrame
        h.time = boundary.addingTimeInterval(0.001)
        h.generatedAt = h.time
        h.tickCue()
        XCTAssertEqual(log.log.entries.map(\.event), [
            .walkStarted, .observed(.subagentCompleted), .reactionQueued(.subagentCompleted, position: 1),
            .reactionStarted(.jumping, seconds: 3), .walkPaused(.reactionPlaying)
        ])
        XCTAssertFalse(c.isRoaming)
        XCTAssertEqual(c.roam.phase, target)
        XCTAssertEqual(log.log.entries.filter { $0.origin == .copilot }.map(\.stage), [.observed, .deferred, .applied])
        h.tickCue(after: 3.361)
        XCTAssertEqual(log.log.entries.last?.event, .walkResumed)
        XCTAssertTrue(c.isRoaming)
        companionStep(after: 0.2, in: h)
        XCTAssertEqual(c.surfaceFrame, paused, "Resume cannot integrate the paused gap")
        let count = log.log.entries.count
        companionStep(after: 0.1, in: h)
        XCTAssertNotEqual(c.surfaceFrame, paused)
        XCTAssertEqual(log.log.entries.count, count)
        for _ in 0..<30 { companionStep(after: 0.2, in: h) }
        XCTAssertEqual(log.log.entries.filter { $0.origin == .walk }.map(\.event), [
            .walkStarted, .walkPaused(.reactionPlaying), .walkResumed, .walkFinished
        ])
        XCTAssertTrue(log.log.entries.filter { $0.origin == .walk }.allSatisfy {
            $0.surface == .desktop && $0.links.isEmpty && $0.unlinkedSources == 0
        })
        XCTAssertEqual(h.randomRanges.filter { $0 == 0...1 }.count, draws.filter { $0 == 0...1 }.count)
        XCTAssertEqual(h.activeActivityTickCount, 1)
        XCTAssertEqual(h.activeMotionTicks.count, 2)
        XCTAssertTrue(h.activeCueDeadlines.isEmpty)
        XCTAssertFalse(h.defaults.writes.contains { $0.key == FloatingPetPreference.placementKey })
    }

    @MainActor
    func testActivityLogSpontaneousLifePauseAndSuppressionNeverPretendToBeCopilot() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.completionReactions = true
        h.companionExpectations = true
        h.frequency = .frequent
        h.companionCoin = 0.5
        h.ambientLife = 9
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        c.setRoams(true)
        companionStep(in: h)
        companionStep(after: 6, in: h)
        XCTAssertEqual(log.log.entries.map(\.event), [.restingStarted(seconds: 9)])
        XCTAssertEqual(c.content.acknowledgment?.row, .idle)
        XCTAssertTrue(h.frame.liveEvents.isEmpty)
        XCTAssertEqual(h.ambientSamples, 1)
        try await publishLive(.subagentCompleted, token: 1, after: 4.4, in: h)
        XCTAssertEqual(log.log.entries.last?.event, .restingPaused)
        XCTAssertNotNil(c.content.resumingCue)
        let draws = h.randomRanges
        h.tickCue(after: 3.361)
        XCTAssertEqual(c.content.acknowledgment?.row, .idle)
        XCTAssertEqual(h.randomRanges, draws)
        h.reducesMotion = true
        h.reduceMotionChanges.send(())
        try await drain()
        XCTAssertEqual(log.log.entries.filter { $0.origin == .resting }.map(\.event), [
            .restingStarted(seconds: 9), .restingPaused, .restingStopped(.cannotAnimate)
        ])
        XCTAssertTrue(log.log.entries.filter { $0.origin == .resting }.allSatisfy { $0.links.isEmpty })
        XCTAssertFalse(log.log.entries.contains { $0.origin == .walk })
        XCTAssertNil(c.content.acknowledgment)
        let saved = log.log.entries
        for _ in 0..<100 { h.tick() }
        XCTAssertEqual(log.log.entries, saved)
        XCTAssertEqual(h.ambientSamples, 1)
        XCTAssertTrue(h.activeCueDeadlines.isEmpty)
    }

    @MainActor
    func testIntegrationLoggedDragLandingActionAndNewPickupKeepMotionAndJournalIndependent() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let initial: [PetActivityLogEvent] = [.poseShown(.running, .sessionLog)]
        XCTAssertEqual(log.log.entries.map(\.event), initial)
        let frame = try XCTUnwrap(c.surfaceFrame)
        let press = CGPoint(x: frame.midX, y: frame.midY)
        let activity = h.frame
        let timers = h.tickerIntervals
        let motionTimers = h.motionIntervals
        h.buttonDown = true
        XCTAssertTrue(c.floatingPetDragBegan(at: press))
        h.pointer = CGPoint(x: press.x - 40, y: press.y + 12)
        c.floatingPetDragMoved(to: h.pointer)
        h.time = h.time.addingTimeInterval(0.05)
        let beforeRelease = c.dragMotionTransform(at: h.time)
        XCTAssertFalse(beforeRelease.isIdentity)
        h.buttonDown = false
        c.floatingPetDragEnded(at: h.pointer)
        let landing = try XCTUnwrap(c.content.dragMotion)
        XCTAssertEqual(landing.releasedAt, h.time)
        assertDragTransform(c.dragMotionTransform(at: h.time), equals: beforeRelease)
        let saved = try XCTUnwrap(c.savedPlacement)
        let dropped = c.surfaceFrame
        XCTAssertEqual(h.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count, 1)
        XCTAssertEqual(log.log.entries.map(\.event), initial, "Pickup and landing do not invent activity changes")
        XCTAssertEqual(h.tickerIntervals, timers)
        XCTAssertEqual(h.motionIntervals, motionTimers)

        // The real pointer probe releases capture once the pointer leaves.
        h.pointer = CGPoint(x: 100, y: 100)
        h.tickMotion(interval: FloatingPetClock.probeFarInterval)
        h.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(c.capturesPointer)
        XCTAssertTrue(c.playAction(.review), "A landing must not block an otherwise available Actions press")
        XCTAssertNil(c.content.dragMotion, "Actions must cancel the landing immediately")
        let oldEnd = try XCTUnwrap(h.oldTicks.last)
        let preview = initial + [.manualStarted(.review), .poseInterrupted(.running, by: .actions)]
        XCTAssertEqual(log.log.entries.map(\.event), preview)
        let nextPress = CGPoint(x: try XCTUnwrap(dropped).midX, y: try XCTUnwrap(dropped).midY)
        h.buttonDown = true
        XCTAssertTrue(c.floatingPetDragBegan(at: nextPress))
        XCTAssertEqual(log.log.entries.map(\.event), preview, "A stationary press does not end Review")
        XCTAssertEqual(c.playingAction, .review)
        XCTAssertNil(c.content.dragMotion, "A new press starts from rest, not the cancelled landing")
        c.floatingPetDragMoved(to: CGPoint(x: nextPress.x - 2, y: nextPress.y))
        XCTAssertNil(c.content.dragMotion)
        XCTAssertEqual(log.log.entries.map(\.event), preview, "Subthreshold motion does not stop Review")
        h.time = h.time.addingTimeInterval(0.01)
        h.pointer = CGPoint(x: nextPress.x - 12, y: nextPress.y)
        c.floatingPetDragMoved(to: h.pointer)
        let expected = preview + [.manualStopped(.review, .pointer), .poseResumed(.running)]
        XCTAssertEqual(log.log.entries.map(\.event), expected)
        XCTAssertNil(c.playingAction)
        XCTAssertEqual(c.content.dragMotion?.pickedUpAt, h.time)
        XCTAssertNil(c.content.dragMotion?.releasedAt)
        XCTAssertEqual(c.savedPlacement, saved, "Only release may persist the new drag")
        h.buttonDown = false
        c.floatingPetDragEnded(at: h.pointer)
        XCTAssertEqual(c.content.dragMotion?.releasedAt, h.time)
        let secondDrop = c.surfaceFrame
        h.time = h.time.addingTimeInterval(4)
        h.generatedAt = h.time
        oldEnd()
        h.deliverOldTicks()
        h.deliverOldMotionTicks()
        XCTAssertNil(c.content.dragMotion)
        XCTAssertTrue(c.dragMotionTransform(at: h.time).isIdentity)
        XCTAssertEqual(c.surfaceFrame, secondDrop)
        XCTAssertEqual(log.log.entries.map(\.event), expected, "Late action callbacks cannot invent a finish or drag rows")
        XCTAssertEqual(log.log.entries.map(\.origin), [.copilot, .manual, .copilot, .manual, .copilot])
        XCTAssertTrue(log.log.entries.allSatisfy { $0.surface == .desktop && $0.links.isEmpty && $0.unlinkedSources == 0 })
        XCTAssertEqual(h.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count, 2)
        XCTAssertEqual(h.frame, activity)
        XCTAssertTrue(h.activeCueDeadlines.isEmpty)
    }

    @MainActor
    func testIntegrationLoggedResetScreensAndHideCancelLandingOrActionWithOneExactReason() async throws {
        for stage in ["landing", "action"] {
            for gate in ["reset", "screens", "hide"] {
                let store = try await library()
                let pets = try await pets(store)
                let h = FloatingPetC1Harness()
                h.defaults.values = [
                    FloatingPetPreference.enabledKey: true,
                    FloatingPetPreference.placementKey: ["displayID": 1, "anchorX": 0.5, "anchorY": 0.5]
                ]
                let log = PetActivityLogStore()
                let c = h.coordinator(pets, activityLog: log)
                defer { c.shutdown(); pets.shutdown() }
                try await waitUntil { c.isShowing }
                let archive = await store.snapshot
                let activity = h.frame
                let shown: PetActivityLogEvent = .poseShown(.running, .sessionLog)
                let hidden: PetActivityLogEvent = .poseEnded(.running, .hidden)
                var expected = [shown]
                XCTAssertEqual(log.log.entries.map(\.event), expected)
                if stage == "landing" {
                    let frame = try XCTUnwrap(c.surfaceFrame)
                    let press = CGPoint(x: frame.midX, y: frame.midY)
                    h.buttonDown = true
                    XCTAssertTrue(c.floatingPetDragBegan(at: press))
                    h.pointer = CGPoint(x: press.x - 40, y: press.y + 12)
                    c.floatingPetDragMoved(to: h.pointer)
                    h.time = h.time.addingTimeInterval(0.05)
                    h.buttonDown = false
                    c.floatingPetDragEnded(at: h.pointer)
                    XCTAssertNotNil(c.content.dragMotion?.releasedAt)
                    XCTAssertFalse(c.dragMotionTransform(at: h.time).isIdentity)
                    XCTAssertEqual(log.log.entries.map(\.event), expected)
                } else {
                    XCTAssertTrue(c.playAction(.runningLeft))
                    h.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
                    expected += [.manualStarted(.runningLeft), .poseInterrupted(.running, by: .actions)]
                    XCTAssertEqual(log.log.entries.map(\.event), expected)
                }
                let saved = try XCTUnwrap(c.savedPlacement)
                let writes = h.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count
                let oldTicks = h.oldTicks
                let oldMotionTicks = h.oldMotionTicks
                switch gate {
                case "reset": c.resetPosition()
                case "screens":
                    h.displays = [FloatingPetC1Harness.display(1, x: -100)]
                    h.screenChanged()
                default: c.setEnabled(false)
                }
                try await drain()
                if gate == "hide" { expected.append(hidden) }
                if stage == "action" {
                    expected.append(.manualStopped(.runningLeft, gate == "hide" ? .hidden : .placementChanged))
                    if gate != "hide" { expected.append(.poseResumed(.running)) }
                }
                XCTAssertEqual(log.log.entries.map(\.event), expected, "\(stage), \(gate)")
                XCTAssertNil(c.content.dragMotion, "\(stage), \(gate)")
                XCTAssertTrue(c.dragMotionTransform(at: h.time).isIdentity)
                XCTAssertNil(c.playingAction)
                XCTAssertFalse(c.isDragging)
                XCTAssertEqual(c.savedPlacement, gate == "reset" ? nil : saved)
                XCTAssertTrue(h.activeCueDeadlines.isEmpty)
                if gate == "hide" {
                    assertHidden(c, h)
                    c.setEnabled(true)
                    try await waitUntil { c.isShowing }
                    expected.append(shown)
                    XCTAssertEqual(log.log.entries.map(\.event), expected, "Only genuine reopening can show Work again")
                }
                let settled = c.surfaceFrame
                h.time = h.time.addingTimeInterval(4)
                h.generatedAt = h.time
                oldTicks.forEach { $0() }
                oldMotionTicks.forEach { $0() }
                c.floatingPetDragMoved(to: .zero)
                c.floatingPetDragEnded(at: .zero)
                h.tick()
                XCTAssertNil(c.content.dragMotion, "No cancellation recovery or stale-callback replay")
                XCTAssertEqual(c.surfaceFrame, settled)
                XCTAssertEqual(log.log.entries.map(\.event), expected, "One cancellation, never a later finish")
                XCTAssertEqual(h.defaults.writes.filter { $0.key == FloatingPetPreference.placementKey }.count,
                               writes + (gate == "reset" ? 1 : 0))
                XCTAssertEqual(h.frame, activity)
                let after = await store.snapshot
                XCTAssertEqual(after, archive)
            }
        }
    }

    @MainActor
    func testActivityLogEnabledAndAbsentCoordinatorParityIncludesTicksDrawsAndManualMovement() async throws {
        let plainPets = try await pets(library())
        let loggedPets = try await pets(library())
        let plain = FloatingPetC1Harness()
        let logged = FloatingPetC1Harness()
        for h in [plain, logged] {
            h.frame = .empty
            h.completionReactions = true
            h.companionExpectations = true
            h.frequency = .frequent
        }
        let log = PetActivityLogStore()
        let a = plain.coordinator(plainPets)
        let b = logged.coordinator(loggedPets, activityLog: log)
        defer { a.shutdown(); b.shutdown(); plainPets.shutdown(); loggedPets.shutdown() }
        a.setEnabled(true)
        b.setEnabled(true)
        try await waitUntil { a.isShowing && b.isShowing }
        func assertParity(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(a.surfaceFrame, b.surfaceFrame, file: file, line: line)
            XCTAssertEqual(a.content.state, b.content.state, file: file, line: line)
            XCTAssertEqual(a.content.acknowledgment, b.content.acknowledgment, file: file, line: line)
            XCTAssertEqual(a.content.resumingCue, b.content.resumingCue, file: file, line: line)
            XCTAssertEqual(a.roam.phase, b.roam.phase, file: file, line: line)
            XCTAssertEqual(a.roam.offset, b.roam.offset, file: file, line: line)
            XCTAssertEqual(plain.tickerIntervals, logged.tickerIntervals, file: file, line: line)
            XCTAssertEqual(plain.motionIntervals, logged.motionIntervals, file: file, line: line)
            XCTAssertEqual(plain.randomRanges, logged.randomRanges, file: file, line: line)
            XCTAssertEqual(plain.presentationDates, logged.presentationDates, file: file, line: line)
            XCTAssertEqual(plain.activeCueDeadlines, logged.activeCueDeadlines, file: file, line: line)
            XCTAssertEqual(plain.activeMotionTicks.count, logged.activeMotionTicks.count, file: file, line: line)
            XCTAssertEqual(plain.defaults.values as NSDictionary, logged.defaults.values as NSDictionary, file: file, line: line)
            XCTAssertEqual(plain.frame, logged.frame, file: file, line: line)
        }
        assertParity()
        a.setRoams(true)
        b.setRoams(true)
        try await startCompanionWalk(a, plain)
        try await startCompanionWalk(b, logged)
        assertParity()
        try await publishLive(.subagentCompleted, token: 1, after: 0.4, in: plain)
        try await publishLive(.subagentCompleted, token: 1, after: 0.4, in: logged)
        assertParity()
        plain.tickCue(after: 3.361)
        logged.tickCue(after: 3.361)
        companionStep(after: 0.1, in: plain)
        companionStep(after: 0.1, in: logged)
        assertParity()
        XCTAssertTrue(a.playAction(.runningRight))
        XCTAssertTrue(b.playAction(.runningRight))
        plain.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
        logged.tickMotion(after: 0.1, interval: FloatingPetClock.roamInterval)
        assertParity()
        XCTAssertFalse(log.log.entries.isEmpty)
        log.clearEntries()
        assertParity()
        plain.tickCue(after: 3)
        logged.tickCue(after: 3)
        assertParity()
        XCTAssertEqual(plain.activeActivityTickCount, 1)
        XCTAssertEqual(logged.activeActivityTickCount, 1)
        // The existing blocked URLProtocol makes any transport request fail.
        // No expression controller/model requester is installed or needed.
    }
}

extension FloatingPetC1Tests {
    @MainActor
    private func modelEntries(_ log: PetActivityLogStore, includeEnds: Bool = false) -> [PetActivityLogEntry] {
        log.log.entries.filter {
            switch $0.event {
            case .modelAnimationHeld, .modelAnimationStarted, .modelAnimationSkipped: return true
            case .modelAnimationEnded: return includeEnds
            default: return false
            }
        }
    }

    @MainActor
    private func expressionController(
        _ h: FloatingPetC1Harness, _ c: FloatingPetCoordinator,
        _ log: PetActivityLogStore, _ choices: FloatingModelChoiceRequests,
        delays: ManualExpressionDelays, headerVisible: Bool = false, ignoresCompletionContext: Bool = false
    ) -> PetExpressionController {
        PetExpressionController(
            inputs: .init(
                snapshots: h.activityChanges.map { [unowned h] _ in
                    PetExpressionSnapshot(frame: h.frame, generatedAt: h.generatedAt ?? h.time,
                                          backfillInProgress: h.backfillInProgress)
                }.eraseToAnyPublisher(),
                completionReactions: { [unowned h] in h.completionReactions && !ignoresCompletionContext },
                surfaceVisible: { [unowned c] in headerVisible || (c.isShowing && !c.content.isOccluded) },
                dragging: { [unowned c] in c.isDragging },
                statusAllowsAccent: { [unowned h] date in
                    return !PetActivityResolver.resolve(
                        frame: h.frame, generatedAt: h.generatedAt,
                        pollIntervalSeconds: h.pollInterval, now: date
                    ).isHealth
                },
                changes: h.activityChanges.eraseToAnyPublisher()
            ),
            floatingContent: c.content,
            choiceRequester: { query, _ in await choices.request(query) },
            animationSink: c, sleeper: { await delays.sleep($0) },
            defaults: FloatingPetC1Defaults(initialValues: [PresentationPreferences.petExpressionsKey: true]),
            now: { [unowned h] in h.time }, activityLog: log,
            random: { $0.lowerBound }
        )
    }

    @MainActor
    func testAcceptedContextCancelsHeldOrVisibleFocusPairEvenWhenNewCueIsOnCooldownButUnchangedSnapshotDoesNot() async throws {
        for stage in ["held", "visible", "unchanged"] {
            let pets = try await pets(library())
            let h = FloatingPetC1Harness()
            h.frame = .empty
            h.completionReactions = true
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            let choices = FloatingModelChoiceRequests()
            let delays = ManualExpressionDelays()
            let controller = expressionController(h, c, log, choices, delays: delays, headerVisible: true,
                                                  ignoresCompletionContext: true)
            defer { controller.shutdown(); delays.wakeAll(); choices.replyAll(); c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            h.activityChanges.send(()) // Controller's first snapshot is a baseline.
            try await drain()
            try await publishWorkBesideCompletion(in: h)
            try await waitUntil { choices.calls.count == 1 }
            let reaction = try XCTUnwrap(c.content.acknowledgment)
            XCTAssertEqual(reaction.row, .jumping)
            XCTAssertEqual(reaction.duration, 3.36, accuracy: 0.000001)
            XCTAssertEqual(c.content.cueMark, .celebrate)
            XCTAssertEqual(choices.calls, [.init(event: .workStarted)])
            h.time = h.time.addingTimeInterval(1)
            h.generatedAt = h.time
            choices.reply(.init(expression: .focus, animation: .work))
            try await waitUntil { c.content.resumingCue != nil && !controller.hasRequestInFlight }
            let pose = try XCTUnwrap(c.content.resumingCue)
            XCTAssertEqual(pose.startedAt, cueEnd(reaction))
            XCTAssertEqual(c.content.resumingMark, .work)
            XCTAssertEqual(modelEntries(log).map(\.event), [.modelAnimationHeld(.work)])
            XCTAssertNil(c.content.expression)

            if stage == "visible" {
                h.time = pose.startedAt
                h.generatedAt = h.time
                h.tickCue()
                XCTAssertEqual(c.content.acknowledgment, pose)
                XCTAssertEqual(c.content.cueMark, .work)
                XCTAssertEqual(c.content.expression?.expression, .focus)
            }
            h.time = h.time.addingTimeInterval(stage == "visible" ? 0.5 : 1)
            h.generatedAt = h.time
            let contextChangedAt = h.time
            let before = log.log.entries
            if stage != "unchanged" {
                h.frame.liveEvents.append(.init(kind: .subagentActive, at: h.time, token: 3, agentRole: .planTest))
            }
            h.activityChanges.send(())
            try await drain()
            if stage == "unchanged" {
                XCTAssertEqual(log.log.entries, before, "A fresh snapshot with identical tokens is not a new context")
                XCTAssertEqual(c.content.acknowledgment, reaction)
                XCTAssertEqual(c.content.resumingCue, pose)
                XCTAssertNil(c.content.expression)
            } else {
                var expected: [PetActivityLogEvent] = [.modelAnimationHeld(.work)]
                if stage == "visible" { expected.append(.modelAnimationStarted(.work)) }
                expected.append(.modelAnimationSkipped(.work, .replaced))
                let entries = modelEntries(log)
                XCTAssertEqual(entries.map(\.event), expected)
                XCTAssertEqual(entries.last?.at, h.time, "Cancellation happens at t2, not the previous cue's deadline")
                let workObservation = try XCTUnwrap(log.log.entries.first { $0.event == .observed(.workStarted) })
                XCTAssertTrue(entries.allSatisfy {
                    $0.surface == .desktop && $0.links == [workObservation.sequence] && $0.unlinkedSources == 0
                })
                XCTAssertNil(c.content.resumingCue)
                XCTAssertNil(c.content.resumingMark)
                XCTAssertNil(c.content.expression)
                XCTAssertNil(controller.overlay)
                if stage == "held" {
                    XCTAssertEqual(c.content.acknowledgment, reaction, "The genuine reaction stays intact")
                    XCTAssertEqual(c.content.cueMark, .celebrate)
                } else {
                    XCTAssertNil(c.content.acknowledgment)
                    XCTAssertNil(c.content.cueMark)
                }
                XCTAssertEqual(log.log.entries.filter { $0.surface == .watcher }.map(\.event),
                               [.observed(.subagentCompleted), .observed(.workStarted), .observedSubagent(.planTest)])
                let accentEnd: [PetActivityLogEvent] = stage == "visible"
                    ? [.accentShown(.focus), .accentRemoved(.replaced)]
                    : [.accentSkipped(.replaced)]
                XCTAssertEqual(log.log.entries.filter { $0.surface == .shared }.map(\.event),
                               [.accentRequested(.workStarted), .accentAnswered(.animation(.work, expression: .focus))] + accentEnd)
                let started = PetActivityLogEvent.reactionStarted(.jumping, seconds: 3)
                XCTAssertEqual(log.log.entries.filter {
                    $0.surface == .desktop && $0.event == started
                }.map(\.event), [started])
                XCTAssertFalse(log.log.entries.contains { $0.event == .reactionStopped(.replaced) })
            }
            h.time = stage == "visible" ? cueEnd(pose) : pose.startedAt
            h.generatedAt = h.time
            h.tickCue()
            h.activityChanges.send(())
            try await drain()
            if stage == "unchanged" {
                XCTAssertEqual(c.content.acknowledgment, pose, "The unchanged-snapshot control really renders the held pose")
                XCTAssertEqual(c.content.cueMark, .work)
                XCTAssertEqual(c.content.expression?.expiresAt, cueEnd(pose))
                h.generatedAt = cueEnd(pose)
                h.tickCue(after: pose.duration)
                XCTAssertEqual(modelEntries(log).map(\.event), [.modelAnimationHeld(.work), .modelAnimationStarted(.work)])
            } else {
                XCTAssertNil(c.content.acknowledgment, "No old playback when its original deadline arrives")
                XCTAssertNil(c.content.cueMark)
                XCTAssertFalse(modelEntries(log).contains {
                    $0.event == .modelAnimationStarted(.work) && $0.at >= contextChangedAt
                })
            }
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertNil(c.content.resumingCue)
            XCTAssertNil(c.content.cueMark)
            XCTAssertNil(c.content.resumingMark)
            XCTAssertNil(c.content.expression)
            XCTAssertEqual(choices.calls.count, 1, "The cooldown cannot turn the replacement into a second immediate request")
        }
    }

    @MainActor
    func testHeldMotionCannotRenderWithoutItsFocusTargetWhenDeadlineCallbackIsLate() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.completionReactions = true
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        let choices = FloatingModelChoiceRequests()
        let delays = ManualExpressionDelays()
        let controller = expressionController(h, c, log, choices, delays: delays, ignoresCompletionContext: true)
        defer { controller.shutdown(); delays.wakeAll(); choices.replyAll(); c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        h.activityChanges.send(())
        try await drain()
        try await publishWorkBesideCompletion(in: h)
        try await waitUntil { choices.calls.count == 1 }
        choices.reply(.init(expression: .focus))
        try await waitUntil { c.content.resumingCue != nil && !controller.hasRequestInFlight }
        let genuine = try XCTUnwrap(c.content.acknowledgment)
        let pose = try XCTUnwrap(c.content.resumingCue)
        let start = cueEnd(genuine)
        let end = cueEnd(pose)
        XCTAssertEqual(c.content.expressionDates, [start, end])

        func renderedCue(at date: Date) -> PetVisualAcknowledgment? {
            FloatingPetGraffitiLayer.visibleCue(
                cue: c.content.acknowledgment, mark: c.content.cueMark, resuming: c.content.resumingCue,
                resumingMark: c.content.resumingMark, at: date
            )?.cue
        }

        // Use the same date-based accessors as the panel. Neither deadline
        // callback nor another activity snapshot is delivered at handoff.
        let beforeStart = start.addingTimeInterval(-0.125)
        XCTAssertEqual(renderedCue(at: beforeStart), genuine)
        XCTAssertNil(c.content.expression(at: beforeStart))
        XCTAssertNil(controller.headerOverlay)
        for date in [start, start.addingTimeInterval(0.125)] {
            h.time = date
            XCTAssertEqual(renderedCue(at: date), pose)
            XCTAssertEqual(c.content.expression(at: date)?.symbolName, "scope",
                           "Focus must render with the held pose without its start callback")
            XCTAssertEqual(c.content.expression(at: date)?.expiresAt, end)
            XCTAssertNil(controller.overlay, "The controller has not yet received the handoff callback")
            XCTAssertNil(controller.headerOverlay)
        }

        let renderedTarget = c.content.expression(at: h.time)
        h.generatedAt = h.time
        h.tickCue()
        try await waitUntil { delays.hasWait(14.875) }
        XCTAssertEqual(controller.overlay, renderedTarget, "The late callback cannot restart or replace the target")
        XCTAssertNil(controller.headerOverlay, "The header has no model motion, even after the callback")

        // Likewise, a render at expiry must not depend on either of the
        // cleanup callbacks arriving before that frame.
        let beforeEnd = end.addingTimeInterval(-0.125)
        XCTAssertEqual(renderedCue(at: beforeEnd), pose)
        XCTAssertEqual(c.content.expression(at: beforeEnd), renderedTarget)
        h.time = end
        XCTAssertNil(renderedCue(at: end))
        XCTAssertNil(c.content.expression(at: end), "Focus cannot outlive its pose when cleanup is late")
        XCTAssertNil(controller.headerOverlay)
    }

    @MainActor
    func testHeldFocusLogsOnlyTheHandoffThatCouldRenderBeforeCleanup() async throws {
        for ending in ["beforeStart", "reduceMotion", "newContext", "providerOff", "expiry"] {
            let pets = try await pets(library())
            let h = FloatingPetC1Harness()
            h.frame = .empty
            h.completionReactions = true
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            let choices = FloatingModelChoiceRequests()
            let delays = ManualExpressionDelays()
            let controller = expressionController(h, c, log, choices, delays: delays, headerVisible: true,
                                                  ignoresCompletionContext: true)
            defer { controller.shutdown(); delays.wakeAll(); choices.replyAll(); c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            h.activityChanges.send(())
            try await drain()
            try await publishWorkBesideCompletion(in: h)
            try await waitUntil { choices.calls.count == 1 }
            choices.reply(.init(expression: .focus))
            try await waitUntil { c.content.resumingCue != nil && !controller.hasRequestInFlight }
            let held = try XCTUnwrap(c.content.resumingCue)
            let beforeStart = ending == "beforeStart"
            h.time = held.startedAt.addingTimeInterval(beforeStart ? -0.125 : 0.125)
            h.generatedAt = h.time
            let rendered = FloatingPetGraffitiLayer.visibleCue(
                cue: c.content.acknowledgment, mark: c.content.cueMark, resuming: c.content.resumingCue,
                resumingMark: c.content.resumingMark, at: h.time
            )
            XCTAssertEqual(rendered?.cue == held, !beforeStart, ending)
            XCTAssertEqual(c.content.expression(at: h.time)?.symbolName == "scope", !beforeStart, ending)
            XCTAssertNil(controller.headerOverlay)
            XCTAssertNil(controller.overlay, "Start callback has not run")
            XCTAssertEqual(modelEntries(log).map(\.event), [.modelAnimationHeld(.work)])
            XCTAssertFalse(log.log.entries.contains { $0.event == .accentShown(.focus) })

            var reason: PetActivityLogReason?
            switch ending {
            case "beforeStart", "reduceMotion":
                reason = .reduceMotion
                h.reducesMotion = true
                h.reduceMotionChanges.send(())
            case "newContext":
                reason = .replaced
                try await publishLive(.workAdded, token: 3, after: 0.125, in: h)
            case "providerOff":
                reason = .settingChanged
                controller.setProvider(.off)
            default:
                h.time = cueEnd(held)
                h.generatedAt = h.time
                h.tickCue()
            }
            try await drain()
            var model: [PetActivityLogEvent] = [.modelAnimationHeld(.work)]
            var accents: [PetActivityLogEvent] = []
            if !beforeStart {
                model.append(.modelAnimationStarted(.work))
                accents.append(.accentShown(.focus))
            }
            if let reason {
                model.append(.modelAnimationSkipped(.work, reason))
                accents.append(beforeStart ? .accentSkipped(reason) : .accentRemoved(reason))
            }
            func accentDecisions() -> [PetActivityLogEvent] {
                log.log.entries.filter {
                    switch $0.event {
                    case .accentShown, .accentRemoved, .accentSkipped: return $0.surface == .shared
                    default: return false
                    }
                }.map(\.event)
            }
            // Each surface's ordered chain reflects the verified rendering.
            XCTAssertEqual(modelEntries(log).map(\.event), model, ending)
            XCTAssertEqual(accentDecisions(), accents, ending)
            if let reason, !beforeStart {
                let events = log.log.entries.map(\.event)
                let motionStart = try XCTUnwrap(events.firstIndex(of: .modelAnimationStarted(.work)))
                let focusStart = try XCTUnwrap(events.firstIndex(of: .accentShown(.focus)))
                let motionEnd = try XCTUnwrap(events.firstIndex(of: .modelAnimationSkipped(.work, reason)))
                let focusEnd = try XCTUnwrap(events.firstIndex(of: .accentRemoved(reason)))
                XCTAssertLessThan(max(motionStart, focusStart), min(motionEnd, focusEnd),
                                  "Log both starts before ending the pair: \(ending)")
            }
            XCTAssertNil(controller.headerOverlay)
            XCTAssertNil(c.content.expression)
            XCTAssertTrue(c.content.expressionDates.isEmpty)

            h.time = cueEnd(held)
            h.generatedAt = h.time
            h.reducesMotion = false
            h.reduceMotionChanges.send(())
            h.deliverOldTicks()
            h.activityChanges.send(())
            try await drain()
            XCTAssertNil(c.content.expression)
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertNil(c.content.resumingCue)
            XCTAssertEqual(modelEntries(log).map(\.event), model, ending)
            XCTAssertEqual(accentDecisions(), accents, ending)
            XCTAssertEqual(choices.calls.count, 1)
        }
    }

    @MainActor
    func testRefusedFocusPoseLeavesOnlyTheTimedTargetOnAnEligibleSurface() async throws {
        for reason in [PetActivityLogReason.actionPlaying, .reduceMotion, .hidden] {
            let pets = try await pets(library())
            let h = FloatingPetC1Harness()
            h.frame = .empty
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            let choices = FloatingModelChoiceRequests()
            let delays = ManualExpressionDelays()
            let controller = expressionController(h, c, log, choices, delays: delays, headerVisible: true)
            defer { controller.shutdown(); delays.wakeAll(); choices.replyAll(); c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            h.activityChanges.send(())
            try await drain()
            switch reason {
            case .actionPlaying: XCTAssertTrue(c.playAction(.review))
            case .reduceMotion: h.reducesMotion = true; h.reduceMotionChanges.send(())
            default: c.content.isOccluded = true // Header still present; desktop cannot play.
            }
            let preview = c.playingAction
            try await publishLive(.workStarted, token: 1, after: 1, in: h)
            try await waitUntil { choices.calls.count == 1 }
            choices.reply(.init(expression: .focus))
            try await waitUntil { delays.hasWait(15) && !controller.hasRequestInFlight }
            XCTAssertEqual(modelEntries(log).map(\.event), [.modelAnimationSkipped(.work, reason)])
            XCTAssertNil(c.content.resumingCue)
            XCTAssertEqual(c.playingAction, preview)
            if reason != .actionPlaying { XCTAssertNil(c.content.acknowledgment) }
            let target = try XCTUnwrap(controller.overlay)
            XCTAssertEqual(target.symbolName, "scope")
            XCTAssertFalse(target.bobs)
            XCTAssertEqual(target.expiresAt, h.time.addingTimeInterval(15))
            XCTAssertEqual(controller.headerOverlay, target, "The header still shows standalone Focus: \(reason)")

            if reason == .reduceMotion {
                // Even in reduced motion, a new accepted context supersedes
                // standalone Focus without waiting for a replacement answer.
                try await publishLive(.workAdded, token: 2, after: 1, in: h)
                XCTAssertNil(controller.headerOverlay)
                XCTAssertNil(c.content.expression)
                XCTAssertFalse(delays.hasWait(15))
                let removed = log.log.entries.filter { $0.event == .accentRemoved(.replaced) }
                XCTAssertEqual(removed.map(\.at), [h.time])
                h.reducesMotion = false
                h.reduceMotionChanges.send(())
            } else {
                c.content.isOccluded = false
                h.time = target.expiresAt.addingTimeInterval(-0.125)
                h.generatedAt = h.time
                h.tickCue()
                h.activityChanges.send(())
                try await drain()
                XCTAssertEqual(controller.headerOverlay, target)
            }
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertNil(c.content.resumingCue)
            XCTAssertEqual(modelEntries(log).map(\.event), [.modelAnimationSkipped(.work, reason)], "Refused motion is never replayed")

            h.time = target.expiresAt
            delays.wake(15)
            try await drain()
            XCTAssertNil(controller.overlay)
            XCTAssertNil(c.content.expression)
            XCTAssertNil(controller.headerOverlay)
            XCTAssertEqual(choices.calls.count, 1)
            XCTAssertEqual(log.log.entries.filter { $0.event == .accentRemoved(.replaced) }.count,
                           reason == .reduceMotion ? 1 : 0)
        }
    }

    @MainActor
    func testFocusPairEndsTogetherOnInvalidationOrMotionInterruption() async throws {
        let cases: [(gate: String, held: Bool, reason: PetActivityLogReason)] = [
            ("reduceMotion", false, .reduceMotion), ("provider", false, .settingChanged),
            ("hide", true, .hidden), ("occlusion", false, .hidden), ("drag", false, .pointer),
            ("waiting", false, .statusRow), ("failed", true, .statusRow), ("shutdown", true, .hidden)
        ]
        for (gate, held, reason) in cases {
            let pets = try await pets(library())
            let h = FloatingPetC1Harness()
            h.frame = .empty
            h.completionReactions = true
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            let choices = FloatingModelChoiceRequests()
            let delays = ManualExpressionDelays()
            let controller = expressionController(h, c, log, choices, delays: delays, headerVisible: true,
                                                  ignoresCompletionContext: true)
            defer { controller.shutdown(); delays.wakeAll(); choices.replyAll(); c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            h.activityChanges.send(())
            try await drain()
            try await publishWorkBesideCompletion(in: h)
            try await waitUntil { choices.calls.count == 1 }
            let genuine = try XCTUnwrap(c.content.acknowledgment)
            if !held {
                h.generatedAt = cueEnd(genuine)
                h.tickCue(after: genuine.duration)
                XCTAssertNil(c.content.acknowledgment)
            }
            choices.reply(.init(expression: .focus))
            try await waitUntil { (held ? c.content.resumingCue != nil : delays.hasWait(15)) && !controller.hasRequestInFlight }
            let pose = try XCTUnwrap(held ? c.content.resumingCue : c.content.acknowledgment)
            if held {
                XCTAssertEqual(c.content.acknowledgment, genuine)
                XCTAssertNil(c.content.expression)
            } else {
                XCTAssertEqual(pose.startedAt, h.time, "An immediate pose shares the actual (delayed answer) start")
                XCTAssertEqual(controller.overlay?.expiresAt, cueEnd(pose))
                XCTAssertEqual(c.content.expression?.expression, .focus)
                XCTAssertNil(c.content.resumingCue)
            }
            XCTAssertNil(controller.headerOverlay)

            switch gate {
            case "provider": controller.setProvider(.off)
            case "hide": c.setEnabled(false)
            case "occlusion": c.content.isOccluded = true
            case "drag":
                let frame = try XCTUnwrap(c.surfaceFrame)
                h.pointer = CGPoint(x: frame.midX, y: frame.midY)
                h.buttonDown = true
                XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer))
                h.pointer.x -= 20
                c.floatingPetDragMoved(to: h.pointer)
                XCTAssertTrue(c.content.isCarried)
            case "waiting", "failed":
                h.statusOverride = gate == "waiting" ? .waiting : .failed
                h.statusOverrideIsHealth = true
                h.activityChanges.send(())
            case "shutdown": c.shutdown()
            default:
                h.reducesMotion = true
                h.reduceMotionChanges.send(())
            }
            try await drain()
            XCTAssertNil(controller.overlay)
            XCTAssertNil(controller.headerOverlay)
            XCTAssertNil(c.content.expression)
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertNil(c.content.resumingCue)
            XCTAssertFalse(delays.hasWait(15))
            let expected: [PetActivityLogEvent] = [
                held ? .modelAnimationHeld(.work) : .modelAnimationStarted(.work), .modelAnimationSkipped(.work, reason)
            ]
            XCTAssertEqual(modelEntries(log).map(\.event), expected, gate)
            let accentEnd: PetActivityLogEvent = held ? .accentSkipped(reason) : .accentRemoved(reason)
            XCTAssertEqual(log.log.entries.filter { $0.event == accentEnd }.count, 1, gate)
            XCTAssertEqual(log.log.entries.filter { $0.event == .accentShown(.focus) }.count, held ? 0 : 1, gate)

            if gate == "hide" {
                c.setEnabled(true)
                try await waitUntil { c.isShowing }
            }
            if gate == "drag" {
                h.buttonDown = false
                c.floatingPetDragEnded(at: h.pointer)
            }
            c.content.isOccluded = false
            h.statusOverride = nil
            h.statusOverrideIsHealth = false
            h.reducesMotion = false
            h.reduceMotionChanges.send(())
            h.time = cueEnd(pose)
            h.generatedAt = h.time
            h.deliverOldTicks()
            h.activityChanges.send(())
            try await drain()
            XCTAssertNil(c.content.expression)
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertNil(c.content.resumingCue)
            XCTAssertTrue(c.content.expressionDates.isEmpty)
            XCTAssertEqual(modelEntries(log).map(\.event), expected, "Interruptions do not leave stale motion: \(gate)")
            XCTAssertEqual(log.log.entries.filter { $0.event == accentEnd }.count, 1, gate)
            XCTAssertEqual(choices.calls.count, 1, "No stale model request on recovery")
        }
    }

    @MainActor
    func testModelArbitrationRefusalsAndInterruptionsLogRealSafetyReasonsAndNeverReplayAfterRecovery() async throws {
        let gates: [(String, PetActivityLogReason)] = [
            ("action", .actionPlaying), ("oops", .interactionPlaying), ("hover", .pointer), ("drag", .pointer),
            ("reduceMotion", .reduceMotion), ("occlusion", .hidden), ("starting", .statusRow),
            ("paused", .statusRow), ("stale", .statusRow), ("busy", .busy)
        ]
        for (gate, refusalReason) in gates {
            // Actions queue without interrupting a genuine event, covered
            // by testActionsCannotInterruptCopilotButEachPressWithRoomWaitsAndPlaysOnce.
            let stages = gate == "action" ? ["refused", "playing"] : ["refused", "playing", "held"]
            for stage in stages {
                let pets = try await pets(
                    library(sparse: true),
                    transport: gate == "busy" ? FloatingPetC1HeldTransport.self : FloatingPetC1BlockedTransport.self
                )
                let h = FloatingPetC1Harness()
                h.frame = .empty
                let log = PetActivityLogStore()
                let c = h.coordinator(pets, activityLog: log)
                defer { FloatingPetC1HeldTransport.fail(); c.shutdown(); pets.shutdown() }
                c.setEnabled(true)
                try await waitUntil { c.isShowing }
                if stage == "held" {
                    h.completionReactions = true
                    try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
                }
                if stage != "refused" {
                    XCTAssertTrue(c.playModelAnimation(.init(animation: .work, detectedAt: h.time, freshness: 6, liveTokens: [])))
                    XCTAssertEqual(modelEntries(log).map(\.event),
                                   [stage == "held" ? .modelAnimationHeld(.work) : .modelAnimationStarted(.work)])
                }
                let frame = try XCTUnwrap(c.surfaceFrame)
                switch gate {
                case "action":
                    XCTAssertTrue(c.playAction(.review))
                case "oops":
                    h.probe()
                    if stage != "held" { h.setNonPrimaryButton(1, down: true) }
                    h.pointer = CGPoint(x: frame.midX, y: frame.midY)
                    h.probe(after: 0.125)
                    h.setNonPrimaryButton(1, down: false)
                    h.probe()
                    let waveAt = h.time
                    for _ in 0..<4 { try click(c, h, clickCount: 1) }
                    let oopsAt = h.time
                    if stage == "held" {
                        let queued = try XCTUnwrap(c.animationSchedule(at: h.time))
                        XCTAssertEqual(queued.current?.source, .copilot(.sessionLog))
                        XCTAssertEqual(queued.pending.map(\.row), [.waving, .failed])
                        XCTAssertEqual(queued.pending.map(\.source), [.mouse, .mouse])
                        XCTAssertEqual(queued.pending.compactMap(\.queuedAt), [waveAt, oopsAt])
                        XCTAssertEqual(queued.pending.compactMap(\.expiresAt),
                                       [waveAt.addingTimeInterval(60), oopsAt.addingTimeInterval(60)])
                    }
                    h.pointer = CGPoint(x: frame.minX - 200, y: frame.midY)
                    h.tickMotion(interval: FloatingPetClock.probeNearInterval)
                    h.tickMotion(interval: FloatingPetClock.probeFarInterval)
                    XCTAssertFalse(c.capturesPointer, "Test the Oops gate, not a lingering hover")
                    if c.interactionCue == nil {
                        let covering = try XCTUnwrap(c.content.acknowledgment)
                        XCTAssertNotNil(covering.state(at: h.time), "Oops cannot cut the still-visible cue")
                        if covering.row == .waving {
                            finishDisplayedPointerCycle(c, h)
                        } else {
                            h.time = cueEnd(covering).addingTimeInterval(0.001)
                            h.generatedAt = h.time
                            h.tickCue()
                        }
                    }
                    if stage == "held" {
                        XCTAssertEqual(c.interactionCue?.startedAt, h.time)
                        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending, [])
                        XCTAssertEqual(log.log.entries.filter {
                            switch $0.event {
                            case .pointerCueStarted(.waving), .pointerCueNotStarted(.waving, _), .oopsStarted: return true
                            default: return false
                            }
                        }.map(\.event), [.pointerCueNotStarted(.waving, .pointerLeft), .oopsStarted])
                    }
                    XCTAssertNotNil(c.interactionCue, "Four real opaque clicks, not an injected Oops")
                case "hover":
                    h.pointer = CGPoint(x: frame.midX, y: frame.midY)
                    h.tickMotion(interval: FloatingPetClock.probeFarInterval)
                    h.tickMotion(interval: FloatingPetClock.probeNearInterval)
                    XCTAssertTrue(c.capturesPointer)
                    if stage == "held" {
                        XCTAssertEqual(c.animationSchedule(at: h.time)?.pending.map(\.row), [.waving])
                    }
                case "drag":
                    h.pointer = CGPoint(x: frame.midX, y: frame.midY)
                    h.buttonDown = true
                    XCTAssertTrue(c.floatingPetDragBegan(at: h.pointer))
                    h.pointer.x -= 20
                    c.floatingPetDragMoved(to: h.pointer)
                    XCTAssertTrue(c.content.isCarried)
                case "reduceMotion":
                    h.reducesMotion = true
                    h.reduceMotionChanges.send(())
                case "occlusion": c.content.isOccluded = true
                case "starting": h.generatedAt = nil; h.activityChanges.send(())
                case "paused": h.frame.ingestionPaused = true; h.activityChanges.send(())
                case "stale": h.generatedAt = h.time.addingTimeInterval(-121); h.activityChanges.send(())
                default:
                    pets.urlText = "https://petdex.dev/pets/synthetic-pet"
                    pets.lookUp()
                    try await waitUntil { pets.isBusy && FloatingPetC1HeldTransport.isHolding }
                }
                try await drain()
                let yieldsVisibly = stage == "playing" && ["action", "hover", "oops"].contains(gate)
                if yieldsVisibly && gate != "oops" {
                    let covering = try XCTUnwrap(c.content.acknowledgment)
                    XCTAssertEqual(covering.row, .running, "The model stays visible until its current cycle ends")
                    XCTAssertEqual(covering.duration, 0.82, accuracy: 0.000001)
                    XCTAssertEqual(modelEntries(log, includeEnds: true).map(\.event), [.modelAnimationStarted(.work)])
                    h.time = cueEnd(covering).addingTimeInterval(0.001)
                    h.generatedAt = h.time
                    h.tickCue()
                }
                if stage == "refused" {
                    XCTAssertFalse(c.playModelAnimation(.init(animation: .work, detectedAt: h.time, freshness: 6, liveTokens: [])),
                                   "\(gate), \(stage)")
                }
                // Real Oops input reaches the pointer gate before the fourth click.
                let reason: PetActivityLogReason = gate == "oops" && stage != "refused" ? .pointer : refusalReason
                var expected: [PetActivityLogEvent] = []
                if stage != "refused" {
                    expected.append(stage == "held" ? .modelAnimationHeld(.work) : .modelAnimationStarted(.work))
                }
                expected.append(yieldsVisibly ? .modelAnimationEnded(.work, reason) : .modelAnimationSkipped(.work, reason))
                XCTAssertEqual(modelEntries(log, includeEnds: true).map(\.event), expected, "\(gate), \(stage)")
                XCTAssertNil(c.content.resumingCue)
                XCTAssertNil(c.content.resumingMark)

                if gate == "busy" {
                    FloatingPetC1HeldTransport.fail()
                    try await waitUntil { !pets.isBusy }
                }
                if c.isDragging {
                    h.buttonDown = false
                    c.floatingPetDragEnded(at: h.pointer)
                }
                h.pointer = CGPoint(x: -500, y: -500)
                h.buttonDown = false
                h.tickMotion(interval: FloatingPetClock.probeNearInterval)
                h.tickMotion(interval: FloatingPetClock.probeFarInterval)
                h.reducesMotion = false
                c.content.isOccluded = false
                h.frame.ingestionPaused = false
                h.generatedAt = h.time
                h.reduceMotionChanges.send(())
                h.activityChanges.send(())
                try await drain()
                if gate == "hover", stage == "held" {
                    let waiting = try XCTUnwrap(c.animationSchedule(at: h.time))
                    XCTAssertEqual(waiting.current?.source, .copilot(.sessionLog))
                    XCTAssertEqual(waiting.pending, [])
                    let reactionEnd = try XCTUnwrap(waiting.current?.endsAt)
                    XCTAssertEqual(h.activeCueDeadlines, [reactionEnd])
                    XCTAssertEqual(log.log.entries.filter { entry in
                        switch entry.event {
                        case .pointerCueStarted(.waving), .pointerCueNotStarted(.waving, _): return true
                        default: return false
                        }
                    }.map(\.event), [.pointerCueNotStarted(.waving, .pointerLeft)])
                }
                h.time = h.time.addingTimeInterval(12)
                h.generatedAt = h.time
                h.tickCue()
                h.tick()
                h.deliverOldTicks()
                try await drain()
                XCTAssertEqual(modelEntries(log, includeEnds: true).map(\.event), expected, "No replay after reopening \(gate), \(stage)")
                XCTAssertNil(c.content.acknowledgment)
                XCTAssertNil(c.content.resumingCue)
                XCTAssertNil(c.content.cueMark)
                XCTAssertNil(c.content.resumingMark)
                XCTAssertTrue(h.activeCueDeadlines.isEmpty)
            }
        }
    }

    @MainActor
    func testEveryModelAnimationRendersItsRowAndMarkAtExactFreshnessBoundaryAndEndsNormally() async throws {
        let cases: [(PetModelAnimation, PetAnimationState, PetCueMark)] = [
            (.work, .running, .work), (.review, .review, .review),
            (.wait, .waiting, .wait), (.jump, .jumping, .celebrate)
        ]
        for (animation, row, mark) in cases {
            for held in [false, true] {
                for expired in [false, true] {
                    let pets = try await pets(library())
                    let h = FloatingPetC1Harness()
                    h.frame = .empty
                    let log = PetActivityLogStore()
                    let c = h.coordinator(pets, activityLog: log)
                    defer { c.shutdown(); pets.shutdown() }
                    c.setEnabled(true)
                    try await waitUntil { c.isShowing }
                    if held {
                        h.completionReactions = true
                        try await publishLive(.subagentCompleted, token: 1, after: 1, in: h)
                    }
                    let event = c.content.acknowledgment
                    let start = event.map { $0.startedAt.addingTimeInterval($0.duration) } ?? h.time
                    let request = PetModelAnimationRequest(
                        animation: animation, detectedAt: start.addingTimeInterval(expired ? -6.001 : -6),
                        freshness: 6, liveTokens: []
                    )
                    XCTAssertEqual(c.playModelAnimation(request), !expired, "\(animation), held=\(held), expired=\(expired)")
                    if expired {
                        XCTAssertEqual(modelEntries(log).map(\.event), [.modelAnimationSkipped(animation, .reactionPlaying)])
                        XCTAssertNil(c.content.resumingCue)
                        XCTAssertEqual(c.content.acknowledgment, event, "A refused pose cannot disturb the genuine cue")
                    } else {
                        if held {
                            XCTAssertEqual(c.content.acknowledgment, event)
                            XCTAssertEqual(c.content.resumingMark, mark)
                            XCTAssertEqual(c.content.resumingCue?.startedAt, start)
                        }
                        h.time = start
                        h.generatedAt = h.time
                        h.tickCue()
                        let pose = try XCTUnwrap(c.content.acknowledgment)
                        XCTAssertEqual(pose.state(at: h.time), row, "Actual published animation, not only a mapping accessor")
                        XCTAssertEqual(c.content.cueMark, mark)
                        XCTAssertNil(c.content.resumingCue)
                        XCTAssertNil(c.content.resumingMark)
                        XCTAssertEqual(c.content.state, .idle, "Wait/work/jump poses never rewrite factual rest")
                        XCTAssertNotNil(c.content.sheet?.frame(row, index: pose.frameIndex(at: h.time)))
                        h.tickCue(after: 2.999)
                        XCTAssertEqual(c.content.acknowledgment, pose)
                        XCTAssertEqual(c.content.cueMark, mark)
                        h.time = pose.startedAt.addingTimeInterval(3)
                        h.generatedAt = h.time
                        h.tickCue()
                        XCTAssertNil(c.content.acknowledgment)
                        XCTAssertNil(c.content.cueMark)
                        let expected: [PetActivityLogEvent] = held
                            ? [.modelAnimationHeld(animation), .modelAnimationStarted(animation)]
                            : [.modelAnimationStarted(animation)]
                        XCTAssertEqual(modelEntries(log).map(\.event), expected, "Normal end is not logged as a cancellation")
                    }
                    h.time = start.addingTimeInterval(10)
                    h.generatedAt = h.time
                    h.tickCue()
                    h.tick()
                    XCTAssertNil(c.content.acknowledgment)
                    XCTAssertNil(c.content.resumingCue)
                    XCTAssertNil(c.content.cueMark)
                    XCTAssertNil(c.content.resumingMark)
                }
            }
        }
    }

    @MainActor
    func testNewGenuineCueOverlappingPlayingModelPoseWinsAndOldPoseNeverResumes() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.completionReactions = true
        h.frequency = .frequent
        let log = PetActivityLogStore()
        let c = h.coordinator(pets, activityLog: log)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        try await publishLive(.workStarted, token: 1, after: 1, in: h)
        XCTAssertTrue(c.playModelAnimation(.init(animation: .work, detectedAt: h.time, freshness: 6, liveTokens: [1])))
        let pose = try XCTUnwrap(c.content.acknowledgment)
        try await publishLive(.subagentCompleted, token: 2, after: 0.4, in: h)
        XCTAssertEqual(c.content.acknowledgment?.state(at: h.time), .running)
        let boundary = pose.startedAt.addingTimeInterval(0.82)
        h.time = boundary.addingTimeInterval(0.001)
        h.tickCue()
        let next = try XCTUnwrap(c.content.acknowledgment)
        XCTAssertNotEqual(next, pose)
        XCTAssertEqual(next.row, .jumping)
        XCTAssertEqual(c.content.cueMark, .celebrate)
        XCTAssertNil(c.content.resumingCue)
        XCTAssertNil(c.content.resumingMark)
        XCTAssertEqual(modelEntries(log, includeEnds: true).map(\.event),
                       [.modelAnimationStarted(.work), .modelAnimationEnded(.work, .reactionPlaying)])
        XCTAssertTrue(modelEntries(log, includeEnds: true).allSatisfy { $0.links == [1] && $0.unlinkedSources == 0 })
        h.time = cueEnd(next).addingTimeInterval(0.001)
        h.tickCue()
        XCTAssertNil(c.content.acknowledgment)
        XCTAssertNil(c.content.cueMark)
        XCTAssertEqual(modelEntries(log, includeEnds: true).count, 2, "The preempted pose never resumes behind the new cue")
    }

    func testTwoDimensionalAsymmetricEdgesCornersZeroAxesAndFallbacksSettleWithinBoundsAtConstantSpeed() throws {
        let config = FloatingPetRoamConfiguration(
            speed: 20, halfRange: 80, verticalHalfRange: 80,
            minimumWalk: 24, speedMultipliers: [1], pause: 10...10, initialPause: 0...0, maximumStep: 0.2
        )
        let cases: [(String, ClosedRange<CGFloat>, ClosedRange<CGFloat>, Double, Bool)] = [
            ("bottom-left opposite", 0...70, 0...50, 5 * .pi / 4, true),
            ("top-right opposite", -70...0, -50...0, .pi / 4, true),
            ("asymmetric horizontal fallback", -7...60, -12...12, 3 * .pi / 4, true),
            ("zero horizontal axis", 0...0, -40...60, .pi / 2, true),
            ("zero vertical axis", -40...60, 0...0, .pi / 4, true),
            ("no minimum walk fits", 0...0, -8...8, .pi / 2, false),
            ("initial offset outside both axes", 10...70, -55 ... -5, .pi / 4, true)
        ]
        for (name, xRange, yRange, angle, walks) in cases {
            var roam = FloatingPetRoamState()
            let origin = FloatingPetC1Harness.epoch
            let random: (ClosedRange<Double>) -> Double = { range in
                range == 0...(2 * Double.pi) ? angle : range.lowerBound
            }
            roam.step(now: origin, range: xRange, verticalRange: yRange, configuration: config, random: random)
            let initial = CGPoint(x: roam.offset, y: roam.verticalOffset)
            XCTAssertTrue(roam.isInside(xRange, vertical: yRange), name)
            if name == "initial offset outside both axes" { XCTAssertEqual(initial, CGPoint(x: 10, y: -5)) }
            roam.step(now: origin, range: xRange, verticalRange: yRange, configuration: config, random: random)
            guard case .walking(let x) = roam.phase else {
                XCTAssertFalse(walks, name)
                XCTAssertEqual(CGPoint(x: roam.offset, y: roam.verticalOffset), initial)
                continue
            }
            XCTAssertTrue(walks, name)
            let target = CGPoint(x: x, y: roam.verticalTarget)
            XCTAssertTrue(xRange.contains(target.x) && yRange.contains(target.y), name)
            XCTAssertGreaterThanOrEqual(hypot(target.x - initial.x, target.y - initial.y), 24 - 0.000001, name)
            if name.contains("opposite") {
                XCTAssertEqual(target.x - initial.x, target.y - initial.y, accuracy: 0.000001)
                XCTAssertEqual(target.x > initial.x, name == "bottom-left opposite")
            }
            if name.contains("horizontal fallback") {
                XCTAssertEqual(target, CGPoint(x: 60, y: 0), "Both diagonal rays are too short; horizontal room remains")
            }
            if name == "zero horizontal axis" { XCTAssertEqual(target, CGPoint(x: 0, y: 60)) }
            if name == "zero vertical axis" {
                XCTAssertEqual(target, CGPoint(x: 60, y: 0), "Only the right-hand side can fit 3 s at baseline")
            }
            var previous = initial
            for step in 1...30 {
                roam.step(now: origin.addingTimeInterval(Double(step) * 0.2),
                          range: xRange, verticalRange: yRange, configuration: config, random: random)
                let position = CGPoint(x: roam.offset, y: roam.verticalOffset)
                let remaining = hypot(target.x - previous.x, target.y - previous.y)
                XCTAssertEqual(hypot(position.x - previous.x, position.y - previous.y),
                               min(4, remaining), accuracy: 0.00001, name)
                XCTAssertTrue(roam.isInside(xRange, vertical: yRange), name)
                previous = position
                if case .resting = roam.phase { break }
            }
            XCTAssertEqual(previous.x, target.x, accuracy: 0.000001, name)
            XCTAssertEqual(previous.y, target.y, accuracy: 0.000001, name)
        }

        // Exercise a real, already-moving offset that becomes out of range,
        // not just a range helper's returned constants.
        var moving = FloatingPetRoamState()
        let origin = FloatingPetC1Harness.epoch
        let diagonal: (ClosedRange<Double>) -> Double = { $0 == 0...(2 * Double.pi) ? .pi / 4 : $0.lowerBound }
        for seconds in [0.0, 0.0, 0.2, 0.4] {
            moving.step(now: origin.addingTimeInterval(seconds), range: -80...80, verticalRange: -80...80,
                        configuration: config, random: diagonal)
        }
        XCTAssertGreaterThan(moving.offset, 2)
        XCTAssertGreaterThan(moving.verticalOffset, 1)
        moving.step(now: origin.addingTimeInterval(0.6), range: -2...2, verticalRange: -1...1,
                    configuration: config, random: diagonal)
        XCTAssertEqual(moving.offset, 2)
        XCTAssertEqual(moving.verticalOffset, 1)
        XCTAssertNil(moving.locomotion)
        if case .resting = moving.phase {} else { XCTFail("Clamped geometry must rest instead of continuing an old ray") }
    }

    @MainActor
    func testCornerAnchoredDiagonalRoamAndReducedScreensKeepWholePanelInsideAndResetOffsetsWithoutSaving() async throws {
        let pets = try await pets(library())
        let h = FloatingPetC1Harness()
        h.frame = .empty
        h.roamConfiguration.verticalHalfRange = 80
        h.walkAngle = 7 * .pi / 4 // Outward at bottom-right: must use the opposite ray.
        h.defaults.values[FloatingPetPreference.placementKey] = ["displayID": 1, "anchorX": 1.0, "anchorY": 0.0]
        let c = h.coordinator(pets)
        defer { c.shutdown(); pets.shutdown() }
        c.setEnabled(true)
        try await waitUntil { c.isShowing }
        let saved = c.savedPlacement
        c.setRoams(true)
        let writes = h.defaults.writes.count
        let home = try XCTUnwrap(c.homeFrame)
        companionStep(in: h)
        companionStep(after: 1, in: h)
        companionStep(after: 0.125, in: h)
        let moved = try XCTUnwrap(c.surfaceFrame)
        XCTAssertLessThan(moved.minX, home.minX)
        XCTAssertGreaterThan(moved.minY, home.minY)
        XCTAssertEqual(hypot(c.roam.offset, c.roam.verticalOffset), 2.5, accuracy: 0.000001)
        XCTAssertTrue(h.displays[0].visibleFrame.contains(moved))

        for area in [
            CGRect(x: -500, y: -50, width: home.width + 30, height: home.height + 20),
            CGRect(x: -500, y: -50, width: home.width, height: home.height)
        ] {
            h.displays = [.init(id: 1, frame: area, visibleFrame: area)]
            h.screenChanged()
            try await drain()
            XCTAssertEqual(c.roam.offset, 0)
            XCTAssertEqual(c.roam.verticalOffset, 0, "Screen reduction re-places from the saved corner, never old transient Y")
            XCTAssertEqual(c.surfaceFrame, c.homeFrame)
            XCTAssertEqual(c.savedPlacement, saved)
            XCTAssertEqual(h.defaults.writes.count, writes)
            let xRange = FloatingPetRoamState.offsetRange(home: try XCTUnwrap(c.homeFrame), visibleFrame: area, halfRange: 80)
            let yRange = FloatingPetRoamState.verticalOffsetRange(home: try XCTUnwrap(c.homeFrame), visibleFrame: area, halfRange: 80)
            companionStep(in: h)
            companionStep(after: 1, in: h)
            for _ in 0..<12 {
                companionStep(after: 0.2, in: h)
                let panel = try XCTUnwrap(c.surfaceFrame)
                XCTAssertTrue(area.contains(panel))
                XCTAssertEqual(panel.size, home.size)
                XCTAssertTrue(c.roam.isInside(xRange, vertical: yRange))
                XCTAssertEqual(h.defaults.writes.count, writes)
            }
            if area.size == home.size {
                XCTAssertNil(c.roam.locomotion, "No movement when the full panel fills the visible frame")
                XCTAssertEqual(c.roam.verticalOffset, 0)
                XCTAssertEqual(c.surfaceFrame, area)
            }
        }
    }

    @MainActor
    func testDiscreetNeverProducesSpontaneousWaveJumpOrGestureJournalAcrossLongIdleAndWalkArrivals() async throws {
        for walking in [false, true] {
            let pets = try await pets(library())
            let h = FloatingPetC1Harness()
            h.frame = .empty
            h.frequency = .discreet
            h.companionExpectations = true
            h.roamConfiguration.verticalHalfRange = 80
            h.walkAngle = 3 * .pi / 4
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            if walking { c.setRoams(true) }
            companionStep(in: h)
            for step in 1...1800 { // 360 s, beyond both maximum spontaneous gesture gaps.
                companionStep(after: 0.2, in: h)
                if step.isMultiple(of: 25) { h.tick() }
                XCTAssertNotEqual(c.content.acknowledgment?.row, .waving)
                XCTAssertNotEqual(c.content.acknowledgment?.row, .jumping)
                XCTAssertNil(c.content.cueMark)
            }
            XCTAssertTrue(log.log.entries.filter { $0.origin == .gesture }.isEmpty)
            XCTAssertTrue(h.frame.liveEvents.isEmpty)
            if walking {
                XCTAssertGreaterThan(log.log.entries.filter { $0.event == .walkFinished }.count, 5,
                                     "This control really crosses multiple walk arrivals, not only idle polls")
            } else {
                XCTAssertTrue(log.log.entries.isEmpty)
            }
        }
    }

    @MainActor
    func testAnonymousRolesRemainContinuousAndOnlyCompletionPublishesFiniteCueAndGraffiti() async throws {
        let cases: [(PetExpressionEvent, PetAgentRole?, PetAnimationState)] = [
            (.workStarted, nil, .running), (.workAdded, nil, .running),
            (.subagentActive, .review, .review), (.subagentActive, .planTest, .waiting),
            (.subagentActive, .other, .running), (.subagentCompleted, nil, .running),
            (.sessionOpened, nil, .running)
        ]
        for (kind, role, activityRow) in cases {
            let pets = try await pets(library())
            let h = FloatingPetC1Harness()
            h.completionReactions = true
            let log = PetActivityLogStore()
            let c = h.coordinator(pets, activityLog: log)
            defer { c.shutdown(); pets.shutdown() }
            c.setEnabled(true)
            try await waitUntil { c.isShowing }
            h.time = h.time.addingTimeInterval(1)
            h.generatedAt = h.time
            if let role { h.frame.sessions[0].children["synthetic"] = .init(role: role, work: h.time) }
            let facts = h.frame.sessions
            h.frame.liveEvents = [.init(kind: kind, at: h.time, token: 1, agentRole: role)]
            let completion = kind == .subagentCompleted
            if completion {
                h.frame.reactions = [.init(kind: .subagentCompleted, at: h.time, token: 1)]
            }
            h.activityChanges.send(())
            try await drain()
            XCTAssertEqual(c.content.acknowledgment?.state(at: h.time), completion ? .jumping : nil)
            XCTAssertEqual(c.content.cueMark, completion ? .celebrate : nil)
            XCTAssertNil(c.content.resumingCue)
            XCTAssertNil(c.content.resumingMark)
            XCTAssertNotEqual(c.content.cueMark, .attention)
            XCTAssertNotEqual(c.content.cueMark, .greeting)
            XCTAssertEqual(h.frame.sessions, facts)
            XCTAssertEqual(PetActivityResolver.resolve(
                frame: h.frame, generatedAt: h.generatedAt, pollIntervalSeconds: h.pollInterval, now: h.time
            ).state, activityRow)
            XCTAssertEqual(c.content.state, activityRow)
            XCTAssertEqual(h.frame.summary(now: h.time).count(.inputRequested), 0,
                           "Plan/Test is not a request for human input")
            let observed: PetActivityLogEvent = kind == .subagentActive ? .observedSubagent(role ?? .other) : .observed(kind)
            XCTAssertEqual(log.log.entries.filter { $0.surface == .watcher }.map(\.event), [observed])
            let operations = log.log.entries.filter { $0.surface == .desktop }.map(\.event)
            let continuouslyShown: PetActivityLogEvent = .poseShown(.running, .sessionLog)
            let baseMark: PetCueMark = activityRow == .review ? .review : activityRow == .waiting ? .wait : .work
            XCTAssertEqual(c.content.stateMark, baseMark)
            if completion {
                let cue = try XCTUnwrap(c.content.acknowledgment)
                XCTAssertTrue(operations.contains(.reactionStarted(.jumping, seconds: 3)))
                XCTAssertEqual(operations.first, continuouslyShown)
                XCTAssertEqual(operations.last, .poseInterrupted(.running, by: .copilot(.sessionLog)))
                XCTAssertNotNil(c.content.sheet?.frame(.jumping, index: cue.frameIndex(at: h.time)))
                h.time = cueEnd(cue).addingTimeInterval(0.001)
            } else {
                var expected = [
                    continuouslyShown,
                    .reactionNotUsed(kind == .sessionOpened ? .waveReserved : .continuousActivity)
                ]
                if activityRow != .running { expected.append(.poseReplaced(.running, by: activityRow)) }
                XCTAssertEqual(operations, expected, "The factual transition is recorded, never a finite reaction")
                XCTAssertNotNil(c.content.sheet?.frame(activityRow, index: 0))
                h.time = h.time.addingTimeInterval(20)
            }
            h.generatedAt = h.time
            h.tick()
            XCTAssertNil(c.content.acknowledgment)
            XCTAssertNil(c.content.cueMark)
            XCTAssertEqual(c.content.state, activityRow)
            XCTAssertEqual(c.content.stateMark, baseMark)
            if completion {
                XCTAssertEqual(log.log.entries.last { $0.surface == .desktop }?.event, .poseResumed(.running))
            }
        }
    }
}

@MainActor
private final class FloatingModelChoiceRequests {
    private(set) var calls: [PetExpressionQuery] = []
    private var continuation: CheckedContinuation<PetExpressionChoice?, Never>?
    func request(_ query: PetExpressionQuery) async -> PetExpressionChoice? {
        calls.append(query)
        return await withCheckedContinuation {
            XCTAssertNil(continuation, "Only one choice request can be in flight")
            continuation = $0
        }
    }
    func reply(_ choice: PetExpressionChoice?) {
        guard let held = continuation else { return XCTFail("Expected an in-flight synthetic choice request") }
        continuation = nil
        held.resume(returning: choice)
    }
    func replyAll() {
        let held = continuation
        continuation = nil
        held?.resume(returning: nil)
    }
}

@MainActor
private final class HeaderActivityExpressionRequests {
    private(set) var calls: [PetExpressionEvent] = []

    func request(_ event: PetExpressionEvent) async -> PetExpression? {
        calls.append(event)
        return .focus
    }
}

@MainActor
private final class FloatingPetC1Harness {
    nonisolated static let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    nonisolated static let roaming = FloatingPetRoamConfiguration(
        // Existing exact horizontal/drag tests retain the supported no-Y-room
        // fallback and 1× speed. Tests opt into variable speeds or Y explicitly.
        speed: 20, halfRange: 80, verticalHalfRange: 0,
        minimumWalk: 24, speedMultipliers: [1], pause: 1...1, initialPause: 1...1, maximumStep: 0.2
    )
    let defaults = FloatingPetC1Defaults()
    let activityChanges = PassthroughSubject<Void, Never>()
    let reduceMotionChanges = PassthroughSubject<Void, Never>()
    let notificationCenter = FloatingPetC1NotificationCenter(
        trackedName: NSApplication.didChangeScreenParametersNotification
    )
    var displays = [display(1, x: 0)]
    var mainID: CGDirectDisplayID? = 1
    var pointer = CGPoint(x: 100, y: 100)
    var buttonDown = false
    private var nonPrimaryButtonMask = 0
    var doubleClickInterval: TimeInterval = 0.5
    var reducesMotion = false
    var backfillInProgress = false
    var completionReactions = false
    var frequency: PetReactionFrequency = .discreet
    // Keep existing deadline/gesture fixtures at the supported three-second minimum.
    var minimumReactionDuration: TimeInterval = 3
    var companionExpectations = false
    var companionCoin = 0.0
    var companionPause = 6.0
    var roamConfiguration = FloatingPetC1Harness.roaming
    var walkAngle: Double = 0
    var randomRanges: [ClosedRange<Double>] = []
    var companionDrawCount: Int { randomRanges.filter { $0 == 0...1 }.count }
    var ambientLife = 3.0
    var ambientSamples = 0
    var statusOverride: PetAnimationState?
    var statusOverrideIsHealth = false
    var evidenceWindow: TimeInterval?
    var originBadges: () -> Bool = { true }
    var time = epoch
    var generatedAt: Date? = epoch
    var pollInterval = 1
    var frame = PetActivityFrame(
        sessions: [PetSessionActivityMarks(
            rootOpening: epoch.addingTimeInterval(-2), rootWork: epoch.addingTimeInterval(-1),
            latestEvent: epoch.addingTimeInterval(-1)
        )],
        ingestionPaused: false
    )
    var screenReads = 0
    var pointerReads = 0
    private(set) var primaryButtonReads = 0
    private(set) var buttonMaskReads = 0
    var presentationDates: [Date] = []
    var surfaces: [FloatingPetC1Surface] = []
    var tickerIntervals: [TimeInterval] = []
    var activeTicks: [Int: @MainActor () -> Void] = [:]
    private var activityTickIDs = Set<Int>()
    private var cueTickDates: [Int: Date] = [:]
    private var expectsActivityTicker = false
    var activeActivityTickCount: Int { activeTicks.keys.filter { activityTickIDs.contains($0) }.count }
    var activeCueDeadlines: [Date] {
        activeTicks.keys.filter { !activityTickIDs.contains($0) }.compactMap { cueTickDates[$0] }.sorted()
    }
    var oldTicks: [@MainActor () -> Void] = []
    var activitySubscriptions = 0
    var motionIntervals: [TimeInterval] = []
    var activeMotionTicks: [Int: @MainActor () -> Void] = [:]
    var oldMotionTicks: [@MainActor () -> Void] = []
    var reduceMotionSubscriptions = 0

    nonisolated static func display(_ id: CGDirectDisplayID, x: CGFloat) -> FloatingPetDisplay {
        let area = CGRect(x: x, y: 0, width: 1000, height: 800)
        return FloatingPetDisplay(id: id, frame: area, visibleFrame: area)
    }

    func coordinator(
        _ pets: PetController, activityLog: PetActivityLogStore? = nil, idleLease: PetAmbientIdleLease? = nil,
        suppliesButtonMask: Bool = true
    ) -> FloatingPetCoordinator {
        if let activityLog {
            activityLog.observeLiveEvents(frame.liveEvents)
            activityLog.observeLiveEvents(from: activityChanges
                .map { [weak self] _ in self?.frame.liveEvents ?? [] }
                .eraseToAnyPublisher())
        }
        let changes = activityChanges.handleEvents(
            receiveSubscription: { [weak self] _ in self?.activitySubscriptions += 1 },
            receiveCancel: { [weak self] in self?.activitySubscriptions -= 1 }
        ).eraseToAnyPublisher()
        let motionChanges = reduceMotionChanges.handleEvents(
            receiveSubscription: { [weak self] _ in self?.reduceMotionSubscriptions += 1 },
            receiveCancel: { [weak self] in self?.reduceMotionSubscriptions -= 1 }
        ).eraseToAnyPublisher()
        let readButtonMask: (@MainActor () -> Int)?
        if suppliesButtonMask {
            readButtonMask = { [unowned self] in
                buttonMaskReads += 1
                return (buttonDown ? 1 : 0) | nonPrimaryButtonMask
            }
        } else {
            readButtonMask = nil
        }
        return FloatingPetCoordinator(
            pets: pets,
            activity: FloatingPetActivitySource(
                presentation: { [unowned self] date in
                    presentationDates.append(date)
                    if let statusOverride {
                        return PetActivityPresentation(
                            state: statusOverride, headline: "Synthetic", detail: "Injected state",
                            isHealth: statusOverrideIsHealth
                        )
                    }
                    return PetActivityResolver.resolve(
                        frame: frame, generatedAt: generatedAt, pollIntervalSeconds: pollInterval, now: date,
                        acknowledgesCompletions: completionReactions, evidenceWindow: evidenceWindow
                    )
                },
                changes: changes,
                rhythmSnapshot: { [unowned self] in
                    generatedAt.map {
                        PetExpressionSnapshot(frame: frame, generatedAt: $0, backfillInProgress: backfillInProgress)
                    }
                },
                completionReactions: { [unowned self] in completionReactions },
                minimumReactionDuration: { [unowned self] in minimumReactionDuration },
                ambientInterval: { [unowned self] in frequency.ambientInterval },
                wandersOften: { [unowned self] in companionExpectations && frequency.wandersOften },
                decorativeSpacing: { [unowned self] in frequency.decorativeSpacing },
                showsCopilotBadge: { [unowned self] in originBadges() }
            ),
            defaults: defaults,
            screens: FloatingPetScreens(
                displays: { [unowned self] in screenReads += 1; return displays },
                mainDisplayID: { [unowned self] in mainID },
                pointer: { [unowned self] in pointerReads += 1; return pointer }
            ),
            notificationCenter: notificationCenter,
            makeSurface: { [unowned self] frame, _ in
                let surface = FloatingPetC1Surface(frame: frame)
                surfaces.append(surface)
                expectsActivityTicker = true
                return surface
            },
            ticker: { [unowned self] interval, tick in
                let id = tickerIntervals.count
                if expectsActivityTicker {
                    XCTAssertEqual(interval, 5, "A new surface's first ticker is its activity refresh")
                    activityTickIDs.insert(id)
                    expectsActivityTicker = false
                } else {
                    cueTickDates[id] = time.addingTimeInterval(interval)
                }
                tickerIntervals.append(interval)
                activeTicks[id] = tick
                oldTicks.append(tick)
                return AnyCancellable { [weak self] in self?.activeTicks[id] = nil }
            },
            now: { [unowned self] in time },
            motion: FloatingPetMotionEnvironment(
                ticker: { [unowned self] interval, tick in
                    let id = motionIntervals.count
                    motionIntervals.append(interval)
                    activeMotionTicks[id] = tick
                    oldMotionTicks.append(tick)
                    return AnyCancellable { [weak self] in self?.activeMotionTicks[id] = nil }
                },
                reduceMotion: { [unowned self] in reducesMotion },
                reduceMotionChanges: motionChanges,
                primaryButtonDown: { [unowned self] in primaryButtonReads += 1; return buttonDown },
                random: { [unowned self] range in
                    randomRanges.append(range)
                    if range == 0...1 { return companionCoin }
                    if range == 0...(2 * Double.pi) { return walkAngle }
                    if range == 6...10 { return companionPause }
                    if range == 3...10 {
                        ambientSamples += 1
                        return ambientLife
                    }
                    return range.lowerBound
                },
                roaming: roamConfiguration,
                doubleClickInterval: { [unowned self] in doubleClickInterval },
                pressedButtons: readButtonMask
            ),
            activityLog: activityLog, idleLease: idleLease
        )
    }

    func tick() {
        activeTicks.filter { activityTickIDs.contains($0.key) }.map(\.value).forEach { $0() }
    }
    func tickCue(after seconds: TimeInterval = 0) {
        time = time.addingTimeInterval(seconds)
        let cues = activeTicks.filter { !activityTickIDs.contains($0.key) }.map(\.value)
        XCTAssertLessThanOrEqual(cues.count, 1, "There must never be more than one live cue deadline")
        cues.forEach { $0() }
    }
    func deliverOldTicks() { oldTicks.forEach { $0() } }
    func setNonPrimaryButton(_ button: Int, down: Bool) {
        let bit = 1 << button
        if down { nonPrimaryButtonMask |= bit }
        else { nonPrimaryButtonMask &= ~bit }
    }
    func tickMotion(after seconds: TimeInterval = 0, interval: TimeInterval) {
        time = time.addingTimeInterval(seconds)
        let ticks = activeMotionTicks.filter { motionIntervals[$0.key] == interval }.map(\.value)
        ticks.forEach { $0() }
    }
    func probe(after seconds: TimeInterval = 0) {
        time = time.addingTimeInterval(seconds)
        let probes = activeMotionTicks.filter {
            let interval = motionIntervals[$0.key]
            return interval == FloatingPetClock.probeNearInterval || interval == FloatingPetClock.probeFarInterval
        }
        XCTAssertLessThanOrEqual(probes.count, 1, "Only one live pointer probe, including while following")
        probes.values.forEach { $0() }
    }
    func deliverOldMotionTicks() { oldMotionTicks.forEach { $0() } }
    func screenChanged() {
        notificationCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }
}

private enum FloatingPetC1Fixture {
    /// Raw top-down RGBA canonical atlas, no artwork or filesystem input.
    static func atlas(pixels: [(row: Int, frame: Int, x: Int, y: Int, alpha: UInt8)]) throws -> CGImage {
        let width = PetAtlasVersion.v1.canonicalWidth, height = PetAtlasVersion.v1.canonicalHeight
        var data = Data(repeating: 0, count: width * height * 4)
        for pixel in pixels {
            let x = pixel.frame * PetAtlas.cellWidth + pixel.x
            let y = pixel.row * PetAtlas.cellHeight + pixel.y
            data[(y * width + x) * 4 + 3] = pixel.alpha
        }
        return try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: XCTUnwrap(CGDataProvider(data: data as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    static func package(
        name: String = "Synthetic floating pet", damaged: Bool = false, sparse: Bool = false,
        rhythmRows: Bool = false, faintEdges: Bool = false, pointerRows: Bool = false
    ) throws -> ValidatedPetPackage {
        let png: Data
        if damaged {
            png = Data([1])
        } else if sparse || rhythmRows || faintEdges || pointerRows {
            var pixels: [(row: Int, frame: Int, x: Int, y: Int, alpha: UInt8)] = []
            for row in 0..<PetAtlasVersion.v1.rows {
                for frame in 0..<PetAtlas.columns {
                    for y in 96..<128 {
                        let xs: Range<Int>
                        if pointerRows && row == PetAnimationState.waving.row {
                            xs = 96..<128 // overlaps rest; also contains Wave-only pixels
                        } else if pointerRows && row == PetAnimationState.jumping.row {
                            xs = 96..<120 // overlaps rest and Wave, but leaves a Wave-only edge
                        } else {
                            xs = rhythmRows && row == PetAnimationState.running.row ? 16..<48 : 80..<112
                        }
                        for x in xs { pixels.append((row, frame, x, y, 255)) }
                    }
                    if faintEdges {
                        pixels.append((row, frame, 0, 0, 10))
                        pixels.append((row, frame, 191, 207, 26))
                    }
                }
            }
            let encoded = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                encoded as CFMutableData, "public.png" as CFString, 1, nil
            ))
            CGImageDestinationAddImage(destination, try atlas(pixels: pixels), nil)
            guard CGImageDestinationFinalize(destination) else { throw PetPackageError.imageDecodeFailed }
            png = encoded as Data
        } else {
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 96, height: 117, bitsPerComponent: 8, bytesPerRow: 96 * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 0.5))
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 117))
            let encoded = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                encoded as CFMutableData, "public.png" as CFString, 1, nil
            ))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
            guard CGImageDestinationFinalize(destination) else { throw PetPackageError.imageDecodeFailed }
            png = try PetSpriteCanonicalizer.canonicalize(
                encoded as Data, fileExtension: "png", declaredVersion: .v1,
                maxEncodedBytes: PetArchiveLimits.standard.maxImageBytes
            ).png
        }
        return ValidatedPetPackage(
            displayName: name, description: nil, packageIdentifier: nil,
            declaredLicense: nil, declaredCredit: nil, atlasVersion: .v1,
            sourceWidth: 96, sourceHeight: 117, canonicalPNG: png
        )
    }
}
