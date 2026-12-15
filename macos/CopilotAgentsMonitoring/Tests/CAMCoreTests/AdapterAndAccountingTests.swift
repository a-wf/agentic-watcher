import Foundation
import XCTest
@testable import CAMCore

final class AdapterAndAccountingTests: XCTestCase {
    func testCountsPreserveZeroAndRejectUnknownValues() {
        for value in [0, 12, "0", "9007199254740992"] as [Any] {
            XCTAssertNotNil(JSONFields.count(value))
        }
        XCTAssertEqual(JSONFields.count(0), 0)
        for value in [true, false, -1, 0.5, "-1", "1.5", " 12", "1e3", "",
                      "9007199254740993", NSNull(), Double.infinity, Double.nan] as [Any] {
            XCTAssertNil(JSONFields.count(value), "Not an exact nonnegative count: \(value)")
        }
        XCTAssertNil(JSONFields.count(nil))
        XCTAssertEqual(JSONFields.count(NSNumber(value: Int64(9_007_199_254_740_992))),
                       9_007_199_254_740_992)
    }

    func testNumericIntegerAboveExactCountRangeIsUnknown() throws {
        let value = try JSONSerialization.jsonObject(
            with: Data("{\"tokens\":9007199254740993}".utf8)
        ) as! [String: Any]
        XCTAssertNil(JSONFields.count(value["tokens"]),
                     "A numeric integer above 2^53 must not bypass the documented count ceiling")
    }

    func testActualJSONNumericRepresentationsRespectExactCountBoundaries() {
        let cases: [(literal: String, expected: Int64?)] = [
            ("0", 0),
            ("9007199254740992", 9_007_199_254_740_992),
            ("3.0", 3),
            ("1e3", 1_000),
            ("9007199254740991.0", 9_007_199_254_740_991),
            ("9007199254740992.0", nil),
            ("9007199254740993", nil),
            ("9223372036854775808", nil),       // Int64.max + 1, unsigned NSNumber
            ("18446744073709551615", nil),      // UInt64.max
            ("18446744073709551616", nil),      // Beyond UInt64, decimal representation
            ("9223372036854775808.0", nil),
            ("9223372036854775808.25", nil),
            ("18446744073709551616.0", nil),
            ("1e30", nil),
            ("\"9223372036854775808\"", nil),
            ("true", nil),
            ("null", nil),
            ("-1", nil),
            ("3.5", nil)
        ]
        for testCase in cases {
            // Go through the production parser. Constructing NSNumber directly
            // would miss Foundation's actual unsigned/decimal JSON bridging.
            let json = Data("{\"tokens\":\(testCase.literal)}".utf8)
            guard case .object(let object) = JSONFields.parse(json) else {
                XCTFail("Valid numeric fixture did not parse as an object: \(testCase.literal)")
                continue
            }
            XCTAssertNotNil(object["tokens"], "Parser dropped \(testCase.literal)")
            XCTAssertEqual(JSONFields.count(object["tokens"]), testCase.expected,
                           "Actual JSON literal: \(testCase.literal)")
        }
    }

