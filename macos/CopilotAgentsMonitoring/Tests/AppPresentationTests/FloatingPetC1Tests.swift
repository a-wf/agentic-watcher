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
    private func pets(_ store: PetLibraryStore) async throws -> PetController {
        let client = PetdexClient(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [FloatingPetC1BlockedTransport.self]
            configuration.urlCache = nil
            return configuration
        })
        let pets = PetController(store: store, client: client)
        try await waitUntil { pets.libraryLoaded }
        return pets
    }

    private func library(selected: Bool = true, damaged: Bool = false) async throws -> PetLibraryStore {
        let store = PetLibraryStore(location: .inMemory)
        _ = try await store.setShowsPet(false)
        _ = try await store.publish(
            FloatingPetC1Fixture.package(damaged: damaged), source: .localArchive,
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
        XCTAssertTrue(harness.activeTicks.isEmpty, file: file, line: line)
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
        XCTAssertEqual(coordinator.content.state, .running)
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
        try await waitUntil { coordinator.content.state == .waving }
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
        XCTAssertEqual(harness.pointerReads, 1, "Popover toggling must retain the chosen display")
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
        XCTAssertEqual(harness.pointerReads, 1, "Disconnect uses main, not current pointer")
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
        XCTAssertEqual(harness.pointerReads, 2)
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
    init(frame: CGRect) { frames = [frame] }
    func setFrame(_ frame: CGRect) { frames.append(frame) }
    func close() { closeCount += 1 }
}

@MainActor
private final class FloatingPetC1Harness {
    nonisolated static let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    let defaults = FloatingPetC1Defaults()
    let activityChanges = PassthroughSubject<Void, Never>()
    let notificationCenter = FloatingPetC1NotificationCenter(
        trackedName: NSApplication.didChangeScreenParametersNotification
    )
    var displays = [display(1, x: 0)]
    var mainID: CGDirectDisplayID? = 1
    var pointer = CGPoint(x: 100, y: 100)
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
    var oldTicks: [@MainActor () -> Void] = []
    var activitySubscriptions = 0

    nonisolated static func display(_ id: CGDirectDisplayID, x: CGFloat) -> FloatingPetDisplay {
        let area = CGRect(x: x, y: 0, width: 1000, height: 800)
        return FloatingPetDisplay(id: id, frame: area, visibleFrame: area)
    }

    func coordinator(_ pets: PetController) -> FloatingPetCoordinator {
        let changes = activityChanges.handleEvents(
            receiveSubscription: { [weak self] _ in self?.activitySubscriptions += 1 },
            receiveCancel: { [weak self] in self?.activitySubscriptions -= 1 }
        ).eraseToAnyPublisher()
        return FloatingPetCoordinator(
            pets: pets,
            activity: FloatingPetActivitySource(
                presentation: { [unowned self] date in
                    presentationDates.append(date)
                    return PetActivityResolver.resolve(
                        frame: frame, generatedAt: generatedAt, pollIntervalSeconds: pollInterval, now: date
                    )
                },
                changes: changes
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
                return surface
            },
            ticker: { [unowned self] interval, tick in
                let id = tickerIntervals.count
                tickerIntervals.append(interval)
                activeTicks[id] = tick
                oldTicks.append(tick)
                return AnyCancellable { [weak self] in self?.activeTicks[id] = nil }
            },
            now: { [unowned self] in time }
        )
    }

    func tick() { Array(activeTicks.values).forEach { $0() } }
    func deliverOldTicks() { oldTicks.forEach { $0() } }
    func screenChanged() {
        notificationCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }
}

private enum FloatingPetC1Fixture {
    static func package(name: String = "Synthetic floating pet", damaged: Bool = false) throws -> ValidatedPetPackage {
        let png: Data
        if damaged {
            png = Data([1])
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
