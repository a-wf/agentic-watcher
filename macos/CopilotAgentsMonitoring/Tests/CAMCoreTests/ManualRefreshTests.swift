import Foundation
import XCTest
@testable import CAMCore

final class ManualRefreshTests: XCTestCase {
    /// Callbacks are serialized by the service; the lock also protects reads
    /// on the test thread. No callback calls the synchronous service.stop().
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var snapshots: [MonitorSnapshot] = []
        private var completions: [(String, CollectorService.ScanCompletion)] = []

        func update(_ update: CollectorService.Update) -> Int {
            lock.lock()
            defer { lock.unlock() }
            snapshots.append(update.snapshot)
            events.append("update-\(snapshots.count)")
            return snapshots.count
        }

        func complete(_ id: String, _ result: CollectorService.ScanCompletion) {
            lock.lock()
            defer { lock.unlock() }
            completions.append((id, result))
            events.append(id)
        }

        func requested(_ id: String) {
            lock.lock()
            defer { lock.unlock() }
            events.append("request-\(id)")
        }

        func read() -> ([String], [MonitorSnapshot], [(String, CollectorService.ScanCompletion)]) {
            lock.lock()
            defer { lock.unlock() }
            return (events, snapshots, completions)
        }
    }

    private func service(
        home: SyntheticHome, settings: MonitorSettings = MonitorSettings(pollIntervalSeconds: 300),
        onUpdate: @escaping @Sendable (CollectorService.Update) -> Void
    ) -> CollectorService {
        // Even start() can access only this disposable home and memory store.
        let roots = home.roots
        return CollectorService(
            settings: settings, storeLocation: .inMemory,
            collectorFactory: { settings, location in
                Collector(roots: roots, settings: settings, storeLocation: location)
            },
            onUpdate: onUpdate
        )
    }

    func testRequestsBehindInFlightUpdateCoalesceAndCompleteOnlyAfterNextEmptyPass() throws {
        let home = try SyntheticHome(createRoots: false)
        let trace = Trace()
        let initial = expectation(description: "Initial update is held in flight")
        let done = expectation(description: "Both coalesced requests completed")
        done.expectedFulfillmentCount = 2
        done.assertForOverFulfill = true
        let gate = DispatchSemaphore(value: 0)
        let service = service(home: home) { update in
            if trace.update(update) == 1 {
                initial.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            }
        }
        defer { service.stop() }
        service.start()
        wait(for: [initial], timeout: 5)
        for id in ["first", "second"] {
            service.requestScan {
                trace.complete(id, $0)
                done.fulfill()
            }
        }
        XCTAssertEqual(trace.read().0, ["update-1"], "Unrelated held update cannot satisfy requests")
        gate.signal()
        wait(for: [done], timeout: 5)
        service.stop()
        let (events, snapshots, completions) = trace.read()
        XCTAssertEqual(events, ["update-1", "update-2", "first", "second"])
        XCTAssertEqual(snapshots.count, 2, "Two accepted requests share one queued pass")
        XCTAssertTrue(snapshots.allSatisfy { $0.sessions.isEmpty && $0.lastNewDataAt == nil })
        for (_, result) in completions {
            guard case .completed(let scannedAt) = result else {
                return XCTFail("Empty scans must complete successfully: \(result)")
            }
            XCTAssertEqual(scannedAt, snapshots.last?.generatedAt)
        }
    }

    func testUnchangedDataStillCompletesAndLaterRequestNeedsAnotherPass() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [event("session.start")])
        let trace = Trace()
        let initial = expectation(description: "Initial scan")
        let first = expectation(description: "Unchanged manual scan")
        let second = expectation(description: "Subsequent manual scan")
        first.assertForOverFulfill = true
        second.assertForOverFulfill = true
        let initialGate = DispatchSemaphore(value: 0)
        let firstCallbackGate = DispatchSemaphore(value: 0)
        let service = service(home: home) { update in
            if trace.update(update) == 1 {
                initial.fulfill()
                XCTAssertEqual(initialGate.wait(timeout: .now() + 5), .success)
            }
        }
        defer {
            initialGate.signal()
            firstCallbackGate.signal()
            service.stop()
        }
        service.start()
        wait(for: [initial], timeout: 5)
        trace.requested("first")
        service.requestScan {
            trace.complete("first", $0)
            first.fulfill()
            XCTAssertEqual(firstCallbackGate.wait(timeout: .now() + 5), .success)
        }
        XCTAssertEqual(trace.read().0, ["update-1", "request-first"],
                       "The held initial pass cannot complete a request queued behind it")
        initialGate.signal()
        wait(for: [first], timeout: 5)
        trace.requested("second")
        service.requestScan {
            trace.complete("second", $0)
            second.fulfill()
        }
        XCTAssertEqual(trace.read().0.last, "request-second")
        XCTAssertEqual(trace.read().2.map { $0.0 }, ["first"],
                       "The later request must wait until the first callback releases the service queue")
        firstCallbackGate.signal()
        wait(for: [second], timeout: 5)
        service.stop()
        let (events, snapshots, completions) = trace.read()
        XCTAssertEqual(completions.map { $0.0 }, ["first", "second"],
                       "Each manual request must complete exactly once and in request order")
        XCTAssertTrue(snapshots.allSatisfy { $0.sessions.first?.records == 1 })
        let ingestedAt = try XCTUnwrap(snapshots.first?.lastNewDataAt)
        XCTAssertTrue(snapshots.allSatisfy { $0.lastNewDataAt == ingestedAt },
                      "Completion feedback must not fabricate new-data activity")
        // Real FSEvents watchers on these synthetic roots may enqueue extra
        // unchanged passes. Match each callback to its causally preceding
        // publication, rather than assuming a global count or fixed index.
        let snapshotsByEvent = Dictionary(uniqueKeysWithValues:
            snapshots.enumerated().map { ("update-\($0.offset + 1)", $0.element) })
        var previousCompletionIndex = -1
        var previousPublicationIndex = -1
        for (id, result) in completions {
            guard case .completed(let scannedAt) = result else {
                return XCTFail("Expected unchanged scan completion, got \(result)")
            }
            let requestIndex = try XCTUnwrap(events.firstIndex(of: "request-\(id)"))
            let completionIndex = try XCTUnwrap(events.firstIndex(of: id))
            let publicationIndex = try XCTUnwrap(events[..<completionIndex].lastIndex {
                $0.hasPrefix("update-")
            })
            XCTAssertGreaterThan(requestIndex, previousCompletionIndex,
                                 "The later request is made only after the earlier completion")
            XCTAssertGreaterThan(publicationIndex, requestIndex,
                                 "A request cannot reuse a pass already published when it was queued")
            XCTAssertGreaterThan(publicationIndex, previousPublicationIndex,
                                 "The later manual request needs a later published pass")
            let published = try XCTUnwrap(snapshotsByEvent[events[publicationIndex]])
            XCTAssertEqual(scannedAt, published.generatedAt,
                           "Completion must identify the pass published immediately before its callback")
            previousCompletionIndex = completionIndex
            previousPublicationIndex = publicationIndex
        }
    }

    func testRequestsBeforeStartAndAfterStopReportNotRunningExactlyOnce() throws {
        let home = try SyntheticHome(createRoots: false)
        let trace = Trace()
        let before = expectation(description: "Not started")
        let initial = expectation(description: "Started before stopping")
        let after = expectation(description: "Stopped")
        let service = service(home: home) { update in
            trace.update(update)
            initial.fulfill()
        }
        defer { service.stop() }
        service.requestScan {
            trace.complete("before", $0)
            before.fulfill()
        }
        wait(for: [before], timeout: 5)
        XCTAssertTrue(trace.read().1.isEmpty, "A request before start must not scan")
        service.start()
        wait(for: [initial], timeout: 5)
        service.stop()
        service.requestScan {
            trace.complete("after", $0)
            after.fulfill()
        }
        wait(for: [after], timeout: 5)
        service.stop()
        let (_, snapshots, completions) = trace.read()
        XCTAssertEqual(snapshots.count, 1, "A request after stop must not scan")
        XCTAssertEqual(completions.map { $0.0 }, ["before", "after"])
        for (_, result) in completions {
            guard case .notRunning = result else { return XCTFail("Expected notRunning, got \(result)") }
        }
    }

    func testStopCancelsQueuedRequestWithoutPublishingAnotherUpdate() throws {
        let home = try SyntheticHome(createRoots: false)
        let trace = Trace()
        let initial = expectation(description: "Initial callback holds service queue")
        let stopEntered = expectation(description: "Stop caller entered")
        let stopped = expectation(description: "Stop returned")
        let cancelled = expectation(description: "Queued request cancelled")
        cancelled.assertForOverFulfill = true
        let stopFinished = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let service = service(home: home) { update in
            if trace.update(update) == 1 {
                initial.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            }
        }
        defer { service.stop() }
        service.start()
        wait(for: [initial], timeout: 5)
        service.requestScan {
            trace.complete("cancelled", $0)
            cancelled.fulfill()
        }
        DispatchQueue.global().async {
            stopEntered.fulfill()
            service.stop()
            stopFinished.signal()
            stopped.fulfill()
        }
        wait(for: [stopEntered], timeout: 5)
        // Give the stop caller a bounded opportunity to enqueue its sync block
        // behind requestScan while the service callback is held.
        XCTAssertEqual(stopFinished.wait(timeout: .now() + 0.1), .timedOut)
        XCTAssertEqual(trace.read().0, ["update-1"], "Held unrelated update cannot finish the request")
        gate.signal()
        wait(for: [cancelled, stopped], timeout: 5)
        let (events, _, completions) = trace.read()
        XCTAssertEqual(events, ["update-1", "cancelled"])
        XCTAssertEqual(completions.count, 1)
        guard case .cancelled = try XCTUnwrap(completions.first).1 else {
            return XCTFail("Stopping an accepted queued request must report cancellation")
        }
    }

    func testManualCompletionDoesNotWaitForAllBackfillAndAutomaticFollowupsRemain() throws {
        let home = try SyntheticHome()
        let records = (0..<300).map { _ in
            event("user.message", ["content": "synthetic", "padding": String(repeating: "x", count: 4_000)])
        }
        try home.events("session-a", records)
        let trace = Trace()
        let initial = expectation(description: "First bounded backfill pass")
        let done = expectation(description: "Manual bounded pass completes")
        let caughtUp = expectation(description: "Automatic backfill eventually completes")
        let gate = DispatchSemaphore(value: 0)
        let settings = MonitorSettings(maxRecordBytes: 8 << 10, maxBytesPerPass: 256 << 10,
                                       pollIntervalSeconds: 300)
        let service = service(home: home, settings: settings) { update in
            if trace.update(update) == 1 {
                initial.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            }
            if !update.snapshot.backfillInProgress { caughtUp.fulfill() }
        }
        defer { service.stop() }
        service.start()
        wait(for: [initial], timeout: 5)
        service.requestScan {
            trace.complete("manual", $0)
            done.fulfill()
        }
        gate.signal()
        wait(for: [done, caughtUp], timeout: 10, enforceOrder: true)
        service.stop()
        let (events, snapshots, completions) = trace.read()
        XCTAssertEqual(Array(events.prefix(3)), ["update-1", "update-2", "manual"])
        let manualSnapshot = try XCTUnwrap(snapshots.dropFirst().first)
        XCTAssertTrue(manualSnapshot.backfillInProgress, "Manual feedback confirms a pass, not all history")
        XCTAssertFalse(try XCTUnwrap(snapshots.last).backfillInProgress)
        XCTAssertEqual(snapshots.last?.sessions.first?.records, Int64(records.count))
        guard case .completed(let scannedAt) = try XCTUnwrap(completions.first).1 else {
            return XCTFail("Expected bounded manual scan completion")
        }
        XCTAssertEqual(scannedAt, manualSnapshot.generatedAt)
    }
}
