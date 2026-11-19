import Darwin
import Foundation
import XCTest
@testable import CAMCore

// Byte-identical to toolkit's fixture: real start -> finish, fake RTK,
// canonical own-OTEL stored proof. Other shapes below are hostile variants.
enum CopilotSExportFixture {
    static var url: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ContractFixtures/copilot-s-rtk-v1.json")
    }
    static let sessionID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    static let runID = id(1)
    static let folder = ".copilot/copilot-s-rtk-export/v1/runs"
    static let relativePath = folder + "/" + runID + ".json"
    static func id(_ index: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", index) }
    static func data() throws -> Data { try Data(contentsOf: url) }
    static func object() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data()) as? [String: Any])
    }
    static func data(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
    static func changedRun(_ mutate: (inout [String: Any]) -> Void) throws -> Data {
        var object = try object()
        var run = try XCTUnwrap(object["run"] as? [String: Any])
        mutate(&run)
        object["run"] = run
        return try data(object)
    }
    static func publication(
        _ index: Int = 1, active: Bool = false, publishedAt: Date? = nil, finalizedAt: Date? = nil,
        known: Bool = true
    ) throws -> CopilotSRTKPublication {
        var object = try object()
        var run = object["run"] as! [String: Any]
        run["run_id"] = id(index)
        if active {
            run["record_state"] = "active-unfinalized"
            run["finalized_at"] = NSNull()
            var rtk = run["rtk"] as! [String: Any]
            rtk["measurement"] = "measured-while-active"
            run["rtk"] = rtk
        } else if let finalizedAt {
            run["finalized_at"] = ISO8601DateFormatter().string(from: finalizedAt)
        }
        if !known {
            run["session"] = ["link": "unknown", "id": NSNull(), "proof": NSNull(), "corroborated_by": []]
        }
        object["run"] = run
        if let publishedAt { object["published_at"] = ISO8601DateFormatter().string(from: publishedAt) }
        return try CopilotSRTKExportDecoder.decode(data(object))
    }
}

final class CopilotSRTKExportTests: XCTestCase {
    func testRealProducerGoldenDecodesSignedNullAndStrictStoredFinalizedProof() throws {
        let publication = try CopilotSRTKExportDecoder.decode(CopilotSExportFixture.data(),
                                                             expectedRunID: CopilotSExportFixture.runID)
        XCTAssertEqual(publication.producerName, "copilot-session-report.py")
        let run = publication.run
        XCTAssertEqual(run.recordState, .finalized)
        XCTAssertEqual(run.rtk.kind, .storedAtFinalization)
        XCTAssertEqual(run.rtk.stats?.estimatedSavedTokens, -200)
        XCTAssertNil(run.rtk.stats?.averageSavingsPercent)
        XCTAssertEqual(run.session, .confirmed(
            sessionID: CopilotSExportFixture.sessionID, proof: .singleConversationIDInOwnOTelFile,
            corroboratedBy: [.rtkHook]))
        XCTAssertEqual(run.finalizedAt, publication.publishedAt)
        XCTAssertEqual(run.launchKind, .new)
    }

    func testInvalidSchemaVersionShapesRequiredFieldsAndFilenameMismatchAreRejected() throws {
        for bytes in [Data(), Data(" \n".utf8), Data("[]".utf8), Data("{".utf8)] {
            XCTAssertThrowsError(try CopilotSRTKExportDecoder.decode(bytes))
        }
        for (key, value): (String, Any) in [
            ("schema", "copilot-s.rtk-export"), ("schema_version", 2), ("schema_version", true),
            ("schema_version", "1"), ("schema_version", 1.5), ("producer", [:]),
            ("published_at", "not-a-date"), ("run", NSNull())
        ] {
            var object = try CopilotSExportFixture.object()
            object[key] = value
            XCTAssertThrowsError(try CopilotSRTKExportDecoder.decode(CopilotSExportFixture.data(object)), key)
        }
        for key in ["run_id", "mode", "record_state", "created_at", "finalized_at", "launch_kind", "session", "rtk"] {
            XCTAssertThrowsError(try CopilotSRTKExportDecoder.decode(CopilotSExportFixture.changedRun {
                $0.removeValue(forKey: key)
            }), key)
        }
        XCTAssertThrowsError(try CopilotSRTKExportDecoder.decode(CopilotSExportFixture.data(),
                                                               expectedRunID: CopilotSExportFixture.id(2))) {
            XCTAssertEqual($0 as? CopilotSRTKExportDecodeError, .runIDMismatch)
        }
    }

