import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

// Synthetic/headless only: memory library/defaults, fake screens, surfaces,
// clock and a private NotificationCenter. Never create NSApplication/NSPanel,
// AppModel, a collector, an import dialog, artwork or a real transport.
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
        throw URLError(.timedOut)
    }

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
        selected: Bool = true, damaged: Bool = false, sparse: Bool = false
    ) async throws -> PetLibraryStore {
        let store = PetLibraryStore(location: .inMemory)
        _ = try await store.setShowsPet(false)
        _ = try await store.publish(
            FloatingPetC1Fixture.package(damaged: damaged, sparse: sparse), source: .localArchive,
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
        XCTAssertEqual(coordinator.content.state, .idle, "Working now rests visually without changing activity")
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
        XCTAssertEqual(harness.motionIntervals, [FloatingPetClock.probeFarInterval])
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
            let pausedFrame = coordinator.surfaceFrame
            harness.statusOverride = status
            harness.activityChanges.send(())
            try await waitUntil { !coordinator.isRoaming }
            XCTAssertNil(coordinator.roam.locomotion)
            XCTAssertEqual(coordinator.content.state, PetVisualRhythm.restState(for: status))
            harness.time = harness.time.addingTimeInterval(1000)
            harness.deliverOldMotionTicks()
            XCTAssertEqual(coordinator.surfaceFrame, pausedFrame)
            harness.statusOverride = .idle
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
    func testDesktopNineSecondLifeHandoffResumesSameFrameAndRetiresSingleDeadlineAtStartPlusTwelve() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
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
        try await publishLive(.workStarted, token: 1, after: 4, in: harness)
        let event = try XCTUnwrap(coordinator.content.acknowledgment)
        let resumed = try XCTUnwrap(coordinator.content.resumingCue)
        XCTAssertEqual(event.row, .running)
        XCTAssertEqual(event.duration, 3)
        XCTAssertEqual(resumed.row, .idle)
        XCTAssertEqual(resumed.duration, 9)
        XCTAssertEqual(idle.frameIndex(at: start.addingTimeInterval(4)),
                       resumed.frameIndex(at: start.addingTimeInterval(7)))
        XCTAssertEqual(harness.activeCueDeadlines, [start.addingTimeInterval(7)])
        XCTAssertEqual(harness.activeTicks.count, 2)
        let registrations = harness.tickerIntervals.count
        harness.tick()
        XCTAssertEqual(harness.tickerIntervals.count, registrations, "An unchanged activity pass cannot extend/rearm a cue")
        harness.time = start.addingTimeInterval(6.999)
        XCTAssertEqual(event.state(at: harness.time), .running)
        harness.time = start.addingTimeInterval(7)
        XCTAssertNil(event.state(at: harness.time))
        XCTAssertEqual(resumed.state(at: harness.time), .idle, "Published content enables an exact handoff without a tick")
        XCTAssertEqual(resumed.frameIndex(at: harness.time), idle.frameIndex(at: start.addingTimeInterval(4)))
        harness.tickCue()
        XCTAssertEqual(coordinator.content.acknowledgment, resumed)
        XCTAssertNil(coordinator.content.resumingCue)
        XCTAssertEqual(harness.activeCueDeadlines, [start.addingTimeInterval(12)], "Only five active seconds remain")
        XCTAssertEqual(harness.ambientSamples, 1, "Resume must not resample or restart the nine-second life")
        harness.time = start.addingTimeInterval(11.999)
        XCTAssertEqual(coordinator.content.acknowledgment?.state(at: harness.time), .idle)
        harness.time = start.addingTimeInterval(12)
        XCTAssertNil(coordinator.content.acknowledgment?.state(at: harness.time), "Exact A + 12 end")
        harness.tickCue()
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertNil(coordinator.content.resumingCue)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(harness.tickerIntervals, [5, 9, 3, 5], "One bounded check replaces the prior check at each handoff")
        XCTAssertEqual(coordinator.surfaceFrame, panelFrame)
        XCTAssertFalse(coordinator.isRoaming)
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertFalse(coordinator.capturesPointer)
        XCTAssertEqual(harness.frame.liveEvents.count, 1, "The only activity is the injected fresh committed event")
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
    }

    @MainActor
    func testDesktopProtectedLifePromotesLatestEventAtSingleDeadlineWithoutAnotherPoll() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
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
        let idle = try XCTUnwrap(coordinator.content.acknowledgment)
        try await publishLive(.subagentCompleted, token: 1, after: 0.5, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, idle, "The first three active seconds are protected")
        XCTAssertNil(coordinator.content.resumingCue)
        XCTAssertEqual(harness.activeCueDeadlines, [start.addingTimeInterval(3)])
        let registrations = harness.tickerIntervals.count
        try await publishLive(.sessionOpened, token: 2, after: 1.5, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment, idle)
        XCTAssertEqual(harness.activeCueDeadlines, [start.addingTimeInterval(3)])
        XCTAssertEqual(harness.tickerIntervals.count, registrations, "Replacing the pending event does not add timers")
        harness.time = start.addingTimeInterval(2.999)
        XCTAssertEqual(coordinator.content.acknowledgment?.state(at: harness.time), .idle)
        harness.time = start.addingTimeInterval(3)
        harness.tickCue()
        let event = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(event.row, .waving, "Latest fresh event wins over the older completion")
        XCTAssertEqual(event.startedAt, harness.time)
        XCTAssertEqual(event.duration, 3)
        XCTAssertEqual(harness.activeCueDeadlines, [start.addingTimeInterval(6)])
        XCTAssertEqual(coordinator.content.resumingCue?.frameIndex(at: start.addingTimeInterval(6)),
                       idle.frameIndex(at: start.addingTimeInterval(3)))
        harness.tickCue(after: 3)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .idle)
        XCTAssertNil(coordinator.content.resumingCue)
        XCTAssertEqual(harness.activeCueDeadlines, [start.addingTimeInterval(12)])
        harness.tickCue(after: 6)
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
                harness.frequency = .frequent
                harness.ambientLife = 9
                let coordinator = harness.coordinator(pets)
                defer { coordinator.shutdown(); pets.shutdown() }
                coordinator.setEnabled(true)
                try await waitUntil { coordinator.isShowing }
                harness.tick()
                for _ in 0..<4 { tickActivity(after: 5, in: harness) }
                let frame = try XCTUnwrap(coordinator.surfaceFrame)
                try await publishLive(.workStarted, token: 1, after: pausedBehindEvent ? 4 : 1, in: harness)
                XCTAssertEqual(coordinator.content.acknowledgment?.row, pausedBehindEvent ? .running : .idle)
                XCTAssertEqual(coordinator.content.resumingCue != nil, pausedBehindEvent)
                XCTAssertEqual(harness.activeCueDeadlines.count, 1)
                switch reason {
                case "occlusion": coordinator.content.isOccluded = true
                case "reduceMotion":
                    harness.reducesMotion = true
                    harness.reduceMotionChanges.send(())
                case "drag":
                    harness.buttonDown = true
                    XCTAssertTrue(coordinator.floatingPetDragBegan(at: CGPoint(x: frame.midX, y: frame.midY)))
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
                    coordinator.floatingPetDragEnded(at: CGPoint(x: frame.midX, y: frame.midY))
                    harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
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
            }
        }
    }

    @MainActor
    func testSharedFrequencyControlsDesktopEventBoundariesWithOneBoundedDeadline() async throws {
        for (frequency, gap) in [(PetReactionFrequency.discreet, 15.0), (.moderate, 8), (.frequent, 6)] {
            let pets = try await pets(library())
            let harness = FloatingPetC1Harness()
            harness.frequency = frequency
            let coordinator = harness.coordinator(pets)
            defer { coordinator.shutdown(); pets.shutdown() }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
            let frame = coordinator.surfaceFrame
            try await publishLive(.workStarted, token: 1, after: 1, in: harness)
            let first = try XCTUnwrap(coordinator.content.acknowledgment)
            try await publishLive(.workAdded, token: 2, after: gap - 0.001, in: harness)
            XCTAssertNil(coordinator.content.acknowledgment, "\(frequency): drop events just before the boundary")
            // Move presentation time across the boundary without inventing a
            // committed pass; the fresh event below belongs to the next pass.
            harness.time = harness.time.addingTimeInterval(0.001)
            harness.tick()
            harness.activityChanges.send(())
            try await drain()
            XCTAssertNil(coordinator.content.acknowledgment, "\(frequency): no replay when the boundary passes")
            try await publishLive(.sessionOpened, token: 3, after: 0, in: harness)
            XCTAssertEqual(coordinator.content.acknowledgment?.row, .waving, "\(frequency)")
            XCTAssertEqual(
                try XCTUnwrap(coordinator.content.acknowledgment).startedAt.timeIntervalSince(first.startedAt),
                gap, accuracy: 0.000001
            )
            XCTAssertEqual(coordinator.surfaceFrame, frame)
            XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
            XCTAssertEqual(harness.activeActivityTickCount, 1)
            XCTAssertEqual(harness.activeCueDeadlines, [harness.time.addingTimeInterval(3)])
            XCTAssertEqual(harness.activeTicks.count, 2, "One activity ticker and at most one bounded cue deadline")
            XCTAssertEqual(harness.motionIntervals, [FloatingPetClock.probeFarInterval])
            XCTAssertEqual(harness.surfaces.count, 1)
        }
    }

    @MainActor
    func testSharedAmbientFrequencyUsesActivityTicksPreservesWorkingAndYieldsToLiveEvent() async throws {
        for (frequency, gap) in [(PetReactionFrequency.discreet, 0.0), (.moderate, 45), (.frequent, 20)] {
            let pets = try await pets(library())
            let harness = FloatingPetC1Harness()
            harness.frequency = frequency
            harness.ambientLife = 9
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
                try await publishLive(.sessionOpened, token: 1, after: 4, in: harness)
                let event = try XCTUnwrap(coordinator.content.acknowledgment)
                XCTAssertEqual(event.row, .waving, "A fresh real event pauses an unprotected Idle life")
                XCTAssertEqual(event.startedAt, harness.time)
                XCTAssertNotNil(coordinator.content.resumingCue)
                harness.time = harness.time.addingTimeInterval(3)
                XCTAssertNil(event.state(at: harness.time), "Cue expiry does not need the next activity tick")
                harness.tick()
                XCTAssertEqual(coordinator.content.acknowledgment?.row, .idle, "Resume the remaining five seconds")
                XCTAssertNil(coordinator.content.resumingCue)
                harness.tickCue(after: 5)
                XCTAssertNil(coordinator.content.acknowledgment, "The resumed life ends at A + 12")
            }
            let factual = PetActivityResolver.resolve(
                frame: harness.frame, generatedAt: harness.generatedAt,
                pollIntervalSeconds: harness.pollInterval, now: harness.time
            )
            XCTAssertEqual(factual.headline, "Working")
            XCTAssertEqual(factual.state, .running)
            XCTAssertEqual(coordinator.content.state, .idle)
            XCTAssertFalse(coordinator.isRoaming, "Resting appearance never makes Working roam-eligible")
            XCTAssertFalse(coordinator.isDragging)
            XCTAssertFalse(coordinator.capturesPointer)
            XCTAssertEqual(coordinator.surfaceFrame, frame)
            XCTAssertNil(coordinator.savedPlacement)
            XCTAssertEqual(harness.activeActivityTickCount, 1, "Ambient retains the preexisting activity timer")
            XCTAssertTrue(harness.activeCueDeadlines.isEmpty, "Every bounded cue deadline retires")
            XCTAssertEqual(harness.motionIntervals, [FloatingPetClock.probeFarInterval])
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
            harness.frequency = .frequent
            let coordinator = harness.coordinator(pets)
            defer {
                if reason == "busy" { FloatingPetC1HeldTransport.fail() }
                coordinator.shutdown()
                pets.shutdown()
            }
            coordinator.setEnabled(true)
            try await waitUntil { coordinator.isShowing }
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
            XCTAssertNil(coordinator.content.acknowledgment, "\(reason) cancels the current ambient cycle")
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
            case "sheet":
                pets.select(selected)
                try await waitUntil { coordinator.isShowing }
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
            XCTAssertEqual(coordinator.content.acknowledgment?.row, .idle, reason)
            XCTAssertEqual(coordinator.content.acknowledgment?.startedAt, harness.time, reason)
            XCTAssertEqual(coordinator.surfaceFrame, frame)
            XCTAssertNil(coordinator.savedPlacement)
            XCTAssertTrue(coordinator.isEnabled)
            XCTAssertFalse(coordinator.roams)
            XCTAssertEqual(coordinator.size, .medium)
            XCTAssertEqual(harness.activeActivityTickCount, 1, "No accumulated activity timers after \(reason)")
            XCTAssertEqual(harness.activeCueDeadlines, [harness.time.addingTimeInterval(3)], reason)
            XCTAssertEqual(harness.activeTicks.count, 2, "One activity ticker plus one bounded deadline after \(reason)")
            XCTAssertEqual(harness.activeMotionTicks.count, 1, "Only one alpha probe after \(reason)")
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
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .idle)
        coordinator.setRoams(true)
        try await startWalking(coordinator, harness)
        XCTAssertNil(coordinator.content.acknowledgment, "An actual directional step cancels ambient")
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
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .idle)
        XCTAssertEqual(coordinator.content.acknowledgment?.startedAt, harness.time)
        XCTAssertNil(coordinator.savedPlacement, "Neither roaming nor ambient persists a new position")
        XCTAssertTrue(harness.frame.liveEvents.isEmpty)
        XCTAssertTrue(harness.frame.reactions.isEmpty)
    }

    @MainActor
    func testRhythmWorkingRestsAndLiveWorkExpiresBeforePollingWithoutEnablingRoaming() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        coordinator.setRoams(true)
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertFalse(coordinator.isRoaming, "Calm appearance must not turn factual Working into roam eligibility")
        try await publishLive(.workStarted, token: 1, after: 1, in: harness)
        let cue = try XCTUnwrap(coordinator.content.acknowledgment)
        XCTAssertEqual(cue.row, .running)
        XCTAssertEqual(cue.startedAt, harness.time)
        XCTAssertEqual(cue.frameIndex(at: harness.time), 0)
        XCTAssertEqual(coordinator.content.state, .idle, "The live row is a bounded overlay, not factual state")
        XCTAssertFalse(coordinator.isRoaming)
        let frame = coordinator.surfaceFrame
        harness.time = harness.time.addingTimeInterval(3.001)
        XCTAssertNil(cue.state(at: harness.time), "Pure expiry must not wait for the five-second ticker")
        XCTAssertEqual(coordinator.content.acknowledgment, cue, "No activity tick has occurred")
        harness.deliverOldMotionTicks()
        XCTAssertEqual(coordinator.surfaceFrame, frame)
        XCTAssertFalse(coordinator.isRoaming)
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment)
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
        XCTAssertEqual(harness.tickerIntervals, [5, 3], "One bounded end check, not a new repeating animation timer")
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertEqual(harness.motionIntervals, [FloatingPetClock.probeFarInterval],
                       "Ongoing work starts only alpha probing, never a roaming/cue timer")
    }

    @MainActor
    func testRhythmFirstAndReopenedDesktopBaselineHiddenEventsRatherThanReplay() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        harness.frame.liveEvents = [.init(kind: .workStarted, at: harness.time, token: 1)]
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment, "Initial eligible live data is still a baseline")
        try await publishLive(.workAdded, token: 2, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .running)
        coordinator.setEnabled(false)
        assertHidden(coordinator, harness)
        XCTAssertNil(coordinator.content.acknowledgment, "Closing cancels the in-progress cycle")
        try await publishLive(.sessionOpened, token: 3, after: 20, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment)
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment, "An event arriving while absent is not replayed")
        harness.activityChanges.send(())
        harness.tick()
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment, "Duplicate callbacks do not make an acknowledgment")
        try await publishLive(.sessionOpened, token: 4, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .waving)
        XCTAssertEqual(harness.surfaces.count, 2)
        XCTAssertEqual(harness.surfaces.first?.closeCount, 1)
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertEqual(harness.activeCueDeadlines, [harness.time.addingTimeInterval(3)])
    }

    @MainActor
    func testRhythmCompletionOptInCancelsOnDisableAndNeverChangesWorkingOrQueuesLowerPriority() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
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
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .jumping)
        XCTAssertEqual(coordinator.content.acknowledgment?.duration, 3)
        let factual = PetActivityResolver.resolve(
            frame: harness.frame, generatedAt: harness.generatedAt,
            pollIntervalSeconds: 5, now: harness.time, acknowledgesCompletions: true
        )
        XCTAssertEqual(factual.state, .running)
        XCTAssertEqual(factual.headline, "Working")
        XCTAssertTrue(factual.detail.contains("work continues"))
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.working), 1)
        XCTAssertEqual(harness.frame.summary(now: harness.time).count(.idle), 0)
        try await publishLive(.workAdded, token: 3, after: 0.1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .jumping, "No queue, replacement or extension")
        harness.completionReactions = false
        harness.activityChanges.send(())
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment)
        harness.completionReactions = true
        harness.time = harness.time.addingTimeInterval(16)
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment, "Neither the completion nor work cue can replay")
        try await publishLive(.subagentCompleted, token: 4, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .jumping)
        XCTAssertEqual(coordinator.content.state, .idle)
    }

    @MainActor
    func testRhythmReduceMotionOcclusionAndBackfillCancelAndDiscardWithRoamingOff() async throws {
        let pets = try await pets(library())
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        XCTAssertFalse(coordinator.roams)
        XCTAssertEqual(harness.reduceMotionSubscriptions, 1)
        var token: UInt64 = 0
        for reason in ["reduceMotion", "occlusion", "backfill"] {
            token += 1
            try await publishLive(.workStarted, token: token, after: 16, in: harness)
            XCTAssertNotNil(coordinator.content.acknowledgment, reason)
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
            XCTAssertNil(coordinator.content.acknowledgment, "Current cycle cancels for \(reason)")
            token += 1
            try await publishLive(.workAdded, token: token, after: 1, in: harness)
            XCTAssertNil(coordinator.content.acknowledgment, reason)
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
        XCTAssertEqual(coordinator.content.state, .idle)
        XCTAssertEqual(harness.tickerIntervals.first, 5)
        XCTAssertTrue(harness.tickerIntervals.dropFirst().allSatisfy { $0 == 3 }, "Only bounded event end checks")
        XCTAssertEqual(harness.activeActivityTickCount, 1)
        XCTAssertTrue(harness.activeCueDeadlines.isEmpty)
        XCTAssertEqual(harness.motionIntervals, [FloatingPetClock.probeFarInterval])
    }

    @MainActor
    func testRhythmHoverAndDragCancelAndConsumeEventsWithoutReplayOnRelease() async throws {
        let pets = try await pets(library(sparse: true))
        let harness = FloatingPetC1Harness()
        let coordinator = harness.coordinator(pets)
        defer { coordinator.shutdown(); pets.shutdown() }
        coordinator.setEnabled(true)
        try await waitUntil { coordinator.isShowing }
        try await publishLive(.workStarted, token: 1, after: 1, in: harness)
        XCTAssertNotNil(coordinator.content.acknowledgment)
        let frame = try XCTUnwrap(coordinator.surfaceFrame)
        harness.pointer = CGPoint(x: frame.midX, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeFarInterval)
        XCTAssertTrue(coordinator.capturesPointer)
        XCTAssertNil(coordinator.content.acknowledgment, "Hover cancels an active cue")
        try await publishLive(.workAdded, token: 2, after: 1, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment, "Hover consumes live tokens")
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: harness.pointer))
        XCTAssertTrue(coordinator.isDragging)
        try await publishLive(.workStarted, token: 3, after: 1, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment, "Dragging consumes live tokens")
        harness.buttonDown = false
        coordinator.floatingPetDragEnded(at: harness.pointer)
        harness.pointer = CGPoint(x: frame.maxX + 200, y: frame.midY)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertFalse(coordinator.capturesPointer)
        harness.time = harness.time.addingTimeInterval(16)
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment, "Release/hover exit cannot replay")
        try await publishLive(.workAdded, token: 4, after: 1, in: harness)
        XCTAssertNotNil(coordinator.content.acknowledgment)
        // Direct headless drag delivery also cancels without requiring a prior hover.
        harness.buttonDown = true
        XCTAssertTrue(coordinator.floatingPetDragBegan(at: CGPoint(x: frame.midX, y: frame.midY)))
        XCTAssertNil(coordinator.content.acknowledgment)
    }

    @MainActor
    func testRhythmBusyImportDiscardsCuesUntilSyntheticWorkerUnwinds() async throws {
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
        try await publishLive(.workStarted, token: 1, after: 1, in: harness)
        XCTAssertNotNil(coordinator.content.acknowledgment)
        // Existing in-process URLProtocol sentinel; no transport reaches a provider.
        pets.urlText = "https://petdex.dev/pets/synthetic-pet"
        pets.lookUp()
        XCTAssertTrue(pets.isBusy)
        try await waitUntil { FloatingPetC1HeldTransport.isHolding }
        try await drain()
        XCTAssertNil(coordinator.content.acknowledgment, "Busy cancels the active cycle")
        try await publishLive(.workAdded, token: 2, after: 1, in: harness)
        XCTAssertNil(coordinator.content.acknowledgment)
        FloatingPetC1HeldTransport.fail()
        try await waitUntil { !pets.isBusy }
        try await drain()
        harness.time = harness.time.addingTimeInterval(16)
        harness.tick()
        XCTAssertNil(coordinator.content.acknowledgment, "Worker recovery must not replay blocked tokens")
        try await publishLive(.workStarted, token: 3, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .running)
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
        XCTAssertFalse(coordinator.capturesPointer, "Factual Working must use the calm Idle mask")
        try await publishLive(.workStarted, token: 1, after: 1, in: harness)
        XCTAssertEqual(coordinator.content.acknowledgment?.row, .running)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.capturesPointer, "A live cue uses its own effective row")
        XCTAssertNil(coordinator.content.acknowledgment, "The resulting hover suppresses the cue")
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.capturesPointer, "Returning to rest drops the cue-only hit region")
        harness.time = harness.time.addingTimeInterval(16)
        harness.tick()
        try await publishLive(.workAdded, token: 2, after: 1, in: harness)
        let cue = try XCTUnwrap(coordinator.content.acknowledgment)
        harness.time = harness.time.addingTimeInterval(3.001)
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertFalse(coordinator.capturesPointer, "Expired cue mask reverts before the five-second activity tick")
        XCTAssertEqual(coordinator.content.acknowledgment, cue, "No activity poll has retired the stored cue yet")
        harness.pointer = idleOnly
        harness.tickMotion(interval: FloatingPetClock.probeNearInterval)
        XCTAssertTrue(coordinator.capturesPointer, "Rest keeps its own opaque region")
        XCTAssertNil(coordinator.content.acknowledgment)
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
                    let state = PetActivityResolver.resolve(
                        frame: harness.frame, generatedAt: harness.generatedAt,
                        pollIntervalSeconds: harness.pollInterval, now: date
                    ).state
                    return state != .waiting && state != .failed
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