    func testParsedOutOfRangeTokensStayUnknownInEventAndOTelAdapters() throws {
        for literal in ["9223372036854775808", "18446744073709551616", "9223372036854775808.25"] {
            let eventJSON = """
            {"type":"assistant.usage","data":{"inputTokens":\(literal),"outputTokens":3,"cacheReadTokens":\(literal)}}
            """
            guard case .object(let eventObject) = JSONFields.parse(Data(eventJSON.utf8)) else {
                return XCTFail("Event fixture did not parse: \(literal)")
            }
            var eventDelta = IngestDelta()
            var details = TransientDetailCache()
            var eventCounters = SourceCounters()
            SessionEventAdapter.apply(eventObject, sessionKey: "session-a", delta: &eventDelta,
                                      details: &details, counters: &eventCounters)
            let eventTotals = try XCTUnwrap(eventDelta.usage.values.first)
            XCTAssertEqual(eventTotals.facts, 1)
            XCTAssertEqual(eventTotals.input, TokenStat(), literal)
            XCTAssertEqual(eventTotals.cacheRead, TokenStat(), literal)
            XCTAssertEqual(eventTotals.output, TokenStat(sum: 3, known: 1))
            XCTAssertNil(eventTotals.inputPlusOutputIfComplete)
            XCTAssertEqual(eventCounters.usageFacts, 1)

            let spanJSON = """
            {"name":"chat synthetic","traceId":"synthetic-trace","spanId":"synthetic-span",
             "attributes":{"gen_ai.usage.input_tokens":\(literal),"gen_ai.usage.output_tokens":3,
                           "gen_ai.usage.cache_read.input_tokens":\(literal)}}
            """
            guard case .object(let spanObject) = JSONFields.parse(Data(spanJSON.utf8)) else {
                return XCTFail("OTel fixture did not parse: \(literal)")
            }
            var spanDelta = IngestDelta()
            var dedup = BoundedFIFOMap<String, Bool>(capacity: 10)
            var spanCounters = SourceCounters()
            OTelSpanAdapter.apply(spanObject, delta: &spanDelta, dedup: &dedup, counters: &spanCounters)
            let spanTotals = try XCTUnwrap(spanDelta.usage.values.first)
            XCTAssertEqual(spanTotals.facts, 1)
            XCTAssertEqual(spanTotals.input, TokenStat(), literal)
            XCTAssertEqual(spanTotals.cacheRead, TokenStat(), literal)
            XCTAssertEqual(spanTotals.output, TokenStat(sum: 3, known: 1))
            XCTAssertNil(spanTotals.inputPlusOutputIfComplete)
            XCTAssertEqual(spanCounters.usageFacts, 1)
        }
    }

    func testParseDistinguishesMalformedNonObjectsAndObjects() {
        for text in ["[1]", "true", "null", "\"text\"", "42"] {
            guard case .nonObject = JSONFields.parse(Data(text.utf8)) else {
                return XCTFail("Expected non-object for \(text)")
            }
        }
        guard case .malformed = JSONFields.parse(Data("{broken".utf8)) else {
            return XCTFail("Expected malformed JSON")
        }
        guard case .object = JSONFields.parse(Data("{}".utf8)) else {
            return XCTFail("Expected object")
        }
    }

    func testEventUsageKeepsMissingAndInvalidFieldsUnknown() throws {
        var delta = IngestDelta()
        var details = TransientDetailCache()
        var counters = SourceCounters()
        SessionEventAdapter.apply(
            event("assistant.usage", [
                "inputTokens": 0, "outputTokens": true, "cacheReadTokens": -1,
                "cacheWriteTokens": "not-a-number", "reasoningTokens": 2.5
            ], timestamp: nil),
            sessionKey: "session-a", delta: &delta, details: &details, counters: &counters
        )
        let row = try XCTUnwrap(delta.usage.first)
        XCTAssertEqual(row.key.basis, .eventAssistantUsage)
        XCTAssertEqual(row.key.hourBucket, UsageKey.undatedBucket)
        XCTAssertEqual(row.key.model, "")
        XCTAssertEqual(row.value.facts, 1)
        XCTAssertEqual(row.value.input, TokenStat(sum: 0, known: 1))
        for stat in [row.value.output, row.value.cacheRead, row.value.cacheWrite, row.value.reasoning] {
            XCTAssertTrue(stat.isUnknown)
        }
        XCTAssertNil(row.value.inputPlusOutputIfComplete)
        XCTAssertEqual(counters.usageFacts, 1)
    }

