import Darwin
import Foundation
import XCTest
@testable import M1PrototypeCore

final class LiveSourceGuardTests: SyntheticFilesystemTestCase {
    func testReadsOnlyExplicitlySelectedSyntheticFile() throws {
        let payload = syntheticJSONL([syntheticEvent("subagent.started")])
        let selected = try filesystem.file("session-state/SYNTHETIC-SELECTED/events.jsonl", data: payload)
        // A sibling file must not be discovered or mixed into the selected file.
        _ = try filesystem.file(
            "session-state/SYNTHETIC-SIBLING/events.jsonl",
            data: syntheticJSONL([syntheticEvent("subagent.failed")])
        )
        let read = try readSynthetic(selected.path).get()
        XCTAssertEqual(read.data, payload)
        XCTAssertFalse(read.truncated)
    }

    func testRegularFileDirectlyBeneathApprovedRootIsAccepted() throws {
        let selected = try filesystem.file("session-state/events.jsonl", data: Data("SYNTHETIC".utf8))
        let read = try readSynthetic(selected.path).get()
        XCTAssertEqual(read.data, Data("SYNTHETIC".utf8))
    }

    func testHardLinkedSyntheticFileIsRefused() throws {
        let selected = try filesystem.file(
            "session-state/SYNTHETIC-HARDLINK/events.jsonl",
            data: syntheticJSONL([syntheticEvent("subagent.started")])
        )
        // Both entries are disposable; the second is outside the injected root.
        let aliasDirectory = try filesystem.directory("SYNTHETIC-HARDLINK-OUTSIDE")
        let alias = aliasDirectory.appendingPathComponent("events.jsonl")
        try FileManager.default.linkItem(at: selected, to: alias)

        var info = stat()
        XCTAssertEqual(lstat(selected.path, &info), 0)
        XCTAssertEqual(info.st_nlink, 2, "Fixture must be a real hard link, not a copied file")
        assertRejected(readSynthetic(selected.path), .hardLinked)
        XCTAssertEqual(
            SourceRejection.hardLinked.displayText,
            "Selection rejected: hard-linked files are not accepted"
        )
    }

    func testRelativeAndWrongNameSelectionsRefusedBeforeRootHook() throws {
        let wrongName = try filesystem.file("session-state/SYNTHETIC/other.jsonl")
        for (path, reason) in [
            ("SYNTHETIC/events.jsonl", SourceRejection.notAbsolutePath),
            (wrongName.path, SourceRejection.notEventsFile)
        ] {
            let result = LiveSourceGuard.readBounded(
                selectedPath: path, limits: .m1,
                approvedRoot: {
                    XCTFail("Lexically invalid synthetic selections must not reach root resolution")
                    return nil
                }
            )
            assertRejected(result, reason)
        }
    }

    func testMissingSelectedFileIsRefused() {
        let path = filesystem.approvedRoot.appendingPathComponent("SYNTHETIC-MISSING/events.jsonl").path
        assertRejected(readSynthetic(path), .notFound)
    }

    func testDirectoryNamedEventsJSONLIsRefused() throws {
        let directory = try filesystem.directory("session-state/SYNTHETIC/events.jsonl")
        assertRejected(readSynthetic(directory.path), .notRegularFile)
    }

    func testFIFONamedEventsJSONLIsRefusedWithoutOpening() throws {
        let directory = try filesystem.directory("session-state/SYNTHETIC-FIFO")
        let fifo = directory.appendingPathComponent("events.jsonl")
        XCTAssertEqual(mkfifo(fifo.path, mode_t(0o600)), 0)
        assertRejected(readSynthetic(fifo.path), .notRegularFile)
    }

    func testSelectedSymlinksAreRefusedForInsideOutsideAndMissingTargets() throws {
        let inside = try filesystem.file("session-state/SYNTHETIC-TARGET/events.jsonl")
        let outside = try filesystem.file("otel/SYNTHETIC-TARGET/events.jsonl")
        let missing = filesystem.base.appendingPathComponent("SYNTHETIC-MISSING/events.jsonl")
        for (index, target) in [inside, outside, missing].enumerated() {
            let directory = try filesystem.directory("session-state/SYNTHETIC-LINK-\(index)")
            let link = directory.appendingPathComponent("events.jsonl")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            assertRejected(readSynthetic(link.path), .symbolicLink)
        }
    }

    func testOutsideOTelAndRootPrefixSiblingAreRefused() throws {
        for relativePath in [
            "otel/SYNTHETIC/events.jsonl",
            "session-state-other/SYNTHETIC/events.jsonl",
            "SYNTHETIC-OTHER/events.jsonl"
        ] {
            let selected = try filesystem.file(relativePath)
            assertRejected(readSynthetic(selected.path), .outsideApprovedRoot)
        }
    }

    func testDotDotCannotEscapeCanonicalRoot() throws {
        _ = try filesystem.file("otel/events.jsonl")
        let path = filesystem.approvedRoot.path + "/../otel/events.jsonl"
        assertRejected(readSynthetic(path), .outsideApprovedRoot)
    }

