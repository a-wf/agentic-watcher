import Foundation
import XCTest
@testable import CAMCore

final class ModelPricingAccountingTests: XCTestCase {
    func testMissingCacheRatesNeverBecomeFreeAndDoNotChangeFinalBills() throws {
        let price = ModelPrice(input: 2, output: 8, cacheRead: nil, cacheWrite: nil)
        XCTAssertEqual(try XCTUnwrap(PriceTable.cost(input: 1_000_000, output: 1_000_000,
                                                   cacheRead: 0, cacheWrite: 0, price: price)), 10)
        XCTAssertNil(PriceTable.cost(input: 100, output: 1, cacheRead: 1, cacheWrite: 0, price: price))
        XCTAssertNil(PriceTable.cost(input: 100, output: 1, cacheRead: 0, cacheWrite: 1, price: price))
        var counts = TokenCounts()
        counts.calls = 2
        counts.input = TokenStat(sum: 100, known: 2)
        counts.output = TokenStat(sum: 10, known: 2)
        counts.cacheRead = TokenStat(sum: 1, known: 2)
        counts.cacheWrite = TokenStat(sum: 0, known: 2)
        counts.billedCalls = 1
        counts.billedNanoAiu = 123_456_789_000
        counts.billedTokens = 55
        let mixed = CostEstimate.estimate(price: price, counts: counts)
        XCTAssertEqual(mixed.billedNanoAiu, 123_456_789_000)
        XCTAssertEqual(mixed.billedUSD, 1.23456789, accuracy: 1e-12)
        XCTAssertEqual(mixed.state, .billedPartial)
        XCTAssertEqual(mixed.pricedCalls, 0)
        XCTAssertEqual(mixed.unpricedCalls, 1)
        XCTAssertEqual(mixed.usd, 0)
        counts.billedCalls = 2
        for rate in [nil, price, ModelPrice(input: 100_000, output: 100_000, cacheRead: 100_000, cacheWrite: 100_000)] {
            let billed = CostEstimate.estimate(price: rate, counts: counts)
            XCTAssertEqual(billed.state, .billed)
            XCTAssertEqual(billed.totalUSD, 1.23456789, accuracy: 1e-12)
            XCTAssertEqual(billed.unbilledCalls, 0)
            XCTAssertEqual(billed.usd, 0)
        }
    }

