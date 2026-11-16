import Foundation
import XCTest
@testable import CAMCore

final class DetailCacheRegressionTests: XCTestCase {
    private func key(_ session: String, _ index: Int) -> InvocationKey {
        InvocationKey(sessionKey: session, callDigest: "synthetic-\(index)")
    }

    func testOrdinaryToolsInOtherSessionsDoNotEvictInvocationDetailsOrSpawnEvidence() throws {
        var cache = TransientDetailCache()
        let invocation = key("recent-session", 0)
        cache.recordToolStart(invocation, title: BoundedText("title"), assignment: BoundedText("assignment"))
        XCTAssertTrue(cache.recordInvocationStart(invocation, description: BoundedText("description")))
        for index in 0...MonitorSettings.maxRecentToolStarts {
            cache.recordToolStart(key("backfill-session", index),
                                  title: BoundedText("ordinary tool"), assignment: BoundedText("ordinary arguments"))
        }
        let detail = cache.details(for: invocation, startEverObserved: true)
        XCTAssertEqual(detail.description, .observed(try XCTUnwrap(BoundedText("description"))))
        XCTAssertEqual(detail.title, .observed(try XCTUnwrap(BoundedText("title"))))
        XCTAssertEqual(detail.assignment, .observed(try XCTUnwrap(BoundedText("assignment"))))
        XCTAssertTrue(cache.spawnObserved(for: invocation), "Tool-key churn must not erase started-invocation evidence")
        XCTAssertEqual(cache.details(for: key("backfill-session", 0), startEverObserved: false).title, .notCaptured)
    }

    func testPendingToolTextPreservesSpawnEvidenceAfterRecentToolKeyEviction() throws {
        let home = try SyntheticHome()
        var records = [
            event("tool.execution_start", ["toolCallId": "target-call",
                "arguments": ["description": "target title", "prompt": "target assignment"]])
        ]
        // Text-free starts evict the target's recent key without displacing its pending text.
        records += (0...MonitorSettings.maxRecentToolStarts).map { index in
            event("tool.execution_start", ["toolCallId": "unrelated-\(index)"])
        }
        records.append(event("subagent.started", [
            "toolCallId": "target-call", "agentDescription": "target description"
        ]))
        try home.events("session-a", records)
        let collector = home.collector(
            settings: MonitorSettings(maxRecordBytes: 4_096, maxBytesPerPass: 4 << 20)
        )
        let result = collector.runPass(now: home.now)
        XCTAssertFalse(result.moreWorkPending)
        let session = try XCTUnwrap(result.snapshot.sessions.first { $0.key == "session-a" })
        XCTAssertEqual(session.records, Int64(records.count))
        XCTAssertEqual(session.invocations.count, 1)
        let invocation = try XCTUnwrap(session.invocations.first)
        XCTAssertTrue(invocation.spawningToolStartObserved,
                      "Retained pending text proves the matching tool start was observed")
        XCTAssertEqual(invocation.agentDescription, .observed(try XCTUnwrap(BoundedText("target description"))))
        XCTAssertEqual(invocation.taskTitle, .observed(try XCTUnwrap(BoundedText("target title"))))
        XCTAssertEqual(invocation.assignment, .observed(try XCTUnwrap(BoundedText("target assignment"))))
    }

