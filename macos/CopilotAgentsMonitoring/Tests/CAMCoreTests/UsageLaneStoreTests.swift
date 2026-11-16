import Foundation
import XCTest
@testable import CAMCore

final class UsageLaneStoreTests: XCTestCase {
    func testStalledBillingMarkerWakesOnlyWhenItsDeferredBucketChanges() throws {
        let home = try SyntheticHome()
        for unrelatedDimension in ["quarter", "provider", "model"] {
            let store = try AggregateStore(location: .inMemory)
            var a = usageFact(1, at: home.now)
            var b = usageFact(2, at: home.now)
            var unrelated = usageFact(
                3, at: home.now.addingTimeInterval(unrelatedDimension == "quarter" ? 900 : 0),
                model: unrelatedDimension == "model" ? "gpt-4o" : "gpt-5",
                provider: unrelatedDimension == "provider" ? "Other Provider" : "Synthetic Provider"
            )
            a.billedNanoAiu = 100_000_000_000
            b.billedNanoAiu = 300_000_000_000
            unrelated.billedNanoAiu = 900_000_000_000
            for (key, fact) in [("a", a), ("b", b), ("unrelated", unrelated)] {
                var value = UsageLaneDelta()
                value.facts = [fact]
                try commit(store, value, at: home.now, key: "\(key)/events.jsonl", offset: 100)
            }
            try store.db.execute("""
            UPDATE usage_receipts SET billing = NULL;
            UPDATE record_usage SET billed_n = 0, billed_nano_sum = 0, billed_tokens_sum = 0;
            """)
            try store.seedBillingBackfill()
            for _ in 0..<2 {
                _ = try store.commitBillingSlice(
                    facts: [a, b], sessionKey: "a", relativePath: "a/events.jsonl",
                    progress: 100, inOversizeRecord: false, endOfSweep: true
                )
            }
            let stalled = try XCTUnwrap(store.billingBackfills()["a/events.jsonl"])
            let stallEpoch = try XCTUnwrap(stalled.stallEpoch)
            XCTAssertFalse(try store.billingMarkerWoken(relativePath: "a/events.jsonl", stallEpoch: stallEpoch))
            XCTAssertEqual(try store.claimLegacyBilling([unrelated], sessionKey: "unrelated"), 1)
            XCTAssertGreaterThan(try store.billingEpoch(), stallEpoch)
            XCTAssertFalse(try store.billingMarkerWoken(relativePath: "a/events.jsonl", stallEpoch: stallEpoch),
                           "A different \(unrelatedDimension) must not wake this marker")
            XCTAssertEqual(try store.billingBackfills()["a/events.jsonl"], stalled)
            try store.db.prepare("SELECT changed FROM billing_scan WHERE rel_path = 'a/events.jsonl'")
                .query { XCTAssertEqual($0.int(0), 0) }
            // B's sole candidate fits its row on the second sweep and changes
            // the bucket A actually deferred, even though A's marker is idle.
            for _ in 0..<2 {
                _ = try store.commitBillingSlice(
                    facts: [b], sessionKey: "b", relativePath: "b/events.jsonl",
                    progress: 100, inOversizeRecord: false, endOfSweep: true
                )
            }
            let changedEpoch = try store.billingEpoch()
            XCTAssertTrue(try store.billingMarkerWoken(relativePath: "a/events.jsonl", stallEpoch: stallEpoch))
            try store.db.prepare("SELECT changed FROM billing_scan WHERE rel_path = 'a/events.jsonl'")
                .query { XCTAssertEqual($0.int(0), changedEpoch) }
            let resolved = try store.commitBillingSlice(
                facts: [a, b], sessionKey: "a", relativePath: "a/events.jsonl",
                progress: 100, inOversizeRecord: false, endOfSweep: true
            )
            XCTAssertEqual(resolved.claimed, 1)
            XCTAssertTrue(resolved.markerDone)
            XCTAssertEqual(try store.recordUsage().reduce(0) { $0 + $1.counts.billedNanoAiu }, 1_300_000_000_000)
            XCTAssertEqual(try store.usageReceiptCount(), 3)
        }
    }