    func testInvalidNumericCountsAreNotCoercedAndSignedPercentIsSupported() throws {
        for key in ["total_commands", "total_input", "total_output", "total_saved",
                    "total_time_ms", "avg_time_ms", "oversized_excluded"] {
            for value: Any in [true, "1", 1.5, NSNull(), Int64(9_007_199_254_740_993)] {
                let data = try CopilotSExportFixture.changedRun {
                    var rtk = $0["rtk"] as! [String: Any]
                    var stats = rtk["stats"] as! [String: Any]
                    stats[key] = value
                    rtk["stats"] = stats
                    $0["rtk"] = rtk
                }
                XCTAssertThrowsError(try CopilotSRTKExportDecoder.decode(data), "\(key) \(value)")
            }
        }
        for value: Any in [-20.25, NSNull()] {
            let data = try CopilotSExportFixture.changedRun {
                var rtk = $0["rtk"] as! [String: Any]
                var stats = rtk["stats"] as! [String: Any]
                stats["avg_savings_pct"] = value
                rtk["stats"] = stats
                $0["rtk"] = rtk
            }
            let stats = try XCTUnwrap(CopilotSRTKExportDecoder.decode(data).run.rtk.stats)
            XCTAssertEqual(stats.averageSavingsPercent, value is NSNull ? nil : -20.25)
        }
        for value: Any in [true, "-2", Double.infinity, Double.nan] {
            XCTAssertNil(CopilotSRTKExportDecoder.finite(value))
        }
        XCTAssertEqual(CopilotSRTKExportDecoder.signedCount(NSNumber(value: -9_007_199_254_740_992 as Int64)),
                       -9_007_199_254_740_992)
    }

    func testRunProofAndMeasurementConflictsAreRejected() throws {
        let invalid: [(inout [String: Any]) -> Void] = [
            { $0["run_id"] = "not-a-uuid" }, { $0["mode"] = "normal" }, { $0["launch_kind"] = "latest" },
            { $0["session"] = ["link": "unknown", "id": CopilotSExportFixture.sessionID,
                               "proof": NSNull(), "corroborated_by": []] },
            { var s = $0["session"] as! [String: Any]; s["proof"] = "unique-new-session-dir"; $0["session"] = s },
            { var s = $0["session"] as! [String: Any]; s["corroborated_by"] = ["rtk-hook", "rtk-hook"]; $0["session"] = s },
            { var s = $0["session"] as! [String: Any]; s["id"] = "../session"; $0["session"] = s },
            { var r = $0["rtk"] as! [String: Any]; r["measurement"] = "measured-while-active"; $0["rtk"] = r },
            { var r = $0["rtk"] as! [String: Any]; r["availability"] = "unavailable"; $0["rtk"] = r },
            { $0["record_state"] = "active-unfinalized" } // non-null final time is contradictory
        ]
        for (index, mutate) in invalid.enumerated() {
            XCTAssertThrowsError(try CopilotSRTKExportDecoder.decode(CopilotSExportFixture.changedRun(mutate)), "case \(index)")
        }
    }

    func testExactPublicationByteBoundsRefuseRatherThanTruncate() throws {
        var bytes = try CopilotSExportFixture.data()
        bytes.append(Data(repeating: 0x20, count: 16384 - bytes.count))
        XCTAssertEqual(try CopilotSRTKExportDecoder.decode(bytes).run.runID, CopilotSExportFixture.runID)
        bytes.append(0x20)
        XCTAssertThrowsError(try CopilotSRTKExportDecoder.decode(bytes)) {
            XCTAssertEqual($0 as? CopilotSRTKExportDecodeError, .tooLarge)
        }
    }

