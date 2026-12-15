import Darwin
import Foundation
import XCTest
@testable import CAMCore

// All source and store fixtures live below this disposable home. Never use
// SourceRoots.currentUser(), the public Collector initializer, or service.start().
final class SyntheticHome {
    let url: URL
    let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!
    var roots: SourceRoots { SourceRoots(homeDirectory: url.path) }
    var storeURL: URL { url.appendingPathComponent("aggregate-store", isDirectory: true) }

    init(createRoots: Bool = true) throws {
        // macOS Foundation canonicalization strips /private back off this path.
        // Use POSIX realpath so SQLite NOFOLLOW sees no symlinked ancestors.
        guard let canonical = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { free(canonical) }
        url = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
            .appendingPathComponent("CAMCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        if createRoots {
            try directory(".copilot/session-state")
            try directory(".copilot/otel")
        }
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func path(_ relative: String) -> URL {
        precondition(!relative.hasPrefix("/") && !relative.split(separator: "/").contains(".."))
        return url.appendingPathComponent(relative)
    }

    @discardableResult
    func directory(_ relative: String) throws -> URL {
        let target = path(relative)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        return target
    }

    @discardableResult
    func write(_ relative: String, _ data: Data) throws -> URL {
        let target = path(relative)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: target)
        try setModified(target, now)
        return target
    }

    @discardableResult
    func write(_ relative: String, _ text: String) throws -> URL {
        try write(relative, Data(text.utf8))
    }

    @discardableResult
    func events(_ session: String, _ objects: [[String: Any]]) throws -> URL {
        try write(".copilot/session-state/\(session)/events.jsonl", jsonLines(objects))
    }

    @discardableResult
    func otel(_ suffix: String, _ objects: [[String: Any]]) throws -> URL {
        try write(".copilot/otel/copilot-otel-\(suffix).jsonl", jsonLines(objects))
    }

    func append(_ target: URL, _ data: Data) throws {
        precondition(target.path.hasPrefix(url.path + "/"))
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try setModified(target, now)
    }

    func setModified(_ target: URL, _ date: Date) throws {
        precondition(target.path.hasPrefix(url.path + "/"))
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
    }

    func collector(
        settings: MonitorSettings = .default, persistent: Bool = false
    ) -> Collector {
        Collector(roots: roots, settings: settings,
                  storeLocation: persistent ? .directory(storeURL) : .inMemory)
    }
}

let syntheticTimestamp = "2026-11-10T12:00:00Z"

func event(
    _ type: String, _ data: [String: Any] = [:], timestamp: String? = syntheticTimestamp
) -> [String: Any] {
    var object: [String: Any] = ["type": type, "data": data]
    if let timestamp { object["timestamp"] = timestamp }
    return object
}

func chatSpan(
    _ id: String, session: String? = nil, input: Any? = 100, output: Any? = 20,
    extra: [String: Any] = [:]
) -> [String: Any] {
    var attributes: [String: Any] = [
        "gen_ai.operation.name": "chat", "gen_ai.response.model": "synthetic-model"
    ]
    if let session { attributes["gen_ai.conversation.id"] = session }
    if let input { attributes["gen_ai.usage.input_tokens"] = input }
    if let output { attributes["gen_ai.usage.output_tokens"] = output }
    attributes.merge(extra) { _, value in value }
    return [
        "name": "chat synthetic", "traceId": "SYNTHETIC_TRACE_ID", "spanId": id,
        "endTime": syntheticTimestamp, "attributes": attributes
    ]
}

func jsonLines(_ objects: [[String: Any]]) throws -> Data {
    var data = Data()
    for object in objects {
        data.append(try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
        data.append(0x0A)
    }
    return data
}

func syntheticCursor(offset: Int64 = 10) -> SourceCursor {
    SourceCursor(
        generation: 1, identity: FileIdentity(device: 42, inode: 77),
        offset: offset, sizeAtCommit: offset, headLength: 0, headDigest: "",
        inOversizeRecord: false, counters: SourceCounters(), generationResets: 0
    )
}

let syntheticCursorKey = CursorKey(kind: .sessionEvents, relativePath: "session-a/events.jsonl")

// Released v7 invocations layout (unchanged in v3–v7), before the optional
// provenance columns were added without changing the version marker.
let releasedV7InvocationsSQL = """
CREATE TABLE invocations(
    session_key TEXT NOT NULL, call_digest TEXT NOT NULL,
    agent_name TEXT, display_name TEXT, model TEXT,
    starts INTEGER NOT NULL DEFAULT 0, completions INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0,
    started_at REAL, ended_at REAL,
    self_total_tokens INTEGER, duration_ms INTEGER,
    updated_at REAL NOT NULL,
    PRIMARY KEY(session_key, call_digest));
"""

func restoreReleasedV7InvocationLayout(_ db: SQLiteDatabase) throws {
    try db.execute("""
    ALTER TABLE invocations RENAME TO invocations_seed;
    \(releasedV7InvocationsSQL)
    INSERT INTO invocations(session_key, call_digest, agent_name, display_name, model, starts, completions, failures,
                            started_at, ended_at, self_total_tokens, duration_ms, updated_at)
    SELECT session_key, call_digest, agent_name, display_name, model, starts, completions, failures,
           started_at, ended_at, self_total_tokens, duration_ms, updated_at FROM invocations_seed;
    DROP TABLE invocations_seed;
    """)
}

func usageTotals(input: Int64? = 100, output: Int64? = 20) -> UsageTotals {
    var totals = UsageTotals()
    totals.facts = 1
    totals.input.add(input)
    totals.output.add(output)
    return totals
}

func assertRejected<T>(
    _ result: Result<T, SourceRejection>, _ expected: SourceRejection,
    file: StaticString = #filePath, line: UInt = #line
) {
    switch result {
    case .failure(let reason): XCTAssertEqual(reason, expected, file: file, line: line)
    case .success: XCTFail("Expected rejection \(expected)", file: file, line: line)
    }
}

func coverage(_ snapshot: MonitorSnapshot, _ kind: SourceKind) throws -> SourceCoverage {
    try XCTUnwrap(snapshot.coverage.first { $0.kind == kind })
}