    func testClaimLegacyBillingFailureIsAtomicStandaloneAndInsideCallerTransaction() throws {
        let home = try SyntheticHome()
        for callerTransaction in [false, true] {
            let store = try AggregateStore(location: .inMemory)
            let value = delta(id: 1, at: home.now)
            try commit(store, value, at: home.now)
            try store.db.execute("""
            UPDATE usage_receipts SET billing = NULL;
            CREATE TRIGGER synthetic_reject_billed_sum BEFORE UPDATE OF billed_n ON record_usage
            BEGIN SELECT RAISE(ABORT, 'synthetic billed sum failure'); END;
            """)
            var fact = try XCTUnwrap(value.facts.first)
            fact.billedNanoAiu = 100_000_000_000
            func claim() throws -> Int {
                if callerTransaction {
                    return try store.db.transaction {
                        XCTAssertTrue(store.db.isInTransaction)
                        return try store.claimLegacyBilling([fact], sessionKey: "session-a")
                    }
                }
                return try store.claimLegacyBilling([fact], sessionKey: "session-a")
            }
            XCTAssertFalse(store.db.isInTransaction)
            XCTAssertThrowsError(try claim()) {
                XCTAssertTrue(String(describing: $0).contains("synthetic billed sum failure"))
            }
            XCTAssertFalse(store.db.isInTransaction)
            try store.db.prepare("SELECT billing FROM usage_receipts").query { XCTAssertTrue($0.isNull(0)) }
            XCTAssertEqual(try store.recordUsage().first?.counts.billedCalls, 0)
            XCTAssertEqual(try store.billingEpoch(), 0)
            try store.db.execute("DROP TRIGGER synthetic_reject_billed_sum")
            XCTAssertEqual(try claim(), 1)
            XCTAssertFalse(store.db.isInTransaction)
            XCTAssertEqual(try store.recordUsage().first?.counts.billedNanoAiu, 100_000_000_000)
            XCTAssertEqual(try store.billingEpoch(), 1)
            XCTAssertEqual(try store.usageReceiptCount(), 1)
        }
    }

