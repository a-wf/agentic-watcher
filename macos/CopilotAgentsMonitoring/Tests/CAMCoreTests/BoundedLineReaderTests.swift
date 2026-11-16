import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class BoundedLineReaderTests: XCTestCase {
    func testChunkBoundariesCRLFWhitespaceUTF8AndPartialTail() throws {
        let home = try SyntheticHome()
        let text = " \t\r\n{\"ok\":1}\r\n\n{\"label\":\"🧪\"}\npartial"
        let url = try home.otel("lines", [])
        try Data(text.utf8).write(to: url)
        let fd = try FileHandle(forReadingFrom: url)
        defer { try? fd.close() }
        for chunk in [1, 2, 7, 64] {
            var records: [Data] = []
            let result = BoundedLineReader.read(
                fd: fd.fileDescriptor, from: 0, fileSize: Int64(text.utf8.count),
                inOversizeRecord: false, maxRecordBytes: 64, byteBudget: 1_000,
                chunkBytes: chunk
            ) { records.append($0) }
            XCTAssertEqual(records.map { String(decoding: $0, as: UTF8.self) },
                           ["{\"ok\":1}", "{\"label\":\"🧪\"}"])
            XCTAssertEqual(result.completeRecords, 2)
            XCTAssertEqual(result.blankRecords, 2)
            XCTAssertEqual(result.pendingTailBytes, 7)
            XCTAssertEqual(result.committedOffset, Int64(text.utf8.count - 7))
            XCTAssertEqual(result.bytesRead, Int64(text.utf8.count))
            XCTAssertTrue(result.reachedEndOfFile)
            XCTAssertFalse(result.readFailed)
        }
    }

    func testPartialRecordIsNotDeliveredUntilAppendCompletesIt() throws {
        let home = try SyntheticHome()
        let url = try home.write("lines.jsonl", "first\npart")
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var records: [String] = []
        let first = BoundedLineReader.read(
            fd: handle.fileDescriptor, from: 0, fileSize: 10,
            inOversizeRecord: false, maxRecordBytes: 16, byteBudget: 100, chunkBytes: 3
        ) { records.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(records, ["first"])
        XCTAssertEqual(first.committedOffset, 6)
        XCTAssertEqual(first.pendingTailBytes, 4)
        try home.append(url, Data("ial\nlast\n".utf8))
        let next = BoundedLineReader.read(
            fd: handle.fileDescriptor, from: first.committedOffset, fileSize: 19,
            inOversizeRecord: false, maxRecordBytes: 16, byteBudget: 100, chunkBytes: 2
        ) { records.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(records, ["first", "partial", "last"])
        XCTAssertEqual(next.committedOffset, 19)
        XCTAssertEqual(next.pendingTailBytes, 0)
    }

    func testExactCapIsAcceptedAndOversizeRecordIsSkippedOnce() throws {
        let home = try SyntheticHome()
        let text = "12345678\n123456789\nok\n"
        let url = try home.write("lines.jsonl", text)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var records: [String] = []
        let result = BoundedLineReader.read(
            fd: handle.fileDescriptor, from: 0, fileSize: Int64(text.utf8.count),
            inOversizeRecord: false, maxRecordBytes: 8, byteBudget: 100, chunkBytes: 4
        ) { records.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(records, ["12345678", "ok"])
        XCTAssertEqual(result.oversizeRecords, 1)
        XCTAssertEqual(result.committedOffset, Int64(text.utf8.count))
        XCTAssertFalse(result.inOversizeRecord)
    }

    func testOversizeSkipStateAdvancesAcrossBoundedPassesAndEOF() throws {
        let home = try SyntheticHome()
        let url = try home.write("lines.jsonl", String(repeating: "x", count: 30))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var offset: Int64 = 0
        var skipping = false
        for _ in 0..<6 {
            let result = BoundedLineReader.read(
                fd: handle.fileDescriptor, from: offset, fileSize: 30,
                inOversizeRecord: skipping, maxRecordBytes: 4, byteBudget: 5, chunkBytes: 2
            ) { _ in XCTFail("Oversize content must not be delivered") }
            XCTAssertEqual(result.bytesRead, 5)
            XCTAssertEqual(result.committedOffset, offset + 5)
            XCTAssertEqual(result.oversizeRecords, 0)
            XCTAssertTrue(result.inOversizeRecord)
            offset = result.committedOffset
            skipping = result.inOversizeRecord
        }
        try home.append(url, Data("\nok\n".utf8))
        var records: [String] = []
        let last = BoundedLineReader.read(
            fd: handle.fileDescriptor, from: offset, fileSize: 34,
            inOversizeRecord: skipping, maxRecordBytes: 4, byteBudget: 100, chunkBytes: 1
        ) { records.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(records, ["ok"])
        XCTAssertEqual(last.oversizeRecords, 1)
        XCTAssertEqual(last.committedOffset, 34)
        XCTAssertFalse(last.inOversizeRecord)
    }

    func testBudgetStopCommitsOnlyThroughLastNewlineAndMakesProgress() throws {
        let home = try SyntheticHome()
        let text = "ok\n12345678\nlast\n"
        let url = try home.write("lines.jsonl", text)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var records: [String] = []
        let first = BoundedLineReader.read(
            fd: handle.fileDescriptor, from: 0, fileSize: Int64(text.utf8.count),
            inOversizeRecord: false, maxRecordBytes: 8, byteBudget: 10, chunkBytes: 3
        ) { records.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(first.bytesRead, 10)
        XCTAssertEqual(first.committedOffset, 3)
        XCTAssertEqual(first.pendingTailBytes, 7)
        XCTAssertFalse(first.reachedEndOfFile)
        let next = BoundedLineReader.read(
            fd: handle.fileDescriptor, from: first.committedOffset, fileSize: Int64(text.utf8.count),
            inOversizeRecord: false, maxRecordBytes: 8, byteBudget: 0, chunkBytes: 2
        ) { records.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(next.bytesRead, 9, "One maximal record is allowed even with no remaining budget")
        XCTAssertEqual(next.committedOffset, 12)
        XCTAssertEqual(records, ["ok", "12345678"])
    }

    func testObservedFileSizeIsAnUpperBoundAndReadErrorsDoNotAdvance() throws {
        let home = try SyntheticHome()
        let url = try home.write("lines.jsonl", "a\nb\n")
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var records: [Data] = []
        let result = BoundedLineReader.read(
            fd: handle.fileDescriptor, from: 0, fileSize: 2,
            inOversizeRecord: false, maxRecordBytes: 8, byteBudget: 100, chunkBytes: 64
        ) { records.append($0) }
        XCTAssertEqual(records, [Data("a".utf8)])
        XCTAssertEqual(result.bytesRead, 2)
        XCTAssertEqual(result.committedOffset, 2)
        let failed = BoundedLineReader.read(
            fd: -1, from: 3, fileSize: 10, inOversizeRecord: false,
            maxRecordBytes: 8, byteBudget: 100, chunkBytes: 2
        ) { _ in XCTFail("Invalid descriptor must not deliver records") }
        XCTAssertTrue(failed.readFailed)
        XCTAssertEqual(failed.committedOffset, 3)
        XCTAssertEqual(failed.bytesRead, 0)
        let empty = BoundedLineReader.read(
            fd: -1, from: 0, fileSize: 0, inOversizeRecord: false,
            maxRecordBytes: 8, byteBudget: 100
        ) { _ in XCTFail("Empty input") }
        XCTAssertTrue(empty.reachedEndOfFile)
        XCTAssertFalse(empty.readFailed)
    }

    func testHeadDigestChangesWithPrefixAndFailsOnShortOrInvalidReads() throws {
        let home = try SyntheticHome()
        let url = try home.write("lines.jsonl", "abcdef")
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let digest = try XCTUnwrap(HeadDigest.compute(fd: handle.fileDescriptor, length: 3))
        XCTAssertEqual(digest.count, 32)
        XCTAssertEqual(digest, HeadDigest.compute(fd: handle.fileDescriptor, length: 3))
        try Data("xbcdef".utf8).write(to: url)
        XCTAssertNotEqual(digest, HeadDigest.compute(fd: handle.fileDescriptor, length: 3))
        XCTAssertNil(HeadDigest.compute(fd: handle.fileDescriptor, length: 7))
        XCTAssertNil(HeadDigest.compute(fd: -1, length: 1))
        XCTAssertEqual(HeadDigest.compute(fd: -1, length: 0), "")
    }
}