    func testBadgeFreshnessUsesPerPublicationTimesAndInclusiveBoundaries() throws {
        let base = try CopilotSExportFixture.publication().publishedAt
        let active = try CopilotSExportFixture.publication(active: true, publishedAt: base)
        for age in [-300.0, 0, 120] {
            XCTAssertEqual(CopilotSRTKSessionBadges.freshness(active, now: base.addingTimeInterval(age)), .current)
        }
        XCTAssertEqual(CopilotSRTKSessionBadges.freshness(active, now: base.addingTimeInterval(120.001)), .activeExpired)
        XCTAssertEqual(CopilotSRTKSessionBadges.freshness(active, now: base.addingTimeInterval(-300.001)), .future)
        // A newly backfilled publication cannot extend the finalization window.
        let final = try CopilotSExportFixture.publication(publishedAt: base.addingTimeInterval(86400), finalizedAt: base)
        XCTAssertEqual(CopilotSRTKSessionBadges.freshness(final, now: base.addingTimeInterval(86400)), .current)
        XCTAssertEqual(CopilotSRTKSessionBadges.freshness(final, now: base.addingTimeInterval(86400.001)), .finalizedOld)
        let futureFinal = try CopilotSExportFixture.publication(publishedAt: base, finalizedAt: base.addingTimeInterval(300))
        XCTAssertEqual(CopilotSRTKSessionBadges.freshness(futureFinal, now: base), .current)
        XCTAssertEqual(CopilotSRTKSessionBadges.freshness(futureFinal, now: base.addingTimeInterval(-0.001)), .future)
    }

    func testBadgeProjectionExactIDsDedupReplacementFailureAndNoUnknownOrChildAttribution() throws {
        let base = try CopilotSExportFixture.publication().publishedAt
        let active = try CopilotSExportFixture.publication(1, active: true, publishedAt: base)
        let final = try CopilotSExportFixture.publication(2)
        let expired = try CopilotSExportFixture.publication(3, active: true, publishedAt: base.addingTimeInterval(-121))
        let unknown = try CopilotSExportFixture.publication(4, known: false)
        let snapshot = CopilotSRTKExportSnapshot(publications: [active, active, final, expired, unknown],
                                                checkedAt: base.addingTimeInterval(100000), folderPresent: true)
        let links = CopilotSRTKSessionBadges.links(snapshot: snapshot, latestRefreshSucceeded: true, now: base)
        XCTAssertEqual(Set(links.keys), [CopilotSExportFixture.sessionID])
        XCTAssertEqual(links[CopilotSExportFixture.sessionID]?.runs.count, 2)
        XCTAssertEqual(links[CopilotSExportFixture.sessionID]?.notFinalized, 1)
        XCTAssertNil(links[CopilotSExportFixture.sessionID.uppercased()])
        XCTAssertNil(links["child-of-" + CopilotSExportFixture.sessionID])
        XCTAssertTrue(CopilotSRTKSessionBadges.links(snapshot: snapshot, latestRefreshSucceeded: false, now: base).isEmpty)
        XCTAssertTrue(CopilotSRTKSessionBadges.links(snapshot: nil, latestRefreshSucceeded: true, now: base).isEmpty)
    }
}

private final class ExportClock: @unchecked Sendable {
    let lock = NSLock()
    private var value: Date
    init(_ date: Date) { value = date }
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance() { lock.lock(); value.addTimeInterval(1); lock.unlock() }
}

