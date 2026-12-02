import Foundation
import XCTest
@testable import CAMCore

final class PetActivityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func record(_ type: String, at: Date?, child: Bool = false) -> [String: Any] {
        var object: [String: Any] = ["type": type, "data": ["privateSyntheticPayload": "IGNORED_PET_DATA"]]
        if let at { object["timestamp"] = ISO8601DateFormatter().string(from: at) }
        if child { object["agentId"] = "synthetic-child" }
        return object
    }

    func testWorkingExpiryAt600SecondsIsNotAnObservedTurnEnd() {
        let marks = PetSessionActivityMarks(rootWork: now, latestEvent: now)
        XCTAssertEqual(marks.state(now: now.addingTimeInterval(599.999)), .working)
        XCTAssertEqual(marks.state(now: now.addingTimeInterval(600)), .expired,
                       "Work must expire when at least 600 seconds pass, not require a 601st second")
        XCTAssertEqual(marks.state(now: now.addingTimeInterval(601)), .expired)
        XCTAssertNil(marks.rootTurnEnd)
        XCTAssertNil(marks.rootShutdown)
        XCTAssertTrue(PetActivitySignals.verified.rootTurnEndTypes.isEmpty,
                      "Known integration gap: no production root turn-end record has been verified")
    }

    func testInjectedObservedTurnEndMakesIdleWithoutClosingAndNewerWorkResumes() {
        var signals = PetActivitySignals.verified
        signals.rootTurnEndTypes = ["synthetic.root-turn-end"] // Never a claimed production signal.
        var observer = PetActivityObserver(signals: signals)
        observer.observe(record("session.start", at: now.addingTimeInterval(-30)), now: now)
        observer.observe(record("assistant.turn_start", at: now.addingTimeInterval(-20)), now: now)
        observer.observe(record("synthetic.root-turn-end", at: now.addingTimeInterval(-10), child: true), now: now)
        XCTAssertEqual(observer.marks.state(now: now), .working, "Child completion must not end the root turn")
        observer.observe(record("synthetic.root-turn-end", at: now.addingTimeInterval(-10)), now: now)
        XCTAssertEqual(observer.marks.state(now: now), .idle)
        XCTAssertNil(observer.marks.rootShutdown)
        observer.observe(record("tool.execution_start", at: now.addingTimeInterval(-5)), now: now)
        XCTAssertEqual(observer.marks.state(now: now), .working)
        observer.observe(record("session.shutdown", at: now), now: now)
        XCTAssertEqual(observer.marks.state(now: now), .closed)
        XCTAssertEqual(observer.marks.rootTurnEnd, now.addingTimeInterval(-10),
                       "Shutdown is separate from a turn end")
    }

    func testRootReopeningMustBeStrictlyNewerAndChildrenCannotOpenOrClose() {
        for reverse in [false, true] {
            let records = [
                record("session.shutdown", at: now.addingTimeInterval(-10)),
                record("session.resume", at: now.addingTimeInterval(-5)),
                record("tool.execution_start", at: now.addingTimeInterval(-1), child: true)
            ]
            var observer = PetActivityObserver()
            for item in reverse ? Array(records.reversed()) : records { observer.observe(item, now: now) }
            XCTAssertEqual(observer.marks.state(now: now), .working)
        }
        var closed = PetActivityObserver()
        closed.observe(record("session.shutdown", at: now), now: now)
        for type in ["session.start", "session.resume", "session.shutdown"] {
            closed.observe(record(type, at: now.addingTimeInterval(1), child: true), now: now)
        }
        closed.observe(record("tool.execution_start", at: now.addingTimeInterval(1), child: true), now: now)
        closed.observe(record("session.resume", at: now), now: now)
        XCTAssertEqual(closed.marks.state(now: now), .closed)
        closed.observe(record("assistant.turn_start", at: now.addingTimeInterval(2)), now: now)
        XCTAssertEqual(closed.marks.state(now: now), .working)
        let tie = PetSessionActivityMarks(rootOpening: now, rootWork: now, rootTurnEnd: now, latestEvent: now)
        XCTAssertEqual(tie.state(now: now), .idle, "Ties resolve to the less active state")
    }

    func testUndatedShutdownFutureSkewUnclassifiedRecordsAndAgentKeyPresence() {
        var projection = PetActivityProjection()
        var first = PetActivityObserver()
        first.observe(record("assistant.turn_start", at: now.addingTimeInterval(-10)), now: now)
        projection.commit(first, sessionKey: "synthetic", now: now)
        var shutdown = PetActivityObserver()
        shutdown.observe(record("session.shutdown", at: nil), now: now)
        projection.commit(shutdown, sessionKey: "synthetic", now: now)
        XCTAssertEqual(projection.sessions["synthetic"]?.state(now: now), .closed)
        var reopen = PetActivityObserver()
        reopen.observe(record("session.resume", at: now), now: now)
        projection.commit(reopen, sessionKey: "synthetic", now: now)
        XCTAssertEqual(projection.sessions["synthetic"]?.state(now: now), .opened)
        var ignored = PetActivityObserver()
        ignored.observe(record("assistant.usage", at: now), now: now)
        ignored.observe(record("assistant.turn_end", at: now), now: now)
        ignored.observe(record("assistant.turn_start", at: now.addingTimeInterval(121)), now: now)
        ignored.observe(record("assistant.turn_start", at: nil), now: now)
        var nullAgent = record("session.start", at: now); nullAgent["agentId"] = NSNull()
        ignored.observe(nullAgent, now: now)
        XCTAssertTrue(ignored.isEmpty, "Unknown types, invalid dates, and child openings cannot fabricate activity")
        ignored.observe(record("assistant.turn_start", at: now.addingTimeInterval(120)), now: now)
        XCTAssertEqual(ignored.marks.rootWork, now.addingTimeInterval(120))
    }

    func testProjectionBoundsRetentionSeedsAndAnonymousMultiSessionSummary() {
        var projection = PetActivityProjection()
        for index in 0...PetActivityProjection.maxSessions {
            var observer = PetActivityObserver()
            observer.observe(record("assistant.turn_start", at: now.addingTimeInterval(-Double(index))), now: now)
            projection.commit(observer, sessionKey: "synthetic-\(index)", now: now)
        }
        XCTAssertEqual(projection.sessions.count, 512)
        XCTAssertNil(projection.sessions["synthetic-512"])
        let bounded = projection.frame(now: now, seeds: [], ingestionPaused: false)
        XCTAssertEqual(bounded.sessions.count, 256)
        projection.prune(now: now.addingTimeInterval(3_601))
        XCTAssertTrue(projection.sessions.isEmpty)
        let seeds = [
            PetActivityProjection.Seed(sessionKey: "open", lifecycle: .init(latestOpeningAt: now)),
            PetActivityProjection.Seed(sessionKey: "closed", lifecycle: .init(
                latestOpeningAt: now.addingTimeInterval(-2), latestShutdownAt: now, shutdownObserved: true
            )),
            PetActivityProjection.Seed(sessionKey: "old", lifecycle: .init(latestOpeningAt: now.addingTimeInterval(-3_601)))
        ]
        let frame = projection.frame(now: now, seeds: seeds, ingestionPaused: false)
        XCTAssertEqual(frame.sessions.count, 2)
        XCTAssertEqual(frame.summary(now: now).count(.opened), 1)
        XCTAssertEqual(frame.summary(now: now).count(.closed), 1)
        XCTAssertEqual(frame.summary(now: now).count(.working), 0,
                       "Restart seeds contain lifecycle, not invented historic work")
        projection.removeAll()
        XCTAssertTrue(projection.sessions.isEmpty)
    }

    func testResolverPrioritiesPausedStaleAndIdleDoNotConflateTimeoutWithCompletion() {
        XCTAssertEqual(PetActivityResolver.resolve(frame: nil, generatedAt: nil, pollIntervalSeconds: 10, now: now).state, .waiting)
        var frame = PetActivityFrame(sessions: [
            .init(rootWork: now, latestEvent: now),
            .init(rootOpening: now, latestEvent: now),
            .init(rootTurnEnd: now, latestEvent: now)
        ], ingestionPaused: false)
        func resolve(_ generatedAt: Date) -> PetActivityPresentation {
            PetActivityResolver.resolve(frame: frame, generatedAt: generatedAt, pollIntervalSeconds: 10, now: now)
        }
        XCTAssertEqual(resolve(now).state, .running)
        XCTAssertTrue(resolve(now).detail.contains("turn ends are not a verified log signal"))
        frame.ingestionPaused = true
        XCTAssertEqual(resolve(now.addingTimeInterval(-1_000)).state, .failed)
        frame.ingestionPaused = false
        XCTAssertEqual(resolve(now.addingTimeInterval(-121)).headline, "Watcher data stale")
        XCTAssertEqual(resolve(now.addingTimeInterval(-120)).state, .running)
        XCTAssertEqual(PetActivityResolver.staleAfter(pollIntervalSeconds: 120), 390)
        frame.sessions.removeFirst()
        XCTAssertEqual(resolve(now).state, .waving)
        frame.sessions.removeFirst()
        XCTAssertEqual(resolve(now).headline, "Idle")
        frame.sessions = [.init(rootWork: now.addingTimeInterval(-601), latestEvent: now.addingTimeInterval(-601))]
        XCTAssertEqual(resolve(now).headline, "No recent activity")
        XCTAssertFalse(resolve(now).detail.contains("verified turn end"))
    }
}

