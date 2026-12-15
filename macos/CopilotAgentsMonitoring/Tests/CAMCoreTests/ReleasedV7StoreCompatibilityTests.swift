import Foundation
import XCTest
@testable import CAMCore

final class ReleasedV7StoreCompatibilityTests: XCTestCase {
    /// Opt in because building historical CAMCore requires a local git object
    /// and a second compilation. The non-opt-in store tests still pin marker 7.
    func testReleasedV7AndNewCoreRoundTripOnReleasedAndNewDatabases() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CAM_V7_COMPATIBILITY"] == "1",
                          "Set CAM_V7_COMPATIBILITY=1 with the released commit available in local git")
        let build = try SyntheticHome(createRoots: false)
        let released = try compileReleasedCore(in: build)
        for startsOnReleasedCore in [true, false] {
            try exerciseRoundTrip(released, startsOnReleasedCore: startsOnReleasedCore)
        }
    }

    private func exerciseRoundTrip(_ released: URL, startsOnReleasedCore: Bool) throws {
        let home = try SyntheticHome()
        let path = home.storeURL.appendingPathComponent(AggregateStore.fileName)
        let now = home.now.addingTimeInterval(10)
        var start = event("subagent.started", [
            "toolCallId": "initial", "agentName": "initial", "model": "begin-model",
            "modelSelectionSource": "configured_required"
        ])
        start["agentId"] = "synthetic-agent"
        let recent = try home.events("session-a", [
            event("session.start", ["selectedModel": "parent-model"]),
            start,
            event("subagent.completed", [
                "toolCallId": "initial", "model": "initial-terminal", "totalTokens": 42
            ], timestamp: "2026-11-10T12:00:01Z"),
            event("tool.execution_start", [
                "toolName": "write_agent", "toolCallId": "resume", "arguments": ["agent_id": "synthetic-agent"]
            ], timestamp: "2026-11-10T12:00:05Z"),
            usageRecord([
                "apiCallId": "SYNTHETIC_ROUND_TRIP_BILL", "accounting": ["usageId": "SYNTHETIC_RT_RECEIPT"],
                "model": "gpt-5", "inputTokens": 10, "outputTokens": 2, "aiCreditsStatus": "complete",
                "copilotUsage": ["totalNanoAiu": 12_300_000_000 as Int64]
            ]),
            event("model.model_call_success", ["quotaSnapshots": ["chat": ["remainingPercentage": 65]]])
        ])
        try home.otel("released-compat", [chatSpan("compat-span", session: "session-a")])
        if startsOnReleasedCore {
            try runReleased(released, "scan", home: home, now: now)
        } else {
            XCTAssertEqual(home.collector(persistent: true).runPass(now: now).snapshot.store, .persistent)
        }

        let raw = try SQLiteDatabase(path: path.path)
        try assertVersion7(raw)
        var columns = Set<String>()
        try raw.prepare("SELECT name FROM pragma_table_info('invocations') WHERE name GLOB 'start_*'")
            .query { _ = columns.insert($0.text(0)) }
        XCTAssertEqual(columns, startsOnReleasedCore
                       ? Set<String>() : ["start_metadata_observed", "start_record_model", "start_selection_origin"])
        let seedImage = try legacyRows(raw)
        for rows in seedImage.values { XCTAssertFalse(rows.isEmpty) }
        let newStore = try AggregateStore(location: .directory(home.storeURL))
        try assertVersion7(newStore.db)
        XCTAssertEqual(try legacyRows(newStore.db), seedImage, "Adding columns cannot rewrite prior rows")
        try assertOrigin(newStore, "initial", observed: !startsOnReleasedCore, start: startsOnReleasedCore ? nil : "begin-model",
                         origin: startsOnReleasedCore ? nil : .configuredRequired, model: "initial-terminal")

        try home.append(recent, jsonLines([
            event("subagent.started", [
                "toolCallId": "new", "agentName": "new", "model": "auto",
                "modelSelectionSource": "explicit_override"
            ]),
            event("subagent.started", [
                "toolCallId": "missing-source", "agentName": "missing-source"
            ]),
            event("subagent.started", [
                "toolCallId": "unknown-source", "agentName": "unknown-source", "modelSelectionSource": "synthetic-future-source"
            ])
        ]))
        let staleTimestamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-40 * 86_400))
        try home.events("stale-session", [
            event("session.start", timestamp: staleTimestamp),
            event("subagent.started", [
                "toolCallId": "stale", "agentName": "stale", "model": "stale-model",
                "modelSelectionSource": "agent_definition_default"
            ], timestamp: staleTimestamp)
        ])
        let newPass = home.collector(persistent: true).runPass(now: now)
        XCTAssertEqual(newPass.snapshot.sessions.first { $0.key == "session-a" }?.records, 9)
        XCTAssertEqual(newPass.snapshot.sessions.first { $0.key == "session-a" }?.followUpActiveInvocations, 1)
        try assertOrigin(newStore, "new", observed: true, start: "auto", origin: .explicitOverride, model: "auto")
        try assertOrigin(newStore, "stale", observed: true, start: "stale-model",
                         origin: .agentDefinitionDefault, model: "stale-model")

        // Checkpoints are normally seeded by older layout migrations. Do it
        // explicitly on real cursors so both opens have nonempty state to keep.
        try newStore.db.transaction {
            try newStore.seedFollowUpBootstrap()
            try newStore.seedLifecycleBackfill(now: now)
            try newStore.seedBillingBackfill()
        }
        let markers = ["followup_bootstrap", "lifecycle_backfill", "billing_backfill"]
        let beforeOpen = try legacyRows(newStore.db, also: markers)
        for marker in markers { XCTAssertFalse(try XCTUnwrap(beforeOpen[marker]).isEmpty, marker) }
        try runReleased(released, "open", home: home, now: now)
        XCTAssertEqual(try legacyRows(newStore.db, also: markers), beforeOpen,
                       "The released initializer and SELECT must not reset or rewrite any rows")
        let reopenedWithoutScan = try AggregateStore(location: .directory(home.storeURL))
        try assertVersion7(reopenedWithoutScan.db)
        XCTAssertEqual(try legacyRows(reopenedWithoutScan.db, also: markers), beforeOpen)
        try assertOrigin(reopenedWithoutScan, "new", observed: true, start: "auto", origin: .explicitOverride, model: "auto")
        try assertOrigin(reopenedWithoutScan, "missing-source", observed: true, start: nil, origin: nil, model: nil)

        try home.append(recent, jsonLines([
            event("subagent.completed", [
                "toolCallId": "new", "model": "v7-terminal", "totalTokens": 77
            ], timestamp: "2026-11-10T12:00:08Z"),
            event("subagent.completed", [
                "toolCallId": "missing-source", "model": "v7-terminal"
            ], timestamp: "2026-11-10T12:00:08Z"),
            event("subagent.started", [
                "toolCallId": "v7-added", "agentName": "v7-added", "model": "v7-start",
                "modelSelectionSource": "configured_preference"
            ], timestamp: "2026-11-10T12:00:09Z")
        ]))
        try runReleased(released, "scan", home: home, now: now)
        try assertOrigin(newStore, "new", observed: true, start: "auto", origin: .explicitOverride, model: "v7-terminal")
        try assertOrigin(newStore, "missing-source", observed: true, start: nil, origin: nil, model: "v7-terminal")
        try assertOrigin(newStore, "unknown-source", observed: true, start: nil, origin: .unknown, model: nil)
        try assertOrigin(newStore, "v7-added", observed: false, start: nil, origin: nil, model: "v7-start")
        let cursor = try XCTUnwrap(newStore.loadCursors()[syntheticCursorKey])
        XCTAssertEqual(cursor.offset, Int64(try Data(contentsOf: recent).count))
        XCTAssertEqual(cursor.generationResets, 0)
        let adopted = home.collector(persistent: true)
        let atEOF = adopted.runPass(now: now)
        XCTAssertFalse(atEOF.committedNewData, "The new build must resume the cursor committed by released v7")
        XCTAssertEqual(atEOF.snapshot.store, .persistent)
        let session = try XCTUnwrap(atEOF.snapshot.sessions.first { $0.key == "session-a" })
        XCTAssertEqual(session.records, 12)
        XCTAssertEqual(session.followUpActiveInvocations, 1)
        let updated = try XCTUnwrap(session.invocations.first { $0.agentName == "new" })
        XCTAssertEqual(updated.state, .completed)
        XCTAssertEqual(updated.model, "v7-terminal")
        XCTAssertEqual(updated.selfReportedTotalTokens, 77)
        XCTAssertEqual(updated.startRecordModel, "auto")
        XCTAssertEqual(updated.startSelectionOrigin, .explicitOverride)
        XCTAssertTrue(updated.startMetadataObserved)
        let missing = try XCTUnwrap(session.invocations.first { $0.agentName == "missing-source" })
        XCTAssertEqual(missing.model, "v7-terminal")
        XCTAssertNil(missing.startRecordModel)
        XCTAssertNil(missing.startSelectionOrigin)
        XCTAssertTrue(missing.startMetadataObserved)
        let unknown = try XCTUnwrap(session.invocations.first { $0.agentName == "unknown-source" })
        XCTAssertEqual(unknown.startSelectionOrigin, .unknown)
        XCTAssertTrue(unknown.startMetadataObserved)
        let addedByV7 = try XCTUnwrap(session.invocations.first { $0.agentName == "v7-added" })
        XCTAssertNil(addedByV7.startSelectionOrigin)
        XCTAssertFalse(addedByV7.startMetadataObserved)
        let usage = adopted.tokenUsage(period: .total, now: now)
        XCTAssertEqual(usage.totals.calls, 1, "Do not replay billing or include the OTel span")
        XCTAssertEqual(usage.cost.billedUSD, 0.123, accuracy: 1e-12)
        XCTAssertEqual(usage.quotas.first { $0.category == "chat" }?.remainingPercentage, 65)
        XCTAssertEqual(try newStore.usageReceiptCount(), 1)

        // The released prune/reset statements operate on rows, not columns.
        try runReleased(released, "prune", home: home, now: now)
        let pruned = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertEqual(try pruned.sessions().map(\.key), ["session-a"])
        XCTAssertFalse(try pruned.invocations().contains { $0.agentName == "stale" })
        try assertOrigin(pruned, "new", observed: true, start: "auto", origin: .explicitOverride, model: "v7-terminal")
        XCTAssertEqual(try pruned.loadCursors()[syntheticCursorKey], cursor)
        let recentBytes = try Data(contentsOf: recent)
        try runReleased(released, "reset", home: home, now: now)
        let reset = try AggregateStore(location: .directory(home.storeURL))
        try assertVersion7(reset.db)
        XCTAssertTrue(try reset.invocations().isEmpty)
        XCTAssertTrue(try reset.loadCursors().isEmpty)
        XCTAssertTrue(try reset.latestQuotas().isEmpty)
        XCTAssertEqual(try Data(contentsOf: recent), recentBytes)
    }

    private func assertOrigin(
        _ store: AggregateStore, _ agent: String, observed: Bool,
        start: String?, origin: ModelSelectionOrigin?, model: String?,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let row = try XCTUnwrap(try store.invocations().first { $0.agentName == agent }, file: file, line: line)
        XCTAssertEqual(row.startRecordModel, start, file: file, line: line)
        XCTAssertEqual(row.startSelectionOrigin, origin, file: file, line: line)
        XCTAssertEqual(row.model, model, file: file, line: line)
        XCTAssertEqual(row.startMetadataObserved, observed, file: file, line: line)
        var storedFlag: Int64?
        try store.db.prepare("SELECT start_metadata_observed FROM invocations WHERE call_digest = ? AND session_key = ?")
            .query([.text(row.key.callDigest), .text(row.key.sessionKey)]) { storedFlag = $0.int(0) }
        XCTAssertEqual(storedFlag, observed ? 1 : 0, file: file, line: line)
    }

    private func assertVersion7(_ db: SQLiteDatabase, file: StaticString = #filePath, line: UInt = #line) throws {
        var version: String?
        try db.prepare("SELECT value FROM meta WHERE key = 'schema_version'").query { version = $0.text(0) }
        XCTAssertEqual(version, "7", file: file, line: line)
    }

    private func legacyRows(_ db: SQLiteDatabase, also tables: [String] = []) throws -> [String: [String]] {
        let primary = ["meta", "cursors", "sessions", "session_models", "invocations", "usage_hourly",
                       "record_usage", "usage_receipts", "usage_cursors", "quota_latest",
                       "subagent_followups", "session_lifecycle"]
        var result: [String: [String]] = [:]
        for table in primary + tables {
            var columns: [String] = []
            try db.prepare("SELECT name FROM pragma_table_info(?) ORDER BY cid").query([.text(table)]) {
                if table != "invocations" || !$0.text(0).hasPrefix("start_") { columns.append($0.text(0)) }
            }
            let projection = columns.map { "quote(\"\($0)\")" }.joined(separator: " || '|' || ")
            var rows: [String] = []
            try db.prepare("SELECT \(projection) FROM \(table) ORDER BY 1").query { rows.append($0.text(0)) }
            result[table] = rows
        }
        return result
    }

    private func compileReleasedCore(in home: SyntheticHome) throws -> URL {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let repository = package.deletingLastPathComponent().deletingLastPathComponent()
        let sources = "macos/CopilotAgentsMonitoring/Sources/CAMCore"
        let revision = "12824c7687832d33950212b1c5cdca4a0038d92b" // v0.8.2, schema 7
        let archive = home.path("released-core.tar")
        try run(URL(fileURLWithPath: "/usr/bin/git"), [
            "-C", repository.path, "archive", "--format=tar", "--output=\(archive.path)", revision, sources
        ])
        try run(URL(fileURLWithPath: "/usr/bin/tar"), ["-xf", archive.path, "-C", home.url.path])
        let directory = home.path(sources)
        let entries = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
        let files = entries.compactMap { ($0 as? URL).flatMap { $0.pathExtension == "swift" ? $0.path : nil } }.sorted()
        XCTAssertFalse(files.isEmpty)
        let driver = package.appendingPathComponent("Tests/AppSourceHarness/ReleasedV7StoreDriver.swift")
        let binary = home.path("released-v7-store-driver")
        try run(URL(fileURLWithPath: "/usr/bin/xcrun"), ["swiftc", "-Onone", "-j", "8", "-module-name", "ReleasedCAMCore"]
                + files + [driver.path, "-lsqlite3", "-o", binary.path])
        print("Released compatibility driver compiled from \(revision)")
        return binary
    }

    private func runReleased(_ binary: URL, _ operation: String, home: SyntheticHome, now: Date) throws {
        try run(binary, [operation, home.url.path, String(now.timeIntervalSince1970)])
    }

    private func run(_ executable: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        if process.terminationReason != .exit || process.terminationStatus != 0 {
            throw NSError(domain: "ReleasedV7StoreDriver", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(executable.lastPathComponent) \(arguments.first ?? "") failed"])
        }
    }
}
