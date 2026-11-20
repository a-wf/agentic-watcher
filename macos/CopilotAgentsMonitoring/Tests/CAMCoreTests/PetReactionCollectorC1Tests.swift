import Foundation
import XCTest
@testable import CAMCore

// Uses only the existing disposable-home and SQLite-trigger seams.
// Never opens actual user logs, starts CollectorService, or adds test hooks.
final class PetReactionCollectorC1Tests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!

    private func record(
        _ type: String, data: [String: Any] = [:], agent: Any? = nil, at offset: TimeInterval = 0
    ) -> [String: Any] {
        var result = event(type, data, timestamp: ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)))
        if let agent { result["agentId"] = agent }
        return result
    }

    private func completion(
        agent: String = "synthetic-agent", call: String = "synthetic-call", at offset: TimeInterval = 0
    ) -> [String: Any] {
        record("subagent.completed", data: ["toolCallId": call], agent: agent, at: offset)
    }

    private func linkedStart(agent: String = "synthetic-agent", call: String = "synthetic-call") -> [String: Any] {
        record("subagent.started", data: ["toolCallId": call], agent: agent)
    }

    private func notification(
        agent: String = "synthetic-agent", kind: String = "agent_completed", at offset: TimeInterval = 1
    ) -> [String: Any] {
        record("system.notification", data: [
            "kind": ["type": kind, "agentId": agent], "prompt": "SYNTHETIC_NOTIFICATION_NOT_FOR_DISK"
        ], at: offset)
    }

    private func reactions(_ result: PassResult) -> [PetReaction] { result.snapshot.petActivity.reactions }

    func testFirstReadSuppressesFreshHistoryThenTrueLiveAppendReactsOnce() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start"), completion()])
        let collector = home.collector()
        let history = collector.runPass(now: now)
        XCTAssertEqual(history.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertTrue(reactions(history).isEmpty, "Fresh record timestamps do not make the first read live")
        try home.append(source, jsonLines([completion(agent: "new-live-agent", call: "new-live-call", at: 1)]))
        let live = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(reactions(live), [.init(kind: .subagentCompleted, at: now.addingTimeInterval(1), token: 1)])
        let unchanged = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(reactions(unchanged), reactions(live))
        XCTAssertEqual(unchanged.snapshot.sessions.first?.records, 3)
    }

    func testRestartUnchangedEOFCanEstablishBoundaryForSubsequentTrueLiveAppend() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start"), completion()])
        var original: Collector? = home.collector(persistent: true)
        XCTAssertTrue(reactions(try XCTUnwrap(original).runPass(now: now)).isEmpty)
        original = nil
        let restarted = home.collector(persistent: true)
        let unchanged = restarted.runPass(now: now.addingTimeInterval(1))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertTrue(reactions(unchanged).isEmpty)
        XCTAssertEqual(unchanged.snapshot.sessions.first?.records, 2)
        try home.append(source, jsonLines([completion(agent: "post-restart-agent", call: "post-restart-call", at: 2)]))
        let live = restarted.runPass(now: now.addingTimeInterval(2))
        XCTAssertEqual(reactions(live).map(\.token), [1])
        XCTAssertEqual(reactions(live).first?.at, now.addingTimeInterval(2))
        XCTAssertFalse(restarted.runPass(now: now.addingTimeInterval(3)).committedNewData)
    }

    func testFirstChangedFileReadAfterRestartIsHistoryButNextAppendIsLive() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start")])
        var original: Collector? = home.collector(persistent: true)
        _ = try XCTUnwrap(original).runPass(now: now)
        original = nil
        try home.append(source, jsonLines([completion(agent: "while-stopped", call: "stopped-call", at: 1)]))
        let restarted = home.collector(persistent: true)
        let changed = restarted.runPass(now: now.addingTimeInterval(2))
        XCTAssertTrue(changed.committedNewData)
        XCTAssertTrue(reactions(changed).isEmpty, "The first changed read in a new process has no live proof")
        XCTAssertEqual(changed.snapshot.sessions.first?.records, 2)
        try home.append(source, jsonLines([completion(agent: "after-catch-up", call: "caught-up-call", at: 3)]))
        XCTAssertEqual(reactions(restarted.runPass(now: now.addingTimeInterval(3))).map(\.token), [1])
    }

    func testRootMalformedUnlinkedIdleAndFailureRecordsAreNotCompletionReactions() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start", at: -1), linkedStart()])
        let collector = home.collector()
        _ = collector.runPass(now: now)
        var malformedNotification = notification()
        malformedNotification["agentId"] = NSNull()
        let ignored = [
            record("subagent.completed", data: ["toolCallId": "root-call"], at: 1),
            record("subagent.completed", data: ["toolCallId": "bad-agent-call"], agent: NSNull(), at: 1),
            record("subagent.completed", data: ["toolCallId": NSNull()], agent: "bad-call-agent", at: 1),
            record("subagent.completed", agent: "missing-call-agent", at: 1),
            notification(agent: "unlinked-agent"), notification(kind: "agent_idle"),
            malformedNotification,
            record("subagent.failed", data: ["toolCallId": "failed-call"], agent: "failed-agent", at: 1)
        ]
        try home.append(source, jsonLines(ignored))
        let result = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertTrue(reactions(result).isEmpty)
        XCTAssertEqual(result.snapshot.petActivity.summary(now: now.addingTimeInterval(1)).count(.working), 1)
        XCTAssertEqual(result.snapshot.petActivity.summary(now: now.addingTimeInterval(1)).count(.closed), 0)
        // A rejected notification must not prevent a later explicit, valid completion.
        try home.append(source, jsonLines([completion(agent: "unlinked-agent", call: "now-explicit", at: 2)]))
        XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(2))).map(\.token), [1])
    }

    func testNotificationsRequireAnUnconflictedLinkFromStoredStateOrTheCommittedSlice() throws {
        for mode in ["stored-link", "same-slice-link", "conflicting-link", "unlinked"] {
            let home = try SyntheticHome()
            var initial = [record("session.start")]
            if mode == "stored-link" || mode == "conflicting-link" { initial.append(linkedStart()) }
            let source = try home.events("session-a", initial)
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: now)
            var appended: [[String: Any]] = []
            if mode == "same-slice-link" { appended.append(linkedStart()) }
            if mode == "conflicting-link" { appended.append(linkedStart(call: "different-call")) }
            appended.append(notification())
            try home.append(source, jsonLines(appended))
            let result = collector.runPass(now: now.addingTimeInterval(1))
            XCTAssertEqual(reactions(result).count, mode == "stored-link" || mode == "same-slice-link" ? 1 : 0, mode)
        }
    }

    func testMixedNotificationLifecycleDedupAndNewerWriteAgentRearmReachSnapshots() throws {
        for notificationFirst in [false, true] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", [record("session.start"), linkedStart()])
            let collector = home.collector()
            _ = collector.runPass(now: now)
            let lifecycle = completion(at: 1)
            let notified = notification(at: 1)
            try home.append(source, jsonLines(notificationFirst ? [notified, lifecycle] : [lifecycle, notified]))
            let first = collector.runPass(now: now.addingTimeInterval(1))
            XCTAssertEqual(reactions(first).map(\.token), [1], "notificationFirst=\(notificationFirst)")
            try home.append(source, jsonLines([notified, lifecycle]))
            XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(2))).map(\.token), [1])
            try home.append(source, jsonLines([
                record("tool.execution_start", data: [
                    "toolName": "write_agent", "arguments": ["agent_id": "synthetic-agent", "message": "SYNTHETIC_RESUME"]
                ], at: 3),
                notification(at: 4), completion(at: 4)
            ]))
            let resumed = collector.runPass(now: now.addingTimeInterval(4))
            XCTAssertEqual(reactions(resumed).map(\.token), [1, 2])
            XCTAssertEqual(resumed.snapshot.petActivity.summary(now: now.addingTimeInterval(4)).count(.working), 1,
                           "Acknowledging a child must not end root work")
            let presentation = PetActivityResolver.resolve(
                frame: resumed.snapshot.petActivity, generatedAt: resumed.snapshot.generatedAt,
                pollIntervalSeconds: 10, now: now.addingTimeInterval(4), acknowledgesCompletions: true
            )
            XCTAssertEqual(presentation.state, .running)
        }
    }

    func testSameRawAgentAndCallAcrossSessionsAndDistinctAgentsDoNotDedupEachOther() throws {
        let home = try SyntheticHome()
        let a = try home.events("session-a", [record("session.start")])
        let b = try home.events("session-b", [record("session.start")])
        let collector = home.collector()
        _ = collector.runPass(now: now)
        try home.append(a, jsonLines([completion(at: 1), completion(agent: "second-agent", call: "second-call", at: 1)]))
        try home.append(b, jsonLines([completion(at: 1)]))
        let result = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(reactions(result).map(\.token), [1, 2, 3])
        XCTAssertEqual(result.snapshot.sessions.count, 2)
        XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(2))).map(\.token), [1, 2, 3])
    }

    func testFailedLiveCommitPublishesNothingAndRetryReactsExactlyOnceWithoutPersistence() throws {
        for table in ["cursors", "subagent_followups"] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", [record("session.start")])
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: now)
            let store = try AggregateStore(location: .directory(home.storeURL))
            let before = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
            let beforeFollowUps = try store.followUps(sessionKey: "session-a")
            try store.db.execute("""
            CREATE TRIGGER synthetic_reaction_commit_failure BEFORE INSERT ON \(table)
            BEGIN SELECT RAISE(ABORT, 'synthetic reaction commit failure'); END;
            """)
            let rawAgent = "SYNTHETIC_REACTION_RAW_AGENT_NOT_FOR_DISK"
            let rawCall = "SYNTHETIC_REACTION_RAW_CALL_NOT_FOR_DISK"
            try home.append(source, jsonLines([
                completion(agent: rawAgent, call: rawCall, at: 1),
                notification(agent: rawAgent, at: 1)
            ]))
            let failed = collector.runPass(now: now.addingTimeInterval(1))
            guard case .writeFailed = failed.snapshot.store else {
                return XCTFail("Expected injected write failure for \(table)")
            }
            XCTAssertTrue(failed.snapshot.petActivity.ingestionPaused)
            XCTAssertTrue(reactions(failed).isEmpty, table)
            XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.offset, before.offset)
            XCTAssertEqual(try store.followUps(sessionKey: "session-a"), beforeFollowUps)
            XCTAssertEqual(failed.snapshot.sessions.first?.records, 1)
            try store.db.execute("DROP TRIGGER synthetic_reaction_commit_failure")
            let retry = collector.runPass(now: now.addingTimeInterval(2))
            XCTAssertFalse(retry.snapshot.petActivity.ingestionPaused)
            XCTAssertEqual(reactions(retry), [.init(kind: .subagentCompleted, at: now.addingTimeInterval(2), token: 1)], table)
            XCTAssertEqual(retry.snapshot.sessions.first?.records, 3)
            XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.offset, Int64(try Data(contentsOf: source).count))
            let unchanged = collector.runPass(now: now.addingTimeInterval(3))
            XCTAssertFalse(unchanged.committedNewData)
            XCTAssertEqual(reactions(unchanged), reactions(retry))
            let restarted = home.collector(persistent: true).runPass(now: now.addingTimeInterval(4))
            XCTAssertTrue(reactions(restarted).isEmpty, "Reactions and tokens are not persisted")
            var tables: [String] = []
            try store.db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").query { tables.append($0.text(0)) }
            XCTAssertFalse(tables.contains { $0.lowercased().contains("pet") })
            for file in try FileManager.default.contentsOfDirectory(at: home.storeURL, includingPropertiesForKeys: nil)
                where !file.hasDirectoryPath {
                let bytes = try Data(contentsOf: file)
                for sentinel in [rawAgent, rawCall, "SYNTHETIC_NOTIFICATION_NOT_FOR_DISK"] {
                    XCTAssertNil(bytes.range(of: Data(sentinel.utf8)), "\(table): \(sentinel)")
                }
            }
        }
    }

    func testRotationAndInPlaceRewriteSuppressNewGenerationThenAllowNextAppend() throws {
        for rotate in [false, true] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", [record("session.start"), completion()])
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: now)
            if rotate {
                try FileManager.default.moveItem(at: source, to: home.path("synthetic-rotated-log"))
            }
            try home.events("session-a", [
                record("session.start"), completion(agent: "generation-agent", call: "generation-call", at: 1)
            ])
            let replacement = collector.runPass(now: now.addingTimeInterval(1))
            XCTAssertTrue(reactions(replacement).isEmpty, "rotate=\(rotate)")
            XCTAssertEqual(replacement.snapshot.coverage.first { $0.kind == .sessionEvents }?.generationResets, 1)
            try home.append(source, jsonLines([completion(agent: "next-live-agent", call: "next-live-call", at: 2)]))
            XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(2))).map(\.token), [1], "rotate=\(rotate)")
        }
    }

    func testSameIdentityRediscoveryDoesNotReuseTheOldLiveBoundary() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start")])
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: now)
        let parked = home.path("synthetic-undiscovered-log")
        try FileManager.default.moveItem(at: source, to: parked)
        let missing = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(missing.snapshot.sessions.first?.readState, .sourceNotPresent)
        try home.append(parked, jsonLines([completion(agent: "while-undiscovered", call: "undiscovered-call", at: 2)]))
        try FileManager.default.moveItem(at: parked, to: source)
        let rediscovered = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertEqual(rediscovered.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertTrue(reactions(rediscovered).isEmpty, "A missed listing breaks in-process live proof even if the inode survives")
        // Let any erroneous reaction expire, so the next assertion independently
        // checks that catching up re-establishes live proof.
        try home.append(source, jsonLines([completion(agent: "after-rediscovery", call: "rediscovered-call", at: 33)]))
        let live = collector.runPass(now: now.addingTimeInterval(33))
        XCTAssertEqual(reactions(live).count, 1)
        XCTAssertEqual(reactions(live).first?.at, now.addingTimeInterval(33))
    }

    func testUnavailableSessionRootRestorationInvalidatesEveryFilesLiveProof() throws {
        let home = try SyntheticHome()
        let a = try home.events("session-a", [record("session.start")])
        let b = try home.events("session-b", [record("session.start")])
        let collector = home.collector(persistent: true)
        let initial = collector.runPass(now: now)
        XCTAssertEqual(initial.snapshot.sessions.count, 2)
        XCTAssertTrue(initial.snapshot.sessions.allSatisfy { $0.readState == .caughtUp })
        XCTAssertTrue(reactions(initial).isEmpty)

        // Rename only this test-owned root, preserving both log identities.
        // This exercises SourceRoots.open failure, not an available root's
        // complete enumeration with a missing individual file.
        let root = home.path(".copilot/session-state")
        let parked = home.path("synthetic-unavailable-session-root")
        try FileManager.default.moveItem(at: root, to: parked)
        let unavailable = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(unavailable.snapshot.coverage.first { $0.kind == .sessionEvents }?.rootStatus, .missing)
        XCTAssertTrue(reactions(unavailable).isEmpty)
        for session in ["session-a", "session-b"] {
            try home.append(parked.appendingPathComponent("\(session)/events.jsonl"), jsonLines([
                completion(agent: "\(session)-while-unavailable", call: "\(session)-unavailable-call", at: 2)
            ]))
        }
        try FileManager.default.moveItem(at: parked, to: root)
        let restored = collector.runPass(now: now.addingTimeInterval(3))
        XCTAssertEqual(restored.snapshot.coverage.first { $0.kind == .sessionEvents }?.rootStatus, .available)
        XCTAssertTrue(restored.snapshot.sessions.allSatisfy { $0.readState == .caughtUp })
        XCTAssertTrue(reactions(restored).isEmpty, "Unavailable root must invalidate all old live proofs, even for preserved inodes")

        try home.append(a, jsonLines([completion(agent: "a-after-restoration", call: "a-restored-call", at: 4)]))
        try home.append(b, jsonLines([completion(agent: "b-after-restoration", call: "b-restored-call", at: 4)]))
        let live = collector.runPass(now: now.addingTimeInterval(4))
        XCTAssertEqual(reactions(live).map(\.token), [1, 2])
        XCTAssertTrue(reactions(live).allSatisfy { $0.at == now.addingTimeInterval(4) })
        let unchanged = collector.runPass(now: now.addingTimeInterval(5))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(reactions(unchanged), reactions(live))
    }

    func testBoundedBackfillNeverReactsUntilHistoryHasActuallyCaughtUp() throws {
        let home = try SyntheticHome()
        // The reader may overrun a slice by one max-sized record. Lower that
        // existing setting and keep each inert record below it, so the fixture
        // cannot fit in one slice merely because the default is 1 MiB.
        let padding = record("synthetic.inert", data: ["padding": String(repeating: "x", count: 3_500)])
        let source = try home.events("session-a", [record("session.start")]
            + Array(repeating: padding, count: 192)
            + [completion(agent: "backfilled-agent", call: "backfilled-call")])
        let collector = home.collector(settings: .init(
            maxRecordBytes: MonitorSettings.recordBytesRange.lowerBound,
            maxBytesPerPass: MonitorSettings.bytesPerPassRange.lowerBound
        ))
        var caughtUp = false
        var passes = 0
        for index in 0..<8 {
            let result = collector.runPass(now: now.addingTimeInterval(Double(index)))
            passes += 1
            XCTAssertTrue(reactions(result).isEmpty, "Historical slice \(index) must not react")
            if result.snapshot.sessions.first?.readState == .caughtUp {
                caughtUp = true
                break
            }
        }
        XCTAssertTrue(caughtUp, "Synthetic history must fit the bounded pass limit")
        XCTAssertGreaterThan(passes, 1, "This fixture must exercise multiple slices")
        guard caughtUp else { return }
        try home.append(source, jsonLines([completion(agent: "after-backfill", call: "after-backfill-call", at: 10)]))
        XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(10))).map(\.token), [1])
    }

    func testFinishingAnAlreadyObservedPartialHistoricalRecordIsNotATrueLiveAppend() throws {
        let home = try SyntheticHome()
        let completedLine = try jsonLines([completion(agent: "partial-history", call: "partial-call")])
        let prefix = completedLine.dropLast() // Complete JSON, but not yet newline-terminated.
        let source = try home.write(".copilot/session-state/session-a/events.jsonl",
                                    try jsonLines([record("session.start")]) + Data(prefix))
        let collector = home.collector(persistent: true)
        let first = collector.runPass(now: now)
        XCTAssertEqual(first.snapshot.sessions.first?.readState, .pendingTail(bytes: Int64(prefix.count)))
        XCTAssertTrue(reactions(first).isEmpty)
        XCTAssertTrue(reactions(collector.runPass(now: now.addingTimeInterval(1))).isEmpty)
        try home.append(source, Data([0x0A]))
        let finishedHistory = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertEqual(finishedHistory.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertTrue(reactions(finishedHistory).isEmpty,
                      "Only a trailing delimiter is new; the completion record was already present on first read")
        try home.append(source, jsonLines([completion(agent: "after-partial-history", call: "after-partial-call", at: 33)]))
        let live = collector.runPass(now: now.addingTimeInterval(33))
        XCTAssertEqual(reactions(live).count, 1)
        XCTAssertEqual(reactions(live).first?.at, now.addingTimeInterval(33))
    }
}