final class PetCollectorIntegrationTests: XCTestCase {
    func testActivityOnlyAppearsAfterCommitRetryAndDoesNotPersistRawPayloadOrPetTables() throws {
        let home = try SyntheticHome()
        let timestamp = ISO8601DateFormatter().string(from: home.now.addingTimeInterval(-1))
        let source = try home.events("synthetic-pet-session", [
            event("session.start", timestamp: timestamp),
            event("assistant.turn_start", ["privateSyntheticPayload": "PRIVATE_PET_PAYLOAD_NOT_FOR_DISK"])
        ])
        let original = try Data(contentsOf: source)
        let collector = home.collector(persistent: true)
        let store = try AggregateStore(location: .directory(home.storeURL))
        try store.db.execute("""
        CREATE TRIGGER synthetic_pet_commit_failure BEFORE INSERT ON cursors
        WHEN NEW.source_kind = 'session-events'
        BEGIN SELECT RAISE(ABORT, 'synthetic pet commit failure'); END;
        """)
        let failed = collector.runPass(now: home.now).snapshot
        guard case .writeFailed = failed.store else { return XCTFail("Expected injected commit failure") }
        XCTAssertTrue(failed.petActivity.ingestionPaused)
        XCTAssertTrue(failed.petActivity.sessions.isEmpty)
        XCTAssertTrue(try store.loadCursors().isEmpty)
        try store.db.execute("DROP TRIGGER synthetic_pet_commit_failure")
        let retried = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(retried.snapshot.petActivity.ingestionPaused)
        XCTAssertEqual(retried.snapshot.petActivity.summary(now: home.now).count(.working), 1)
        XCTAssertFalse(collector.runPass(now: home.now.addingTimeInterval(2)).committedNewData)
        var tables: [String] = []
        try store.db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").query { tables.append($0.text(0)) }
        XCTAssertFalse(tables.contains { $0.lowercased().contains("pet") })
        let persistedFiles = try FileManager.default.contentsOfDirectory(at: home.storeURL, includingPropertiesForKeys: nil)
        for file in persistedFiles where !file.hasDirectoryPath {
            XCTAssertFalse(try Data(contentsOf: file).range(of: Data("PRIVATE_PET_PAYLOAD_NOT_FOR_DISK".utf8)) != nil)
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
        let restarted = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(3))
        XCTAssertFalse(restarted.committedNewData)
        XCTAssertEqual(restarted.snapshot.petActivity.summary(now: home.now).count(.working), 0,
                       "Work marks must be memory only; only root lifecycle is reconstructed")
        XCTAssertEqual(restarted.snapshot.petActivity.summary(now: home.now).count(.opened), 1)
    }

