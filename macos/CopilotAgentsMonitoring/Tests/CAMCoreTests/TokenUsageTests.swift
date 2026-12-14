import Foundation
import XCTest
@testable import CAMCore

final class TokenUsageTests: XCTestCase {
    func testExactCopilotBilledCostDoesNotDependOnModelPricesOrCompleteTokens() throws {
        let now = try date(syntheticTimestamp)
        for model in ["gpt-5", "not-priced", ""] {
            var counts = TokenCounts()
            var fact = usageFact(1, at: now, input: nil, output: 2, model: model)
            fact.billedNanoAiu = 123_456_789_000
            counts.add(fact)
            let cost = CostEstimate.estimate(model: model, counts: counts)
            XCTAssertEqual(cost.state, .billed, model)
            XCTAssertTrue(cost.isExact)
            XCTAssertEqual(cost.billedCalls, 1)
            XCTAssertEqual(cost.billedNanoAiu, 123_456_789_000)
            XCTAssertEqual(cost.billedCredits, 123.456789, accuracy: 1e-10)
            XCTAssertEqual(cost.billedUSD, 1.23456789, accuracy: 1e-12)
            XCTAssertEqual(cost.totalUSD, cost.billedUSD)
            XCTAssertEqual(cost.usd, 0)
            XCTAssertEqual(cost.unbilledCalls, 0)
        }
        var zero = TokenCounts()
        var fact = usageFact(2, at: now)
        fact.billedNanoAiu = 0
        zero.add(fact)
        let free = CostEstimate.estimate(model: "not-priced", counts: zero)
        XCTAssertEqual(free.state, .billed, "A final zero bill is exact, not missing")
        XCTAssertEqual(free.totalUSD, 0)
        XCTAssertEqual(zero.billedTokens, 12)
    }

    func testMixedCopilotBillingPricesOnlyUnbilledTokenShareRatherThanCallShare() throws {
        let now = try date(syntheticTimestamp)
        var counts = TokenCounts()
        var billed = usageFact(1, at: now, input: 900, output: 0)
        billed.billedNanoAiu = 100_000_000_000
        counts.add(billed)
        counts.add(usageFact(2, at: now, input: 100, output: 0))
        let price = ModelPrice(input: 2, output: 8, cacheRead: 0.5, cacheWrite: 3)
        // Full row: (1000 - 8 - 2)*2 + 8*.5 + 2*3 = 1990 microdollars.
        // Only 100/1000 tokens lack billing, despite 1/2 calls lacking it.
        let cost = CostEstimate.estimate(price: price, counts: counts)
        XCTAssertEqual(cost.state, .billedPartial)
        XCTAssertFalse(cost.isExact)
        XCTAssertEqual(cost.billedCalls, 1)
        XCTAssertEqual(cost.pricedCalls, 1)
        XCTAssertEqual(cost.billedCredits, 100)
        XCTAssertEqual(cost.billedUSD, 1)
        XCTAssertEqual(cost.usd, 0.000199, accuracy: 1e-12)
        XCTAssertEqual(cost.totalUSD, 1.000199, accuracy: 1e-12)

        let unknown = CostEstimate.estimate(price: nil, counts: counts)
        XCTAssertEqual(unknown.state, .billedPartial)
        XCTAssertEqual(unknown.unpricedCalls, 1)
        XCTAssertEqual(unknown.totalUSD, 1, "Unknown unbilled models must not erase the known bill")
        var merged = cost
        merged.merge(unknown)
        XCTAssertEqual(merged.billedNanoAiu, 200_000_000_000)
        XCTAssertEqual(merged.billedCalls, 2)
        XCTAssertEqual(merged.calls, 4)
        XCTAssertEqual(merged.totalUSD, 2.000199, accuracy: 1e-12)
    }

    func testZeroTokenMixedBillingStaysPartialAndEmptyCountsStayUnavailable() {
        var counts = TokenCounts()
        counts.calls = 2
        counts.billedCalls = 1
        counts.billedNanoAiu = 10_000_000_000
        let cost = CostEstimate.estimate(model: "gpt-5", counts: counts)
        XCTAssertEqual(cost.state, .billedPartial)
        XCTAssertEqual(cost.pricedCalls, 1)
        XCTAssertEqual(cost.totalUSD, 0.1, accuracy: 1e-12)
        XCTAssertTrue(cost.incompleteFields)
        XCTAssertEqual(CostEstimate.estimate(model: "gpt-5", counts: TokenCounts()).state, .unavailable)
    }

