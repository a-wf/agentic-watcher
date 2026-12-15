import Foundation
import XCTest
@testable import CAMCore

/// All events, cursors and databases are synthetic and test-owned. No public
/// Collector initializer or current-user source discovery is used.
final class SubagentFollowUpTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!
    private let agent = "RAW_AGENT_PRIVATE_SENTINEL"
    private let call = "RAW_CALL_PRIVATE_SENTINEL"
    private let prompt = "PROMPT_PRIVATE_SENTINEL"
    private let descriptionSentinel = "DESCRIPTION_PRIVATE_SENTINEL"

    private func time(_ offset: TimeInterval) -> Date { now.addingTimeInterval(offset) }

    private func record(
        _ type: String, _ data: [String: Any] = [:], at offset: TimeInterval? = 0, agent: String? = nil
    ) -> [String: Any] {
        var object = event(type, data, timestamp: offset.map { ISO8601DateFormatter().string(from: time($0)) })
        if let agent { object["agentId"] = agent }
        return object
    }

    private func background(
        call: String? = nil, agent: String? = nil, tagged: Bool = true
    ) -> [[String: Any]] {
        let call = call ?? self.call
        let agent = tagged ? (agent ?? self.agent) : nil
        return [
            record("tool.execution_start", [
                "toolCallId": call, "toolName": "task",
                "arguments": ["mode": "background", "prompt": prompt, "description": descriptionSentinel]
            ]),
            record("subagent.started", [
                "toolCallId": call, "agentName": "synthetic-worker", "agentDescription": descriptionSentinel
            ], agent: agent),
            record("subagent.completed", ["toolCallId": call, "totalTokens": 42], at: 1, agent: agent)
        ]
    }

    private func resume(
        tool: String = "write_agent", agent: String? = nil, at offset: TimeInterval? = 4,
        stringArguments: Bool = false
    ) throws -> [String: Any] {
        let arguments = ["agent_id": agent ?? self.agent, "message": prompt]
        let value: Any = stringArguments
            ? String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
            : arguments
        return record("tool.execution_start", [
            "toolName": tool, "toolCallId": "synthetic-\(tool)", "arguments": value
        ], at: offset)
    }

    private func notification(_ kind: String = "agent_idle", at offset: TimeInterval? = 5) -> [String: Any] {
        record("system.notification", [
            "kind": ["type": kind, "agentId": agent, "status": "failed", "description": descriptionSentinel],
            "prompt": prompt, "description": descriptionSentinel
        ], at: offset)
    }

    private func session(
        _ snapshot: MonitorSnapshot, file: StaticString = #filePath, line: UInt = #line
    ) throws -> SessionSnapshot {
        XCTAssertEqual(snapshot.sessions.count, 1, file: file, line: line)
        return try XCTUnwrap(snapshot.sessions.first, file: file, line: line)
    }

    private func assertActive(
        _ session: SessionSnapshot, evidenceAt: Date, kind: SubagentFollowUpEvidence = .resume,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let invocation = try XCTUnwrap(session.invocations.first, file: file, line: line)
        XCTAssertEqual(invocation.state, .completed, file: file, line: line)
        XCTAssertTrue(invocation.isFollowUpActive, file: file, line: line)
        XCTAssertEqual(invocation.followUp?.lastEvidenceAt, evidenceAt, file: file, line: line)
        XCTAssertEqual(invocation.followUp?.latestEvidence, kind, file: file, line: line)
        XCTAssertEqual(session.activeAgents.map(\.id), [invocation.id], file: file, line: line)
        XCTAssertEqual(session.activeInvocations, 1, file: file, line: line)
        XCTAssertEqual(session.openInvocations, 0, file: file, line: line)
        XCTAssertEqual(session.followUpActiveInvocations, 1, file: file, line: line)
        XCTAssertTrue(session.completedAgents.isEmpty, file: file, line: line)
        XCTAssertTrue(session.problemAgents.isEmpty, file: file, line: line)
        XCTAssertEqual(invocation.selfReportedTotalTokens, 42, file: file, line: line)
        XCTAssertFalse(invocation.repeatedLifecycleRecords, file: file, line: line)
    }

    func testStateFoldRejectsStaleCloseAndEvidenceAndUndatedCloseClearsPending() throws {
        var state = SubagentFollowUpState()
        XCTAssertTrue(state.link(callDigest: "digest"))
        XCTAssertFalse(state.link(callDigest: "digest"))
        XCTAssertTrue(state.observeClose(at: time(1)))
        XCTAssertFalse(state.observeEvidence(.resume, at: time(0)))
        XCTAssertTrue(state.observeEvidence(.resume, at: time(4)))
        XCTAssertFalse(state.observeClose(at: time(3)))
        XCTAssertTrue(state.pending)
        XCTAssertTrue(state.observeEvidence(.activity, at: time(5)))
        let active = try XCTUnwrap(overlay(state, at: 6))
        XCTAssertEqual(active.latestEvidence, .activity)
        XCTAssertEqual(active.resumedAt, time(4))
        XCTAssertEqual(active.lastActivityAt, time(5))
        XCTAssertTrue(state.observeClose(at: time(6)))
        XCTAssertNil(overlay(state, at: 7))
        XCTAssertFalse(state.observeEvidence(.activity, at: time(5)))
        XCTAssertTrue(state.observeEvidence(.resume, at: time(7)))
        XCTAssertTrue(state.observeClose(at: nil))
        XCTAssertFalse(state.pending)
        XCTAssertNil(overlay(state, at: 7))
    }

    private func overlay(
        _ state: SubagentFollowUpState, at offset: TimeInterval,
        endedAt: TimeInterval = 1, open: Bool = false, timeout: TimeInterval = 300,
        shutdowns: Int64 = 0, shutdownAt: TimeInterval? = nil
    ) -> SubagentFollowUp? {
        state.overlay(
            invocationOpen: open, endedAt: time(endedAt), shutdownRecords: shutdowns,
            lastShutdownAt: shutdownAt.map(time), now: time(offset), timeout: timeout
        )
    }

    func testStateGraceTimeoutFutureToleranceShutdownAndResumeTieBoundaries() throws {
        var state = SubagentFollowUpState()
        _ = state.link(callDigest: "digest")
        for offset in [1.0, 3.0] {
            _ = state.observeEvidence(.activity, at: time(offset))
            XCTAssertNil(overlay(state, at: offset), "Activity through end + 2 s is trailing, not a follow-up")
        }
        _ = state.observeEvidence(.activity, at: time(3.001))
        XCTAssertNotNil(overlay(state, at: 4))
        _ = state.observeEvidence(.resume, at: time(4))
        _ = state.observeEvidence(.activity, at: time(4))
        let active = try XCTUnwrap(overlay(state, at: 304))
        XCTAssertEqual(active.latestEvidence, .resume, "Resume wins an equal-time evidence tie")
        XCTAssertEqual(active.expiresAt, time(304))
        XCTAssertEqual(active.timeout, 300)
        XCTAssertNil(overlay(state, at: 304.001))
        XCTAssertNotNil(overlay(state, at: -56), "Future tolerance boundary is inclusive")
        XCTAssertNil(overlay(state, at: -56.001))
        XCTAssertNil(overlay(state, at: 5, open: true), "Open lifecycle is not a follow-up overlay")
        XCTAssertNotNil(overlay(state, at: 5, shutdowns: 1, shutdownAt: 3))
        XCTAssertNil(overlay(state, at: 5, shutdowns: 1, shutdownAt: 4))
        XCTAssertNil(overlay(state, at: 5, shutdowns: 1, shutdownAt: nil))
        var equalEnd = SubagentFollowUpState()
        _ = equalEnd.link(callDigest: "digest")
        _ = equalEnd.observeEvidence(.resume, at: time(1))
        XCTAssertNil(overlay(equalEnd, at: 2), "Resume must be strictly after the terminal record")
    }

    func testAmbiguousStateLinksCannotProduceAnOverlay() {
        var state = SubagentFollowUpState()
        _ = state.observeEvidence(.resume, at: time(4))
        XCTAssertNil(overlay(state, at: 5), "Unlinked evidence is never active")
        _ = state.link(callDigest: "first")
        XCTAssertNotNil(overlay(state, at: 5))
        var second = state
        XCTAssertNil(SubagentFollowUpState.overlay(
            for: "first", states: [state, second], invocationOpen: false, endedAt: time(1),
            shutdownRecords: 0, lastShutdownAt: nil, now: time(5)
        ), "Several agent IDs claiming one call are ambiguous")
        XCTAssertTrue(state.link(callDigest: "different"))
        XCTAssertTrue(state.linkConflict)
        XCTAssertNil(overlay(state, at: 5))
        XCTAssertFalse(state.link(callDigest: "first"), "A conflicting link cannot heal by re-reading an old record")
        _ = second.observeEvidence(.activity, at: time(5))
        XCTAssertNil(SubagentFollowUpState.overlay(
            for: "first", states: [state, second], invocationOpen: false, endedAt: time(1),
            shutdownRecords: 0, lastShutdownAt: nil, now: time(6)
        ))
    }

    func testAdapterRejectsMissingAndMoreThanOneDayFutureEvidenceAndHashesAgentIds() throws {
        for type in ["tool.execution_start", "assistant.turn_start", "session.usage_record"] {
            for offset in [nil, 86_401.0] as [TimeInterval?] {
                var delta = IngestDelta()
                let object: [String: Any]
                if type == "tool.execution_start" {
                    object = try resume(at: offset)
                } else {
                    object = record(type, at: offset, agent: agent)
                }
                SessionEventAdapter.applyFollowUpOnly(object, sessionKey: "session-a", now: now, delta: &delta)
                XCTAssertTrue(delta.followUps.isEmpty, "\(type) at \(String(describing: offset))")
            }
        }
        var delta = IngestDelta()
        SessionEventAdapter.applyFollowUpOnly(
            try resume(at: 86_400), sessionKey: "session-a", now: now, delta: &delta
        )
        let key = try XCTUnwrap(delta.followUps.keys.first)
        XCTAssertEqual(delta.followUps[key]?.resumeAt, time(86_400), "Exactly one-day skew is accepted at ingestion")
        XCTAssertNotEqual(key.agentDigest, agent)
        XCTAssertFalse(key.agentDigest.isEmpty)
        XCTAssertTrue(key.agentDigest.allSatisfy(\.isHexDigit), "Persist a digest, not a raw agent identifier")
        XCTAssertNotEqual(key.agentDigest, SessionEventAdapter.agentDigest(sessionKey: "session-b", agentId: agent))
        XCTAssertNotEqual(key.agentDigest, SessionEventAdapter.digest(sessionKey: "session-a", toolCallId: agent))
        XCTAssertTrue(delta.sessions.isEmpty)
        XCTAssertTrue(delta.invocations.isEmpty)
        XCTAssertTrue(delta.usage.isEmpty, "Signal-only bootstrap must not create accounting")
    }

    func testCompletedWriteReadStaleNotificationAndIdleAcrossAppendedSlices() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", background())
        let collector = home.collector(persistent: true)
        let completed = try session(collector.runPass(now: time(2)).snapshot)
        XCTAssertEqual(completed.completedAgents.count, 1)
        XCTAssertEqual(completed.activeInvocations, 0)
        try home.append(source, jsonLines([try resume()]))
        let active = try session(collector.runPass(now: time(5)).snapshot)
        try assertActive(active, evidenceAt: time(4))
        let originalOrdinal = active.invocations.first?.ordinal
        try home.append(source, jsonLines([
            try resume(tool: "read_agent", at: 6), notification(at: 3)
        ]))
        let stillActive = try session(collector.runPass(now: time(7)).snapshot)
        try assertActive(stillActive, evidenceAt: time(4))
        XCTAssertEqual(stillActive.invocations.first?.ordinal, originalOrdinal)
        try home.append(source, jsonLines([notification(at: 8)]))
        let idle = try session(collector.runPass(now: time(9)).snapshot)
        XCTAssertEqual(idle.activeInvocations, 0)
        XCTAssertEqual(idle.completedAgents.count, 1)
        XCTAssertNil(idle.invocations.first?.followUp)
        XCTAssertFalse(idle.invocations.first?.repeatedLifecycleRecords ?? true)
        XCTAssertEqual(idle.subagentSelfReportedTotal.sum, 42)
    }

    func testReadAgentDoesNotResumeAndWriteAgentAcceptsObjectOrJSONArguments() throws {
        for stringArguments in [false, true] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", background() + [try resume(tool: "read_agent")])
            let collector = home.collector()
            let read = try session(collector.runPass(now: time(5)).snapshot)
            XCTAssertEqual(read.activeInvocations, 0)
            XCTAssertEqual(read.completedAgents.count, 1)
            try home.append(source, jsonLines([try resume(at: 6, stringArguments: stringArguments)]))
            try assertActive(try session(collector.runPass(now: time(7)).snapshot), evidenceAt: time(6))
        }
    }

    func testNotificationAndAgentTaggedTerminalEventsCloseFollowUpIncludingFailure() throws {
        let closes = [
            notification("agent_idle"),
            notification("agent_completed"),
            record("subagent.completed", ["toolCallId": call], at: 5, agent: agent),
            record("subagent.failed", ["toolCallId": call], at: 5, agent: agent),
            notification(at: nil),
            notification(at: 86_406)
        ]
        for close in closes {
            let home = try SyntheticHome()
            let source = try home.events("session-a", background() + [try resume()])
            let collector = home.collector()
            try assertActive(try session(collector.runPass(now: time(4)).snapshot), evidenceAt: time(4))
            try home.append(source, jsonLines([close]))
            let closed = try session(collector.runPass(now: time(6)).snapshot)
            XCTAssertEqual(closed.activeInvocations, 0, "\(close["type"] ?? "")")
            XCTAssertNil(closed.invocations.first?.followUp)
            XCTAssertEqual(closed.completedAgents.count + closed.problemAgents.count, 1)
        }
    }

    func testActivitySourcesLinkThroughParentCallAndRespectTwoSecondGrace() throws {
        let sources: [(String, [String: Any])] = [
            ("tool.execution_start", ["toolCallId": "child-tool", "toolName": "read",
                                      "parentToolCallId": call]),
            ("assistant.turn_start", ["parentToolCallId": call]),
            ("session.usage_record", ["usage": [
                "parentToolCallId": call, "apiCallId": "activity-call", "inputTokens": 10, "outputTokens": 2
            ]])
        ]
        for (type, data) in sources {
            let home = try SyntheticHome()
            let source = try home.events("session-a", background(tagged: false) + [
                record(type, data, at: 3, agent: agent)
            ])
            let collector = home.collector()
            XCTAssertEqual(try session(collector.runPass(now: time(3)).snapshot).activeInvocations, 0)
            try home.append(source, jsonLines([record(type, data, at: 4, agent: agent)]))
            try assertActive(
                try session(collector.runPass(now: time(5)).snapshot), evidenceAt: time(4), kind: .activity
            )
        }
    }

    func testStartedOrCompletedCanIndependentlyLinkAgentForLaterResume() throws {
        for taggedType in ["subagent.started", "subagent.completed"] {
            let home = try SyntheticHome()
            var records = background(tagged: false)
            for index in records.indices where records[index]["type"] as? String == taggedType {
                records[index]["agentId"] = agent
            }
            try home.events("session-a", records + [try resume()])
            try assertActive(try session(home.collector().runPass(now: time(5)).snapshot), evidenceAt: time(4))
        }
    }

    func testConflictingOrMultipleAgentLinksAndUnlinkedResumeNeverEnterActiveArea() throws {
        let scenarios: [[[String: Any]]] = [
            background() + background(call: "second-call") + [try resume()],
            background() + [record("subagent.started", ["toolCallId": call], agent: "different-agent"),
                            try resume()],
            background(tagged: false) + [try resume()]
        ]
        for records in scenarios {
            let home = try SyntheticHome()
            try home.events("session-a", records)
            let value = try session(home.collector().runPass(now: time(5)).snapshot)
            XCTAssertEqual(value.activeInvocations, 0)
            XCTAssertTrue(value.invocations.allSatisfy { $0.followUp == nil })
        }
    }

    func testTimeoutExpiresWithoutNewDataAndShutdownAfterEvidenceSuppressesFollowUp() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", background() + [try resume()])
        let collector = home.collector()
        collector.followUpTimeout = 12
        try assertActive(try session(collector.runPass(now: time(5)).snapshot), evidenceAt: time(4))
        let boundary = collector.runPass(now: time(16))
        XCTAssertFalse(boundary.committedNewData)
        try assertActive(try session(boundary.snapshot), evidenceAt: time(4))
        XCTAssertEqual(boundary.snapshot.sessions.first?.invocations.first?.followUp?.expiresAt, time(16))
        let expired = collector.runPass(now: time(16.001))
        XCTAssertFalse(expired.committedNewData)
        XCTAssertEqual(try session(expired.snapshot).completedAgents.count, 1)
        try home.append(source, jsonLines([try resume(at: 17)]))
        try assertActive(try session(collector.runPass(now: time(18)).snapshot), evidenceAt: time(17))
        try home.append(source, jsonLines([record("session.shutdown", at: 16)]))
        try assertActive(try session(collector.runPass(now: time(19)).snapshot), evidenceAt: time(17))
        try home.append(source, jsonLines([record("session.shutdown", at: 20)]))
        let shutdown = try session(collector.runPass(now: time(21)).snapshot)
        XCTAssertEqual(shutdown.activeInvocations, 0)
        XCTAssertEqual(shutdown.completedAgents.count, 1)
    }

    func testRestartAtEOFRestoresFollowUpWithoutReplayAndDefaultTimeoutExpires() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", background() + [try resume()])
        do {
            let collector = home.collector(persistent: true)
            try assertActive(try session(collector.runPass(now: time(5)).snapshot), evidenceAt: time(4))
        }
        let store = try AggregateStore(location: .directory(home.storeURL))
        let before = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
        XCTAssertEqual(before.offset, Int64(try Data(contentsOf: source).count))
        let restarted = home.collector(persistent: true)
        let restored = restarted.runPass(now: time(6))
        XCTAssertFalse(restored.committedNewData)
        try assertActive(try session(restored.snapshot), evidenceAt: time(4))
        XCTAssertEqual(restored.snapshot.sessions.first?.records, 4)
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.offset, before.offset)
        try assertActive(try session(restarted.runPass(now: time(304)).snapshot), evidenceAt: time(4))
        let expired = try session(restarted.runPass(now: time(304.001)).snapshot)
        XCTAssertEqual(expired.activeInvocations, 0)
        XCTAssertEqual(expired.completedAgents.count, 1)
    }

    func testFollowUpAndCursorCommitFailuresRollbackTogetherAndRetryExactly() throws {
        for table in ["subagent_followups", "cursors"] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", background())
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: time(2))
            let store = try AggregateStore(location: .directory(home.storeURL))
            let before = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
            let statesBefore = try store.followUps(sessionKey: "session-a")
            try store.db.execute("""
            CREATE TRIGGER synthetic_followup_failure BEFORE INSERT ON \(table)
            BEGIN SELECT RAISE(ABORT, 'synthetic follow-up transaction failure'); END;
            """)
            try home.append(source, jsonLines([try resume()]))
            let failed = collector.runPass(now: time(5))
            guard case .writeFailed = failed.snapshot.store else { return XCTFail("Expected write failure: \(table)") }
            XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.offset, before.offset)
            XCTAssertEqual(try store.followUps(sessionKey: "session-a"), statesBefore)
            XCTAssertEqual(try session(failed.snapshot).records, 3)
            XCTAssertEqual(failed.snapshot.sessions.first?.activeInvocations, 0)
            try store.db.execute("DROP TRIGGER synthetic_followup_failure")
            let retried = collector.runPass(now: time(6))
            try assertActive(try session(retried.snapshot), evidenceAt: time(4))
            XCTAssertEqual(retried.snapshot.sessions.first?.records, 4)
            XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.offset,
                           Int64(try Data(contentsOf: source).count))
            XCTAssertFalse(collector.runPass(now: time(7)).committedNewData)
        }
    }

    func testPersistedSQLiteContainsDigestsButNoRawAgentCallPromptOrDescription() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", background() + [
            try resume(), notification(at: 5), try resume(at: 6)
        ])
        let original = try Data(contentsOf: source)
        let collector = home.collector(persistent: true)
        try assertActive(try session(collector.runPass(now: time(7)).snapshot), evidenceAt: time(6))
        let store = try AggregateStore(location: .directory(home.storeURL))
        let states = try store.followUps(sessionKey: "session-a")
        XCTAssertEqual(states.count, 1)
        let key = try XCTUnwrap(states.keys.first)
        XCTAssertEqual(key.agentDigest, SessionEventAdapter.agentDigest(sessionKey: "session-a", agentId: agent))
        XCTAssertEqual(states[key]?.callDigest, SessionEventAdapter.digest(sessionKey: "session-a", toolCallId: call))
        for file in try FileManager.default.contentsOfDirectory(at: home.storeURL, includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: file)
            for sentinel in [agent, call, prompt, descriptionSentinel] {
                XCTAssertNil(bytes.range(of: Data(sentinel.utf8)), "\(file.lastPathComponent) leaked \(sentinel)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: source), original, "Collector must leave fixture logs unchanged")
    }

    /// Build a genuine older layout with its actual table set and copied
    /// aggregates/cursors. v5 has follow-ups, but no v6 billing columns.
    private func legacyStore(_ home: SyntheticHome, version: String) throws -> URL {
        let directory = try home.directory("legacy-v\(version)")
        let source = try AggregateStore(location: .directory(home.storeURL))
        let legacy = try SQLiteDatabase(path: directory.appendingPathComponent(AggregateStore.fileName).path)
        let tokenTables = AggregateStore.tokenTableNames.filter {
            !["billing_backfill", "billing_scan"].contains($0)
        }
        let tables = ["meta", "cursors", "sessions", "session_models", "invocations",
                      "usage_hourly", "session_summaries"]
            + (["4", "5"].contains(version) ? tokenTables : [])
            + (version == "5" ? AggregateStore.followUpTableNames : [])
        for table in tables {
            if table == "invocations" {
                try legacy.execute(releasedV7InvocationsSQL)
                continue
            }
            var schema: String?
            try source.db.prepare("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?")
                .query([.text(table)]) { schema = $0.text(0) }
            var definition = try XCTUnwrap(schema)
            if table == "record_usage" {
                definition = definition.replacingOccurrences(
                    of: "\\s*billed_(nano_sum|n|tokens_sum) INTEGER NOT NULL DEFAULT 0,",
                    with: "", options: .regularExpression
                )
            } else if table == "usage_receipts" {
                definition = definition.replacingOccurrences(of: ", billing INTEGER", with: "")
            }
            try legacy.execute(definition)
        }
        try legacy.prepare("ATTACH DATABASE ? AS seed").run([
            .text(home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        ])
        for table in tables {
            var columns: [String] = []
            try legacy.prepare("PRAGMA table_info(\(table))").query { columns.append($0.text(1)) }
            let names = columns.joined(separator: ",")
            try legacy.execute("INSERT INTO \(table)(\(names)) SELECT \(names) FROM seed.\(table)")
        }
        try legacy.prepare("UPDATE meta SET value = ? WHERE key = 'schema_version'").run([.text(version)])
        try legacy.execute("DETACH DATABASE seed")
        return directory
    }

    private func billingRecord(_ id: String, nano: Int64 = 1_000_000_000, padding: Int = 0) -> [String: Any] {
        usageRecord([
            "apiCallId": "SYNTHETIC_BILLING_API_\(id)",
            "accounting": ["usageId": "SYNTHETIC_BILLING_USAGE_\(id)"],
            "model": "gpt-5", "inputTokens": 10, "outputTokens": 2,
            "toolCounts": ["read": 1], "aiCreditsStatus": "complete",
            "copilotUsage": ["totalNanoAiu": nano],
            "ignoredPadding": String(repeating: "x", count: padding)
        ])
    }

    private func billingUpgradeFixture(count: Int = 2, padding: Int = 0) throws -> (
        home: SyntheticHome, source: URL, directory: URL, store: AggregateStore
    ) {
        let home = try SyntheticHome()
        let source = try home.events("session-a", (0..<count).map { billingRecord("\($0)", padding: padding) })
        let seed = home.collector(persistent: true)
        var pass = seed.runPass(now: home.now)
        for _ in 0..<20 where pass.moreWorkPending { pass = seed.runPass(now: home.now) }
        XCTAssertFalse(pass.moreWorkPending)
        XCTAssertEqual(seed.tokenUsage(period: .total, now: home.now).totals.calls, Int64(count))
        let directory = try legacyStore(home, version: "5")
        // Verify this is really pre-v6, not a v6 file with a relabeled meta row.
        do {
            let v5 = try SQLiteDatabase(path: directory.appendingPathComponent(AggregateStore.fileName).path)
            var billingColumns = 0
            try v5.prepare("""
            SELECT COUNT(*) FROM pragma_table_info('record_usage') WHERE name LIKE 'billed_%'
            """).query { billingColumns = Int($0.int(0)) }
            XCTAssertEqual(billingColumns, 0)
            try v5.prepare("""
            SELECT COUNT(*) FROM pragma_table_info('usage_receipts') WHERE name = 'billing'
            """).query { XCTAssertEqual($0.int(0), 0) }
            try v5.prepare("""
            SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN ('billing_backfill','billing_scan')
            """).query { XCTAssertEqual($0.int(0), 0) }
        }
        let store = try AggregateStore(location: .directory(directory))
        XCTAssertEqual(AggregateStore.schemaVersion, "7")
        try store.db.prepare("SELECT value FROM meta WHERE key = 'schema_version'")
            .query { XCTAssertEqual($0.text(0), "7") }
        try store.db.prepare("SELECT COUNT(*) FROM usage_receipts WHERE billing IS NULL")
            .query { XCTAssertEqual($0.int(0), Int64(count)) }
        XCTAssertEqual(try store.billingBackfills().count, 1)
        return (home, source, directory, store)
    }

    private func multiCandidateBillingFixture(count: Int, waitingFile: Bool = false) throws -> (
        home: SyntheticHome, directory: URL, store: AggregateStore, waiting: URL?
    ) {
        let home = try SyntheticHome()
        let a = (0..<count).map { billingRecord("many-a-\($0)", nano: 1_000_000_000) }
        let b = (0..<count).map { billingRecord("many-b-\($0)", nano: 3_000_000_000) }
        try home.events("session-a", a)
        try home.events("session-b", b)
        var waiting: URL?
        if waitingFile {
            waiting = try home.events("waiting", [usageRecord([
                "apiCallId": "SYNTHETIC_WAITING_BILL", "model": "unpriced-waiting",
                "inputTokens": 10, "outputTokens": 2, "aiCreditsStatus": "complete",
                "copilotUsage": ["totalNanoAiu": 9_000_000_000]
            ])])
        }
        let seed = home.collector(persistent: true)
        _ = seed.runPass(now: time(1))
        let sourceA = try home.events("session-a", b + a)
        let sourceB = try home.events("session-b", a + b)
        try home.setModified(sourceA, time(2))
        try home.setModified(sourceB, time(3))
        _ = seed.runPass(now: time(4))
        let baseline = seed.tokenUsage(period: .total, now: time(4))
        XCTAssertEqual(baseline.totals.calls, Int64(2 * count + (waitingFile ? 1 : 0)))
        XCTAssertEqual(baseline.sessions.first { $0.sessionKey == "session-a" }?.counts.calls, Int64(count))
        XCTAssertEqual(baseline.sessions.first { $0.sessionKey == "session-b" }?.counts.calls, Int64(count))
        let directory = try legacyStore(home, version: "5")
        return (home, directory, try AggregateStore(location: .directory(directory)), waiting)
    }

    private func installBillingFallbackAudit(_ store: AggregateStore) throws {
        try store.db.execute("""
        CREATE TABLE synthetic_billing_fallbacks(phase TEXT, rel_path TEXT, billed_calls INTEGER);
        CREATE TRIGGER synthetic_billing_arm AFTER UPDATE OF fallback ON billing_backfill
        WHEN NEW.fallback = 1 AND OLD.fallback = 0
        BEGIN INSERT INTO synthetic_billing_fallbacks VALUES('arm', NEW.rel_path, 0); END;
        CREATE TRIGGER synthetic_billing_finish BEFORE DELETE ON billing_backfill
        WHEN OLD.fallback = 1
        BEGIN
            INSERT INTO synthetic_billing_fallbacks VALUES('finish', OLD.rel_path,
                (SELECT COALESCE(SUM(billed_n),0) FROM record_usage
                 WHERE session_key = substr(OLD.rel_path,1,instr(OLD.rel_path,'/')-1)));
        END;
        """)
    }

    func testMultiCandidateMutualFallbackFillsBucketInOneSweepAndOnePass() throws {
        let count = 40
        let fixture = try multiCandidateBillingFixture(count: count)
        try installBillingFallbackAudit(fixture.store)
        let collector = Collector(
            roots: fixture.home.roots, settings: .default, storeLocation: .directory(fixture.directory)
        )
        let pass = collector.runPass(now: time(5))
        XCTAssertFalse(pass.moreWorkPending, "Forty candidates per owner must finish in one pass, not one fallback per receipt")
        XCTAssertTrue(pass.committedNewData)
        try fixture.store.db.prepare("SELECT COUNT(*) FROM synthetic_billing_fallbacks WHERE phase = 'arm'")
            .query { XCTAssertEqual($0.int(0), 1) }
        var completedFallbacks = 0
        try fixture.store.db.prepare("SELECT billed_calls FROM synthetic_billing_fallbacks WHERE phase = 'finish'").query {
            completedFallbacks += 1
            XCTAssertEqual($0.int(0), Int64(count), "The fallback sweep must fill the entire bucket's room")
        }
        XCTAssertEqual(completedFallbacks, 1)
        XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
        let tokens = collector.tokenUsage(period: .total, now: time(5))
        XCTAssertEqual(tokens.cost.state, .billed)
        XCTAssertEqual(tokens.cost.billedCalls, Int64(count * 2))
        XCTAssertEqual(tokens.cost.billedNanoAiu, Int64(count) * 4_000_000_000)
        XCTAssertEqual(tokens.totals.calls, Int64(count * 2))
        XCTAssertEqual(tokens.totals.displayedTokens, Int64(count * 24))
        XCTAssertEqual(tokens.totals.billedTokens, Int64(count * 24))
        XCTAssertEqual(tokens.toolCalls, Int64(count * 2))
        XCTAssertEqual(tokens.lane.receipts, count * 2)
        XCTAssertFalse(tokens.lane.isUpdatingBilling)
        for seconds in 6...7 {
            let unchanged = collector.runPass(now: time(TimeInterval(seconds)))
            XCTAssertFalse(unchanged.moreWorkPending)
            XCTAssertFalse(unchanged.committedNewData)
        }
        XCTAssertEqual(collector.tokenUsage(period: .total, now: time(7)).cost, tokens.cost)
    }

    func testMidSweepEarlierBucketResolutionWakesAtSweepStartEpochWithoutFallback() throws {
        let home = try SyntheticHome()
        let a = billingRecord("epoch-a", nano: 100_000_000_000)
        let b = billingRecord("epoch-b", nano: 300_000_000_000)
        try home.events("session-a", [a])
        try home.events("session-b", [b])
        let seed = home.collector(persistent: true)
        _ = seed.runPass(now: time(1))
        let source = try home.events("session-a", [
            a, b, record("synthetic.padding", ["padding": String(repeating: "x", count: 4_000)])
        ])
        _ = seed.runPass(now: time(2))
        let directory = try legacyStore(home, version: "5")
        let store = try AggregateStore(location: .directory(directory))
        try installBillingFallbackAudit(store)
        let factsA = try parseUsageLane([a, b], session: "session-a").0.facts
        let factsB = try parseUsageLane([b], session: "session-b").0.facts
        let boundary = Int64(try Data(contentsOf: source).count)
        let split = Int64(try jsonLines([a, b]).count)
        XCTAssertLessThan(split, boundary)
        // Sweep one counts two ambiguous candidates for A's single slot.
        _ = try store.commitBillingSlice(
            facts: factsA, sessionKey: "session-a", relativePath: "session-a/events.jsonl",
            progress: boundary, inOversizeRecord: false, endOfSweep: true
        )
        // The next sweep reads that earlier bucket before B resolves its own
        // receipt; its final slice will contain only unrelated padding.
        let startEpoch = try store.billingEpoch()
        _ = try store.commitBillingSlice(
            facts: factsA, sessionKey: "session-a", relativePath: "session-a/events.jsonl",
            progress: split, inOversizeRecord: false, endOfSweep: false
        )
        XCTAssertEqual(try store.billingBackfills()["session-a/events.jsonl"]?.sweepEpoch, startEpoch)
        for _ in 0..<2 {
            _ = try store.commitBillingSlice(
                facts: factsB, sessionKey: "session-b", relativePath: "session-b/events.jsonl",
                progress: 1, inOversizeRecord: false, endOfSweep: true
            )
        }
        XCTAssertGreaterThan(try store.billingEpoch(), startEpoch)
        // Reopen between slices so the observation must survive persistence.
        let resumed = try AggregateStore(location: .directory(directory))
        let finish = try resumed.commitBillingSlice(
            facts: [], sessionKey: "session-a", relativePath: "session-a/events.jsonl",
            progress: boundary, inOversizeRecord: false, endOfSweep: true
        )
        XCTAssertTrue(finish.stalled)
        let marker = try XCTUnwrap(resumed.billingBackfills()["session-a/events.jsonl"])
        XCTAssertEqual(marker.stallEpoch, startEpoch, "Stall detection must use the epoch at sweep start, not its end")
        XCTAssertTrue(try resumed.billingMarkerWoken(
            relativePath: "session-a/events.jsonl", stallEpoch: try XCTUnwrap(marker.stallEpoch)
        ))
        let collector = Collector(roots: home.roots, settings: .default, storeLocation: .directory(directory))
        let pass = collector.runPass(now: time(3))
        XCTAssertFalse(pass.moreWorkPending)
        XCTAssertTrue(try resumed.billingBackfills().isEmpty)
        try resumed.db.prepare("SELECT COUNT(*) FROM synthetic_billing_fallbacks WHERE phase = 'arm'")
            .query { XCTAssertEqual($0.int(0), 0, "A mid-sweep change must wake the marker without deadlock fallback") }
        let tokens = collector.tokenUsage(period: .total, now: time(3))
        XCTAssertEqual(tokens.cost.state, .billed)
        XCTAssertEqual(tokens.cost.billedNanoAiu, 400_000_000_000)
        XCTAssertEqual(tokens.cost.billedCalls, 2)
        XCTAssertEqual(tokens.lane.receipts, 2)
    }

    func testRewrittenOrReplacedEmptyLogDropsBillingMarkerAndClearsUpdating() throws {
        for replaceInode in [false, true] {
            let fixture = try billingUpgradeFixture()
            let key = "session-a/events.jsonl"
            let old = try XCTUnwrap(fixture.store.loadUsageLaneCursors()[key])
            if replaceInode {
                let staged = try fixture.home.write("empty-billing-replacement.jsonl", Data())
                try FileManager.default.removeItem(at: fixture.source)
                try FileManager.default.moveItem(at: staged, to: fixture.source)
            } else {
                let writer = try FileHandle(forWritingTo: fixture.source)
                try writer.truncate(atOffset: 0)
                try writer.close()
            }
            try fixture.home.setModified(fixture.source, time(1))
            let collector = Collector(
                roots: fixture.home.roots, settings: .default, storeLocation: .directory(fixture.directory)
            )
            for seconds in 2...4 {
                let pass = collector.runPass(now: time(TimeInterval(seconds)))
                let tokens = collector.tokenUsage(period: .total, now: time(TimeInterval(seconds)))
                XCTAssertFalse(pass.moreWorkPending)
                XCTAssertFalse(tokens.lane.isUpdatingBilling)
                XCTAssertEqual(tokens.lane.billingBackfillFiles, 0)
                XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
                XCTAssertEqual(tokens.totals.calls, 2)
                XCTAssertEqual(tokens.totals.displayedTokens, 24)
                XCTAssertEqual(tokens.lane.receipts, 2)
                XCTAssertEqual(tokens.cost.billedCalls, 0)
            }
            let current = try XCTUnwrap(fixture.store.loadUsageLaneCursors()[key])
            XCTAssertEqual(current.cursor.generation, old.cursor.generation + 1)
            XCTAssertEqual(current.cursor.offset, 0)
            XCTAssertEqual(current.cursor.identity != old.cursor.identity, replaceInode)
        }
    }

    func testReceiptCapLaneWaitingMarkerStopsUpdatingAndResumesWhenCapacityIncreases() throws {
        let fixture = try billingUpgradeFixture()
        let original = try Data(contentsOf: fixture.source)
        let staged = try fixture.home.write("paused-billing-replacement.jsonl", original)
        try FileManager.default.removeItem(at: fixture.source)
        try FileManager.default.moveItem(at: staged, to: fixture.source)
        let collector = Collector(
            roots: fixture.home.roots, settings: .default, storeLocation: .directory(fixture.directory)
        )
        collector.usageReceiptCapacity = 2
        for seconds in 1...3 {
            let pass = collector.runPass(now: time(TimeInterval(seconds)))
            let tokens = collector.tokenUsage(period: .total, now: time(TimeInterval(seconds)))
            XCTAssertEqual(tokens.lane.state, .pausedAtDedupeBound)
            XCTAssertFalse(pass.moreWorkPending)
            XCTAssertFalse(tokens.lane.isUpdatingBilling, "An identity waiting for a paused lane cannot make billing progress")
            XCTAssertEqual(tokens.lane.billingBackfillFiles, 0)
            XCTAssertEqual(try fixture.store.billingBackfills().count, 1, "Keep the marker for a later lane resume")
            XCTAssertEqual(tokens.cost.billedCalls, 0)
            XCTAssertEqual(tokens.lane.receipts, 2)
        }
        collector.usageReceiptCapacity = 3
        let resumed = collector.runPass(now: time(4))
        let tokens = collector.tokenUsage(period: .total, now: time(4))
        XCTAssertFalse(resumed.moreWorkPending)
        XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
        XCTAssertEqual(tokens.cost.state, .billed)
        XCTAssertEqual(tokens.cost.billedNanoAiu, 2_000_000_000)
        XCTAssertEqual(tokens.lane.receipts, 2)
        XCTAssertFalse(tokens.lane.isUpdatingBilling)
    }

    func testPausedLaneWaitingFileDoesNotBlockMutualFallbackOrLeaveUpdatingForever() throws {
        let count = 40
        let fixture = try multiCandidateBillingFixture(count: count, waitingFile: true)
        let waiting = try XCTUnwrap(fixture.waiting)
        let staged = try fixture.home.write("waiting-replacement.jsonl", Data(contentsOf: waiting))
        try FileManager.default.removeItem(at: waiting)
        try FileManager.default.moveItem(at: staged, to: waiting)
        try installBillingFallbackAudit(fixture.store)
        let collector = Collector(
            roots: fixture.home.roots, settings: .default, storeLocation: .directory(fixture.directory)
        )
        collector.usageReceiptCapacity = count * 2 + 1
        let pass = collector.runPass(now: time(5))
        let tokens = collector.tokenUsage(period: .total, now: time(5))
        XCTAssertFalse(pass.moreWorkPending)
        XCTAssertEqual(tokens.lane.state, .pausedAtDedupeBound)
        XCTAssertFalse(tokens.lane.isUpdatingBilling)
        XCTAssertEqual(tokens.lane.billingBackfillFiles, 0)
        XCTAssertEqual(Set(try fixture.store.billingBackfills().keys), ["waiting/events.jsonl"])
        try fixture.store.db.prepare("SELECT COUNT(*) FROM synthetic_billing_fallbacks WHERE phase = 'arm'")
            .query { XCTAssertEqual($0.int(0), 1, "A paused lane's waiting file must not block ready markers' fallback") }
        XCTAssertEqual(tokens.cost.state, .billedPartial)
        XCTAssertEqual(tokens.cost.billedCalls, Int64(count * 2))
        XCTAssertEqual(tokens.cost.billedNanoAiu, Int64(count) * 4_000_000_000)
        XCTAssertEqual(tokens.totals.calls, Int64(count * 2 + 1))
        XCTAssertEqual(tokens.lane.receipts, count * 2 + 1)
        for seconds in 6...8 {
            let unchanged = collector.runPass(now: time(TimeInterval(seconds)))
            XCTAssertFalse(unchanged.moreWorkPending)
            XCTAssertFalse(unchanged.committedNewData)
            XCTAssertFalse(collector.tokenUsage(period: .total, now: time(TimeInterval(seconds))).lane.isUpdatingBilling)
        }
        collector.usageReceiptCapacity += 1
        _ = collector.runPass(now: time(9))
        XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
        let complete = collector.tokenUsage(period: .total, now: time(9))
        XCTAssertEqual(complete.cost.state, .billed)
        XCTAssertEqual(complete.cost.billedNanoAiu, Int64(count) * 4_000_000_000 + 9_000_000_000)
        XCTAssertEqual(complete.lane.receipts, count * 2 + 1)
    }

    func testV5BillingUpgradeBackfillsInBoundedPassesAndRestartsMidwayWithoutCountingAgain() throws {
        let count = 200
        let fixture = try billingUpgradeFixture(count: count, padding: 4_000)
        let key = "session-a/events.jsonl"
        let marker = try XCTUnwrap(fixture.store.billingBackfills()[key])
        let original = try Data(contentsOf: fixture.source)
        XCTAssertEqual(marker.boundary, Int64(original.count))
        XCTAssertEqual(marker.progress, 0)
        let cursor = try XCTUnwrap(fixture.store.loadUsageLaneCursors()[key])
        let sessionRecords = try fixture.store.sessions().first?.records
        let settings = MonitorSettings(maxRecordBytes: 8 << 10, maxBytesPerPass: 256 << 10)
        var collector: Collector? = Collector(
            roots: fixture.home.roots, settings: settings, storeLocation: .directory(fixture.directory)
        )
        let first = collector!.runPass(now: time(1))
        let midway = try XCTUnwrap(fixture.store.billingBackfills()[key])
        XCTAssertGreaterThan(midway.progress, 0)
        XCTAssertLessThan(midway.progress, marker.boundary)
        XCTAssertLessThanOrEqual(midway.progress, Int64(settings.maxBytesPerPass + settings.maxRecordBytes))
        XCTAssertTrue(first.moreWorkPending)
        XCTAssertTrue(first.committedNewData)
        var tokens = collector!.tokenUsage(period: .total, now: time(1))
        XCTAssertEqual(tokens.cost.state, .billedPartial)
        XCTAssertEqual(tokens.lane.billingBackfillFiles, 1)
        XCTAssertTrue(tokens.lane.isUpdatingBilling)
        XCTAssertEqual(tokens.lane.billingBackfillPendingBytes, marker.boundary - midway.progress)
        let billedBeforeRestart = tokens.cost.billedCalls
        collector = nil
        collector = Collector(
            roots: fixture.home.roots, settings: settings, storeLocation: .directory(fixture.directory)
        )
        XCTAssertEqual(try fixture.store.billingBackfills()[key], midway)
        var previousProgress = midway.progress
        var passes = 1
        var more = true
        while more && passes < 12 {
            let result = collector!.runPass(now: time(TimeInterval(passes + 1)))
            more = result.moreWorkPending
            passes += 1
            if let remaining = try fixture.store.billingBackfills()[key] {
                XCTAssertGreaterThan(remaining.progress, previousProgress)
                XCTAssertLessThanOrEqual(remaining.progress - previousProgress,
                                         Int64(settings.maxBytesPerPass + settings.maxRecordBytes))
                previousProgress = remaining.progress
            }
        }
        XCTAssertFalse(more, "Backfill must finish in a bounded number of passes")
        XCTAssertGreaterThan(passes, 2)
        tokens = collector!.tokenUsage(period: .total, now: time(20))
        XCTAssertGreaterThan(tokens.cost.billedCalls, billedBeforeRestart)
        XCTAssertEqual(tokens.cost.state, .billed)
        XCTAssertEqual(tokens.cost.billedCalls, Int64(count))
        XCTAssertEqual(tokens.cost.billedNanoAiu, Int64(count) * 1_000_000_000)
        XCTAssertEqual(tokens.totals.calls, Int64(count))
        XCTAssertEqual(tokens.totals.displayedTokens, Int64(count) * 12)
        XCTAssertEqual(tokens.totals.billedTokens, Int64(count) * 12)
        XCTAssertEqual(tokens.toolCalls, Int64(count))
        XCTAssertEqual(tokens.lane.receipts, count)
        XCTAssertEqual(tokens.lane.billingBackfillFiles, 0)
        XCTAssertFalse(tokens.lane.isUpdatingBilling)
        XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
        XCTAssertEqual(try fixture.store.loadUsageLaneCursors()[key], cursor)
        XCTAssertEqual(try fixture.store.sessions().first?.records, sessionRecords)
        XCTAssertFalse(collector!.runPass(now: time(21)).committedNewData)
        // Even a forced marker replay must only resolve flags, never add again.
        try fixture.store.seedBillingBackfill()
        for index in 0..<12 {
            let replay = collector!.runPass(now: time(TimeInterval(22 + index)))
            XCTAssertFalse(replay.committedNewData)
            if !replay.moreWorkPending { break }
        }
        XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
        XCTAssertEqual(collector!.tokenUsage(period: .total, now: time(40)).cost, tokens.cost)
        XCTAssertEqual(try Data(contentsOf: fixture.source), original)
        for file in try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: file)
            for raw in ["SYNTHETIC_BILLING_API_", "SYNTHETIC_BILLING_USAGE_"] {
                XCTAssertNil(bytes.range(of: Data(raw.utf8)), "\(file.lastPathComponent) leaked a raw billing ID")
            }
        }
    }

    func testBillingBackfillRunsAtReceiptCapacityWithoutInsertingAnyReceipts() throws {
        let count = 100
        let fixture = try billingUpgradeFixture(count: count, padding: 4_000)
        try fixture.store.db.execute("""
        CREATE TRIGGER synthetic_no_backfill_receipts BEFORE INSERT ON usage_receipts
        BEGIN SELECT RAISE(ABORT, 'billing backfill must never insert receipts'); END;
        """)
        let before = try fixture.store.loadUsageLaneCursors()
        let collector = Collector(
            roots: fixture.home.roots,
            settings: MonitorSettings(maxRecordBytes: 8 << 10, maxBytesPerPass: 256 << 10),
            storeLocation: .directory(fixture.directory)
        )
        collector.usageReceiptCapacity = count
        let first = collector.runPass(now: time(1))
        var snapshot = collector.tokenUsage(period: .total, now: time(1))
        XCTAssertEqual(snapshot.lane.state, .pausedAtDedupeBound)
        XCTAssertGreaterThan(snapshot.cost.billedCalls, 0)
        XCTAssertEqual(snapshot.lane.billingBackfillFiles, 1)
        XCTAssertTrue(first.moreWorkPending, "A receipt-cap pause must still schedule progressing billing work")
        for index in 2..<10 {
            let pass = collector.runPass(now: time(TimeInterval(index)))
            if !pass.moreWorkPending { break }
        }
        snapshot = collector.tokenUsage(period: .total, now: time(10))
        XCTAssertEqual(snapshot.lane.state, .pausedAtDedupeBound)
        XCTAssertEqual(snapshot.cost.state, .billed)
        XCTAssertEqual(snapshot.cost.billedCalls, Int64(count))
        XCTAssertEqual(snapshot.totals.calls, Int64(count))
        XCTAssertEqual(snapshot.totals.displayedTokens, Int64(count) * 12)
        XCTAssertEqual(snapshot.lane.receipts, count)
        XCTAssertFalse(snapshot.lane.isUpdatingBilling)
        XCTAssertEqual(try fixture.store.loadUsageLaneCursors(), before)
        XCTAssertFalse(collector.runPass(now: time(11)).moreWorkPending)
    }

    func testBillingBackfillWaitsWhenOtherLanesConsumeThePassBudget() throws {
        let fixture = try billingUpgradeFixture()
        let before = try fixture.store.billingBackfills()
        try fixture.home.events("newer", (0..<100).map { _ in
            record("synthetic.padding", ["padding": String(repeating: "x", count: 4_000)])
        })
        try fixture.home.setModified(fixture.home.path(".copilot/session-state/newer/events.jsonl"), time(1))
        let collector = Collector(
            roots: fixture.home.roots,
            settings: MonitorSettings(maxRecordBytes: 8 << 10, maxBytesPerPass: 256 << 10),
            storeLocation: .directory(fixture.directory)
        )
        let first = collector.runPass(now: time(2))
        XCTAssertTrue(first.moreWorkPending)
        XCTAssertEqual(try fixture.store.billingBackfills(), before, "Billing can only spend leftover lane budget")
        XCTAssertEqual(collector.tokenUsage(period: .total, now: time(2)).lane.billingBackfillFiles, 1)
        for index in 3..<12 {
            if !collector.runPass(now: time(TimeInterval(index))).moreWorkPending { break }
        }
        XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
        XCTAssertEqual(collector.tokenUsage(period: .total, now: time(12)).cost.billedCalls, 2)
    }

    func testBillingUpgradeRewriteAndReplacementCompleteRearmedMarkersAndResolveDuplicatesOnce() throws {
        for replaceInode in [false, true] {
            let fixture = try billingUpgradeFixture()
            let key = "session-a/events.jsonl"
            let before = try XCTUnwrap(fixture.store.loadUsageLaneCursors()[key])
            let bytes = try jsonLines([billingRecord("1"), billingRecord("0"), billingRecord("new")])
            if replaceInode {
                let staged = try fixture.home.write("replacement.jsonl", bytes)
                try FileManager.default.removeItem(at: fixture.source)
                try FileManager.default.moveItem(at: staged, to: fixture.source)
            } else {
                let writer = try FileHandle(forWritingTo: fixture.source)
                try writer.truncate(atOffset: 0)
                try writer.write(contentsOf: bytes)
                try writer.close()
            }
            try fixture.home.setModified(fixture.source, time(1))
            let collector = Collector(
                roots: fixture.home.roots, settings: .default, storeLocation: .directory(fixture.directory)
            )
            _ = collector.runPass(now: time(2))
            let after = try XCTUnwrap(fixture.store.loadUsageLaneCursors()[key])
            XCTAssertEqual(after.cursor.generation, before.cursor.generation + 1)
            XCTAssertEqual(after.cursor.identity != before.cursor.identity, replaceInode)
            XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
            let tokens = collector.tokenUsage(period: .total, now: time(2))
            XCTAssertEqual(tokens.totals.calls, 3)
            XCTAssertEqual(tokens.totals.displayedTokens, 36)
            XCTAssertEqual(tokens.cost.billedCalls, 3)
            XCTAssertEqual(tokens.cost.billedNanoAiu, 3_000_000_000)
            XCTAssertEqual(tokens.toolCalls, 3)
            XCTAssertEqual(tokens.lane.receipts, 3)
            XCTAssertFalse(collector.runPass(now: time(3)).committedNewData)
        }
    }

    func testBillingBackfillDropsAgedAndMissingFilesWithoutReplayingThem() throws {
        for missing in [false, true] {
            let fixture = try billingUpgradeFixture()
            if missing {
                try FileManager.default.removeItem(at: fixture.source)
            } else {
                try fixture.home.setModified(fixture.source, time(-181 * 86_400))
            }
            let collector = Collector(
                roots: fixture.home.roots, settings: .default, storeLocation: .directory(fixture.directory)
            )
            let pass = collector.runPass(now: time(1))
            let tokens = collector.tokenUsage(period: .total, now: time(1))
            XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
            XCTAssertFalse(tokens.lane.isUpdatingBilling)
            XCTAssertFalse(pass.moreWorkPending)
            XCTAssertEqual(tokens.cost.billedCalls, 0)
            XCTAssertEqual(tokens.totals.calls, 2)
            XCTAssertEqual(tokens.totals.displayedTokens, 24)
            XCTAssertEqual(tokens.lane.receipts, 2)
            XCTAssertEqual(tokens.toolCalls, 2)
        }
    }

    func testLegacyCrossFileDuplicateCannotStealAnotherSessionsBillOrBlockItsOwnBill() throws {
        let home = try SyntheticHome()
        let a = billingRecord("owned-by-a", nano: 100_000_000_000)
        let b = billingRecord("owned-by-b", nano: 300_000_000_000)
        let sourceA = try home.events("session-a", [a])
        let sourceB = try home.events("session-b", [a, b])
        // Count A under session-a, B under session-b before the upgrade.
        try home.setModified(sourceA, time(1))
        let seed = home.collector(persistent: true)
        _ = seed.runPass(now: time(2))
        let directory = try legacyStore(home, version: "5")
        let store = try AggregateStore(location: .directory(directory))
        XCTAssertEqual(try store.usageReceiptCount(), 2)
        // The duplicate now appears first in the billing backfill's traversal.
        try home.setModified(sourceB, time(3))
        let collector = Collector(roots: home.roots, settings: .default, storeLocation: .directory(directory))
        _ = collector.runPass(now: time(4))
        let tokens = collector.tokenUsage(period: .total, now: time(4))
        XCTAssertTrue(try store.billingBackfills().isEmpty)
        XCTAssertEqual(tokens.totals.calls, 2)
        XCTAssertEqual(tokens.totals.displayedTokens, 24)
        XCTAssertEqual(tokens.lane.receipts, 2)
        XCTAssertEqual(tokens.cost.billedCalls, 2)
        XCTAssertEqual(tokens.cost.billedNanoAiu, 400_000_000_000)
        XCTAssertEqual(tokens.cost.state, .billed)
        XCTAssertEqual(tokens.sessions.first { $0.sessionKey == "session-a" }?.cost.billedNanoAiu, 100_000_000_000)
        XCTAssertEqual(tokens.sessions.first { $0.sessionKey == "session-b" }?.cost.billedNanoAiu, 300_000_000_000)
        XCTAssertFalse(collector.runPass(now: time(5)).committedNewData)
        XCTAssertEqual(collector.tokenUsage(period: .total, now: time(5)).cost, tokens.cost)
    }

    func testMutualDuplicateBillingDeadlockUsesFallbackAndKeepsTotalsExact() throws {
        let home = try SyntheticHome()
        let a = billingRecord("mutual-a", nano: 100_000_000_000)
        let b = billingRecord("mutual-b", nano: 300_000_000_000)
        try home.events("session-a", [a])
        try home.events("session-b", [b])
        let seed = home.collector(persistent: true)
        _ = seed.runPass(now: time(1))
        // Establish one owning row per session, then give each log the other
        // receipt first. Both logs now have two candidates for one free slot.
        let sourceA = try home.events("session-a", [b, a])
        let sourceB = try home.events("session-b", [a, b])
        try home.setModified(sourceA, time(2))
        try home.setModified(sourceB, time(3))
        _ = seed.runPass(now: time(4))
        let baseline = seed.tokenUsage(period: .total, now: time(4))
        XCTAssertEqual(baseline.totals.calls, 2)
        XCTAssertTrue(baseline.sessions.allSatisfy { $0.counts.calls == 1 })
        let directory = try legacyStore(home, version: "5")
        let store = try AggregateStore(location: .directory(directory))
        XCTAssertEqual(try store.billingBackfills().count, 2)
        try store.db.execute("""
        CREATE TABLE synthetic_fallback_arms(n INTEGER NOT NULL);
        INSERT INTO synthetic_fallback_arms VALUES(0);
        CREATE TRIGGER synthetic_trace_fallback AFTER UPDATE OF fallback ON billing_backfill
        WHEN NEW.fallback = 1 AND OLD.fallback = 0
        BEGIN UPDATE synthetic_fallback_arms SET n = n + 1; END;
        """)
        let collector = Collector(roots: home.roots, settings: .default, storeLocation: .directory(directory))
        let result = collector.runPass(now: time(5))
        let tokens = collector.tokenUsage(period: .total, now: time(5))
        try store.db.prepare("SELECT n FROM synthetic_fallback_arms").query {
            XCTAssertEqual($0.int(0), 1, "The mutually stalled markers must use one fallback sweep")
        }
        XCTAssertTrue(result.committedNewData)
        XCTAssertFalse(result.moreWorkPending)
        XCTAssertTrue(try store.billingBackfills().isEmpty)
        try store.db.prepare("SELECT COUNT(*) FROM billing_scan").query { XCTAssertEqual($0.int(0), 0) }
        XCTAssertEqual(tokens.cost.state, .billed)
        XCTAssertEqual(tokens.cost.billedCalls, 2)
        XCTAssertEqual(tokens.cost.billedNanoAiu, 400_000_000_000)
        XCTAssertEqual(tokens.cost.totalUSD, 4)
        XCTAssertEqual(tokens.totals.calls, 2)
        XCTAssertEqual(tokens.totals.displayedTokens, 24)
        XCTAssertEqual(tokens.totals.billedTokens, 24)
        XCTAssertEqual(tokens.toolCalls, 2)
        XCTAssertEqual(tokens.lane.receipts, 2)
        XCTAssertFalse(tokens.lane.isUpdatingBilling)
        // Mutual duplication is intrinsically ambiguous: session attribution
        // may swap, but no session slot or global receipt may be counted twice.
        XCTAssertTrue(tokens.sessions.allSatisfy { $0.counts.billedCalls == 1 })
        XCTAssertEqual(tokens.sessions.reduce(0) { $0 + $1.cost.billedNanoAiu }, 400_000_000_000)
        try store.db.prepare("SELECT COUNT(*) FROM usage_receipts WHERE billing IS NULL")
            .query { XCTAssertEqual($0.int(0), 0) }
        XCTAssertFalse(collector.runPass(now: time(6)).committedNewData)
        XCTAssertEqual(collector.tokenUsage(period: .total, now: time(6)).cost, tokens.cost)
        let restarted = Collector(roots: home.roots, settings: .default, storeLocation: .directory(directory))
        XCTAssertFalse(restarted.runPass(now: time(7)).committedNewData)
        XCTAssertEqual(restarted.tokenUsage(period: .total, now: time(7)).cost, tokens.cost)
    }

    func testBillingMarkerRestartsAtZeroOnRewriteOrReplacementBeforeBudgetAllowsAnotherSlice() throws {
        for replaceInode in [false, true] {
            let count = 160
            let fixture = try billingUpgradeFixture(count: count, padding: 4_000)
            let key = "session-a/events.jsonl"
            let collector = Collector(
                roots: fixture.home.roots,
                settings: MonitorSettings(maxRecordBytes: 8 << 10, maxBytesPerPass: 256 << 10),
                storeLocation: .directory(fixture.directory)
            )
            XCTAssertTrue(collector.runPass(now: time(1)).moreWorkPending)
            let midway = try XCTUnwrap(fixture.store.billingBackfills()[key])
            let oldLane = try XCTUnwrap(fixture.store.loadUsageLaneCursors()[key])
            XCTAssertGreaterThan(midway.progress, 0)
            XCTAssertGreaterThan(midway.claims, 0)
            XCTAssertLessThan(midway.progress, midway.boundary)
            let objects = (0..<count).reversed().map { billingRecord("\($0)", padding: 4_000) }
                + [billingRecord("rewrite-new", padding: 4_000)]
            let bytes = try jsonLines(objects)
            if replaceInode {
                let staged = try fixture.home.write("billing-replacement.jsonl", bytes)
                try FileManager.default.removeItem(at: fixture.source)
                try FileManager.default.moveItem(at: staged, to: fixture.source)
            } else {
                let writer = try FileHandle(forWritingTo: fixture.source)
                try writer.truncate(atOffset: 0)
                try writer.write(contentsOf: bytes)
                try writer.close()
            }
            try fixture.home.setModified(fixture.source, time(2))
            let pass = collector.runPass(now: time(3))
            let lane = try XCTUnwrap(fixture.store.loadUsageLaneCursors()[key])
            XCTAssertEqual(lane.cursor.generation, oldLane.cursor.generation + 1)
            XCTAssertEqual(lane.cursor.identity != oldLane.cursor.identity, replaceInode)
            // Both ingest lanes spend the small pass budget on the rewritten
            // log. Re-arming still happens, but billing must not read a slice.
            let rearmed = try XCTUnwrap(fixture.store.billingBackfills()[key],
                                       "A new generation must restart the marker, not delete it")
            XCTAssertEqual(rearmed.generation, lane.cursor.generation)
            XCTAssertEqual(rearmed.boundary, Int64(bytes.count))
            XCTAssertEqual(rearmed.progress, 0)
            XCTAssertEqual(rearmed.sweep, 0)
            XCTAssertEqual(rearmed.claims, 0)
            XCTAssertNil(rearmed.stallEpoch)
            XCTAssertFalse(rearmed.fallback)
            XCTAssertTrue(pass.moreWorkPending)
            let partial = collector.tokenUsage(period: .total, now: time(3))
            XCTAssertTrue(partial.lane.isUpdatingBilling)
            XCTAssertEqual(partial.cost.billedCalls, midway.claims, "Replayed lane duplicates do not resolve billing")
            var more = true
            for index in 4..<20 where more {
                more = collector.runPass(now: time(TimeInterval(index))).moreWorkPending
            }
            XCTAssertFalse(more)
            XCTAssertTrue(try fixture.store.billingBackfills().isEmpty)
            try fixture.store.db.prepare("SELECT COUNT(*) FROM billing_scan").query { XCTAssertEqual($0.int(0), 0) }
            let tokens = collector.tokenUsage(period: .total, now: time(20))
            XCTAssertEqual(tokens.cost.state, .billed)
            XCTAssertEqual(tokens.cost.billedCalls, Int64(count + 1))
            XCTAssertEqual(tokens.cost.billedNanoAiu, Int64(count + 1) * 1_000_000_000)
            XCTAssertEqual(tokens.totals.calls, Int64(count + 1))
            XCTAssertEqual(tokens.totals.displayedTokens, Int64(count + 1) * 12)
            XCTAssertEqual(tokens.lane.receipts, count + 1)
            XCTAssertEqual(tokens.toolCalls, Int64(count + 1))
            XCTAssertFalse(collector.runPass(now: time(21)).committedNewData)
        }
    }

    func testV3AndV4UpgradeBoundedBootstrapRestoresRecentSignalsWithoutDoubleCounting() throws {
        for version in ["3", "4"] {
            let home = try SyntheticHome()
            let early = background(call: "early-call", agent: "early-agent") + [
                try resume(agent: "early-agent")
            ]
            // Put the early link/evidence outside the bounded 256 KiB tail.
            let padding = (0..<90).map { _ in
                record("synthetic.padding", ["padding": String(repeating: "x", count: 4_000)])
            }
            let records = early + padding + background() + [
                try resume(),
                record("assistant.usage", ["inputTokens": 100, "outputTokens": 20]),
                usageRecord(["apiCallId": "upgrade-call", "inputTokens": 10, "outputTokens": 2])
            ]
            let source = try home.events("session-a", records)
            let seed = home.collector(persistent: true)
            var pass = seed.runPass(now: time(5))
            for _ in 0..<20 where pass.moreWorkPending { pass = seed.runPass(now: time(5)) }
            XCTAssertFalse(pass.moreWorkPending)
            let baseline = try session(pass.snapshot)
            XCTAssertEqual(baseline.followUpActiveInvocations, 2)
            XCTAssertEqual(seed.tokenUsage(period: .total, now: time(5)).totals.displayedTokens, 12)
            let directory = try legacyStore(home, version: version)
            let upgraded = try AggregateStore(location: .directory(directory))
            let marker = try XCTUnwrap(upgraded.followUpBootstraps()["session-a/events.jsonl"])
            XCTAssertEqual(marker.boundary, Int64(try Data(contentsOf: source).count))
            XCTAssertGreaterThan(marker.boundary, Collector.followUpBootstrapWindowBytes)
            XCTAssertTrue(try upgraded.followUps(sessionKey: "session-a").isEmpty)
            let before = try XCTUnwrap(upgraded.loadCursors()[syntheticCursorKey])
            let collector = Collector(roots: home.roots, settings: .default, storeLocation: .directory(directory))
            let restored = try session(collector.runPass(now: time(6)).snapshot)
            XCTAssertEqual(restored.followUpActiveInvocations, 1, "Only signals in the bounded tail are bootstrapped")
            XCTAssertEqual(restored.completedAgents.count, 1, "The out-of-window invocation is not resurrected")
            XCTAssertEqual(restored.records, baseline.records)
            XCTAssertEqual(restored.subagentSelfReportedTotal, baseline.subagentSelfReportedTotal)
            XCTAssertTrue(restored.invocations.allSatisfy { !$0.repeatedLifecycleRecords })
            XCTAssertEqual(restored.perCallUsage.first?.totals.input.sum, 100)
            XCTAssertEqual(restored.perCallUsage.first?.totals.output.sum, 20)
            let tokens = collector.tokenUsage(period: .total, now: time(6))
            XCTAssertEqual(tokens.totals.calls, 1)
            XCTAssertEqual(tokens.totals.displayedTokens, 12)
            XCTAssertEqual(tokens.lane.receipts, 1)
            XCTAssertTrue(try upgraded.followUpBootstraps().isEmpty)
            XCTAssertEqual(try upgraded.followUps(sessionKey: "session-a").count, 1)
            XCTAssertEqual(try upgraded.loadCursors()[syntheticCursorKey]?.offset, before.offset)
            XCTAssertEqual(try upgraded.loadCursors()[syntheticCursorKey]?.counters, before.counters)
            for row in try upgraded.invocations() {
                XCTAssertEqual(row.starts, 1)
                XCTAssertEqual(row.completions, 1)
                XCTAssertEqual(row.failures, 0)
            }
            var schemaVersion = ""
            try upgraded.db.prepare("SELECT value FROM meta WHERE key = 'schema_version'")
                .query { schemaVersion = $0.text(0) }
            XCTAssertEqual(schemaVersion, AggregateStore.schemaVersion)
            XCTAssertFalse(collector.runPass(now: time(7)).committedNewData)
            XCTAssertEqual(collector.tokenUsage(period: .total, now: time(7)).totals.displayedTokens, 12)
        }
    }

    private func upgradeFixture() throws -> (
        home: SyntheticHome, source: URL, directory: URL, store: AggregateStore, baseline: SessionSnapshot
    ) {
        let home = try SyntheticHome()
        let source = try home.events("session-a", background() + [
            try resume(), usageRecord(["apiCallId": "upgrade-call", "inputTokens": 10, "outputTokens": 2])
        ])
        let seed = home.collector(persistent: true)
        let baseline = try session(seed.runPass(now: time(5)).snapshot)
        try assertActive(baseline, evidenceAt: time(4))
        let directory = try legacyStore(home, version: "4")
        let store = try AggregateStore(location: .directory(directory))
        XCTAssertEqual(try store.followUpBootstraps().count, 1)
        XCTAssertTrue(try store.followUps(sessionKey: "session-a").isEmpty)
        return (home, source, directory, store, baseline)
    }

    func testUpgradeBootstrapDropsOldMTimeMarkerWithoutActivatingOrReplaying() throws {
        let fixture = try upgradeFixture()
        let before = try XCTUnwrap(fixture.store.loadCursors()[syntheticCursorKey])
        try fixture.home.setModified(fixture.source, time(-600))
        let collector = Collector(roots: fixture.home.roots, settings: .default,
                                  storeLocation: .directory(fixture.directory))
        let result = collector.runPass(now: time(6))
        let value = try session(result.snapshot)
        XCTAssertEqual(value.activeInvocations, 0)
        XCTAssertEqual(value.completedAgents.count, 1)
        XCTAssertEqual(value.records, fixture.baseline.records)
        XCTAssertFalse(result.committedNewData)
        XCTAssertTrue(try fixture.store.followUpBootstraps().isEmpty)
        XCTAssertTrue(try fixture.store.followUps(sessionKey: "session-a").isEmpty)
        XCTAssertEqual(try fixture.store.loadCursors()[syntheticCursorKey]?.offset, before.offset)
        XCTAssertEqual(try fixture.store.loadCursors()[syntheticCursorKey]?.counters, before.counters)
        XCTAssertEqual(collector.tokenUsage(period: .total, now: time(6)).totals.displayedTokens, 12)
    }

    func testUpgradeBootstrapSkipsReplacedOrTruncatedFilesAndRescansNewGenerationExactlyOnce() throws {
        for differentIdentity in [true, false] {
            let fixture = try upgradeFixture()
            let before = try XCTUnwrap(fixture.store.loadCursors()[syntheticCursorKey])
            var replacementRecords = [
                usageRecord(["apiCallId": "upgrade-call", "inputTokens": 10, "outputTokens": 2])
            ]
            if differentIdentity {
                // Longer than the old boundary: exercise identity mismatch,
                // not the boundary > size branch.
                replacementRecords.append(record("synthetic.padding", ["padding": String(repeating: "x", count: 2_000)]))
            }
            let replacement = try jsonLines(replacementRecords)
            if differentIdentity {
                XCTAssertGreaterThan(Int64(replacement.count), before.offset)
                let staged = try fixture.home.write("replacement.jsonl", replacement)
                try FileManager.default.removeItem(at: fixture.source)
                try FileManager.default.moveItem(at: staged, to: fixture.source)
            } else {
                XCTAssertLessThan(Int64(replacement.count), before.offset)
                let writer = try FileHandle(forWritingTo: fixture.source)
                defer { try? writer.close() }
                try writer.truncate(atOffset: 0)
                try writer.write(contentsOf: replacement)
            }
            let collector = Collector(roots: fixture.home.roots, settings: .default,
                                      storeLocation: .directory(fixture.directory))
            let result = collector.runPass(now: time(6))
            let value = try session(result.snapshot)
            XCTAssertTrue(try fixture.store.followUpBootstraps().isEmpty)
            XCTAssertTrue(try fixture.store.followUps(sessionKey: "session-a").isEmpty,
                          "Old source signals must not activate a retained invocation")
            XCTAssertEqual(value.activeInvocations, 0)
            XCTAssertEqual(value.records, fixture.baseline.records + Int64(replacementRecords.count))
            XCTAssertEqual(value.completedAgents.count, 1)
            XCTAssertFalse(value.invocations.first?.repeatedLifecycleRecords ?? true)
            let after = try XCTUnwrap(fixture.store.loadCursors()[syntheticCursorKey])
            XCTAssertEqual(after.generation, before.generation + 1)
            XCTAssertEqual(after.offset, Int64(replacement.count), "New source is re-read from zero through EOF")
            XCTAssertEqual(after.counters.records, replacementRecords.count)
            XCTAssertEqual(after.identity != before.identity, differentIdentity)
            let tokens = collector.tokenUsage(period: .total, now: time(6))
            XCTAssertEqual(tokens.totals.calls, 1)
            XCTAssertEqual(tokens.totals.displayedTokens, 12, "Replayed usage is deduplicated against v4 receipts")
            XCTAssertEqual(tokens.lane.receipts, 1)
            XCTAssertEqual(tokens.lane.counters.duplicates, 1)
            XCTAssertFalse(collector.runPass(now: time(7)).committedNewData)
            XCTAssertEqual(try fixture.store.sessions().first?.records, value.records)
            XCTAssertEqual(try fixture.store.invocations().first?.starts, 1)
            XCTAssertEqual(try fixture.store.invocations().first?.completions, 1)
        }
    }

    func testUpgradeBootstrapWithZeroRemainingBudgetKeepsMarkerUntilNextPass() throws {
        let fixture = try upgradeFixture()
        let marker = try XCTUnwrap(fixture.store.followUpBootstraps()["session-a/events.jsonl"])
        let before = try XCTUnwrap(fixture.store.loadCursors()[syntheticCursorKey])
        // The session root receives half of a 256 KiB pass. This newer file
        // consumes that share exactly before the upgraded session is visited.
        let share = 128 << 10
        var blank = Data(repeating: 0x20, count: share - 1)
        blank.append(0x0A)
        let preceding = try fixture.home.write(".copilot/session-state/preceding/events.jsonl", blank)
        try fixture.home.setModified(preceding, time(5))
        let collector = Collector(
            roots: fixture.home.roots, settings: MonitorSettings(maxRecordBytes: 256 << 10, maxBytesPerPass: 256 << 10),
            storeLocation: .directory(fixture.directory)
        )
        _ = collector.runPass(now: time(6))
        XCTAssertEqual(try fixture.store.loadCursors()[
            CursorKey(kind: .sessionEvents, relativePath: "preceding/events.jsonl")
        ]?.offset, Int64(share), "The earlier file must exhaust the session-root budget")
        let deferred = try XCTUnwrap(fixture.store.followUpBootstraps()["session-a/events.jsonl"])
        XCTAssertEqual(deferred.boundary, marker.boundary)
        XCTAssertEqual(deferred.generation, marker.generation)
        XCTAssertTrue(try fixture.store.followUps(sessionKey: "session-a").isEmpty)
        XCTAssertEqual(try fixture.store.loadCursors()[syntheticCursorKey]?.offset, before.offset)
        XCTAssertEqual(try fixture.store.loadCursors()[syntheticCursorKey]?.counters, before.counters)
        XCTAssertEqual(try fixture.store.sessions().first?.records, fixture.baseline.records)
        let next = collector.runPass(now: time(7))
        let restored = try XCTUnwrap(next.snapshot.sessions.first { $0.key == "session-a" })
        try assertActive(restored, evidenceAt: time(4))
        XCTAssertTrue(try fixture.store.followUpBootstraps().isEmpty)
        XCTAssertEqual(restored.records, fixture.baseline.records)
    }

    func testUpgradeBootstrapThenAppendedIdleOrLaterResumeInSameOrSeparatePass() throws {
        for samePass in [false, true] {
            for close in [false, true] {
                let fixture = try upgradeFixture()
                let collector = Collector(roots: fixture.home.roots, settings: .default,
                                          storeLocation: .directory(fixture.directory))
                if !samePass {
                    try assertActive(try session(collector.runPass(now: time(6)).snapshot), evidenceAt: time(4))
                    XCTAssertTrue(try fixture.store.followUpBootstraps().isEmpty)
                }
                let appended: [String: Any]
                if close {
                    appended = notification(at: 8)
                } else {
                    appended = try resume(at: 8)
                }
                try fixture.home.append(fixture.source, jsonLines([appended]))
                let value = try session(collector.runPass(now: time(9)).snapshot)
                if close {
                    XCTAssertEqual(value.activeInvocations, 0)
                    XCTAssertEqual(value.completedAgents.count, 1)
                    let state = try XCTUnwrap(fixture.store.followUps(sessionKey: "session-a").values.first)
                    XCTAssertFalse(state.pending)
                    XCTAssertEqual(state.closeAt, time(8))
                } else {
                    try assertActive(value, evidenceAt: time(8))
                }
                XCTAssertEqual(value.records, fixture.baseline.records + 1)
                XCTAssertTrue(try fixture.store.followUpBootstraps().isEmpty)
                XCTAssertEqual(try fixture.store.loadCursors()[syntheticCursorKey]?.offset,
                               Int64(try Data(contentsOf: fixture.source).count))
                XCTAssertEqual(try fixture.store.invocations().first?.starts, 1)
                XCTAssertEqual(try fixture.store.invocations().first?.completions, 1)
                XCTAssertEqual(collector.tokenUsage(period: .total, now: time(9)).totals.calls, 1)
                XCTAssertEqual(collector.tokenUsage(period: .total, now: time(9)).totals.displayedTokens, 12)
                XCTAssertFalse(collector.runPass(now: time(10)).committedNewData)
            }
        }
    }

    func testFailedInvocationResumesInActiveAreaAndReturnsToProblemsAfterIdle() throws {
        let home = try SyntheticHome()
        var records = background()
        records[2]["type"] = "subagent.failed"
        let source = try home.events("session-a", records)
        let collector = home.collector(persistent: true)
        let failed = try session(collector.runPass(now: time(2)).snapshot)
        XCTAssertEqual(failed.problemAgents.count, 1)
        XCTAssertEqual(failed.invocations.first?.state, .failed)
        try home.append(source, jsonLines([try resume()]))
        let result = collector.runPass(now: time(5))
        let active = try session(result.snapshot)
        XCTAssertEqual(active.invocations.first?.state, .failed, "The overlay never changes lifecycle")
        XCTAssertEqual(active.activeAgents.count, 1)
        XCTAssertTrue(active.problemAgents.isEmpty)
        XCTAssertTrue(active.completedAgents.isEmpty)
        XCTAssertEqual(active.activeAgents.first?.followUp?.lastEvidenceAt, time(4))
        XCTAssertEqual(result.snapshot.followUpActiveInvocations, 1)
        try home.append(source, jsonLines([notification(at: 6)]))
        let idle = try session(collector.runPass(now: time(7)).snapshot)
        XCTAssertEqual(idle.activeInvocations, 0)
        XCTAssertEqual(idle.problemAgents.count, 1)
        XCTAssertEqual(idle.problemAgents.first?.state, .failed)
        let store = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertEqual(try store.invocations().first?.starts, 1)
        XCTAssertEqual(try store.invocations().first?.failures, 1)
        XCTAssertEqual(try store.invocations().first?.completions, 0)
    }

    func testSameRawAgentAndCallIDsAreIsolatedAcrossSessions() throws {
        let home = try SyntheticHome()
        let first = try home.events("session-a", background() + [try resume()])
        let second = try home.events("session-b", background())
        let collector = home.collector(persistent: true)
        let initial = collector.runPass(now: time(5))
        XCTAssertEqual(initial.snapshot.followUpActiveInvocations, 1)
        XCTAssertEqual(initial.snapshot.sessions.first { $0.key == "session-a" }?.activeInvocations, 1)
        XCTAssertEqual(initial.snapshot.sessions.first { $0.key == "session-b" }?.activeInvocations, 0)
        try home.append(second, jsonLines([notification(at: 6)]))
        let unrelatedClose = collector.runPass(now: time(7))
        XCTAssertEqual(unrelatedClose.snapshot.sessions.first { $0.key == "session-a" }?.activeInvocations, 1)
        try home.append(second, jsonLines([try resume(at: 8)]))
        try home.append(first, jsonLines([notification(at: 9)]))
        let switched = collector.runPass(now: time(10))
        XCTAssertEqual(switched.snapshot.followUpActiveInvocations, 1)
        XCTAssertEqual(switched.snapshot.sessions.first { $0.key == "session-a" }?.activeInvocations, 0)
        XCTAssertEqual(switched.snapshot.sessions.first { $0.key == "session-b" }?.activeInvocations, 1)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let a = try XCTUnwrap(store.followUps(sessionKey: "session-a").first)
        let b = try XCTUnwrap(store.followUps(sessionKey: "session-b").first)
        XCTAssertNotEqual(a.key.agentDigest, b.key.agentDigest)
        XCTAssertNotEqual(a.value.callDigest, b.value.callDigest)
        XCTAssertFalse(a.value.pending)
        XCTAssertTrue(b.value.pending)
    }

    func testResumeBeforeLinkIsRetainedUntilLaterParentCallLinkArrives() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", background(tagged: false) + [try resume()])
        let collector = home.collector(persistent: true)
        let unlinked = try session(collector.runPass(now: time(5)).snapshot)
        XCTAssertEqual(unlinked.activeInvocations, 0)
        XCTAssertEqual(unlinked.completedAgents.count, 1)
        // An older activity record provides the missing link but is not
        // itself valid post-terminal activity. The prior resume must survive.
        try home.append(source, jsonLines([
            record("assistant.turn_start", ["parentToolCallId": call], at: 0, agent: agent)
        ]))
        try assertActive(try session(collector.runPass(now: time(6)).snapshot), evidenceAt: time(4))
    }

    func testWriteAgentWhileStillOpenDoesNotCreateFollowUpAfterLaterCompletion() throws {
        let home = try SyntheticHome()
        let initial = Array(background().prefix(2)) + [try resume(at: 1)]
        let source = try home.events("session-a", initial)
        let collector = home.collector()
        let open = try session(collector.runPass(now: time(1)).snapshot)
        XCTAssertEqual(open.openInvocations, 1)
        XCTAssertEqual(open.activeInvocations, 1)
        XCTAssertEqual(open.followUpActiveInvocations, 0)
        try home.append(source, jsonLines([
            record("subagent.completed", ["toolCallId": call, "totalTokens": 42], at: 2, agent: agent)
        ]))
        let completed = try session(collector.runPass(now: time(3)).snapshot)
        XCTAssertEqual(completed.activeInvocations, 0)
        XCTAssertEqual(completed.completedAgents.count, 1)
        XCTAssertNil(completed.invocations.first?.followUp)
        XCTAssertFalse(completed.invocations.first?.repeatedLifecycleRecords ?? true)
    }

    func testBootstrapMarkerDeletionFailureRollsBackSignalsAndRetriesAtEOF() throws {
        let home = try SyntheticHome()
        try home.events("session-a", background() + [try resume()])
        _ = home.collector(persistent: true).runPass(now: time(5))
        let directory = try legacyStore(home, version: "4")
        let store = try AggregateStore(location: .directory(directory))
        try store.db.execute("""
        CREATE TRIGGER synthetic_bootstrap_failure BEFORE DELETE ON followup_bootstrap
        BEGIN SELECT RAISE(ABORT, 'synthetic bootstrap marker failure'); END;
        """)
        let collector = Collector(roots: home.roots, settings: .default, storeLocation: .directory(directory))
        let failed = try session(collector.runPass(now: time(6)).snapshot)
        XCTAssertEqual(failed.activeInvocations, 0)
        XCTAssertTrue(try store.followUps(sessionKey: "session-a").isEmpty)
        XCTAssertEqual(try store.followUpBootstraps().count, 1)
        XCTAssertEqual(failed.records, 4)
        try store.db.execute("DROP TRIGGER synthetic_bootstrap_failure")
        try assertActive(try session(collector.runPass(now: time(7)).snapshot), evidenceAt: time(4))
        XCTAssertTrue(try store.followUpBootstraps().isEmpty)
        XCTAssertEqual(try store.sessions().first?.records, 4)
        XCTAssertEqual(try store.invocations().first?.starts, 1)
        XCTAssertEqual(try store.invocations().first?.completions, 1)
    }
}
