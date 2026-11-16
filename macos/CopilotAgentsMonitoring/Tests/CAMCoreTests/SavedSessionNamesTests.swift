import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class SavedSessionNamesTests: XCTestCase {
    private func parse(_ text: String, wanted: Set<String> = ["session-a"]) -> SavedSessionNamesReader.LoadResult {
        SavedSessionNamesReader.parse(Array(text.utf8), wanted: wanted)
    }

    private func load(_ home: SyntheticHome, wanted: Set<String> = ["session-a"]) throws
        -> SavedSessionNamesReader.LoadResult {
        let (file, info) = try home.roots.openSavedSessionNames().get()
        return SavedSessionNamesReader.read(file: file, stat: info, wanted: wanted)
    }

    func testExactIDsAndFirstUsableAliasWinWithoutUsingOtherColumns() {
        let result = parse("""
        session-ab|Wrong prefix
        SESSION-A|Wrong case
        session-a||
        session-a|\u{2060}|ignored time|/ignored/cwd
        session-a|  First usable  |ignored time|/ignored/cwd
        session-a|Later alias|newer time|/other/cwd
        session-b|Unrequested name|time|/ignored/cwd
        """)
        XCTAssertEqual(Set(result.names.keys), ["session-a"])
        XCTAssertEqual(result.names["session-a"]?.text, "First usable")
        XCTAssertEqual(result.status, .loaded(names: 1, skippedRows: 0, entryLimitReached: false))
    }

    func testCRLFBlankRowsAndUnterminatedFinalRow() {
        let result = parse("\r\nsession-a|First\r\n\nsession-b|Second",
                           wanted: ["session-a", "session-b"])
        XCTAssertEqual(result.names["session-a"]?.text, "First")
        XCTAssertEqual(result.names["session-b"]?.text, "Second")
        XCTAssertEqual(result.status, .loaded(names: 2, skippedRows: 0, entryLimitReached: false))
    }

    func testMalformedAndUnsafeIDsAreSkippedRatherThanApproximatelyJoined() {
        let unsafe = ["", ".", "..", ".hidden", "../session-a", "session/a", "session a",
                      "séssion", String(repeating: "a", count: 256)]
        let text = (["no pipes"] + unsafe.map { "\($0)|Bad name" } + ["session-a|Valid"]).joined(separator: "\n")
        let result = parse(text, wanted: Set(unsafe + ["session-a"]))
        XCTAssertEqual(Set(result.names.keys), ["session-a"])
        XCTAssertEqual(result.names["session-a"]?.text, "Valid")
        XCTAssertEqual(result.status,
                       .loaded(names: 1, skippedRows: unsafe.count + 1, entryLimitReached: false))
    }

    func testInvalidUTF8InIDOrWantedNameSkipsRowButOtherColumnsAreIgnored() {
        var bytes = Array("session-a|".utf8) + [0xFF, 0x0A]
        bytes += [0xFF] + Array("|Invalid ID\n".utf8)
        bytes += Array("unrelated|".utf8) + [0xFF, 0x0A]
        bytes += Array("session-a|Good|".utf8) + [0xFF, 0x7C, 0xFE, 0x0A]
        let result = SavedSessionNamesReader.parse(bytes, wanted: ["session-a"])
        XCTAssertEqual(result.names["session-a"]?.text, "Good")
        XCTAssertEqual(result.status, .loaded(names: 1, skippedRows: 2, entryLimitReached: false))
    }

    func test8192ByteLineBoundaryAndOverlongRowDoNotHideLaterAlias() {
        let prefix = "session-a|At bound|"
        let atBound = prefix + String(repeating: "x", count: 8_192 - prefix.utf8.count)
        let exact = parse(atBound + "\r\n")
        XCTAssertEqual(exact.names["session-a"]?.text, "At bound")
        XCTAssertEqual(exact.status, .loaded(names: 1, skippedRows: 0, entryLimitReached: false))
        let over = parse(atBound + "x\nsession-a|Later valid\n")
        XCTAssertEqual(over.names["session-a"]?.text, "Later valid")
        XCTAssertEqual(over.status, .loaded(names: 1, skippedRows: 1, entryLimitReached: false))
    }

    func testNamesAreSanitizedBoundedAndInvisibleBoundedPrefixFallsThrough() {
        let prefix = String(repeating: "\u{2060}", count: 180)
        let result = parse("session-a|\(prefix)Outside bound\nsession-a| A\tB\u{1B}\u{202E}\u{2066}C |ignored\n")
        XCTAssertEqual(result.names["session-a"]?.text, "A BC")
        let long = parse("session-a|" + String(repeating: "é", count: 257))
        XCTAssertEqual(long.names["session-a"]?.text, String(repeating: "é", count: 256))
        XCTAssertEqual(long.names["session-a"]?.text.utf8.count, 512)
        XCTAssertEqual(long.names["session-a"]?.truncated, true)
    }

    func test4096EntryLimitAndUnrelatedRowsDoNotConsumeCapacityOrCounts() {
        let keys = (0...4_096).map { "session-\($0)" }
        let rows = ["unrelated|\u{2060}"] + keys.map { "\($0)|Name \($0)" }
        let result = parse(rows.joined(separator: "\n"), wanted: Set(keys))
        XCTAssertEqual(result.names.count, 4_096)
        XCTAssertNil(result.names[keys.last!])
        XCTAssertEqual(result.status, .loaded(names: 4_096, skippedRows: 0, entryLimitReached: true))
        let exact = parse(keys.dropLast().map { "\($0)|Name" }.joined(separator: "\n"), wanted: Set(keys))
        XCTAssertEqual(exact.status, .loaded(names: 4_096, skippedRows: 0, entryLimitReached: false))
    }

    func testEmptyWantedSetRetainsNothingAndDoesNotParseMalformedRows() {
        let result = SavedSessionNamesReader.parse([0xFF, 0x0A] + Array("no pipes\nsession-a|Name".utf8),
                                                  wanted: [])
        XCTAssertTrue(result.names.isEmpty)
        XCTAssertEqual(result.status, .loaded(names: 0, skippedRows: 0, entryLimitReached: false))
    }

    func testSyntheticHomeMissingAndEmptyFileHaveDistinctStatuses() throws {
        let home = try SyntheticHome()
        switch home.roots.openSavedSessionNames() {
        case .failure(let status): XCTAssertEqual(status, .notPresent)
        case .success: XCTFail("Missing synthetic file must not open")
        }
        try home.write(".copilot-sessions", "")
        let result = try load(home)
        XCTAssertTrue(result.names.isEmpty)
        XCTAssertEqual(result.status, .loaded(names: 0, skippedRows: 0, entryLimitReached: false))
    }

    func testSyntheticHomeSymlinkHardLinkDirectoryAndFIFOAreRefused() throws {
        let home = try SyntheticHome()
        let destination = try home.write("outside-names", "session-a|Never follow\n")
        let original = try Data(contentsOf: destination)
        let namesFile = home.path(".copilot-sessions")
        try FileManager.default.createSymbolicLink(at: namesFile, withDestinationURL: destination)
        assertOpenFailure(home, .refused(.symbolicLink))
        try FileManager.default.removeItem(at: namesFile)
        try FileManager.default.linkItem(at: destination, to: namesFile)
        assertOpenFailure(home, .refused(.hardLinked))
        try FileManager.default.removeItem(at: namesFile)
        try home.directory(".copilot-sessions")
        assertOpenFailure(home, .refused(.notRegularFile))
        try FileManager.default.removeItem(at: namesFile)
        XCTAssertEqual(mkfifo(namesFile.path, 0o600), 0)
        assertOpenFailure(home, .refused(.notRegularFile))
        XCTAssertEqual(try Data(contentsOf: destination), original)
    }

    func testOneMiBFileBoundaryAndOversizeFileRefusal() throws {
        let home = try SyntheticHome()
        let prefix = "session-a|Allowed\n"
        let atBound = prefix + String(repeating: "\n", count: (1 << 20) - prefix.utf8.count)
        try home.write(".copilot-sessions", atBound)
        XCTAssertEqual(try load(home).names["session-a"]?.text, "Allowed")
        try home.write(".copilot-sessions", atBound + "\n")
        let refused = try load(home)
        XCTAssertEqual(refused.status, .tooLarge)
        XCTAssertTrue(refused.names.isEmpty)
    }

    func testChangedDescriptorAndUnavailableSyntheticHomeReturnFixedFailure() throws {
        let home = try SyntheticHome()
        let path = try home.write(".copilot-sessions", "session-a|Before\n")
        let (file, info) = try home.roots.openSavedSessionNames().get()
        try home.append(path, Data("session-a|After\n".utf8))
        let changed = SavedSessionNamesReader.read(file: file, stat: info, wanted: ["session-a"])
        XCTAssertEqual(changed.status, .refused(.identityChanged))
        XCTAssertTrue(changed.names.isEmpty)
        switch SourceRoots(homeDirectory: nil).openSavedSessionNames() {
        case .failure(let status): XCTAssertEqual(status, .homeUnavailable)
        case .success: XCTFail("An unavailable home must not open")
        }
    }

    private func assertOpenFailure(
        _ home: SyntheticHome, _ expected: SavedNamesStatus,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        switch home.roots.openSavedSessionNames() {
        case .failure(let status): XCTAssertEqual(status, expected, file: file, line: line)
        case .success: XCTFail("Expected guarded-file refusal", file: file, line: line)
        }
    }
}
