import Foundation
import XCTest
@testable import M1PrototypeCore

final class EventLogParserTests: XCTestCase {
    func testEmptyInput() {
        let result = EventLogParser.parse(Data())
        XCTAssertEqual(result.counts, RecordCounts())
        XCTAssertTrue(result.invocations.isEmpty)
        XCTAssertEqual(result.coverage, .complete)
        XCTAssertEqual(result.health, .ok)
        assertIssues(result, [:])
    }

    func testCompleteJSONAtEOFIsNotParsedUntilNewlineArrives() {
        let bytes = Data(syntheticEvent("subagent.started").utf8)
        let incomplete = EventLogParser.parse(bytes)
        XCTAssertEqual(incomplete.counts.bytesExamined, bytes.count)
        XCTAssertEqual(incomplete.counts.recordsExamined, 0)
        XCTAssertTrue(incomplete.invocations.isEmpty)
        XCTAssertEqual(incomplete.coverage, .partial)
        XCTAssertEqual(incomplete.health, .degraded)
        assertIssues(incomplete, [.incompleteTrailingRecord: 1])

        let complete = EventLogParser.parse(bytes + Data([0x0A]))
        XCTAssertEqual(complete.invocations.map(\.state), [.open])
        assertIssues(complete, [:])
    }

    func testIncompleteTerminalDoesNotCloseAnObservedStart() {
        let input = syntheticJSONL([syntheticEvent("subagent.started")])
            + Data(syntheticEvent("subagent.completed").utf8)
        let result = EventLogParser.parse(input)
        XCTAssertEqual(result.counts.recordsExamined, 1)
        XCTAssertEqual(result.counts.subagentCompleted, 0)
        XCTAssertEqual(result.invocations.map(\.state), [.open])
        assertIssues(result, [.incompleteTrailingRecord: 1])
    }

    func testCRLFAndBlankLinesAreClassifiedWithoutDegradingHealth() {
        let input = syntheticEvent("subagent.started") + "\r\n\n \t\r\n"
        let result = EventLogParser.parse(Data(input.utf8))
        XCTAssertEqual(result.counts.recordsExamined, 3)
        XCTAssertEqual(result.counts.objectsParsed, 1)
        XCTAssertEqual(result.invocations.map(\.state), [.open])
        XCTAssertEqual(result.coverage, .complete)
        XCTAssertEqual(result.health, .ok)
        assertIssues(result, [.blankLine: 2])
    }

    func testMalformedAndInvalidUTF8RecordsAreSkippedAndParsingContinues() {
        var input = syntheticJSONL(["SYNTHETIC NOT JSON", "{\"type\":"])
        input.append(contentsOf: [0xFF, 0x0A])
        input.append(syntheticJSONL([syntheticEvent("subagent.started")]))
        let result = EventLogParser.parse(input)
        XCTAssertEqual(result.counts.recordsExamined, 4)
        XCTAssertEqual(result.counts.objectsParsed, 1)
        XCTAssertEqual(result.invocations.map(\.state), [.open])
        XCTAssertEqual(result.coverage, .partial)
        XCTAssertEqual(result.health, .degraded)
        assertIssues(result, [.malformedRecord: 3])
    }

    func testJSONArrayIsNonObjectRatherThanMalformed() {
        let result = EventLogParser.parse(syntheticJSONL(["[]", "[{\"type\":\"subagent.started\"}]"]))
        XCTAssertEqual(result.counts.objectsParsed, 0)
        XCTAssertTrue(result.invocations.isEmpty)
        assertIssues(result, [.nonObjectRecord: 2])
    }

    func testValidJSONScalarsAreNonObjectRatherThanMalformed() {
        let result = EventLogParser.parse(syntheticJSONL(["null", "true", "42", "\"SYNTHETIC string\""]))
        XCTAssertEqual(result.counts.recordsExamined, 4)
        XCTAssertEqual(result.counts.objectsParsed, 0)
        XCTAssertTrue(result.invocations.isEmpty)
        assertIssues(result, [.nonObjectRecord: 4])
    }

    func testMissingAndNonStringEventTypesHaveTheirOwnCategory() {
        let records = ["{}", "{\"type\":null}", "{\"type\":42}", "{\"type\":true}", "{\"type\":[]}"]
        let result = EventLogParser.parse(syntheticJSONL(records))
        XCTAssertEqual(result.counts.objectsParsed, 5)
        XCTAssertTrue(result.invocations.isEmpty)
        assertIssues(result, [.missingEventType: 5])
    }

