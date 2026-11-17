import Foundation
import XCTest
@testable import CAMCore

final class CanonicalAccountingTests: XCTestCase {
    func testFrameKeepsUncappedExactSessionAndHistoryModelCostAccountingAcrossLocalDays() throws {
        let pricing = try pricingSnapshot(revision: 7)
        // Include a DST boundary and a non-whole-hour local midnight.
        for (zone, timestamp) in [
            ("America/Los_Angeles", "2026-11-01T20:00:00Z"),
            ("Asia/Kathmandu", "2026-11-10T12:00:00Z")
        ] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let now = try XCTUnwrap(ISO8601DateFormatter().date(from: timestamp))
            let today = calendar.startOfDay(for: now)
            func counts(_ input: Int64, output: Int64? = 0, calls: Int64 = 1) -> TokenCounts {
                var value = TokenCounts()
                value.calls = calls
                value.input = TokenStat(sum: input, known: calls)
                value.output = TokenStat(sum: output ?? 0, known: output == nil ? 0 : calls)
                value.cacheRead = TokenStat(sum: 0, known: calls)
                value.cacheWrite = TokenStat(sum: 0, known: calls)
                return value
            }
            func row(_ key: String, _ date: Date, _ counts: TokenCounts,
                     model: String = "gpt-5.1", latest: Date? = nil) -> StoredRecordUsage {
                StoredRecordUsage(quarter: QuarterBucket.of(date), sessionKey: key,
                                  provider: "OpenAI", model: model, counts: counts, latestAt: latest)
            }
            var rows = (0..<205).map { index in
                row(String(format: "session-%03d", index), now, counts(1_000, output: 100),
                    latest: now.addingTimeInterval(-Double(index)))
            }
            var mixed = counts(1_000, calls: 2)
            mixed.billedCalls = 1
            mixed.billedNanoAiu = 100_000_000_000
            mixed.billedTokens = 900
            rows.append(row("unlisted", now, mixed))
            rows.append(row("Session-000", now, counts(5, output: nil), model: "unknown"))
            let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
            rows.append(row("session-000", yesterday.addingTimeInterval(3_600), counts(99)))
            let older = try XCTUnwrap(calendar.date(byAdding: .month, value: -2, to: today))
            rows.append(row("old-retained", older, counts(777)))
            var lane = TokenLaneStatus()
            lane.state = .replaying
            lane.pendingBytes = 42
            lane.billingBackfillFiles = 1
            let frame = TokenUsageBuilder.accountingFrame(
                periods: [.day, .month], selected: .total, calendar: calendar, now: now, pricing: pricing,
                rows: rows, tools: [], quotas: [], earliestQuarter: QuarterBucket.of(older),
                hasAnyData: true, lane: lane, retentionDays: 180, title: { _ in nil }
            )
            let day = frame.today
            XCTAssertEqual(day.totals.calls, 208)
            XCTAssertEqual(day.totals.displayedTokens, 226_505)
            XCTAssertEqual(day.cost.usd, 0.5742, accuracy: 1e-12)
            XCTAssertEqual(day.cost.billedNanoAiu, 100_000_000_000)
            XCTAssertEqual(day.cost.totalUSD, 1.5742, accuracy: 1e-12)
            XCTAssertEqual(day.cost.state, .billedPartial)
            XCTAssertFalse(day.totals.isComplete)
            XCTAssertEqual(day.sessions.count, 200)
            XCTAssertEqual(day.sessionCount, 207)
            XCTAssertEqual(frame.todaySessions.count, 207)
            XCTAssertFalse(day.sessions.contains { $0.sessionKey == "session-204" })
            XCTAssertEqual(frame.todaySessions["session-204"]?.counts.displayedTokens, 1_100)
            XCTAssertEqual(frame.todaySessions["session-000"]?.counts.displayedTokens, 1_100)
            XCTAssertEqual(frame.todaySessions["Session-000"]?.counts.displayedTokens, 5,
                           "Exact, case-sensitive session keys must not be re-attributed")
            XCTAssertNil(frame.todaySessions["old-retained"])
            var summed = TokenCounts()
            var sessionCost = CostEstimate()
            for value in frame.todaySessions.values {
                summed.merge(value.counts)
                sessionCost.merge(value.cost)
            }
            XCTAssertEqual(summed, day.totals)
            XCTAssertEqual(sessionCost.billedNanoAiu, day.cost.billedNanoAiu)
            XCTAssertEqual(sessionCost.usd, day.cost.usd, accuracy: 1e-12)
            XCTAssertEqual(frame.history.count, 14)
            for history in frame.history {
                let expected = TokenUsageBuilder(
                    calendar: calendar, now: history.day.addingTimeInterval(3_600), period: .day, pricing: pricing
                ).build(rows: rows, tools: [], quotas: [], earliestQuarter: QuarterBucket.of(older),
                        hasAnyData: true, lane: lane, retentionDays: 180, title: { _ in nil })
                XCTAssertEqual(history.counts, expected.totals)
                XCTAssertEqual(history.cost, expected.cost)
                assertModels(history.models, expected.models)
            }
            let last = try XCTUnwrap(frame.history.last)
            XCTAssertEqual(last.counts, day.totals)
            XCTAssertEqual(last.cost, day.cost)
            assertModels(last.models, day.models)
            for period in TokenPeriod.allCases {
                let projected = try XCTUnwrap(frame.projection(period))
                let oldAPI = TokenUsageBuilder(calendar: calendar, now: now, period: period, pricing: pricing)
                    .build(rows: rows, tools: [], quotas: [], earliestQuarter: QuarterBucket.of(older),
                           hasAnyData: true, lane: lane, retentionDays: 180, title: { _ in nil })
                XCTAssertEqual(projected.totals, oldAPI.totals)
                XCTAssertEqual(projected.cost, oldAPI.cost)
                assertModels(projected.models, oldAPI.models)
                XCTAssertEqual(projected.generatedAt, now)
                XCTAssertEqual(projected.pricingRevision, 7)
                XCTAssertEqual(projected.lane, lane)
            }
            XCTAssertEqual(frame.projection(.total)?.totals.displayedTokens, 227_381)
        }
    }

    func testCanonicalRecordsWithoutLifecycleAndCrossFileDuplicatesStayIsolatedFromDiagnostics() throws {
        let home = try SyntheticHome()
        let canonical = usageRecord(["apiCallId": "canonical", "inputTokens": 1_000, "outputTokens": 200])
        try home.events("session-a", [
            canonical,
            event("assistant.usage", ["inputTokens": 11, "outputTokens": 5]),
            event("subagent.completed", ["toolCallId": "sub", "totalTokens": 70]),
            event("session.shutdown", ["modelMetrics": ["gpt-5": ["inputTokens": 3_000, "outputTokens": 400]]])
        ])
        try home.otel("diagnostic", [chatSpan("matched", session: "session-a"), chatSpan("unmatched")])
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: home.now)
        try home.events("duplicate-owner", [canonical])
        let store = try AggregateStore(location: .directory(home.storeURL))
        var delta = UsageLaneDelta()
        delta.facts = [usageFact(-543, at: home.now)]
        _ = try store.commitUsageLane(
            delta: delta, sessionKey: "outside-lifecycle",
            lane: UsageLaneCursor(cursor: syntheticCursor(), counters: UsageLaneCounters()),
            key: "outside-lifecycle/events.jsonl", receiptCapacity: 100, at: home.now
        )
        let snapshot = collector.runPass(now: home.now.addingTimeInterval(1)).snapshot
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let frame = try XCTUnwrap(collector.accountingFrame(
            periods: [.day, .month], selected: .total, now: home.now, calendar: calendar
        ))
        XCTAssertFalse(snapshot.sessions.contains { $0.key == "outside-lifecycle" })
        XCTAssertEqual(frame.today.totals.calls, 2)
        XCTAssertEqual(frame.today.totals.displayedTokens, 1_212)
        XCTAssertEqual(frame.todaySessions["outside-lifecycle"]?.counts.displayedTokens, 12)
        XCTAssertEqual(frame.todaySessions["session-a"]?.counts.displayedTokens, 1_200)
        XCTAssertNil(frame.todaySessions["duplicate-owner"])
        XCTAssertEqual(frame.lane.receipts, 2)
        XCTAssertGreaterThan(frame.lane.counters.duplicates, 0)
        XCTAssertEqual(frame.history.last?.counts, frame.today.totals)
        let session = try XCTUnwrap(snapshot.sessions.first { $0.key == "session-a" })
        XCTAssertEqual(session.subagentSelfReportedTotal.sum, 70)
        XCTAssertEqual(session.summaryUsage.first?.totals.inputPlusOutputIfComplete, 3_400)
        XCTAssertEqual(session.perCallUsage.count, 2)
        XCTAssertFalse(snapshot.unmatchedMeasuredUsage.isEmpty)
    }

    func testEmptyReadableStoreAndUnavailableSourceDifferFromFailedAggregateReads() throws {
        let home = try SyntheticHome()
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: home.now)
        let empty = try XCTUnwrap(collector.accountingFrame(periods: [.month], selected: nil, now: home.now))
        XCTAssertFalse(empty.today.hasAnyData)
        XCTAssertEqual(empty.today.totals.calls, 0)
        XCTAssertEqual(empty.history.count, 14)
        XCTAssertEqual(empty.lane.state, .caughtUp)

        try FileManager.default.removeItem(at: home.path(".copilot/session-state"))
        _ = collector.runPass(now: home.now.addingTimeInterval(1))
        let unavailableSource = try XCTUnwrap(collector.accountingFrame(periods: [.day], selected: nil, now: home.now))
        XCTAssertEqual(unavailableSource.lane.state, .rootUnavailable)
        let store = try AggregateStore(location: .directory(home.storeURL))
        for table in ["record_usage", "record_tools", "quota_latest"] {
            try store.db.execute("ALTER TABLE \(table) RENAME TO synthetic_unreadable")
            XCTAssertNil(collector.accountingFrame(periods: [.day, .month], selected: .total, now: home.now),
                         "A failed \(table) read must not masquerade as an empty success")
            try store.db.execute("ALTER TABLE synthetic_unreadable RENAME TO \(table)")
            XCTAssertNotNil(collector.accountingFrame(periods: [.day], selected: nil, now: home.now))
        }
    }

    func testAccountingServiceLifecycleAndRequestedPeriodsUseOneCalendarAndPricing() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [usageRecord()])
        let roots = home.roots
        let initial = expectation(description: "Initial synthetic scan")
        initial.assertForOverFulfill = false
        let service = CollectorService(
            settings: MonitorSettings(pollIntervalSeconds: 300), storeLocation: .inMemory,
            collectorFactory: { Collector(roots: roots, settings: $0, storeLocation: $1) },
            onUpdate: { _ in initial.fulfill() }
        )
        defer { service.stop() }
        let before = expectation(description: "Not started")
        service.requestAccountingFrame(periods: [.day, .month], selected: .total) {
            XCTAssertNil($0)
            before.fulfill()
        }
        wait(for: [before], timeout: 5)
        service.start()
        wait(for: [initial], timeout: 5)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Kathmandu"))
        let requestedCalendar = calendar
        let pricing = try pricingSnapshot(revision: 7)
        let queried = expectation(description: "Shared accounting frame")
        service.requestAccountingFrame(periods: [.day, .month], selected: .total,
                                       calendar: requestedCalendar, pricing: pricing) { frame in
            XCTAssertNotNil(frame)
            XCTAssertEqual(frame?.projection(.total)?.totals.displayedTokens, 12)
            XCTAssertEqual(frame?.selectedPeriod, .total)
            for period in TokenPeriod.allCases {
                let projection = frame?.projection(period)
                XCTAssertNotNil(projection)
                XCTAssertEqual(projection?.generatedAt, frame?.generatedAt)
                XCTAssertEqual(projection?.timeZoneIdentifier, requestedCalendar.timeZone.identifier)
                XCTAssertEqual(projection?.pricingRevision, 7)
            }
            queried.fulfill()
        }
        wait(for: [queried], timeout: 5)
        service.stop()
        let after = expectation(description: "Stopped")
        service.requestAccountingFrame(periods: [.day], selected: nil) {
            XCTAssertNil($0)
            after.fulfill()
        }
        wait(for: [after], timeout: 5)
    }

    func testWindowedFrameMatchesUnwindowedReferenceForLongRetentionAndRecentInputs() throws {
        let input = try boundaryInput(zone: "UTC", timestamp: "2026-11-17T12:00:00Z")
        for (periods, selected) in [
            (Set<TokenPeriod>([.day, .month]), TokenPeriod.total),
            (Set<TokenPeriod>([.month, .total]), nil),
            (Set<TokenPeriod>(), .month),
            (Set<TokenPeriod>([.day]), nil)
        ] {
            var window = input
            let requested = periods.union(selected.map { [$0] } ?? [])
            let bounds = TokenUsageBuilder.frameWindow(periods: requested, calendar: input.calendar, now: input.now)
            // Exercise both the union containing years of Total rows and
            // already-windowed inputs returned by a non-Total store query.
            if let since = bounds.rowsSinceQuarter { window.rows.removeAll { $0.quarter < since } }
            if let since = bounds.toolsSinceQuarter { window.tools.removeAll { $0.quarter < since } }
            let actual = window.frame(periods: periods, selected: selected)
            assertFrames(actual, window.unwindowedReference(periods: periods, selected: selected))
            XCTAssertEqual(actual.today.sessions.count, 200)
            XCTAssertGreaterThan(actual.todaySessions.count, 200)
            XCTAssertNotNil(actual.todaySessions["session-204"])
            XCTAssertNotNil(actual.todaySessions["Session-000"])
            XCTAssertNotEqual(actual.todaySessions["Session-000"]?.counts, actual.todaySessions["session-000"]?.counts)
            XCTAssertFalse(actual.today.sessions.contains { $0.sessionKey == "session-204" })
            if let total = actual.projection(.total) {
                XCTAssertNotNil(total.sessions.first { $0.sessionKey == "old-retained" })
                XCTAssertGreaterThan(total.totals.calls, actual.today.totals.calls)
            }
        }
        var empty = input
        empty.rows = []
        empty.tools = []
        empty.quotas = []
        empty.earliestQuarter = nil
        empty.hasAnyData = false
        empty.lane.state = .rootUnavailable
        assertFrames(empty.frame(periods: [.month], selected: nil),
                     empty.unwindowedReference(periods: [.month], selected: nil))
    }

    func testWindowedFrameKeepsHeatmapAndHistoryQuarterBoundariesAcrossTimeZonesAndDST() throws {
        for (zone, timestamp, hours) in [
            ("America/Los_Angeles", "2026-03-08T19:00:00Z", 23),
            ("America/Los_Angeles", "2026-11-01T20:00:00Z", 25),
            ("America/Santiago", "2026-09-06T16:00:00Z", 23),
            ("Australia/Lord_Howe", "2026-10-04T02:00:00Z", 24),
            ("Asia/Kathmandu", "2026-11-01T06:00:00Z", 24)
        ] {
            let input = try boundaryInput(zone: zone, timestamp: timestamp)
            let builder = TokenUsageBuilder(calendar: input.calendar, now: input.now, period: .day)
            let frame = input.frame(periods: [.month], selected: .total)
            assertFrames(frame, input.unwindowedReference(periods: [.month], selected: .total))
            XCTAssertEqual(frame.today.trend.count, hours, zone)
            let firstHeatmap = try XCTUnwrap(frame.today.heatmap.first)
            XCTAssertEqual(firstHeatmap.day, builder.heatmapStart, zone)
            let heatmapRows = input.rows.filter {
                input.calendar.startOfDay(for: QuarterBucket.start($0.quarter)) == firstHeatmap.day
            }
            XCTAssertGreaterThan(firstHeatmap.tokens, 0, zone)
            XCTAssertEqual(firstHeatmap.tokens, heatmapRows.reduce(Int64(0)) { $0 + $1.counts.displayedTokens }, zone)
            XCTAssertEqual(frame.projection(.month)?.heatmap, frame.today.heatmap, zone)
            XCTAssertLessThan(firstHeatmap.day, try XCTUnwrap(frame.projection(.month)?.periodStart), zone)
            XCTAssertEqual(frame.today.earliestObservation, input.earliestQuarter.map(QuarterBucket.start), zone)

            let tomorrow = QuarterBucket.of(try XCTUnwrap(builder.dayStart(offset: 1, from: builder.today)))
            XCTAssertGreaterThan(QuarterBucket.start(tomorrow - 1), input.now, zone)
            XCTAssertNotNil(frame.todaySessions["boundary-\(tomorrow - 1)"], zone)
            XCTAssertNil(frame.todaySessions["boundary-\(tomorrow)"], zone)
            XCTAssertNil(frame.todaySessions["boundary-\(QuarterBucket.of(builder.today) - 1)"], zone)
            for history in frame.history {
                let end = try XCTUnwrap(builder.dayStart(offset: 1, from: history.day))
                let lower = QuarterBucket.of(history.day), upper = QuarterBucket.of(end)
                var counts = TokenCounts()
                for row in input.rows where row.quarter >= lower && row.quarter < upper { counts.merge(row.counts) }
                XCTAssertEqual(history.counts, counts, "\(zone): \(history.day)")
                // Independent per-day period build also checks cost/model
                // equivalence without relying on the history implementation.
                let daily = TokenUsageBuilder(calendar: input.calendar, now: history.day, period: .day, pricing: input.pricing)
                    .build(rows: input.rows, tools: [], quotas: [], earliestQuarter: input.earliestQuarter,
                           hasAnyData: true, lane: input.lane, retentionDays: input.retentionDays, title: { _ in nil })
                XCTAssertEqual(history.cost, daily.cost, zone)
                assertModels(history.models, daily.models)
            }
            XCTAssertEqual(frame.history.first?.day, builder.dayStart(offset: -13, from: builder.today), zone)
            XCTAssertEqual(frame.history.last?.counts, frame.today.totals, zone)
            XCTAssertEqual(frame.history.last?.cost, frame.today.cost, zone)
            XCTAssertEqual(frame.today.cost.state, .billedPartial, zone)
            XCTAssertFalse(frame.today.totals.isComplete, zone)
        }
    }

    func testWindowedFramePreservesUnsortedPerRowFloatingPointMergeOrder() throws {
        var input = try boundaryInput(zone: "UTC", timestamp: "2026-11-17T12:00:00Z")
        let today = QuarterBucket.of(input.calendar.startOfDay(for: input.now))
        func row(_ quarter: Int64, _ tokens: Int64) -> StoredRecordUsage {
            StoredRecordUsage(quarter: quarter, sessionKey: "order-sensitive", provider: "OpenAI", model: "gpt-5.1",
                              counts: accountingCounts(input: tokens), latestAt: nil)
        }
        input.rows = [row(today + 95, 9_000_000_000_000_000), row(today - 100_000, 17)]
        input.rows += (1...24).map { row(today + Int64($0), 1) }
        // Put excluded rows after a retained prefix and between included rows.
        input.rows.insert(row(today - 90 * 96, 11), at: 10)
        input.rows.append(row(today + 96, 13))
        let expected = input.unwindowedReference(periods: [.month], selected: .total)
        var sorted = input
        sorted.rows.sort { $0.quarter < $1.quarter }
        XCTAssertNotEqual(expected.today.cost.usd,
                          sorted.unwindowedReference(periods: [.month], selected: .total).today.cost.usd,
                          "Fixture must detect reordering, not merely compare commutative integer sums")
        assertFrames(input.frame(periods: [.month], selected: .total), expected)
    }

    func testBenchmarkWindowedAgainstUnwindowedAccountingFrame() throws {
        // Opt in for repeatable measurements; no wall-clock threshold in CI.
        // CAM_ACCOUNTING_BENCHMARK=1 swift test -c release --package-path
        // macos/CopilotAgentsMonitoring --filter CanonicalAccountingTests.testBenchmarkWindowedAgainstUnwindowedAccountingFrame
        guard ProcessInfo.processInfo.environment["CAM_ACCOUNTING_BENCHMARK"] == "1" else {
            throw XCTSkip("Set CAM_ACCOUNTING_BENCHMARK=1 to run the paired accounting benchmark")
        }
        for (name, days, selected) in [
            ("long-retention-total", 730, TokenPeriod.total),
            ("recent-no-total", 7, nil)
        ] {
            var input = try boundaryInput(zone: "UTC", timestamp: "2026-11-17T12:00:00Z")
            let end = QuarterBucket.of(input.calendar.startOfDay(for: input.now)) + 96
            input.rows = []
            input.tools = []
            input.rows.reserveCapacity(days * 96 * 2)
            input.tools.reserveCapacity(days * 96)
            for quarter in (end - Int64(days * 96))..<end {
                for index in 0..<2 {
                    let seed = quarter * 2 + Int64(index)
                    input.rows.append(StoredRecordUsage(
                        quarter: quarter, sessionKey: "bench-\(seed % 512)", provider: "OpenAI",
                        model: seed % 7 == 0 ? "unknown" : "gpt-5.1",
                        counts: accountingCounts(input: 1_000 + seed % 10_000, variant: Int(seed % 5)),
                        latestAt: QuarterBucket.start(quarter)
                    ))
                }
                input.tools.append((quarter: quarter, tool: "tool-\(quarter % 8)", calls: 1 + quarter % 3))
            }
            input.earliestQuarter = input.rows.first?.quarter
            func timed(_ optimized: Bool) -> (AccountingFrame, Double) {
                let start = DispatchTime.now().uptimeNanoseconds
                let frame = optimized
                    ? input.frame(periods: [.day, .month], selected: selected)
                    : input.unwindowedReference(periods: [.day, .month], selected: selected)
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                return (frame, elapsed)
            }
            for _ in 0..<2 {
                assertFrames(timed(true).0, timed(false).0)
            }
            var oldTimes: [Double] = [], newTimes: [Double] = []
            for iteration in 0..<7 {
                // Alternate order to avoid consistently favoring the second run.
                let first = timed(iteration % 2 == 0)
                let second = timed(iteration % 2 != 0)
                let (new, old) = iteration % 2 == 0 ? (first, second) : (second, first)
                assertFrames(new.0, old.0)
                newTimes.append(new.1)
                oldTimes.append(old.1)
            }
            let oldMedian = oldTimes.sorted()[3], newMedian = newTimes.sorted()[3]
            print("ACCOUNTING_BENCHMARK \(name) days=\(days) rows=\(input.rows.count) tools=\(input.tools.count) warmup=2 pairs=7")
            print("  before_ms=\(oldTimes.map { String(format: "%.3f", $0) }.joined(separator: ","))")
            print("  after_ms=\(newTimes.map { String(format: "%.3f", $0) }.joined(separator: ","))")
            print(String(format: "  median_before_ms=%.3f median_after_ms=%.3f speedup=%.3fx all_fields_equal=true",
                         oldMedian, newMedian, oldMedian / newMedian))
        }
    }

    private struct AccountingInput {
        let calendar: Calendar
        let now: Date
        let pricing: ModelPricingSnapshot
        var rows: [StoredRecordUsage]
        var tools: [(quarter: Int64, tool: String, calls: Int64)]
        var quotas: [QuotaCategorySnapshot]
        var earliestQuarter: Int64?
        var hasAnyData = true
        var lane: TokenLaneStatus
        let retentionDays = 1_095

        static func title(_ key: String) -> (text: String, source: SessionTitleSource)? {
            key == "session-000" ? ("Synthetic saved title", .savedName) : nil
        }

        func frame(periods: Set<TokenPeriod>, selected: TokenPeriod?) -> AccountingFrame {
            TokenUsageBuilder.accountingFrame(
                periods: periods, selected: selected, calendar: calendar, now: now, pricing: pricing,
                rows: rows, tools: tools, quotas: quotas, earliestQuarter: earliestQuarter, hasAnyData: hasAnyData,
                lane: lane, retentionDays: retentionDays, title: Self.title
            )
        }

        /// Pre-optimization frame assembly: every period and the history
        /// receive the entire union input. Deliberately never calls the
        /// optimized accountingFrame or filters its inputs.
        func unwindowedReference(periods: Set<TokenPeriod>, selected: TokenPeriod?) -> AccountingFrame {
            func builder(_ period: TokenPeriod) -> TokenUsageBuilder {
                TokenUsageBuilder(calendar: calendar, now: now, period: period, pricing: pricing)
            }
            let day = builder(.day)
            let today = day.rollUp(
                rows: rows, tools: tools, quotas: quotas, earliestQuarter: earliestQuarter, hasAnyData: hasAnyData,
                lane: lane, retentionDays: retentionDays, includeSessionLookup: true, title: Self.title
            )
            var projections: [TokenPeriod: TokenUsageSnapshot] = [.day: today.snapshot]
            for period in periods.union(selected.map { [$0] } ?? []) where period != .day {
                projections[period] = builder(period).build(
                    rows: rows, tools: tools, quotas: quotas, earliestQuarter: earliestQuarter, hasAnyData: hasAnyData,
                    lane: lane, retentionDays: retentionDays, title: Self.title
                )
            }
            return AccountingFrame(
                generatedAt: now, timeZoneIdentifier: calendar.timeZone.identifier, pricingRevision: pricing.revision,
                today: today.snapshot, projections: projections, selectedPeriod: selected,
                history: day.history(rows: rows, days: AccountingFrame.historyDays), todaySessions: today.sessions
            )
        }
    }

    private func accountingCounts(input: Int64, variant: Int = 0) -> TokenCounts {
        var counts = TokenCounts()
        counts.calls = 2
        counts.input = TokenStat(sum: input, known: 2)
        counts.output = TokenStat(sum: variant == 0 ? 0 : 37, known: variant == 2 ? 0 : 2)
        counts.cacheRead = TokenStat(sum: variant == 0 ? 0 : 5, known: 2)
        counts.cacheWrite = TokenStat(sum: 0, known: variant == 3 ? 0 : 2)
        counts.reasoning = TokenStat(sum: 3, known: 1)
        counts.durationMs = TokenStat(sum: 123, known: 1)
        counts.timedOutput = 7
        counts.timedDurationMs = 123
        if variant == 1 || variant == 4 {
            counts.billedCalls = variant == 4 ? 2 : 1
            counts.billedNanoAiu = 1_234_567
            counts.billedTokens = input / 3
        }
        return counts
    }

    private func boundaryInput(zone: String, timestamp: String) throws -> AccountingInput {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: timestamp))
        let builder = TokenUsageBuilder(calendar: calendar, now: now, period: .day)
        let month = TokenUsageBuilder(calendar: calendar, now: now, period: .month)
        let old = QuarterBucket.of(try XCTUnwrap(builder.dayStart(offset: -1_094, from: builder.today)))
        let cutoffs = [
            try XCTUnwrap(builder.rowsSinceQuarter),
            QuarterBucket.of(try XCTUnwrap(month.periodStart)),
            QuarterBucket.of(try XCTUnwrap(builder.dayStart(offset: -13, from: builder.today))),
            QuarterBucket.of(builder.today),
            QuarterBucket.of(try XCTUnwrap(builder.periodEnd)),
            QuarterBucket.of(try XCTUnwrap(month.periodEnd))
        ]
        let quarters = Set(cutoffs.flatMap { [$0 - 1, $0, $0 + 1] }).sorted()
        // Deterministic nonchronological order with exclusions throughout.
        let unsorted = quarters.enumerated().filter { $0.offset % 2 == 0 }.map(\.element).reversed()
            + quarters.enumerated().filter { $0.offset % 2 != 0 }.map(\.element)
        var rows = unsorted.enumerated().map { index, quarter in
            StoredRecordUsage(
                quarter: quarter, sessionKey: "boundary-\(quarter)",
                provider: index % 4 == 0 ? "unrecognized-provider" : "OpenAI",
                model: index % 5 == 0 ? "unknown" : "gpt-5.1",
                counts: accountingCounts(input: Int64(1_000 + index), variant: index % 5),
                latestAt: QuarterBucket.start(quarter)
            )
        }
        rows.insert(StoredRecordUsage(quarter: old, sessionKey: "old-retained", provider: "OpenAI", model: "gpt-5.1",
                                      counts: accountingCounts(input: 777), latestAt: now), at: 1)
        rows += (0..<205).map { index in
            StoredRecordUsage(quarter: QuarterBucket.of(now), sessionKey: String(format: "session-%03d", index),
                              provider: "OpenAI", model: "gpt-5.1",
                              counts: accountingCounts(input: Int64(2_000 + index), variant: index % 5),
                              latestAt: now.addingTimeInterval(-Double(index)))
        }
        rows.append(StoredRecordUsage(quarter: QuarterBucket.of(now), sessionKey: "Session-000", provider: "",
                                      model: "", counts: accountingCounts(input: 19, variant: 2), latestAt: nil))
        let tools = rows.enumerated().map { index, row in
            (quarter: row.quarter, tool: "tool-\(index % 3)", calls: Int64(index % 7 + 1))
        }
        var lane = TokenLaneStatus()
        lane.state = .replaying
        lane.filesTracked = 9
        lane.filesDiscovered = 10
        lane.pendingBytes = 42
        lane.listingIncomplete = true
        lane.receipts = 17
        lane.receiptCapacity = 1_000
        lane.billingBackfillFiles = 2
        lane.billingBackfillPendingBytes = 123
        let quotas = ["chat", "completions", "premium_interactions"].map {
            QuotaCategorySnapshot(category: $0, entitlementRequests: 100, isUnlimited: false,
                                  remainingPercentage: 37, resetDate: now.addingTimeInterval(86_400), observedAt: now)
        }
        return AccountingInput(calendar: calendar, now: now, pricing: try pricingSnapshot(revision: 19),
                               rows: rows, tools: tools, quotas: quotas, earliestQuarter: old, lane: lane)
    }

    private func assertFrames(_ actual: AccountingFrame, _ expected: AccountingFrame,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.generatedAt, expected.generatedAt, file: file, line: line)
        XCTAssertEqual(actual.timeZoneIdentifier, expected.timeZoneIdentifier, file: file, line: line)
        XCTAssertEqual(actual.pricingRevision, expected.pricingRevision, file: file, line: line)
        XCTAssertEqual(actual.selectedPeriod, expected.selectedPeriod, file: file, line: line)
        XCTAssertEqual(actual.lane, expected.lane, file: file, line: line)
        assertSnapshots(actual.today, expected.today, file: file, line: line)
        XCTAssertEqual(Set(actual.projections.keys), Set(expected.projections.keys), file: file, line: line)
        for (period, projection) in expected.projections {
            if let value = actual.projection(period) { assertSnapshots(value, projection, file: file, line: line) }
        }
        XCTAssertEqual(actual.history.map(\.day), expected.history.map(\.day), file: file, line: line)
        XCTAssertEqual(actual.history.map(\.counts), expected.history.map(\.counts), file: file, line: line)
        XCTAssertEqual(actual.history.map(\.cost), expected.history.map(\.cost), file: file, line: line)
        for (value, reference) in zip(actual.history, expected.history) {
            assertModels(value.models, reference.models, file: file, line: line)
        }
        XCTAssertEqual(Set(actual.todaySessions.keys), Set(expected.todaySessions.keys), file: file, line: line)
        for (key, reference) in expected.todaySessions {
            guard let value = actual.todaySessions[key] else { continue }
            XCTAssertEqual(value.counts, reference.counts, key, file: file, line: line)
            XCTAssertEqual(value.cost, reference.cost, key, file: file, line: line)
            XCTAssertEqual(value.latestAt, reference.latestAt, key, file: file, line: line)
            assertModels(value.models, reference.models, file: file, line: line)
        }
    }

    private func assertSnapshots(_ actual: TokenUsageSnapshot, _ expected: TokenUsageSnapshot,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.period, expected.period, file: file, line: line)
        XCTAssertEqual(actual.generatedAt, expected.generatedAt, file: file, line: line)
        XCTAssertEqual(actual.periodStart, expected.periodStart, file: file, line: line)
        XCTAssertEqual(actual.timeZoneIdentifier, expected.timeZoneIdentifier, file: file, line: line)
        XCTAssertEqual(actual.hasAnyData, expected.hasAnyData, file: file, line: line)
        XCTAssertEqual(actual.totals, expected.totals, file: file, line: line)
        XCTAssertEqual(actual.cost, expected.cost, file: file, line: line)
        assertModels(actual.models, expected.models, file: file, line: line)
        XCTAssertEqual(actual.providers.map(\.provider), expected.providers.map(\.provider), file: file, line: line)
        XCTAssertEqual(actual.providers.map(\.counts), expected.providers.map(\.counts), file: file, line: line)
        XCTAssertEqual(actual.providers.map(\.cost), expected.providers.map(\.cost), file: file, line: line)
        for (value, reference) in zip(actual.providers, expected.providers) {
            assertModels(value.models, reference.models, file: file, line: line)
        }
        XCTAssertEqual(actual.sessions.map(\.sessionKey), expected.sessions.map(\.sessionKey), file: file, line: line)
        XCTAssertEqual(actual.sessions.map(\.title), expected.sessions.map(\.title), file: file, line: line)
        XCTAssertEqual(actual.sessions.map(\.titleSource), expected.sessions.map(\.titleSource), file: file, line: line)
        XCTAssertEqual(actual.sessions.map(\.providers), expected.sessions.map(\.providers), file: file, line: line)
        XCTAssertEqual(actual.sessions.map(\.models), expected.sessions.map(\.models), file: file, line: line)
        XCTAssertEqual(actual.sessions.map(\.latestAt), expected.sessions.map(\.latestAt), file: file, line: line)
        XCTAssertEqual(actual.sessions.map(\.counts), expected.sessions.map(\.counts), file: file, line: line)
        XCTAssertEqual(actual.sessions.map(\.cost), expected.sessions.map(\.cost), file: file, line: line)
        XCTAssertEqual(actual.sessionCount, expected.sessionCount, file: file, line: line)
        XCTAssertEqual(actual.tools.map(\.tool), expected.tools.map(\.tool), file: file, line: line)
        XCTAssertEqual(actual.tools.map(\.calls), expected.tools.map(\.calls), file: file, line: line)
        XCTAssertEqual(actual.toolCalls, expected.toolCalls, file: file, line: line)
        XCTAssertEqual(actual.heatmap, expected.heatmap, file: file, line: line)
        XCTAssertEqual(actual.trend, expected.trend, file: file, line: line)
        XCTAssertEqual(actual.trendGranularity, expected.trendGranularity, file: file, line: line)
        XCTAssertEqual(actual.quotas, expected.quotas, file: file, line: line)
        XCTAssertEqual(actual.earliestObservation, expected.earliestObservation, file: file, line: line)
        XCTAssertEqual(actual.lane, expected.lane, file: file, line: line)
        XCTAssertEqual(actual.retentionDays, expected.retentionDays, file: file, line: line)
        XCTAssertEqual(actual.pricingRevision, expected.pricingRevision, file: file, line: line)
        XCTAssertEqual(actual.pricingSource, expected.pricingSource, file: file, line: line)
        XCTAssertEqual(actual.pricingAsOf, expected.pricingAsOf, file: file, line: line)
        XCTAssertEqual(actual.pricingNote, expected.pricingNote, file: file, line: line)
        XCTAssertEqual(actual.pricingProvenance, expected.pricingProvenance, file: file, line: line)
        XCTAssertEqual(actual.billingNote, expected.billingNote, file: file, line: line)
        XCTAssertEqual(actual.activeDays, expected.activeDays, file: file, line: line)
        XCTAssertEqual(actual.peakTrendPoint, expected.peakTrendPoint, file: file, line: line)
    }

    private func assertModels(_ actual: [TokenModelRow], _ expected: [TokenModelRow],
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.map(\.provider), expected.map(\.provider), file: file, line: line)
        XCTAssertEqual(actual.map(\.model), expected.map(\.model), file: file, line: line)
        XCTAssertEqual(actual.map(\.counts), expected.map(\.counts), file: file, line: line)
        XCTAssertEqual(actual.map(\.cost), expected.map(\.cost), file: file, line: line)
    }
}