final class CopilotSRTKExportReaderTests: XCTestCase {
    func testPassiveReadCachesUnchangedAndReplacesChangedSnapshotsWithoutWrites() throws {
        let home = try SyntheticHome()
        let path = try home.write(CopilotSExportFixture.relativePath, CopilotSExportFixture.data())
        let before = try Data(contentsOf: path)
        let clock = ExportClock(home.now)
        let reader = CopilotSRTKExportReader(homeDirectory: home.url.path, now: { clock.now() })
        let first = try reader.read().get()
        XCTAssertEqual(first.publications.count, 1)
        XCTAssertEqual(first.checkedAt, home.now)
        XCTAssertEqual(try Data(contentsOf: path), before)
        clock.advance()
        let cached = try reader.read().get()
        XCTAssertEqual(cached.publications, first.publications)
        XCTAssertEqual(cached.checkedAt, clock.now())
        var object = try CopilotSExportFixture.object()
        var run = object["run"] as! [String: Any]
        var rtk = run["rtk"] as! [String: Any]
        var stats = rtk["stats"] as! [String: Any]
        stats["total_commands"] = 7
        rtk["stats"] = stats; run["rtk"] = rtk; object["run"] = run
        try CopilotSExportFixture.data(object).write(to: path, options: .atomic)
        let second = try reader.read().get()
        XCTAssertEqual(second.publications.first?.run.rtk.stats?.commandsTracked, 7, "replace, not add 2+7")
        XCTAssertEqual(second.lastFileReadAt, clock.now())
        try FileManager.default.moveItem(at: path, to: path.deletingLastPathComponent().appendingPathComponent("latest.json"))
        XCTAssertTrue(try reader.read().get().publications.isEmpty, "no fallback to latest/fixed v1.json")
    }

    func testMissingFolderIsEmptySuccessAndCanAppearLaterOldManualFileIsIgnored() throws {
        let home = try SyntheticHome(createRoots: false)
        let reader = CopilotSRTKExportReader(homeDirectory: home.url.path)
        XCTAssertFalse(try reader.read().get().folderPresent)
        try home.write(".copilot/copilot-s-rtk-export/v1.json", CopilotSExportFixture.data())
        XCTAssertTrue(try reader.read().get().publications.isEmpty)
        try home.write(CopilotSExportFixture.relativePath, CopilotSExportFixture.data())
        XCTAssertEqual(try reader.read().get().publications.count, 1)
        XCTAssertEqual(CopilotSRTKExportReader(homeDirectory: nil).read(), .failure(.homeUnavailable))
        XCTAssertEqual(reader.read(shouldContinue: { false }), .failure(.cancelled))
    }

    func testEmptyInvalidOversizedAndMismatchedFilesAreCountedNotPublished() throws {
        let home = try SyntheticHome()
        let path = try home.write(CopilotSExportFixture.relativePath, Data())
        let reader = CopilotSRTKExportReader(homeDirectory: home.url.path)
        let mismatch = try CopilotSExportFixture.changedRun { $0["run_id"] = CopilotSExportFixture.id(2) }
        for data in [Data(), Data("{".utf8), Data(repeating: 0x20, count: 16385), mismatch] {
            try data.write(to: path)
            let result = try reader.read().get()
            XCTAssertTrue(result.folderPresent)
            XCTAssertTrue(result.publications.isEmpty)
            XCTAssertEqual(result.refusedFiles, 1)
        }
    }

    func testEveryBelowHomeParentSymlinkAndWritableDirectoryIsRefused() throws {
        for relative in [".copilot", ".copilot/copilot-s-rtk-export",
                         ".copilot/copilot-s-rtk-export/v1", CopilotSExportFixture.folder] {
            let home = try SyntheticHome()
            try home.write(CopilotSExportFixture.relativePath, CopilotSExportFixture.data())
            let source = home.path(relative)
            let moved = home.path("moved")
            try FileManager.default.moveItem(at: source, to: moved)
            try FileManager.default.createSymbolicLink(at: source, withDestinationURL: moved)
            XCTAssertEqual(CopilotSRTKExportReader(homeDirectory: home.url.path).read(),
                           .failure(.refused(.symbolicLink)), relative)
            try FileManager.default.removeItem(at: source)
            try FileManager.default.moveItem(at: moved, to: source)
            XCTAssertEqual(chmod(source.path, 0o777), 0)
            XCTAssertEqual(CopilotSRTKExportReader(homeDirectory: home.url.path).read(),
                           .failure(.parentWritableByOthers), relative)
        }
        let home = try SyntheticHome()
        try home.write(CopilotSExportFixture.relativePath, CopilotSExportFixture.data())
        XCTAssertEqual(CopilotSRTKExportReader(homeDirectory: home.url.path, currentUID: getuid() + 1).read(),
                       .failure(.parentNotOwnedByUser))
    }