    func testPendingTextEvictionReportsDroppedNotAbsentOrReadBeforeRun() throws {
        var cache = TransientDetailCache()
        let dropped = key("session-a", 0)
        cache.recordToolStart(dropped, title: BoundedText("dropped title"), assignment: BoundedText("dropped task"))
        for index in 1...MonitorSettings.maxPendingToolTexts {
            cache.recordToolStart(key("session-b", index),
                                  title: BoundedText("pending title"), assignment: BoundedText("pending task"))
        }
        XCTAssertEqual(cache.details(for: dropped, startEverObserved: false).assignment, .notCaptured)
        XCTAssertTrue(cache.recordInvocationStart(dropped, description: BoundedText("kept description")))
        let detail = cache.details(for: dropped, startEverObserved: true)
        XCTAssertEqual(detail.description, .observed(try XCTUnwrap(BoundedText("kept description"))))
        XCTAssertEqual(detail.title, .droppedAtMemoryLimit)
        XCTAssertEqual(detail.assignment, .droppedAtMemoryLimit)
        XCTAssertTrue(cache.spawnObserved(for: dropped))

        let noText = key("session-a", -1)
        cache.recordToolStart(noText, title: nil, assignment: nil)
        XCTAssertTrue(cache.recordInvocationStart(noText, description: nil))
        XCTAssertEqual(cache.details(for: noText, startEverObserved: true).assignment, .notCaptured)
    }

    func testInvocationEntryEvictionDistinguishesDroppedFromHistoricalAndMissing() {
        var cache = TransientDetailCache()
        let oldest = key("recent-session", 0)
        cache.recordToolStart(oldest, title: BoundedText("title"), assignment: BoundedText("task"))
        _ = cache.recordInvocationStart(oldest, description: BoundedText("description"))
        for index in 0..<MonitorSettings.maxTransientDetailEntries {
            _ = cache.recordInvocationStart(key("backfill-session", index), description: BoundedText("new description"))
        }
        let dropped = cache.details(for: oldest, startEverObserved: true)
        XCTAssertEqual(dropped.description, .droppedAtMemoryLimit)
        XCTAssertEqual(dropped.title, .droppedAtMemoryLimit)
        XCTAssertEqual(dropped.assignment, .droppedAtMemoryLimit)
        XCTAssertTrue(cache.spawnObserved(for: oldest))
        XCTAssertEqual(cache.details(for: key("historical", 0), startEverObserved: true).title, .notRetained)
        XCTAssertEqual(cache.details(for: key("never-started", 0), startEverObserved: false).title, .notCaptured)
        cache.removeAll()
        XCTAssertFalse(cache.spawnObserved(for: oldest))
        XCTAssertEqual(cache.details(for: oldest, startEverObserved: true).title, .notRetained)
    }

    func testStartedKeyOverflowReportsUncertaintyAndResetClearsOverflowHistory() {
        var cache = TransientDetailCache()
        let oldest = key("session-a", 0)
        cache.recordToolStart(oldest, title: nil, assignment: nil)
        _ = cache.recordInvocationStart(oldest, description: nil)
        for index in 1...MonitorSettings.maxStartedInvocationKeys {
            _ = cache.recordInvocationStart(key("session-a", index), description: nil)
        }
        let unavailable = cache.details(for: oldest, startEverObserved: true)
        XCTAssertEqual(unavailable.description, .notRetainedOrDropped)
        XCTAssertEqual(unavailable.title, .notRetainedOrDropped)
        XCTAssertFalse(cache.spawnObserved(for: oldest))
        XCTAssertEqual(cache.details(for: key("never-started", 0), startEverObserved: false).title, .notCaptured)
        cache.removeAll()
        XCTAssertEqual(cache.details(for: oldest, startEverObserved: true).title, .notRetained)
    }

    func testLateToolStartJoinsOnlyMatchingSessionAndUpdatesSpawnEvidence() throws {
        var cache = TransientDetailCache()
        let a = key("session-a", 1)
        let b = key("session-b", 1)
        XCTAssertFalse(cache.recordInvocationStart(a, description: nil))
        XCTAssertFalse(cache.recordInvocationStart(b, description: nil))
        cache.recordToolStart(a, title: BoundedText("late title"), assignment: BoundedText("late task"))
        XCTAssertTrue(cache.spawnObserved(for: a))
        XCTAssertFalse(cache.spawnObserved(for: b))
        XCTAssertEqual(cache.details(for: a, startEverObserved: true).assignment,
                       .observed(try XCTUnwrap(BoundedText("late task"))))
        XCTAssertEqual(cache.details(for: b, startEverObserved: true).assignment, .notCaptured)
    }

