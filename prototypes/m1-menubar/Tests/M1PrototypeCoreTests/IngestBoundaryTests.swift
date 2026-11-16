import Foundation
import XCTest
@testable import M1PrototypeCore

final class IngestBoundaryTests: XCTestCase {
    func testApprovedDefaultsAndCeilings() {
        XCTAssertEqual(IngestLimits.m1.maxInputBytes, 1_048_576)
        XCTAssertEqual(IngestLimits.m1.maxRecordBytes, 65_536)
        XCTAssertEqual(IngestLimits.m1.maxRecords, 1_000)
        XCTAssertEqual(IngestLimits.m1.maxInvocations, 100)
        XCTAssertEqual(
            IngestLimits(maxInputBytes: .max, maxRecordBytes: .max, maxRecords: .max, maxInvocations: .max),
            .m1
        )
    }

    func testLimitsClampToOneAndPreserveLowerValues() {
        let low = IngestLimits(maxInputBytes: .min, maxRecordBytes: -1, maxRecords: 0, maxInvocations: 0)
        XCTAssertEqual(low.maxInputBytes, 1)
        XCTAssertEqual(low.maxRecordBytes, 1)
        XCTAssertEqual(low.maxRecords, 1)
        XCTAssertEqual(low.maxInvocations, 1)
        let custom = IngestLimits(maxInputBytes: 127, maxRecordBytes: 63, maxRecords: 7, maxInvocations: 3)
        XCTAssertEqual(custom.maxInputBytes, 127)
        XCTAssertEqual(custom.maxRecordBytes, 63)
        XCTAssertEqual(custom.maxRecords, 7)
        XCTAssertEqual(custom.maxInvocations, 3)
    }

    func testInputExactlyAtLoweredBoundaryIsComplete() {
        let input = syntheticJSONL([syntheticEvent("subagent.started")])
        let result = EventLogParser.parse(input, limits: IngestLimits(maxInputBytes: input.count))
        XCTAssertEqual(result.counts.bytesExamined, input.count)
        XCTAssertEqual(result.invocations.map(\.state), [.open])
        XCTAssertEqual(result.coverage, .complete)
        XCTAssertEqual(result.health, .ok)
        assertIssues(result, [:])
    }

    func testInputOneByteOverBoundaryKeepsOnlyPrefixAndReportsOnlyLimit() {
        let prefix = syntheticJSONL([syntheticEvent("subagent.started")])
        let result = EventLogParser.parse(
            prefix + Data("X".utf8), limits: IngestLimits(maxInputBytes: prefix.count)
        )
        XCTAssertEqual(result.counts.bytesExamined, prefix.count)
        XCTAssertEqual(result.invocations.map(\.state), [.open])
        XCTAssertEqual(result.coverage, .partial)
        XCTAssertEqual(result.health, .degraded)
        assertIssues(result, [.inputLimitExceeded: 1])
    }

    func testTruncationInMiddleOfRecordDoesNotReportGenuineIncompleteEOF() {
        let input = syntheticJSONL([syntheticEvent("subagent.started")])
        let result = EventLogParser.parse(input, limits: IngestLimits(maxInputBytes: input.count - 1))
        XCTAssertEqual(result.counts.recordsExamined, 0)
        XCTAssertTrue(result.invocations.isEmpty)
        assertIssues(result, [.inputLimitExceeded: 1])
    }

    func testReaderTruncationFlagIsHonoredEvenBelowParserByteLimit() {
        let result = EventLogParser.parse(
            Data(syntheticEvent("subagent.started").utf8), inputWasTruncated: true
        )
        XCTAssertEqual(result.counts.recordsExamined, 0)
        XCTAssertTrue(result.invocations.isEmpty)
        XCTAssertEqual(result.coverage, .partial)
        XCTAssertEqual(result.health, .degraded)
        assertIssues(result, [.inputLimitExceeded: 1])
    }

    func testRecordExactlyAtBoundaryExcludesNewlineAndOneByteOverIsSkipped() {
        let record = syntheticEvent("subagent.started")
        let limits = IngestLimits(maxRecordBytes: record.utf8.count)
        let accepted = EventLogParser.parse(syntheticJSONL([record]), limits: limits)
        XCTAssertEqual(accepted.invocations.map(\.state), [.open])
        XCTAssertEqual(accepted.coverage, .complete)
        assertIssues(accepted, [:])

        let skipped = EventLogParser.parse(syntheticJSONL([record + " ", record]), limits: limits)
        XCTAssertEqual(skipped.counts.recordsExamined, 2)
        XCTAssertEqual(skipped.counts.objectsParsed, 1)
        XCTAssertEqual(skipped.invocations.map(\.state), [.open])
        XCTAssertEqual(skipped.coverage, .partial)
        XCTAssertEqual(skipped.health, .degraded)
        assertIssues(skipped, [.oversizeRecord: 1])
    }

    func testRecordByteBoundaryUsesUTF8BytesNotCharacters() {
        let record = syntheticEvent("subagent.started", id: "SYNTHETIC-é")
        let result = EventLogParser.parse(
            syntheticJSONL([record]), limits: IngestLimits(maxRecordBytes: record.utf8.count - 1)
        )
        XCTAssertTrue(result.invocations.isEmpty)
        assertIssues(result, [.oversizeRecord: 1])
    }