@MainActor
private final class FloatingPetC1Harness {
    nonisolated static let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    nonisolated static let roaming = FloatingPetRoamConfiguration(
        speed: 20, halfRange: 80, minimumWalk: 24, pause: 1...1, initialPause: 1...1, maximumStep: 0.2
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
    var reducesMotion = false
    var backfillInProgress = false
    var completionReactions = false
    var frequency: PetReactionFrequency = .discreet
    var ambientLife = 3.0
    var ambientSamples = 0
    var statusOverride: PetAnimationState?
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

    func coordinator(_ pets: PetController) -> FloatingPetCoordinator {
        let changes = activityChanges.handleEvents(
            receiveSubscription: { [weak self] _ in self?.activitySubscriptions += 1 },
            receiveCancel: { [weak self] in self?.activitySubscriptions -= 1 }
        ).eraseToAnyPublisher()
        let motionChanges = reduceMotionChanges.handleEvents(
            receiveSubscription: { [weak self] _ in self?.reduceMotionSubscriptions += 1 },
            receiveCancel: { [weak self] in self?.reduceMotionSubscriptions -= 1 }
        ).eraseToAnyPublisher()
        return FloatingPetCoordinator(
            pets: pets,
            activity: FloatingPetActivitySource(
                presentation: { [unowned self] date in
                    presentationDates.append(date)
                    if let statusOverride {
                        return PetActivityPresentation(state: statusOverride, headline: "Synthetic", detail: "Injected state")
                    }
                    return PetActivityResolver.resolve(
                        frame: frame, generatedAt: generatedAt, pollIntervalSeconds: pollInterval, now: date,
                        acknowledgesCompletions: completionReactions
                    )
                },
                changes: changes,
                rhythmSnapshot: { [unowned self] in
                    generatedAt.map {
                        PetExpressionSnapshot(frame: frame, generatedAt: $0, backfillInProgress: backfillInProgress)
                    }
                },
                completionReactions: { [unowned self] in completionReactions },
                reactionCooldown: { [unowned self] in frequency.cooldown },
                ambientInterval: { [unowned self] in frequency.ambientInterval }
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
                primaryButtonDown: { [unowned self] in buttonDown },
                random: { [unowned self] range in
                    if range == 3...10 {
                        ambientSamples += 1
                        return ambientLife
                    }
                    return range.lowerBound
                },
                roaming: Self.roaming
            )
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
    func tickMotion(after seconds: TimeInterval = 0, interval: TimeInterval) {
        time = time.addingTimeInterval(seconds)
        let ticks = activeMotionTicks.filter { motionIntervals[$0.key] == interval }.map(\.value)
        ticks.forEach { $0() }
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
        rhythmRows: Bool = false
    ) throws -> ValidatedPetPackage {
        let png: Data
        if damaged {
            png = Data([1])
        } else if sparse || rhythmRows {
            var pixels: [(row: Int, frame: Int, x: Int, y: Int, alpha: UInt8)] = []
            for row in 0..<PetAtlasVersion.v1.rows {
                for frame in 0..<PetAtlas.columns {
                    for y in 96..<128 {
                        let xs = rhythmRows && row == PetAnimationState.running.row ? 16..<48 : 80..<112
                        for x in xs { pixels.append((row, frame, x, y, 255)) }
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