    func testWarmCacheInvalidatesUnsafeMissingAndReplacedFiles() throws {
        let home = try SyntheticHome()
        let path = try home.write(CopilotSExportFixture.relativePath, CopilotSExportFixture.data())
        let clock = ExportClock(home.now)
        let reader = CopilotSRTKExportReader(homeDirectory: home.url.path, now: { clock.now() })
        let original = try reader.read().get()
        XCTAssertEqual(original.publications.count, 1)
        for mode: mode_t in [0o666, 0o620] {
            XCTAssertEqual(chmod(path.path, mode), 0)
            let refused = try reader.read().get()
            XCTAssertTrue(refused.publications.isEmpty, "cache must not bypass a changed mode")
            XCTAssertEqual(refused.refusedFiles, 1)
            XCTAssertEqual(chmod(path.path, 0o600), 0)
            clock.advance()
            XCTAssertEqual(try reader.read().get().lastFileReadAt, clock.now())
        }
        let alias = home.path("alias")
        XCTAssertEqual(link(path.path, alias.path), 0)
        XCTAssertTrue(try reader.read().get().publications.isEmpty)
        try FileManager.default.removeItem(at: alias)
        clock.advance()
        XCTAssertEqual(try reader.read().get().lastFileReadAt, clock.now())
        try FileManager.default.removeItem(at: path)
        XCTAssertTrue(try reader.read().get().publications.isEmpty)
        clock.advance()
        try CopilotSExportFixture.data().write(to: path)
        XCTAssertEqual(try reader.read().get().lastFileReadAt, clock.now())
    }

    func testFileSymlinkFIFOAndDirectoryAreCountedAndNeverFollowed() throws {
        for kind in ["symlink", "fifo", "directory"] {
            let home = try SyntheticHome()
            let path = try home.write(CopilotSExportFixture.relativePath, CopilotSExportFixture.data())
            let moved = home.path("outside-publication-folder")
            try FileManager.default.moveItem(at: path, to: moved)
            if kind == "symlink" {
                try FileManager.default.createSymbolicLink(at: path, withDestinationURL: moved)
            } else if kind == "fifo" {
                XCTAssertEqual(mkfifo(path.path, 0o600), 0)
            } else {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            }
            let result = try CopilotSRTKExportReader(homeDirectory: home.url.path).read().get()
            XCTAssertTrue(result.publications.isEmpty, kind)
            XCTAssertEqual(result.refusedFiles, 1, kind)
            XCTAssertEqual(try Data(contentsOf: moved), try CopilotSExportFixture.data())
        }
    }

    func testNewest256FileLimitAnd1024EntryListingBoundAreReported() throws {
        let home = try SyntheticHome()
        let object = try CopilotSExportFixture.object()
        for index in 1...260 {
            var changed = object
            var run = changed["run"] as! [String: Any]
            run["run_id"] = CopilotSExportFixture.id(index)
            changed["run"] = run
            let path = try home.write(CopilotSExportFixture.folder + "/" + CopilotSExportFixture.id(index) + ".json",
                                      CopilotSExportFixture.data(changed))
            try home.setModified(path, home.now.addingTimeInterval(Double(index)))
        }
        let reader = CopilotSRTKExportReader(homeDirectory: home.url.path)
        let limited = try reader.read().get()
        XCTAssertEqual(limited.publications.count, 256)
        XCTAssertEqual(limited.omittedFiles, 4)
        XCTAssertFalse(limited.publications.contains { $0.run.runID == CopilotSExportFixture.id(4) })
        XCTAssertTrue(limited.publications.contains { $0.run.runID == CopilotSExportFixture.id(260) })
        for index in 1...1025 { try home.write(CopilotSExportFixture.folder + "/.tmp-\(index)", Data()) }
        let bounded = try reader.read().get()
        XCTAssertLessThanOrEqual(bounded.publications.count, 256)
        XCTAssertGreaterThan(bounded.omittedFiles, 0)
    }

    func testCancellationBetweenFilesDoesNotReturnPartialSnapshot() throws {
        let home = try SyntheticHome()
        try home.write(CopilotSExportFixture.relativePath, CopilotSExportFixture.data())
        var checks = 0
        let result = CopilotSRTKExportReader(homeDirectory: home.url.path).read {
            checks += 1
            return checks < 2
        }
        XCTAssertEqual(result, .failure(.cancelled))
        XCTAssertEqual(checks, 2)
    }
}

