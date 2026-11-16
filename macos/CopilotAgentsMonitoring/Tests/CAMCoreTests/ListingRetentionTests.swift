import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class ListingRetentionTests: XCTestCase {
    func testRealOTelListingLimitPreservesOmittedStaleCursorAndPreventsReplay() throws {
        let home = try SyntheticHome()
        var names: [String] = []
        for index in 0...MonitorSettings.maxOTelFiles {
            let file = try home.otel("listing-\(index)", [])
            names.append(file.lastPathComponent)
        }
        let root = try home.roots.open(.otel).get()
        let listed = SourceDiscovery.discover(kind: .otel, root: root)
        XCTAssertTrue(listed.enumerationTruncated)
        XCTAssertEqual(listed.files.count, MonitorSettings.maxOTelFiles)
        let selected = Set(listed.files.map(\.fileName))
        let omitted = try XCTUnwrap(names.first { !selected.contains($0) })
        let span = chatSpan("previously-committed-span")
        let bytes = try jsonLines([span])
        try home.write(".copilot/otel/\(omitted)", bytes)
        // Changing file contents does not change directory-entry order.
        XCTAssertFalse(SourceDiscovery.discover(kind: .otel, root: root).files.contains { $0.fileName == omitted })

        let settings = MonitorSettings(backfillWindowDays: 1, retentionDays: 7)
        let collector = home.collector(settings: settings, persistent: true)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let (fd, info) = try SecureFS.openRegularFile(in: root, name: omitted).get()
        let length = min(bytes.count, HeadDigest.maxLength)
        let digest = try XCTUnwrap(HeadDigest.compute(fd: fd.raw, length: length))
        var cursor = SourceCursor(
            generation: 1, identity: info.identity, offset: info.size, sizeAtCommit: info.size,
            headLength: length, headDigest: digest, inOversizeRecord: false,
            counters: SourceCounters(), generationResets: 0
        )
        cursor.changeTimeNanos = info.changeTimeNanos
        cursor.recordBoundary = info.size
        cursor.tailLength = length
        cursor.tailDigest = try XCTUnwrap(HeadDigest.compute(
            fd: fd.raw, offset: info.size - Int64(length), length: length
        ))
        var delta = IngestDelta()
        var counters = SourceCounters()
        var dedup = BoundedFIFOMap<String, Bool>(capacity: 10)
        OTelSpanAdapter.apply(span, delta: &delta, dedup: &dedup, counters: &counters)
        counters.records = 1
        cursor.counters = counters
        let key = CursorKey(kind: .otel, relativePath: omitted)
        let staleDate = home.now.addingTimeInterval(-10 * 86_400)
        try store.commit(delta: delta, cursor: cursor, key: key, at: staleDate)

        let limited = collector.runPass(now: home.now)
        let status = try coverage(limited.snapshot, .otel)
        XCTAssertTrue(status.enumerationTruncated)
        XCTAssertEqual(status.level, .partial)
        XCTAssertEqual(try store.loadCursors()[key], cursor,
                       "A cursor older than retention must survive an incomplete listing")
        XCTAssertEqual(limited.snapshot.unmatchedMeasuredUsage.first?.totals.facts, 1)
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        var lastSeen: Date?
        try db.prepare("SELECT last_seen_at FROM cursors WHERE source_kind = ? AND rel_path = ?")
            .query([.text(SourceKind.otel.rawValue), .text(omitted)]) { lastSeen = $0.date(0) }
        XCTAssertEqual(lastSeen, staleDate, "The retained cursor must actually have been omitted, not refreshed")

        for name in names where name != omitted {
            try FileManager.default.removeItem(at: home.path(".copilot/otel/\(name)"))
        }
        let resumed = home.collector(settings: settings, persistent: true)
            .runPass(now: home.now.addingTimeInterval(1))
        XCTAssertFalse(resumed.committedNewData)
        XCTAssertFalse(try coverage(resumed.snapshot, .otel).enumerationTruncated)
        XCTAssertEqual(resumed.snapshot.unmatchedMeasuredUsage.first?.totals.facts, 1,
                       "Rediscovery after restart must resume the cursor, not replay retained aggregates")
        XCTAssertEqual(try store.loadCursors()[key]?.generation, 1)
    }

    func testIncompleteSessionListingReportsNotListedAndKeepsCursorUntilSourceReturns() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [event("assistant.usage", ["inputTokens": 5])])
        let settings = MonitorSettings(backfillWindowDays: 1, retentionDays: 7)
        let collector = home.collector(settings: settings, persistent: true)
        let first = collector.runPass(now: home.now)
        XCTAssertEqual(first.snapshot.store, .persistent)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let cursor = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        try db.prepare("UPDATE cursors SET last_seen_at = ? WHERE source_kind = ?")
            .run([.double(home.now.addingTimeInterval(-10 * 86_400).timeIntervalSince1970),
                  .text(SourceKind.sessionEvents.rawValue)])
        // Guarantee that this previously tracked source is not among the files
        // read this pass. An incomplete listing cannot establish its absence.
        let parked = home.path("parked-events.jsonl")
        try FileManager.default.moveItem(at: source, to: parked)
        let root = try home.roots.open(.sessionEvents).get()
        let noiseCount = MonitorSettings.maxSessionDirectories * 2 + 1
        for index in 0..<noiseCount {
            let descriptor = openat(root.raw, "ignored-\(index)", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            close(descriptor)
        }
        let limited = collector.runPass(now: home.now.addingTimeInterval(3_601))
        XCTAssertTrue(try coverage(limited.snapshot, .sessionEvents).enumerationTruncated)
        XCTAssertEqual(limited.snapshot.sessions.first?.readState, .notListedThisPass)
        XCTAssertEqual(limited.snapshot.sessions.first?.records, 1)
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey], cursor)

        for index in 0..<noiseCount {
            XCTAssertEqual(unlinkat(root.raw, "ignored-\(index)", 0), 0)
        }
        try FileManager.default.moveItem(at: parked, to: source)
        let resumed = collector.runPass(now: home.now.addingTimeInterval(3_602))
        XCTAssertEqual(resumed.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertEqual(resumed.snapshot.sessions.first?.records, 1)
        XCTAssertFalse(resumed.committedNewData)
        XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.generation, 1)
    }
}