    func testBuilderUsesProviderSpecificRatesAndPricesOnlyUnbilledSharePerRow() throws {
        let now = ModelPricingCache.earliestFetch.addingTimeInterval(86_400)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func counts(input: Int64, output: Int64 = 0, calls: Int64 = 1,
                    billed: Int64 = 0, billedTokens: Int64 = 0, nano: Int64 = 0) -> TokenCounts {
            var value = TokenCounts()
            value.calls = calls
            value.input = TokenStat(sum: input, known: calls)
            value.output = TokenStat(sum: output, known: calls)
            value.cacheRead = TokenStat(sum: 0, known: calls)
            value.cacheWrite = TokenStat(sum: 0, known: calls)
            value.billedCalls = billed
            value.billedTokens = billedTokens
            value.billedNanoAiu = nano
            return value
        }
        func row(_ provider: String, _ model: String, _ value: TokenCounts, session: String = "a") -> StoredRecordUsage {
            StoredRecordUsage(quarter: QuarterBucket.of(now), sessionKey: session,
                              provider: provider, model: model, counts: value, latestAt: now)
        }
        let rows = [
            row("GitHub Copilot", "gpt-5.1", counts(input: 1_000, calls: 2, billed: 1, billedTokens: 900, nano: 100_000_000_000)),
            row("OpenAI", "gpt-5.1", counts(input: 10_000), session: "b"),
            row("Anthropic", "gpt-5.1", counts(input: 500)),
            row("GitHub Copilot", "gpt-5.1-extra", counts(input: 500)),
            row("untrusted", "unknown", counts(input: 20, billed: 1, billedTokens: 20, nano: 23_000_000_000))
        ]
        let pricing = try pricingSnapshot(revision: 8)
        func build(_ pricing: ModelPricingSnapshot) -> TokenUsageSnapshot {
            TokenUsageBuilder(calendar: calendar, now: now, period: .day, pricing: pricing).build(
                rows: rows, tools: [], quotas: [], earliestQuarter: QuarterBucket.of(now),
                hasAnyData: true, lane: TokenLaneStatus(), retentionDays: 180, title: { _ in nil }
            )
        }
        let refreshed = build(pricing)
        let bundled = build(.bundled)
        XCTAssertEqual(refreshed.cost.usd, 0.0202, accuracy: 1e-12)
        XCTAssertEqual(refreshed.cost.billedNanoAiu, 123_000_000_000)
        XCTAssertEqual(refreshed.cost.totalUSD, 1.2502, accuracy: 1e-12)
        XCTAssertEqual(refreshed.cost.billedCalls, 2)
        XCTAssertEqual(refreshed.cost.pricedCalls, 2)
        XCTAssertEqual(refreshed.cost.unpricedCalls, 2)
        XCTAssertEqual(refreshed.cost.state, .billedPartial)
        XCTAssertEqual(refreshed.totals, bundled.totals)
        XCTAssertEqual(refreshed.cost.billedNanoAiu, bundled.cost.billedNanoAiu)
        XCTAssertNotEqual(refreshed.cost.usd, bundled.cost.usd)
        XCTAssertEqual(refreshed.pricingRevision, 8)
        XCTAssertEqual(refreshed.pricingSource, .modelsDev)
        XCTAssertEqual(refreshed.pricingNote, pricing.note)
        XCTAssertEqual(refreshed.pricingAsOf, pricing.asOf)
        XCTAssertEqual(refreshed.models.reduce(0) { $0 + $1.cost.billedNanoAiu }, 123_000_000_000)
        XCTAssertEqual(refreshed.providers.reduce(0) { $0 + $1.cost.usd }, 0.0202, accuracy: 1e-12)
        XCTAssertEqual(refreshed.sessions.reduce(0) { $0 + $1.cost.usd }, 0.0202, accuracy: 1e-12)
    }

    func testCollectorRepricesRetainedDataWithoutReingestionAndResetKeepsPricingCache() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            usageRecord(["apiCallId": "unbilled", "provider": ["label": "GitHub Copilot"],
                         "model": "gpt-5.1", "inputTokens": 1_000_000, "outputTokens": 0,
                         "cacheReadTokens": 0, "cacheWriteTokens": 0]),
            usageRecord(["apiCallId": "billed", "provider": ["label": "GitHub Copilot"],
                         "model": "gpt-5.1", "inputTokens": 5, "outputTokens": 0,
                         "cacheReadTokens": 0, "cacheWriteTokens": 0,
                         "copilotUsage": ["totalNanoAiu": 100_000_000_000]])
        ])
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: home.now)
        let pricing = try pricingSnapshot(revision: 4, fetchedAt: home.now)
        let cache = ModelPricingCache(directory: home.storeURL)
        try cache.save(pricing)
        let cached = try Data(contentsOf: cache.fileURL)
        let old = collector.tokenUsage(period: .total, now: home.now)
        let fresh = collector.tokenUsage(period: .total, now: home.now, pricing: pricing)
        XCTAssertEqual(fresh.totals, old.totals)
        XCTAssertEqual(fresh.lane.receipts, old.lane.receipts)
        XCTAssertEqual(fresh.cost.billedNanoAiu, old.cost.billedNanoAiu)
        XCTAssertEqual(fresh.pricingRevision, 4)
        XCTAssertGreaterThan(fresh.cost.usd, old.cost.usd)
        XCTAssertFalse(collector.runPass(now: home.now.addingTimeInterval(1)).committedNewData)
        XCTAssertTrue(collector.resetHistory())
        XCTAssertEqual(try Data(contentsOf: cache.fileURL), cached)
        let empty = collector.tokenUsage(period: .total, now: home.now, pricing: pricing)
        XCTAssertEqual(empty.totals.calls, 0)
        XCTAssertEqual(empty.pricingRevision, 4)
        XCTAssertEqual(empty.pricingSource, .modelsDev)
    }
}
