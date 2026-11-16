import Foundation
import XCTest
@testable import CAMCore

// Shared synthetic lane fixtures. Round-trip through JSONSerialization so the
// adapter receives the same NSNumber/CFBoolean shapes as the real reader.
func usageRecord(
    _ usage: [String: Any] = ["inputTokens": 10, "outputTokens": 2],
    timestamp: String? = syntheticTimestamp
) -> [String: Any] {
    event("session.usage_record", ["usage": usage], timestamp: timestamp)
}

func parseUsageLane(
    _ objects: [[String: Any]], session: String = "session-a",
    cutoff: Date = Date(timeIntervalSince1970: 0),
    now: Date = ISO8601DateFormatter().date(from: syntheticTimestamp)!
) throws -> (UsageLaneDelta, UsageLaneCounters) {
    var delta = UsageLaneDelta()
    var counters = UsageLaneCounters()
    for object in objects {
        let line = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard case .object(let parsed) = JSONFields.parse(line) else {
            throw NSError(domain: "SyntheticUsageJSON", code: 1)
        }
        SessionEventAdapter.applyUsageLane(
            parsed, sessionKey: session, retentionCutoff: cutoff, now: now,
            delta: &delta, counters: &counters
        )
    }
    return (delta, counters)
}

func usageFact(
    _ id: Int64, at date: Date, input: Int64? = 10, output: Int64? = 2,
    model: String = "gpt-5", provider: String = "Synthetic Provider",
    tools: [(name: String, count: Int64)] = [("read", 1)]
) -> UsageRecordFact {
    UsageRecordFact(
        digest: id, quarter: QuarterBucket.of(date), observedAt: date,
        provider: provider, model: model, input: input, output: output,
        cacheRead: 4, cacheWrite: 1, reasoning: 1, durationMs: 2_000, tools: tools
    )
}

final class UsageLaneAdapterTests: XCTestCase {
    func testCopilotBillingAcceptsOnlyNonnegativeIntegerNanoAiuThroughSafeJSONLimit() throws {
        let valid: [(Any, Int64)] = [
            (0, 0), ("0", 0), (123_456_789_000 as Int64, 123_456_789_000),
            ("123456789000", 123_456_789_000),
            (9_007_199_254_740_992 as Int64, 9_007_199_254_740_992),
            ("9007199254740992", 9_007_199_254_740_992)
        ]
        for (value, expected) in valid {
            let usage: [String: Any] = ["inputTokens": 10, "copilotUsage": ["totalNanoAiu": value]]
            let (delta, _) = try parseUsageLane([usageRecord(usage)])
            XCTAssertEqual(delta.facts.first?.billedNanoAiu, expected, "\(value)")
        }
        let invalid: [Any] = [
            -1, "-1", 0.5, "1.5", true, false, NSNull(), "", " 12", "12 ",
            "+12", "1e3", "NaN", "9007199254740993", 9_007_199_254_740_994 as Int64,
            String(Int64.max), ["nested": 1], [1]
        ]
        for value in invalid {
            XCTAssertNil(SessionEventAdapter.copilotBilledNanoAiu([
                "copilotUsage": ["totalNanoAiu": value]
            ]), "\(value) must not be a Copilot bill")
        }
        for usage in [
            [:], ["cost": 123], ["totalNanoAiu": 123],
            ["copilotUsage": NSNull()], ["copilotUsage": ["tokenDetails": [["totalNanoAiu": 123]]]]
        ] as [[String: Any]] {
            XCTAssertNil(SessionEventAdapter.copilotBilledNanoAiu(usage))
        }
    }

    func testCopilotBillingRequiresFinalStatusAndExcludesBYOKWithoutDroppingTokens() throws {
        let variants: [([String: Any], Int64?)] = [
            ([:], 1_000_000_000), (["isByok": false], 1_000_000_000),
            (["aiCreditsStatus": "complete"], 1_000_000_000),
            (["aiCreditsStatus": "CoMpLeTe"], 1_000_000_000),
            (["isByok": true], nil), (["isByok": "TRUE"], nil),
            (["aiCreditsStatus": "pending"], nil), (["aiCreditsStatus": "failed"], nil),
            (["aiCreditsStatus": ""], nil), (["aiCreditsStatus": true], nil),
            (["aiCreditsStatus": 1], nil)
        ]
        for (extra, expected) in variants {
            var usage: [String: Any] = [
                "inputTokens": 10, "outputTokens": 2,
                "copilotUsage": ["totalNanoAiu": 1_000_000_000], "cost": 999_999
            ]
            usage.merge(extra) { _, value in value }
            let (delta, counters) = try parseUsageLane([usageRecord(usage)])
            let fact = try XCTUnwrap(delta.facts.first)
            XCTAssertEqual(fact.billedNanoAiu, expected, "\(extra)")
            XCTAssertEqual(fact.displayedTokens, 12)
            XCTAssertEqual(counters.usageRecords, 1)
        }
    }

