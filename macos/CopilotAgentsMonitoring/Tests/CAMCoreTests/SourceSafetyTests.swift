import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class SourceSafetyTests: XCTestCase {
    func testOnlyExactRootsAreAvailableAndMissingDoesNotFallBack() throws {
        let home = try SyntheticHome(createRoots: false)
        try home.directory("session-state")
        try home.write("events.jsonl", "{}\n")
        for kind in SourceKind.allCases {
            guard case .failure(.missing) = home.roots.open(kind) else {
                return XCTFail("Must not search alternate roots")
            }
        }
        try home.directory(".copilot/session-state")
        try home.directory(".copilot/otel")
        for kind in SourceKind.allCases {
            _ = try home.roots.open(kind).get()
            XCTAssertEqual(home.roots.watchPath(for: kind),
                           home.path(".copilot/\(kind.rootComponent)").path)
        }
        for anchor in [nil, "relative/path"] as [String?] {
            guard case .failure(.homeUnavailable) = SourceRoots(homeDirectory: anchor).open(.otel) else {
                return XCTFail("Invalid anchor must be unavailable")
            }
        }
    }

    func testSymlinkAtCopilotComponentIsRefused() throws {
        let home = try SyntheticHome(createRoots: false)
        let outside = try home.directory("outside")
        try home.directory("outside/session-state")
        try home.directory("outside/otel")
        try FileManager.default.createSymbolicLink(at: home.path(".copilot"), withDestinationURL: outside)
        for kind in SourceKind.allCases {
            guard case .failure(.rejected(.symbolicLink)) = home.roots.open(kind) else {
                return XCTFail("Symlinked .copilot must be refused")
            }
        }
    }

    func testSymlinkAndNonDirectoryAtLeafRootsAreRefused() throws {
        let home = try SyntheticHome(createRoots: false)
        try home.directory(".copilot")
        let outside = try home.directory("outside")
        try FileManager.default.createSymbolicLink(
            at: home.path(".copilot/session-state"), withDestinationURL: outside
        )
        try home.write(".copilot/otel", "not a directory")
        guard case .failure(.rejected(.symbolicLink)) = home.roots.open(.sessionEvents) else {
            return XCTFail("Symlinked root must be refused")
        }
        guard case .failure(.rejected(.notDirectory)) = home.roots.open(.otel) else {
            return XCTFail("Regular file is not a root")
        }
    }

    func testDiscoveryIsImmediateAndUsesExactCandidateNames() throws {
        let home = try SyntheticHome()
        try home.events("parent", [event("session.start")])
        try home.write(".copilot/session-state/parent/children/child/events.jsonl", "{}\n")
        try home.write(".copilot/session-state/.hidden/events.jsonl", "{}\n")
        try home.directory(".copilot/session-state/empty")
        try home.write(".copilot/session-state/loose.jsonl", "{}\n")
        try home.otel("valid", [])
        for name in ["copilot-otel-.jsonl", "copilot-otel-x.json", "other.jsonl",
                     "nested/copilot-otel-hidden.jsonl"] {
            try home.write(".copilot/otel/\(name)", "{}\n")
        }
        let sessions = SourceDiscovery.discover(
            kind: .sessionEvents, root: try home.roots.open(.sessionEvents).get()
        )
        XCTAssertEqual(sessions.files.map(\.relativePath), ["parent/events.jsonl"])
        XCTAssertEqual(sessions.files.first?.sessionKey, "parent")
        XCTAssertEqual(sessions.directoriesWithoutEventsFile, 1)
        XCTAssertEqual(sessions.ignoredEntries, 2)
        let otel = SourceDiscovery.discover(kind: .otel, root: try home.roots.open(.otel).get())
        XCTAssertEqual(otel.files.map(\.relativePath), ["copilot-otel-valid.jsonl"])
        XCTAssertEqual(otel.ignoredEntries, 4)
        XCTAssertNil(otel.files.first?.sessionKey)
    }

    func testSessionDiscoveryRejectsLinkedAndNonRegularEvents() throws {
        let home = try SyntheticHome()
        let outside = try home.write("outside/events.jsonl", "{}\n")
        try FileManager.default.createSymbolicLink(
            at: home.path(".copilot/session-state/linked-dir"),
            withDestinationURL: outside.deletingLastPathComponent()
        )
        try home.directory(".copilot/session-state/linked-file")
        try FileManager.default.createSymbolicLink(
            at: home.path(".copilot/session-state/linked-file/events.jsonl"), withDestinationURL: outside
        )
        try home.directory(".copilot/session-state/hard-file")
        try FileManager.default.linkItem(
            at: outside, to: home.path(".copilot/session-state/hard-file/events.jsonl")
        )
        try home.directory(".copilot/session-state/directory-file/events.jsonl")
        try home.directory(".copilot/session-state/fifo-file")
        XCTAssertEqual(mkfifo(home.path(".copilot/session-state/fifo-file/events.jsonl").path, 0o600), 0)
        let found = SourceDiscovery.discover(
            kind: .sessionEvents, root: try home.roots.open(.sessionEvents).get()
        )
        XCTAssertTrue(found.files.isEmpty)
        XCTAssertEqual(found.rejected[.symbolicLink], 2)
        XCTAssertEqual(found.rejected[.hardLinked], 1)
        XCTAssertEqual(found.rejected[.notRegularFile], 2)
    }

    func testOTelDiscoveryRejectsSymlinkHardLinkFIFOAndDirectory() throws {
        let home = try SyntheticHome()
        let outside = try home.write("outside.jsonl", "{}\n")
        try FileManager.default.createSymbolicLink(
            at: home.path(".copilot/otel/copilot-otel-link.jsonl"), withDestinationURL: outside
        )
        try FileManager.default.linkItem(
            at: outside, to: home.path(".copilot/otel/copilot-otel-hard.jsonl")
        )
        try home.directory(".copilot/otel/copilot-otel-dir.jsonl")
        XCTAssertEqual(mkfifo(home.path(".copilot/otel/copilot-otel-fifo.jsonl").path, 0o600), 0)
        try home.write(".copilot/otel/copilot-otel-bad name.jsonl", "{}\n")
        let found = SourceDiscovery.discover(kind: .otel, root: try home.roots.open(.otel).get())
        XCTAssertTrue(found.files.isEmpty)
        XCTAssertEqual(found.rejected[.symbolicLink], 1)
        XCTAssertEqual(found.rejected[.hardLinked], 1)
        XCTAssertEqual(found.rejected[.notRegularFile], 2)
        XCTAssertEqual(found.rejected[.invalidName], 1)
    }

    func testReopenRejectsIdentityAndContainerSwapsAfterDiscovery() throws {
        let home = try SyntheticHome()
        let original = try home.events("session-a", [event("session.start")])
        let root = try home.roots.open(.sessionEvents).get()
        let discovered = try XCTUnwrap(SourceDiscovery.discover(kind: .sessionEvents, root: root).files.first)
        try FileManager.default.moveItem(at: original, to: home.path("old-events.jsonl"))
        try home.events("session-a", [event("session.start")])
        assertRejected(SourceDiscovery.openForRead(discovered, root: root), .identityChanged)
        try FileManager.default.moveItem(
            at: original.deletingLastPathComponent(), to: home.path("old-container")
        )
        try FileManager.default.createSymbolicLink(
            at: original.deletingLastPathComponent(), withDestinationURL: home.path("old-container")
        )
        assertRejected(SourceDiscovery.openForRead(discovered, root: root), .symbolicLink)
    }

    func testSafeEntryPolicyRejectsTraversalHiddenAndUnsupportedNames() throws {
        for name in ["", ".", "..", ".hidden", "../escape", "/absolute", "a/b", "a\\b",
                     "white space", "é", "line\nbreak", "nul\0suffix", String(repeating: "a", count: 256)] {
            XCTAssertFalse(SecureFS.isSafeEntryName(name), "Accepted \(name.debugDescription)")
        }
        for name in ["session-123", "A_b.c+d:e@f", String(repeating: "a", count: 255)] {
            XCTAssertTrue(SecureFS.isSafeEntryName(name))
        }
        let home = try SyntheticHome()
        let root = try home.roots.open(.otel).get()
        assertRejected(SecureFS.openRegularFile(in: root, name: "../outside.jsonl"), .invalidName)
        assertRejected(SecureFS.openDirectory(in: root, name: ".."), .invalidName)
        assertRejected(SecureFS.openRegularFile(in: root, name: "missing.jsonl"), .notFound)
    }

    func testUnreadableFilesAndRootsReportPermissionDenied() throws {
        guard geteuid() != 0 else { throw XCTSkip("Permission bits are bypassed by root") }
        let home = try SyntheticHome()
        let target = try home.otel("unreadable", [chatSpan("permission")])
        let root = try home.roots.open(.otel).get()
        XCTAssertEqual(chmod(target.path, 0), 0)
        defer { chmod(target.path, 0o600) }
        assertRejected(SecureFS.openRegularFile(in: root, name: target.lastPathComponent), .permissionDenied)
        let otelRoot = home.path(".copilot/otel")
        XCTAssertEqual(chmod(otelRoot.path, 0), 0)
        defer { chmod(otelRoot.path, 0o700) }
        guard case .failure(.rejected(.permissionDenied)) = home.roots.open(.otel) else {
            return XCTFail("Unreadable root should report permission denial")
        }
    }

    func testDirectoryEnumerationHonorsBoundWithoutReadingContents() throws {
        let home = try SyntheticHome()
        for index in 0..<4 { try home.otel("entry-\(index)", []) }
        let root = try home.roots.open(.otel).get()
        let first = SecureFS.listNames(in: root, limit: 2)
        let second = SecureFS.listNames(in: root, limit: 10)
        XCTAssertEqual(first.names.count, 2)
        XCTAssertTrue(first.truncated)
        XCTAssertFalse(first.failed)
        XCTAssertEqual(second.names.count, 4)
        XCTAssertFalse(second.truncated)
    }
}