    func testAllRecognizedTypesRequireStringDataToolCallID() {
        let types = ["subagent.started", "subagent.completed", "subagent.failed", "tool.execution_start"]
        let invalidData: [[String: Any]] = [
            [:],
            ["data": NSNull()],
            ["data": "SYNTHETIC"],
            ["data": []],
            ["data": [:]],
            ["data": ["toolCallId": NSNull()]],
            ["data": ["toolCallId": 123]],
            ["data": ["toolCallId": true]],
            ["data": ["toolCallId": ""]],
            ["data": ["toolCallId": String(repeating: "X", count: 257)]],
            ["toolCallId": "SYNTHETIC-TOP-LEVEL-ONLY"]
        ]
        let records = types.flatMap { type in
            invalidData.map { fields -> String in
                var object = fields
                object["type"] = type
                return syntheticObject(object)
            }
        }
        let result = EventLogParser.parse(syntheticJSONL(records))
        XCTAssertEqual(result.counts.objectsParsed, 44)
        XCTAssertEqual(result.counts.subagentStarted, 0)
        XCTAssertEqual(result.counts.toolExecutionStart, 0)
        XCTAssertTrue(result.invocations.isEmpty)
        assertIssues(result, [.missingOrInvalidToolCallId: 44])
    }

    func testToolCallIDBoundaryIs256UTF8Bytes() {
        let ids = [
            String(repeating: "X", count: 256),
            String(repeating: "X", count: 257),
            String(repeating: "é", count: 128),
            String(repeating: "é", count: 128) + "X"
        ]
        let result = EventLogParser.parse(syntheticJSONL(
            ids.map { syntheticEvent("subagent.started", id: $0) }
        ))
        XCTAssertEqual(result.counts.subagentStarted, 2)
        XCTAssertEqual(result.invocations.map(\.state), [.open, .open])
        assertIssues(result, [.missingOrInvalidToolCallId: 2])
    }

    func testUnrecognizedTypesDoNotRequireOrRetainToolCallIDs() {
        let result = EventLogParser.parse(syntheticJSONL([
            syntheticObject(["type": "SYNTHETIC.UNKNOWN", "data": ["toolCallId": 123]]),
            syntheticObject(["type": "SYNTHETIC.UNKNOWN"])
        ]))
        XCTAssertEqual(result.counts.otherEventTypes, 2)
        XCTAssertEqual(result.counts.objectsParsed, 2)
        XCTAssertTrue(result.invocations.isEmpty)
        assertIssues(result, [:])
    }

    func testEveryLifecycleStateIncludingConflictWithoutStart() {
        let cases: [([String], InvocationState)] = [
            (["subagent.started"], .open),
            (["subagent.started", "subagent.completed"], .completed),
            (["subagent.started", "subagent.failed"], .failed),
            (["subagent.completed"], .unmatchedCompleted),
            (["subagent.failed"], .unmatchedFailed),
            (["subagent.started", "subagent.completed", "subagent.failed"], .conflicting),
            (["subagent.failed", "subagent.completed"], .conflicting)
        ]
        for (types, expected) in cases {
            let result = EventLogParser.parse(syntheticJSONL(types.map { syntheticEvent($0) }))
            XCTAssertEqual(result.invocations.map(\.state), [expected], "Synthetic types: \(types)")
            XCTAssertEqual(result.coverage, .complete)
            XCTAssertEqual(result.health, expected == .conflicting ? .degraded : .ok)
            assertIssues(result, expected == .conflicting ? [.conflictingTerminalRecords: 1] : [:])
        }
    }

    func testCompletionAndSpawningToolJoinInEveryEventOrder() {
        let events = [
            syntheticEvent("tool.execution_start"),
            syntheticEvent("subagent.started"),
            syntheticEvent("subagent.completed")
        ]
        for order in [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
            let result = EventLogParser.parse(syntheticJSONL(order.map { events[$0] }))
            XCTAssertEqual(result.invocations.map(\.state), [.completed])
            XCTAssertEqual(result.invocations.map(\.spawningToolStartObserved), [true])
            assertIssues(result, [:])
        }
    }

    func testFailureBeforeStartJoinsByID() {
        let result = EventLogParser.parse(syntheticJSONL([
            syntheticEvent("subagent.failed"), syntheticEvent("subagent.started")
        ]))
        XCTAssertEqual(result.invocations.map(\.state), [.failed])
        assertIssues(result, [:])
    }