    func testCopilotBillingPresentNullStatusIsNotComplete() {
        XCTAssertNil(SessionEventAdapter.copilotBilledNanoAiu([
            "copilotUsage": ["totalNanoAiu": 1_000_000_000], "aiCreditsStatus": NSNull()
        ]), "A present status other than complete must not be treated as finalized billing")
    }

    func testNumericStringsOptionalFieldsAndDisplayedTokens() throws {
        let (delta, counters) = try parseUsageLane([usageRecord([
            "model": "gpt-5", "provider": ["label": "Synthetic Provider"],
            "inputTokens": "100", "outputTokens": 20, "cacheReadTokens": "40",
            "cacheWriteTokens": 10, "reasoningTokens": "7", "duration": "500",
            "apiCallId": "raw-api-id", "accounting": ["usageId": "raw-usage-id", "sourceSessionId": "parent"],
            "cost": 999_999, "toolCounts": ["read": "2", "write": 3, "unused": 0]
        ])])
        let fact = try XCTUnwrap(delta.facts.first)
        XCTAssertEqual(fact.provider, "Synthetic Provider")
        XCTAssertEqual(fact.model, "gpt-5")
        XCTAssertEqual(fact.input, 100)
        XCTAssertEqual(fact.output, 20)
        XCTAssertEqual(fact.cacheRead, 40)
        XCTAssertEqual(fact.cacheWrite, 10)
        XCTAssertEqual(fact.reasoning, 7)
        XCTAssertEqual(fact.durationMs, 500)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: fact.tools.map { ($0.name, $0.count) }),
                       ["read": 2, "write": 3])
        XCTAssertEqual(counters.usageRecords, 1)
        XCTAssertEqual(counters.fallbackIdentity, 0)
        var counts = TokenCounts()
        counts.add(fact)
        XCTAssertEqual(counts.displayedTokens, 120, "Cache/reasoning are breakdowns, not additional tokens")
        XCTAssertEqual(try XCTUnwrap(counts.outputTokensPerSecond), 40, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(counts.cacheHitRatio), 0.4, accuracy: 0.0001)
    }

    func testMalformedMissingAndExpiredValuesRemainUnknownRatherThanZero() throws {
        let invalid: [Any] = [true, false, -1, 0.5, "-1", "1.5", " 12", "1e3", "", NSNull(),
                              "9007199254740993", ["nested": 1]]
        let badRecords = invalid.map { usageRecord(["inputTokens": $0]) }
        let (delta, counters) = try parseUsageLane(badRecords + [
            event("session.usage_record"), usageRecord(timestamp: nil),
            usageRecord(timestamp: "not-a-date"),
            usageRecord(timestamp: "2000-01-01T00:00:00Z"),
            event("assistant.usage", ["inputTokens": 999]),
            usageRecord([
                "inputTokens": true, "outputTokens": "0", "cacheReadTokens": "bad",
                "cacheWriteTokens": -1, "reasoningTokens": false, "duration": 0.5,
                "model": 123, "provider": ["label": NSNull()]
            ])
        ], cutoff: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(delta.facts.count, 1)
        let fact = try XCTUnwrap(delta.facts.first)
        XCTAssertNil(fact.input)
        XCTAssertEqual(fact.output, 0)
        XCTAssertNil(fact.cacheRead)
        XCTAssertNil(fact.cacheWrite)
        XCTAssertNil(fact.reasoning)
        XCTAssertNil(fact.durationMs)
        XCTAssertEqual(fact.model, "")
        XCTAssertEqual(fact.provider, "")
        XCTAssertEqual(counters.incomplete, invalid.count + 1)
        XCTAssertEqual(counters.undated, 2)
        XCTAssertEqual(counters.expired, 1)
        var counts = TokenCounts()
        counts.add(fact)
        XCTAssertTrue(counts.input.isUnknown)
        XCTAssertEqual(counts.output, TokenStat(sum: 0, known: 1))
        XCTAssertFalse(counts.isComplete)
        XCTAssertNil(counts.cacheHitRatio)
        XCTAssertNil(counts.outputTokensPerSecond)
    }

    func testIdentityPrecedenceNamespacesAndSessionScopedFallback() throws {
        func digest(_ usage: [String: Any], session: String = "a") throws -> Int64 {
            let parsed = try parseUsageLane([usageRecord(usage)], session: session)
            return try XCTUnwrap(parsed.0.facts.first).digest
        }
        let common: [String: Any] = ["inputTokens": 10, "outputTokens": 2]
        func identified(_ api: String, _ id: String?) -> [String: Any] {
            var value = common
            value["apiCallId"] = api
            if let id { value["accounting"] = ["usageId": id] }
            return value
        }
        XCTAssertEqual(try digest(identified("api-a", "usage")), try digest(identified("api-b", "usage"), session: "b"))
        XCTAssertEqual(try digest(identified("api", nil)), try digest(identified("api", nil), session: "b"))
        XCTAssertNotEqual(try digest(identified("same", nil)), try digest(identified("other", "same")))
        XCTAssertEqual(try digest(common), try digest(common))
        XCTAssertNotEqual(try digest(common), try digest(common, session: "b"))
        var invalidID = identified("api", nil)
        invalidID["accounting"] = ["usageId": ""]
        XCTAssertEqual(try digest(invalidID), try digest(identified("api", nil)))
        var changed = common
        changed["inputTokens"] = 11
        XCTAssertNotEqual(try digest(common), try digest(changed))
    }

    func testFallbackIdentityDoesNotCollapseDifferentProviders() throws {
        // Same session, time and model can legitimately occur through two
        // providers. Provider is part of the aggregate key and record content.
        let a = usageRecord(["model": "gpt-5", "inputTokens": 10, "outputTokens": 2,
                             "provider": ["label": "Provider A"]])
        let b = usageRecord(["model": "gpt-5", "inputTokens": 10, "outputTokens": 2,
                             "provider": ["label": "Provider B"]])
        let (delta, _) = try parseUsageLane([a, b])
        XCTAssertEqual(delta.facts.count, 2)
        XCTAssertNotEqual(delta.facts[0].digest, delta.facts[1].digest,
                          "Content fallback must not erase a distinct provider's usage")
        let store = try AggregateStore(location: .inMemory)
        let (_, result) = try store.commitUsageLane(
            delta: delta, sessionKey: "session-a",
            lane: UsageLaneCursor(cursor: syntheticCursor(), counters: UsageLaneCounters()),
            key: "session-a/events.jsonl", receiptCapacity: 10,
            at: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(result.accepted, 2)
        XCTAssertEqual(Set(try store.recordUsage().map(\.provider)), ["Provider A", "Provider B"])
    }

    func testToolNamesAreDisplaySafeByteBoundedAndPerRecordWorkIsBounded() throws {
        let longUnicode = String(repeating: "🔨", count: 40)
        let (delta, _) = try parseUsageLane([usageRecord([
            "inputTokens": 1,
            "toolCounts": [longUnicode: 2, "read\n\u{001B}[31m": "3", "zero": 0,
                           "negative": -1, "boolean": true, "fraction": "1.5"]
        ])])
        let tools = try XCTUnwrap(delta.facts.first).tools
        XCTAssertEqual(tools.count, 2)
        XCTAssertEqual(tools.reduce(0) { $0 + $1.count }, 5)
        for tool in tools {
            XCTAssertLessThanOrEqual(tool.name.utf8.count, 64)
            XCTAssertFalse(tool.name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        }
        let many = Dictionary(uniqueKeysWithValues: (0..<80).map { ("tool-\($0)", 1) })
        let (bounded, _) = try parseUsageLane([usageRecord(["inputTokens": 1, "toolCounts": many])])
        XCTAssertEqual(bounded.facts.first?.tools.count, 64)
    }

    func testQuotaParsingPreservesUnknownsAndChoosesLatestWithinSlice() throws {
        let newer = event("model.model_call_success", ["quotaSnapshots": [
            "premium_interactions": ["entitlementRequests": "300", "isUnlimitedEntitlement": "FALSE",
                                     "remainingPercentage": "93.25", "resetDate": "2026-12-01"],
            "chat": ["isUnlimitedEntitlement": true, "remainingPercentage": 100],
            "completions": ["entitlementRequests": true, "isUnlimitedEntitlement": 1,
                            "remainingPercentage": "101", "resetDate": "bad"],
            "unsupported": ["remainingPercentage": 20]
        ]], timestamp: "2026-11-10T12:01:00Z")
        let older = event("model.model_call_success", ["quotaSnapshots": [
            "premium_interactions": ["remainingPercentage": 1]
        ]])
        let (delta, counters) = try parseUsageLane([newer, older])
        XCTAssertEqual(Set(delta.quotas.keys), ["premium_interactions", "chat"])
        let premium = try XCTUnwrap(delta.quotas["premium_interactions"])
        XCTAssertEqual(premium.entitlementRequests, 300)
        XCTAssertEqual(premium.isUnlimited, false)
        XCTAssertEqual(premium.remainingPercentage, 93.25)
        XCTAssertEqual(premium.resetDate, ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z"))
        XCTAssertEqual(delta.quotas["chat"]?.isUnlimited, true)
        XCTAssertEqual(counters.quotaSnapshots, 2)
        for value in [true, -1, "1e1", "NaN", "100.1", NSNull()] as [Any] {
            XCTAssertNil(SessionEventAdapter.percentage(value))
        }
    }

    func testFutureUsageAndQuotasAreSkippedBeyondOneDayButBoundaryIsAccepted() throws {
        let home = try SyntheticHome()
        let formatter = ISO8601DateFormatter()
        let boundary = formatter.string(from: home.now.addingTimeInterval(86_400))
        let overBoundary = formatter.string(from: home.now.addingTimeInterval(86_401))
        func quota(_ time: String, _ category: String, _ remaining: Int) -> [String: Any] {
            event("model.model_call_success", ["quotaSnapshots": [
                category: ["remainingPercentage": remaining]
            ]], timestamp: time)
        }
        let objects = [
            usageRecord(["inputTokens": 10, "outputTokens": 1, "apiCallId": "current"]),
            usageRecord(["inputTokens": 20, "outputTokens": 2, "apiCallId": "boundary"], timestamp: boundary),
            usageRecord(["inputTokens": 30, "apiCallId": "too-far"], timestamp: overBoundary),
            usageRecord(["inputTokens": 40, "apiCallId": "far-future"], timestamp: "2099-01-01T00:00:00Z"),
            quota(syntheticTimestamp, "chat", 80),
            quota(boundary, "completions", 60),
            quota(overBoundary, "chat", 0),
            quota("2099-01-01T00:00:00Z", "chat", 1)
        ]
        let (delta, counters) = try parseUsageLane(objects, now: home.now)
        XCTAssertEqual(delta.facts.count, 2)
        XCTAssertEqual(counters.usageRecords, 4)
        XCTAssertEqual(counters.undated, 2)
        XCTAssertEqual(counters.quotaSnapshots, 2)
        XCTAssertEqual(delta.quotas["chat"]?.remainingPercentage, 80)
        XCTAssertEqual(delta.quotas["completions"]?.observedAt, home.now.addingTimeInterval(86_400))

        // The collector must forward its injected clock as well; testing the
        // adapter alone would not detect a call site accidentally using Date().
        try home.events("future", objects)
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: home.now)
        let snapshot = collector.tokenUsage(period: .total, now: home.now)
        XCTAssertEqual(snapshot.totals.calls, 2)
        XCTAssertEqual(snapshot.totals.displayedTokens, 33)
        XCTAssertEqual(snapshot.lane.receipts, 2)
        XCTAssertEqual(snapshot.lane.counters.undated, 2)
        XCTAssertEqual(snapshot.quotas.first { $0.category == "chat" }?.remainingPercentage, 80)
        let store = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertEqual(try store.recordUsage().map(\.quarter).sorted(),
                       [QuarterBucket.of(home.now), QuarterBucket.of(home.now.addingTimeInterval(86_400))])
    }
}
