import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class CollectorTests: XCTestCase {
    func testMissingSyntheticRootsProduceUnavailableEmptySnapshot() throws {
        let home = try SyntheticHome(createRoots: false)
        let collector = home.collector()
        let result = collector.runPass(now: home.now)
        XCTAssertTrue(result.snapshot.sessions.isEmpty)
        XCTAssertTrue(result.snapshot.unmatchedMeasuredUsage.isEmpty)
        XCTAssertEqual(result.snapshot.overallCoverage, .unavailable)
        XCTAssertEqual(result.snapshot.coverage.count, 2)
        XCTAssertTrue(result.snapshot.coverage.allSatisfy { $0.rootStatus == .missing })
        XCTAssertEqual(collector.watchPaths(), [])
        XCTAssertFalse(result.moreWorkPending)
        XCTAssertFalse(result.committedNewData)
        XCTAssertEqual(result.snapshot.store, .inMemory)
    }

    func testDiscoveryExplicitMatchingAndAllAccountingBasesStaySeparate() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            event("session.start", ["selectedModel": "selected-model"]),
            event("tool.execution_start", ["toolCallId": "call", "arguments": ["prompt": "synthetic task"]]),
            event("subagent.started", ["toolCallId": "call", "agentName": "tester"]),
            event("subagent.completed", ["toolCallId": "call", "totalTokens": 70, "model": "reported-model"]),
            event("assistant.usage", ["inputTokens": 11, "outputTokens": 5, "model": "synthetic-model"]),
            event("session.shutdown", ["modelMetrics": ["synthetic-model": ["inputTokens": 1_000, "outputTokens": 200]]])
        ])
        try home.events("empty-session", [])
        try home.write(".copilot/session-state/session-a/nested/child/events.jsonl",
                       jsonLines([event("session.start")]))
        try home.otel("matching", [
            chatSpan("exact", session: "session-a"),
            chatSpan("case-mismatch", session: "Session-a"),
            chatSpan("unattributed"),
            chatSpan("empty-match", session: "empty-session")
        ])
        let result = home.collector().runPass(now: home.now)
        let snapshot = result.snapshot
        XCTAssertEqual(Set(snapshot.sessions.map(\.key)), ["session-a", "empty-session"])
        let session = try XCTUnwrap(snapshot.sessions.first { $0.key == "session-a" })
        XCTAssertEqual(session.records, 6)
        XCTAssertEqual(session.latestSelectedModel, "selected-model")
        XCTAssertEqual(Set(session.perCallUsage.map(\.basis)), [.otelChatSpan, .eventAssistantUsage])
        XCTAssertEqual(session.perCallUsage.first { $0.basis == .otelChatSpan }?.totals.inputPlusOutputIfComplete, 120)
        XCTAssertEqual(session.perCallUsage.first { $0.basis == .eventAssistantUsage }?.totals.inputPlusOutputIfComplete, 16)
        XCTAssertEqual(session.summaryUsage.first?.basis, .eventSessionSummary)
        XCTAssertEqual(session.summaryUsage.first?.totals.inputPlusOutputIfComplete, 1_200)
        XCTAssertEqual(session.subagentSelfReportedTotal, TokenStat(sum: 70, known: 1))
        XCTAssertEqual(snapshot.todaySubagentSelfReported, TokenStat(sum: 70, known: 1))
        XCTAssertEqual(Set(snapshot.unmatchedMeasuredUsage.compactMap(\.sessionKey)), ["Session-a"])
        XCTAssertEqual(snapshot.unmatchedMeasuredUsage.reduce(0) { $0 + $1.totals.facts }, 2)
        XCTAssertEqual(snapshot.todayPerCall.first { $0.basis == .otelChatSpan }?.totals.facts, 4)
        XCTAssertEqual(snapshot.todayPerCall.first { $0.basis == .eventAssistantUsage }?.totals.facts, 1)
        XCTAssertEqual(snapshot.daily.reduce(0) { $0 + $1.measured.facts }, 4)
        XCTAssertEqual(snapshot.daily.reduce(0) { $0 + $1.eventCalls.facts }, 1)
        XCTAssertEqual(session.readState, .caughtUp)
        XCTAssertEqual(snapshot.overallCoverage, .complete)
        XCTAssertTrue(result.committedNewData)
        XCTAssertFalse(result.moreWorkPending)
    }

    func testLifecycleSnapshotsDoNotInferCompletionOrConflateDifferentCalls() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            event("subagent.started", ["toolCallId": "open"]),
            event("subagent.completed", ["toolCallId": "unmatched-completed"]),
            event("subagent.failed", ["toolCallId": "unmatched-failed"]),
            event("subagent.started", ["toolCallId": "conflict"]),
            event("subagent.completed", ["toolCallId": "conflict", "totalTokens": 10]),
            event("subagent.failed", ["toolCallId": "conflict", "totalTokens": 20]),
            event("subagent.completed", ["toolCallId": "conflict", "totalTokens": 30]),
            event("session.shutdown", timestamp: "2026-11-10T13:00:00Z")
        ])
        let snapshot = home.collector().runPass(now: home.now).snapshot
        let session = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertEqual(Set(session.invocations.map(\.state)), [.open, .unmatchedCompleted, .unmatchedFailed, .conflicting])
        XCTAssertEqual(snapshot.openInvocations, 1)
        let open = try XCTUnwrap(session.invocations.first { $0.state == .open })
        XCTAssertTrue(open.shutdownRecordedAfterStart)
        XCTAssertNil(open.endedAt)
        let conflict = try XCTUnwrap(session.invocations.first { $0.state == .conflicting })
        XCTAssertTrue(conflict.repeatedLifecycleRecords)
        XCTAssertEqual(conflict.selfReportedTotalTokens, 30)
        XCTAssertEqual(session.subagentSelfReportedTotal, TokenStat(sum: 30, known: 1))
    }

    func testOpenSubagentsExposeOnlyTheirOwnReportedStartModelAcrossRestart() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            event("session.start", ["selectedModel": "parent-model"]),
            event("subagent.started", [
                "toolCallId": "reported", "agentName": "reported", "model": " auto \n",
                "modelSelectionSource": "session_inheritance"
            ]),
            event("tool.execution_start", [
                "toolCallId": "unknown", "arguments": [
                    "model": "requested-model", "modelSelectionSource": "explicit_override", "prompt": "Synthetic task"
                ]
            ]),
            event("subagent.started", ["toolCallId": "unknown", "agentName": "unknown"])
        ])
        let first = home.collector(persistent: true).runPass(now: home.now)
        XCTAssertEqual(first.snapshot.store, .persistent)
        XCTAssertEqual(first.snapshot.sessions.first?.latestSelectedModel, "parent-model")
        XCTAssertEqual(first.snapshot.openInvocations, 2)
        XCTAssertEqual(try modelInvocation(first, named: "reported").model, "auto")
        XCTAssertEqual(try modelInvocation(first, named: "reported").startSelectionOrigin, .sessionInheritance)
        XCTAssertNil(try modelInvocation(first, named: "unknown").model,
                     "Neither the parent selection nor the task's requested model reports what this child used")
        XCTAssertNil(try modelInvocation(first, named: "unknown").startSelectionOrigin)
        XCTAssertTrue(try modelInvocation(first, named: "unknown").startMetadataObserved)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let cursors = try store.loadCursors()

        let restarted = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(restarted.committedNewData, "Known models must survive without replaying historical events")
        XCTAssertEqual(restarted.snapshot.sessions.first?.records, 4)
        XCTAssertEqual(restarted.snapshot.openInvocations, 2)
        XCTAssertEqual(try modelInvocation(restarted, named: "reported").model, "auto")
        XCTAssertEqual(try modelInvocation(restarted, named: "reported").startRecordModel, "auto")
        XCTAssertEqual(try modelInvocation(restarted, named: "reported").startSelectionOrigin, .sessionInheritance)
        XCTAssertNil(try modelInvocation(restarted, named: "unknown").model)
        XCTAssertNil(try modelInvocation(restarted, named: "unknown").startRecordModel)
        XCTAssertNil(try modelInvocation(restarted, named: "unknown").startSelectionOrigin)
        XCTAssertTrue(try modelInvocation(restarted, named: "unknown").startMetadataObserved,
                      "An observed start with both fields absent must survive restart")
        XCTAssertEqual(try store.loadCursors(), cursors)
    }

    func testTerminalSubagentModelWinsWithinBatchInEitherRecordOrder() throws {
        for terminalType in ["subagent.completed", "subagent.failed"] {
            for terminalFirst in [false, true] {
                let home = try SyntheticHome()
                let start = event("subagent.started", [
                    "toolCallId": "call", "agentName": "tester", "model": "start-model",
                    "modelSelectionSource": "agent_definition_default"
                ])
                let terminal = event(terminalType, [
                    "toolCallId": "call", "agentName": "tester", "model": "  terminal-model \n",
                    "modelSelectionSource": "explicit_override"
                ])
                try home.events("session-a", terminalFirst ? [terminal, start] : [start, terminal])
                let result = home.collector().runPass(now: home.now)
                let invocation = try modelInvocation(result, named: "tester")
                XCTAssertFalse(result.moreWorkPending)
                XCTAssertEqual(result.snapshot.sessions.first?.records, 2)
                XCTAssertEqual(invocation.model, "terminal-model", "\(terminalType), terminalFirst=\(terminalFirst)")
                XCTAssertEqual(invocation.startRecordModel, "start-model")
                XCTAssertEqual(invocation.startSelectionOrigin, .agentDefinitionDefault)
                XCTAssertEqual(invocation.state, terminalType == "subagent.completed" ? .completed : .failed)
            }
        }
    }

    func testTerminalSubagentModelWinsAcrossPersistedBatchesAndLateReplayedStarts() throws {
        for terminalType in ["subagent.completed", "subagent.failed"] {
            for terminalFirst in [false, true] {
                let home = try SyntheticHome()
                let start = event("subagent.started", [
                    "toolCallId": "call", "agentName": "tester", "model": "start-model",
                    "modelSelectionSource": "configured_preference"
                ])
                let terminal = event(terminalType, [
                    "toolCallId": "call", "agentName": "tester", "model": "terminal-model"
                ])
                let source = try home.events("session-a", [terminalFirst ? terminal : start])
                let first = home.collector(persistent: true).runPass(now: home.now)
                XCTAssertEqual(first.snapshot.store, .persistent)
                XCTAssertEqual(try modelInvocation(first, named: "tester").model,
                               terminalFirst ? "terminal-model" : "start-model")
                XCTAssertEqual(try modelInvocation(first, named: "tester").startSelectionOrigin,
                               terminalFirst ? nil : .configuredPreference)
                XCTAssertEqual(try modelInvocation(first, named: "tester").startMetadataObserved, !terminalFirst)

                try home.append(source, jsonLines([terminalFirst ? start : terminal]))
                let second = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(1))
                XCTAssertEqual(try modelInvocation(second, named: "tester").model, "terminal-model",
                               "\(terminalType), terminalFirst=\(terminalFirst)")
                XCTAssertEqual(second.snapshot.sessions.first?.records, 2)

                try home.append(source, jsonLines([
                    start,
                    event("subagent.started", [
                        "toolCallId": "call", "agentName": "tester", "model": "late-conflicting-start-model",
                        "modelSelectionSource": "configured_required"
                    ])
                ]))
                let late = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(2))
                XCTAssertEqual(try modelInvocation(late, named: "tester").model, "terminal-model")
                XCTAssertTrue(try modelInvocation(late, named: "tester").repeatedLifecycleRecords)
                XCTAssertEqual(late.snapshot.sessions.first?.records, 4)

                let restarted = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(3))
                XCTAssertFalse(restarted.committedNewData)
                XCTAssertEqual(try modelInvocation(restarted, named: "tester").model, "terminal-model")
                XCTAssertEqual(try modelInvocation(restarted, named: "tester").startRecordModel, "start-model")
                XCTAssertEqual(try modelInvocation(restarted, named: "tester").startSelectionOrigin, .configuredPreference)
                XCTAssertTrue(try modelInvocation(restarted, named: "tester").startMetadataObserved)
                XCTAssertEqual(restarted.snapshot.sessions.first?.records, 4)
                XCTAssertEqual(try coverage(restarted.snapshot, .sessionEvents).generationResets, 0)
                let store = try AggregateStore(location: .directory(home.storeURL))
                XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.offset,
                               Int64(try Data(contentsOf: source).count))
            }
        }
    }

    func testDuplicateStartDoesNotCombineEvidenceFromDifferentRecords() throws {
        for acrossCommits in [false, true] {
            let home = try SyntheticHome()
            let sentinel = "UNRECOGNIZED_SELECTION_\u{1B}\u{202E}" + String(repeating: "x", count: 4_096)
            let firstStarts = [
                event("subagent.started", ["toolCallId": "missing", "agentName": "missing", "model": "first-model"]),
                event("subagent.started", [
                    "toolCallId": "unknown", "agentName": "unknown",
                    "modelSelectionSource": sentinel
                ])
            ]
            let duplicates = ["missing", "unknown"].map { id in
                event("subagent.started", [
                    "toolCallId": id, "agentName": id, "model": "later-model",
                    "modelSelectionSource": "configured_required"
                ])
            }
            let source = try home.events("session-a", acrossCommits ? firstStarts : firstStarts + duplicates)
            if acrossCommits {
                XCTAssertTrue(home.collector(persistent: true).runPass(now: home.now).committedNewData)
                try home.append(source, jsonLines(duplicates))
            }
            let result = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(1))
            let missing = try modelInvocation(result, named: "missing")
            XCTAssertTrue(missing.repeatedLifecycleRecords)
            XCTAssertEqual(missing.startRecordModel, "first-model")
            XCTAssertNil(missing.startSelectionOrigin, "Do not give the first model a later record's origin")
            XCTAssertTrue(missing.startMetadataObserved)
            let unknown = try modelInvocation(result, named: "unknown")
            XCTAssertTrue(unknown.repeatedLifecycleRecords)
            XCTAssertEqual(unknown.model, "later-model", "A later valid reported model can still be displayed")
            XCTAssertNil(unknown.startRecordModel, "Do not give the first origin a later record's model")
            XCTAssertEqual(unknown.startSelectionOrigin, .unknown)
            XCTAssertTrue(unknown.startMetadataObserved, "An unrecognized source still came from an observed start")
            let db = try AggregateStore(location: .directory(home.storeURL)).db
            var storedSources: [String] = []
            try db.prepare("SELECT start_selection_origin FROM invocations WHERE start_selection_origin IS NOT NULL")
                .query { storedSources.append($0.text(0)) }
            XCTAssertEqual(storedSources, ["unknown"], "Do not persist raw source text")
        }
    }

    func testModelLessTerminalAndConflictingStartCannotReplaceStoredModel() throws {
        for initiallyTerminal in [false, true] {
            for terminalType in ["subagent.completed", "subagent.failed"] {
                for terminalFirst in [false, true] {
                    let home = try SyntheticHome()
                    let source = try home.events("session-a", [
                        event(initiallyTerminal ? "subagent.completed" : "subagent.started", [
                            "toolCallId": "call", "agentName": "tester", "model": "stored-model"
                        ])
                    ])
                    let first = home.collector(persistent: true).runPass(now: home.now)
                    XCTAssertEqual(first.snapshot.store, .persistent)
                    XCTAssertEqual(try modelInvocation(first, named: "tester").model, "stored-model")
                    let start = event("subagent.started", [
                        "toolCallId": "call", "agentName": "tester", "model": "conflicting-start-model"
                    ])
                    let terminal = event(terminalType, ["toolCallId": "call", "agentName": "tester"])
                    try home.append(source, jsonLines(terminalFirst ? [terminal, start] : [start, terminal]))
                    let result = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(1))
                    XCTAssertEqual(try modelInvocation(result, named: "tester").model, "stored-model",
                                   "initiallyTerminal=\(initiallyTerminal), \(terminalType), terminalFirst=\(terminalFirst)")

                    try home.append(source, jsonLines([
                        event(terminalType, [
                            "toolCallId": "call", "agentName": "tester", "model": "replacement-terminal-model"
                        ])
                    ]))
                    let replacement = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(2))
                    XCTAssertEqual(try modelInvocation(replacement, named: "tester").model, "replacement-terminal-model",
                                   "A model-less terminal must not promote a start fallback over later terminal evidence")
                }
            }
        }
    }

    func testInvalidSubagentModelsStayUnknownAndCannotEraseReportedModels() throws {
        let home = try SyntheticHome()
        let invalidModels: [(name: String, value: Any?)] = [
            ("missing", nil), ("null", NSNull()), ("number", 42), ("boolean", true),
            ("object", ["model": "not-a-label"]), ("array", ["not-a-label"]),
            ("empty", ""), ("whitespace", " \n\t "), ("controls", "\0\u{1b}")
        ]
        func lifecycle(_ type: String, _ name: String, model: Any?) -> [String: Any] {
            var data: [String: Any] = ["toolCallId": name, "agentName": name]
            if let model { data["model"] = model }
            return event(type, data)
        }
        var records = [event("session.start", ["selectedModel": "parent-model"])]
        for (name, value) in invalidModels {
            records += [
                event("tool.execution_start", [
                    "toolCallId": "unknown-\(name)", "arguments": ["model": "requested-model"]
                ]),
                lifecycle("subagent.started", "unknown-\(name)", model: value),
                lifecycle("subagent.started", "start-\(name)", model: "start-model"),
                lifecycle("subagent.completed", "terminal-\(name)", model: "terminal-model")
            ]
        }
        let source = try home.events("session-a", records)
        let first = home.collector(persistent: true).runPass(now: home.now)
        XCTAssertEqual(first.snapshot.store, .persistent)
        for (name, _) in invalidModels {
            XCTAssertNil(try modelInvocation(first, named: "unknown-\(name)").model, name)
        }

        var terminals: [[String: Any]] = []
        for (name, value) in invalidModels {
            terminals += [
                lifecycle("subagent.completed", "unknown-\(name)", model: value),
                lifecycle("subagent.completed", "start-\(name)", model: value),
                lifecycle("subagent.failed", "terminal-\(name)", model: value)
            ]
        }
        try home.append(source, jsonLines(terminals))
        let result = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(result.snapshot.sessions.first?.records, Int64(records.count + terminals.count))
        for (name, _) in invalidModels {
            XCTAssertNil(try modelInvocation(result, named: "unknown-\(name)").model, name)
            XCTAssertEqual(try modelInvocation(result, named: "start-\(name)").model, "start-model", name)
            XCTAssertEqual(try modelInvocation(result, named: "terminal-\(name)").model, "terminal-model", name)
        }
    }

    func testRepeatedPollingPassesAndAppendAreIdempotentAndLeaveSourcesUntouched() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [
            event("assistant.usage", ["inputTokens": 10, "outputTokens": 2])
        ])
        let collector = home.collector(persistent: true)
        let first = collector.runPass(now: home.now)
        let original = try Data(contentsOf: source)
        let unchanged = collector.runPass(now: home.now.addingTimeInterval(10))
        XCTAssertEqual(first.snapshot.store, .persistent)
        XCTAssertTrue(first.committedNewData)
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(unchanged.snapshot.lastNewDataAt, home.now)
        XCTAssertEqual(unchanged.snapshot.sessions.first?.records, 1)
        XCTAssertEqual(try Data(contentsOf: source), original)
        try home.append(source, jsonLines([event("assistant.usage", ["inputTokens": 3, "outputTokens": 4])]))
        let next = collector.runPass(now: home.now.addingTimeInterval(20))
        XCTAssertTrue(next.committedNewData)
        XCTAssertEqual(next.snapshot.sessions.first?.records, 2)
        XCTAssertEqual(next.snapshot.sessions.first?.perCallUsage.first?.totals.input.sum, 13)
        XCTAssertEqual(next.snapshot.lastNewDataAt, home.now.addingTimeInterval(20))
        let again = collector.runPass(now: home.now.addingTimeInterval(30))
        XCTAssertFalse(again.committedNewData)
        XCTAssertEqual(again.snapshot.sessions.first?.records, 2)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let cursor = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
        XCTAssertEqual(cursor.offset, Int64(try Data(contentsOf: source).count))
        XCTAssertEqual(cursor.counters.records, 2)
    }

    func testPartialTailSurvivesRestartAndIsCountedOnlyAfterNewline() throws {
        let home = try SyntheticHome()
        var partial = try jsonLines([event("assistant.usage", ["inputTokens": 3])])
        partial.removeLast()
        var data = try jsonLines([event("session.start")])
        data.append(partial)
        let source = try home.write(".copilot/session-state/session-a/events.jsonl", data)
        var collector: Collector? = home.collector(persistent: true)
        let first = collector!.runPass(now: home.now)
        XCTAssertEqual(first.snapshot.store, .persistent)
        XCTAssertEqual(first.snapshot.sessions.first?.records, 1)
        XCTAssertEqual(first.snapshot.sessions.first?.readState, .pendingTail(bytes: Int64(partial.count)))
        XCTAssertEqual(try coverage(first.snapshot, .sessionEvents).filesWithPendingTail, 1)
        collector = nil
        let restarted = home.collector(persistent: true)
        let beforeAppend = restarted.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(beforeAppend.committedNewData)
        XCTAssertEqual(beforeAppend.snapshot.sessions.first?.records, 1)
        try home.append(source, Data([0x0A]))
        let next = restarted.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(next.snapshot.sessions.first?.records, 2)
        XCTAssertEqual(next.snapshot.sessions.first?.perCallUsage.first?.totals.facts, 1)
        XCTAssertTrue(next.snapshot.sessions.first?.perCallUsage.first?.totals.output.isUnknown ?? false)
        XCTAssertEqual(next.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertEqual(try coverage(next.snapshot, .sessionEvents).generationResets, 0)
    }

    func testRestartDoesNotReplayAndDoesNotClaimToolStartObservedThisRun() throws {
        let home = try SyntheticHome()
        try home.events("session-a", [
            event("tool.execution_start", [
                "toolCallId": "call", "arguments": ["description": "synthetic title", "prompt": "synthetic assignment"]
            ]),
            event("subagent.started", ["toolCallId": "call", "agentDescription": "synthetic description"])
        ])
        var collector: Collector? = home.collector(persistent: true)
        let firstPass = collector!.runPass(now: home.now)
        XCTAssertEqual(firstPass.snapshot.store, .persistent)
        let first = try XCTUnwrap(firstPass.snapshot.sessions.first?.invocations.first)
        XCTAssertTrue(first.spawningToolStartObserved)
        guard case .observed = first.assignment else { return XCTFail("Expected transient assignment") }
        collector = nil
        let result = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(1))
        let invocation = try XCTUnwrap(result.snapshot.sessions.first?.invocations.first)
        XCTAssertFalse(result.committedNewData)
        XCTAssertEqual(result.snapshot.sessions.first?.records, 2)
        XCTAssertEqual(invocation.assignment, .notRetained)
        XCTAssertEqual(invocation.taskTitle, .notRetained)
        XCTAssertEqual(invocation.agentDescription, .notRetained)
        XCTAssertFalse(invocation.spawningToolStartObserved,
                       "This flag promises observation during the current app run, not persisted history")
    }

    func testOTelDuplicatesAcrossFilesAreDeduplicatedAndRestartDoesNotReplay() throws {
        let home = try SyntheticHome()
        try home.otel("one", [chatSpan("duplicate"), chatSpan("duplicate")])
        try home.otel("two", [chatSpan("duplicate"), chatSpan("unique")])
        var collector: Collector? = home.collector(persistent: true)
        let first = collector!.runPass(now: home.now)
        XCTAssertEqual(first.snapshot.store, .persistent)
        XCTAssertEqual(first.snapshot.unmatchedMeasuredUsage.first?.totals.facts, 2)
        XCTAssertEqual(try coverage(first.snapshot, .otel).counters.duplicates, 2)
        collector = nil
        let next = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(next.committedNewData)
        XCTAssertEqual(next.snapshot.unmatchedMeasuredUsage.first?.totals.facts, 2)
        XCTAssertEqual(try coverage(next.snapshot, .otel).counters.duplicates, 2)
    }

    func testRotationReplaysNewGenerationAndWarnsThatEventTotalsMayOverlap() throws {
        let home = try SyntheticHome()
        let objects = [event("assistant.usage", ["inputTokens": 10, "outputTokens": 2])]
        let source = try home.events("session-a", objects)
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: home.now)
        try FileManager.default.moveItem(at: source, to: home.path("rotated-events.jsonl"))
        try home.events("session-a", objects)
        let next = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(next.snapshot.sessions.first?.records, 2)
        XCTAssertEqual(next.snapshot.sessions.first?.perCallUsage.first?.totals.facts, 2)
        let status = try coverage(next.snapshot, .sessionEvents)
        XCTAssertEqual(status.generationResets, 1)
        XCTAssertEqual(status.level, .partial)
        XCTAssertTrue(status.reasons.contains { $0.contains("totals may overlap") })
        let store = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.generation, 2)
    }

    func testTruncationResetsCursorAndRetainsPriorAggregates() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [
            event("session.start", ["selectedModel": "old-model", "padding": String(repeating: "x", count: 500)]),
            event("assistant.usage", ["inputTokens": 10])
        ])
        let collector = home.collector()
        _ = collector.runPass(now: home.now)
        let replacement = try jsonLines([event("session.start", ["selectedModel": "new-model"])])
        let writer = try FileHandle(forWritingTo: source)
        try writer.truncate(atOffset: 0)
        try writer.write(contentsOf: replacement)
        try writer.close()
        let next = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(next.snapshot.sessions.first?.records, 3)
        XCTAssertEqual(next.snapshot.sessions.first?.latestSelectedModel, "new-model")
        XCTAssertEqual(try coverage(next.snapshot, .sessionEvents).generationResets, 1)
    }

    func testSameSizeRewriteIsDetectedInsteadOfMistakenForUnchangedFile() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [event("session.model_change", ["newModel": "model-one"])])
        let collector = home.collector()
        _ = collector.runPass(now: home.now)
        let originalSize = try Data(contentsOf: source).count
        let replacement = try jsonLines([event("session.model_change", ["newModel": "model-two"])])
        XCTAssertEqual(replacement.count, originalSize)
        let writer = try FileHandle(forWritingTo: source)
        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: replacement)
        try writer.close()
        try home.setModified(source, home.now.addingTimeInterval(1))
        let next = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(next.snapshot.sessions.first?.latestSelectedModel, "model-two",
                       "Rewritten same-inode, same-size data must not be silently ignored")
        XCTAssertEqual(try coverage(next.snapshot, .sessionEvents).generationResets, 1)
    }

    func testBackfillWindowExcludesOnlyUntrackedOldFilesAndCanBeUpdated() throws {
        let home = try SyntheticHome()
        let old = try home.events("old", [event("session.start")])
        try home.setModified(old, home.now.addingTimeInterval(-2 * 86_400))
        let tracked = try home.events("tracked", [event("session.start")])
        let collector = home.collector(settings: MonitorSettings(backfillWindowDays: 1))
        let first = collector.runPass(now: home.now)
        XCTAssertEqual(first.snapshot.sessions.map(\.key), ["tracked"])
        XCTAssertEqual(try coverage(first.snapshot, .sessionEvents).filesExcludedByWindow, 1)
        try home.append(tracked, jsonLines([event("assistant.usage", ["inputTokens": 5])]))
        try home.setModified(tracked, home.now.addingTimeInterval(-10 * 86_400))
        let next = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(next.snapshot.sessions.first?.records, 2, "Tracked files continue outside the backfill window")
        XCTAssertEqual(try coverage(next.snapshot, .sessionEvents).filesExcludedByWindow, 1)
        collector.update(settings: MonitorSettings(backfillWindowDays: 3))
        let expanded = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(Set(expanded.snapshot.sessions.map(\.key)), ["old", "tracked"])
        XCTAssertEqual(try coverage(expanded.snapshot, .sessionEvents).filesExcludedByWindow, 0)
    }

    func testBoundedBackfillMakesProgressWithoutStarvingOTel() throws {
        let home = try SyntheticHome()
        let objects = (0..<200).map { index in
            event("session.start", ["selectedModel": "model", "padding": String(repeating: "x", count: 3_000), "index": index])
        }
        let source = try home.events("large", objects)
        try home.otel("small", [chatSpan("small", session: "large")])
        let collector = home.collector(settings: MonitorSettings(maxRecordBytes: 4_096, maxBytesPerPass: 256 << 10))
        var result = collector.runPass(now: home.now)
        XCTAssertTrue(result.moreWorkPending)
        XCTAssertTrue(result.snapshot.backfillInProgress)
        XCTAssertLessThan(try XCTUnwrap(result.snapshot.sessions.first?.records), 200)
        XCTAssertEqual(result.snapshot.sessions.first?.perCallUsage.first?.totals.facts, 1,
                       "A large event file must not starve the other root")
        var lastRecords = result.snapshot.sessions.first?.records ?? 0
        for pass in 1...20 where result.moreWorkPending {
            result = collector.runPass(now: home.now.addingTimeInterval(Double(pass)))
            let count = result.snapshot.sessions.first?.records ?? 0
            XCTAssertGreaterThanOrEqual(count, lastRecords)
            lastRecords = count
        }
        XCTAssertFalse(result.moreWorkPending)
        XCTAssertEqual(result.snapshot.sessions.first?.records, 200)
        XCTAssertEqual(result.snapshot.sessions.first?.readState, .caughtUp)
        let status = try coverage(result.snapshot, .sessionEvents)
        XCTAssertEqual(status.counters.records, 200)
        XCTAssertEqual(status.committedBytes, Int64(try Data(contentsOf: source).count))
        XCTAssertEqual(status.level, .complete)
    }

    func testOversizeMalformedNonObjectAndUnknownRecordsDegradeCoverageWithoutBlocking() throws {
        let home = try SyntheticHome()
        var bytes = Data((String(repeating: "x", count: 300_000) + "\n{broken\n[]\n \t\n{}\n").utf8)
        bytes.append(try jsonLines([event("session.start")]))
        try home.write(".copilot/session-state/session-a/events.jsonl", bytes)
        let collector = home.collector(settings: MonitorSettings(maxRecordBytes: 4_096, maxBytesPerPass: 256 << 10))
        var result = collector.runPass(now: home.now)
        XCTAssertTrue(result.moreWorkPending)
        for pass in 1...10 where result.moreWorkPending {
            result = collector.runPass(now: home.now.addingTimeInterval(Double(pass)))
        }
        XCTAssertFalse(result.moreWorkPending)
        XCTAssertEqual(result.snapshot.sessions.first?.records, 1)
        XCTAssertEqual(result.snapshot.sessions.first?.readState, .caughtUp)
        let status = try coverage(result.snapshot, .sessionEvents)
        XCTAssertEqual(status.counters.records, 6)
        XCTAssertEqual(status.counters.oversize, 1)
        XCTAssertEqual(status.counters.malformed, 1)
        XCTAssertEqual(status.counters.nonObject, 1)
        XCTAssertEqual(status.counters.blank, 1)
        XCTAssertEqual(status.counters.unrecognized, 1)
        XCTAssertEqual(status.level, .partial)
    }

    func testRetryAfterFailedCommitDoesNotLoseOTelUsageToTransientDedup() throws {
        let home = try SyntheticHome()
        try home.otel("retry", [chatSpan("retry-span")])
        let collector = home.collector(persistent: true)
        let inspection = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        try inspection.execute("""
        CREATE TRIGGER synthetic_reject_otel BEFORE INSERT ON cursors
        WHEN NEW.source_kind = 'otel'
        BEGIN SELECT RAISE(ABORT, 'synthetic commit failure'); END;
        """)
        let failed = collector.runPass(now: home.now)
        guard case .writeFailed = failed.snapshot.store else { return XCTFail("Expected write failure") }
        XCTAssertFalse(failed.committedNewData)
        XCTAssertTrue(failed.snapshot.unmatchedMeasuredUsage.isEmpty)
        let store = try AggregateStore(location: .directory(home.storeURL))
        XCTAssertTrue(try store.loadCursors().isEmpty)
        try inspection.execute("DROP TRIGGER synthetic_reject_otel")
        let retried = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(retried.snapshot.unmatchedMeasuredUsage.reduce(0) { $0 + $1.totals.facts }, 1,
                       "Rolling back aggregate+cursor must also allow the same span to be retried")
    }

    func testUnavailablePersistentStoreFallsBackAndResetRebuildsWithoutTouchingSources() throws {
        let home = try SyntheticHome()
        let blocked = try home.write("blocked-store", "not a directory")
        let source = try home.events("session-a", [event("session.start")])
        let original = try Data(contentsOf: source)
        let collector = Collector(roots: home.roots, settings: .default, storeLocation: .directory(blocked))
        let first = collector.runPass(now: home.now)
        guard case .inMemoryFallback(let message) = first.snapshot.store else {
            return XCTFail("Expected an in-memory fallback")
        }
        XCTAssertFalse(message.contains(home.url.path))
        XCTAssertEqual(first.snapshot.sessions.first?.records, 1)
        XCTAssertEqual(Set(collector.watchPaths()),
                       Set(SourceKind.allCases.compactMap { home.roots.watchPath(for: $0) }))
        collector.resetHistory()
        let rebuilt = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(rebuilt.snapshot.sessions.first?.records, 1, "Reset must not retain old aggregate counts")
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try String(contentsOf: blocked, encoding: .utf8), "not a directory")
    }

    func testUnreadableAppendIsRetriedAndMissingSourcePreservesHistory() throws {
        guard geteuid() != 0 else { throw XCTSkip("Permission bits are bypassed by root") }
        let home = try SyntheticHome()
        let source = try home.events("session-a", [event("session.start")])
        let collector = home.collector()
        _ = collector.runPass(now: home.now)
        try home.append(source, jsonLines([event("assistant.usage", ["inputTokens": 5])]))
        XCTAssertEqual(chmod(source.path, 0), 0)
        defer { chmod(source.path, 0o600) }
        let denied = collector.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(denied.snapshot.sessions.first?.readState, .unreadable(.permissionDenied))
        XCTAssertEqual(try coverage(denied.snapshot, .sessionEvents).rejected[.permissionDenied], 1)
        XCTAssertEqual(denied.snapshot.sessions.first?.records, 1)
        XCTAssertEqual(chmod(source.path, 0o600), 0)
        let restored = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertEqual(restored.snapshot.sessions.first?.records, 2)
        try FileManager.default.removeItem(at: source)
        let missing = collector.runPass(now: home.now.addingTimeInterval(3))
        XCTAssertEqual(missing.snapshot.sessions.first?.records, 2)
        XCTAssertEqual(missing.snapshot.sessions.first?.readState, .sourceNotPresent)
    }

    func testRejectedRootDoesNotIngestLinkedSyntheticOutsideFiles() throws {
        let home = try SyntheticHome()
        try home.write("outside/copilot-otel-outside.jsonl", jsonLines([chatSpan("outside")]))
        try FileManager.default.removeItem(at: home.path(".copilot/otel"))
        try FileManager.default.createSymbolicLink(
            at: home.path(".copilot/otel"), withDestinationURL: home.path("outside")
        )
        let result = home.collector().runPass(now: home.now)
        XCTAssertTrue(result.snapshot.unmatchedMeasuredUsage.isEmpty)
        XCTAssertTrue(result.snapshot.todayPerCall.isEmpty)
        XCTAssertEqual(try coverage(result.snapshot, .otel).rootStatus, .rejected(.symbolicLink))
        XCTAssertEqual(result.snapshot.overallCoverage, .partial)
    }

    private func modelInvocation(_ result: PassResult, named name: String) throws -> InvocationSnapshot {
        try XCTUnwrap(result.snapshot.sessions.first?.invocations.first { $0.agentName == name })
    }
}
