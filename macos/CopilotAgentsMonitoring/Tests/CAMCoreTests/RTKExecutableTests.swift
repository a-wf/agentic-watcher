import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class RTKExecutableTests: XCTestCase {
    private func executable(_ home: SyntheticHome, _ name: String = "bin/synthetic-rtk") throws -> URL {
        // Executable permission is tested on inert bytes; never run this file.
        let url = try home.write(name, "synthetic inert executable")
        XCTAssertEqual(chmod(url.deletingLastPathComponent().path, 0o700), 0)
        XCTAssertEqual(chmod(url.path, 0o700), 0)
        return url
    }

    func testRegularOwnedExecutableAndSymlinkResolveToExactIdentityWithoutExecuting() throws {
        let home = try SyntheticHome(createRoots: false)
        let file = try executable(home)
        let direct = try RTKExecutableValidator.validate(path: file.path).get()
        XCTAssertEqual(direct.requestedPath, file.path)
        XCTAssertEqual(direct.resolvedPath, file.path)
        XCTAssertFalse(direct.isLinked)
        XCTAssertEqual(direct.ownerUID, UInt32(getuid()))
        XCTAssertEqual(direct.size, Int64("synthetic inert executable".utf8.count))
        let link = home.path("bin/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let linked = try RTKExecutableValidator.validate(path: link.path).get()
        XCTAssertEqual(linked.requestedPath, link.path)
        XCTAssertEqual(linked.resolvedPath, direct.resolvedPath)
        XCTAssertEqual(linked.inode, direct.inode)
        XCTAssertTrue(linked.isLinked)
        XCTAssertNotEqual(linked, direct, "Approval also binds the configured path")
    }

    func testRejectsRelativeNulOverlongMissingDirectoryAndNonExecutable() throws {
        let home = try SyntheticHome(createRoots: false)
        XCTAssertEqual(RTKExecutableValidator.validate(path: "rtk"), .failure(.notAbsolute))
        XCTAssertEqual(RTKExecutableValidator.validate(path: "/bad\0path"), .failure(.invalidPath))
        XCTAssertEqual(RTKExecutableValidator.validate(path: "/" + String(repeating: "a", count: Int(PATH_MAX))),
                       .failure(.invalidPath))
        XCTAssertEqual(RTKExecutableValidator.validate(path: home.path("absent").path), .failure(.notFound))
        XCTAssertEqual(RTKExecutableValidator.validate(path: home.url.path), .failure(.notRegularFile))
        let file = try executable(home)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        XCTAssertEqual(RTKExecutableValidator.validate(path: file.path), .failure(.notExecutable))
        let fifo = home.path("bin/fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o700), 0)
        XCTAssertEqual(RTKExecutableValidator.validate(path: fifo.path), .failure(.notRegularFile))
    }

    func testRejectsWritablePrivilegedOrDifferentlyOwnedFilesAndUnsafeImmediateFolder() throws {
        let home = try SyntheticHome(createRoots: false)
        let file = try executable(home)
        for mode: mode_t in [0o720, 0o702, 0o777] {
            XCTAssertEqual(chmod(file.path, mode), 0)
            XCTAssertEqual(RTKExecutableValidator.validate(path: file.path), .failure(.writableByOthers))
        }
        for mode: mode_t in [0o4700, 0o2700] {
            XCTAssertEqual(chmod(file.path, mode), 0)
            XCTAssertEqual(RTKExecutableValidator.validate(path: file.path), .failure(.privilegedMode))
        }
        XCTAssertEqual(chmod(file.path, 0o700), 0)
        if getuid() != 0 {
            XCTAssertEqual(RTKExecutableValidator.validate(path: file.path, currentUID: getuid() &+ 1),
                           .failure(.unsafeOwner))
        }
        for mode: mode_t in [0o770, 0o707] {
            XCTAssertEqual(chmod(file.deletingLastPathComponent().path, mode), 0)
            XCTAssertEqual(RTKExecutableValidator.validate(path: file.path), .failure(.unsafeDirectory))
        }
        XCTAssertEqual(chmod(file.deletingLastPathComponent().path, 0o700), 0)
    }

    func testContentReplacementModeTimestampAndSymlinkRetargetChangeApprovalIdentity() throws {
        let home = try SyntheticHome(createRoots: false)
        let file = try executable(home)
        let initial = try RTKExecutableValidator.validate(path: file.path).get()
        try home.append(file, Data("changed".utf8))
        let appended = try RTKExecutableValidator.validate(path: file.path).get()
        XCTAssertNotEqual(initial, appended)
        XCTAssertEqual(chmod(file.path, 0o500), 0)
        let modeChanged = try RTKExecutableValidator.validate(path: file.path).get()
        XCTAssertNotEqual(appended, modeChanged)
        try home.setModified(file, home.now.addingTimeInterval(10))
        let dateChanged = try RTKExecutableValidator.validate(path: file.path).get()
        XCTAssertNotEqual(modeChanged, dateChanged)
        try FileManager.default.moveItem(at: file, to: home.path("bin/old"))
        let replacement = try executable(home)
        let replaced = try RTKExecutableValidator.validate(path: replacement.path).get()
        XCTAssertNotEqual(dateChanged.inode, replaced.inode)
        let link = home.path("bin/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: replacement)
        let before = try RTKExecutableValidator.validate(path: link.path).get()
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home.path("bin/old"))
        XCTAssertNotEqual(before, try RTKExecutableValidator.validate(path: link.path).get())
    }

    func testCandidateSearchStopsAtFirstUnsafeExistingPathWithoutFallingThrough() {
        var checked: [String] = []
        let result = RTKExecutableValidator.locate(candidates: ["/missing", "/unsafe", "/valid"]) { path in
            checked.append(path)
            switch path {
            case "/missing": return .failure(.notFound)
            case "/unsafe": return .failure(.writableByOthers)
            default: return .success(rtkIdentity(path: path))
            }
        }
        XCTAssertEqual(checked, ["/missing", "/unsafe"])
        XCTAssertEqual(result, .rejected(path: "/unsafe", reason: .writableByOthers, userSelected: false))
    }

    func testCandidateSearchSkipsOnlyMissingAndReportsFoundOrNotFound() {
        let identity = rtkIdentity(path: "/valid")
        XCTAssertEqual(RTKExecutableValidator.locate(candidates: ["/missing", "/valid", "/later"]) {
            $0 == "/missing" ? .failure(.notFound) : .success(identity)
        }, .found(identity, userSelected: false))
        XCTAssertEqual(RTKExecutableValidator.locate(candidates: ["/missing"]) { _ in .failure(.notFound) },
                       .notFound(candidates: ["/missing"]))
        XCTAssertEqual(RTKExecutableValidator.defaultCandidates(homeDirectory: "/synthetic-home/"), [
            "/opt/homebrew/bin/rtk", "/usr/local/bin/rtk", "/synthetic-home/.cargo/bin/rtk",
            "/synthetic-home/.local/bin/rtk"
        ])
        for home in [nil, "relative"] as [String?] {
            XCTAssertEqual(RTKExecutableValidator.defaultCandidates(homeDirectory: home),
                           ["/opt/homebrew/bin/rtk", "/usr/local/bin/rtk"])
        }
    }
}