    func testOTelCountsOnlyChatSpansDeduplicatesAndDoesNotAddBreakdowns() throws {
        var delta = IngestDelta()
        var dedup = BoundedFIFOMap<String, Bool>(capacity: 10)
        var counters = SourceCounters()
        let span = chatSpan("span-a", session: "session-a", extra: [
            "gen_ai.usage.cache_read.input_tokens": 40,
            "gen_ai.usage.cache_creation.input_tokens": 5,
            "gen_ai.usage.reasoning.output_tokens": 10
        ])
        for object in [
            span, span,
            chatSpan("aggregate", extra: ["gen_ai.operation.name": "invoke_agent"]),
            ["resourceMetrics": []], ["resourceLogs": []], ["unknown": "shape"]
        ] {
            OTelSpanAdapter.apply(object, delta: &delta, dedup: &dedup, counters: &counters)
        }
        let row = try XCTUnwrap(delta.usage.first)
        XCTAssertEqual(delta.usage.count, 1)
        XCTAssertEqual(row.key.basis, .otelChatSpan)
        XCTAssertEqual(row.value.facts, 1)
        XCTAssertEqual(row.value.inputPlusOutputIfComplete, 120)
        XCTAssertEqual(row.value.cacheRead.sum, 40)
        XCTAssertEqual(row.value.cacheWrite.sum, 5)
        XCTAssertEqual(row.value.reasoning.sum, 10)
        XCTAssertTrue(row.value.total.isUnknown)
        XCTAssertEqual(counters.duplicates, 1)
        XCTAssertEqual(counters.nonChatUsageIgnored, 1)
        XCTAssertEqual(counters.ignoredTelemetry, 2)
        XCTAssertEqual(counters.unrecognized, 1)
    }

    func testOTLPEnvelopeAliasesAndMissingIdentifiersAreExplicit() throws {
        let span: [String: Any] = [
            "name": "chat synthetic",
            "context": ["trace_id": "trace-otlp", "span_id": "span-otlp"],
            "endTimeUnixNano": "1794312000000000000",
            "attributes": [
                ["key": "gen_ai.usage.prompt_tokens", "value": ["intValue": "7"]],
                ["key": "gen_ai.usage.completion_tokens", "value": ["intValue": "3"]],
                ["key": "gen_ai.request.model", "value": ["stringValue": "otlp-model"]],
                ["key": "session.id", "value": ["stringValue": "session-a"]]
            ]
        ]
        var noID = span
        noID.removeValue(forKey: "context")
        let envelope: [String: Any] = [
            "resourceSpans": [["scopeSpans": [["spans": [span, noID]]]]]
        ]
        var delta = IngestDelta()
        var dedup = BoundedFIFOMap<String, Bool>(capacity: 10)
        var counters = SourceCounters()
        OTelSpanAdapter.apply(envelope, delta: &delta, dedup: &dedup, counters: &counters)
        let row = try XCTUnwrap(delta.usage.first)
        XCTAssertEqual(row.key.sessionKey, "session-a")
        XCTAssertEqual(row.key.model, "otlp-model")
        XCTAssertEqual(row.value.facts, 2)
        XCTAssertEqual(row.value.inputPlusOutputIfComplete, 20)
        XCTAssertEqual(counters.missingIdentifier, 1)
        XCTAssertEqual(counters.usageFacts, 2)
    }

    func testOTelSessionAttributionRequiresExplicitSafeKeys() {
        var delta = IngestDelta()
        var dedup = BoundedFIFOMap<String, Bool>(capacity: 10)
        var counters = SourceCounters()
        let objects = [
            chatSpan("priority", session: "exact-key", extra: ["session.id": "other-key"]),
            chatSpan("fallback", session: "../invalid", extra: ["session.id": "fallback-key"]),
            chatSpan("invalid", session: "invalid key"),
            chatSpan("absent")
        ]
        for object in objects {
            OTelSpanAdapter.apply(object, delta: &delta, dedup: &dedup, counters: &counters)
        }
        XCTAssertEqual(Set(delta.usage.keys.map(\.sessionKey)), ["exact-key", "fallback-key", ""])
        XCTAssertEqual(delta.usage.values.reduce(0) { $0 + $1.facts }, 4)
        XCTAssertTrue(delta.sessions.isEmpty, "Telemetry must not invent discovered sessions")
    }