/// Missing-folder reads invoke now once. Blocking it lets the real scheduler
/// receive a burst/stop while its serial reader is in flight.
private final class ExportReadGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var reads = 0
    func now() -> Date {
        lock.lock(); reads += 1; let first = reads == 1; lock.unlock()
        if first { entered.signal(); _ = release.wait(timeout: .now() + 3) }
        return Date()
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
}

final class CopilotSRTKExportMonitorTests: XCTestCase {
    func testStartIsAutomaticAndRefreshBurstCoalescesBehindOneInFlightRead() throws {
        let home = try SyntheticHome(createRoots: false)
        let gate = ExportReadGate()
        let reader = CopilotSRTKExportReader(homeDirectory: home.url.path, now: { gate.now() })
        let delivered = expectation(description: "initial plus coalesced refresh")
        delivered.expectedFulfillmentCount = 2
        let monitor = CopilotSRTKExportMonitor(reader: reader, pollInterval: 60) { _ in delivered.fulfill() }
        defer { gate.release.signal(); monitor.stop() }
        monitor.start()
        monitor.start()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 2), .success)
        for _ in 0..<100 { monitor.requestRefresh() }
        XCTAssertEqual(gate.count, 1, "no parallel reader while initial refresh is blocked")
        gate.release.signal()
        wait(for: [delivered], timeout: 3)
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertEqual(gate.count, 2, "one pending refresh, not one for each signal")
    }

    func testStopRejectsLateCompletionAndIsFinalEvenIfStartedAgain() throws {
        let home = try SyntheticHome(createRoots: false)
        let gate = ExportReadGate()
        let delivered = expectation(description: "no result after stop")
        delivered.isInverted = true
        let reader = CopilotSRTKExportReader(homeDirectory: home.url.path, now: { gate.now() })
        let monitor = CopilotSRTKExportMonitor(reader: reader, pollInterval: 1) { _ in delivered.fulfill() }
        defer { gate.release.signal(); monitor.stop() }
        monitor.start()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 2), .success)
        monitor.stop()
        gate.release.signal()
        monitor.requestRefresh()
        monitor.start()
        wait(for: [delivered], timeout: 1.3)
        XCTAssertEqual(gate.count, 1)
    }

    func testPollingRefreshesWithoutFilesystemChanges() throws {
        let home = try SyntheticHome(createRoots: false)
        let delivered = expectation(description: "startup and poll without a write")
        delivered.expectedFulfillmentCount = 2
        delivered.assertForOverFulfill = false
        let monitor = CopilotSRTKExportMonitor(
            reader: CopilotSRTKExportReader(homeDirectory: home.url.path), pollInterval: 1
        ) { result in
            if case .success(let snapshot) = result, !snapshot.folderPresent { delivered.fulfill() }
        }
        defer { monitor.stop() }
        monitor.start()
        wait(for: [delivered], timeout: 4)
        XCTAssertEqual(CopilotSRTKExportMonitor.defaultPollInterval, 15)
    }

    func testInitiallyMissingFolderAppearsAndIsDiscoveredWithoutManualRefresh() throws {
        let home = try SyntheticHome(createRoots: false)
        let missing = expectation(description: "initially missing")
        missing.assertForOverFulfill = false
        let found = expectation(description: "automatic discovery")
        found.assertForOverFulfill = false
        let monitor = CopilotSRTKExportMonitor(
            reader: CopilotSRTKExportReader(homeDirectory: home.url.path), pollInterval: 1
        ) { result in
            guard case .success(let snapshot) = result else { return }
            if !snapshot.folderPresent { missing.fulfill() }
            if snapshot.publications.count == 1 { found.fulfill() }
        }
        defer { monitor.stop() }
        monitor.start()
        wait(for: [missing], timeout: 2)
        try home.write(CopilotSExportFixture.relativePath, CopilotSExportFixture.data())
        wait(for: [found], timeout: 5)
    }
}