    func testIntermediateDirectorySymlinkEscapingRootIsRefused() throws {
        let outside = try filesystem.directory("SYNTHETIC-OUTSIDE")
        _ = try filesystem.file("SYNTHETIC-OUTSIDE/events.jsonl")
        let link = filesystem.approvedRoot.appendingPathComponent("SYNTHETIC-ESCAPE")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        assertRejected(readSynthetic(link.appendingPathComponent("events.jsonl").path), .outsideApprovedRoot)
    }

    func testIntermediateDirectorySymlinkRemainingInsideRootIsAccepted() throws {
        let target = try filesystem.directory("session-state/SYNTHETIC-INNER")
        let payload = Data("SYNTHETIC INNER".utf8)
        _ = try filesystem.file("session-state/SYNTHETIC-INNER/events.jsonl", data: payload)
        let link = filesystem.approvedRoot.appendingPathComponent("SYNTHETIC-ALIAS")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let read = try readSynthetic(link.appendingPathComponent("events.jsonl").path).get()
        XCTAssertEqual(read.data, payload)
    }

    func testApprovedRootMayItselfBeSymlinked() throws {
        let payload = Data("SYNTHETIC ROOT ALIAS".utf8)
        _ = try filesystem.file("session-state/SYNTHETIC/events.jsonl", data: payload)
        let alias = filesystem.base.appendingPathComponent("SYNTHETIC-ROOT-ALIAS")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: filesystem.approvedRoot)
        let read = try LiveSourceGuard.readBounded(
            selectedPath: alias.appendingPathComponent("SYNTHETIC/events.jsonl").path,
            limits: .m1,
            approvedRoot: { alias.path }
        ).get()
        XCTAssertEqual(read.data, payload)
        XCTAssertFalse(read.truncated)
    }

    func testUnavailableMissingRelativeAndNonDirectoryApprovedRootsAreRefused() throws {
        let selected = try filesystem.file("session-state/SYNTHETIC/events.jsonl")
        let nonDirectory = try filesystem.file("SYNTHETIC-NOT-A-DIRECTORY")
        let roots: [String?] = [
            nil,
            filesystem.base.appendingPathComponent("SYNTHETIC-MISSING-ROOT").path,
            "SYNTHETIC-RELATIVE-ROOT",
            nonDirectory.path
        ]
        for root in roots {
            let result = LiveSourceGuard.readBounded(
                selectedPath: selected.path, limits: .m1, approvedRoot: { root }
            )
            assertRejected(result, .approvedRootUnavailable)
        }
    }

    func testEmptySyntheticFileIsAcceptedWithoutTruncation() throws {
        let selected = try filesystem.file("session-state/SYNTHETIC/events.jsonl")
        let read = try readSynthetic(selected.path, limits: IngestLimits(maxInputBytes: 1)).get()
        XCTAssertTrue(read.data.isEmpty)
        XCTAssertFalse(read.truncated)
    }

    func testReaderAtByteLimitAndOneByteAboveUsesProbeWithoutReturningIt() throws {
        let payload = Data([0, 1, 2, 3, 4])
        let selected = try filesystem.file("session-state/SYNTHETIC/events.jsonl", data: payload)
        let limits = IngestLimits(maxInputBytes: payload.count)
        let atLimit = try readSynthetic(selected.path, limits: limits).get()
        XCTAssertEqual(atLimit.data, payload)
        XCTAssertFalse(atLimit.truncated)

        try (payload + Data([5])).write(to: selected)
        let aboveLimit = try readSynthetic(selected.path, limits: limits).get()
        XCTAssertEqual(aboveLimit.data, payload)
        XCTAssertTrue(aboveLimit.truncated)
    }

    func testReaderDefaultOneMiBBoundaryAndProbe() throws {
        let payload = Data(repeating: 0x58, count: 1_048_576)
        let selected = try filesystem.file("session-state/SYNTHETIC/events.jsonl", data: payload)
        let atLimit = try readSynthetic(selected.path).get()
        XCTAssertEqual(atLimit.data, payload)
        XCTAssertFalse(atLimit.truncated)
        try (payload + Data([0x59])).write(to: selected)
        let aboveLimit = try readSynthetic(selected.path).get()
        XCTAssertEqual(aboveLimit.data, payload)
        XCTAssertTrue(aboveLimit.truncated)
    }

    func testReplacementBetweenSelectionStatAndCanonicalStatIsRefused() throws {
        let payload = Data("SYNTHETIC SAME BYTES DIFFERENT INODE".utf8)
        let selected = try filesystem.file("session-state/SYNTHETIC/events.jsonl", data: payload)
        let savedOriginal = selected.deletingLastPathComponent().appendingPathComponent("SYNTHETIC-original")
        var mutationError: Error?
        let result = LiveSourceGuard.readBounded(
            selectedPath: selected.path,
            limits: .m1,
            approvedRoot: {
                do {
                    // Retain the old inode so reuse cannot make this test flaky.
                    try FileManager.default.moveItem(at: selected, to: savedOriginal)
                    try payload.write(to: selected)
                } catch {
                    mutationError = error
                }
                return self.filesystem.approvedRoot.path
            }
        )
        if let mutationError { throw mutationError }
        assertRejected(result, .identityChanged)
    }
}
