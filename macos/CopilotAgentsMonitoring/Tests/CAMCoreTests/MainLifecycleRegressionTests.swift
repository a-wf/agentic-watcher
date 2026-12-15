import Darwin
import Foundation
import XCTest
@testable import CAMCore

/// MAIN-COUNT c1: synthetic records only, exercising the production reducer,
/// store and collector. No AppModel startup or current-user source roots.
final class MainLifecycleRegressionTests: XCTestCase {
    private let settings = MonitorSettings(maxRecordBytes: 4 << 10, maxBytesPerPass: 256 << 10)
    private var now: Date { ISO8601DateFormatter().date(from: syntheticTimestamp)! }

    private func record(_ type: String, at seconds: TimeInterval = 0) -> [String: Any] {
        event(type, timestamp: ISO8601DateFormatter().string(from: now.addingTimeInterval(seconds)))
    }

    private func lifecycle(_ objects: [[String: Any]]) -> MainLifecycleEvidence {
        var result = MainLifecycleEvidence()
        for object in objects {
            SessionEventAdapter.observeMainLifecycle(object, now: now, evidence: &result)
        }
        return result
    }

    private func session(_ result: PassResult, key: String = "session-a") throws -> SessionSnapshot {
        try XCTUnwrap(result.snapshot.sessions.first { $0.key == key })
    }

    @discardableResult
    private func drain(_ collector: Collector, at date: Date) -> PassResult {
        var result = collector.runPass(now: date)
        for _ in 0..<30 where result.moreWorkPending {
            result = collector.runPass(now: date)
        }
        XCTAssertFalse(result.moreWorkPending, "Synthetic fixture should finish within its bounded pass allowance")
        return result
    }

    /// Remove v7's lifecycle tables and the new optional invocation columns, rather
    /// than just relabeling the store. Billing/follow-up data is retained.
    private func downgradeToV6(_ home: SyntheticHome) throws {
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        try db.transaction {
            try restoreReleasedV7InvocationLayout(db)
            try db.execute("""
            DROP TABLE session_lifecycle;
            DROP TABLE lifecycle_backfill;
            UPDATE meta SET value = '6' WHERE key = 'schema_version';
            """)
        }
    }

    private func upgradedFixture(paddingRecords: Int = 0) throws -> (
        home: SyntheticHome, source: URL, store: AggregateStore
    ) {
        let home = try SyntheticHome()
        var objects = [record("session.shutdown"), record("session.resume", at: 60)]
        objects += (0..<paddingRecords).map { _ in
            event("synthetic.padding", ["padding": String(repeating: "x", count: 3_000)])
        }
        objects += [
            event("assistant.usage", ["inputTokens": 23, "outputTokens": 7]),
            usageRecord([
                "apiCallId": "SYNTHETIC_LIFECYCLE_API",
                "accounting": ["usageId": "SYNTHETIC_LIFECYCLE_USAGE"],
                "model": "gpt-5", "inputTokens": 10, "outputTokens": 2,
                "aiCreditsStatus": "complete", "copilotUsage": ["totalNanoAiu": 1_000_000_000]
            ])
        ]
        let source = try home.events("session-a", objects)
        do {
            let seed = home.collector(persistent: true)
            let initial = drain(seed, at: now.addingTimeInterval(120))
            XCTAssertEqual(try session(initial).mainStatus, .reopenedNoShutdownSinceOpening)
            XCTAssertEqual(seed.tokenUsage(period: .total, now: now.addingTimeInterval(120)).totals.calls, 1)
        }
        try downgradeToV6(home)
        return (home, source, try AggregateStore(location: .directory(home.storeURL)))
    }

    /// Compare real persisted rows, including NULLs and billing/receipt
    /// columns, not just row counts or a subset of token totals.
    private func rows(
        _ db: SQLiteDatabase, tables: [String], excludingInvocationColumns excluded: Set<String> = []
    ) throws -> [String: [String]] {
        var result: [String: [String]] = [:]
        for table in tables {
            var columns: [String] = []
            try db.prepare("PRAGMA table_info(\(table))").query { columns.append($0.text(1)) }
            if table == "invocations" { columns.removeAll(where: excluded.contains) }
            let expression = columns.map { "quote(\"\($0)\")" }.joined(separator: " || '|' || ")
            var values: [String] = []
            try db.prepare("SELECT \(expression) FROM \(table) ORDER BY 1").query { values.append($0.text(0)) }
            result[table] = values
        }
        return result
    }

