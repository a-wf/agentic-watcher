import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class UsageLaneCollectorRegressionTests: XCTestCase {
    private let laneKey = "session-a/events.jsonl"

    private func fileStat(_ source: URL) throws -> FileStat {
        var info = stat()
        guard lstat(source.path, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return FileStat(info)
    }

    private func overwriteInPlace(_ source: URL, with bytes: Data, truncate: Bool = false) throws {
        let writer = try FileHandle(forWritingTo: source)
        defer { try? writer.close() }
        if truncate { try writer.truncate(atOffset: 0) }
        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: bytes)
    }

    private func lane(_ store: AggregateStore) throws -> UsageLaneCursor {
        try XCTUnwrap(store.loadUsageLaneCursors()[laneKey])
    }

    func testTruncationToZeroAndRewriteRetainPriorUsageAndDedupeReplayedRecords() throws {
        // Cover both an observed empty generation and a truncate/rewrite
        // entirely between polls. Neither operation changes the inode.
        for scanWhileEmpty in [false, true] {
            let home = try SyntheticHome()
            let old = usageRecord(["apiCallId": "old-call", "inputTokens": 10, "outputTokens": 2])
            let new = usageRecord(["apiCallId": "new-call", "inputTokens": 30, "outputTokens": 4])
            let source = try home.events("session-a", [old])
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: home.now)
            let store = try AggregateStore(location: .directory(home.storeURL))
            let before = try lane(store)
            XCTAssertEqual(before.cursor.generation, 1)

            try overwriteInPlace(source, with: Data(), truncate: true)
            if scanWhileEmpty {
                _ = collector.runPass(now: home.now.addingTimeInterval(1))
                let empty = try lane(store)
                XCTAssertEqual(empty.cursor.generation, before.cursor.generation + 1)
                XCTAssertEqual(empty.cursor.offset, 0)
                XCTAssertEqual(empty.counters, UsageLaneCounters())
                XCTAssertEqual(collector.tokenUsage(period: .total, now: home.now).totals.displayedTokens, 12)
            }
            // Different prefix detects the rewrite even when the new file is
            // larger than the previously committed file.
            let replacement = try jsonLines([new, old])
            try overwriteInPlace(source, with: replacement)
            _ = collector.runPass(now: home.now.addingTimeInterval(2))
            let after = try lane(store)
            let snapshot = collector.tokenUsage(period: .total, now: home.now)
            XCTAssertEqual(after.cursor.identity, before.cursor.identity)
            XCTAssertEqual(after.cursor.generation, before.cursor.generation + 1)
            XCTAssertEqual(after.cursor.generationResets, 1)
            XCTAssertEqual(after.cursor.offset, Int64(replacement.count))
            XCTAssertEqual(after.counters.records, 2)
            XCTAssertEqual(after.counters.accepted, 1)
            XCTAssertEqual(after.counters.duplicates, 1)
            XCTAssertEqual(snapshot.lane.state, .caughtUp)
            XCTAssertEqual(snapshot.totals.calls, 2)
            XCTAssertEqual(snapshot.totals.displayedTokens, 46)
            let repeated = collector.runPass(now: home.now.addingTimeInterval(3))
            XCTAssertFalse(repeated.committedNewData)
            XCTAssertEqual(try lane(store), after)
        }
    }

    func testSameInodeSameSizeRewriteChecksCTimeEvenWhenMTimeIsRestored() throws {
        for restoreMTime in [false, true] {
            let home = try SyntheticHome()
            let original = try jsonLines([usageRecord([
                "apiCallId": "call-one", "inputTokens": 10, "outputTokens": 2
            ])])
            let replacement = try jsonLines([usageRecord([
                "apiCallId": "call-two", "inputTokens": 30, "outputTokens": 4
            ])])
            XCTAssertEqual(replacement.count, original.count)
            let source = try home.write(".copilot/session-state/session-a/events.jsonl", original)
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: home.now)
            let store = try AggregateStore(location: .directory(home.storeURL))
            let before = try lane(store)
            let oldStat = try fileStat(source)
            try overwriteInPlace(source, with: replacement)
            try home.setModified(source, restoreMTime ? oldStat.modified : home.now.addingTimeInterval(1))
            let changed = try fileStat(source)
            XCTAssertEqual(changed.identity, oldStat.identity)
            XCTAssertEqual(changed.size, oldStat.size)
            XCTAssertNotEqual(changed.changeTimeNanos, before.cursor.changeTimeNanos)
            if restoreMTime { XCTAssertEqual(changed.modified, oldStat.modified) }
            _ = collector.runPass(now: home.now.addingTimeInterval(2))
            let rewritten = try lane(store)
            XCTAssertEqual(rewritten.cursor.generation, before.cursor.generation + 1)
            XCTAssertEqual(rewritten.cursor.changeTimeNanos, changed.changeTimeNanos)
            XCTAssertEqual(rewritten.counters.accepted, 1)
            XCTAssertEqual(collector.tokenUsage(period: .total, now: home.now).totals.displayedTokens, 46)

            // Replaying the original identity in yet another same-size
            // generation must not add its tokens a second time.
            try overwriteInPlace(source, with: original)
            try home.setModified(source, oldStat.modified)
            _ = collector.runPass(now: home.now.addingTimeInterval(3))
            let replayed = try lane(store)
            XCTAssertEqual(replayed.cursor.generation, before.cursor.generation + 2)
            XCTAssertEqual(replayed.counters.accepted, 0)
            XCTAssertEqual(replayed.counters.duplicates, 1)
            XCTAssertEqual(collector.tokenUsage(period: .total, now: home.now).totals.calls, 2)
            XCTAssertEqual(collector.tokenUsage(period: .total, now: home.now).totals.displayedTokens, 46)

            // Conversely, a genuinely unchanged ctime/size must take the
            // fast path, without even attempting a lane cursor INSERT.
            try store.db.execute("""
            CREATE TRIGGER synthetic_fast_path_guard BEFORE INSERT ON usage_cursors
            BEGIN SELECT RAISE(ABORT, 'unchanged lane must not be recommitted'); END;
            """)
            let unchanged = collector.runPass(now: home.now.addingTimeInterval(4))
            XCTAssertFalse(unchanged.committedNewData)
            XCTAssertEqual(collector.tokenUsage(period: .total, now: home.now).lane.state, .caughtUp)
            XCTAssertEqual(try lane(store), replayed)
        }
    }

    func testCollectorLaneCommitFailureDoesNotAdvanceCountersAndRecoversExactly() throws {
        let home = try SyntheticHome()
        let record = usageRecord([
            "apiCallId": "retry-one", "inputTokens": 100, "outputTokens": 20,
            "cacheReadTokens": 40, "cacheWriteTokens": 10, "duration": 500,
            "toolCounts": ["read": 2]
        ])
        var bytes = Data("invalid-json session.usage_record\n".utf8)
        bytes.append(try jsonLines([
            record, record,
            usageRecord(["apiCallId": "retry-two", "inputTokens": 7, "outputTokens": 3,
                         "duration": 1_000, "toolCounts": ["read": 1]]),
            event("model.model_call_success", ["quotaSnapshots": ["chat": ["remainingPercentage": 75]]])
        ]))
        try home.write(".copilot/session-state/session-a/events.jsonl", bytes)
        let collector = home.collector(persistent: true)
        let store = try AggregateStore(location: .directory(home.storeURL))
        try store.db.execute("""
        CREATE TRIGGER synthetic_reject_lane_cursor BEFORE INSERT ON usage_cursors
        BEGIN SELECT RAISE(ABORT, 'synthetic lane commit failure'); END;
        """)
        for step in 0...1 {
            _ = collector.runPass(now: home.now.addingTimeInterval(TimeInterval(step)))
            let failed = collector.tokenUsage(period: .total, now: home.now)
            XCTAssertEqual(failed.lane.state, .writeFailed)
            XCTAssertGreaterThan(failed.lane.pendingBytes, 0)
            XCTAssertEqual(failed.totals, TokenCounts())
            XCTAssertEqual(failed.lane.counters, UsageLaneCounters())
            XCTAssertTrue(failed.quotas.isEmpty)
            XCTAssertTrue(try store.loadUsageLaneCursors().isEmpty)
            for table in ["record_usage", "record_tools", "quota_latest", "usage_receipts"] {
                var count: Int64 = -1
                try store.db.prepare("SELECT COUNT(*) FROM \(table)").query { count = $0.int(0) }
                XCTAssertEqual(count, 0, "Failed lane transaction leaked \(table)")
            }
        }
        try store.db.execute("DROP TRIGGER synthetic_reject_lane_cursor")
        let result = collector.runPass(now: home.now.addingTimeInterval(2))
        let recovered = collector.tokenUsage(period: .total, now: home.now)
        XCTAssertTrue(result.committedNewData)
        XCTAssertEqual(recovered.lane.state, .caughtUp)
        XCTAssertEqual(recovered.lane.pendingBytes, 0)
        XCTAssertEqual(recovered.lane.receipts, 2)
        XCTAssertEqual(recovered.totals.calls, 2)
        XCTAssertEqual(recovered.totals.input.sum, 107)
        XCTAssertEqual(recovered.totals.output.sum, 23)
        XCTAssertEqual(recovered.totals.displayedTokens, 130)
        XCTAssertEqual(recovered.toolCalls, 3)
        XCTAssertEqual(recovered.quotas.first?.remainingPercentage, 75)
        var expected = UsageLaneCounters()
        expected.records = 5
        expected.malformed = 1
        expected.usageRecords = 3
        expected.accepted = 2
        expected.duplicates = 1
        expected.quotaSnapshots = 1
        XCTAssertEqual(recovered.lane.counters, expected)
        let saved = try lane(store)
        XCTAssertEqual(saved.counters, expected)
        XCTAssertEqual(saved.cursor.offset, Int64(bytes.count))
        let unchanged = collector.runPass(now: home.now.addingTimeInterval(3))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(try lane(store), saved)
    }

    func testBoundedLaneBackfillReportsReplayingThenCatchesUpWithExactTotals() throws {
        let home = try SyntheticHome()
        let count = 200
        let objects = (0..<count).map { index in
            usageRecord(["apiCallId": "bounded-\(index)", "inputTokens": index + 1, "outputTokens": 2,
                         "toolCounts": ["read": 1], "padding": String(repeating: "x", count: 3_000)])
        }
        let source = try home.events("session-a", objects)
        let settings = MonitorSettings(maxRecordBytes: 4_096, maxBytesPerPass: 256 << 10)
        let collector = home.collector(settings: settings, persistent: true)
        var result = collector.runPass(now: home.now)
        var snapshot = collector.tokenUsage(period: .total, now: home.now)
        XCTAssertTrue(result.moreWorkPending)
        XCTAssertEqual(snapshot.lane.state, .replaying)
        XCTAssertGreaterThan(snapshot.lane.pendingBytes, 0)
        XCTAssertGreaterThan(snapshot.totals.calls, 0)
        XCTAssertLessThan(snapshot.totals.calls, Int64(count))
        let partialFrame = try XCTUnwrap(collector.accountingFrame(periods: [.day, .month], selected: .total, now: home.now))
        XCTAssertEqual(partialFrame.lane, snapshot.lane)
        XCTAssertEqual(partialFrame.projection(.total)?.totals, snapshot.totals)
        var previousCalls = snapshot.totals.calls
        for step in 1...20 where result.moreWorkPending {
            result = collector.runPass(now: home.now.addingTimeInterval(TimeInterval(step)))
            snapshot = collector.tokenUsage(period: .total, now: home.now)
            XCTAssertGreaterThanOrEqual(snapshot.totals.calls, previousCalls)
            previousCalls = snapshot.totals.calls
        }
        XCTAssertFalse(result.moreWorkPending, "Bounded replay must finish, not stall at a partial record")
        XCTAssertEqual(snapshot.lane.state, .caughtUp)
        XCTAssertEqual(snapshot.lane.pendingBytes, 0)
        let completedFrame = try XCTUnwrap(collector.accountingFrame(periods: [.day, .month], selected: .total, now: home.now))
        XCTAssertEqual(completedFrame.lane, snapshot.lane)
        XCTAssertEqual(completedFrame.projection(.total)?.totals, snapshot.totals)
        XCTAssertEqual(snapshot.totals.calls, Int64(count))
        XCTAssertEqual(snapshot.totals.displayedTokens, Int64(count * (count + 1) / 2 + 2 * count))
        XCTAssertEqual(snapshot.toolCalls, Int64(count))
        XCTAssertEqual(snapshot.lane.counters.records, count)
        XCTAssertEqual(snapshot.lane.counters.accepted, count)
        XCTAssertEqual(snapshot.lane.counters.duplicates, 0)
        let store = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertEqual(try lane(store).cursor.offset, Int64(try Data(contentsOf: source).count))
        XCTAssertEqual(try store.usageReceiptCount(), count)
        XCTAssertFalse(collector.runPass(now: home.now.addingTimeInterval(30)).committedNewData)
    }

    func testOversizeUsageSkipSurvivesRestartAndDoesNotLoseFollowingValidRecord() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [
            usageRecord(["apiCallId": "oversize", "inputTokens": 999_999,
                         "padding": String(repeating: "x", count: 600_000)]),
            usageRecord(["apiCallId": "after-oversize", "inputTokens": 7, "outputTokens": 3])
        ])
        let settings = MonitorSettings(maxRecordBytes: 4_096, maxBytesPerPass: 256 << 10)
        var collector: Collector? = home.collector(settings: settings, persistent: true)
        let first = collector!.runPass(now: home.now)
        XCTAssertTrue(first.moreWorkPending)
        XCTAssertEqual(collector!.tokenUsage(period: .total, now: home.now).lane.state, .replaying)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let skipping = try lane(store)
        XCTAssertTrue(skipping.cursor.inOversizeRecord)
        XCTAssertGreaterThan(skipping.cursor.offset, 0)
        XCTAssertEqual(skipping.counters.accepted, 0)
        collector = nil
        let restarted = home.collector(settings: settings, persistent: true)
        var result = restarted.runPass(now: home.now.addingTimeInterval(1))
        for step in 2...20 where result.moreWorkPending {
            result = restarted.runPass(now: home.now.addingTimeInterval(TimeInterval(step)))
        }
        let snapshot = restarted.tokenUsage(period: .total, now: home.now)
        XCTAssertFalse(result.moreWorkPending)
        XCTAssertEqual(snapshot.lane.state, .caughtUp)
        XCTAssertEqual(snapshot.lane.pendingBytes, 0)
        XCTAssertEqual(snapshot.totals.calls, 1)
        XCTAssertEqual(snapshot.totals.displayedTokens, 10)
        XCTAssertEqual(snapshot.lane.receipts, 1)
        XCTAssertEqual(snapshot.lane.counters.records, 2)
        XCTAssertEqual(snapshot.lane.counters.usageRecords, 1)
        XCTAssertEqual(snapshot.lane.counters.accepted, 1)
        XCTAssertEqual(snapshot.lane.counters.oversize, 1)
        XCTAssertEqual(snapshot.lane.counters.malformed, 0)
        XCTAssertEqual(snapshot.lane.counters.duplicates, 0)
        let saved = try lane(store)
        XCTAssertFalse(saved.cursor.inOversizeRecord)
        XCTAssertEqual(saved.cursor.generation, skipping.cursor.generation)
        XCTAssertEqual(saved.cursor.generationResets, 0)
        XCTAssertEqual(saved.cursor.offset, Int64(try Data(contentsOf: source).count))
        XCTAssertFalse(restarted.runPass(now: home.now.addingTimeInterval(30)).committedNewData)
    }
}