    func testRecordCountAtAndAboveLoweredBoundary() {
        let record = syntheticEvent("synthetic.other")
        let limits = IngestLimits(maxRecords: 2)
        let accepted = EventLogParser.parse(syntheticJSONL([record, record]), limits: limits)
        XCTAssertEqual(accepted.counts.recordsExamined, 2)
        XCTAssertEqual(accepted.coverage, .complete)
        assertIssues(accepted, [:])

        let exceeded = EventLogParser.parse(syntheticJSONL([record, record, record]), limits: limits)
        XCTAssertEqual(exceeded.counts.recordsExamined, 2)
        XCTAssertEqual(exceeded.counts.otherEventTypes, 2)
        XCTAssertEqual(exceeded.coverage, .partial)
        XCTAssertEqual(exceeded.health, .degraded)
        assertIssues(exceeded, [.recordLimitExceeded: 1])
    }

    func testBlankRecordsStillCountTowardRecordBoundary() {
        let result = EventLogParser.parse(
            syntheticJSONL(["", syntheticEvent("subagent.started")]),
            limits: IngestLimits(maxRecords: 1)
        )
        XCTAssertEqual(result.counts.recordsExamined, 1)
        XCTAssertTrue(result.invocations.isEmpty)
        assertIssues(result, [.blankLine: 1, .recordLimitExceeded: 1])
    }

    func testAdditionalNewlineTerminatedBlankRecordExceedsRecordBoundary() {
        let result = EventLogParser.parse(
            syntheticJSONL([syntheticEvent("synthetic.other"), ""]),
            limits: IngestLimits(maxRecords: 1)
        )
        XCTAssertEqual(result.counts.recordsExamined, 1)
        XCTAssertEqual(result.coverage, .partial, "An additional newline-terminated line exceeds the record cap")
        XCTAssertEqual(result.health, .degraded)
        assertIssues(result, [.recordLimitExceeded: 1])
    }

    func testInvocationCountAtAndAboveBoundaryStillUpdatesAdmittedIDs() {
        let records = [
            syntheticEvent("subagent.started", id: "SYNTHETIC-A"),
            syntheticEvent("subagent.started", id: "SYNTHETIC-B")
        ]
        let limits = IngestLimits(maxInvocations: 2)
        let accepted = EventLogParser.parse(syntheticJSONL(records), limits: limits)
        XCTAssertEqual(accepted.invocations.map(\.state), [.open, .open])
        XCTAssertEqual(accepted.coverage, .complete)
        assertIssues(accepted, [:])

        let exceeded = EventLogParser.parse(syntheticJSONL(records + [
            syntheticEvent("subagent.started", id: "SYNTHETIC-C"),
            syntheticEvent("subagent.completed", id: "SYNTHETIC-A")
        ]), limits: limits)
        XCTAssertEqual(exceeded.invocations.map(\.state), [.completed, .open])
        XCTAssertEqual(exceeded.counts.subagentStarted, 3)
        XCTAssertEqual(exceeded.counts.subagentCompleted, 1)
        XCTAssertEqual(exceeded.coverage, .partial)
        XCTAssertEqual(exceeded.health, .degraded)
        assertIssues(exceeded, [.invocationLimitExceeded: 1])
    }

    func testDefaultInputCeilingAtAndOneByteAboveOneMiB() {
        let object = syntheticEvent("synthetic.other")
        // Sixteen 64 KiB lines, each including its LF, total exactly 1 MiB.
        let line = object + String(repeating: " ", count: 65_535 - object.utf8.count)
        let input = syntheticJSONL(Array(repeating: line, count: 16))
        XCTAssertEqual(input.count, 1_048_576)
        let accepted = EventLogParser.parse(input)
        XCTAssertEqual(accepted.counts.objectsParsed, 16)
        XCTAssertEqual(accepted.coverage, .complete)
        assertIssues(accepted, [:])
        let exceeded = EventLogParser.parse(input + Data([0x58]))
        XCTAssertEqual(exceeded.counts.bytesExamined, 1_048_576)
        XCTAssertEqual(exceeded.counts.objectsParsed, 16)
        assertIssues(exceeded, [.inputLimitExceeded: 1])
    }

    func testDefaultRecordCeilingAtAndOneByteAbove64KiB() {
        let object = syntheticEvent("synthetic.other")
        let record = object + String(repeating: " ", count: 65_536 - object.utf8.count)
        let accepted = EventLogParser.parse(syntheticJSONL([record]))
        XCTAssertEqual(accepted.counts.objectsParsed, 1)
        assertIssues(accepted, [:])
        let exceeded = EventLogParser.parse(syntheticJSONL([record + " "]))
        XCTAssertEqual(exceeded.counts.objectsParsed, 0)
        assertIssues(exceeded, [.oversizeRecord: 1])
    }

    func testDefaultRecordCeilingAtAndOneAbove1000() {
        let record = syntheticEvent("synthetic.other")
        let records = Array(repeating: record, count: 1_000)
        let accepted = EventLogParser.parse(syntheticJSONL(records))
        XCTAssertEqual(accepted.counts.objectsParsed, 1_000)
        assertIssues(accepted, [:])
        let exceeded = EventLogParser.parse(syntheticJSONL(records + [record]))
        XCTAssertEqual(exceeded.counts.recordsExamined, 1_000)
        assertIssues(exceeded, [.recordLimitExceeded: 1])
    }

    func testDefaultInvocationCeilingAtAndOneAbove100() {
        let records = (1...100).map { syntheticEvent("subagent.started", id: "SYNTHETIC-\($0)") }
        let accepted = EventLogParser.parse(syntheticJSONL(records))
        XCTAssertEqual(accepted.invocations.count, 100)
        assertIssues(accepted, [:])
        let exceeded = EventLogParser.parse(syntheticJSONL(
            records + [syntheticEvent("subagent.failed", id: "SYNTHETIC-101")]
        ))
        XCTAssertEqual(exceeded.invocations.count, 100)
        assertIssues(exceeded, [.invocationLimitExceeded: 1])
    }
}
