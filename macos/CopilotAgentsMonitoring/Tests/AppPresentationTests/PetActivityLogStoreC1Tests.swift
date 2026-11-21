import Combine
import Foundation
import SwiftUI
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

// No GUI host/AppModel: exercise the real published store, Clear, view-body
// construction and the exact row accessibility text used by SwiftUI.
final class PetActivityLogStoreC1Tests: XCTestCase {
    @MainActor
    func testSnapshotPublisherRecordsSynchronouslyBeforeSurfaceDecisionsAndStopsAtShutdown() async {
        let snapshots = CurrentValueSubject<[PetLiveEvent], Never>([])
        let store = PetActivityLogStore()
        store.observeLiveEvents(from: snapshots.eraseToAnyPublisher())
        let at = Date(timeIntervalSinceReferenceDate: 0)
        var observedBeforeSurface: [PetActivityLogEvent] = []
        // Real surfaces read on the next main turn (receive(on:) or SwiftUI
        // onChange), not from a competing synchronous subject sink. Combine
        // does not promise subscription-order delivery to subject sinks.
        let surface = snapshots.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { _ in
                observedBeforeSurface = store.log.entries.map(\.event)
                store.record(.reactionStarted(.running), surface: .header, at: at, liveTokens: [1])
            }
        snapshots.send([.init(kind: .workStarted, at: at, token: 1)])
        XCTAssertEqual(store.log.entries.map(\.event), [.observed(.workStarted)], "The store consumes before send returns")
        for _ in 0..<16 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            await Task.yield()
        }
        XCTAssertEqual(observedBeforeSurface, [.observed(.workStarted)])
        XCTAssertEqual(store.log.entries.map(\.event), [.observed(.workStarted), .reactionStarted(.running)])
        XCTAssertEqual(store.log.entries.last?.links, [1])
        surface.cancel()
        let saved = store.log.entries
        store.shutdown()
        store.shutdown()
        snapshots.send([.init(kind: .workAdded, at: at, token: 2)])
        XCTAssertEqual(store.log.entries, saved)
    }

    @MainActor
    func testUnchangedSnapshotsEmptyReportsAndRepeatedClearDoNotPublish() {
        let store = PetActivityLogStore()
        let at = Date(timeIntervalSinceReferenceDate: 0)
        let events = [PetLiveEvent(kind: .workStarted, at: at, token: 1)]
        var publications = 0
        let subscription = store.$log.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel() }
        store.observeLiveEvents([])
        store.record([], surface: .header)
        store.clearEntries()
        XCTAssertEqual(publications, 0)
        store.observeLiveEvents(events)
        XCTAssertEqual(publications, 1)
        for _ in 0..<1_000 { store.observeLiveEvents(events); store.record([], surface: .header) }
        XCTAssertEqual(publications, 1)
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        rhythm.observe(
            .init(frame: .init(sessions: [], ingestionPaused: false), generatedAt: at, backfillInProgress: false),
            factualState: .idle, completionReactions: false, canAnimate: true, now: at
        )
        rhythm.observe(
            .init(frame: .init(sessions: [], ingestionPaused: false, liveEvents: events),
                  generatedAt: at.addingTimeInterval(1), backfillInProgress: false),
            factualState: .idle, completionReactions: false, canAnimate: true, now: at.addingTimeInterval(1)
        )
        let reports = rhythm.takeReports()
        XCTAssertEqual(reports.count, 2)
        store.record(reports, surface: .header)
        XCTAssertEqual(publications, 2, "A decision batch causes one publication, not one per row")
        XCTAssertEqual(store.log.entries.count, 3)
        store.clearEntries()
        XCTAssertEqual(publications, 3)
        store.clearEntries()
        store.observeLiveEvents(events)
        XCTAssertEqual(publications, 3)
        XCTAssertEqual(store.log.liveCursor, 1)
        store.observeLiveEvents([.init(kind: .workAdded, at: at, token: 2)])
        XCTAssertEqual(store.log.entries.first?.sequence, 4)
        XCTAssertEqual(publications, 4)
        XCTAssertTrue(PetActivityLogStore().log.entries.isEmpty)
    }

    @MainActor
    func testAccessibilityUsesActualStagesAndOnlyLogSequencesAndClearProducesUnlinkedWording() throws {
        let store = PetActivityLogStore()
        let at = Date(timeIntervalSinceReferenceDate: 0)
        store.observeLiveEvents([.init(kind: .workStarted, at: at, token: 999_999)])
        store.record(.reactionStarted(.running), surface: .header, at: at, liveTokens: [999_999])
        let applied = try XCTUnwrap(store.log.entries.last)
        let text = PetActivityLogSection.accessibilityText(applied)
        XCTAssertTrue(text.contains("Header pet. Copilot. Applied"))
        XCTAssertTrue(text.contains("what was drawn is not recorded"))
        XCTAssertTrue(text.contains("From #2."))
        XCTAssertFalse(text.contains("999999"), "Anonymous collector tokens are never user-visible IDs")
        XCTAssertEqual(PetActivityLogSection.linkText(applied), "From #2.")
        let observed = store.log.entries[1]
        XCTAssertTrue(PetActivityLogSection.accessibilityText(observed).contains("Observed"))
        let gap = store.log.entries[0]
        XCTAssertTrue(PetActivityLogSection.accessibilityText(gap).contains("Not sampled"))
        XCTAssertNil(PetActivityLogSection.linkText(gap))
        store.clearEntries()
        store.record(.accentAnswered(.noValidAnswer), surface: .shared, at: at, liveTokens: [999_999])
        let late = try XCTUnwrap(store.log.entries.last)
        XCTAssertEqual(PetActivityLogSection.linkText(late), "Its observed event is no longer listed.")
        XCTAssertTrue(PetActivityLogSection.accessibilityText(late).contains("No valid local-model answer"))
        XCTAssertFalse(PetActivityLogSection.accessibilityText(late).contains("From #"))
    }

    @MainActor
    func testConstructingEmptyAndLiveSectionBodiesDoesNotRecordOrPublishActivity() {
        let store = PetActivityLogStore()
        var publications = 0
        let subscription = store.$log.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel() }
        let section = PetActivityLogSection(store: store)
        _ = section.body
        XCTAssertTrue(store.log.entries.isEmpty)
        XCTAssertEqual(publications, 0)
        store.record(.manualStarted(.review), surface: .desktop, at: .distantPast)
        let entries = store.log.entries
        for _ in 0..<100 { _ = section.body }
        XCTAssertEqual(store.log.entries, entries)
        XCTAssertEqual(publications, 1)
        store.clearEntries()
        _ = section.body
        XCTAssertTrue(store.log.entries.isEmpty)
        XCTAssertEqual(publications, 2)
        // Native insertion, scrolling, Clear button routing and VoiceOver
        // traversal require manual validation; no pixels are claimed here.
    }
}