    func testLifecycleJoinsOnlyEqualToolIDsWithinTheSameSession() throws {
        var delta = IngestDelta()
        var details = TransientDetailCache()
        var counters = SourceCounters()
        let objects = [
            event("tool.execution_start", [
                "toolCallId": "same", "arguments": "{\"description\":\"synthetic title\",\"prompt\":\"synthetic assignment\"}"
            ]),
            event("subagent.started", [
                "toolCallId": "same", "agentName": "tester", "agentDescription": "synthetic description",
                "model": "auto", "modelSelectionSource": "session_inheritance"
            ]),
            event("subagent.completed", [
                "toolCallId": "same", "totalTokens": 33, "model": "reported-model",
                "modelSelectionSource": "configured_required"
            ]),
            event("subagent.completed", ["toolCallId": "same", "totalTokens": 44]),
            event("subagent.failed", [
                "toolCallId": "different", "agentName": "tester", "totalTokens": 88,
                "modelSelectionSource": "configured_required"
            ]),
            event("subagent.started", ["agentName": "tester"])
        ]
        for object in objects {
            SessionEventAdapter.apply(object, sessionKey: "session-a", delta: &delta,
                                      details: &details, counters: &counters)
        }
        SessionEventAdapter.apply(
            event("subagent.started", [
                "toolCallId": "same", "model": "other-model", "modelSelectionSource": "explicit_override"
            ]), sessionKey: "session-b",
            delta: &delta, details: &details, counters: &counters
        )
        let key = InvocationKey(sessionKey: "session-a",
                                callDigest: SessionEventAdapter.digest(sessionKey: "session-a", toolCallId: "same"))
        let invocation = try XCTUnwrap(delta.invocations[key])
        XCTAssertEqual(delta.invocations.count, 3)
        XCTAssertEqual(invocation.starts, 1)
        XCTAssertEqual(invocation.completions, 2)
        XCTAssertEqual(invocation.selfReportedTotalTokens, 44, "Terminal totals replace, never sum")
        XCTAssertEqual(invocation.model, "reported-model")
        XCTAssertTrue(invocation.startMetadataObserved)
        XCTAssertEqual(invocation.startRecordModel, "auto")
        XCTAssertEqual(invocation.startSelectionOrigin, .sessionInheritance,
                       "Origin is taken from the joined start, not a terminal field")
        XCTAssertTrue(invocation.spawnObserved)
        XCTAssertEqual(counters.missingIdentifier, 1)
        let observed = details.details(for: key, startEverObserved: true)
        guard case .observed(let title) = observed.title,
              case .observed(let assignment) = observed.assignment else {
            return XCTFail("Equal tool ID should expose memory-only details")
        }
        XCTAssertEqual(title.text, "synthetic title")
        XCTAssertEqual(assignment.text, "synthetic assignment")
        let otherKey = InvocationKey(sessionKey: "session-b",
                                    callDigest: SessionEventAdapter.digest(sessionKey: "session-b", toolCallId: "same"))
        XCTAssertNotEqual(key.callDigest, otherKey.callDigest)
        XCTAssertEqual(details.details(for: otherKey, startEverObserved: true).assignment, .notCaptured)
        XCTAssertFalse(delta.invocations[otherKey]?.spawnObserved ?? true)
        XCTAssertEqual(delta.invocations[otherKey]?.startRecordModel, "other-model")
        XCTAssertEqual(delta.invocations[otherKey]?.startSelectionOrigin, .explicitOverride)
        let terminalOnly = try XCTUnwrap(delta.invocations.first { $0.value.failures == 1 }?.value)
        XCTAssertFalse(terminalOnly.startMetadataObserved, "Even a terminal origin field is not start evidence")
        XCTAssertNil(terminalOnly.startRecordModel)
        XCTAssertNil(terminalOnly.startSelectionOrigin)
        XCTAssertTrue(delta.usage.isEmpty, "Self-reports are not measured/per-call usage")
    }

