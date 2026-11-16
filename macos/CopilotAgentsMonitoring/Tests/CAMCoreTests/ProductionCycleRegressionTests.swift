import Foundation
import XCTest
@testable import CAMCore

final class ProductionCycleRegressionTests: XCTestCase {
    private func tableCounts(_ db: SQLiteDatabase) throws -> [String: Int64] {
        var counts: [String: Int64] = [:]
        for table in ["cursors", "sessions", "session_models", "invocations", "usage_hourly", "session_summaries"] {
            try db.prepare("SELECT COUNT(*) FROM \(table)").query { counts[table] = $0.int(0) }
        }
        return counts
    }

    func testFailedResetIsVisibleAtomicKeepsTransientStateAndDoesNotReplaceStore() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [
            event("tool.execution_start", ["toolCallId": "reset-call",
                "arguments": ["description": "retained title", "prompt": "retained task"]]),
            event("subagent.started", ["toolCallId": "reset-call", "agentDescription": "retained description"]),
            event("subagent.completed", ["toolCallId": "reset-call", "totalTokens": 10]),
            event("assistant.usage", ["inputTokens": 5, "outputTokens": 2]),
            event("session.shutdown", ["modelMetrics": ["summary-model": ["inputTokens": 7]]])
        ])
        let span = chatSpan("reset-span", session: "session-a")
        let otel = try home.otel("reset", [span])
        let collector = home.collector(persistent: true)
        let initial = collector.runPass(now: home.now)
        XCTAssertEqual(initial.snapshot.store, .persistent)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        let counts = try tableCounts(db)
        XCTAssertTrue(counts.values.allSatisfy { $0 > 0 })
        let cursors = try store.loadCursors()
        // Fail late: earlier table deletes must roll back, not just this table.
        try db.execute("""
        CREATE TRIGGER synthetic_reject_reset BEFORE DELETE ON session_summaries
        BEGIN SELECT RAISE(ABORT, 'synthetic reset failure'); END;
        """)
        XCTAssertFalse(collector.resetHistory())
        XCTAssertEqual(try tableCounts(db), counts)
        XCTAssertEqual(try store.loadCursors(), cursors)
        let failed = collector.runPass(now: home.now.addingTimeInterval(1))
        guard case .resetFailed(let message) = failed.snapshot.store else {
            return XCTFail("Failed reset must remain visible in the next snapshot")
        }
        XCTAssertFalse(message.contains(home.url.path))
        XCTAssertFalse(failed.committedNewData)
        XCTAssertEqual(failed.snapshot.lastNewDataAt, home.now)
        let invocation = try XCTUnwrap(failed.snapshot.sessions.first?.invocations.first)
        XCTAssertEqual(invocation.assignment, .observed(try XCTUnwrap(BoundedText("retained task"))))
        XCTAssertTrue(invocation.spawningToolStartObserved)

        try home.append(otel, jsonLines([span]))
        try home.append(source, jsonLines([event("assistant.usage", ["inputTokens": 3, "outputTokens": 1])]))
        let continued = collector.runPass(now: home.now.addingTimeInterval(2))
        guard case .resetFailed = continued.snapshot.store else {
            return XCTFail("A later successful ingest must not disguise the failed reset")
        }
        let session = try XCTUnwrap(continued.snapshot.sessions.first)
        XCTAssertEqual(session.records, 6)
        XCTAssertEqual(session.perCallUsage.first { $0.basis == .otelChatSpan }?.totals.facts, 1)
        XCTAssertEqual(session.perCallUsage.first { $0.basis == .eventAssistantUsage }?.totals.input.sum, 8)
        XCTAssertEqual(try coverage(continued.snapshot, .otel).counters.duplicates, 1,
                       "Failed reset must not clear dedup state")
        let sourceBytes = try Data(contentsOf: source)
        try db.execute("DROP TRIGGER synthetic_reject_reset")
        XCTAssertTrue(collector.resetHistory())
        XCTAssertTrue(try tableCounts(db).values.allSatisfy { $0 == 0 })
        let rebuilt = collector.runPass(now: home.now.addingTimeInterval(3))
        XCTAssertEqual(rebuilt.snapshot.store, .persistent)
        XCTAssertEqual(rebuilt.snapshot.sessions.first?.records, 6)
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
    }

    func testSuccessfulResetPreservesInMemoryFallbackStatus() throws {
        let home = try SyntheticHome()
        let blocked = try home.write("blocked-reset-store", "synthetic non-directory")
        try home.events("session-a", [event("session.start")])
        let collector = Collector(roots: home.roots, settings: .default, storeLocation: .directory(blocked))
        let first = collector.runPass(now: home.now)
        guard case .inMemoryFallback = first.snapshot.store else { return XCTFail("Expected fallback") }
        XCTAssertTrue(collector.resetHistory())
        let rebuilt = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(rebuilt.snapshot.store, first.snapshot.store)
        XCTAssertEqual(rebuilt.snapshot.sessions.first?.records, 1)
    }

    func testSummaryModelCapCountsOnlyExcessAndDoesNotInventMissingModels() throws {
        for count in [SessionEventAdapter.maxSummaryModels, SessionEventAdapter.maxSummaryModels + 1] {
            var delta = IngestDelta()
            var details = TransientDetailCache()
            var counters = SourceCounters()
            let metrics = Dictionary(uniqueKeysWithValues: (0..<count).map {
                ("synthetic-model-\($0)", ["inputTokens": 1])
            })
            SessionEventAdapter.apply(
                event("session.shutdown", ["modelMetrics": metrics]), sessionKey: "session-a",
                delta: &delta, details: &details, counters: &counters
            )
            let summary = try XCTUnwrap(delta.sessionSummaries["session-a"])
            XCTAssertEqual(summary.models.count, SessionEventAdapter.maxSummaryModels)
            XCTAssertTrue(summary.models.keys.allSatisfy { metrics[$0] != nil })
            XCTAssertTrue(summary.models.values.allSatisfy { $0.output.isUnknown })
            XCTAssertEqual(counters.cappedRecords, count > SessionEventAdapter.maxSummaryModels ? 1 : 0)
        }
    }

    private func attributesAtLimit() -> [[String: Any]] {
        var attributes: [[String: Any]] = (0..<OTelSpanAdapter.maxAttributes).map {
            ["key": "unused-\($0)", "value": ["intValue": "0"]]
        }
        attributes[0] = ["key": "gen_ai.usage.input_tokens", "value": ["intValue": "1"]]
        attributes[attributes.count - 1] = ["key": "gen_ai.usage.output_tokens", "value": ["intValue": "9"]]
        return attributes
    }

    func testAttributeCapAcceptsBoundaryAndDropsExcessWithDiagnostic() throws {
        for excessive in [false, true] {
            var attributes = attributesAtLimit()
            if excessive {
                attributes.append(["key": "gen_ai.usage.reasoning.output_tokens", "value": ["intValue": "99"]])
            }
            var span = chatSpan("attribute-boundary")
            span["attributes"] = attributes
            var delta = IngestDelta()
            var dedup = BoundedFIFOMap<String, Bool>(capacity: 10)
            var counters = SourceCounters()
            OTelSpanAdapter.apply(span, delta: &delta, dedup: &dedup, counters: &counters)
            let totals = try XCTUnwrap(delta.usage.values.first)
            XCTAssertEqual(totals.input.sum, 1)
            XCTAssertEqual(totals.output.sum, 9)
            XCTAssertTrue(totals.reasoning.isUnknown, "Attributes beyond the bound must not leak into totals")
            XCTAssertEqual(counters.cappedRecords, excessive ? 1 : 0)
        }
    }

    func testSpanEnvelopeCapAcceptsBoundaryAndReportsOnlyActualExcess() {
        let spans = (0...OTelSpanAdapter.maxSpansPerRecord).map { chatSpan("bounded-span-\($0)") }
        for count in [OTelSpanAdapter.maxSpansPerRecord, OTelSpanAdapter.maxSpansPerRecord + 1] {
            var delta = IngestDelta()
            var dedup = BoundedFIFOMap<String, Bool>(capacity: MonitorSettings.maxSpanDedupEntries)
            var counters = SourceCounters()
            let envelope: [String: Any] = [
                "resourceSpans": [["scopeSpans": [["spans": Array(spans.prefix(count))]]]]
            ]
            OTelSpanAdapter.apply(envelope, delta: &delta, dedup: &dedup, counters: &counters)
            XCTAssertEqual(delta.usage.values.reduce(0) { $0 + $1.facts },
                           Int64(OTelSpanAdapter.maxSpansPerRecord))
            XCTAssertEqual(counters.cappedRecords, count > OTelSpanAdapter.maxSpansPerRecord ? 1 : 0)
            XCTAssertEqual(counters.duplicates, 0)
        }
    }

    func testAllCapDiagnosticsPersistAndMakeCoveragePartialAfterRestart() throws {
        let home = try SyntheticHome()
        let metrics = Dictionary(uniqueKeysWithValues: (0...SessionEventAdapter.maxSummaryModels).map {
            ("model-\($0)", ["inputTokens": 1])
        })
        try home.events("session-a", [event("session.shutdown", ["modelMetrics": metrics])])
        let spans = (0...OTelSpanAdapter.maxSpansPerRecord).map { chatSpan("envelope-\($0)") }
        let envelope: [String: Any] = ["resourceSpans": [["scopeSpans": [["spans": spans]]]]]
        try home.otel("spans-capped", [envelope])
        var attributes = attributesAtLimit()
        attributes.append(["key": "extra", "value": ["stringValue": "skipped"]])
        var attributeSpan = chatSpan("attributes-capped")
        attributeSpan["attributes"] = attributes
        try home.otel("attributes-capped", [attributeSpan])
        let settings = MonitorSettings(maxRecordBytes: 4 << 20)
        var collector: Collector? = home.collector(settings: settings, persistent: true)
        let first = collector!.runPass(now: home.now)
        XCTAssertEqual(first.snapshot.store, .persistent)
        XCTAssertFalse(first.moreWorkPending)
        for kind in SourceKind.allCases {
            let status = try coverage(first.snapshot, kind)
            XCTAssertEqual(status.level, .partial)
            XCTAssertTrue(status.reasons.contains(
                "\(status.counters.cappedRecords) per-record bound occurrence(s) (spans, attributes, or models); excess skipped"
            ))
            XCTAssertEqual(status.counters.oversize, 0, "Test per-record caps, not the byte-size cap")
            XCTAssertEqual(status.counters.malformed, 0)
        }
        XCTAssertEqual(try coverage(first.snapshot, .sessionEvents).counters.cappedRecords, 1)
        XCTAssertEqual(try coverage(first.snapshot, .otel).counters.cappedRecords, 2)
        XCTAssertEqual(try coverage(first.snapshot, .otel).counters.records, 2)
        XCTAssertEqual(first.snapshot.unmatchedMeasuredUsage.reduce(0) { $0 + $1.totals.facts },
                       Int64(OTelSpanAdapter.maxSpansPerRecord + 1))
        let store = try AggregateStore(location: .directory(home.storeURL))
        let saved = try store.loadCursors()
        XCTAssertEqual(saved.values.reduce(0) { $0 + $1.counters.cappedRecords }, 3)
        collector = nil
        let restarted = home.collector(settings: settings, persistent: true).runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(restarted.committedNewData)
        XCTAssertEqual(restarted.snapshot.overallCoverage, .partial)
        XCTAssertEqual(try coverage(restarted.snapshot, .otel).counters.cappedRecords, 2)
        XCTAssertEqual(try store.loadCursors(), saved)
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        var version: String?
        try db.prepare("SELECT value FROM meta WHERE key = 'schema_version'").query { version = $0.text(0) }
        XCTAssertEqual(version, AggregateStore.schemaVersion)
        var a = SourceCounters()
        a.cappedRecords = 1
        var b = SourceCounters()
        b.cappedRecords = 2
        XCTAssertEqual((a + b).cappedRecords, 3)
        XCTAssertEqual((a + b).degradedRecords, 3)
    }

    func testChartSaturatingAddHelperHandlesOverflowWithoutNegativeBars() {
        let cases: [(Int64, Int64, Int64)] = [
            (0, 0, 0), (12, 8, 20), (.max - 1, 1, .max), (.max, 1, .max),
            (.max, .max, .max), (.min, -1, .min), (.min, .min, .min),
            (.max, -1, .max - 1), (.min, .max, -1)
        ]
        for (lhs, rhs, expected) in cases {
            XCTAssertEqual(TokenStat.saturatingAdd(lhs, rhs), expected)
        }
        // The chart uses this pure helper; no SwiftUI view or app is launched.
        let value = TokenStat.saturatingAdd(Int64.max - 10, 100)
        XCTAssertEqual(value, Int64.max)
        XCTAssertTrue((Double(value) / Double(Int64.max)).isFinite)
        XCTAssertGreaterThanOrEqual(value, 0)
    }

    func testMergedChartInputsFactsAndKnownCountsSaturateTogether() {
        var totals = UsageTotals()
        totals.facts = .max
        totals.input = TokenStat(sum: .max - 1, known: .max)
        totals.output = TokenStat(sum: .max, known: .max)
        totals.merge(usageTotals(input: 10, output: 1))
        XCTAssertEqual(totals.facts, .max)
        XCTAssertEqual(totals.input.sum, .max)
        XCTAssertEqual(totals.input.known, .max)
        XCTAssertEqual(totals.output.sum, .max)
        XCTAssertEqual(totals.output.known, .max)
        XCTAssertEqual(TokenStat.saturatingAdd(totals.input.sum, totals.output.sum), .max)
    }

    func testRewrittenPartialEOFTailCompletesAfterRestartWithoutResetOrDoubleCounting() throws {
        for padding in [0, HeadDigest.maxLength * 3] {
            let home = try SyntheticHome()
            let prefix = try jsonLines([event("assistant.usage", [
                "inputTokens": 5, "padding": String(repeating: "x", count: padding)
            ])])
            var tail = try jsonLines([event("assistant.usage", ["inputTokens": 1])])
            tail.removeLast()
            var initial = prefix
            initial.append(tail)
            let source = try home.write(".copilot/session-state/session-a/events.jsonl", initial)
            let settings = MonitorSettings(maxRecordBytes: 32 << 10)
            var collector: Collector? = home.collector(settings: settings, persistent: true)
            let first = collector!.runPass(now: home.now)
            XCTAssertEqual(first.snapshot.sessions.first?.records, 1)
            let store = try AggregateStore(location: .directory(home.storeURL))
            let cursor = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
            XCTAssertEqual(cursor.recordBoundary, Int64(prefix.count))
            XCTAssertEqual(cursor.headLength, min(prefix.count, HeadDigest.maxLength))
            XCTAssertEqual(cursor.tailLength, min(prefix.count, HeadDigest.maxLength))
            collector = nil
            let writer = try FileHandle(forWritingTo: source)
            try writer.truncate(atOffset: UInt64(prefix.count))
            try writer.seek(toOffset: UInt64(prefix.count))
            try writer.write(contentsOf: jsonLines([event("assistant.usage", ["inputTokens": 9])]))
            try writer.close()
            let result = home.collector(settings: settings, persistent: true).runPass(now: home.now.addingTimeInterval(1))
            XCTAssertEqual(result.snapshot.sessions.first?.records, 2)
            XCTAssertEqual(result.snapshot.sessions.first?.perCallUsage.first?.totals.input.sum, 14)
            XCTAssertEqual(result.snapshot.sessions.first?.readState, .caughtUp)
            XCTAssertEqual(try coverage(result.snapshot, .sessionEvents).generationResets, 0)
            XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.generation, 1)
        }
    }

    func testEntirelyUncommittedFileCanShrinkAndCompleteWithoutGenerationReset() throws {
        let home = try SyntheticHome()
        let partial = "{\"type\":\"assistant.usage\",\"data\":{\"inputTokens\":111111111"
        let source = try home.write(".copilot/session-state/session-a/events.jsonl", partial)
        let collector = home.collector(persistent: true)
        let initial = collector.runPass(now: home.now)
        XCTAssertEqual(initial.snapshot.sessions.first?.records, 0)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let cursor = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
        XCTAssertEqual(cursor.recordBoundary, 0)
        XCTAssertEqual(cursor.headLength, 0)
        XCTAssertEqual(cursor.tailLength, 0)
        let completed = try jsonLines([event("assistant.usage", ["inputTokens": 9], timestamp: nil)])
        XCTAssertLessThan(completed.count, partial.utf8.count, "Exercise shrinkage entirely within uncommitted bytes")
        let writer = try FileHandle(forWritingTo: source)
        try writer.truncate(atOffset: 0)
        try writer.write(contentsOf: completed)
        try writer.close()
        let next = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(next.snapshot.sessions.first?.records, 1)
        XCTAssertEqual(next.snapshot.sessions.first?.perCallUsage.first?.totals.input.sum, 9)
        XCTAssertEqual(try coverage(next.snapshot, .sessionEvents).generationResets, 0)
    }

    func testOversizeUnterminatedBytesAreNotFingerprintBoundaries() throws {
        let home = try SyntheticHome()
        let prefix = try jsonLines([event("assistant.usage", ["inputTokens": 5])])
        var bytes = prefix
        bytes.append(Data(repeating: 0x78, count: 10_000))
        let source = try home.write(".copilot/session-state/session-a/events.jsonl", bytes)
        let settings = MonitorSettings(maxRecordBytes: 4_096)
        var collector: Collector? = home.collector(settings: settings, persistent: true)
        let first = collector!.runPass(now: home.now)
        XCTAssertEqual(first.snapshot.sessions.first?.readState, .skippingOversizeRecord)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let cursor = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
        XCTAssertEqual(cursor.offset, Int64(bytes.count))
        XCTAssertEqual(cursor.recordBoundary, Int64(prefix.count))
        collector = nil
        let writer = try FileHandle(forWritingTo: source)
        try writer.seek(toOffset: UInt64(prefix.count))
        try writer.write(contentsOf: Data(repeating: 0x79, count: 32))
        try writer.close()
        var ending = Data([0x0A])
        ending.append(try jsonLines([event("assistant.usage", ["inputTokens": 9])]))
        try home.append(source, ending)
        let next = home.collector(settings: settings, persistent: true).runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(next.snapshot.sessions.first?.records, 2)
        XCTAssertEqual(next.snapshot.sessions.first?.perCallUsage.first?.totals.input.sum, 14)
        let status = try coverage(next.snapshot, .sessionEvents)
        XCTAssertEqual(status.counters.oversize, 1)
        XCTAssertEqual(status.generationResets, 0)
    }

    func testCommittedTailRewriteStillResetsWhenLargeFileHeadIsUnchanged() throws {
        let home = try SyntheticHome()
        let prefix = try jsonLines([event("session.start", ["padding": String(repeating: "x", count: 12_000)])])
        let tail = try jsonLines([event("session.model_change", ["newModel": "model-one"])])
        var bytes = prefix
        bytes.append(tail)
        let source = try home.write(".copilot/session-state/session-a/events.jsonl", bytes)
        let collector = home.collector(settings: MonitorSettings(maxRecordBytes: 32 << 10))
        _ = collector.runPass(now: home.now)
        let replacement = try jsonLines([event("session.model_change", ["newModel": "model-two"])])
        XCTAssertEqual(replacement.count, tail.count)
        let writer = try FileHandle(forWritingTo: source)
        try writer.seek(toOffset: UInt64(prefix.count))
        try writer.write(contentsOf: replacement)
        try writer.close()
        let next = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(next.snapshot.sessions.first?.latestSelectedModel, "model-two")
        XCTAssertEqual(try coverage(next.snapshot, .sessionEvents).generationResets, 1)
    }

    func testPruneRestrictsStaleCursorDeletionToCompletelyListedKinds() throws {
        let home = try SyntheticHome()
        let kinds = SourceKind.allCases
        let scopes: [Set<SourceKind>] = [[], [.otel], [.sessionEvents], Set(kinds)]
        for scope in scopes {
            let store = try AggregateStore(location: .inMemory)
            for kind in kinds {
                try store.commit(delta: IngestDelta(), cursor: syntheticCursor(),
                                 key: CursorKey(kind: kind, relativePath: "synthetic-source"),
                                 at: home.now.addingTimeInterval(-10 * 86_400))
            }
            try store.prune(retentionDays: 7, now: home.now, cursorKinds: scope)
            XCTAssertEqual(Set(try store.loadCursors().keys.map(\.kind)), Set(kinds).subtracting(scope))
        }
    }
}
