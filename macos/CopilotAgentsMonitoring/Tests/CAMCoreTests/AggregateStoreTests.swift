import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class AggregateStoreTests: XCTestCase {
    func testCursorAndNormalizedRowsRoundTripWithoutLosingUnknownValues() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        var delta = IngestDelta()
        var session = SessionDelta()
        session.observe(at: home.now)
        session.observeModel("model", evidence: .sessionSelection, at: nil)
        delta.sessions["session-a"] = session
        delta.addUsage(usageTotals(input: 0, output: nil), key: UsageKey(
            hourBucket: UsageKey.bucket(for: home.now), sessionKey: "session-a",
            model: "", basis: .otelChatSpan
        ))
        delta.addUsage(usageTotals(input: 7, output: 3), key: UsageKey(
            hourBucket: UsageKey.bucket(for: home.now), sessionKey: "session-a",
            model: "", basis: .eventAssistantUsage
        ))
        var summary = SessionSummaryDelta(observedAt: nil)
        summary.models["summary-model"] = usageTotals(input: 4, output: nil)
        summary.summaryRecords = 1
        delta.sessionSummaries["session-a"] = summary
        var cursor = syntheticCursor(offset: 123)
        cursor.generation = 3
        cursor.identity = FileIdentity(device: 42, inode: UInt64.max - 1)
        cursor.sizeAtCommit = 140
        cursor.headLength = 12
        cursor.headDigest = "synthetic-digest"
        cursor.inOversizeRecord = true
        cursor.generationResets = 2
        cursor.changeTimeNanos = 123_456_789
        cursor.recordBoundary = 100
        cursor.tailLength = 16
        cursor.tailDigest = "synthetic-tail-digest"
        cursor.counters.records = 11
        cursor.counters.recognized = 1
        cursor.counters.blank = 2
        cursor.counters.malformed = 3
        cursor.counters.nonObject = 4
        cursor.counters.oversize = 5
        cursor.counters.unrecognized = 6
        cursor.counters.lifecycle = 7
        cursor.counters.usageFacts = 8
        cursor.counters.missingIdentifier = 9
        cursor.counters.nonChatUsageIgnored = 10
        cursor.counters.duplicates = 11
        cursor.counters.ignoredTelemetry = 12
        cursor.counters.cappedRecords = 13
        try store.commit(delta: delta, cursor: cursor, key: syntheticCursorKey, at: home.now)
        XCTAssertFalse(store.isPersistent)
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey], cursor)
        XCTAssertEqual(try store.sessions().first?.records, 1)
        XCTAssertEqual(try store.sessionModels()["session-a"]?.first?.model, "model")
        let rows = try store.usage()
        XCTAssertEqual(rows.count, 2)
        let measured = try XCTUnwrap(rows.first { $0.basis == .otelChatSpan })
        XCTAssertEqual(measured.totals.input, TokenStat(sum: 0, known: 1))
        XCTAssertTrue(measured.totals.output.isUnknown)
        XCTAssertNil(measured.totals.inputPlusOutputIfComplete)
        let savedSummary = try XCTUnwrap(store.sessionSummaries()["session-a"]?.first)
        XCTAssertEqual(savedSummary.totals.input.sum, 4)
        XCTAssertTrue(savedSummary.totals.output.isUnknown)
    }

    func testCommitFailureRollsBackAggregatesAndCursorTogether() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .directory(home.storeURL))
        let inspection = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        try inspection.execute("""
        CREATE TRIGGER synthetic_reject_cursor BEFORE INSERT ON cursors
        BEGIN SELECT RAISE(ABORT, 'synthetic commit failure'); END;
        """)
        var delta = IngestDelta()
        var session = SessionDelta()
        session.observe(at: home.now)
        delta.sessions["session-a"] = session
        delta.addUsage(usageTotals(), key: UsageKey(
            hourBucket: 1, sessionKey: "session-a", model: "model", basis: .otelChatSpan
        ))
        XCTAssertThrowsError(try store.commit(
            delta: delta, cursor: syntheticCursor(), key: syntheticCursorKey, at: home.now
        ))
        XCTAssertTrue(try store.sessions().isEmpty)
        XCTAssertTrue(try store.usage().isEmpty)
        XCTAssertTrue(try store.loadCursors().isEmpty)
        try inspection.execute("DROP TRIGGER synthetic_reject_cursor")
        try store.commit(delta: delta, cursor: syntheticCursor(), key: syntheticCursorKey, at: home.now)
        XCTAssertEqual(try store.sessions().first?.records, 1)
        XCTAssertEqual(try store.usage().first?.totals.facts, 1)
        XCTAssertEqual(try store.loadCursors().count, 1)
    }

    func testPersistentStoreContainsAggregatesButNoRawContentOrIdentifiers() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .directory(home.storeURL))
        var delta = IngestDelta()
        var details = TransientDetailCache()
        var counters = SourceCounters()
        let rawID = "SYNTHETIC_RAW_TOOL_CALL_PRIVATE_123456"
        let rawDescription = "SYNTHETIC_PRIVATE_DESCRIPTION_123456"
        let rawTitle = "SYNTHETIC_PRIVATE_TITLE_123456"
        let rawPrompt = "SYNTHETIC_PRIVATE_ASSIGNMENT_123456"
        let rawPayload = "SYNTHETIC_UNRELATED_PAYLOAD_123456"
        for object in [
            event("tool.execution_start", ["toolCallId": rawID,
                "arguments": ["description": rawTitle, "prompt": rawPrompt], "payload": rawPayload]),
            event("subagent.started", ["toolCallId": rawID, "agentName": "tester",
                                       "agentDescription": rawDescription]),
            event("subagent.completed", ["toolCallId": rawID, "totalTokens": 123])
        ] {
            SessionEventAdapter.apply(object, sessionKey: "session-a", delta: &delta,
                                      details: &details, counters: &counters)
        }
        var dedup = BoundedFIFOMap<String, Bool>(capacity: 10)
        OTelSpanAdapter.apply(chatSpan("SYNTHETIC_RAW_SPAN_PRIVATE_123456"), delta: &delta,
                              dedup: &dedup, counters: &counters)
        try store.commit(delta: delta, cursor: syntheticCursor(), key: syntheticCursorKey, at: home.now)
        let invocation = try XCTUnwrap(store.invocations().first)
        XCTAssertEqual(invocation.key.callDigest,
                       SessionEventAdapter.digest(sessionKey: "session-a", toolCallId: rawID))
        XCTAssertNotEqual(invocation.key.callDigest, rawID)
        XCTAssertEqual(invocation.selfReportedTotalTokens, 123)
        let files = try FileManager.default.contentsOfDirectory(
            at: home.storeURL, includingPropertiesForKeys: nil
        )
        for file in files {
            let bytes = try Data(contentsOf: file)
            for forbidden in [rawID, rawDescription, rawTitle, rawPrompt, rawPayload,
                              "SYNTHETIC_RAW_SPAN_PRIVATE_123456", "SYNTHETIC_TRACE_ID", home.url.path] {
                XCTAssertNil(bytes.range(of: Data(forbidden.utf8)), "Raw value leaked into \(file.lastPathComponent)")
            }
        }
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        var tables: Set<String> = []
        try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").query { tables.insert($0.text(0)) }
        XCTAssertEqual(tables, ["meta", "cursors", "sessions", "session_models", "invocations",
                                "usage_hourly", "session_summaries", "record_usage", "record_tools",
                                "quota_latest", "usage_receipts", "usage_cursors",
                                "billing_backfill", "billing_scan", "subagent_followups", "followup_bootstrap",
                                "session_lifecycle", "lifecycle_backfill"])
        let directoryMode = try FileManager.default.attributesOfItem(atPath: home.storeURL.path)[.posixPermissions] as? NSNumber
        let fileMode = try FileManager.default.attributesOfItem(
            atPath: home.storeURL.appendingPathComponent(AggregateStore.fileName).path
        )[.posixPermissions] as? NSNumber
        XCTAssertEqual(directoryMode?.intValue, 0o700)
        XCTAssertEqual(fileMode?.intValue, 0o600)
    }

    func testStoreRejectsSymlinkDirectoryAndDatabaseWithoutChangingTarget() throws {
        let home = try SyntheticHome()
        let outside = try home.directory("outside-store")
        let linkedDirectory = home.path("linked-store")
        try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: outside)
        XCTAssertThrowsError(try AggregateStore(location: .directory(linkedDirectory)))
        let fileTarget = try home.write("outside-store/source.txt", "SYNTHETIC_UNTOUCHED_TARGET")
        try home.directory("db-link-store")
        try FileManager.default.createSymbolicLink(
            at: home.path("db-link-store/\(AggregateStore.fileName)"), withDestinationURL: fileTarget
        )
        XCTAssertThrowsError(try AggregateStore(location: .directory(home.path("db-link-store"))))
        XCTAssertEqual(try String(contentsOf: fileTarget, encoding: .utf8), "SYNTHETIC_UNTOUCHED_TARGET")
    }

    func testResetAndUnknownSchemaRemoveOnlyDerivedHistory() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [event("session.start")])
        let original = try Data(contentsOf: source)
        let store = try AggregateStore(location: .directory(home.storeURL))
        var delta = IngestDelta()
        var session = SessionDelta()
        session.observe(at: home.now)
        delta.sessions["session-a"] = session
        try store.commit(delta: delta, cursor: syntheticCursor(), key: syntheticCursorKey, at: home.now)
        try seedFollowUp(store, session: "session-a", updatedAt: home.now)
        try seedBootstrap(store, path: "session-a/events.jsonl")
        XCTAssertEqual(try store.allFollowUps()["session-a"]?.count, 1)
        XCTAssertEqual(try store.followUpBootstraps().count, 1)
        try store.resetAll()
        XCTAssertTrue(try store.sessions().isEmpty)
        XCTAssertTrue(try store.loadCursors().isEmpty)
        XCTAssertTrue(try store.allFollowUps().isEmpty)
        XCTAssertTrue(try store.followUpBootstraps().isEmpty)
        try store.commit(delta: delta, cursor: syntheticCursor(), key: syntheticCursorKey, at: home.now)
        try seedFollowUp(store, session: "session-a", updatedAt: home.now)
        try seedBootstrap(store, path: "session-a/events.jsonl")
        XCTAssertEqual(try store.allFollowUps()["session-a"]?.count, 1)
        XCTAssertEqual(try store.followUpBootstraps().count, 1)
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        try db.execute("UPDATE meta SET value = 'synthetic-future-version' WHERE key = 'schema_version'")
        let rebuilt = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertTrue(try rebuilt.sessions().isEmpty)
        XCTAssertTrue(try rebuilt.loadCursors().isEmpty)
        XCTAssertTrue(try rebuilt.allFollowUps().isEmpty)
        XCTAssertTrue(try rebuilt.followUpBootstraps().isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testPruneRemovesStaleAggregatesAndUnseenCursorsButKeepsRecentHistory() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        let old = home.now.addingTimeInterval(-40 * 86_400)
        for (key, date) in [("old", old), ("recent", home.now)] {
            var delta = IngestDelta()
            var session = SessionDelta()
            session.observe(at: date)
            delta.sessions[key] = session
            delta.invocations[InvocationKey(sessionKey: key, callDigest: "digest")] = InvocationDelta()
            delta.addUsage(usageTotals(), key: UsageKey(
                hourBucket: UsageKey.bucket(for: date), sessionKey: key, model: "model", basis: .otelChatSpan
            ))
            try store.commit(delta: delta, cursor: syntheticCursor(),
                             key: CursorKey(kind: .sessionEvents, relativePath: "\(key)/events.jsonl"), at: date)
            // Both are recently updated: the old session must be removed
            // because of session age, independently of follow-up row age.
            try seedFollowUp(store, session: key, updatedAt: home.now)
            try seedBootstrap(store, path: "\(key)/events.jsonl")
        }
        // Conversely, this stale row belongs to a recent session.
        try seedFollowUp(store, session: "recent", agentDigest: "stale-digest", updatedAt: old)
        try seedBootstrap(store, path: "orphan/events.jsonl")
        XCTAssertEqual(try store.allFollowUps().values.reduce(0) { $0 + $1.count }, 3)
        XCTAssertEqual(try store.followUpBootstraps().count, 3)
        try store.prune(retentionDays: 30, now: home.now)
        XCTAssertEqual(try store.sessions().map(\.key), ["recent"])
        XCTAssertEqual(try store.invocations().map(\.key.sessionKey), ["recent"])
        XCTAssertEqual(try store.usage().map(\.sessionKey), ["recent"])
        XCTAssertEqual(Set(try store.loadCursors().keys.map(\.relativePath)), ["recent/events.jsonl"])
        XCTAssertNil(try store.allFollowUps()["old"], "A stale session loses even recently updated follow-ups")
        let kept = try store.followUps(sessionKey: "recent")
        XCTAssertEqual(Set(kept.keys.map(\.agentDigest)), ["recent-digest"])
        XCTAssertEqual(kept.values.first?.resumeAt, home.now)
        XCTAssertEqual(kept.values.first?.pending, true)
        XCTAssertEqual(Set(try store.followUpBootstraps().keys), ["recent/events.jsonl"],
                       "Pruned-cursor and orphan markers are removed; the recent marker survives")
    }

    private func seedFollowUp(
        _ store: AggregateStore, session: String, agentDigest: String = "recent-digest", updatedAt: Date
    ) throws {
        try store.db.prepare("""
        INSERT INTO subagent_followups(session_key,agent_digest,call_digest,pending,resume_at,updated_at)
        VALUES(?,?,'synthetic-call-digest',1,?,?)
        """).run([.text(session), .text(agentDigest), .optional(updatedAt), .optional(updatedAt)])
    }

    private func seedBootstrap(_ store: AggregateStore, path: String) throws {
        try store.db.prepare("INSERT INTO followup_bootstrap(rel_path,boundary,generation) VALUES(?,10,1)")
            .run([.text(path)])
    }

    func testSaturatedAggregateTokenSumRoundTripsAtInt64Max() throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .inMemory)
        var totals = UsageTotals()
        totals.facts = 2_048
        totals.input = TokenStat(sum: Int64.max, known: 2_048)
        var delta = IngestDelta()
        delta.addUsage(totals, key: UsageKey(
            hourBucket: 1, sessionKey: "", model: "model", basis: .otelChatSpan
        ))
        try store.commit(delta: delta, cursor: syntheticCursor(), key: syntheticCursorKey, at: home.now)
        XCTAssertEqual(try store.usage().first?.totals.input.sum, Int64.max,
                       "A saturated aggregate must not be reduced during a database read")
    }

    private func allStoredUsageFields(_ value: Int64) -> UsageTotals {
        var totals = UsageTotals()
        totals.facts = value
        let stat = TokenStat(sum: value, known: value)
        totals.input = stat
        totals.output = stat
        totals.cacheRead = stat
        totals.cacheWrite = stat
        totals.reasoning = stat
        return totals
    }

    private func assertAllStoredUsageFields(
        _ totals: UsageTotals, equal value: Int64,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(totals.facts, value, file: file, line: line)
        for (name, stat) in [
            ("input", totals.input), ("output", totals.output), ("cache read", totals.cacheRead),
            ("cache write", totals.cacheWrite), ("reasoning", totals.reasoning)
        ] {
            XCTAssertEqual(stat.sum, value, "\(name) sum", file: file, line: line)
            XCTAssertEqual(stat.known, value, "\(name) known count", file: file, line: line)
        }
    }

    private func assertSaturatingSQLUpsert(first: Int64, increment: Int64) throws {
        let home = try SyntheticHome()
        let store = try AggregateStore(location: .directory(home.storeURL))
        let key = UsageKey(hourBucket: 100, sessionKey: "saturation-session",
                           model: "synthetic-model", basis: .otelChatSpan)
        var initial = IngestDelta()
        initial.usage[key] = allStoredUsageFields(first)
        try store.commit(delta: initial, cursor: syntheticCursor(offset: 10),
                         key: syntheticCursorKey, at: home.now)
        let inserted = try XCTUnwrap(store.usage(byHour: true).first)
        assertAllStoredUsageFields(inserted.totals, equal: first)

        // A separate commit to the same primary key must execute the SQL
        // ON CONFLICT/CASE path, not just saturate an in-memory delta.
        var addition = IngestDelta()
        addition.usage[key] = allStoredUsageFields(increment)
        try store.commit(delta: addition, cursor: syntheticCursor(offset: 20),
                         key: syntheticCursorKey, at: home.now.addingTimeInterval(1))
        let rows = try store.usage(byHour: true)
        XCTAssertEqual(rows.count, 1)
        let updated = try XCTUnwrap(rows.first)
        XCTAssertEqual(updated.hourBucket, key.hourBucket)
        XCTAssertEqual(updated.sessionKey, key.sessionKey)
        XCTAssertEqual(updated.model, key.model)
        XCTAssertEqual(updated.basis, key.basis)
        assertAllStoredUsageFields(updated.totals, equal: .max)
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.offset, 20)

        // A REAL overflow followed by sqlite3_column_int64 clamping could
        // otherwise masquerade as a correct saturated read.
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        let columns = ["facts", "input_sum", "input_n", "output_sum", "output_n",
                       "cache_read_sum", "cache_read_n", "cache_write_sum", "cache_write_n",
                       "reasoning_sum", "reasoning_n"]
        let projection = columns.flatMap { [$0, "typeof(\($0))"] }.joined(separator: ", ")
        var rowCount = 0
        try db.prepare("SELECT \(projection) FROM usage_hourly").query { row in
            rowCount += 1
            for (index, column) in columns.enumerated() {
                XCTAssertEqual(row.int(Int32(index * 2)), Int64.max, column)
                XCTAssertEqual(row.text(Int32(index * 2 + 1)), "integer", "\(column) must remain exact INTEGER")
            }
        }
        XCTAssertEqual(rowCount, 1)
    }

    func testSQLUpsertSaturatesNearMaxPlusTenForEveryUsageField() throws {
        try assertSaturatingSQLUpsert(first: Int64.max - 1, increment: 10)
    }

    func testSQLUpsertKeepsMaxPlusOneSaturatedForEveryUsageField() throws {
        try assertSaturatingSQLUpsert(first: Int64.max, increment: 1)
    }

    func testUsageReadGroupingSaturatesDifferentHoursWithoutChangingHourlyRows() throws {
        let home = try SyntheticHome()
        for (first, increment) in [(Int64.max - 1, Int64(10)), (Int64.max, Int64(1))] {
            let store = try AggregateStore(location: .inMemory)
            for (hour, value) in [(Int64(100), first), (Int64(101), increment)] {
                var delta = IngestDelta()
                let key = UsageKey(hourBucket: hour, sessionKey: "session-a",
                                   model: "synthetic-model", basis: .otelChatSpan)
                delta.usage[key] = allStoredUsageFields(value)
                try store.commit(delta: delta, cursor: syntheticCursor(offset: hour),
                                 key: syntheticCursorKey, at: home.now)
            }
            let hourly = try store.usage(byHour: true)
            XCTAssertEqual(hourly.count, 2)
            let firstHour = try XCTUnwrap(hourly.first { $0.hourBucket == 100 })
            let secondHour = try XCTUnwrap(hourly.first { $0.hourBucket == 101 })
            assertAllStoredUsageFields(firstHour.totals, equal: first)
            assertAllStoredUsageFields(secondHour.totals, equal: increment)

            let grouped = try store.usage()
            XCTAssertEqual(grouped.count, 1)
            let merged = try XCTUnwrap(grouped.first)
            XCTAssertNil(merged.hourBucket)
            XCTAssertEqual(merged.sessionKey, "session-a")
            XCTAssertEqual(merged.model, "synthetic-model")
            XCTAssertEqual(merged.basis, .otelChatSpan)
            assertAllStoredUsageFields(merged.totals, equal: .max)

            let filtered = try store.usage(sinceBucket: 101)
            XCTAssertEqual(filtered.count, 1)
            assertAllStoredUsageFields(try XCTUnwrap(filtered.first).totals, equal: increment)
        }
    }
}