    func testStartSelectionSourceOnlyAcceptsKnownValuesAndBoundsStartModel() throws {
        let cases: [(String, Any?, ModelSelectionOrigin?)] = [
            ("inheritance", "session_inheritance", .sessionInheritance),
            ("override", "explicit_override", .explicitOverride),
            ("required", "configured_required", .configuredRequired),
            ("preference", "configured_preference", .configuredPreference),
            ("definition", "agent_definition_default", .agentDefinitionDefault),
            ("absent", nil, nil),
            ("null", NSNull(), .unknown), ("integer", 1, .unknown), ("boolean", true, .unknown),
            ("object", ["source": "explicit_override"], .unknown), ("array", ["explicit_override"], .unknown),
            ("unrecognized", "future_source", .unknown), ("empty", "", .unknown),
            ("whitespace", " explicit_override ", .unknown), ("case", "EXPLICIT_OVERRIDE", .unknown),
            ("controls", "explicit_override\u{0}\n\u{202E}", .unknown),
            ("long", "explicit_override" + String(repeating: "x", count: 4_096), .unknown)
        ]
        let rawModel = " \t\u{1B}\u{202E}" + String(repeating: "界", count: 60) + "\n"
        var delta = IngestDelta()
        var details = TransientDetailCache()
        var counters = SourceCounters()
        for (id, source, expected) in cases {
            var data: [String: Any] = ["toolCallId": id, "model": rawModel]
            if let source { data["modelSelectionSource"] = source }
            let line = try JSONSerialization.data(withJSONObject: event("subagent.started", data))
            guard case .object(let object) = JSONFields.parse(line) else {
                return XCTFail("Could not parse synthetic source \(id)")
            }
            SessionEventAdapter.apply(object, sessionKey: "session-a", delta: &delta,
                                      details: &details, counters: &counters)
            let key = InvocationKey(sessionKey: "session-a",
                                    callDigest: SessionEventAdapter.digest(sessionKey: "session-a", toolCallId: id))
            let invocation = try XCTUnwrap(delta.invocations[key], id)
            XCTAssertTrue(invocation.startMetadataObserved, id)
            XCTAssertEqual(invocation.startSelectionOrigin, expected, id)
            XCTAssertEqual(invocation.startRecordModel, String(repeating: "界", count: 42),
                           "Strip controls and preserve complete characters within 128 UTF-8 bytes")
        }
    }

    func testSummaryReplacesEarlierModelsAndNeverMergesWithPerCallUsage() throws {
        var delta = IngestDelta()
        var details = TransientDetailCache()
        var counters = SourceCounters()
        for object in [
            event("session.start", ["selectedModel": "selected-model"], timestamp: nil),
            event("assistant.usage", ["model": "selected-model", "inputTokens": 1, "outputTokens": 2]),
            event("session.shutdown", ["modelMetrics": ["old-model": ["inputTokens": 999]]]),
            event("session.shutdown", ["modelMetrics": ["new-model": ["usage": ["inputTokens": 10]]]])
        ] {
            SessionEventAdapter.apply(object, sessionKey: "session-a", delta: &delta,
                                      details: &details, counters: &counters)
        }
        let summary = try XCTUnwrap(delta.sessionSummaries["session-a"])
        XCTAssertEqual(Set(summary.models.keys), ["new-model"])
        XCTAssertEqual(summary.summaryRecords, 2)
        XCTAssertEqual(summary.models["new-model"]?.input.sum, 10)
        XCTAssertTrue(summary.models["new-model"]?.output.isUnknown ?? false)
        XCTAssertEqual(Set(delta.usage.keys.map(\.basis)), [.eventAssistantUsage])
        XCTAssertEqual(delta.sessions["session-a"]?.latestSelectedModel, "selected-model")
        XCTAssertTrue(delta.sessions["session-a"]?.models.keys.contains(
            ModelEvidenceKey(model: "selected-model", evidence: .sessionSelection)
        ) ?? false, "Undated model evidence must be retained")
    }

    func testLifecycleStateUsesOnlyObservedRecords() {
        let cases: [(Int64, Int64, Int64, InvocationState)] = [
            (1, 0, 0, .open), (1, 1, 0, .completed), (1, 0, 1, .failed),
            (0, 1, 0, .unmatchedCompleted), (0, 0, 1, .unmatchedFailed),
            (1, 1, 1, .conflicting), (0, 1, 1, .conflicting)
        ]
        for (starts, completions, failures, expected) in cases {
            XCTAssertEqual(InvocationState.derive(starts: starts, completions: completions, failures: failures), expected)
        }
    }