    func testDuplicatesCountExtraOccurrencesPerTypeAndConflictPerInvocation() {
        let types = [
            "subagent.started", "subagent.started", "subagent.started",
            "subagent.completed", "subagent.completed", "subagent.failed", "subagent.failed"
        ]
        let result = EventLogParser.parse(syntheticJSONL(types.map { syntheticEvent($0) }))
        XCTAssertEqual(result.counts.subagentStarted, 3)
        XCTAssertEqual(result.counts.subagentCompleted, 2)
        XCTAssertEqual(result.counts.subagentFailed, 2)
        XCTAssertEqual(result.invocations.map(\.state), [.conflicting])
        XCTAssertEqual(result.invocations.map(\.hasDuplicateLifecycleRecords), [true])
        XCTAssertEqual(result.coverage, .complete)
        XCTAssertEqual(result.health, .degraded)
        assertIssues(result, [.duplicateLifecycleRecord: 4, .conflictingTerminalRecords: 1])
    }

    func testRepeatedStartsRemainOpenRatherThanRunning() {
        let event = syntheticEvent("subagent.started")
        let result = EventLogParser.parse(syntheticJSONL([event, event]))
        XCTAssertEqual(result.invocations.map(\.state), [.open])
        XCTAssertEqual(result.invocations.map(\.hasDuplicateLifecycleRecords), [true])
        XCTAssertFalse(InvocationState.allCases.map(\.rawValue).contains("running"))
        assertIssues(result, [.duplicateLifecycleRecord: 1])
    }

    func testUnrelatedAndDuplicateToolStartsDoNotCreateInvocationsOrLifecycleDuplicates() {
        let result = EventLogParser.parse(syntheticJSONL([
            syntheticEvent("tool.execution_start", id: "SYNTHETIC-UNRELATED"),
            syntheticEvent("tool.execution_start", id: "SYNTHETIC-UNRELATED"),
            syntheticEvent("subagent.started")
        ]))
        XCTAssertEqual(result.counts.toolExecutionStart, 2)
        XCTAssertEqual(result.invocations.map(\.state), [.open])
        XCTAssertEqual(result.invocations.map(\.spawningToolStartObserved), [false])
        assertIssues(result, [:])
    }

    func testOnlyExactIDsJoinAndOrdinalsFollowFirstLifecycleAppearance() {
        let result = EventLogParser.parse(syntheticJSONL([
            syntheticEvent("tool.execution_start", id: "SYNTHETIC-TOOL-ONLY"),
            syntheticEvent("subagent.completed", id: "SYNTHETIC-A"),
            syntheticEvent("subagent.started", id: "synthetic-a"),
            syntheticEvent("subagent.started", id: "SYNTHETIC-B")
        ]))
        XCTAssertEqual(result.invocations.map(\.id), [1, 2, 3])
        XCTAssertEqual(result.invocations.map(\.label), ["Invocation 1", "Invocation 2", "Invocation 3"])
        XCTAssertEqual(result.invocations.map(\.state), [.unmatchedCompleted, .open, .open])
        assertIssues(result, [:])
    }

    func testSameFileIDJoinsRegardlessOfUnrelatedMetadata() {
        let records = [
            syntheticObject([
                "type": "subagent.completed", "data": ["toolCallId": "SYNTHETIC-A"],
                "sessionId": "SYNTHETIC-SESSION-1", "timestamp": 1, "name": "SYNTHETIC-NAME-1"
            ]),
            syntheticObject([
                "type": "subagent.started", "data": ["toolCallId": "SYNTHETIC-A"],
                "sessionId": "SYNTHETIC-SESSION-2", "timestamp": -10, "name": "SYNTHETIC-NAME-2"
            ])
        ]
        let result = EventLogParser.parse(syntheticJSONL(records))
        XCTAssertEqual(result.invocations.map(\.state), [.completed])
        assertIssues(result, [:])
    }

    func testNoLifecycleOrToolJoinStateCarriesBetweenParserCalls() {
        _ = EventLogParser.parse(syntheticJSONL([
            syntheticEvent("tool.execution_start"), syntheticEvent("subagent.started")
        ]))
        let result = EventLogParser.parse(syntheticJSONL([syntheticEvent("subagent.completed")]))
        XCTAssertEqual(result.invocations.map(\.state), [.unmatchedCompleted])
        XCTAssertEqual(result.invocations.map(\.spawningToolStartObserved), [false])
        assertIssues(result, [:])
    }
}