    func testFIFOReinsertDoesNotUseStaleEvictionPositionAndChurnStaysBounded() {
        var map = BoundedFIFOMap<Int, String>(capacity: 2)
        map.set(1, "old")
        map.set(2, "second")
        XCTAssertEqual(map.remove(1), "old")
        map.set(1, "reinserted")
        map.set(3, "third")
        XCTAssertNil(map[2])
        XCTAssertEqual(map[1], "reinserted")
        XCTAssertEqual(map[3], "third")
        XCTAssertEqual(map.evictions, 1)
        for index in 0..<2_000 {
            _ = map.remove(1)
            map.set(1, "churn-\(index)")
            XCTAssertEqual(map.count, 2)
            XCTAssertEqual(map[3], "third")
        }
        map.set(4, "fourth")
        XCTAssertNil(map[3], "Churn must not evict the reinserted key by a stale sequence")
        XCTAssertEqual(map[1], "churn-1999")
        XCTAssertEqual(map.evictions, 2)
    }

    func testBackfillAcrossSessionsKeepsDetailsUntilRealInvocationEviction() throws {
        let home = try SyntheticHome()
        try home.events("recent", [
            event("tool.execution_start", ["toolCallId": "shared-call",
                "arguments": ["description": "recent title", "prompt": "recent task"]]),
            event("subagent.started", ["toolCallId": "shared-call", "agentDescription": "recent description"])
        ])
        let collector = home.collector(
            settings: MonitorSettings(maxRecordBytes: 4_096, maxBytesPerPass: 256 << 10), persistent: true
        )
        let initial = collector.runPass(now: home.now)
        XCTAssertEqual(initial.snapshot.store, .persistent)
        let ordinaryTools = (0...MonitorSettings.maxTransientDetailEntries).map { index in
            event("tool.execution_start", ["toolCallId": index == 0 ? "shared-call" : "ordinary-\(index)",
                "arguments": ["description": "ordinary tool", "prompt": String(repeating: "x", count: 200)]])
        }
        let backfill = try home.events("backfill", ordinaryTools)
        var result = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertTrue(result.moreWorkPending, "Exercise eviction across separate bounded passes")
        for pass in 2...30 where result.moreWorkPending {
            result = collector.runPass(now: home.now.addingTimeInterval(Double(pass)))
        }
        XCTAssertFalse(result.moreWorkPending)
        let recent = try XCTUnwrap(result.snapshot.sessions.first { $0.key == "recent" }?.invocations.first)
        XCTAssertEqual(recent.assignment, .observed(try XCTUnwrap(BoundedText("recent task"))))
        XCTAssertEqual(recent.taskTitle, .observed(try XCTUnwrap(BoundedText("recent title"))))
        XCTAssertTrue(recent.spawningToolStartObserved)

        let realStarts = (0..<MonitorSettings.maxTransientDetailEntries).map { index in
            event("subagent.started", ["toolCallId": "real-\(index)", "agentDescription": "backfilled description"])
        }
        try home.append(backfill, jsonLines(realStarts))
        result = collector.runPass(now: home.now.addingTimeInterval(31))
        for pass in 32...60 where result.moreWorkPending {
            result = collector.runPass(now: home.now.addingTimeInterval(Double(pass)))
        }
        XCTAssertFalse(result.moreWorkPending)
        let evicted = try XCTUnwrap(result.snapshot.sessions.first { $0.key == "recent" }?.invocations.first)
        XCTAssertEqual(evicted.agentDescription, .droppedAtMemoryLimit)
        XCTAssertEqual(evicted.taskTitle, .droppedAtMemoryLimit)
        XCTAssertEqual(evicted.assignment, .droppedAtMemoryLimit)
        XCTAssertTrue(evicted.spawningToolStartObserved)
        XCTAssertEqual(result.snapshot.sessions.first { $0.key == "backfill" }?.invocations.count,
                       MonitorSettings.maxTransientDetailEntries)
    }
}
