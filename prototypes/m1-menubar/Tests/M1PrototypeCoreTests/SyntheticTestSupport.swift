import Foundation
import XCTest
@testable import M1PrototypeCore

// All test input is fabricated here or inline. No Copilot source is sampled.
func syntheticObject(_ fields: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

func syntheticEvent(_ type: String, id: String = "SYNTHETIC-A") -> String {
    syntheticObject(["type": type, "data": ["toolCallId": id]])
}

func syntheticJSONL(_ lines: [String]) -> Data {
    Data(lines.map { $0 + "\n" }.joined().utf8)
}

func assertIssues(
    _ result: ParseResult,
    _ expected: [IngestIssue: Int],
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(
        Dictionary(uniqueKeysWithValues: result.issues.map { ($0.issue, $0.count) }),
        expected,
        file: file,
        line: line
    )
}

/// All filesystem tests stay inside one uniquely named disposable directory.
/// The real approved-root resolver and public live-load overload are never used.
final class SyntheticFilesystem {
    let base: URL
    let approvedRoot: URL

    init() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("CAM-M1-SYNTHETIC-\(UUID().uuidString)", isDirectory: true)
        approvedRoot = base.appendingPathComponent("session-state", isDirectory: true)
        try FileManager.default.createDirectory(at: approvedRoot, withIntermediateDirectories: true)
    }

    func directory(_ relativePath: String) throws -> URL {
        let url = base.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func file(_ relativePath: String, data: Data = Data()) throws -> URL {
        let url = base.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: url)
        return url
    }

    func cleanup() throws {
        try FileManager.default.removeItem(at: base)
    }
}

class SyntheticFilesystemTestCase: XCTestCase {
    var filesystem: SyntheticFilesystem!

    override func setUpWithError() throws {
        try super.setUpWithError()
        filesystem = try SyntheticFilesystem()
    }

    override func tearDownWithError() throws {
        defer { filesystem = nil }
        try filesystem?.cleanup()
        try super.tearDownWithError()
    }

    func readSynthetic(
        _ path: String, limits: IngestLimits = .m1
    ) -> Result<BoundedRead, SourceRejection> {
        LiveSourceGuard.readBounded(
            selectedPath: path, limits: limits, approvedRoot: { self.filesystem.approvedRoot.path }
        )
    }

    func loadSynthetic(
        _ path: String, limits: IngestLimits = .m1, now: Date = Date(timeIntervalSince1970: 123)
    ) -> MonitorSnapshot {
        SnapshotLoader.loadLive(
            selectedPath: path,
            limits: limits,
            now: now,
            approvedRoot: { self.filesystem.approvedRoot.path }
        )
    }

    func assertRejected(
        _ result: Result<BoundedRead, SourceRejection>,
        _ expected: SourceRejection,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch result {
        case .failure(let reason): XCTAssertEqual(reason, expected, file: file, line: line)
        case .success: XCTFail("Synthetic selection was unexpectedly accepted", file: file, line: line)
        }
    }
}