    func testCopilotBilledTotalsRollUpExactlyByPeriodModelProviderAndSession() throws {
        let home = try SyntheticHome()
        func billed(_ id: String, _ model: String, _ amount: Int64, _ time: String) -> [String: Any] {
            usageRecord([
                "apiCallId": id, "model": model, "provider": ["label": "Synthetic Copilot"],
                "inputTokens": 10, "outputTokens": 2,
                "copilotUsage": ["totalNanoAiu": amount], "aiCreditsStatus": "complete"
            ], timestamp: time)
        }
        try home.events("session-a", [
            billed("today-a", "gpt-5", 100_000_000_000, syntheticTimestamp),
            billed("yesterday-a", "gpt-5", 200_000_000_000, "2026-11-09T12:00:00Z"),
            billed("last-month-a", "unpriced", 400_000_000_000, "2026-10-31T12:00:00Z")
        ])
        try home.events("session-b", [
            billed("today-b", "unpriced", 300_000_000_000, syntheticTimestamp)
        ])
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: home.now)
        let utc = try calendar("UTC")
        for (period, nano, calls) in [
            (TokenPeriod.day, Int64(400_000_000_000), Int64(2)),
            (.month, 600_000_000_000, 3), (.total, 1_000_000_000_000, 4)
        ] {
            let snapshot = collector.tokenUsage(period: period, now: home.now, calendar: utc)
            XCTAssertEqual(snapshot.cost.state, .billed)
            XCTAssertEqual(snapshot.cost.billedNanoAiu, nano, "\(period)")
            XCTAssertEqual(snapshot.totals.billedNanoAiu, nano)
            XCTAssertEqual(snapshot.cost.billedCalls, calls)
            XCTAssertEqual(snapshot.totals.calls, calls)
            XCTAssertEqual(snapshot.cost.totalUSD, Double(nano) / 1e11, accuracy: 1e-12)
            XCTAssertEqual(snapshot.models.reduce(0) { $0 + $1.cost.billedNanoAiu }, nano)
            XCTAssertEqual(snapshot.sessions.reduce(0) { $0 + $1.cost.billedNanoAiu }, nano)
            XCTAssertEqual(snapshot.providers.first?.cost.billedNanoAiu, nano)
        }
        let total = collector.tokenUsage(period: .total, now: home.now, calendar: utc)
        XCTAssertEqual(total.models.first { $0.model == "gpt-5" }?.cost.billedNanoAiu, 300_000_000_000)
        XCTAssertEqual(total.models.first { $0.model == "unpriced" }?.cost.billedNanoAiu, 700_000_000_000)
        XCTAssertEqual(total.sessions.first { $0.sessionKey == "session-a" }?.cost.billedNanoAiu, 700_000_000_000)
        XCTAssertEqual(total.sessions.first { $0.sessionKey == "session-b" }?.cost.billedNanoAiu, 300_000_000_000)
    }

    func testBillingFallbackEstimateIsComputedPerStoredRowNotAcrossTheModelRollup() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            usageRecord(["apiCallId": "billed", "model": "gpt-5",
                         "inputTokens": 900, "outputTokens": 0, "cacheReadTokens": 0, "cacheWriteTokens": 0,
                         "copilotUsage": ["totalNanoAiu": 100_000_000_000]]),
            usageRecord(["apiCallId": "unbilled-same-row", "model": "gpt-5",
                         "inputTokens": 0, "outputTokens": 100, "cacheReadTokens": 0, "cacheWriteTokens": 0]),
            usageRecord(["apiCallId": "unbilled-next-row", "model": "gpt-5",
                         "inputTokens": 10_000, "outputTokens": 0, "cacheReadTokens": 0, "cacheWriteTokens": 0],
                        timestamp: "2026-11-10T12:15:00Z")
        ])
        let collector = home.collector()
        _ = collector.runPass(now: home.now.addingTimeInterval(900))
        let snapshot = collector.tokenUsage(period: .total, now: home.now)
        // gpt-5 rates: 1.25 input, 10 output per million.
        // First row's unbilled share is 10%; next row is entirely unbilled.
        let expected = 0.0002125 + 0.0125
        XCTAssertEqual(snapshot.cost.state, .billedPartial)
        XCTAssertEqual(snapshot.cost.usd, expected, accuracy: 1e-12)
        XCTAssertEqual(snapshot.cost.totalUSD, 1 + expected, accuracy: 1e-12)
        XCTAssertEqual(snapshot.models.first?.cost, snapshot.cost)
        XCTAssertEqual(snapshot.sessions.first?.cost, snapshot.cost)
        XCTAssertEqual(snapshot.totals.billedTokens, 900)
    }

    func testBilledCrossFileReceiptsStayExactlyOnceAndSQLiteContainsNoRawBillingIdentifiers() throws {
        let home = try SyntheticHome()
        let rawUsage = "SYNTHETIC_PRIVATE_BILLING_USAGE_8F39"
        let rawAPI = "SYNTHETIC_PRIVATE_BILLING_API_4A87"
        let rawParent = "SYNTHETIC_PRIVATE_BILLING_PARENT_9BB1"
        let prompt = "SYNTHETIC_PRIVATE_BILLING_PROMPT_7F21"
        let record = usageRecord([
            "apiCallId": rawAPI, "accounting": ["usageId": rawUsage, "sourceSessionId": rawParent],
            "model": "gpt-5", "inputTokens": 10, "outputTokens": 2, "prompt": prompt,
            "copilotUsage": ["totalNanoAiu": 123_000_000_000],
            "aiCreditsStatus": "complete"
        ])
        let source = try home.events("session-a", [record, record])
        try home.events("session-b", [record])
        let original = try Data(contentsOf: source)
        var collector: Collector? = home.collector(persistent: true)
        _ = collector!.runPass(now: home.now)
        XCTAssertEqual(collector!.tokenUsage(period: .total, now: home.now).cost.billedNanoAiu, 123_000_000_000)
        collector = nil
        let restarted = home.collector(persistent: true)
        XCTAssertFalse(restarted.runPass(now: home.now.addingTimeInterval(1)).committedNewData)
        let snapshot = restarted.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(snapshot.cost.billedCalls, 1)
        XCTAssertEqual(snapshot.totals.calls, 1)
        XCTAssertEqual(snapshot.totals.displayedTokens, 12)
        XCTAssertEqual(snapshot.lane.receipts, 1)
        for file in try FileManager.default.contentsOfDirectory(at: home.storeURL, includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: file)
            for raw in [rawUsage, rawAPI, rawParent, prompt] {
                XCTAssertNil(bytes.range(of: Data(raw.utf8)), "\(file.lastPathComponent) leaked \(raw)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    private func calendar(_ zone: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
        return calendar
    }

    private func date(_ iso: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: iso))
    }

    func testDuplicatesAcrossFilesRestartRewriteAndAppendDoNotDoubleCount() throws {
        let home = try SyntheticHome()
        let identified = usageRecord([
            "inputTokens": 10, "outputTokens": 2, "model": "gpt-5",
            "apiCallId": "api-a", "accounting": ["usageId": "usage-a", "sourceSessionId": "not-owner"],
            "toolCounts": ["read": 2]
        ])
        let api = usageRecord(["inputTokens": 10, "outputTokens": 2, "apiCallId": "api-only"])
        let fallback = usageRecord()
        let objects = [identified, identified, api, fallback, fallback]
        let source = try home.events("session-a", objects)
        var crossFile = identified
        crossFile["data"] = ["usage": [
            "inputTokens": 10, "outputTokens": 2, "model": "gpt-5",
            "apiCallId": "different-api", "accounting": ["usageId": "usage-a"],
            "toolCounts": ["read": 2]
        ]]
        try home.events("session-b", [crossFile, api, fallback])
        var collector: Collector? = home.collector(persistent: true)
        _ = collector!.runPass(now: home.now)
        var tokens = collector!.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(tokens.totals.calls, 4)
        XCTAssertEqual(tokens.totals.displayedTokens, 48)
        XCTAssertEqual(tokens.toolCalls, 2)
        XCTAssertEqual(tokens.lane.receipts, 4)
        XCTAssertEqual(tokens.lane.counters.duplicates, 4)
        XCTAssertFalse(tokens.sessions.contains { $0.sessionKey == "not-owner" })
        let original = try Data(contentsOf: source)
        collector = nil
        let restarted = home.collector(persistent: true)
        let unchanged = restarted.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(restarted.tokenUsage(period: .total, now: home.now).totals.calls, 4)
        XCTAssertEqual(try Data(contentsOf: source), original)

        // Create the replacement while the original still exists, guaranteeing
        // a different inode and an actual full rescan (not the EOF fast path).
        let inspection = try AggregateStore(location: .directory(home.storeURL))
        let previousGeneration = try XCTUnwrap(
            inspection.loadUsageLaneCursors()["session-a/events.jsonl"]?.cursor.generation
        )
        let replacement = try home.write("replacement-events.jsonl", original)
        try FileManager.default.removeItem(at: source)
        try FileManager.default.moveItem(at: replacement, to: source)
        _ = restarted.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(try inspection.loadUsageLaneCursors()["session-a/events.jsonl"]?.cursor.generation,
                       previousGeneration + 1)
        tokens = restarted.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(tokens.totals.calls, 4)
        XCTAssertEqual(tokens.lane.receipts, 4)
        try home.append(source, jsonLines([usageRecord([
            "inputTokens": 7, "outputTokens": 3, "accounting": ["usageId": "new-usage"]
        ])]))
        _ = restarted.runPass(now: home.now.addingTimeInterval(3))
        tokens = restarted.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(tokens.totals.calls, 5)
        XCTAssertEqual(tokens.totals.displayedTokens, 58)
        let store = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertEqual(try store.usageReceiptCount(), 5)
        XCTAssertEqual(try store.loadUsageLaneCursors()["session-a/events.jsonl"]?.cursor.offset,
                       Int64(try Data(contentsOf: source).count))
        // Neither the usage ID nor the raw API ID may be persisted.
        let dbBytes = try Data(contentsOf: home.storeURL.appendingPathComponent(AggregateStore.fileName))
        for raw in ["usage-a", "api-only", "new-usage", "not-owner"] {
            XCTAssertNil(dbBytes.range(of: Data(raw.utf8)))
        }
    }

    func testReceiptBoundIsVisibleAndPausedCursorResumesWithoutLoss() throws {
        let home = try SyntheticHome()
        let first = usageRecord(["inputTokens": 10, "apiCallId": "first"])
        let source = try home.events("session-a", [first])
        let collector = home.collector(persistent: true)
        collector.usageReceiptCapacity = 1
        _ = collector.runPass(now: home.now)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let before = try XCTUnwrap(store.loadUsageLaneCursors()["session-a/events.jsonl"])
        try home.append(source, jsonLines([usageRecord(["inputTokens": 20, "apiCallId": "second"])]))
        let result = collector.runPass(now: home.now.addingTimeInterval(1))
        let paused = collector.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(paused.lane.state, .pausedAtDedupeBound)
        XCTAssertGreaterThan(paused.lane.pendingBytes, 0)
        XCTAssertEqual(paused.lane.receiptCapacity, 1)
        XCTAssertEqual(paused.totals.input.sum, 10)
        XCTAssertFalse(result.moreWorkPending, "A capacity pause must not busy-loop backfill")
        XCTAssertEqual(try store.loadUsageLaneCursors()["session-a/events.jsonl"], before)
        collector.usageReceiptCapacity = 2
        _ = collector.runPass(now: home.now.addingTimeInterval(2))
        let resumed = collector.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(resumed.totals.calls, 2)
        XCTAssertEqual(resumed.totals.input.sum, 30)
        XCTAssertEqual(resumed.lane.receipts, 2)
        XCTAssertEqual(resumed.lane.pendingBytes, 0)
    }

    func testMalformedLaneJSONAndPartialTailSurviveRestartUntilNewline() throws {
        let home = try SyntheticHome()
        var partial = try jsonLines([usageRecord(["inputTokens": 7, "apiCallId": "tail"])])
        partial.removeLast()
        var bytes = Data("invalid json session.usage_record\ninvalid unrelated json\n".utf8)
        bytes.append(try jsonLines([usageRecord(["inputTokens": 5, "apiCallId": "complete"])]))
        bytes.append(partial)
        let source = try home.write(".copilot/session-state/session-a/events.jsonl", bytes)
        var collector: Collector? = home.collector(persistent: true)
        _ = collector!.runPass(now: home.now)
        var tokens = collector!.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(tokens.totals.input.sum, 5)
        XCTAssertEqual(tokens.lane.counters.malformed, 1, "Only lane-marker candidates need JSON parsing")
        collector = nil
        let restarted = home.collector(persistent: true)
        _ = restarted.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(restarted.tokenUsage(period: .total, now: home.now).totals.calls, 1)
        try home.append(source, Data([0x0A]))
        _ = restarted.runPass(now: home.now.addingTimeInterval(2))
        tokens = restarted.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(tokens.totals.calls, 2)
        XCTAssertEqual(tokens.totals.input.sum, 12)
        XCTAssertEqual(tokens.lane.counters.malformed, 1)
        XCTAssertEqual(tokens.lane.counters.duplicates, 0)
    }

    func testCapacityPauseDoesNotRetryUsageOrQuotasAndResumesAfterRetentionPrune() throws {
        let home = try SyntheticHome()
        let formatter = ISO8601DateFormatter()
        let oldTime = formatter.string(from: home.now.addingTimeInterval(-6 * 86_400))
        func quota(at time: Date, remaining: Int) -> [String: Any] {
            event("model.model_call_success", ["quotaSnapshots": [
                "chat": ["remainingPercentage": remaining]
            ]], timestamp: formatter.string(from: time))
        }
        let source = try home.events("session-a", [
            usageRecord(["inputTokens": 10, "outputTokens": 1, "apiCallId": "old"], timestamp: oldTime),
            quota(at: home.now, remaining: 90)
        ])
        let collector = home.collector(
            settings: MonitorSettings(backfillWindowDays: 7, retentionDays: 7), persistent: true
        )
        collector.usageReceiptCapacity = 2
        _ = collector.runPass(now: home.now)
        let inspection = try AggregateStore(location: .directory(home.storeURL))
        let before = try XCTUnwrap(inspection.loadUsageLaneCursors()["session-a/events.jsonl"])
        // A BEFORE INSERT audit also observes quota upsert attempts that end
        // up doing no update. It detects reprocessing unchanged paused bytes.
        try inspection.db.execute("""
        CREATE TABLE synthetic_quota_attempts(category TEXT, observed_at REAL);
        CREATE TRIGGER synthetic_trace_quota BEFORE INSERT ON quota_latest
        BEGIN INSERT INTO synthetic_quota_attempts VALUES(NEW.category, NEW.observed_at); END;
        """)
        func quotaAttempts() throws -> Int64 {
            var count: Int64 = 0
            try inspection.db.prepare("SELECT COUNT(*) FROM synthetic_quota_attempts").query { count = $0.int(0) }
            return count
        }
        try home.append(source, jsonLines([
            usageRecord(["inputTokens": 20, "outputTokens": 2, "apiCallId": "new-1", "toolCounts": ["read": 2]]),
            usageRecord(["inputTokens": 30, "outputTokens": 3, "apiCallId": "new-2", "toolCounts": ["read": 3]]),
            quota(at: home.now.addingTimeInterval(1), remaining: 80)
        ]))
        let blocked = collector.runPass(now: home.now.addingTimeInterval(1))
        var snapshot = collector.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(snapshot.lane.state, .pausedAtDedupeBound)
        XCTAssertEqual(snapshot.lane.receipts, 1, "A batch can exceed capacity even when count is below the bound")
        XCTAssertEqual(snapshot.totals.displayedTokens, 11)
        XCTAssertEqual(snapshot.quotas.first?.remainingPercentage, 80, "Rollback must not freeze quota updates")
        XCTAssertEqual(try quotaAttempts(), 1)
        XCTAssertTrue(blocked.committedNewData, "The independently committed quota is new data")
        XCTAssertFalse(blocked.moreWorkPending)
        XCTAssertEqual(try inspection.loadUsageLaneCursors()["session-a/events.jsonl"], before)

        // Tripwire: retrying the blocked usage batch would now be a write
        // failure instead of another capacity pause. No timing/atime guesses.
        try inspection.db.execute("""
        CREATE TRIGGER synthetic_no_usage_retry BEFORE INSERT ON usage_receipts
        BEGIN SELECT RAISE(ABORT, 'unexpected paused usage retry'); END;
        """)
        for seconds in 2...4 {
            let result = collector.runPass(now: home.now.addingTimeInterval(TimeInterval(seconds)))
            snapshot = collector.tokenUsage(period: .total, now: home.now)
            XCTAssertEqual(snapshot.lane.state, .pausedAtDedupeBound)
            XCTAssertFalse(result.moreWorkPending)
            XCTAssertFalse(result.committedNewData)
            XCTAssertEqual(try quotaAttempts(), 1, "The unchanged paused tail must not be rescanned")
            XCTAssertEqual(try inspection.loadUsageLaneCursors()["session-a/events.jsonl"], before)
        }
        try home.append(source, jsonLines([quota(at: home.now.addingTimeInterval(5), remaining: 65)]))
        let quotaOnly = collector.runPass(now: home.now.addingTimeInterval(5))
        snapshot = collector.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(snapshot.lane.state, .pausedAtDedupeBound)
        XCTAssertEqual(snapshot.quotas.first?.remainingPercentage, 65)
        XCTAssertEqual(snapshot.totals.displayedTokens, 11)
        XCTAssertEqual(try quotaAttempts(), 2)
        XCTAssertTrue(quotaOnly.committedNewData)
        XCTAssertEqual(try inspection.loadUsageLaneCursors()["session-a/events.jsonl"], before)
        _ = collector.runPass(now: home.now.addingTimeInterval(6))
        XCTAssertEqual(try quotaAttempts(), 2)
        try inspection.db.execute("DROP TRIGGER synthetic_no_usage_retry")

        // Prune runs at pass end. The next pass sees the changed receipt
        // count, resumes from the original cursor, and accepts both new IDs.
        let afterExpiry = home.now.addingTimeInterval(2 * 86_400)
        _ = collector.runPass(now: afterExpiry)
        let pruned = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertEqual(try pruned.usageReceiptCount(), 0)
        let resumed = collector.runPass(now: afterExpiry.addingTimeInterval(1))
        snapshot = collector.tokenUsage(period: .total, now: afterExpiry)
        XCTAssertTrue(resumed.committedNewData)
        XCTAssertFalse(resumed.moreWorkPending)
        XCTAssertEqual(snapshot.totals.calls, 2)
        XCTAssertEqual(snapshot.totals.displayedTokens, 55)
        XCTAssertEqual(snapshot.toolCalls, 5)
        XCTAssertEqual(snapshot.lane.receipts, 2)
        XCTAssertEqual(snapshot.lane.pendingBytes, 0)
        XCTAssertEqual(snapshot.quotas.first?.remainingPercentage, 65)
        XCTAssertEqual(try inspection.loadUsageLaneCursors()["session-a/events.jsonl"]?.cursor.offset,
                       Int64(try Data(contentsOf: source).count))
        let repeated = collector.runPass(now: afterExpiry.addingTimeInterval(2))
        XCTAssertFalse(repeated.committedNewData)
        XCTAssertFalse(repeated.moreWorkPending)
        XCTAssertEqual(collector.tokenUsage(period: .total, now: afterExpiry).totals.displayedTokens, 55)
    }

    func testUsageRecordsAndAllLegacyBasesRemainIsolatedInBothDirections() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            usageRecord(["inputTokens": 1_000, "outputTokens": 200, "apiCallId": "lane"]),
            event("assistant.usage", ["inputTokens": 11, "outputTokens": 5]),
            event("subagent.completed", ["toolCallId": "sub", "totalTokens": 70]),
            event("session.shutdown", ["modelMetrics": ["gpt-5": ["inputTokens": 3_000, "outputTokens": 400]]])
        ])
        try home.otel("isolated", [chatSpan("span", session: "session-a", input: 100, output: 20)])
        let collector = home.collector()
        let result = collector.runPass(now: home.now).snapshot
        let tokens = collector.tokenUsage(period: .total, now: home.now)
        XCTAssertFalse(UsageBasis.eventUsageRecord.isMeasured)
        XCTAssertEqual(tokens.totals.calls, 1)
        XCTAssertEqual(tokens.totals.displayedTokens, 1_200)
        let session = try XCTUnwrap(result.sessions.first)
        XCTAssertEqual(Set(session.perCallUsage.map(\.basis)), [.eventAssistantUsage, .otelChatSpan])
        XCTAssertEqual(session.perCallUsage.first { $0.basis == .otelChatSpan }?.totals.inputPlusOutputIfComplete, 120)
        XCTAssertEqual(session.perCallUsage.first { $0.basis == .eventAssistantUsage }?.totals.inputPlusOutputIfComplete, 16)
        XCTAssertEqual(session.summaryUsage.first?.totals.inputPlusOutputIfComplete, 3_400)
        XCTAssertEqual(session.subagentSelfReportedTotal.sum, 70)
        XCTAssertEqual(result.daily.reduce(0) { $0 + $1.measured.facts }, 1)
        XCTAssertEqual(result.daily.reduce(0) { $0 + $1.eventCalls.facts }, 1)

        let legacyOnlyHome = try SyntheticHome()
        try legacyOnlyHome.events("legacy", [event("assistant.usage", ["inputTokens": 55])])
        let legacy = legacyOnlyHome.collector()
        _ = legacy.runPass(now: home.now)
        XCTAssertFalse(legacy.tokenUsage(period: .total, now: home.now).hasAnyData)
    }

    func testKathmanduMidnightAndMonthSlicingRollupsAndNewestSessionOrder() throws {
        let home = try SyntheticHome()
        let zone = try calendar("Asia/Kathmandu")
        let times = ["2026-10-31T23:59:59+05:45", "2026-11-01T00:00:00+05:45",
                     "2026-11-01T23:59:59+05:45", "2026-11-02T00:00:00+05:45"]
        func record(_ index: Int, model: String) -> [String: Any] {
            usageRecord([
                "model": model, "provider": ["label": "Synthetic"],
                "inputTokens": (index + 1) * 10 - 1, "outputTokens": 1,
                "cacheReadTokens": 0, "cacheWriteTokens": 0, "duration": 1_000,
                "apiCallId": "boundary-\(index)", "toolCounts": ["read": index + 1]
            ], timestamp: times[index])
        }
        try home.events("newest", [record(0, model: "gpt-5"), record(1, model: "gpt-5"), record(3, model: "gpt-5")])
        try home.events("older", [record(2, model: "unknown-model")])
        let now = try date("2026-11-02T12:00:00+05:45")
        let collector = home.collector()
        _ = collector.runPass(now: now)
        let day = collector.tokenUsage(period: .day, now: now, calendar: zone)
        let month = collector.tokenUsage(period: .month, now: now, calendar: zone)
        let total = collector.tokenUsage(period: .total, now: now, calendar: zone)
        XCTAssertEqual(day.periodStart, try date(times[3]))
        XCTAssertEqual(month.periodStart, try date(times[1]))
        XCTAssertNil(total.periodStart)
        XCTAssertEqual(day.totals.displayedTokens, 40)
        XCTAssertEqual(month.totals.displayedTokens, 90)
        XCTAssertEqual(total.totals.displayedTokens, 100)
        XCTAssertEqual(day.toolCalls, 4)
        XCTAssertEqual(month.toolCalls, 9)
        XCTAssertEqual(total.toolCalls, 10)
        XCTAssertEqual(month.trend.map(\.tokens), [50, 40])
        XCTAssertEqual(total.trend.map(\.tokens), [10, 50, 40])
        XCTAssertEqual(total.heatmap.filter { $0.calls > 0 }.map(\.tokens), [10, 50, 40])
        XCTAssertEqual(total.sessions.map(\.sessionKey), ["newest", "older"])
        XCTAssertEqual(total.models.map(\.model), ["gpt-5", "unknown-model"])
        XCTAssertEqual(total.models.map { $0.counts.displayedTokens }, [70, 30])
        XCTAssertEqual(total.providers.first?.counts.displayedTokens, 100)
        XCTAssertEqual(total.cost.state, .partial)
        XCTAssertEqual(day.trend.count, 24)
        XCTAssertEqual(day.trend.reduce(0) { $0 + $1.tokens }, 40)
        XCTAssertEqual(day.timeZoneIdentifier, "Asia/Kathmandu")
    }

    func testHeatmapDayCostsKeepBilledEstimatedAndUnpricedCoverageExactlyOnce() throws {
        let zone = try calendar("UTC")
        let now = try date("2026-11-10T12:00:00Z")
        let today = zone.startOfDay(for: now)
        let yesterday = try XCTUnwrap(zone.date(byAdding: .day, value: -1, to: today))
        func counts(input: Int64, output: Int64, billedNanoAiu: Int64 = 0) -> TokenCounts {
            var value = TokenCounts()
            value.calls = 1
            value.input = TokenStat(sum: input, known: 1)
            value.output = TokenStat(sum: output, known: 1)
            value.cacheRead = TokenStat(sum: 0, known: 1)
            value.cacheWrite = TokenStat(sum: 0, known: 1)
            if billedNanoAiu > 0 {
                value.billedCalls = 1
                value.billedNanoAiu = billedNanoAiu
                value.billedTokens = input + output
            }
            return value
        }
        func row(at date: Date, model: String, counts: TokenCounts) -> StoredRecordUsage {
            StoredRecordUsage(
                quarter: QuarterBucket.of(date), sessionKey: model,
                provider: "OpenAI", model: model, counts: counts, latestAt: date
            )
        }
        let rows = [
            row(at: yesterday.addingTimeInterval(12 * 3_600), model: "billed-model",
                counts: counts(input: 900, output: 100, billedNanoAiu: 100_000_000_000)),
            row(at: now, model: "gpt-5.1", counts: counts(input: 10, output: 2)),
            row(at: now, model: "unknown-model", counts: counts(input: 10, output: 2))
        ]
        let pricing = try pricingSnapshot(input: 2, fetchedAt: now)
        let usage = TokenUsageBuilder(calendar: zone, now: now, period: .day, pricing: pricing).build(
            rows: rows, tools: [], quotas: [], earliestQuarter: rows.map(\.quarter).min(),
            hasAnyData: true, lane: TokenLaneStatus(), retentionDays: 180, title: { _ in nil }
        )

        XCTAssertEqual(usage.totals.calls, 2, "The selected-day period excludes yesterday")
        XCTAssertEqual(usage.cost.billedCalls, 0)
        XCTAssertEqual(usage.cost.pricedCalls, 1)
        XCTAssertEqual(usage.cost.unpricedCalls, 1)
        XCTAssertEqual(usage.cost.calls, 2)
        XCTAssertEqual(usage.cost.state, .partial)
        XCTAssertEqual(usage.cost.usd, 0.000036, accuracy: 1e-12)
        XCTAssertEqual(usage.cost.billedNanoAiu, 0)

        let yesterdayPoint = try XCTUnwrap(usage.heatmap.first { $0.day == yesterday })
        XCTAssertEqual(yesterdayPoint.calls, 1)
        XCTAssertEqual(yesterdayPoint.cost.state, .billed)
        XCTAssertEqual(yesterdayPoint.cost.calls, 1)
        XCTAssertEqual(yesterdayPoint.cost.billedCalls, 1)
        XCTAssertEqual(yesterdayPoint.cost.pricedCalls, 0)
        XCTAssertEqual(yesterdayPoint.cost.unpricedCalls, 0)
        XCTAssertEqual(yesterdayPoint.cost.billedNanoAiu, 100_000_000_000,
                       "A billed row outside the selected period is still represented once in the heatmap")

        let todayPoint = try XCTUnwrap(usage.heatmap.first { $0.day == today })
        XCTAssertEqual(todayPoint.calls, 2)
        XCTAssertEqual(todayPoint.cost, usage.cost,
                       "Heatmap pricing must not add the selected-period cost a second time")
        XCTAssertEqual(todayPoint.cost.billedCalls, 0)
        XCTAssertEqual(todayPoint.cost.pricedCalls, 1)
        XCTAssertEqual(todayPoint.cost.unpricedCalls, 1)
        XCTAssertEqual(todayPoint.cost.calls, 2)
        XCTAssertEqual(todayPoint.cost.state, .partial)
        XCTAssertEqual(todayPoint.cost.usd, 0.000036, accuracy: 1e-12)
    }

    func testDSTDaysHave23And25HoursWithRepeatedHourKeptDistinctAndEndExclusive() throws {
        let zone = try calendar("America/Los_Angeles")
        for (nowText, times, hours) in [
            ("2026-03-08T23:59:59-07:00",
             ["2026-03-07T23:59:59-08:00", "2026-03-08T00:00:00-08:00",
              "2026-03-08T01:30:00-08:00", "2026-03-08T03:30:00-07:00",
              "2026-03-09T00:00:00-07:00"], 23),
            ("2026-11-01T23:59:59-08:00",
             ["2026-10-31T23:59:59-07:00", "2026-11-01T00:00:00-07:00",
              "2026-11-01T01:30:00-07:00", "2026-11-01T01:30:00-08:00",
              "2026-11-02T00:00:00-08:00"], 25)
        ] {
            let home = try SyntheticHome()
            let objects = times.enumerated().map { index, time in
                usageRecord(["inputTokens": (index + 1) * 10, "outputTokens": 0,
                             "apiCallId": "dst-\(index)"], timestamp: time)
            }
            try home.events("dst", objects)
            let now = try date(nowText)
            let collector = home.collector()
            _ = collector.runPass(now: now)
            let day = collector.tokenUsage(period: .day, now: now, calendar: zone)
            XCTAssertEqual(day.totals.calls, 3, nowText)
            XCTAssertEqual(day.totals.displayedTokens, 90, nowText)
            XCTAssertEqual(day.trend.count, hours, nowText)
            XCTAssertEqual(day.trend.reduce(0) { $0 + $1.tokens }, 90, nowText)
            XCTAssertEqual(day.trend.filter { $0.tokens > 0 }.map(\.tokens), [20, 30, 40], nowText)
            XCTAssertEqual(Set(day.trend.map(\.start)).count, hours)
        }
    }

    func testMidnightDSTSeriesUseActualDayStartsAndIncludeToday() throws {
        for (zoneName, times, transitionHours) in [
            ("America/Santiago",
             ["2026-09-05T12:00:00-04:00", "2026-09-06T12:00:00-03:00",
              "2026-09-07T12:00:00-03:00", "2026-09-08T12:00:00-03:00"], 23),
            ("Atlantic/Azores",
             ["2026-03-28T12:00:00-01:00", "2026-03-29T12:00:00Z",
              "2026-03-30T12:00:00Z", "2026-03-31T12:00:00Z"], 23),
            ("Atlantic/Azores",
             ["2026-10-24T12:00:00Z", "2026-10-25T12:00:00-01:00",
              "2026-10-26T12:00:00-01:00", "2026-10-27T12:00:00-01:00"], 25)
        ] {
            let home = try SyntheticHome()
            let zone = try calendar(zoneName)
            let dates = try times.map { try date($0) }
            try home.events("midnight-dst", times.enumerated().map { index, time in
                usageRecord(["inputTokens": (index + 1) * 10, "outputTokens": 0,
                             "apiCallId": "midnight-\(index)"], timestamp: time)
            })
            let now = try XCTUnwrap(dates.last)
            let collector = home.collector()
            _ = collector.runPass(now: now)
            let today = zone.startOfDay(for: now)
            let dayKeys = dates.map { zone.startOfDay(for: $0) }
            for period in [TokenPeriod.month, .total] {
                let snapshot = collector.tokenUsage(period: period, now: now, calendar: zone)
                let keys = snapshot.trend.map(\.start)
                XCTAssertEqual(snapshot.trendGranularity, .day)
                XCTAssertTrue(keys.allSatisfy { $0 == zone.startOfDay(for: $0) }, zoneName)
                XCTAssertEqual(keys, keys.sorted())
                XCTAssertEqual(Set(keys).count, keys.count)
                XCTAssertEqual(keys.last, today, zoneName)
                XCTAssertEqual(snapshot.trend.last?.tokens, 40, zoneName)
                XCTAssertEqual(snapshot.trend.filter { $0.tokens > 0 }.map(\.start), dayKeys)
                XCTAssertEqual(snapshot.trend.reduce(0) { $0 + $1.tokens }, 100)
                XCTAssertTrue(snapshot.heatmap.allSatisfy { $0.day == zone.startOfDay(for: $0.day) })
                XCTAssertEqual(snapshot.heatmap.last?.day, today)
                XCTAssertEqual(snapshot.heatmap.last?.tokens, 40)
                XCTAssertEqual(snapshot.heatmap.filter { $0.calls > 0 }.map(\.day), dayKeys)
            }
            let transition = collector.tokenUsage(period: .day, now: dates[1], calendar: zone)
            XCTAssertEqual(transition.trend.count, transitionHours, zoneName)
            XCTAssertEqual(transition.trend.reduce(0) { $0 + $1.tokens }, 20)
            XCTAssertEqual(transition.totals.displayedTokens, 20)
        }
    }

    func testHeaderAndTokenUsagePeriodStartsAgreeAcrossDSTAndLocalMonthBoundaries() throws {
        let cases: [(String, [String])] = [
            ("America/Los_Angeles", [
                "2026-03-08T09:59:59Z", "2026-03-08T10:00:00Z",
                "2026-11-01T08:30:00Z", "2026-11-01T09:30:00Z",
                "2026-04-01T06:59:59Z", "2026-04-01T07:00:00Z"
            ]),
            ("America/Santiago", ["2026-09-06T03:59:59Z", "2026-09-06T04:00:00Z"]),
            ("Atlantic/Azores", [
                "2026-03-29T00:59:59Z", "2026-03-29T01:00:00Z",
                "2026-10-25T00:30:00Z", "2026-10-25T01:30:00Z"
            ]),
            ("Asia/Kathmandu", ["2026-10-31T18:14:59Z", "2026-10-31T18:15:00Z"])
        ]
        for (zoneName, times) in cases {
            let home = try SyntheticHome()
            let zone = try calendar(zoneName)
            for text in times {
                let instant = try date(text)
                // Include actual usage so this is not just an empty/default
                // snapshot comparison.
                let source = try home.events("boundary", [usageRecord([
                    "apiCallId": "calendar-\(text)", "inputTokens": 10, "outputTokens": 2
                ], timestamp: text)])
                try home.setModified(source, instant)
                let collector = home.collector()
                _ = collector.runPass(now: instant)
                for period in HeaderTokenPeriod.allCases {
                    let interval = try XCTUnwrap(period.interval(containing: instant, calendar: zone))
                    let tokens = collector.tokenUsage(period: period.tokenPeriod, now: instant, calendar: zone)
                    XCTAssertEqual(tokens.periodStart, interval.start, "\(zoneName) \(text) \(period)")
                    XCTAssertEqual(tokens.totals.calls, 1)
                    XCTAssertEqual(tokens.totals.displayedTokens, 12)
                    XCTAssertEqual(tokens.timeZoneIdentifier, zoneName)
                }
            }
        }
    }

    func testClaudePricingUsesTierAndNumericVersionNotBroadLegacyPrefix() throws {
        let currentOpus = try XCTUnwrap(PriceTable.price(for: "claude-opus-4-5"))
        let legacyOpus = try XCTUnwrap(PriceTable.price(for: "claude-opus-4-1"))
        XCTAssertNotEqual(currentOpus, legacyOpus)
        for model in ["claude-opus-4-5", "claude-opus-4-6", "claude-opus-5-5", "claude-opus-4-10",
                      "claude-opus-4-6-20251101", "anthropic/CLAUDE_OPUS_4.6"] {
            XCTAssertEqual(PriceTable.price(for: model), currentOpus, model)
        }
        for model in ["claude-opus-4-1", "claude-opus-4-20250514", "claude-opus-4-4",
                      "claude-3-opus-20240229"] {
            XCTAssertEqual(PriceTable.price(for: model), legacyOpus, model)
        }
        let legacyHaiku = try XCTUnwrap(PriceTable.price(for: "claude-3-5-haiku"))
        let currentHaiku = try XCTUnwrap(PriceTable.price(for: "claude-haiku-4-5"))
        XCTAssertNotEqual(legacyHaiku, currentHaiku)
        XCTAssertEqual(PriceTable.price(for: "claude-haiku-3-5"), legacyHaiku)
        XCTAssertEqual(PriceTable.price(for: "claude-3-5-haiku-20241022"), legacyHaiku)
        XCTAssertEqual(PriceTable.price(for: "claude-4-6-haiku"), currentHaiku)
        XCTAssertEqual(PriceTable.price(for: "claude-haiku-4-10"), currentHaiku)
        XCTAssertEqual(PriceTable.price(for: "claude-sonnet-4-6"), PriceTable.price(for: "claude-3-7-sonnet"))
    }

    func testPricingAliasesLongestBoundaryMatchCacheMathAndPartialUnknownCosts() throws {
        let price = ModelPrice(input: 2, output: 8, cacheRead: 0.5, cacheWrite: 3)
        XCTAssertEqual(try XCTUnwrap(PriceTable.cost(input: 1_000, output: 200, cacheRead: 400, cacheWrite: 100, price: price)),
                       0.0031, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(PriceTable.cost(input: 100, output: 200, cacheRead: 400, cacheWrite: 100, price: price)),
                       0.0021, accuracy: 1e-12, "Uncached input clamps at zero, not below zero")
        let canonical = try XCTUnwrap(PriceTable.price(for: "claude-opus-5-5"))
        for alias in ["CLAUDE-OPUS-5.5", "anthropic/claude_opus_5_5", "claude opus 5 5"] {
            XCTAssertEqual(PriceTable.price(for: alias), canonical)
        }
        XCTAssertNotEqual(PriceTable.price(for: "gpt-4o-mini"), PriceTable.price(for: "gpt-4o"))
        for unknown in ["", "not-priced", "gpt-50", "claude-sonnetty"] {
            XCTAssertNil(PriceTable.price(for: unknown))
        }
        let now = try date(syntheticTimestamp)
        var complete = TokenCounts()
        complete.add(usageFact(1, at: now))
        var estimate = CostEstimate.estimate(model: "gpt-5", counts: complete)
        XCTAssertEqual(estimate.state, .estimate)
        XCTAssertGreaterThan(estimate.usd, 0)
        let pricedUSD = estimate.usd
        let unknown = CostEstimate.estimate(model: "not-priced", counts: complete)
        XCTAssertEqual(unknown.state, .unavailable)
        estimate.merge(unknown)
        XCTAssertEqual(estimate.state, .partial)
        XCTAssertEqual(estimate.usd, pricedUSD)
        XCTAssertEqual(estimate.pricedCalls, 1)
        XCTAssertEqual(estimate.unpricedCalls, 1)
        var incomplete = TokenCounts()
        incomplete.calls = 1
        incomplete.input.add(100)
        XCTAssertEqual(CostEstimate.estimate(model: "gpt-5", counts: incomplete).state, .partial)
        XCTAssertEqual(CostEstimate.estimate(model: "gpt-5", counts: TokenCounts()).state, .unavailable)
    }

    func testThroughputUsesOnlyOutputDurationPairsAndDisplayedTotalsSaturate() throws {
        let now = try date(syntheticTimestamp)
        var counts = TokenCounts()
        counts.add(usageFact(1, at: now, input: 50, output: 10))
        counts.add(UsageRecordFact(
            digest: 2, quarter: QuarterBucket.of(now), observedAt: now, provider: "", model: "",
            input: 5, output: 100, cacheRead: nil, cacheWrite: nil, reasoning: 99,
            durationMs: nil, tools: []
        ))
        counts.add(usageFact(3, at: now, input: 5, output: nil))
        XCTAssertEqual(counts.displayedTokens, 170)
        XCTAssertEqual(try XCTUnwrap(counts.outputTokensPerSecond), 5, accuracy: 0.0001)
        XCTAssertFalse(counts.isComplete)
        XCTAssertNil(counts.cacheHitRatio)
        counts.input = TokenStat(sum: .max - 1, known: 3)
        XCTAssertEqual(counts.displayedTokens, .max)
    }

    func testServiceTokenRequestReturnsNilOutsideLifecycleAndSnapshotAfterScan() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [usageRecord()])
        let roots = home.roots
        let initial = expectation(description: "Synthetic scan published")
        initial.assertForOverFulfill = false
        let service = CollectorService(
            settings: MonitorSettings(pollIntervalSeconds: 300), storeLocation: .inMemory,
            collectorFactory: { Collector(roots: roots, settings: $0, storeLocation: $1) },
            onUpdate: { _ in initial.fulfill() }
        )
        defer { service.stop() }
        let before = expectation(description: "Not started")
        service.requestTokenUsage(period: .total) {
            XCTAssertNil($0)
            before.fulfill()
        }
        wait(for: [before], timeout: 5)
        service.start()
        wait(for: [initial], timeout: 5)
        let queried = expectation(description: "Usage snapshot")
        service.requestTokenUsage(period: .total) {
            XCTAssertEqual($0?.period, .total)
            XCTAssertEqual($0?.totals.displayedTokens, 12)
            XCTAssertEqual($0?.lane.state, .caughtUp)
            queried.fulfill()
        }
        wait(for: [queried], timeout: 5)
        service.stop()
        let after = expectation(description: "Stopped")
        service.requestTokenUsage(period: .day) {
            XCTAssertNil($0)
            after.fulfill()
        }
        wait(for: [after], timeout: 5)
    }
}