    func testRootEnvelopeRejectsEveryPresentAgentIdAndIgnoresPayloadShapes() throws {
        for type in ["session.start", "session.resume", "session.shutdown"] {
            for value in ["child", "", NSNull(), 0, false, ["nested": "id"], ["id"]] as [Any] {
                var object = record(type, at: 60)
                object["agentId"] = value
                XCTAssertTrue(lifecycle([object]).isEmpty, "\(type) must reject any present top-level agentId")
            }
        }
        var root = record("session.resume", at: 60)
        root["data"] = ["agentId": "nested-only", "type": "session.shutdown", "timestamp": "invalid"]
        XCTAssertEqual(lifecycle([root]).latestOpeningAt, now.addingTimeInterval(60))
        root["data"] = NSNull()
        XCTAssertEqual(lifecycle([root]).latestOpeningAt, now.addingTimeInterval(60),
                       "Root lifecycle evidence must not depend on data")
        XCTAssertTrue(lifecycle([event("assistant.usage", ["type": "session.resume"])]).isEmpty)

        let evidence = lifecycle([
            record("session.shutdown"), record("session.resume", at: 60),
            record("session.start", at: 30), record("session.shutdown", at: -60)
        ])
        let reversed = lifecycle([
            record("session.shutdown", at: -60), record("session.start", at: 30),
            record("session.resume", at: 60), record("session.shutdown"),
            record("session.resume", at: 60)
        ])
        XCTAssertEqual(evidence, reversed)
        var merged = evidence
        merged.merge(reversed)
        merged.merge(evidence)
        XCTAssertEqual(merged, evidence, "Duplicate/reversed slices must be idempotent")

        for invalid in [nil, NSNull(), "not-a-date", 123, "2026-11-12T12:00:00Z"] as [Any?] {
            var opening: [String: Any] = ["type": "session.resume"]
            opening["timestamp"] = invalid
            XCTAssertTrue(lifecycle([opening]).isEmpty)
            opening["type"] = "session.shutdown"
            let shutdown = lifecycle([opening])
            XCTAssertTrue(shutdown.shutdownObserved && shutdown.shutdownUncertain)
            XCTAssertNil(shutdown.latestShutdownAt)
        }
        XCTAssertEqual(lifecycle([record("session.resume", at: 86_400)]).latestOpeningAt,
                       now.addingTimeInterval(86_400), "Exactly one day is still valid")
        XCTAssertTrue(lifecycle([record("session.resume", at: 86_401)]).isEmpty)
    }

    func testCollectorCountRequiresExplicitStrictlyLaterRootOpeningNotUsageOrChildren() throws {
        var childResume = record("session.resume", at: 60)
        childResume["agentId"] = "SYNTHETIC_CHILD"
        var childShutdown = record("session.shutdown", at: 120)
        childShutdown["agentId"] = NSNull()
        let cases: [(String, [[String: Any]], Bool)] = [
            ("reopened-a", [record("session.shutdown"), record("session.resume", at: 60)], true),
            ("reopened-b", [record("session.shutdown"), record("session.start", at: 60)], true),
            ("closed", [record("session.shutdown"), record("session.resume", at: 60),
                        record("session.shutdown", at: 120)], false),
            ("tie", [record("session.shutdown"), record("session.resume")], false),
            ("usage-only", [record("session.shutdown"), record("assistant.usage", at: 60)], false),
            ("child-only", [record("session.shutdown"), childResume,
                           event("subagent.started", ["toolCallId": "SYNTHETIC_CHILD_CALL"])], false),
            ("invalid-opening", [record("session.shutdown"), event("session.resume", timestamp: nil)], false),
            ("future-opening", [record("session.shutdown"), record("session.resume", at: 86_401)], false),
            ("undated-close", [event("session.shutdown", timestamp: nil), record("session.shutdown"),
                               record("session.resume", at: 60)], false),
            ("future-close", [record("session.shutdown", at: 86_401),
                              record("session.resume", at: 60)], false),
            ("accounted-child-close", [record("session.shutdown"), record("session.resume", at: 60),
                                      childShutdown], false)
        ]
        for reverse in [false, true] {
            let home = try SyntheticHome()
            for (key, records, _) in cases {
                let values = reverse ? Array(records.reversed()) + records : records
                try home.events(key, values)
            }
            try home.events("never-closed", [record("assistant.usage")])
            try home.events("empty", [])
            let pass = drain(home.collector(), at: now)
            for (key, _, reopened) in cases {
                let value = try session(pass, key: key)
                XCTAssertEqual(value.mainLifecycle.reconstruction, .complete, key)
                XCTAssertEqual(value.mainStatus == .reopenedNoShutdownSinceOpening, reopened, key)
                XCTAssertEqual(value.mainStatus.countsAsMainSessionWithoutShutdown, reopened, key)
            }
            XCTAssertEqual(pass.snapshot.mainSessionsWithoutShutdownSinceLatestOpening, 3)
            XCTAssertEqual(pass.snapshot.reopenedMainSessions, 2)
            XCTAssertEqual(pass.snapshot.mainSessionsWithoutObservedShutdown, 1)
            XCTAssertEqual(try session(pass, key: "empty").mainStatus, .notObserved)
        }
    }

