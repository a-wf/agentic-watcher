import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class PetNativeFeedC1Tests: XCTestCase {
    private let start = ISO8601DateFormatter().date(from: syntheticTimestamp)!
    private let writer = String(repeating: "a", count: 32)
    private let session = "synthetic-feed-session"
    private var ms: Int64 { Int64(start.timeIntervalSince1970 * 1000) }

    private func identity(_ url: URL) throws -> FileIdentity {
        var st = stat()
        guard stat(url.path, &st) == 0 else { throw POSIXError(.ENOENT) }
        return FileIdentity(device: Int64(st.st_dev), inode: UInt64(st.st_ino))
    }

    private func document(
        _ root: FileIdentity, key: String? = nil, writer id: String? = nil,
        generation: Int = 1, seq: Int = 1, heartbeat: Int64? = nil, connected: Bool = true
    ) -> [String: Any] {
        [
            "format": "agentic-watcher-native-feed", "version": 1, "writer": id ?? writer,
            "generation": generation, "seq": seq, "heartbeatAt": heartbeat ?? ms,
            "connected": connected, "overflow": false,
            "home": PetNativeFeed.homeDigest(root),
            "session": PetNativeFeed.sessionDigest(root, sessionKey: key ?? session),
            "root": ["opening": NSNull(), "work": ms, "idle": NSNull(), "sessionIdle": NSNull(),
                     "shutdown": NSNull(), "idleAborted": false] as [String: Any],
            "children": [],
            "input": ["pending": 0, "since": NSNull()] as [String: Any],
        ]
    }

    private func install(
        _ object: [String: Any], in dir: URL, mode: mode_t = 0o600
    ) throws -> URL {
        let id = try XCTUnwrap(object["writer"] as? String)
        let url = dir.appendingPathComponent("feed-\(id).json")
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url, options: .atomic)
        XCTAssertEqual(chmod(url.path, mode), 0)
        return url
    }

    private func usageDocument(
        _ root: FileIdentity, key: String? = nil, writer id: String? = nil, generation: Int = 1,
        seq: Int = 1, heartbeat: Int64? = nil, since: Int64? = nil, input: Int = 1_000
    ) -> [String: Any] {
        [
            "format": "agentic-watcher-native-usage", "version": 1, "writer": id ?? writer,
            "generation": generation, "seq": seq, "heartbeatAt": heartbeat ?? ms,
            "home": PetNativeFeed.homeDigest(root),
            "session": PetNativeFeed.sessionDigest(root, sessionKey: key ?? session),
            "usage": [
                "since": since ?? ms, "calls": 2, "dropped": true, "input": input, "output": 200,
                "cacheRead": 40, "cacheWrite": NSNull(), "reasoning": 25,
                "context": ["current": 3_000, "limit": 4_000, "at": since ?? ms] as [String: Any],
            ] as [String: Any],
        ]
    }

    @discardableResult
    private func installUsage(_ object: [String: Any], in dir: URL, named id: String? = nil) throws -> URL {
        let name = try id ?? XCTUnwrap(object["writer"] as? String)
        let url = dir.appendingPathComponent("usage-\(name).json")
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url, options: .atomic)
        XCTAssertEqual(chmod(url.path, 0o600), 0)
        return url
    }

    private func privateFeed(_ home: SyntheticHome) throws -> URL {
        let feed = try home.directory("aggregate-store/NativeFeed")
        XCTAssertEqual(chmod(feed.path, 0o700), 0)
        return feed
    }

    func testCollectorObserverStatusAndScopedIdleStayTruthfulAcrossHeartbeatOptOutAndDisconnect() throws {
        let home = try SyntheticHome()
        try home.events(session, [event("assistant.turn_start")])
        try home.events("other-synthetic-observer-session", [event("assistant.turn_start")])
        let id = try identity(home.path(".copilot/session-state"))
        let collector = home.collector(persistent: true)
        func check(
            _ offset: TimeInterval, _ status: PetObserverStatus,
            poses: [PetActivityPose: Int], idle: Int, unconfirmed: Int = 0
        ) {
            let now = start.addingTimeInterval(offset)
            let frame = collector.runPass(now: now).snapshot.petActivity
            XCTAssertEqual(PetObserverStatus.resolve(desired: true, frame: frame, now: now), status)
            let summary = frame.summary(now: now, freshness: 180)
            XCTAssertEqual(summary.poses, poses)
            XCTAssertEqual(summary.count(.idle), idle)
            XCTAssertEqual(summary.count(.unconfirmed), unconfirmed)
            XCTAssertTrue(frame.liveEvents.isEmpty, "A feed or heartbeat never fabricates a finite completion")
        }
        func put(_ seq: Int, at seconds: Int64, rootIdle: Int64? = nil, sessionIdle: Int64? = nil,
                 childWork: Int64? = nil, connected: Bool = true, key: String? = nil) throws -> URL {
            var value = document(id, key: key, seq: seq, heartbeat: ms + seconds * 1000, connected: connected)
            var root = try XCTUnwrap(value["root"] as? [String: Any])
            if let rootIdle { root["idle"] = ms + rootIdle * 1000 }
            if let sessionIdle { root["sessionIdle"] = ms + sessionIdle * 1000 }
            if let childWork {
                value["children"] = [[
                    "agent": String(repeating: "b", count: 32), "role": "review",
                    "work": ms + childWork * 1000, "end": NSNull()
                ]]
            }
            value["root"] = root
            return try install(value, in: home.storeURL.appendingPathComponent("NativeFeed"))
        }

        XCTAssertEqual(PetObserverStatus.resolve(desired: true, frame: nil, now: start), .waiting)
        XCTAssertEqual(PetObserverStatus.resolve(desired: false, frame: nil, now: start), .off)
        check(0, .setupNeeded, poses: [.work: 2], idle: 0)
        _ = try privateFeed(home)
        check(0, .waiting, poses: [.work: 2], idle: 0)
        _ = try put(1, at: 1, key: "unmatched-synthetic-session")
        check(1, .unmatched(feeds: 1), poses: [.work: 2], idle: 0)
        _ = try put(2, at: 2, childWork: 1)
        check(2, .connected(live: 1, logOnly: 1), poses: [.review: 1, .work: 2], idle: 0)
        _ = try put(3, at: 3, rootIdle: 3, childWork: 1)
        check(3, .connected(live: 1, logOnly: 1), poses: [.review: 1, .work: 1], idle: 0)
        _ = try put(4, at: 4, rootIdle: 3, sessionIdle: 4, childWork: 1)
        check(4, .connected(live: 1, logOnly: 1), poses: [.work: 1], idle: 1)
        _ = try put(5, at: 5, rootIdle: 3, sessionIdle: 4, childWork: 5)
        check(5, .connected(live: 1, logOnly: 1), poses: [.review: 1, .work: 1], idle: 0)

        let path = try put(6, at: 185, rootIdle: 3, sessionIdle: 4, childWork: 5)
        check(185, .connected(live: 1, logOnly: 1), poses: [:], idle: 0, unconfirmed: 2)
        let before = try Data(contentsOf: path)
        collector.setNativeFeedEnabled(false)
        check(186, .off, poses: [:], idle: 0, unconfirmed: 2)
        XCTAssertEqual(try Data(contentsOf: path), before, "Opt-out does not edit the observer or its data")
        collector.setNativeFeedEnabled(true)
        check(187, .connected(live: 1, logOnly: 1), poses: [:], idle: 0, unconfirmed: 2)
        _ = try put(7, at: 188, rootIdle: 3, sessionIdle: 4, childWork: 5, connected: false)
        check(188, .disconnected(stale: 1), poses: [:], idle: 0, unconfirmed: 2)
    }

    func testStrictDecoderRejectsSchemaDriftDuplicateKeysAndBounds() throws {
        let id = FileIdentity(device: 12, inode: 34)
        let good = document(id)
        func data(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        let valid = try data(good)
        XCTAssertEqual(try PetNativeFeed.parse(valid, now: start).get().marks.rootWork, start)
        let nestedDuplicates = String(decoding: valid, as: UTF8.self)
            .replacingOccurrences(of: "\"pending\":0", with: "\"pending\":0,\"pen\\u0064ing\":0")
        for malformed: Data in [
            Data("{\"version\":1,".utf8) + valid.dropFirst(),
            Data(nestedDuplicates.utf8), Data("{".utf8),
        ] {
            XCTAssertThrowsError(try PetNativeFeed.parse(malformed, now: start).get())
        }
        func change(_ key: String, _ value: Any) -> [String: Any] {
            var result = good
            result[key] = value
            return result
        }
        let child: [String: Any] = ["agent": writer, "role": "review", "work": ms, "end": NSNull()]
        var root = try XCTUnwrap(good["root"] as? [String: Any])
        root["work"] = ms + 121_000
        var older = root
        older["work"] = ms - 30 * 86_400_000 - 1
        var missing = good
        missing.removeValue(forKey: "input")
        for bad in [
            change("content", "CANARY_NOT_SCHEMA"), change("seq", true), change("seq", 1.5),
            change("generation", 0), change("writer", "not-a-digest"), change("root", root),
            change("root", older), change("overflow", true), missing,
            change("children", [child, child]), change("children", Array(repeating: child, count: 33)),
            change("input", ["pending": 1, "since": NSNull()]),
            change("input", ["pending": 0, "since": ms]),
            change("input", ["pending": 17, "since": ms]),
        ] {
            XCTAssertThrowsError(try PetNativeFeed.parse(data(bad), now: start).get())
        }
        let huge = valid + Data(repeating: 0x20, count: 16 * 1024)
        XCTAssertThrowsError(try PetNativeFeed.parse(huge, now: start).get())
    }

    func testReadFailClosedOnWrongIdentityUnknownSessionHeartbeatAndRollback() throws {
        let home = try SyntheticHome()
        let id = try identity(home.path(".copilot/session-state"))
        let feed = try privateFeed(home)
        var progress = PetNativeFeedProgress()
        func read(at date: Date = start) -> PetNativeFeed.Result {
            PetNativeFeed.read(directory: feed, rootIdentity: id, sessionKeys: [session], now: date, progress: &progress)
        }
        _ = try install(document(id, generation: 4, seq: 10), in: feed)
        XCTAssertEqual(read().sessions[session]?.rootWork, start)
        XCTAssertEqual(read().status.liveSessions, 1, "an unchanged valid heartbeat can remain live")
        var rewritten = document(id, generation: 4, seq: 10, heartbeat: ms + 1000)
        var rewrittenRoot = try XCTUnwrap(rewritten["root"] as? [String: Any])
        rewrittenRoot["idle"] = ms + 1000
        rewritten["root"] = rewrittenRoot
        _ = try install(rewritten, in: feed)
        XCTAssertTrue(read(at: start.addingTimeInterval(1)).sessions.isEmpty,
                      "different data at the same writer position is a rewrite, not observed idle")
        for (generation, sequence) in [(3, 500), (4, 9)] {
            _ = try install(document(id, generation: generation, seq: sequence), in: feed)
            let rejected = read()
            XCTAssertTrue(rejected.sessions.isEmpty)
            XCTAssertEqual(rejected.status.rejectedFiles, 1)
        }
        _ = try install(document(id, generation: 5, seq: 1), in: feed)
        XCTAssertEqual(read(at: start.addingTimeInterval(30)).status.liveSessions, 1)
        XCTAssertEqual(read(at: start.addingTimeInterval(30.001)).status.staleFeeds, 1)
        _ = try install(document(id, generation: 5, seq: 2, connected: false), in: feed)
        XCTAssertTrue(read().sessions.isEmpty)
        _ = try install(document(id, generation: 5, seq: 3, heartbeat: ms + 121_000), in: feed)
        XCTAssertTrue(read().sessions.isEmpty)
        _ = try install(document(id, key: "unlisted-synthetic-session", generation: 6), in: feed)
        XCTAssertEqual(read().status.unmatchedFeeds, 1)
        let wrongRoot = try identity(home.path("aggregate-store"))
        _ = try install(document(wrongRoot, generation: 7), in: feed)
        XCTAssertEqual(read().status.unmatchedFeeds, 1)
    }

    func testReadRejectsSymlinksHardLinksOversizeAndWrongModes() throws {
        let home = try SyntheticHome()
        let id = try identity(home.path(".copilot/session-state"))
        let feed = try privateFeed(home)
        var progress = PetNativeFeedProgress()
        func read() -> PetNativeFeed.Result {
            PetNativeFeed.read(directory: feed, rootIdentity: id, sessionKeys: [session], now: start, progress: &progress)
        }
        let good = try install(document(id), in: feed)
        XCTAssertEqual(read().status.liveSessions, 1)
        let extraHardLink = home.path("another-name-for-feed")
        try FileManager.default.linkItem(at: good, to: extraHardLink)
        XCTAssertTrue(read().sessions.isEmpty)
        try FileManager.default.removeItem(at: extraHardLink)
        XCTAssertEqual(chmod(good.path, 0o640), 0)
        XCTAssertTrue(read().sessions.isEmpty)
        XCTAssertEqual(chmod(good.path, 0o400), 0)
        XCTAssertTrue(read().sessions.isEmpty, "wire contract requires file mode 0600, not simply no group access")
        XCTAssertEqual(chmod(good.path, 0o600), 0)
        try Data(repeating: 0x20, count: 16 * 1024 + 1).write(to: good)
        XCTAssertTrue(read().sessions.isEmpty)
        let target = try install(document(id), in: home.url)
        try FileManager.default.removeItem(at: good)
        try FileManager.default.createSymbolicLink(at: good, withDestinationURL: target)
        XCTAssertTrue(read().sessions.isEmpty)
        XCTAssertEqual(chmod(feed.path, 0o750), 0)
        XCTAssertEqual(read().status.directory, .untrusted)
        XCTAssertEqual(chmod(feed.path, 0o500), 0)
        XCTAssertEqual(read().status.directory, .untrusted, "feed directory must be mode 0700")
        XCTAssertEqual(chmod(feed.path, 0o700), 0)
        let moved = home.path("aggregate-store/moved-native-feed")
        try FileManager.default.moveItem(at: feed, to: moved)
        try FileManager.default.createSymbolicLink(at: feed, withDestinationURL: moved)
        XCTAssertEqual(read().status.directory, .untrusted)
    }

    func testReadsAtMost32FilesAndMergesLatestSignalsFromDifferentWriters() throws {
        let home = try SyntheticHome()
        let id = try identity(home.path(".copilot/session-state"))
        let feed = try privateFeed(home)
        for i in 1...33 {
            let prefix = String(i, radix: 16)
            let name = String(repeating: "0", count: 32 - prefix.count) + prefix
            var obj = document(id, writer: name)
            var root = try XCTUnwrap(obj["root"] as? [String: Any])
            if i == 31 { root["work"] = ms + 20 }
            if i == 32 { root["idle"] = ms + 10 }
            obj["root"] = root
            let url = try install(obj, in: feed)
            try home.setModified(url, start.addingTimeInterval(Double(i)))
        }
        var progress = PetNativeFeedProgress()
        let pass = PetNativeFeed.read(
            directory: feed, rootIdentity: id, sessionKeys: [session], now: start, progress: &progress
        )
        XCTAssertEqual(progress.count, 32)
        XCTAssertEqual(pass.status.rejectedFiles, 1)
        let marks = try XCTUnwrap(pass.sessions[session])
        XCTAssertEqual(try XCTUnwrap(marks.rootWork).timeIntervalSince(start), 0.020, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(marks.rootIdle).timeIntervalSince(start), 0.010, accuracy: 0.0001)
    }

    func testBrokenUsageSidecarsNeverChangeMatchedActivityOrItsCounters() throws {
        let home = try SyntheticHome()
        let id = try identity(home.path(".copilot/session-state"))
        let wrongHome = try identity(home.url)
        let feed = try privateFeed(home)
        var progress = PetNativeFeedProgress()
        func read() -> PetNativeFeed.Result {
            PetNativeFeed.read(directory: feed, rootIdentity: id, sessionKeys: [session], now: start, progress: &progress)
        }
        _ = try install(document(id, generation: 4, seq: 20), in: feed)
        let baseline = read()
        XCTAssertEqual(baseline.status.liveSessions, 1)
        func expectNoUsage(_ reason: String, line: UInt = #line) {
            let pass = read()
            XCTAssertTrue(pass.usage.isEmpty, reason, line: line)
            XCTAssertEqual(pass.sessions[session]?.rootWork, start, reason, line: line)
            XCTAssertEqual(pass.status, baseline.status, reason, line: line)
        }
        let good = usageDocument(id, generation: 4, seq: 10)
        let sidecar = try installUsage(good, in: feed)
        XCTAssertEqual(read().usage[session]?.input, 1_000, "a fresh sidecar can lag the activity write")
        XCTAssertEqual(read().usage[session]?.calls, 2, "re-reading identical bytes does not double-count")
        let otherWriter = String(repeating: "b", count: 32)
        for (reason, bad) in [
            ("wrong writer", usageDocument(id, writer: otherWriter, generation: 4, seq: 11)),
            ("wrong session", usageDocument(id, key: "another-session", generation: 4, seq: 11)),
            ("wrong home", usageDocument(wrongHome, generation: 4, seq: 11)),
            ("wrong generation", usageDocument(id, generation: 5, seq: 11)),
            ("rollback", usageDocument(id, generation: 4, seq: 9)),
            ("same-position rewrite", usageDocument(id, generation: 4, seq: 10, input: 2_000)),
            ("stale", usageDocument(id, generation: 4, seq: 11, heartbeat: ms - 30_001, since: ms - 31_000)),
            ("future heartbeat", usageDocument(id, generation: 4, seq: 12, heartbeat: ms + 121_000)),
            ("outside token bounds", usageDocument(id, generation: 4, seq: 13, input: 1_000_000_000_001)),
        ] {
            _ = try installUsage(bad, in: feed, named: writer)
            expectNoUsage(reason)
        }

        var numeric = usageDocument(id, generation: 4, seq: 14)
        var values = try XCTUnwrap(numeric["usage"] as? [String: Any])
        values["calls"] = 1_000_001
        numeric["usage"] = values
        _ = try installUsage(numeric, in: feed)
        expectNoUsage("outside call bounds")
        values["calls"] = 2
        values["output"] = false
        numeric["usage"] = values
        _ = try installUsage(numeric, in: feed)
        expectNoUsage("boolean instead of a numeric token count")
        values["output"] = 200
        values["model"] = "PRIVATE_MODEL_CANARY"
        numeric["usage"] = values
        _ = try installUsage(numeric, in: feed)
        expectNoUsage("unallowlisted payload field")

        let renewed = usageDocument(id, generation: 4, seq: 15)
        _ = try installUsage(renewed, in: feed)
        let bytes = try Data(contentsOf: sidecar)
        let duplicate = String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\"calls\":2", with: "\"calls\":2,\"cal\\u006cs\":2")
        XCTAssertNotEqual(Data(duplicate.utf8), bytes)
        for (reason, badBytes) in [
            ("nested duplicate key", Data(duplicate.utf8)), ("malformed JSON", Data("{".utf8)),
            ("oversize valid JSON", bytes + Data(repeating: 0x20, count: 4_096)),
        ] {
            try badBytes.write(to: sidecar)
            expectNoUsage(reason)
        }
        _ = try installUsage(renewed, in: feed, named: otherWriter)
        try FileManager.default.removeItem(at: sidecar)
        expectNoUsage("only the exact writer's filename can join")
        _ = try installUsage(renewed, in: feed)
        XCTAssertEqual(chmod(sidecar.path, 0o640), 0)
        expectNoUsage("sidecar must be private")
        XCTAssertEqual(chmod(sidecar.path, 0o600), 0)
        let extraLink = home.path("extra-sidecar-link")
        try FileManager.default.linkItem(at: sidecar, to: extraLink)
        expectNoUsage("hard-linked sidecar")
        try FileManager.default.removeItem(at: sidecar)
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: extraLink)
        expectNoUsage("symlinked sidecar")
        try FileManager.default.removeItem(at: sidecar)
        try FileManager.default.removeItem(at: extraLink)
        _ = try installUsage(renewed, in: feed)
        XCTAssertEqual(read().usage[session]?.input, 1_000, "failures do not stop a later valid preview")
    }

    func testUsageChoosesMostRecentConnectionNotLatestHeartbeatAndCannotCarryAcrossGeneration() throws {
        let home = try SyntheticHome()
        let id = try identity(home.path(".copilot/session-state"))
        let feed = try privateFeed(home)
        let newer = String(repeating: "b", count: 32)
        var progress = PetNativeFeedProgress()
        func read(at time: TimeInterval = 10) -> PetNativeFeed.Result {
            PetNativeFeed.read(
                directory: feed, rootIdentity: id, sessionKeys: [session], now: start.addingTimeInterval(time),
                progress: &progress
            )
        }
        let oldFeed = try install(document(id, heartbeat: ms + 9_000), in: feed)
        _ = try install(document(id, writer: newer, heartbeat: ms + 7_000), in: feed)
        _ = try installUsage(usageDocument(id, heartbeat: ms + 9_000), in: feed)
        var latest = usageDocument(id, writer: newer, heartbeat: ms + 7_000, since: ms + 5_000, input: 500)
        var counts = try XCTUnwrap(latest["usage"] as? [String: Any])
        counts["context"] = ["current": 100, "limit": 0, "at": ms + 5_000]
        latest["usage"] = counts
        try installUsage(latest, in: feed)

        let matched = read()
        let preview = try XCTUnwrap(matched.usage[session])
        XCTAssertEqual(matched.status.liveSessions, 1)
        XCTAssertEqual(preview.since, start.addingTimeInterval(5))
        XCTAssertEqual(preview.input, 500, "never sum concurrent writers or prefer the more recent heartbeat")
        XCTAssertEqual(preview.output, 200)
        XCTAssertEqual(preview.calls, 2)
        XCTAssertNil(preview.cacheWrite)
        XCTAssertTrue(preview.dropped)
        XCTAssertNil(preview.context, "malformed latest context does not invalidate good counts")

        try FileManager.default.removeItem(at: oldFeed)
        let newFeed = try install(document(id, writer: newer, generation: 2, heartbeat: ms + 11_000), in: feed)
        XCTAssertNil(read(at: 11).usage[session], "the previous generation's preview cannot survive a restart")
        XCTAssertEqual(read(at: 11).status.liveSessions, 1)
        var restarted = usageDocument(id, writer: newer, generation: 2, heartbeat: ms + 11_000, since: ms + 11_000)
        restarted["usage"] = [
            "since": ms + 11_000, "calls": 0, "dropped": false,
            "input": NSNull(), "output": NSNull(), "cacheRead": NSNull(), "cacheWrite": NSNull(), "reasoning": NSNull(),
            "context": ["current": 250, "limit": 1_000, "at": ms + 11_000] as [String: Any],
        ] as [String: Any]
        try installUsage(restarted, in: feed)
        let after = try XCTUnwrap(read(at: 11).usage[session])
        XCTAssertEqual(after.calls, 0)
        XCTAssertNil(after.input)
        XCTAssertEqual(after.context?.currentTokens, 250, "context stands alone and is not cumulative")
        XCTAssertEqual(after.context?.tokenLimit, 1_000)
        XCTAssertNil(read(at: 42).usage[session], "a stale activity feed cannot authorize live usage")
        try FileManager.default.removeItem(at: newFeed)
        XCTAssertTrue(read(at: 11).usage.isEmpty, "orphan sidecars cannot create a session or preview")
    }

    func testRefusedSidecarsCannotAdvanceUsageRollbackOrAffectActivity() throws {
        let home = try SyntheticHome()
        let id = try identity(home.path(".copilot/session-state"))
        let feed = try privateFeed(home)
        var progress = PetNativeFeedProgress()
        func read() -> PetNativeFeed.Result {
            PetNativeFeed.read(directory: feed, rootIdentity: id, sessionKeys: [session], now: start, progress: &progress)
        }
        _ = try install(document(id, generation: 4, seq: 40), in: feed)
        try installUsage(usageDocument(id, generation: 4, seq: 1), in: feed)
        let baseline = read()
        XCTAssertEqual(baseline.usage[session]?.input, 1_000)
        XCTAssertEqual(baseline.status.liveSessions, 1)

        for (index, item) in [
            ("stale", usageDocument(id, generation: 4, seq: 40, heartbeat: ms - 30_001, since: ms - 31_000)),
            ("future", usageDocument(id, generation: 4, seq: 40, heartbeat: ms + 120_001)),
            ("mismatched session", usageDocument(id, key: "synthetic-foreign-session", generation: 4, seq: 40)),
            ("mismatched generation", usageDocument(id, generation: 5, seq: 40)),
            ("ahead of activity", usageDocument(id, generation: 4, seq: 41)),
        ].enumerated() {
            let (reason, rejected) = item
            try installUsage(rejected, in: feed)
            let refused = read()
            XCTAssertNil(refused.usage[session], reason)
            XCTAssertEqual(refused.status, baseline.status, reason)
            XCTAssertEqual(refused.sessions[session]?.rootWork, start, reason)

            let input = 10_000 + index
            try installUsage(usageDocument(id, generation: 4, seq: index + 2, input: input), in: feed)
            let recovered = read()
            XCTAssertEqual(recovered.usage[session]?.input, Int64(input), "\(reason) must not advance rollback")
            XCTAssertEqual(recovered.status, baseline.status, reason)
        }
    }

    func testFrozenOverlayExpiresByUsageAndOldestActivityHeartbeatsIndependently() throws {
        let home = try SyntheticHome()
        try home.events(session, [event("assistant.turn_start")])
        let id = try identity(home.path(".copilot/session-state"))
        let feed = try privateFeed(home)
        let newer = String(repeating: "b", count: 32)
        let collector = home.collector(persistent: true)
        var old = document(id, seq: 10, heartbeat: ms + 2_000)
        var oldRoot = try XCTUnwrap(old["root"] as? [String: Any])
        oldRoot["idle"] = ms + 2_000
        old["root"] = oldRoot
        _ = try install(old, in: feed)
        var heartbeatOnly = document(id, writer: newer, seq: 20, heartbeat: ms + 20_000)
        var newRoot = try XCTUnwrap(heartbeatOnly["root"] as? [String: Any])
        newRoot["work"] = NSNull()
        heartbeatOnly["root"] = newRoot
        _ = try install(heartbeatOnly, in: feed)
        try installUsage(usageDocument(id, writer: newer, seq: 10), in: feed)

        func snapshot(at offset: TimeInterval) throws -> SessionObserverOverlay {
            let pass = collector.runPass(now: start.addingTimeInterval(offset)).snapshot
            let row = try XCTUnwrap(pass.sessions.first(where: { $0.key == session }))
            XCTAssertEqual(row.mainStatus, .openShutdownNotObserved)
            XCTAssertEqual(pass.mainSessionsWithoutShutdownSinceLatestOpening, 1)
            return try XCTUnwrap(row.observer)
        }
        let at20 = start.addingTimeInterval(20)
        let sidecarDeadline = start.addingTimeInterval(30)
        let activityDeadline = start.addingTimeInterval(32)
        let justPastSidecar = sidecarDeadline.addingTimeInterval(0.001)
        let justPastActivity = activityDeadline.addingTimeInterval(0.001)
        let at33 = start.addingTimeInterval(33)
        let frozen = try snapshot(at: 20)
        XCTAssertEqual(frozen.activity(now: at20, freshness: 180), .foregroundIdle(aborted: false))
        XCTAssertEqual(frozen.validUntil, activityDeadline)
        XCTAssertEqual(frozen.usageValidUntil, sidecarDeadline)
        XCTAssertEqual(frozen.currentUsage(now: sidecarDeadline)?.input, 1_000)
        XCTAssertTrue(frozen.isCurrent(now: justPastSidecar), "both activity heartbeats are still fresh")
        XCTAssertNil(frozen.currentUsage(now: justPastSidecar), "the lagging sidecar has expired even with fresh activity")

        try installUsage(usageDocument(id, writer: newer, seq: 11, heartbeat: ms + 20_000, input: 2_000), in: feed)
        let refreshedUsage = try snapshot(at: 20)
        XCTAssertEqual(refreshedUsage.usageValidUntil, activityDeadline)
        XCTAssertTrue(refreshedUsage.isCurrent(now: activityDeadline))
        XCTAssertEqual(refreshedUsage.currentUsage(now: activityDeadline)?.input, 2_000)
        XCTAssertFalse(refreshedUsage.isCurrent(now: justPastActivity), "the older activity feed contributed the idle mark")
        XCTAssertNil(refreshedUsage.currentUsage(now: justPastActivity), "fresh usage cannot extend the fused activity lifetime")

        let refreshed = try snapshot(at: 33)
        XCTAssertTrue(refreshed.isCurrent(now: at33))
        XCTAssertEqual(refreshed.activity(now: at33, freshness: 180), .working, "rescan falls back to logged work")
        XCTAssertEqual(refreshed.currentUsage(now: at33)?.input, 2_000, "fresh sidecar survives with its matched feed")
    }

    func testSessionOverlayFusesScopedActivityWithoutChangingRecordedLifecycleOrBilling() throws {
        let home = try SyntheticHome()
        let other = "synthetic-helper-session"
        let source = try home.events(session, [usageRecord([
            "apiCallId": "saved-call", "accounting": ["usageId": "saved-usage"],
            "model": "gpt-5", "inputTokens": 10, "outputTokens": 2,
            "aiCreditsStatus": "complete", "copilotUsage": ["totalNanoAiu": 2_000_000_000],
        ])])
        try home.events(other, [event("assistant.turn_start")])
        for key in [session, other] {
            try home.write(".copilot/session-state/\(key)/workspace.yaml", "name: Same synthetic name\n")
        }
        let feed = try privateFeed(home)
        let id = try identity(home.path(".copilot/session-state"))
        let collector = home.collector(persistent: true)
        let baseline = collector.runPass(now: start)
        XCTAssertEqual(baseline.snapshot.mainSessionsWithoutShutdownSinceLatestOpening, 2)
        let saved = collector.tokenUsage(period: .total, now: start)
        XCTAssertEqual(saved.totals.calls, 1)
        XCTAssertEqual(saved.totals.displayedTokens, 12)
        XCTAssertEqual(saved.cost.billedNanoAiu, 2_000_000_000)
        let baselineAccounting = try XCTUnwrap(collector.accountingFrame(
            periods: [.day, .month], selected: .total, now: start
        ))
        XCTAssertEqual(baselineAccounting.history.last?.counts.displayedTokens, 12)
        XCTAssertEqual(baselineAccounting.history.last?.cost.billedNanoAiu, 2_000_000_000)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let savedRows = try store.recordUsage().map(\.counts)
        XCTAssertEqual(savedRows.count, 1)

        func activity(
            _ seq: Int, at second: Int64, idle: Int64? = nil, sessionIdle: Int64? = nil,
            pending: Bool = false, shutdown: Bool = false, overflow: Bool = false, key: String? = nil
        ) throws {
            let at = ms + second * 1000
            var value = document(id, key: key, seq: seq, heartbeat: at)
            var root = try XCTUnwrap(value["root"] as? [String: Any])
            root["work"] = NSNull()
            if let idle {
                root["idle"] = ms + idle * 1000
                root["idleAborted"] = sessionIdle == nil
            }
            if let sessionIdle { root["sessionIdle"] = ms + sessionIdle * 1000 }
            if shutdown { root["shutdown"] = at }
            value["root"] = root
            value["overflow"] = overflow
            if pending { value["input"] = ["pending": 1, "since": ms + 3_000] as [String: Any] }
            _ = try install(value, in: feed)
        }

        @discardableResult
        func check(
            _ running: Collector, at second: TimeInterval, expects status: SessionObserverActivity?,
            openChild: Bool = false, usage: Bool = false, line: UInt = #line
        ) throws -> SessionObserverOverlay? {
            let now = start.addingTimeInterval(second)
            let snapshot = running.runPass(now: now).snapshot
            let row = try XCTUnwrap(snapshot.sessions.first(where: { $0.key == session }), line: line)
            XCTAssertEqual(row.observer?.activity(now: now, freshness: 180), status, line: line)
            XCTAssertEqual(row.observer?.usage != nil, usage, line: line)
            XCTAssertNil(snapshot.sessions.first(where: { $0.key == other })?.observer,
                         "the same saved title is not a session join", line: line)
            XCTAssertEqual(row.mainStatus, .openShutdownNotObserved, line: line)
            XCTAssertEqual(row.invocations.map(\.state), openChild ? [.open] : [], line: line)
            XCTAssertEqual(snapshot.mainSessionsWithoutShutdownSinceLatestOpening, 2, line: line)
            XCTAssertEqual(snapshot.openInvocations, openChild ? 1 : 0, line: line)
            let totals = running.tokenUsage(period: .total, now: now)
            XCTAssertEqual(totals.totals, saved.totals, line: line)
            XCTAssertEqual(totals.cost.billedNanoAiu, saved.cost.billedNanoAiu, line: line)
            XCTAssertEqual(try store.recordUsage().map(\.counts), savedRows, line: line)
            return row.observer
        }

        try activity(1, at: 1)
        let heartbeat = try XCTUnwrap(check(collector, at: 1, expects: .noCurrentActivity))
        XCTAssertFalse(heartbeat.isCurrent(now: start.addingTimeInterval(32)))
        try activity(2, at: 2, idle: 2)
        try installUsage(usageDocument(id, seq: 2, heartbeat: ms + 2_000, input: 987_654), in: feed)
        let preview = try check(collector, at: 2, expects: .foregroundIdle(aborted: true), usage: true)
        XCTAssertEqual(preview?.currentUsage(now: start.addingTimeInterval(2))?.input, 987_654)
        XCTAssertEqual(preview?.usage?.dropped, true)
        let withPreview = try XCTUnwrap(collector.accountingFrame(
            periods: [.day, .month], selected: .total, now: start.addingTimeInterval(2)
        ))
        for period in TokenPeriod.allCases {
            let expected = try XCTUnwrap(baselineAccounting.projection(period))
            let actual = try XCTUnwrap(withPreview.projection(period))
            XCTAssertEqual(actual.totals, expected.totals, period.rawValue)
            XCTAssertEqual(actual.cost, expected.cost, period.rawValue)
        }
        XCTAssertEqual(withPreview.history.map(\.counts), baselineAccounting.history.map(\.counts))
        XCTAssertEqual(withPreview.history.map(\.cost), baselineAccounting.history.map(\.cost))

        var child = event("subagent.started", ["toolCallId": "logged-child-call", "agentName": "reviewer"],
                          timestamp: ISO8601DateFormatter().string(from: start.addingTimeInterval(3)))
        child["agentId"] = "logged-synthetic-child"
        try home.append(source, jsonLines([child]))
        try check(collector, at: 3, expects: .working, openChild: true, usage: true)
        try activity(3, at: 4, idle: 2, sessionIdle: 4)
        try check(collector, at: 4, expects: .sessionIdle(aborted: false), openChild: true, usage: true)
        try activity(4, at: 5, idle: 2, sessionIdle: 4, pending: true)
        try check(collector, at: 5, expects: .inputRequested, openChild: true, usage: true)
        try activity(5, at: 6, shutdown: true)
        try check(collector, at: 6, expects: .shutdownRecorded, openChild: true, usage: true)
        try Data("{".utf8).write(to: feed.appendingPathComponent("usage-\(writer).json"))
        try check(collector, at: 7, expects: .shutdownRecorded, openChild: true)

        try activity(6, at: 8, overflow: true)
        try check(collector, at: 8, expects: nil, openChild: true)
        try activity(7, at: 9, key: "different-synthetic-session")
        try check(collector, at: 9, expects: nil, openChild: true)
        try activity(8, at: 10, idle: 10)
        try check(collector, at: 10, expects: .working, openChild: true)
        collector.setNativeFeedEnabled(false)
        try check(collector, at: 11, expects: nil, openChild: true)
        collector.setNativeFeedEnabled(true)
        try check(collector, at: 41, expects: nil, openChild: true)
        let restarted = home.collector(persistent: true)
        try check(restarted, at: 41, expects: nil, openChild: true)
    }

    func testNodeWriterMatchesSwiftExactInodeSessionAndAgentDigestThroughCollector() throws {
        let home = try SyntheticHome()
        let other = "another-synthetic-session"
        let agent = "synthetic-review-actor"
        let realState = home.path(".copilot/session-state")
        let id = try identity(realState)
        try home.events(session, [event("assistant.turn_start")])
        try home.events(other, [event("assistant.turn_start")])
        try home.directory("aggregate-store")
        let collector = home.collector(persistent: true)
        let baseline = collector.runPass(now: start)
        XCTAssertEqual(baseline.snapshot.petActivity.summary(now: start).count(.working), 2)

        let module = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { dir, _ in dir.deletingLastPathComponent() }
            .appendingPathComponent("integrations/copilot-extension/agentic-watcher-observer/feed-writer.mjs")
        let script = """
        const [module, base, state, session, actor, writer, now] = process.argv.slice(1);
        const { FeedWriter } = await import(module);
        const w = new FeedWriter({
          sessionId: session, appDataDirectory: base, sessionStateDirectory: state,
          writer, now: () => Number(now), timers: false
        });
        w.start();
        const timestamp = new Date(Number(now)).toISOString();
        w.observe({ type: 'assistant.turn_start', timestamp, data: { message: 'SECRET_CANARY' } });
        w.observe({ type: 'subagent.started', timestamp, agentId: actor,
          data: { toolCallId: 'private-test-call', agentName: 'test-reviewer' } });
        w.observe({ type: 'assistant.usage', id: 'private-usage-event', timestamp, agentId: actor,
          data: { inputTokens: 450, outputTokens: 20, cacheReadTokens: 80, reasoningTokens: 5,
            model: 'PRIVATE_MODEL_CANARY', apiCallId: 'PRIVATE_CALL_CANARY' } });
        w.observe({ type: 'session.usage_info', timestamp, data: { currentTokens: 3000, tokenLimit: 16000 } });
        if (!w.flush()) process.exitCode = 1;
        """
        let node = Process()
        node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        node.arguments = [
            "node", "--input-type=module", "-e", script, module.absoluteString, home.storeURL.path,
            realState.path, session, agent, writer, String(ms + 1000),
        ]
        node.currentDirectoryURL = home.url
        try node.run()
        node.waitUntilExit()
        if node.terminationStatus == 127 { throw XCTSkip("Node is not available for cross-language fixture") }
        XCTAssertEqual(node.terminationStatus, 0)
        let feed = home.storeURL.appendingPathComponent("NativeFeed")
        let source = feed.appendingPathComponent("feed-\(writer).json")
        let bytes = try Data(contentsOf: source)
        let wire = try PetNativeFeed.parse(bytes, now: start.addingTimeInterval(1)).get()
        XCTAssertEqual(wire.home, PetNativeFeed.homeDigest(id))
        XCTAssertEqual(wire.session, PetNativeFeed.sessionDigest(id, sessionKey: session))
        XCTAssertEqual(wire.marks.children.keys.sorted(), [SessionEventAdapter.agentDigest(sessionKey: session, agentId: agent)])
        let text = String(decoding: bytes, as: UTF8.self)
        for canary in [session, agent, "SECRET_CANARY", "private-test-call", "test-reviewer"] {
            XCTAssertFalse(text.contains(canary))
        }
        let liveAt = start.addingTimeInterval(1)
        let snapshot = collector.runPass(now: liveAt).snapshot
        let live = snapshot.petActivity
        XCTAssertEqual(live.native.liveSessions, 1)
        XCTAssertEqual(live.summary(now: liveAt).leadingPose, .review)
        XCTAssertTrue(live.liveEvents.isEmpty, "a feed join is not a trusted journal append")
        let preview = try XCTUnwrap(snapshot.sessions.first(where: { $0.key == session })?.observer?.usage)
        XCTAssertEqual(preview.since, liveAt)
        XCTAssertEqual(preview.calls, 1)
        XCTAssertEqual(preview.input, 450)
        XCTAssertEqual(preview.cacheRead, 80)
        XCTAssertNil(preview.cacheWrite)
        XCTAssertEqual(preview.output, 20)
        XCTAssertEqual(preview.reasoning, 5)
        XCTAssertEqual(preview.context?.currentTokens, 3_000)
        XCTAssertEqual(preview.context?.tokenLimit, 16_000)
        XCTAssertNil(snapshot.sessions.first(where: { $0.key == other })?.observer)
        let staleAt = start.addingTimeInterval(32)
        let fallback = collector.runPass(now: staleAt).snapshot.petActivity
        XCTAssertEqual(fallback.native.staleFeeds, 1)
        XCTAssertEqual(fallback.summary(now: staleAt).leadingPose, .work)
        XCTAssertEqual(fallback.summary(now: staleAt).provenance(.working), .sessionLog)
        XCTAssertTrue(fallback.liveEvents.isEmpty)
    }
}
