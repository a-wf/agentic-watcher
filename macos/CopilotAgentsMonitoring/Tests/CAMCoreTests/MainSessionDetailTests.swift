import Foundation
import XCTest
@testable import CAMCore

final class MainSessionDetailTests: XCTestCase {
    private let workspace = ".copilot/session-state/session-a/workspace.yaml"

    private func session(_ result: PassResult, key: String = "session-a") throws -> SessionSnapshot {
        try XCTUnwrap(result.snapshot.sessions.first { $0.key == key })
    }

    private func observed(_ text: String) throws -> DetailText {
        .observed(try XCTUnwrap(BoundedText(text)))
    }

    func testCollectorTitlePrecedenceAndProvenanceRefreshAtUnchangedEventCursor() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            event("user.message", ["content": "Task excerpt\nNever retain the full prompt"]),
            event("assistant.usage", ["inputTokens": 10, "outputTokens": 2])
        ])
        try home.write(workspace, "name: Workspace name\nsummary: Workspace summary\n")
        try home.write(".copilot-sessions", "session-a|Saved name|time|/ignored/cwd\n")
        let collector = home.collector(persistent: true)
        let first = collector.runPass(now: home.now)
        let initial = try session(first)
        XCTAssertEqual(initial.resolvedTitle?.text, "Saved name")
        XCTAssertEqual(initial.titleSource, .savedName)
        XCTAssertEqual(initial.distinctTaskExcerpt?.text, "Task excerpt")
        let store = try AggregateStore(location: .directory(home.storeURL))
        let cursors = try store.loadCursors()

        let unchanged = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(unchanged.snapshot.savedNames, .loaded(names: 1, skippedRows: 0, entryLimitReached: false))
        XCTAssertEqual(try session(unchanged).resolvedTitle?.text, "Saved name")
        // Same byte count and restored mtime still change ctime: the stale
        // alias must be replaced, not reused from the metadata signature.
        try home.write(".copilot-sessions", "session-a|Other name|time|/ignored/cwd\n")
        let renamed = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(try session(renamed).observedTitle?.text, "Other name")
        XCTAssertEqual(try session(renamed).titleSource, .savedName)
        XCTAssertFalse(renamed.committedNewData)

        try FileManager.default.removeItem(at: home.path(".copilot-sessions"))
        var result = collector.runPass(now: home.now.addingTimeInterval(3))
        XCTAssertEqual(result.snapshot.savedNames, .notPresent)
        XCTAssertEqual(try session(result).resolvedTitle?.text, "Workspace name")
        XCTAssertEqual(try session(result).titleSource, .workspaceName)
        try home.write(workspace, "name: exit\nsummary: Workspace summary\n")
        result = collector.runPass(now: home.now.addingTimeInterval(4))
        XCTAssertEqual(try session(result).resolvedTitle?.text, "Workspace summary")
        XCTAssertEqual(try session(result).titleSource, .workspaceSummary)
        try FileManager.default.removeItem(at: home.path(workspace))
        result = collector.runPass(now: home.now.addingTimeInterval(5))
        XCTAssertNil(try session(result).observedTitle)
        XCTAssertNil(try session(result).titleSource)
        XCTAssertEqual(try session(result).resolvedTitle?.text, "Task excerpt")
        XCTAssertEqual(try session(result).resolvedTitle?.source, .firstMessage)
        XCTAssertNil(try session(result).distinctTaskExcerpt)
        XCTAssertFalse(result.committedNewData)
        XCTAssertEqual(try session(result).records, initial.records)
        XCTAssertEqual(try session(result).perCallUsage.first?.totals, initial.perCallUsage.first?.totals)
        XCTAssertEqual(try store.loadCursors(), cursors)
    }

    func testUnchangedSavedFileRefreshesForNewEligibleIDsAndNeverCreatesCacheOnlySession() throws {
        let home = try SyntheticHome()
        try home.write(".copilot-sessions", """
        session-a|Alias A
        session-ab|Alias AB
        cache-only|No event log
        """)
        try home.events("session-a", [event("session.start")])
        let collector = home.collector()
        let first = collector.runPass(now: home.now)
        XCTAssertEqual(first.snapshot.sessions.map(\.key), ["session-a"])
        XCTAssertEqual(first.snapshot.savedNames, .loaded(names: 1, skippedRows: 0, entryLimitReached: false))
        try home.events("session-ab", [event("session.start")])
        let second = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(Set(second.snapshot.sessions.map(\.key)), ["session-a", "session-ab"])
        XCTAssertEqual(try session(second, key: "session-ab").observedTitle?.text, "Alias AB")
        XCTAssertEqual(second.snapshot.savedNames, .loaded(names: 2, skippedRows: 0, entryLimitReached: false))
        try FileManager.default.removeItem(at: home.path(".copilot/session-state/session-a/events.jsonl"))
        let removed = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertNil(try session(removed).observedTitle)
        XCTAssertEqual(try session(removed).readState, .sourceNotPresent)
        XCTAssertEqual(removed.snapshot.savedNames, .loaded(names: 1, skippedRows: 0, entryLimitReached: false))
    }

    func testRefusedOversizeAndEmptyAliasFileClearStaleNamesWithoutDegradingEventCoverage() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [event("session.start")])
        try home.write(workspace, "summary: Metadata fallback\n")
        let names = try home.write(".copilot-sessions", "session-a|Original alias\n")
        let collector = home.collector()
        let first = collector.runPass(now: home.now)
        let eventCoverage = try coverage(first.snapshot, .sessionEvents)
        XCTAssertEqual(try session(first).titleSource, .savedName)
        let outside = try home.write("outside-names", "session-a|Must not follow\n")
        try FileManager.default.removeItem(at: names)
        try FileManager.default.createSymbolicLink(at: names, withDestinationURL: outside)
        var result = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(result.snapshot.savedNames, .refused(.symbolicLink))
        XCTAssertEqual(try session(result).resolvedTitle?.text, "Metadata fallback")
        XCTAssertEqual(try session(result).titleSource, .workspaceSummary)
        XCTAssertEqual(try coverage(result.snapshot, .sessionEvents).level, eventCoverage.level)
        XCTAssertEqual(try coverage(result.snapshot, .sessionEvents).counters, eventCoverage.counters)
        XCTAssertFalse(result.committedNewData)
        try FileManager.default.removeItem(at: names)
        try home.write(".copilot-sessions", Data(repeating: 0x78, count: (1 << 20) + 1))
        result = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(result.snapshot.savedNames, .tooLarge)
        XCTAssertEqual(try session(result).titleSource, .workspaceSummary)
        try home.write(".copilot-sessions", "")
        result = collector.runPass(now: home.now.addingTimeInterval(3))
        XCTAssertEqual(result.snapshot.savedNames, .loaded(names: 0, skippedRows: 0, entryLimitReached: false))
        XCTAssertEqual(try session(result).titleSource, .workspaceSummary)
    }

    func testSavedNamesAndWorkspaceWithoutEventsDoNotCreateSessionsOrUsage() throws {
        let home = try SyntheticHome()
        try home.write(".copilot-sessions", "session-a|Cache only\n")
        try home.write(workspace, "name: Metadata only\n")
        let result = home.collector().runPass(now: home.now)
        XCTAssertTrue(result.snapshot.sessions.isEmpty)
        XCTAssertTrue(result.snapshot.todayPerCall.isEmpty)
        XCTAssertFalse(result.committedNewData)
        XCTAssertEqual(result.snapshot.savedNames, .loaded(names: 0, skippedRows: 0, entryLimitReached: false))
    }

    func testFirstEligibleExcerptWinsAndUnchangedOrAppendedMessagesCannotReplaceIt() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [
            event("user.message", ["content": " /EXIT "]),
            event("user.message", ["content": " \r\n "]),
            event("user.message", ["content": NSNull()]),
            event("user.message", ["content": "First task\r\nSYNTHETIC_UNDISPLAYED_BODY"]),
            event("user.message", ["content": "Second task"]),
            event("subagent.started", ["toolCallId": "child"])
        ])
        let original = try Data(contentsOf: source)
        let collector = home.collector()
        var result = collector.runPass(now: home.now)
        XCTAssertEqual(try session(result).mainTaskExcerpt, try observed("First task"))
        XCTAssertEqual(try session(result).resolvedTitle?.source, .firstMessage)
        XCTAssertEqual(try session(result).records, 6)
        XCTAssertEqual(try session(result).invocations.count, 1)
        result = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(result.committedNewData)
        XCTAssertEqual(try session(result).mainTaskExcerpt, try observed("First task"))
        XCTAssertEqual(try Data(contentsOf: source), original)
        try home.append(source, jsonLines([
            event("user.message", ["content": "Third task"]),
            event("user.message", ["content": "First task replayed"])
        ]))
        result = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(try session(result).records, 8)
        XCTAssertEqual(try session(result).mainTaskExcerpt, try observed("First task"))
    }

    func testFreshCollectorAtEOFCursorReportsNotRetainedAndDoesNotMislabelAppendedMessageAsFirst() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [event("user.message", ["content": "Original first task"])])
        try home.write(workspace, "summary: Restart metadata\n")
        var collector: Collector? = home.collector(persistent: true)
        let first = collector!.runPass(now: home.now)
        XCTAssertEqual(try session(first).mainTaskExcerpt, try observed("Original first task"))
        collector = nil
        collector = home.collector(persistent: true)
        let restarted = collector!.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(restarted.committedNewData)
        XCTAssertEqual(try session(restarted).mainTaskExcerpt, .notRetained)
        XCTAssertEqual(try session(restarted).titleSource, .workspaceSummary)
        try home.append(source, jsonLines([event("user.message", ["content": "Appended after restart"])]))
        let appended = collector!.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(try session(appended).records, 2)
        XCTAssertEqual(try session(appended).mainTaskExcerpt, .notRetained)
    }

    func testNonzeroRestartCursorBeforeFirstUserMessageStillDoesNotClaimFirstness() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [event("session.start")])
        var collector: Collector? = home.collector(persistent: true)
        XCTAssertEqual(try session(collector!.runPass(now: home.now)).mainTaskExcerpt, .notCaptured)
        collector = nil
        try home.append(source, jsonLines([event("user.message", ["content": "Not provably first this run"])]))
        collector = home.collector(persistent: true)
        let result = collector!.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(try session(result).mainTaskExcerpt, .notRetained)
        XCTAssertNil(try session(result).resolvedTitle)
    }

    func testReplacementAndInPlaceTruncationReplaceExcerptWithFirstNewGenerationMessage() throws {
        for replaceInode in [false, true] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", [
                event("user.message", ["content": "Old first task", "padding": String(repeating: "x", count: 800)]),
                event("user.message", ["content": "Old later task"])
            ])
            let collector = home.collector(persistent: true)
            XCTAssertEqual(try session(collector.runPass(now: home.now)).mainTaskExcerpt, try observed("Old first task"))
            let replacement = try jsonLines([
                event("user.message", ["content": "quit"]),
                event("user.message", ["content": "New first task"]),
                event("user.message", ["content": "New later task"])
            ])
            if replaceInode {
                try FileManager.default.moveItem(at: source, to: home.path("rotated-events.jsonl"))
                try home.write(".copilot/session-state/session-a/events.jsonl", replacement)
            } else {
                let writer = try FileHandle(forWritingTo: source)
                try writer.truncate(atOffset: 0)
                try writer.write(contentsOf: replacement)
                try writer.close()
            }
            let result = collector.runPass(now: home.now.addingTimeInterval(1))
            XCTAssertEqual(try session(result).mainTaskExcerpt, try observed("New first task"))
            XCTAssertEqual(try coverage(result.snapshot, .sessionEvents).generationResets, 1)
            XCTAssertEqual(try session(result).records, 5, "Existing accounting retains old-generation aggregates")
        }
    }

    func testFirstEligibleMessageCanArriveInLaterBoundedBackfillPass() throws {
        let home = try SyntheticHome()
        var objects = (0..<100).map { _ in
            event("synthetic.padding", ["padding": String(repeating: "x", count: 2_000)])
        }
        objects += [
            event("user.message", ["content": "First task after backfill"]),
            event("user.message", ["content": "Do not replace"])
        ]
        try home.events("session-a", objects)
        let collector = home.collector(settings: MonitorSettings(maxRecordBytes: 4_096, maxBytesPerPass: 256 << 10))
        var result = collector.runPass(now: home.now)
        XCTAssertTrue(result.moreWorkPending)
        XCTAssertEqual(try session(result).mainTaskExcerpt, .notCaptured)
        for pass in 1...4 where result.moreWorkPending {
            result = collector.runPass(now: home.now.addingTimeInterval(Double(pass)))
        }
        XCTAssertFalse(result.moreWorkPending)
        XCTAssertEqual(try session(result).mainTaskExcerpt, try observed("First task after backfill"))
        XCTAssertEqual(try session(result).records, Int64(objects.count))
    }

    func testCommitRetryReplaysWithoutLosingOrReplacingFirstEligibleExcerpt() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            event("user.message", ["content": "First retry task"]),
            event("user.message", ["content": "Later retry task"])
        ])
        let collector = home.collector(persistent: true)
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        try db.execute("""
        CREATE TRIGGER synthetic_reject_events BEFORE INSERT ON cursors
        WHEN NEW.source_kind = 'session-events'
        BEGIN SELECT RAISE(ABORT, 'synthetic commit failure'); END;
        """)
        let failed = collector.runPass(now: home.now)
        guard case .writeFailed = failed.snapshot.store else { return XCTFail("Expected synthetic commit failure") }
        XCTAssertFalse(failed.committedNewData)
        let store = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertTrue(try store.loadCursors().isEmpty)
        try db.execute("DROP TRIGGER synthetic_reject_events")
        let retried = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(try session(retried).mainTaskExcerpt, try observed("First retry task"))
        XCTAssertEqual(try session(retried).records, 2)
        XCTAssertEqual(retried.snapshot.store, .persistent)
    }

    func testResetRehydratesCurrentMetadataAndRebuildsExcerptWhileRemovalClearsTransientText() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [event("user.message", ["content": "Before reset"])])
        try home.write(".copilot-sessions", "session-a|Before alias\n")
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: home.now)
        XCTAssertTrue(collector.resetHistory())
        try home.write(".copilot-sessions", "session-a|After alias\n")
        try home.write(".copilot/session-state/session-a/events.jsonl",
                       jsonLines([event("user.message", ["content": "After reset"])]))
        let reset = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(try session(reset).records, 1)
        XCTAssertEqual(try session(reset).observedTitle?.text, "After alias")
        XCTAssertEqual(try session(reset).titleSource, .savedName)
        XCTAssertEqual(try session(reset).mainTaskExcerpt, try observed("After reset"))
        try FileManager.default.removeItem(at: source)
        let missing = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertNil(try session(missing).observedTitle)
        XCTAssertEqual(try session(missing).mainTaskExcerpt, .notRetained)
        XCTAssertNil(try session(missing).resolvedTitle)
        XCTAssertEqual(try session(missing).readState, .sourceNotPresent)
    }

    func testTitlesAndExcerptsNeverPersistOrChangeSchemaAndAccounting() throws {
        let home = try SyntheticHome()
        let alias = "SYNTHETIC_ALIAS_PRIVATE_8521"
        let name = "SYNTHETIC_WORKSPACE_PRIVATE_8521"
        let summary = "SYNTHETIC_SUMMARY_PRIVATE_8521"
        let excerpt = "SYNTHETIC_EXCERPT_PRIVATE_8521"
        let fullPrompt = "SYNTHETIC_FULL_PROMPT_PRIVATE_8521"
        let cwd = "/SYNTHETIC_CWD_PRIVATE_8521"
        let source = try home.events("session-a", [
            event("user.message", ["content": excerpt + "\n" + fullPrompt]),
            event("assistant.usage", ["model": "event-model", "inputTokens": 11, "outputTokens": 5]),
            event("subagent.started", ["toolCallId": "child"]),
            event("subagent.completed", ["toolCallId": "child", "totalTokens": 70]),
            event("session.shutdown", ["modelMetrics": ["summary-model": ["inputTokens": 100, "outputTokens": 20]]])
        ])
        let telemetry = try home.otel("private-details", [chatSpan("privacy", session: "session-a")])
        let metadata = try home.write(workspace, "name: \(name)\nsummary: \(summary)\ncwd: \(cwd)\n")
        let names = try home.write(".copilot-sessions", "session-a|\(alias)|ignored|\(cwd)\n")
        let inputFiles = [source, telemetry, metadata, names]
        let originalBytes = try inputFiles.map { try Data(contentsOf: $0) }
        let collector = home.collector(persistent: true)
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        let beforeSchema = try schema(db)
        let result = collector.runPass(now: home.now)
        XCTAssertEqual(result.snapshot.store, .persistent)
        let value = try session(result)
        XCTAssertEqual(value.observedTitle?.text, alias)
        XCTAssertEqual(value.mainTaskExcerpt, try observed(excerpt))
        XCTAssertEqual(value.records, 5)
        XCTAssertEqual(value.perCallUsage.count, 2)
        XCTAssertEqual(value.perCallUsage.first { $0.basis == .eventAssistantUsage }?.totals.inputPlusOutputIfComplete, 16)
        XCTAssertEqual(value.perCallUsage.first { $0.basis == .otelChatSpan }?.totals.inputPlusOutputIfComplete, 120)
        XCTAssertEqual(value.summaryUsage.first?.totals.inputPlusOutputIfComplete, 120)
        XCTAssertEqual(value.subagentSelfReportedTotal, TokenStat(sum: 70, known: 1))
        XCTAssertEqual(try schema(db), beforeSchema)
        for file in try FileManager.default.contentsOfDirectory(at: home.storeURL, includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: file)
            for forbidden in [alias, name, summary, excerpt, fullPrompt, cwd] {
                XCTAssertNil(bytes.range(of: Data(forbidden.utf8)), "Private detail found in \(file.lastPathComponent)")
            }
        }
        XCTAssertEqual(try inputFiles.map { try Data(contentsOf: $0) }, originalBytes,
                       "Collector must not write aliases, metadata, events, or telemetry")
    }

    func testWorkspaceSummaryOnlyTitleNeverPersistsAcrossCollectorRestart() throws {
        let home = try SyntheticHome()
        let summary = "SYNTHETIC_RESOLVED_SUMMARY_PRIVATE_9632"
        let source = try home.events("session-a", [event("session.start")])
        let metadata = try home.write(workspace, "summary: \(summary)\n")
        let inputFiles = [source, metadata]
        let originalBytes = try inputFiles.map { try Data(contentsOf: $0) }
        for pass in 0...1 {
            var collector: Collector? = home.collector(persistent: true)
            let result = collector!.runPass(now: home.now.addingTimeInterval(Double(pass)))
            XCTAssertEqual(result.snapshot.store, .persistent)
            XCTAssertEqual(result.committedNewData, pass == 0,
                           "Restart must use the persisted cursor, not replay events")
            let value = try session(result)
            XCTAssertEqual(value.records, 1)
            XCTAssertEqual(value.resolvedTitle?.text, summary)
            XCTAssertEqual(value.resolvedTitle?.source, .workspaceSummary)
            XCTAssertEqual(value.titleSource, .workspaceSummary)
            let files = try FileManager.default.contentsOfDirectory(
                at: home.storeURL, includingPropertiesForKeys: nil
            )
            XCTAssertTrue(files.contains { $0.lastPathComponent == AggregateStore.fileName },
                          "Privacy assertions must scan a real persistent store")
            for file in files {
                let bytes = try Data(contentsOf: file)
                XCTAssertNil(bytes.range(of: Data(summary.utf8)),
                             "Resolved summary persisted in \(file.lastPathComponent), pass \(pass)")
            }
            collector = nil
        }
        XCTAssertEqual(try inputFiles.map { try Data(contentsOf: $0) }, originalBytes)
        try FileManager.default.removeItem(at: metadata)
        let withoutMetadata = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(withoutMetadata.snapshot.store, .persistent)
        XCTAssertFalse(withoutMetadata.committedNewData)
        XCTAssertEqual(try session(withoutMetadata).records, 1)
        XCTAssertNil(try session(withoutMetadata).resolvedTitle,
                     "Restart must not restore a summary after its source is removed")
    }

    func testMainStatusAllStatesUseOnlyExplicitShutdownAndTimestampEvidence() {
        let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!
        let cases: [(Int64, Int64, Date?, Date?, MainSessionStatus)] = [
            (0, 0, nil, nil, .notObserved),
            (1, 0, now, nil, .openShutdownNotObserved),
            (1, 1, now, now, .shutdownObserved),
            (2, 1, now.addingTimeInterval(-1), now, .shutdownObserved),
            (2, 1, now.addingTimeInterval(1), now, .shutdownObservedWithLaterEvents),
            (1, 1, nil, now, .shutdownObserved),
            (1, 1, now, nil, .shutdownObserved),
            (1, 1, nil, nil, .shutdownObserved)
        ]
        for (records, shutdowns, lastEvent, lastShutdown, expected) in cases {
            let value = snapshot(records: records, shutdowns: shutdowns, lastEvent: lastEvent, lastShutdown: lastShutdown)
            XCTAssertEqual(value.mainStatus, expected)
            XCTAssertTrue(value.invocations.isEmpty, "A main-session status must work without children")
        }
        var reopened = snapshot(records: 2, shutdowns: 1, lastEvent: now.addingTimeInterval(1), lastShutdown: now)
        reopened.mainLifecycle = MainSessionLifecycle(
            latestOpeningAt: now.addingTimeInterval(1), latestShutdownAt: now,
            shutdownObserved: true, reconstruction: .complete
        )
        XCTAssertEqual(reopened.mainStatus, .reopenedNoShutdownSinceOpening)
        for reconstruction in [MainSessionLifecycle.Reconstruction.pending, .unavailable] {
            reopened.mainLifecycle.reconstruction = reconstruction
            XCTAssertEqual(reopened.mainStatus, .shutdownObservedWithLaterEvents,
                           "Partial reconstruction must not claim reopening")
        }
        XCTAssertEqual(Set(cases.map { $0.4 } + [.reopenedNoShutdownSinceOpening]), Set(MainSessionStatus.allCases))
        XCTAssertEqual(MainSessionStatus.allCases.map(\.displayName), [
            "Session status not observed", "Open · shutdown not observed",
            "Shutdown observed", "Shutdown observed · later events recorded",
            "Reopened · no shutdown since recorded resume/start"
        ])
        XCTAssertEqual(MainSessionStatus.allCases.map(\.shortName), [
            "Not observed", "No shutdown", "Shutdown", "Shutdown*", "No shutdown since resume"
        ])
    }

    func testOpenChildrenFreshnessAndReadStateCannotImplyMainSessionIsWorking() {
        let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!
        let child = InvocationSnapshot(
            id: "synthetic-child", ordinal: 1, agentName: "tester", agentDisplayName: nil, model: "child-model",
            state: .open, shutdownRecordedAfterStart: false, repeatedLifecycleRecords: false,
            startedAt: now, endedAt: nil, selfReportedDurationMs: nil, selfReportedTotalTokens: nil,
            spawningToolStartObserved: false, agentDescription: .notCaptured, taskTitle: .notCaptured,
            assignment: .notCaptured
        )
        for date in [now, now.addingTimeInterval(-86_400), now.addingTimeInterval(60)] {
            let value = snapshot(records: 2, shutdowns: 1, lastEvent: date, lastShutdown: date, children: [child])
            XCTAssertEqual(value.openInvocations, 1)
            XCTAssertEqual(value.mainStatus, .shutdownObserved)
        }
        for readState in [
            SessionReadState.caughtUp, .pendingTail(bytes: 10), .backfilling(remainingBytes: 100), .skippingOversizeRecord,
            .unreadable(.readFailed), .sourceNotPresent, .notListedThisPass
        ] {
            let value = snapshot(records: 0, readState: readState)
            XCTAssertEqual(value.mainStatus, .notObserved)
        }
        for status in MainSessionStatus.allCases {
            XCTAssertFalse(status.displayName.lowercased().contains("working"))
            XCTAssertFalse(status.displayName.lowercased().contains("running"))
        }
    }

    func testResolvedTitleAndDistinctTaskExcerptAvoidDuplicationForEveryMetadataSource() throws {
        var value = snapshot(records: 1)
        XCTAssertNil(value.resolvedTitle)
        XCTAssertNil(value.distinctTaskExcerpt)
        value.mainTaskExcerpt = try observed("Task")
        XCTAssertEqual(value.resolvedTitle?.text, "Task")
        XCTAssertEqual(value.resolvedTitle?.source, .firstMessage)
        XCTAssertNil(value.distinctTaskExcerpt, "The excerpt is already the title")
        for source in [SessionTitleSource.savedName, .workspaceName, .workspaceSummary] {
            value.observedTitle = BoundedText("Metadata")
            value.titleSource = source
            XCTAssertEqual(value.resolvedTitle?.text, "Metadata")
            XCTAssertEqual(value.resolvedTitle?.source, source)
            XCTAssertEqual(value.distinctTaskExcerpt?.text, "Task")
            value.observedTitle = BoundedText("Task")
            XCTAssertNil(value.distinctTaskExcerpt, "Equal metadata and task should be shown only once")
        }
        value.observedTitle = nil
        value.titleSource = nil
        for unavailable in [DetailText.notCaptured, .notRetained, .droppedAtMemoryLimit, .notRetainedOrDropped] {
            value.mainTaskExcerpt = unavailable
            XCTAssertNil(value.resolvedTitle)
            XCTAssertNil(value.distinctTaskExcerpt)
        }
    }

    func testCollectorMainStatusChangesOnlyForShutdownAndStrictlyLaterEvent() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [])
        let collector = home.collector()
        XCTAssertEqual(try session(collector.runPass(now: home.now)).mainStatus, .notObserved)
        try home.append(source, jsonLines([event("user.message", ["content": "Main session task"])]))
        var result = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(try session(result).mainStatus, .openShutdownNotObserved)
        XCTAssertTrue(try session(result).invocations.isEmpty)
        try home.append(source, jsonLines([event("session.shutdown")]))
        result = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(try session(result).mainStatus, .shutdownObserved)
        try home.append(source, jsonLines([event("subagent.started", ["toolCallId": "child"])]))
        result = collector.runPass(now: home.now.addingTimeInterval(3))
        XCTAssertEqual(try session(result).mainStatus, .shutdownObserved,
                       "A same-timestamp open child does not prove the main session is working")
        try home.append(source, jsonLines([
            event("user.message", ["content": "Later task"], timestamp: "2026-11-10T12:00:01Z")
        ]))
        result = collector.runPass(now: home.now.addingTimeInterval(4))
        XCTAssertEqual(try session(result).mainStatus, .shutdownObservedWithLaterEvents)
        XCTAssertEqual(try session(result).mainTaskExcerpt, try observed("Main session task"))
    }

    func testMenuMainCountIncludesRecordedSessionsRegardlessOfAgeOrOpenChildren() {
        let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!
        let sessions = [nil, now, now.addingTimeInterval(-86_400), now.addingTimeInterval(60)].map {
            snapshot(records: 1, lastEvent: $0)
        }
        let value = monitor(sessions)
        XCTAssertEqual(value.mainSessionsWithoutObservedShutdown, 4)
        XCTAssertEqual(value.openInvocations, 0, "Main count cannot use child invocation count")
        XCTAssertEqual(SessionSnapshot.grouped(sessions, now: now).openOrRecent.count, 1,
                       "Main count cannot use the open/recent display group")
    }

    func testMenuMainCountExcludesEmptyUnknownAndAllObservedShutdowns() {
        let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!
        let child = InvocationSnapshot(
            id: "child", ordinal: 1, agentName: nil, agentDisplayName: nil, model: nil,
            state: .open, shutdownRecordedAfterStart: false, repeatedLifecycleRecords: false,
            startedAt: now, endedAt: nil, selfReportedDurationMs: nil, selfReportedTotalTokens: nil,
            spawningToolStartObserved: false, agentDescription: .notCaptured,
            taskTitle: .notCaptured, assignment: .notCaptured
        )
        let sessions = [
            snapshot(records: 0),
            snapshot(records: 0, lastEvent: now, children: [child], readState: .pendingTail(bytes: 10)),
            snapshot(records: 0, readState: .backfilling(remainingBytes: 100)),
            snapshot(records: 2, shutdowns: 1, lastEvent: now, lastShutdown: now, children: [child]),
            snapshot(records: 3, shutdowns: 1, lastEvent: now.addingTimeInterval(1),
                     lastShutdown: now, children: [child]),
            snapshot(records: 1, shutdowns: 1),
            snapshot(records: 1, shutdowns: 1, lastEvent: now),
            snapshot(records: 1, shutdowns: 1, lastShutdown: now)
        ]
        XCTAssertEqual(monitor(sessions).mainSessionsWithoutObservedShutdown, 0)
        XCTAssertEqual(monitor(sessions).openInvocations, 3)
        XCTAssertEqual(sessions[4].mainStatus, .shutdownObservedWithLaterEvents,
                       "A later event does not erase observed shutdown evidence")
        XCTAssertEqual(monitor([]).mainSessionsWithoutObservedShutdown, 0)
    }

    func testCollectorMenuMainCountDiffersFromSubagentsAndSurvivesUnchangedScan() throws {
        let home = try SyntheticHome()
        try home.events("empty", [])
        try home.events("main-only", [event("session.start", timestamp: "2026-11-09T12:00:00Z")])
        try home.events("main-with-children", [
            event("subagent.started", ["toolCallId": "one"]),
            event("subagent.started", ["toolCallId": "two"])
        ])
        try home.events("shutdown-with-later-child", [
            event("session.shutdown"),
            event("subagent.started", ["toolCallId": "three"], timestamp: "2026-11-10T12:00:01Z")
        ])
        let collector = home.collector()
        let first = collector.runPass(now: home.now)
        XCTAssertEqual(first.snapshot.sessions.count, 4)
        XCTAssertEqual(first.snapshot.mainSessionsWithoutObservedShutdown, 2)
        XCTAssertEqual(first.snapshot.openInvocations, 3)
        let unchanged = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(unchanged.snapshot.mainSessionsWithoutObservedShutdown, 2)
        XCTAssertEqual(unchanged.snapshot.openInvocations, 3)
    }

    private func monitor(_ sessions: [SessionSnapshot]) -> MonitorSnapshot {
        MonitorSnapshot(
            generatedAt: ISO8601DateFormatter().date(from: syntheticTimestamp)!,
            passDuration: 0, lastNewDataAt: nil, sessions: sessions,
            unmatchedMeasuredUsage: [], todayPerCall: [], todaySubagentSelfReported: TokenStat(),
            daily: [], coverage: [], store: .inMemory, backfillInProgress: false, settings: .default
        )
    }

    private func snapshot(
        records: Int64, shutdowns: Int64 = 0, lastEvent: Date? = nil, lastShutdown: Date? = nil,
        children: [InvocationSnapshot] = [], readState: SessionReadState = .caughtUp
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: "session-a", firstEventAt: nil, lastEventAt: lastEvent, records: records,
            latestSelectedModel: nil, models: [], shutdownRecords: shutdowns, lastShutdownAt: lastShutdown,
            invocations: children, perCallUsage: [], summaryUsage: [],
            subagentSelfReportedTotal: TokenStat(), readState: readState
        )
    }

    private func schema(_ db: SQLiteDatabase) throws -> [String] {
        var rows: [String] = []
        try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'table' ORDER BY name").query {
            rows.append($0.text(0))
        }
        try db.prepare("SELECT value FROM meta WHERE key = 'schema_version'").query {
            rows.append($0.text(0))
        }
        return rows
    }
}
