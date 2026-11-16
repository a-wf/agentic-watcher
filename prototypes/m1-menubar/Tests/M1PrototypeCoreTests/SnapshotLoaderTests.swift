import Foundation
import XCTest
@testable import M1PrototypeCore

final class SnapshotLoaderTests: SyntheticFilesystemTestCase {
    func testBuiltInSyntheticFixtureCountsStatesModeAndTimestamp() {
        let now = Date(timeIntervalSince1970: 123)
        let snapshot = SnapshotLoader.loadFixture(now: now)
        XCTAssertEqual(snapshot.mode, .fixture)
        XCTAssertEqual(snapshot.sourceStatus, .loaded)
        XCTAssertEqual(snapshot.loadedAt, now)
        XCTAssertEqual(snapshot.coverage, .partial)
        XCTAssertEqual(snapshot.health, .degraded)
        XCTAssertEqual(snapshot.counts.bytesExamined, SyntheticFixture.data.count)
        XCTAssertEqual(snapshot.counts.recordsExamined, 10)
        XCTAssertEqual(snapshot.counts.objectsParsed, 9)
        XCTAssertEqual(snapshot.counts.subagentStarted, 3)
        XCTAssertEqual(snapshot.counts.subagentCompleted, 2)
        XCTAssertEqual(snapshot.counts.subagentFailed, 1)
        XCTAssertEqual(snapshot.counts.toolExecutionStart, 2)
        XCTAssertEqual(snapshot.counts.otherEventTypes, 1)
        XCTAssertEqual(snapshot.invocations.map(\.state), [.completed, .failed, .open, .unmatchedCompleted])
        XCTAssertEqual(snapshot.invocations.map(\.spawningToolStartObserved), [true, true, false, false])
        XCTAssertEqual(snapshot.count(of: .open), 1)
        XCTAssertEqual(snapshot.unmatchedCount, 1)
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: snapshot.issues.map { ($0.issue, $0.count) }),
            [.malformedRecord: 1, .incompleteTrailingRecord: 1]
        )
    }

    func testFixtureRespectsLoweredBounds() {
        let snapshot = SnapshotLoader.loadFixture(limits: IngestLimits(maxInputBytes: 1))
        XCTAssertEqual(snapshot.mode, .fixture)
        XCTAssertEqual(snapshot.counts.bytesExamined, 1)
        XCTAssertEqual(snapshot.counts.recordsExamined, 0)
        XCTAssertTrue(snapshot.invocations.isEmpty)
        XCTAssertEqual(snapshot.coverage, .partial)
        XCTAssertEqual(snapshot.health, .degraded)
        XCTAssertEqual(snapshot.issues, [IssueCount(issue: .inputLimitExceeded, count: 1)])
    }

    func testTemporaryRootLiveHookUsesSameParserAndProvidedTimestamp() throws {
        let input = syntheticJSONL([
            syntheticEvent("subagent.failed"),
            syntheticEvent("subagent.started"),
            syntheticEvent("tool.execution_start")
        ])
        let selected = try filesystem.file("session-state/SYNTHETIC/events.jsonl", data: input)
        let now = Date(timeIntervalSince1970: 456)
        let snapshot = loadSynthetic(selected.path, now: now)
        let parsed = EventLogParser.parse(input)
        XCTAssertEqual(snapshot.mode, .live)
        XCTAssertEqual(snapshot.sourceStatus, .loaded)
        XCTAssertEqual(snapshot.loadedAt, now)
        XCTAssertEqual(snapshot.counts, parsed.counts)
        XCTAssertEqual(snapshot.invocations, parsed.invocations)
        XCTAssertEqual(snapshot.issues, parsed.issues)
        XCTAssertEqual(snapshot.coverage, .complete)
        XCTAssertEqual(snapshot.health, .ok)
    }

    func testGuardRefusalProducesEmptyUnavailableLiveSnapshot() throws {
        let selected = try filesystem.file(
            "otel/SYNTHETIC/events.jsonl", data: syntheticJSONL([syntheticEvent("subagent.started")])
        )
        let now = Date(timeIntervalSince1970: 789)
        let snapshot = loadSynthetic(selected.path, now: now)
        XCTAssertEqual(snapshot.mode, .live)
        XCTAssertEqual(snapshot.sourceStatus, .rejected(.outsideApprovedRoot))
        XCTAssertEqual(snapshot.loadedAt, now)
        XCTAssertEqual(snapshot.coverage, .none)
        XCTAssertEqual(snapshot.health, .unavailable)
        XCTAssertEqual(snapshot.counts, RecordCounts())
        XCTAssertTrue(snapshot.invocations.isEmpty)
        XCTAssertTrue(snapshot.issues.isEmpty)
    }

    func testReaderTruncationPropagatesWithoutMisreportingIncompleteTail() throws {
        let prefix = syntheticJSONL([syntheticEvent("subagent.started")])
        let input = prefix + syntheticJSONL([syntheticEvent("subagent.completed")])
        let selected = try filesystem.file("session-state/SYNTHETIC/events.jsonl", data: input)
        let snapshot = loadSynthetic(selected.path, limits: IngestLimits(maxInputBytes: prefix.count + 4))
        XCTAssertEqual(snapshot.counts.bytesExamined, prefix.count + 4)
        XCTAssertEqual(snapshot.counts.recordsExamined, 1)
        XCTAssertEqual(snapshot.invocations.map(\.state), [.open])
        XCTAssertEqual(snapshot.coverage, .partial)
        XCTAssertEqual(snapshot.health, .degraded)
        XCTAssertEqual(snapshot.issues, [IssueCount(issue: .inputLimitExceeded, count: 1)])
    }

    func testSeparateSelectedFilesNeverJoinEqualIDs() throws {
        let first = try filesystem.file(
            "session-state/SYNTHETIC-FIRST/events.jsonl",
            data: syntheticJSONL([syntheticEvent("subagent.started"), syntheticEvent("tool.execution_start")])
        )
        let second = try filesystem.file(
            "session-state/SYNTHETIC-SECOND/events.jsonl",
            data: syntheticJSONL([syntheticEvent("subagent.completed")])
        )
        XCTAssertEqual(loadSynthetic(first.path).invocations.map(\.state), [.open])
        let snapshot = loadSynthetic(second.path)
        XCTAssertEqual(snapshot.invocations.map(\.state), [.unmatchedCompleted])
        XCTAssertEqual(snapshot.invocations.map(\.spawningToolStartObserved), [false])
        XCTAssertEqual(snapshot.invocations.map(\.id), [1])
    }

    func testSnapshotDoesNotRetainSyntheticContentIDsOrSelectedPath() throws {
        let identifier = "SYNTHETIC-ID-NOT-FOR-DISPLAY"
        let content = "SYNTHETIC-CONTENT-NOT-FOR-DISPLAY"
        let record = syntheticObject([
            "type": "subagent.started",
            "id": "SYNTHETIC-EVENT-ID-NOT-FOR-DISPLAY",
            "sessionId": "SYNTHETIC-SESSION-ID-NOT-FOR-DISPLAY",
            "prompt": content,
            "title": content,
            "description": content,
            "data": [
                "toolCallId": identifier, "assignment": content, "arguments": content, "result": content
            ]
        ])
        let selected = try filesystem.file(
            "session-state/SYNTHETIC/events.jsonl", data: syntheticJSONL([record])
        )
        let snapshot = loadSynthetic(selected.path)
        XCTAssertEqual(snapshot.invocations.map(\.label), ["Invocation 1"])
        XCTAssertEqual(snapshot.invocations.map(\.state), [.open])
        let representation = String(reflecting: snapshot)
        for marker in [
            identifier, content, "SYNTHETIC-EVENT-ID-NOT-FOR-DISPLAY",
            "SYNTHETIC-SESSION-ID-NOT-FOR-DISPLAY", selected.path, filesystem.base.path
        ] {
            XCTAssertFalse(representation.contains(marker), "Snapshot retained a synthetic private marker")
        }
    }
}
