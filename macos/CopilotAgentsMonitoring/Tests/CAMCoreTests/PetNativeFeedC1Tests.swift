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
        let live = collector.runPass(now: liveAt).snapshot.petActivity
        XCTAssertEqual(live.native.liveSessions, 1)
        XCTAssertEqual(live.summary(now: liveAt).leadingPose, .review)
        XCTAssertTrue(live.liveEvents.isEmpty, "a feed join is not a trusted journal append")
        let staleAt = start.addingTimeInterval(32)
        let fallback = collector.runPass(now: staleAt).snapshot.petActivity
        XCTAssertEqual(fallback.native.staleFeeds, 1)
        XCTAssertEqual(fallback.summary(now: staleAt).leadingPose, .work)
        XCTAssertEqual(fallback.summary(now: staleAt).provenance(.working), .sessionLog)
        XCTAssertTrue(fallback.liveEvents.isEmpty)
    }
}