    func testLaneDuplicatesLeaveLegacyReceiptBillingForOwnershipBackfill() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        let value = delta(id: 1, at: home.now)
        try commit(store, value, at: home.now)
        try store.db.execute("UPDATE usage_receipts SET billing = NULL")
        try store.seedBillingBackfill()
        let before = try store.billingBackfills()
        var duplicate = value
        duplicate.facts[0].billedNanoAiu = 100_000_000_000
        let (_, replay) = try commit(store, duplicate, at: home.now, offset: 20)
        XCTAssertEqual(replay.accepted, 0)
        XCTAssertEqual(replay.duplicates, 1)
        XCTAssertEqual(try store.recordUsage().first?.counts.billedCalls, 0)
        XCTAssertEqual(try store.billingBackfills(), before)
        try store.db.prepare("SELECT billing FROM usage_receipts").query { XCTAssertTrue($0.isNull(0)) }
        XCTAssertEqual(try store.billingEpoch(), 0)
        let result = try store.commitBillingSlice(
            facts: duplicate.facts, sessionKey: "session-a", relativePath: "session-a/events.jsonl",
            progress: 10, inOversizeRecord: false, endOfSweep: true
        )
        XCTAssertEqual(result.claimed, 1)
        XCTAssertTrue(result.markerDone)
        XCTAssertEqual(try store.recordUsage().first?.counts.billedNanoAiu, 100_000_000_000)
        XCTAssertEqual(try store.recordUsage().first?.counts.calls, 1)
        XCTAssertEqual(try store.usageReceiptCount(), 1)
        XCTAssertEqual(try store.billingEpoch(), 1)
    }

    func testBillingScanPrunesExpiredBucketsAndOrphansAndFollowsCursorPruning() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        let old = home.now.addingTimeInterval(-40 * 86_400)
        try commit(store, delta(id: 1, at: old), at: old, key: "old/events.jsonl")
        try commit(store, delta(id: 2, at: home.now), at: home.now, key: "recent/events.jsonl")
        try store.seedBillingBackfill()
        let insert = try store.db.prepare("""
        INSERT INTO billing_scan(rel_path, quarter, provider, model, prev, pending)
        VALUES(?, ?, 'Synthetic Provider', 'gpt-5', 2, 1)
        """)
        for (path, date) in [
            ("old/events.jsonl", old), ("old/events.jsonl", home.now),
            ("recent/events.jsonl", old), ("recent/events.jsonl", home.now),
            ("orphan/events.jsonl", home.now)
        ] {
            try insert.run([.text(path), .int(QuarterBucket.of(date))])
        }
        try store.prune(retentionDays: 30, now: home.now, cursorKinds: [.otel])
        XCTAssertEqual(try store.billingBackfills().count, 2, "Unlisted lane cursors must retain their markers")
        var paths: [String] = []
        try store.db.prepare("SELECT rel_path, quarter FROM billing_scan ORDER BY rel_path").query {
            paths.append($0.text(0))
            XCTAssertEqual($0.int(1), QuarterBucket.of(home.now), "Expired scan buckets must be pruned")
        }
        XCTAssertEqual(paths, ["old/events.jsonl", "recent/events.jsonl"],
                       "Orphan scans must not outlive their marker")
        try store.prune(retentionDays: 30, now: home.now)
        XCTAssertEqual(Set(try store.billingBackfills().keys), ["recent/events.jsonl"])
        paths = []
        try store.db.prepare("SELECT rel_path FROM billing_scan").query { paths.append($0.text(0)) }
        XCTAssertEqual(paths, ["recent/events.jsonl"],
                       "Pruning the old cursor must remove both its marker and even recent scan buckets")
    }

    func testBillingScanDeletedWithCompletedDroppedRearmedOrResetMarker() throws {
        let home = try SyntheticHome()
        let key = "session-a/events.jsonl"
        for operation in ["complete", "drop", "rearm", "reset"] {
            let store = try AggregateStore(location: .inMemory)
            try commit(store, delta(id: 1, at: home.now), at: home.now, offset: 100)
            try store.seedBillingBackfill()
            try store.db.prepare("""
            INSERT INTO billing_scan(rel_path, quarter, provider, model, prev, pending)
            VALUES(?, ?, 'Synthetic Provider', 'gpt-5', 2, ?)
            """).run([.text(key), .int(QuarterBucket.of(home.now)), .int(operation == "complete" ? 0 : 1)])
            try store.db.execute("""
            UPDATE billing_backfill SET progress = 50, in_oversize = 1, sweep = 3, claims = 1,
                stall_epoch = 0, fallback = 1
            """)
            switch operation {
            case "complete":
                let result = try store.commitBillingSlice(
                    facts: [], sessionKey: "session-a", relativePath: key,
                    progress: 100, inOversizeRecord: false, endOfSweep: true
                )
                XCTAssertTrue(result.markerDone)
            case "drop":
                try store.dropBillingBackfill(relativePath: key)
            case "rearm":
                try store.rearmBillingBackfill(relativePath: key, boundary: 200, generation: 2)
            default:
                try store.resetAll()
                XCTAssertTrue(try store.recordUsage().isEmpty)
                XCTAssertTrue(try store.loadUsageLaneCursors().isEmpty)
                XCTAssertEqual(try store.usageReceiptCount(), 0)
            }
            try store.db.prepare("SELECT COUNT(*) FROM billing_scan").query {
                XCTAssertEqual($0.int(0), 0, "\(operation) must delete the marker's scan state")
            }
            if operation == "rearm" {
                let marker = try XCTUnwrap(store.billingBackfills()[key])
                XCTAssertEqual(marker.boundary, 200)
                XCTAssertEqual(marker.generation, 2)
                XCTAssertEqual(marker.progress, 0)
                XCTAssertEqual(marker.sweep, 0)
                XCTAssertEqual(marker.claims, 0)
                XCTAssertFalse(marker.inOversizeRecord)
                XCTAssertNil(marker.stallEpoch)
                XCTAssertFalse(marker.fallback)
            } else {
                XCTAssertTrue(try store.billingBackfills().isEmpty)
            }
        }
    }

    func testBillingBackfillRollsBackReceiptAmountAndProgressTogetherAndReplayIsIdempotent() throws {
        let home = try SyntheticHome()
        for done in [false, true] {
            let store = try AggregateStore(location: .inMemory)
            let value = delta(id: 1, at: home.now)
            try commit(store, value, at: home.now, offset: 100)
            try store.db.execute("UPDATE usage_receipts SET billing = NULL")
            try store.seedBillingBackfill()
            let before = try XCTUnwrap(store.billingBackfills()["session-a/events.jsonl"])
            var fact = try XCTUnwrap(value.facts.first)
            fact.billedNanoAiu = 123_000_000_000
            var absentReceipt = usageFact(999, at: home.now)
            absentReceipt.billedNanoAiu = 900_000_000_000
            let operation = done ? "DELETE" : "UPDATE"
            try store.db.execute("""
            CREATE TRIGGER synthetic_reject_billing_progress BEFORE \(operation) ON billing_backfill
            BEGIN SELECT RAISE(ABORT, 'synthetic billing progress failure'); END;
            """)
            XCTAssertThrowsError(try store.commitBillingBackfill(
                facts: [fact, absentReceipt], sessionKey: "session-a", relativePath: "session-a/events.jsonl",
                progress: 50, inOversizeRecord: false, done: done
            )) { XCTAssertTrue(String(describing: $0).contains("synthetic billing progress failure")) }
            XCTAssertEqual(try store.billingBackfills()["session-a/events.jsonl"], before)
            XCTAssertEqual(try store.recordUsage().first?.counts.billedCalls, 0)
            try store.db.prepare("SELECT billing FROM usage_receipts").query { XCTAssertTrue($0.isNull(0)) }
            XCTAssertEqual(try store.usageReceiptCount(), 1)
            try store.db.execute("DROP TRIGGER synthetic_reject_billing_progress")
            XCTAssertEqual(try store.commitBillingBackfill(
                facts: [fact, fact, absentReceipt], sessionKey: "session-a", relativePath: "session-a/events.jsonl",
                progress: 50, inOversizeRecord: true, done: done
            ), 1)
            if done {
                XCTAssertTrue(try store.billingBackfills().isEmpty)
            } else {
                let marker = try XCTUnwrap(store.billingBackfills()["session-a/events.jsonl"])
                XCTAssertEqual(marker.progress, 50)
                XCTAssertTrue(marker.inOversizeRecord)
            }
            XCTAssertEqual(try store.commitBillingBackfill(
                facts: [fact], sessionKey: "session-a", relativePath: "session-a/events.jsonl",
                progress: 100, inOversizeRecord: false, done: true
            ), 0)
            let counts = try XCTUnwrap(store.recordUsage().first?.counts)
            XCTAssertEqual(counts.billedCalls, 1)
            XCTAssertEqual(counts.billedNanoAiu, 123_000_000_000)
            XCTAssertEqual(counts.billedTokens, 12)
            XCTAssertEqual(counts.calls, 1)
            XCTAssertEqual(counts.displayedTokens, 12)
            XCTAssertEqual(try store.usageReceiptCount(), 1, "Backfill must never insert even a missing receipt")
            XCTAssertEqual(try store.recordTools().first?.calls, 1)
            XCTAssertEqual(try store.loadUsageLaneCursors()["session-a/events.jsonl"]?.cursor.offset, 100)
        }
    }

    func testLegacyBillingResolvesAbsentAndZeroBillsAndCannotReapplyFinalReceipts() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        var value = delta(id: 1, at: home.now)
        value.facts.append(usageFact(2, at: home.now))
        value.facts.append(usageFact(3, at: home.now))
        try commit(store, value, at: home.now)
        try store.db.execute("UPDATE usage_receipts SET billing = NULL")
        var zero = value.facts[1]
        zero.billedNanoAiu = 0
        var paid = value.facts[2]
        paid.billedNanoAiu = 50_000_000_000
        XCTAssertEqual(try store.db.transaction {
            try store.claimLegacyBilling([value.facts[0], zero, paid, paid], sessionKey: "session-a")
        }, 2)
        var flags: [Int64: Int64] = [:]
        try store.db.prepare("SELECT digest, billing FROM usage_receipts").query { flags[$0.int(0)] = $0.int(1) }
        XCTAssertEqual(flags, [1: 0, 2: 1, 3: 1])
        let before = try XCTUnwrap(store.recordUsage().first?.counts)
        XCTAssertEqual(before.billedCalls, 2)
        XCTAssertEqual(before.billedNanoAiu, 50_000_000_000)
        XCTAssertEqual(before.billedTokens, 24)
        var formerlyAbsent = value.facts[0]
        formerlyAbsent.billedNanoAiu = 900_000_000_000
        XCTAssertEqual(try store.db.transaction {
            try store.claimLegacyBilling([formerlyAbsent, zero, paid], sessionKey: "session-a")
        }, 0)
        XCTAssertEqual(try store.recordUsage().first?.counts, before)
        XCTAssertEqual(try store.usageReceiptCount(), 3)
    }

    @discardableResult
    private func commit(
        _ store: AggregateStore, _ delta: UsageLaneDelta, at now: Date,
        key: String = "session-a/events.jsonl", offset: Int64 = 10, capacity: Int = 1_000
    ) throws -> (UsageLaneCursor, UsageLaneCommitResult) {
        try store.commitUsageLane(
            delta: delta, sessionKey: String(key.split(separator: "/")[0]),
            lane: UsageLaneCursor(cursor: syntheticCursor(offset: offset), counters: UsageLaneCounters()),
            key: key, receiptCapacity: capacity, at: now
        )
    }

    private func delta(id: Int64, at now: Date, category: String = "chat") -> UsageLaneDelta {
        var delta = UsageLaneDelta()
        delta.facts = [usageFact(id, at: now)]
        delta.observe(QuotaFact(category: category, entitlementRequests: 10, isUnlimited: false,
                                remainingPercentage: 80, resetDate: nil, observedAt: now))
        return delta
    }

    func testCursorFailureRollsBackReceiptsTokensToolsAndQuotasThenReplayIsIdempotent() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .directory(home.storeURL))
        try store.db.execute("""
        CREATE TRIGGER synthetic_reject_usage_cursor BEFORE INSERT ON usage_cursors
        BEGIN SELECT RAISE(ABORT, 'synthetic usage commit failure'); END;
        """)
        let value = delta(id: 1, at: home.now)
        XCTAssertThrowsError(try commit(store, value, at: home.now)) { error in
            XCTAssertTrue(String(describing: error).contains("synthetic usage commit failure"))
        }
        XCTAssertEqual(try store.usageReceiptCount(), 0)
        XCTAssertTrue(try store.recordUsage().isEmpty)
        XCTAssertTrue(try store.recordTools().isEmpty)
        XCTAssertTrue(try store.latestQuotas().isEmpty)
        XCTAssertTrue(try store.loadUsageLaneCursors().isEmpty)
        try store.db.execute("DROP TRIGGER synthetic_reject_usage_cursor")
        let (lane, result) = try commit(store, value, at: home.now)
        XCTAssertEqual(result.accepted, 1)
        XCTAssertEqual(lane.counters.accepted, 1)
        XCTAssertEqual(try store.loadUsageLaneCursors()["session-a/events.jsonl"], lane)
        let restarted = try AggregateStore(location: .directory(home.storeURL))
        let (_, replay) = try commit(restarted, value, at: home.now, offset: 20)
        XCTAssertEqual(replay.accepted, 0)
        XCTAssertEqual(replay.duplicates, 1)
        XCTAssertEqual(try restarted.usageReceiptCount(), 1)
        XCTAssertEqual(try restarted.recordUsage().first?.counts.displayedTokens, 12)
        XCTAssertEqual(try restarted.recordTools().first?.calls, 1)
        XCTAssertEqual(try restarted.loadUsageLaneCursors()["session-a/events.jsonl"]?.cursor.offset, 20)
        XCTAssertTrue(try restarted.usage().isEmpty, "A lane commit must not populate legacy measured usage")
        XCTAssertTrue(try restarted.loadCursors().isEmpty)
    }

    func testReceiptCapacityFailureKeepsPreviousCursorAndDoesNotPartiallyCommitBatch() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        let (before, _) = try commit(store, delta(id: 1, at: home.now), at: home.now, capacity: 2)
        var batch = delta(id: 2, at: home.now.addingTimeInterval(60))
        batch.facts.append(usageFact(3, at: home.now))
        XCTAssertThrowsError(try commit(store, batch, at: home.now, offset: 30, capacity: 2)) {
            XCTAssertTrue($0 is UsageReceiptCapacityExceeded)
        }
        XCTAssertEqual(try store.usageReceiptCount(), 1)
        XCTAssertEqual(try store.loadUsageLaneCursors()["session-a/events.jsonl"], before)
        XCTAssertEqual(try store.recordUsage().first?.counts.calls, 1)
        XCTAssertEqual(try store.recordTools().first?.calls, 1)
        XCTAssertEqual(try store.latestQuotas().first?.observedAt, home.now)
        let (_, retried) = try commit(store, batch, at: home.now, offset: 30, capacity: 3)
        XCTAssertEqual(retried.accepted, 2, "Rolled-back receipts must not make retry look duplicated")
        XCTAssertEqual(try store.usageReceiptCount(), 3)
        XCTAssertEqual(try store.recordUsage().first?.counts.calls, 3)
    }

    func testQuotaLatestWinsByObservationNotCommitOrFileOrder() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        func quotas(_ time: Date, _ percent: Double) -> UsageLaneDelta {
            var value = UsageLaneDelta()
            value.observe(QuotaFact(category: "chat", entitlementRequests: nil, isUnlimited: nil,
                                    remainingPercentage: percent, resetDate: nil, observedAt: time))
            return value
        }
        let newer = home.now.addingTimeInterval(100)
        try commit(store, quotas(newer, 72.5), at: home.now, key: "new/events.jsonl")
        try commit(store, quotas(home.now, 99), at: newer, key: "old/events.jsonl")
        try commit(store, quotas(newer, 1), at: newer, key: "equal/events.jsonl")
        var saved = try XCTUnwrap(store.latestQuotas().first)
        XCTAssertEqual(saved.remainingPercentage, 72.5)
        XCTAssertEqual(saved.observedAt, newer)
        try commit(store, quotas(newer.addingTimeInterval(1), 60), at: newer)
        saved = try XCTUnwrap(store.latestQuotas().first)
        XCTAssertEqual(saved.remainingPercentage, 60)
        XCTAssertNil(saved.entitlementRequests)
        XCTAssertNil(saved.isUnlimited)
    }

    func testDistinctToolCapFoldsExcessIntoOtherWithoutLosingCalls() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        var value = UsageLaneDelta()
        // Separate records keep each record below the adapter's work bound.
        for index in 0..<270 {
            value.facts.append(usageFact(Int64(index), at: home.now, tools: [("tool-\(index)", 1)]))
        }
        try commit(store, value, at: home.now)
        let tools = try store.recordTools()
        XCTAssertEqual(Set(tools.map(\.tool)).count, 256)
        XCTAssertEqual(tools.reduce(0) { $0 + $1.calls }, 270)
        XCTAssertEqual(tools.first { $0.tool == "other" }?.calls, 15)
        let known = try XCTUnwrap(tools.first { $0.tool != "other" }?.tool)
        value.facts = [usageFact(300, at: home.now, tools: [(known, 4), ("new-after-cap", 3)])]
        try commit(store, value, at: home.now)
        let after = try store.recordTools()
        XCTAssertEqual(Set(after.map(\.tool)).count, 256)
        XCTAssertEqual(after.first { $0.tool == known }?.calls, 5)
        XCTAssertEqual(after.first { $0.tool == "other" }?.calls, 18)
    }

    func testRetentionPrunesAllLaneTablesAndProtectsUnlistedCursors() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        let old = home.now.addingTimeInterval(-40 * 86_400)
        let cutoff = home.now.addingTimeInterval(-30 * 86_400)
        try commit(store, delta(id: 1, at: old, category: "chat"), at: old, key: "old/events.jsonl")
        try commit(store, delta(id: 2, at: cutoff, category: "completions"),
                   at: cutoff, key: "boundary/events.jsonl")
        try commit(store, delta(id: 3, at: home.now, category: "premium_interactions"),
                   at: home.now, key: "recent/events.jsonl")
        XCTAssertEqual(try store.usageReceiptCount(), 3) // Prime the receipt-count cache.
        try store.prune(retentionDays: 30, now: home.now, cursorKinds: [.otel])
        XCTAssertEqual(try store.recordUsage().map(\.quarter).sorted(),
                       [QuarterBucket.of(cutoff), QuarterBucket.of(home.now)])
        XCTAssertEqual(try store.recordTools().reduce(0) { $0 + $1.calls }, 2)
        XCTAssertEqual(try store.usageReceiptCount(), 2)
        XCTAssertEqual(Set(try store.latestQuotas().map(\.category)), ["completions", "premium_interactions"])
        XCTAssertEqual(try store.loadUsageLaneCursors().count, 3,
                       "An incomplete/unavailable session listing must not discard old lane cursors")
        try store.prune(retentionDays: 30, now: home.now)
        XCTAssertEqual(Set(try store.loadUsageLaneCursors().keys),
                       ["boundary/events.jsonl", "recent/events.jsonl"])
        try store.resetAll()
        XCTAssertEqual(try store.usageReceiptCount(), 0)
        XCTAssertTrue(try store.recordUsage().isEmpty)
        XCTAssertTrue(try store.recordTools().isEmpty)
        XCTAssertTrue(try store.latestQuotas().isEmpty)
        XCTAssertTrue(try store.loadUsageLaneCursors().isEmpty)
    }

    func testV3DatabaseMigratesInPlacePreservingEveryLegacyTable() throws {
        let home = try SyntheticHome()
        try home.directory("aggregate-store")
        let path = home.storeURL.appendingPathComponent(AggregateStore.fileName).path
        // Construct a pre-lane file: v3's seven table definitions, and no v4
        // tables at all. The core definitions are unchanged from v3; obtain
        // those definitions only, not a v4 file with a relabeled version.
        do {
            let definitions = try AggregateStore(location: .inMemory)
            let v3 = try SQLiteDatabase(path: path)
            var schemas: [String] = []
            try definitions.db.prepare("""
            SELECT sql FROM sqlite_master WHERE type = 'table' AND name IN
            ('meta','cursors','sessions','session_models','invocations','usage_hourly','session_summaries')
            """).query { schemas.append($0.text(0)) }
            XCTAssertEqual(schemas.count, 7)
            for schema in schemas { try v3.execute(schema) }
            try v3.execute("""
            INSERT INTO meta VALUES('schema_version','3');
            INSERT INTO sessions(session_key, records, latest_model, updated_at) VALUES('legacy',7,'gpt-5',1);
            INSERT INTO session_models VALUES('legacy','gpt-5','session.selection',1);
            INSERT INTO invocations(session_key,call_digest,starts,updated_at) VALUES('legacy','digest',2,1);
            INSERT INTO usage_hourly(hour_bucket,session_key,model,basis,facts,input_sum,input_n)
                VALUES(1,'legacy','gpt-5','otel.chat_span',1,123,1);
            INSERT INTO session_summaries VALUES('legacy','gpt-5',456,NULL,NULL,NULL,NULL);
            INSERT INTO cursors(source_kind,rel_path,generation,device,inode,offset,size_at_commit,
                head_length,head_digest,in_oversize,committed_at,last_seen_at)
                VALUES('session-events','legacy/events.jsonl',3,42,77,987,987,0,'',0,1,1);
            """)
        }
        let store = try AggregateStore(location: .directory(home.storeURL))
        var version = ""
        try store.db.prepare("SELECT value FROM meta WHERE key = 'schema_version'").query { version = $0.text(0) }
        XCTAssertEqual(version, AggregateStore.schemaVersion)
        XCTAssertEqual(try store.sessions().first?.records, 7)
        XCTAssertEqual(try store.sessions().first?.latestSelectedModel, "gpt-5")
        XCTAssertEqual(try store.sessionModels()["legacy"]?.first?.model, "gpt-5")
        XCTAssertEqual(try store.invocations().first?.starts, 2)
        XCTAssertEqual(try store.usage().first?.totals.input.sum, 123)
        XCTAssertEqual(try store.sessionSummaries()["legacy"]?.first?.totals.input.sum, 456)
        XCTAssertEqual(try store.loadCursors().values.first?.offset, 987)
        XCTAssertTrue(try store.recordUsage().isEmpty)
        XCTAssertTrue(try store.loadUsageLaneCursors().isEmpty)
        try commit(store, delta(id: 1, at: home.now), at: home.now)
        XCTAssertEqual(try store.recordUsage().first?.counts.calls, 1)
        XCTAssertEqual(try store.sessions().first?.records, 7)
    }
}