    func testTransientDetailsAreSanitizedBoundedAndNotShownWithoutAStart() throws {
        let text = try XCTUnwrap(BoundedText("  🧪🧪\u{001B}\u{202E}\ntext  ", maxBytes: 5))
        XCTAssertEqual(text.text, "🧪")
        XCTAssertTrue(text.truncated)
        XCTAssertLessThanOrEqual(text.text.utf8.count, 5)
        XCTAssertEqual(TextSanitizer.singleLine("a\u{001B}\u{202E}\n\tb"), "a  b")
        var details = TransientDetailCache()
        let key = InvocationKey(sessionKey: "session-a", callDigest: "synthetic-digest")
        details.recordToolStart(key, title: BoundedText("title"), assignment: BoundedText("assignment"))
        XCTAssertEqual(details.details(for: key, startEverObserved: false).title, .notCaptured)
        XCTAssertTrue(details.recordInvocationStart(key, description: BoundedText("description")))
        guard case .observed = details.details(for: key, startEverObserved: true).title else {
            return XCTFail("Explicit start should reveal joined text")
        }
        details.removeAll()
        XCTAssertEqual(details.details(for: key, startEverObserved: true).title, .notRetained)
        XCTAssertEqual(details.details(for: key, startEverObserved: false).title, .notCaptured)
    }

    func testFIFOEvictionAndTokenSaturationAreBounded() {
        var map = BoundedFIFOMap<Int, String>(capacity: 2)
        map.set(1, "first")
        map.set(2, "second")
        map.set(1, "updated")
        map.set(3, "third")
        XCTAssertEqual(map.count, 2)
        XCTAssertFalse(map.contains(1), "Updates must not extend FIFO lifetime")
        XCTAssertEqual(map.evictions, 1)
        for index in 4..<100 { map.set(index, "synthetic") }
        XCTAssertEqual(map.count, 2)
        map.removeAll()
        XCTAssertEqual(map.count, 0)
        var stat = TokenStat(sum: Int64.max - 1, known: 1)
        stat.add(10)
        stat.add(nil)
        XCTAssertEqual(stat.sum, Int64.max)
        XCTAssertEqual(stat.known, 2)
        var totals = usageTotals(input: Int64.max, output: 1)
        XCTAssertEqual(totals.inputPlusOutputIfComplete, Int64.max)
        totals.merge(usageTotals(input: nil, output: 0))
        XCTAssertNil(totals.inputPlusOutputIfComplete, "One missing field makes the combined total incomplete")
    }

    func testSettingsClampBoundsAndPollingOnConstructionAndDecode() throws {
        let low = MonitorSettings(maxRecordBytes: -1, maxBytesPerPass: 0,
                                  backfillWindowDays: 0, pollIntervalSeconds: 0, retentionDays: 0)
        XCTAssertEqual(low.maxRecordBytes, MonitorSettings.recordBytesRange.lowerBound)
        XCTAssertEqual(low.maxBytesPerPass, MonitorSettings.bytesPerPassRange.lowerBound)
        XCTAssertEqual(low.pollIntervalSeconds, 2)
        let high = MonitorSettings(maxRecordBytes: .max, maxBytesPerPass: .max,
                                   backfillWindowDays: .max, pollIntervalSeconds: .max, retentionDays: 7)
        XCTAssertEqual(high.maxRecordBytes, MonitorSettings.recordBytesRange.upperBound)
        XCTAssertEqual(high.maxBytesPerPass, MonitorSettings.bytesPerPassRange.upperBound)
        XCTAssertEqual(high.pollIntervalSeconds, 300)
        XCTAssertEqual(high.retentionDays, high.backfillWindowDays)
        let decoded = try JSONDecoder().decode(MonitorSettings.self, from: Data(
            "{\"maxRecordBytes\":999999999,\"maxBytesPerPass\":0,\"backfillWindowDays\":365,\"retentionDays\":7,\"pollIntervalSeconds\":-1}".utf8
        ))
        XCTAssertEqual(decoded.maxRecordBytes, MonitorSettings.recordBytesRange.upperBound)
        XCTAssertEqual(decoded.maxBytesPerPass, MonitorSettings.bytesPerPassRange.lowerBound)
        XCTAssertEqual(decoded.retentionDays, 365)
        XCTAssertEqual(decoded.pollIntervalSeconds, 2)
    }
}