    func testOversizeClassificationUsesOnlyBoundedPrefixAndNeverGuessesUnknownRecord() throws {
        let payload = String(repeating: "x", count: 6_000)
        let cases: [(String, Bool)] = [
            (#"{"type":"binary_asset","data":""# + payload + "\"}\n", false),
            (#" { "type" : "assistant.usage", "data":""# + payload + "\"}\n", false),
            (#"{"type":"session.shutdown","data":""# + payload + "\"}\n", true),
            (#"{"data":""# + payload + #"","type":"binary_asset"}"# + "\n", true),
            (#"{"type":"binary\u005fasset","data":""# + payload + "\"}\n", true),
            (String(repeating: " ", count: 256) + #"{"type":"binary_asset","data":""# + payload + "\"}\n", true)
        ]
        for (index, item) in cases.enumerated() {
            let (line, uncertain) = item
            let home = try SyntheticHome()
            var bytes = try jsonLines([record("session.shutdown"), record("session.resume", at: 60)])
            bytes.append(Data(line.utf8))
            try home.write(".copilot/session-state/session-a/events.jsonl", bytes)
            let collector = home.collector(settings: settings, persistent: true)
            let pass = drain(collector, at: now)
            let value = try session(pass)
            XCTAssertEqual(value.mainLifecycle.shutdownTimestampUncertain, uncertain, "prefix case \(index)")
            XCTAssertEqual(value.mainStatus == .reopenedNoShutdownSinceOpening, !uncertain, "prefix case \(index)")
            XCTAssertEqual(try coverage(pass.snapshot, .sessionEvents).counters.oversize, 1)
            let restarted = home.collector(settings: settings, persistent: true).runPass(now: now)
            XCTAssertEqual(try session(restarted).mainLifecycle, value.mainLifecycle)
        }

        // Verify the production reader's callback, including chunk boundaries,
        // exact cap and a persisted mid-oversize continuation.
        let home = try SyntheticHome()
        let text = String(repeating: "a", count: 512) + "\n" + cases[0].0 + "ok\n"
        let source = try home.write("bounded-lines.jsonl", text)
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        var prefixes: [Data] = []
        var records: [Data] = []
        let first = BoundedLineReader.read(
            fd: handle.fileDescriptor, from: 0, fileSize: Int64(text.utf8.count),
            inOversizeRecord: false, maxRecordBytes: 512, byteBudget: 1_100, chunkBytes: 17,
            onOversizeRecord: { prefixes.append($0) }, onRecord: { records.append($0) }
        )
        XCTAssertTrue(first.inOversizeRecord)
        XCTAssertEqual(prefixes, [Data(cases[0].0.utf8.prefix(256))])
        let second = BoundedLineReader.read(
            fd: handle.fileDescriptor, from: first.committedOffset, fileSize: Int64(text.utf8.count),
            inOversizeRecord: first.inOversizeRecord, maxRecordBytes: 512, byteBudget: 10_000, chunkBytes: 17,
            onOversizeRecord: { prefixes.append($0) }, onRecord: { records.append($0) }
        )
        XCTAssertFalse(second.inOversizeRecord)
        XCTAssertEqual(prefixes.count, 1, "Continuing an oversize skip must not classify an interior fragment")
        XCTAssertEqual(records, [Data(String(repeating: "a", count: 512).utf8), Data("ok".utf8)])
        XCTAssertEqual(first.oversizeRecords + second.oversizeRecords, 1)
    }

    func testV6MigrationPreservesEveryExistingAccountingBillingAndCursorRow() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            record("session.shutdown"), record("session.resume", at: 60),
            event("subagent.started", ["toolCallId": "SYNTHETIC_MIGRATION_CALL", "agentName": "tester"]),
            event("subagent.completed", ["toolCallId": "SYNTHETIC_MIGRATION_CALL", "totalTokens": 19]),
            event("assistant.usage", ["inputTokens": 23, "outputTokens": 7]),
            usageRecord([
                "apiCallId": "SYNTHETIC_MIGRATION_API", "inputTokens": 10, "outputTokens": 2,
                "aiCreditsStatus": "complete", "copilotUsage": ["totalNanoAiu": 1_000_000_000]
            ])
        ])
        try home.otel("migration", [chatSpan("SYNTHETIC_MIGRATION_SPAN", session: "session-a")])
        do { _ = drain(home.collector(persistent: true), at: now.addingTimeInterval(120)) }
        try downgradeToV6(home)
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        var tables: [String] = []
        try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name != 'meta' ORDER BY name")
            .query { tables.append($0.text(0)) }
        let before = try rows(db, tables: tables)
        XCTAssertFalse(try rows(db, tables: ["record_usage"])["record_usage"]!.isEmpty)
        let upgraded = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertEqual(try rows(upgraded.db, tables: tables, excludingInvocationColumns: [
            "start_metadata_observed", "start_record_model", "start_selection_origin"
        ]), before)
        let marker = try XCTUnwrap(upgraded.lifecycleBackfills()["session-a/events.jsonl"])
        let cursor = try XCTUnwrap(upgraded.loadCursors()[syntheticCursorKey])
        XCTAssertEqual(marker.boundary, cursor.offset)
        XCTAssertEqual(marker.identity, cursor.identity)
        XCTAssertEqual(marker.generation, cursor.generation)
        XCTAssertEqual(marker.headDigest, cursor.headDigest)
        XCTAssertEqual(marker.tailDigest, cursor.tailDigest)
        XCTAssertEqual(marker.progress, 0)
        XCTAssertEqual(try upgraded.lifecycleBackfills().count, 1, "Only session-event cursors are checkpointed")
        let pending = try XCTUnwrap(upgraded.sessionLifecycles()["session-a"])
        XCTAssertTrue(pending.incomplete && pending.backfillPending && pending.evidence.isEmpty)
        let reopened = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertEqual(try reopened.lifecycleBackfills()["session-a/events.jsonl"], marker,
                       "Opening an already migrated store must not reseed progress")
    }

    func testFullPrefixBackfillIsBoundedDurableAndDoesNotReplayAnyAccounting() throws {
        let fixture = try upgradedFixture(paddingRecords: 240)
        let home = fixture.home
        let store = fixture.store
        let marker = try XCTUnwrap(store.lifecycleBackfills()["session-a/events.jsonl"])
        XCTAssertGreaterThan(marker.boundary, 2 * Int64(settings.maxBytesPerPass))
        let cursor = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
        let tables = ["sessions", "session_models", "invocations", "usage_hourly", "session_summaries"]
            + AggregateStore.tokenTableNames.filter { $0 != "usage_cursors" } + AggregateStore.followUpTableNames
        let before = try rows(store.db, tables: tables)
        let laneCursors = try store.loadUsageLaneCursors()
        let sourceBefore = try Data(contentsOf: fixture.source)
        var progress: Int64 = 0
        var completed = false
        for passNumber in 0..<10 {
            // A new collector/store each pass proves committed progress survives restart.
            let collector = home.collector(settings: settings, persistent: true)
            let pass = collector.runPass(now: now.addingTimeInterval(120 + Double(passNumber)))
            let value = try session(pass)
            XCTAssertEqual(try store.loadCursors()[syntheticCursorKey], cursor)
            XCTAssertEqual(try store.loadUsageLaneCursors(), laneCursors)
            XCTAssertEqual(try rows(store.db, tables: tables), before)
            if let next = try store.lifecycleBackfills()[marker.relativePath] {
                XCTAssertGreaterThan(next.progress, progress)
                XCTAssertLessThanOrEqual(next.progress - progress,
                                         Int64(settings.maxBytesPerPass + settings.maxRecordBytes + 1))
                XCTAssertEqual(value.mainLifecycle.reconstruction, .pending)
                XCTAssertFalse(value.mainStatus.countsAsMainSessionWithoutShutdown)
                XCTAssertEqual(pass.snapshot.reopenedMainSessions, 0)
                XCTAssertTrue(pass.moreWorkPending)
                progress = next.progress
            } else {
                XCTAssertGreaterThan(passNumber, 0, "Entire history must not be swept in one unbounded pass")
                XCTAssertEqual(value.mainLifecycle.reconstruction, .complete)
                XCTAssertEqual(value.mainLifecycle.latestShutdownAt, now)
                XCTAssertEqual(value.mainLifecycle.latestOpeningAt, now.addingTimeInterval(60),
                               "Opening well outside any fixed tail window must be reconstructed")
                XCTAssertEqual(value.mainStatus, .reopenedNoShutdownSinceOpening)
                XCTAssertEqual(pass.snapshot.reopenedMainSessions, 1)
                XCTAssertFalse(pass.moreWorkPending)
                XCTAssertFalse(collector.runPass(now: now.addingTimeInterval(150)).committedNewData)
                completed = true
                break
            }
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(try Data(contentsOf: fixture.source), sourceBefore)
    }

    func testBackfillUsesOnlyBytesLeftAfterNormalIngestion() throws {
        let fixture = try upgradedFixture(paddingRecords: 120)
        let marker = try XCTUnwrap(fixture.store.lifecycleBackfills()["session-a/events.jsonl"])
        try fixture.home.otel("busy-normal-lane", (0..<120).map { _ in
            ["syntheticPadding": String(repeating: "x", count: 3_000)]
        })
        let collector = fixture.home.collector(settings: settings, persistent: true)
        let busy = collector.runPass(now: now)
        XCTAssertEqual(try fixture.store.lifecycleBackfills()[marker.relativePath], marker,
                       "No lifecycle replay is allowed after normal ingestion exhausts the shared budget")
        XCTAssertEqual(try session(busy).mainLifecycle.reconstruction, .pending)
        XCTAssertTrue(busy.moreWorkPending)
        let finished = drain(collector, at: now)
        XCTAssertEqual(try session(finished).mainStatus, .reopenedNoShutdownSinceOpening)
        XCTAssertTrue(try fixture.store.lifecycleBackfills().isEmpty)
    }

    func testBackfillMatchesNormalParsingForEscapedLifecycleType() throws {
        let home = try SyntheticHome()
        // JSON permits escapes in a type string. The normal adapter sees an
        // undated shutdown, which must remain blocking after v6 reconstruction.
        var bytes = Data(#"{"type":"session.shut\u0064own","data":{}}"#.utf8)
        bytes.append(0x0A)
        bytes.append(try jsonLines([record("session.shutdown"), record("session.resume", at: 60)]))
        try home.write(".copilot/session-state/session-a/events.jsonl", bytes)
        let fresh = drain(home.collector(persistent: true), at: now)
        XCTAssertTrue(try session(fresh).mainLifecycle.shutdownTimestampUncertain)
        XCTAssertFalse(try session(fresh).mainStatus.countsAsMainSessionWithoutShutdown)
        try downgradeToV6(home)
        let reconstructed = drain(home.collector(settings: settings, persistent: true), at: now)
        XCTAssertEqual(try session(reconstructed).mainLifecycle, try session(fresh).mainLifecycle,
                       "Valid escaped JSON must have identical lifecycle meaning on both ingestion paths")
        XCTAssertFalse(try session(reconstructed).mainStatus.countsAsMainSessionWithoutShutdown)
    }

    func testBackfillMatchesNormalParsingForUTF16AndUTF32Shutdowns() throws {
        // The production JSON parser accepts these encodings too. Each
        // newline-delimited record contains an undated root shutdown; the
        // lifecycle byte prefilter must not silently discard its NUL bytes.
        let json = #"{"type":"session.shutdown","data":{}}"#
        let encodings: [(String, String.Encoding)] = [
            ("UTF16LE", .utf16LittleEndian), ("UTF16BE", .utf16BigEndian),
            ("UTF32LE", .utf32LittleEndian), ("UTF32BE", .utf32BigEndian)
        ]
        for (name, encoding) in encodings {
            let home = try SyntheticHome()
            var bytes = try XCTUnwrap(json.data(using: encoding))
            bytes.append(0x0A)
            bytes.append(try jsonLines([record("session.shutdown"), record("session.resume", at: 60)]))
            try home.write(".copilot/session-state/session-a/events.jsonl", bytes)
            let fresh = drain(home.collector(persistent: true), at: now)
            let baseline = try session(fresh)
            XCTAssertEqual(try coverage(fresh.snapshot, .sessionEvents).counters.malformed, 0, name)
            XCTAssertTrue(baseline.mainLifecycle.shutdownTimestampUncertain, name)
            XCTAssertFalse(baseline.mainStatus.countsAsMainSessionWithoutShutdown, name)
            try downgradeToV6(home)
            let reconstructed = drain(home.collector(settings: settings, persistent: true), at: now)
            XCTAssertEqual(try session(reconstructed).mainLifecycle, baseline.mainLifecycle, name)
            XCTAssertFalse(try session(reconstructed).mainStatus.countsAsMainSessionWithoutShutdown, name)
        }
    }

    func testBackfillEvidenceProgressAndCompletionRollbackTogetherAndRejectStaleSlice() throws {
        let fixture = try upgradedFixture()
        let store = fixture.store
        let marker = try XCTUnwrap(store.lifecycleBackfills()["session-a/events.jsonl"])
        let initial = try store.sessionLifecycles()
        let evidence = lifecycle([record("session.shutdown"), record("session.resume", at: 60)])
        try store.db.execute("""
        CREATE TRIGGER synthetic_checkpoint_failure BEFORE UPDATE ON lifecycle_backfill
        BEGIN SELECT RAISE(ABORT, 'synthetic lifecycle checkpoint failure'); END;
        """)
        XCTAssertThrowsError(try store.commitLifecycleBackfill(
            evidence: evidence, marker: marker, progress: 10, inOversizeRecord: false, finished: false, at: now
        ))
        XCTAssertEqual(try store.lifecycleBackfills()[marker.relativePath], marker)
        XCTAssertEqual(try store.sessionLifecycles(), initial)
        try store.db.execute("DROP TRIGGER synthetic_checkpoint_failure")
        try store.commitLifecycleBackfill(
            evidence: evidence, marker: marker, progress: 10, inOversizeRecord: false, finished: false, at: now
        )
        let current = try XCTUnwrap(store.lifecycleBackfills()[marker.relativePath])
        let committed = try store.sessionLifecycles()
        XCTAssertTrue(try XCTUnwrap(committed["session-a"]).incomplete)
        XCTAssertThrowsError(try store.commitLifecycleBackfill(
            evidence: lifecycle([event("session.shutdown", timestamp: nil)]),
            marker: marker, progress: 20, inOversizeRecord: false, finished: false, at: now
        ))
        XCTAssertEqual(try store.sessionLifecycles(), committed, "Stale slice must not leak uncertain evidence")
        try store.db.execute("""
        CREATE TRIGGER synthetic_completion_failure BEFORE DELETE ON lifecycle_backfill
        BEGIN SELECT RAISE(ABORT, 'synthetic lifecycle completion failure'); END;
        """)
        XCTAssertThrowsError(try store.commitLifecycleBackfill(
            evidence: lifecycle([record("session.shutdown", at: 120)]),
            marker: current, progress: marker.boundary, inOversizeRecord: false, finished: true, at: now
        ))
        XCTAssertEqual(try store.lifecycleBackfills()[marker.relativePath], current)
        XCTAssertEqual(try store.sessionLifecycles(), committed)
        try store.db.execute("DROP TRIGGER synthetic_completion_failure")
        try store.commitLifecycleBackfill(
            evidence: evidence, marker: current, progress: marker.boundary,
            inOversizeRecord: false, finished: true, at: now
        )
        XCTAssertTrue(try store.lifecycleBackfills().isEmpty)
        XCTAssertFalse(try XCTUnwrap(store.sessionLifecycles()["session-a"]).incomplete)
    }

    func testNormalFromStartCommitClearsCheckpointAtomicallyWithEvidenceAccountingAndCursor() throws {
        let fixture = try upgradedFixture()
        let store = fixture.store
        let beforeLifecycle = try store.sessionLifecycles()
        let beforeMarkers = try store.lifecycleBackfills()
        let beforeCursors = try store.loadCursors()
        let beforeRows = try rows(store.db, tables: ["sessions"])
        var delta = IngestDelta()
        delta.lifecycle["session-a"] = lifecycle([record("session.resume", at: 180)])
        var session = SessionDelta()
        session.observe(at: now.addingTimeInterval(180))
        delta.sessions["session-a"] = session
        var cursor = try XCTUnwrap(beforeCursors[syntheticCursorKey])
        cursor.generation += 1
        try store.db.execute("""
        CREATE TRIGGER synthetic_cursor_failure BEFORE INSERT ON cursors
        BEGIN SELECT RAISE(ABORT, 'synthetic lifecycle normal commit failure'); END;
        """)
        XCTAssertThrowsError(try store.commit(
            delta: delta, cursor: cursor, key: syntheticCursorKey, at: now,
            lifecycleReadFromStartSessionKey: "session-a"
        ))
        XCTAssertEqual(try store.sessionLifecycles(), beforeLifecycle)
        XCTAssertEqual(try store.lifecycleBackfills(), beforeMarkers)
        XCTAssertEqual(try store.loadCursors(), beforeCursors)
        XCTAssertEqual(try rows(store.db, tables: ["sessions"]), beforeRows)
        try store.db.execute("DROP TRIGGER synthetic_cursor_failure")
        try store.commit(delta: delta, cursor: cursor, key: syntheticCursorKey, at: now,
                         lifecycleReadFromStartSessionKey: "session-a")
        XCTAssertTrue(try store.lifecycleBackfills().isEmpty)
        let after = try XCTUnwrap(store.sessionLifecycles()["session-a"])
        XCTAssertFalse(after.incomplete)
        XCTAssertEqual(after.evidence.latestOpeningAt, now.addingTimeInterval(180))
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.generation, cursor.generation)
    }

    func testDigestIdentityAndTruncationGuardsAbandonWithoutClaimingComplete() throws {
        for corruption in ["identity", "truncation", "head", "tail"] {
            let fixture = try upgradedFixture()
            let store = fixture.store
            // Keep the normal cursor/source intact and corrupt only the captured
            // upgrade guard. This isolates backfill validation from normal-lane resets.
            switch corruption {
            case "identity": try store.db.execute("UPDATE lifecycle_backfill SET inode = inode + 1")
            case "truncation": try store.db.execute("UPDATE lifecycle_backfill SET boundary = boundary + 1")
            case "head": try store.db.execute("UPDATE lifecycle_backfill SET head_digest = 'synthetic-mismatch'")
            default: try store.db.execute("UPDATE lifecycle_backfill SET tail_digest = 'synthetic-mismatch'")
            }
            let before = try store.loadCursors()
            let pass = fixture.home.collector(settings: settings, persistent: true).runPass(now: now)
            XCTAssertTrue(try store.lifecycleBackfills().isEmpty, corruption)
            XCTAssertEqual(try session(pass).mainLifecycle.reconstruction, .unavailable, corruption)
            XCTAssertFalse(try session(pass).mainStatus.countsAsMainSessionWithoutShutdown, corruption)
            XCTAssertEqual(try store.loadCursors(), before)
            XCTAssertFalse(pass.moreWorkPending, "Abandoned checkpoints must not busy-loop")
        }
    }

    func testMissingSourceNeedsCompleteListingAndFromStartRereadClearsUnavailable() throws {
        let fixture = try upgradedFixture()
        let home = fixture.home
        let store = fixture.store
        let marker = try XCTUnwrap(store.lifecycleBackfills()["session-a/events.jsonl"])
        let parked = home.path("parked-lifecycle-events.jsonl")
        try FileManager.default.moveItem(at: fixture.source, to: parked)
        let root = try home.roots.open(.sessionEvents).get()
        let noiseCount = MonitorSettings.maxSessionDirectories * 2 + 1
        for index in 0..<noiseCount {
            let fd = openat(root.raw, "ignored-lifecycle-\(index)", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            close(fd)
        }
        let collector = home.collector(settings: settings, persistent: true)
        let limited = collector.runPass(now: now)
        XCTAssertTrue(try coverage(limited.snapshot, .sessionEvents).enumerationTruncated)
        XCTAssertEqual(try store.lifecycleBackfills()[marker.relativePath], marker)
        XCTAssertEqual(try session(limited).mainLifecycle.reconstruction, .pending)
        for index in 0..<noiseCount {
            XCTAssertEqual(unlinkat(root.raw, "ignored-lifecycle-\(index)", 0), 0)
        }
        let missing = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertFalse(try coverage(missing.snapshot, .sessionEvents).enumerationTruncated)
        XCTAssertTrue(try store.lifecycleBackfills().isEmpty)
        XCTAssertEqual(try session(missing).mainLifecycle.reconstruction, .unavailable)
        XCTAssertFalse(try session(missing).mainStatus.countsAsMainSessionWithoutShutdown)
        // Actual replacement/truncation forces the normal lane to read from 0.
        try home.events("session-a", [record("session.shutdown"), record("session.resume", at: 180)])
        let reread = drain(collector, at: now.addingTimeInterval(180))
        XCTAssertEqual(try session(reread).mainLifecycle.reconstruction, .complete)
        XCTAssertEqual(try session(reread).mainStatus, .reopenedNoShutdownSinceOpening)
        XCTAssertGreaterThan(try XCTUnwrap(store.loadCursors()[syntheticCursorKey]).generation, marker.generation)
    }

    /// Reproduce the retention/reinsert path through the real Collector:
    /// an undated shutdown is near the end of an old, already consumed
    /// prefix, beyond the first several bounded reconstruction slices.
    private func prunedPendingPrefixWithNewOpening() throws -> (
        home: SyntheticHome, source: URL, store: AggregateStore, collector: Collector, appended: PassResult
    ) {
        let home = try SyntheticHome()
        let staleDate = now.addingTimeInterval(-200 * 86_400)
        let staleTimestamp = ISO8601DateFormatter().string(from: staleDate)
        let padding = event(
            "synthetic.padding", ["padding": String(repeating: "x", count: 3_000)],
            timestamp: staleTimestamp
        )
        let objects = [event("session.shutdown", timestamp: staleTimestamp)]
            + Array(repeating: padding, count: 360)
            + [event("session.shutdown", timestamp: nil)]
        let source = try home.events("session-a", objects)
        do {
            let seed = drain(home.collector(persistent: true), at: staleDate.addingTimeInterval(120))
            XCTAssertTrue(try session(seed).mainLifecycle.shutdownTimestampUncertain)
        }
        try downgradeToV6(home)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let originalCursor = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
        let collector = home.collector(settings: settings, persistent: true)
        let first = collector.runPass(now: staleDate.addingTimeInterval(120))
        XCTAssertEqual(try session(first).mainLifecycle.reconstruction, .pending)
        let checkpoint = try XCTUnwrap(store.lifecycleBackfills()["session-a/events.jsonl"])
        XCTAssertGreaterThan(checkpoint.progress, 0)
        XCTAssertGreaterThan(checkpoint.boundary, 4 * Int64(settings.maxBytesPerPass))
        let partial = try XCTUnwrap(store.sessionLifecycles()["session-a"])
        XCTAssertEqual(partial.evidence.latestShutdownAt, staleDate)
        XCTAssertFalse(partial.evidence.shutdownUncertain, "The undated shutdown has not yet been swept")

        try store.prune(retentionDays: 180, now: now, cursorKinds: [])
        XCTAssertTrue(try store.sessions().isEmpty, "The stale accounting session really must be pruned")
        XCTAssertEqual(try store.lifecycleBackfills()[checkpoint.relativePath], checkpoint)
        XCTAssertEqual(try store.sessionLifecycles()["session-a"], partial,
                       "A retained checkpoint must retain its incomplete flag and partial evidence")
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey], originalCursor)

        try home.append(source, jsonLines([
            record("session.shutdown", at: -60), record("session.resume")
        ]))
        let appended = collector.runPass(now: now.addingTimeInterval(1))
        let value = try session(appended)
        let pending = try XCTUnwrap(store.lifecycleBackfills()[checkpoint.relativePath])
        XCTAssertEqual(pending.boundary, checkpoint.boundary, "Append must not move the captured upgrade boundary")
        XCTAssertGreaterThan(pending.progress, checkpoint.progress)
        XCTAssertLessThan(pending.progress, pending.boundary)
        XCTAssertEqual(value.records, 2, "Only appended records may recreate the accounting session")
        XCTAssertEqual(value.shutdownRecords, 1)
        XCTAssertEqual(value.mainLifecycle.latestShutdownAt, now.addingTimeInterval(-60))
        XCTAssertEqual(value.mainLifecycle.latestOpeningAt, now)
        XCTAssertFalse(value.mainLifecycle.shutdownTimestampUncertain,
                       "Pending reconstruction, not an already recovered uncertain shutdown, must block reopening")
        XCTAssertEqual(value.mainLifecycle.reconstruction, .pending)
        XCTAssertTrue(try XCTUnwrap(store.sessionLifecycles()["session-a"]).incomplete)
        XCTAssertNotEqual(value.mainStatus, .reopenedNoShutdownSinceOpening)
        XCTAssertEqual(appended.snapshot.reopenedMainSessions, 0)
        XCTAssertEqual(appended.snapshot.mainSessionsWithoutShutdownSinceLatestOpening, 0)
        let appendedCursor = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
        XCTAssertEqual(appendedCursor.generation, originalCursor.generation)
        XCTAssertGreaterThan(appendedCursor.offset, checkpoint.boundary)
        return (home, source, store, collector, appended)
    }

    func testPendingPrefixPruneAppendRemainsExcludedThroughFullSweep() throws {
        let fixture = try prunedPendingPrefixWithNewOpening()
        // A persisted row from the older buggy build may already have a
        // false flag. Pending checkpoint precedence must still be safe while
        // a filler-only slice contributes no new lifecycle evidence.
        try fixture.store.db.execute("UPDATE session_lifecycle SET incomplete = 0 WHERE session_key = 'session-a'")
        let stillPending = fixture.collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertFalse(try fixture.store.lifecycleBackfills().isEmpty)
        XCTAssertFalse(try XCTUnwrap(fixture.store.sessionLifecycles()["session-a"]).incomplete)
        XCTAssertEqual(try session(stillPending).mainLifecycle.reconstruction, .pending)
        XCTAssertEqual(stillPending.snapshot.reopenedMainSessions, 0)
        XCTAssertFalse(try session(stillPending).mainStatus.countsAsMainSessionWithoutShutdown)

        let completed = drain(fixture.collector, at: now.addingTimeInterval(120))
        let value = try session(completed)
        XCTAssertTrue(try fixture.store.lifecycleBackfills().isEmpty)
        XCTAssertEqual(value.mainLifecycle.reconstruction, .complete)
        XCTAssertTrue(value.mainLifecycle.shutdownTimestampUncertain,
                      "The complete old prefix must finally recover its undated shutdown")
        XCTAssertEqual(value.mainLifecycle.latestOpeningAt, now)
        XCTAssertFalse(value.mainStatus.countsAsMainSessionWithoutShutdown)
        XCTAssertEqual(completed.snapshot.reopenedMainSessions, 0)
        XCTAssertEqual(completed.snapshot.mainSessionsWithoutShutdownSinceLatestOpening, 0)
        XCTAssertEqual(value.records, 2, "Lifecycle reconstruction must not replay old accounting")
        let restarted = fixture.home.collector(settings: settings, persistent: true)
            .runPass(now: now.addingTimeInterval(121))
        XCTAssertEqual(try session(restarted).mainLifecycle, value.mainLifecycle)
        XCTAssertFalse(restarted.committedNewData)
    }

    func testPendingPrefixAbandonAfterPruneAppendIsUnavailableNotComplete() throws {
        let fixture = try prunedPendingPrefixWithNewOpening()
        let cursor = try XCTUnwrap(fixture.store.loadCursors()[syntheticCursorKey])
        // Corrupt the captured old-prefix digest only; the normal cursor and
        // source remain unchanged, so there is no from-offset-0 reread.
        try fixture.store.db.execute("UPDATE lifecycle_backfill SET head_digest = 'synthetic-old-prefix-mismatch'")
        let abandoned = fixture.collector.runPass(now: now.addingTimeInterval(2))
        let value = try session(abandoned)
        XCTAssertTrue(try fixture.store.lifecycleBackfills().isEmpty)
        let stored = try XCTUnwrap(fixture.store.sessionLifecycles()["session-a"])
        XCTAssertTrue(stored.incomplete)
        XCTAssertFalse(stored.backfillPending)
        XCTAssertEqual(value.mainLifecycle.reconstruction, .unavailable)
        XCTAssertEqual(value.mainLifecycle.latestOpeningAt, now)
        XCTAssertFalse(value.mainLifecycle.shutdownTimestampUncertain,
                       "The unread undated shutdown must not be invented; unavailability is the blocker")
        XCTAssertFalse(value.mainStatus.countsAsMainSessionWithoutShutdown)
        XCTAssertEqual(abandoned.snapshot.reopenedMainSessions, 0)
        XCTAssertEqual(abandoned.snapshot.mainSessionsWithoutShutdownSinceLatestOpening, 0)
        XCTAssertEqual(value.records, 2)
        XCTAssertEqual(try fixture.store.loadCursors()[syntheticCursorKey], cursor)
        XCTAssertFalse(abandoned.committedNewData, "Abandonment alone is bookkeeping")
        XCTAssertFalse(abandoned.moreWorkPending)
        let restarted = fixture.home.collector(settings: settings, persistent: true)
            .runPass(now: now.addingTimeInterval(120))
        XCTAssertEqual(try session(restarted).mainLifecycle, value.mainLifecycle)
        XCTAssertEqual(restarted.snapshot.reopenedMainSessions, 0)
    }

    func testMissingLifecycleRowAbandonAndPrunedCursorCleanupAreAtomic() throws {
        for pruneCursor in [false, true] {
            let fixture = try upgradedFixture()
            let store = fixture.store
            let markers = try store.lifecycleBackfills()
            let cursors = try store.loadCursors()
            let sourceBytes = try Data(contentsOf: fixture.source)
            try store.db.execute("DELETE FROM session_lifecycle")
            XCTAssertTrue(try store.sessionLifecycles().isEmpty)
            let removeCheckpoint: () throws -> Void = {
                if pruneCursor {
                    try store.prune(retentionDays: 180, now: self.now.addingTimeInterval(200 * 86_400))
                } else {
                    try store.abandonLifecycleBackfill(relativePath: "session-a/events.jsonl", at: self.now)
                }
            }
            try store.db.execute("""
            CREATE TRIGGER synthetic_abandon_failure BEFORE DELETE ON lifecycle_backfill
            BEGIN SELECT RAISE(ABORT, 'synthetic incomplete-row/checkpoint atomicity failure'); END;
            """)
            XCTAssertThrowsError(try removeCheckpoint())
            XCTAssertTrue(try store.sessionLifecycles().isEmpty,
                          "A failed checkpoint deletion must roll back the preceding incomplete-row recreation")
            XCTAssertEqual(try store.lifecycleBackfills(), markers)
            XCTAssertEqual(try store.loadCursors(), cursors, "Failed retention must roll back cursor deletion too")
            try store.db.execute("DROP TRIGGER synthetic_abandon_failure")
            try removeCheckpoint()
            XCTAssertTrue(try store.lifecycleBackfills().isEmpty)
            let recreated = try XCTUnwrap(store.sessionLifecycles()["session-a"])
            XCTAssertTrue(recreated.incomplete)
            XCTAssertFalse(recreated.backfillPending)
            XCTAssertTrue(recreated.evidence.isEmpty)
            try store.db.transaction {
                try store.applyLifecycle(
                    ["session-a": lifecycle([record("session.shutdown", at: -60), record("session.resume")])],
                    now: now
                )
            }
            let laterEvidence = try XCTUnwrap(store.sessionLifecycles()["session-a"])
            XCTAssertTrue(laterEvidence.incomplete, "Later evidence alone must not clear abandoned reconstruction")
            XCTAssertEqual(laterEvidence.evidence.latestOpeningAt, now)
            XCTAssertEqual(try Data(contentsOf: fixture.source), sourceBytes)
        }
    }

    func testResetAndRetentionRemoveLifecycleRowsAndCheckpointsWithoutTouchingSources() throws {
        let fixture = try upgradedFixture()
        let store = fixture.store
        let bytes = try Data(contentsOf: fixture.source)
        let pendingLifecycles = try store.sessionLifecycles()
        XCTAssertFalse(pendingLifecycles.isEmpty)
        let future = now.addingTimeInterval(200 * 86_400)
        try store.prune(retentionDays: 180, now: future, cursorKinds: [])
        XCTAssertEqual(try store.sessionLifecycles(), pendingLifecycles,
                       "Retention must preserve evidence for a checkpoint whose cursor kind was not listed")
        XCTAssertFalse(try store.lifecycleBackfills().isEmpty,
                       "Unlisted cursor kinds must keep their upgrade checkpoints")
        try store.prune(retentionDays: 180, now: future)
        XCTAssertTrue(try store.lifecycleBackfills().isEmpty)
        XCTAssertTrue(try store.loadCursors().isEmpty)
        let abandoned = try XCTUnwrap(store.sessionLifecycles()["session-a"])
        XCTAssertTrue(abandoned.incomplete)
        XCTAssertFalse(abandoned.backfillPending)
        let collector = fixture.home.collector(persistent: true)
        _ = drain(collector, at: now)
        XCTAssertFalse(try store.sessionLifecycles().isEmpty)
        XCTAssertTrue(collector.resetHistory())
        XCTAssertTrue(try store.sessionLifecycles().isEmpty)
        XCTAssertTrue(try store.lifecycleBackfills().isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.source), bytes)
    }
}