    func testResetSuccessClearsActivityAndFailedResetPreservesIt() throws {
        let home = try SyntheticHome()
        let source = try home.events("synthetic-pet-session", [event("assistant.turn_start")])
        let collector = home.collector(persistent: true)
        let initial = collector.runPass(now: home.now).snapshot
        XCTAssertEqual(initial.petActivity.summary(now: home.now).count(.working), 1)
        let store = try AggregateStore(location: .directory(home.storeURL))
        try store.db.execute("""
        CREATE TRIGGER synthetic_pet_reset_failure BEFORE DELETE ON sessions
        BEGIN SELECT RAISE(ABORT, 'synthetic pet reset failure'); END;
        """)
        XCTAssertFalse(collector.resetHistory())
        let failed = collector.runPass(now: home.now.addingTimeInterval(1)).snapshot
        guard case .resetFailed = failed.store else { return XCTFail("Failed reset must be visible") }
        XCTAssertEqual(failed.petActivity.summary(now: home.now).count(.working), 1)
        try store.db.execute("DROP TRIGGER synthetic_pet_reset_failure")
        XCTAssertTrue(collector.resetHistory())
        // Remove only this disposable synthetic source, preventing replay from
        // masking whether the collector cleared its memory-only projection.
        try FileManager.default.removeItem(at: source)
        let empty = collector.runPass(now: home.now.addingTimeInterval(2)).snapshot
        XCTAssertTrue(empty.petActivity.sessions.isEmpty)
    }
}
