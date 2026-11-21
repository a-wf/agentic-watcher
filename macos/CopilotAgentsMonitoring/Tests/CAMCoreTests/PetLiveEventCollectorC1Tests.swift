import Foundation
import XCTest
@testable import CAMCore

// Reuses the existing disposable-home, bounded-reader and SQLite seams.
// No current-user roots, service, model, network, or changes to earlier lots.
final class PetLiveEventCollectorC1Tests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!

    private func record(
        _ type: String, at offset: TimeInterval = 0, child: String? = nil
    ) -> [String: Any] {
        var object = event(type, [
            "toolCallId": "synthetic-call-\(child ?? "root")",
            "prompt": "SYNTHETIC_CONTENT_NEVER_IN_A_LIVE_EVENT"
        ], timestamp: ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)))
        if let child { object["agentId"] = child }
        return object
    }

    private func live(_ result: PassResult) -> [PetLiveEvent] { result.snapshot.petActivity.liveEvents }

    func testLiveRoleJoinsWithinQuietGapAreDistinctPerSessionAndResetOnlyAfterExpiryOrClear() {
        var log = PetLiveEventLog()
        func start(_ name: String, session: String, at seconds: TimeInterval) {
            let date = now.addingTimeInterval(seconds)
            var object = record("subagent.started", at: seconds, child: "synthetic-child")
            object["data"] = ["toolCallId": "synthetic-call", "agentName": name]
            var observer = PetLiveActivityObserver()
            observer.observe(object, now: date)
            log.apply(observer, sessionKey: session, now: date)
        }
        start("coder", session: "a", at: 0)
        start("reviewer", session: "a", at: 1)
        XCTAssertEqual(log.events.map(\.kind), [.workStarted, .subagentActive, .subagentActive])
        XCTAssertEqual(log.events.compactMap(\.agentRole), [.other, .review],
                       "A reviewer joining recent unknown work is a new role signal")
        let firstJoin = log.events
        start("test-reviewer", session: "a", at: 2)
        XCTAssertEqual(log.events, firstJoin, "Same role, even with a different exact name, is suppressed")
        start("planner", session: "a", at: 3)
        XCTAssertEqual(log.events.last?.agentRole, .planTest)
        let knownJoins = log.events
        start("senior-coder", session: "a", at: 4)
        XCTAssertEqual(log.events, knownJoins, "Unknown roles add nothing during recent child activity")

        start("reviewer", session: "b", at: 5)
        XCTAssertEqual(Array(log.events.suffix(2)).map(\.kind), [.workAdded, .subagentActive])
        XCTAssertEqual(log.events.last?.agentRole, .review, "Session a cannot suppress session b's role")
        let independent = log.events
        start("reviewer", session: "b", at: 6)
        XCTAssertEqual(log.events, independent)

        // A repeat updates that role's quiet-gap anchor. At exactly 60 s
        // from the last repeat the role is still suppressed, despite other
        // roles keeping the session active; it re-emits just beyond it.
        start("planner", session: "a", at: 61)
        let beforeBoundary = log.events.filter { $0.agentRole == .review && $0.at >= now.addingTimeInterval(61) }
        start("reviewer", session: "a", at: 62)
        XCTAssertEqual(log.events.filter { $0.agentRole == .review && $0.at >= now.addingTimeInterval(61) },
                       beforeBoundary)
        start("planner", session: "a", at: 122)
        start("reviewer", session: "a", at: 122.001)
        XCTAssertEqual(log.events.last?.agentRole, .review)
        XCTAssertEqual(log.events.last?.at, now.addingTimeInterval(122.001))
        let nextToken = (log.events.last?.token ?? 0) + 1
        log.prune(now: now.addingTimeInterval(183))
        XCTAssertTrue(log.events.isEmpty)
        start("reviewer", session: "a", at: 183)
        XCTAssertEqual(log.events.map(\.kind), [.workStarted, .subagentActive])
        XCTAssertEqual(log.events.last?.agentRole, .review, "Prune also releases role/session suppression")
        XCTAssertEqual(log.events.first?.token, nextToken)
        let lastToken = log.events.last?.token ?? 0
        log.removeAll()
        start("planner", session: "a", at: 184)
        XCTAssertEqual(log.events.map(\.kind), [.workStarted, .subagentActive])
        XCTAssertEqual(log.events.last?.agentRole, .planTest)
        XCTAssertEqual(log.events.first?.token, lastToken + 1, "Clear removes suppression, never reuses anonymous tokens")
    }

    func testLiveLinkedStructuredAgentTypesAreAnonymousAndNonStartsCannotInferThem() throws {
        let cases: [(Any?, PetAgentRole)] = [
            ("reviewer", .review), ("test-reviewer", .review),
            ("tester", .planTest), ("planner", .planTest),
            ("Reviewer", .other), ("code-review", .other), ("senior-coder", .other),
            (nil, .other), (NSNull(), .other), (["agent_type": "reviewer"], .other)
        ]
        for (name, role) in cases {
            let home = try SyntheticHome()
            let source = try home.events("session-a", [record("session.start", at: -1)])
            let collector = home.collector()
            XCTAssertTrue(live(collector.runPass(now: now)).isEmpty)
            var data: [String: Any] = [
                "toolCallId": "SYNTHETIC_PRIVATE_CALL",
                "agentDisplayName": "reviewer", "agentDescription": "tester",
                "prompt": "SYNTHETIC_PRIVATE_PROMPT", "agent_type": "reviewer"
            ]
            if let name { data["agentName"] = name }
            var start = event("subagent.started", data,
                              timestamp: ISO8601DateFormatter().string(from: now.addingTimeInterval(1)))
            start["agentId"] = "SYNTHETIC_PRIVATE_AGENT"
            try home.append(source, jsonLines([start, start]))
            let observed = live(collector.runPass(now: now.addingTimeInterval(1)))
            XCTAssertEqual(observed.map(\.kind), [.workStarted, .subagentActive])
            XCTAssertEqual(observed.filter { $0.kind == .subagentActive }.map(\.agentRole), [role])
            var log = PetActivityLog()
            log.observeLiveEvents(observed)
            XCTAssertEqual(log.entries.last?.event, .observedSubagent(role))
            let text = log.entries.map { "\($0.event.title) \($0.event.detail)" }.joined()
            for forbidden in ["SYNTHETIC_PRIVATE", "reviewer", "test-reviewer", "tester", "planner"] {
                XCTAssertFalse(text.contains(forbidden), text)
            }
            let repeatPass = collector.runPass(now: now.addingTimeInterval(2))
            XCTAssertEqual(live(repeatPass), observed, "An unchanged log cannot replay a role")

            // A tool event may carry the same instance/call/name, but is not
            // a subagent.started type and must not promote unknown to review.
            start["type"] = "tool.execution_start"
            start["timestamp"] = ISO8601DateFormatter().string(from: now.addingTimeInterval(63))
            try home.append(source, jsonLines([start]))
            let tool = live(collector.runPass(now: now.addingTimeInterval(63)))
            XCTAssertEqual(tool.last?.agentRole, .other)
        }
    }

    func testIncompleteUnlinkedAndHistoricalAgentTypesFailClosed() throws {
        let invalidLinks: [Any?] = [nil, NSNull(), 123, "", ["id": "synthetic"]]
        for link in invalidLinks {
            var data: [String: Any] = ["agentName": "reviewer", "agentDescription": "SYNTHETIC_PRIVATE"]
            if let link { data["toolCallId"] = link }
            var object = event("subagent.started", data)
            object["agentId"] = "synthetic-child"
            var observer = PetLiveActivityObserver()
            observer.observe(object, now: now)
            XCTAssertEqual(observer.signals, [.work(child: true, role: .other)])
        }
        for attribution in [NSNull(), 123, "", ["id": "synthetic"]] as [Any] {
            var object = event("subagent.started", ["toolCallId": "synthetic-call", "agentName": "reviewer"])
            object["agentId"] = attribution
            var observer = PetLiveActivityObserver()
            observer.observe(object, now: now)
            XCTAssertTrue(observer.signals.isEmpty, "Malformed instance identity cannot be correlated")
        }
        var missingInstance = PetLiveActivityObserver()
        missingInstance.observe(event("subagent.started", ["toolCallId": "synthetic-call", "agentName": "reviewer"]), now: now)
        XCTAssertEqual(missingInstance.signals, [.work(child: false)], "No instance identity: never a classified helper")

        let home = try SyntheticHome()
        var historical = record("subagent.started", child: "synthetic-child")
        historical["data"] = ["toolCallId": "synthetic-call", "agentName": "reviewer"]
        let source = try home.events("session-a", [historical])
        let collector = home.collector()
        XCTAssertTrue(live(collector.runPass(now: now)).isEmpty)
        // A later live tool event cannot turn a historical start's name
        // into live review evidence, even for the same call and agent.
        historical["type"] = "tool.execution_start"
        historical["timestamp"] = ISO8601DateFormatter().string(from: now.addingTimeInterval(63))
        try home.append(source, jsonLines([historical]))
        XCTAssertEqual(live(collector.runPass(now: now.addingTimeInterval(63))).last?.agentRole, .other)
    }

    func testFreshFirstReadIncludingANewLogNeverEmitsButCommittedAppendDoes() throws {
        let home = try SyntheticHome()
        let a = try home.events("session-a", [record("session.start")])
        let collector = home.collector()
        let first = collector.runPass(now: now)
        XCTAssertEqual(first.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertTrue(live(first).isEmpty)

        try home.append(a, jsonLines([record("assistant.turn_start", at: 1)]))
        let append = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(live(append), [.init(kind: .workStarted, at: now.addingTimeInterval(1), token: 1)])

        let b = try home.events("session-b", [
            record("session.start", at: 2), record("tool.execution_start", at: 2),
            record("subagent.started", at: 2, child: "new-log-child")
        ])
        let discovery = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertEqual(discovery.snapshot.sessions.count, 2)
        XCTAssertEqual(live(discovery), live(append), "A log created after launch still has a historical first read")
        try home.append(b, jsonLines([record("tool.execution_start", at: 3, child: "new-log-child")]))
        XCTAssertEqual(live(collector.runPass(now: now.addingTimeInterval(3))), live(append),
                       "Fresh historical work suppresses a false new workload")
    }

    func testRecordOrderCompletionLastAndRepeatedWorkAfterQuietGaps() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start", at: -1)])
        let collector = home.collector()
        XCTAssertTrue(live(collector.runPass(now: now)).isEmpty)
        // Work must be newer than the opening: factual activity deliberately
        // resolves equal timestamps toward opened, even with live work events.
        try home.append(source, jsonLines([
            record("subagent.completed", at: 1, child: "completed-child"),
            record("session.resume", at: 0), record("tool.execution_start", at: 1),
            record("subagent.started", at: 1, child: "working-child"),
            record("session.resume", at: 0)
        ]))
        let first = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(live(first).map(\.kind), [.sessionOpened, .workStarted, .subagentActive, .subagentCompleted])
        XCTAssertEqual(live(first).map(\.token), [1, 2, 3, 4])
        XCTAssertTrue(live(first).allSatisfy { $0.at == now.addingTimeInterval(1) })
        XCTAssertEqual(first.snapshot.petActivity.summary(now: now.addingTimeInterval(1)).count(.working), 1)
        XCTAssertEqual(Set(Mirror(reflecting: try XCTUnwrap(live(first).first)).children.compactMap(\.label)),
                       ["kind", "at", "token", "agentRole"])

        try home.append(source, jsonLines([
            record("tool.execution_start", at: 2), record("tool.execution_start", at: 2, child: "working-child")
        ]))
        XCTAssertEqual(live(collector.runPass(now: now.addingTimeInterval(2))), live(first))
        for (offset, token) in [(63.0, UInt64(5)), (124.0, UInt64(6))] {
            try home.append(source, jsonLines([record("assistant.turn_start", at: offset)]))
            let repeated = collector.runPass(now: now.addingTimeInterval(offset))
            XCTAssertEqual(live(repeated), [.init(kind: .workStarted, at: now.addingTimeInterval(offset), token: token)])
            XCTAssertEqual(live(collector.runPass(now: now.addingTimeInterval(offset + 0.5))), live(repeated))
        }
    }

    func testFreshObservedWorkInAnotherSessionProducesAddedNotStarted() throws {
        let home = try SyntheticHome()
        let a = try home.events("session-a", [
            record("session.start", at: -1), record("assistant.turn_start"),
            record("subagent.started", child: "historical-child")
        ])
        let b = try home.events("session-b", [record("session.start", at: -1)])
        let collector = home.collector()
        XCTAssertTrue(live(collector.runPass(now: now)).isEmpty)
        try home.append(b, jsonLines([record("subagent.started", at: 1, child: "live-child")]))
        let added = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(live(added).map(\.kind), [.workAdded, .subagentActive])
        XCTAssertEqual(added.snapshot.petActivity.summary(now: now.addingTimeInterval(1)).count(.working), 2)
        try home.append(a, jsonLines([record("tool.execution_start", at: 2, child: "historical-child")]))
        XCTAssertEqual(live(collector.runPass(now: now.addingTimeInterval(2))), live(added),
                       "Observed child work is scoped to its own session and suppresses a repeat there")
    }

    func testRewriteAndSameIdentityRediscoveryRebaselineFreshWork() throws {
        for rewrite in [true, false] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", [record("session.start")])
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: now)
            if rewrite {
                try home.events("session-a", [
                    record("session.resume", at: 1), record("subagent.started", at: 1, child: "history")
                ])
            } else {
                let parked = home.path("synthetic-parked")
                try FileManager.default.moveItem(at: source, to: parked)
                XCTAssertEqual(collector.runPass(now: now.addingTimeInterval(1)).snapshot.sessions.first?.readState,
                               .sourceNotPresent)
                try home.append(parked, jsonLines([record("subagent.started", at: 1, child: "history")]))
                try FileManager.default.moveItem(at: parked, to: source)
            }
            let history = collector.runPass(now: now.addingTimeInterval(2))
            XCTAssertEqual(history.snapshot.sessions.first?.readState, .caughtUp)
            XCTAssertTrue(live(history).isEmpty, "rewrite=\(rewrite)")
            try home.append(source, jsonLines([record("tool.execution_start", at: 3, child: "history")]))
            XCTAssertTrue(live(collector.runPass(now: now.addingTimeInterval(3))).isEmpty,
                          "Recent work on rediscovery/rewrite is observed, not emitted")
            try home.append(source, jsonLines([record("assistant.turn_start", at: 64)]))
            XCTAssertEqual(live(collector.runPass(now: now.addingTimeInterval(64))).map(\.kind), [.workStarted])
        }
    }

    func testHistoricalPartialWorkLineCannotBecomeNewWorkWhenOnlyItsDelimiterArrives() throws {
        let home = try SyntheticHome()
        let partial = Data(try jsonLines([record("assistant.turn_start")]).dropLast())
        let source = try home.write(".copilot/session-state/session-a/events.jsonl",
                                    try jsonLines([record("session.start", at: -1)]) + partial)
        let collector = home.collector(persistent: true)
        let first = collector.runPass(now: now)
        XCTAssertEqual(first.snapshot.sessions.first?.readState, .pendingTail(bytes: Int64(partial.count)))
        XCTAssertTrue(live(first).isEmpty)
        XCTAssertTrue(live(collector.runPass(now: now.addingTimeInterval(1))).isEmpty)
        try home.append(source, Data([0x0A]))
        let finished = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertEqual(finished.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertTrue(live(finished).isEmpty, "The work record, unlike its newline, was already present")
        try home.append(source, jsonLines([record("assistant.turn_start", at: 63)]))
        XCTAssertEqual(live(collector.runPass(now: now.addingTimeInterval(63))).map(\.kind), [.workStarted])
    }

    func testBoundedBackfillNeverPublishesEvenFreshWorkUntilLiveAppend() throws {
        let home = try SyntheticHome()
        let padding = event("synthetic.inert", ["padding": String(repeating: "x", count: 3_500)])
        let source = try home.events("session-a", [record("session.start")]
            + Array(repeating: padding, count: 192)
            + [record("assistant.turn_start"), record("subagent.started", child: "backfilled")])
        let collector = home.collector(settings: .init(
            maxRecordBytes: MonitorSettings.recordBytesRange.lowerBound,
            maxBytesPerPass: MonitorSettings.bytesPerPassRange.lowerBound
        ))
        var passes = 0
        var caughtUp = false
        for index in 0..<8 {
            let result = collector.runPass(now: now.addingTimeInterval(Double(index)))
            passes += 1
            XCTAssertTrue(live(result).isEmpty, "Historical slice \(index)")
            if result.snapshot.sessions.first?.readState == .caughtUp { caughtUp = true; break }
        }
        XCTAssertGreaterThan(passes, 1)
        XCTAssertTrue(caughtUp)
        guard caughtUp else { return }
        try home.append(source, jsonLines([record("assistant.turn_start", at: 63)]))
        XCTAssertEqual(live(collector.runPass(now: now.addingTimeInterval(63))).map(\.kind), [.workStarted])
    }

    func testFollowUpBootstrapReplaysNoLiveEventsOrActivityCounts() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [
            record("session.start", at: -1), record("assistant.turn_start"),
            record("subagent.started", child: "bootstrap-child")
        ])
        var original: Collector? = home.collector(persistent: true)
        let initial = try XCTUnwrap(original).runPass(now: now)
        original = nil
        let store = try AggregateStore(location: .directory(home.storeURL))
        try store.seedFollowUpBootstrap()
        XCTAssertEqual(try store.followUpBootstraps().count, 1, "Seed the existing upgrade-marker seam")
        let before = try store.loadCursors()[syntheticCursorKey]
        let restarted = home.collector(persistent: true)
        let bootstrap = restarted.runPass(now: now.addingTimeInterval(1))
        XCTAssertTrue(try store.followUpBootstraps().isEmpty)
        XCTAssertTrue(live(bootstrap).isEmpty)
        XCTAssertEqual(bootstrap.snapshot.sessions.first?.records, initial.snapshot.sessions.first?.records)
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey], before)
        try home.append(source, jsonLines([record("assistant.turn_start", at: 63)]))
        XCTAssertEqual(live(restarted.runPass(now: now.addingTimeInterval(63))).map(\.kind), [.workStarted])
    }

    func testFailedSlicePublishesNoWorkAndRetryCommitsTheSequenceExactlyOnce() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start", at: -1)])
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: now)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let before = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
        try store.db.execute("""
        CREATE TRIGGER synthetic_live_commit_failure BEFORE INSERT ON cursors
        BEGIN SELECT RAISE(ABORT, 'synthetic live event commit failure'); END;
        """)
        try home.append(source, jsonLines([
            record("assistant.turn_start", at: 1), record("subagent.started", at: 1, child: "retry-child")
        ]))
        let failed = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertTrue(failed.snapshot.petActivity.ingestionPaused)
        XCTAssertTrue(live(failed).isEmpty)
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey], before)
        XCTAssertEqual(failed.snapshot.petActivity.summary(now: now.addingTimeInterval(1)).count(.working), 0)
        try store.db.execute("DROP TRIGGER synthetic_live_commit_failure")
        let retry = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertFalse(retry.snapshot.petActivity.ingestionPaused)
        XCTAssertEqual(live(retry).map(\.kind), [.workStarted, .subagentActive])
        XCTAssertEqual(live(retry).map(\.token), [1, 2])
        XCTAssertTrue(live(retry).allSatisfy { $0.at == now.addingTimeInterval(2) })
        XCTAssertEqual(retry.snapshot.sessions.first?.records, 3)
        let unchanged = collector.runPass(now: now.addingTimeInterval(3))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(live(unchanged), live(retry))
    }

    func testIdleNoiseShutdownAndInactivityNeverFabricateCompletion() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [
            record("session.start", at: -1), record("assistant.turn_start")
        ])
        let collector = home.collector()
        _ = collector.runPass(now: now)
        try home.append(source, jsonLines([
            record("assistant.turn_end", at: 1),
            event("system.notification", ["kind": ["type": "agent_idle", "agentId": "synthetic-child"]]),
            record("subagent.failed", at: 1, child: "synthetic-child")
        ]))
        let noise = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertTrue(live(noise).isEmpty)
        XCTAssertEqual(noise.snapshot.petActivity.summary(now: now.addingTimeInterval(1)).count(.working), 1)
        let expired = collector.runPass(now: now.addingTimeInterval(601))
        XCTAssertTrue(live(expired).isEmpty)
        XCTAssertTrue(expired.snapshot.petActivity.reactions.isEmpty)
        XCTAssertEqual(expired.snapshot.petActivity.summary(now: now.addingTimeInterval(601)).count(.expired), 1)
        try home.append(source, jsonLines([record("session.shutdown", at: 602)]))
        let closed = collector.runPass(now: now.addingTimeInterval(602))
        XCTAssertTrue(live(closed).isEmpty)
        XCTAssertTrue(closed.snapshot.petActivity.reactions.isEmpty)
        XCTAssertEqual(closed.snapshot.petActivity.summary(now: now.addingTimeInterval(602)).count(.closed), 1)
    }
}
