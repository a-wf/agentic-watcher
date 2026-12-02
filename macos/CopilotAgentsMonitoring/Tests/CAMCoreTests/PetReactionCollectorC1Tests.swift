import Foundation
import XCTest
@testable import CAMCore

// Uses only the existing disposable-home and SQLite-trigger seams.
// Never opens actual user logs, starts CollectorService, or adds test hooks.
final class PetReactionCollectorC1Tests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!

    private func record(
        _ type: String, data: [String: Any] = [:], agent: Any? = nil, at offset: TimeInterval = 0
    ) -> [String: Any] {
        var result = event(type, data, timestamp: ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)))
        if let agent { result["agentId"] = agent }
        return result
    }

    private func completion(
        agent: String = "synthetic-agent", call: String = "synthetic-call", at offset: TimeInterval = 0
    ) -> [String: Any] {
        record("subagent.completed", data: ["toolCallId": call], agent: agent, at: offset)
    }

    private func linkedStart(agent: String = "synthetic-agent", call: String = "synthetic-call") -> [String: Any] {
        record("subagent.started", data: ["toolCallId": call], agent: agent)
    }

    private func notification(
        agent: String = "synthetic-agent", kind: String = "agent_completed", at offset: TimeInterval = 1
    ) -> [String: Any] {
        record("system.notification", data: [
            "kind": ["type": kind, "agentId": agent], "prompt": "SYNTHETIC_NOTIFICATION_NOT_FOR_DISK"
        ], at: offset)
    }

    private func reactions(_ result: PassResult) -> [PetReaction] { result.snapshot.petActivity.reactions }

    func testLiveOverflowIsFailClosedWithOneUnknownCountNoticeAndCanRecover() throws {
        let home = try SyntheticHome()
        let completionSource = try home.events("SYN_COMPLETION_SESSION_R9", [record("session.start")])
        let startsSource = try home.events("SYN_STARTS_SESSION_R9", [record("session.start")])
        let collector = home.collector(persistent: true)
        let initial = collector.runPass(now: now)
        XCTAssertTrue(initial.snapshot.petActivity.notices.isEmpty)
        let completions = (0...256).map {
            completion(agent: "SYN_OVERFLOW_AGENT_R9-\($0)", call: "SYN_OVERFLOW_CALL_R9-\($0)", at: 1)
        }
        try home.append(completionSource, jsonLines(completions))
        let first = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertTrue(first.committedNewData)
        XCTAssertTrue(reactions(first).isEmpty)
        XCTAssertTrue(first.snapshot.petActivity.liveEvents.isEmpty)
        let forCompletions = try XCTUnwrap(first.snapshot.petActivity.notices.first)
        XCTAssertEqual(first.snapshot.petActivity.notices.count, 1)
        XCTAssertEqual(forCompletions.kind, .completionsUnchecked)
        XCTAssertEqual(forCompletions.at, first.snapshot.generatedAt)

        let starts = (0...256).map {
            record("assistant.turn_start", data: ["turnId": "SYN_OVERFLOW_TURN_R9-\($0)"], at: 2)
        }
        try home.append(startsSource, jsonLines(starts))
        let second = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertTrue(second.committedNewData)
        XCTAssertTrue(second.snapshot.petActivity.liveEvents.isEmpty, "Do not give a partial accounting of starts")
        XCTAssertEqual(second.snapshot.petActivity.notices.map(\.kind), [.completionsUnchecked, .startsUnchecked])
        XCTAssertEqual(second.snapshot.petActivity.notices.map(\.at), [first.snapshot.generatedAt, second.snapshot.generatedAt])
        XCTAssertEqual(second.snapshot.petActivity.summary(now: second.snapshot.generatedAt).count(.working), 1)
        let status = PetActivityResolver.resolve(frame: second.snapshot.petActivity, generatedAt: second.snapshot.generatedAt,
                                                 pollIntervalSeconds: 5, now: second.snapshot.generatedAt)
        XCTAssertEqual(status.state, .running)
        XCTAssertTrue(status.isActivity)

        var history = PetActivityLog()
        XCTAssertTrue(history.observeNotices(first.snapshot.petActivity.notices))
        XCTAssertTrue(history.observeNotices(second.snapshot.petActivity.notices))
        XCTAssertFalse(history.observeNotices(second.snapshot.petActivity.notices))
        let entries = history.entries
        XCTAssertEqual(entries.map(\.event), [.observationUnchecked(.completionsUnchecked), .observationUnchecked(.startsUnchecked)])
        XCTAssertTrue(entries.allSatisfy {
            $0.surface == .watcher && $0.stage == .notSampled && $0.links.isEmpty
                && $0.unlinkedSources == 0 && $0.event.title.contains("count unknown")
        })
        let json = String(decoding: try PetActivityLogExport.json(entries, exportedAt: second.snapshot.generatedAt), as: UTF8.self)
        for output in [json, PetActivityLogExport.csv(entries)] {
            XCTAssertTrue(output.contains("count unknown"))
            XCTAssertFalse(output.contains("257"), "Record cap does not tell how many events were missed")
            for canary in ["SYN_COMPLETION_SESSION_R9", "SYN_STARTS_SESSION_R9", "SYN_OVERFLOW_AGENT_R9",
                           "SYN_OVERFLOW_CALL_R9", "SYN_OVERFLOW_TURN_R9"] {
                XCTAssertFalse(output.contains(canary))
            }
        }
        let cursor = history.noticeCursor
        history.removeAllEntries()
        XCTAssertFalse(history.observeNotices(second.snapshot.petActivity.notices))
        XCTAssertEqual(history.noticeCursor, cursor)

        // A duplicate retry of two records actually present in the
        // overflowed slice (first and last). Neither could have updated dedup.
        let lower = try XCTUnwrap(completions.first)
        let higher = try XCTUnwrap(completions.last)
        try home.append(completionSource, jsonLines([lower, lower, higher, higher]))
        let recovered = collector.runPass(now: now.addingTimeInterval(3))
        XCTAssertEqual(recovered.snapshot.petActivity.liveEvents.map(\.kind), [.subagentCompleted, .subagentCompleted])
        XCTAssertEqual(reactions(recovered).map(\.token), [1, 2])
        XCTAssertFalse(history.observeNotices(recovered.snapshot.petActivity.notices))
        XCTAssertTrue(history.entries.isEmpty, "Clear is not a request to replay notices")
    }

    func testHistoricalOverflowNeverPublishesAnUncheckedNotice() throws {
        let home = try SyntheticHome()
        let historical = (0...256).flatMap {
            [record("assistant.turn_start"), completion(agent: "historical-overflow-\($0)", call: "historical-call-\($0)")]
        }
        try home.events("historical-overflow", [record("session.start", at: -1)] + historical)
        let pass = home.collector().runPass(now: now)
        XCTAssertEqual(pass.snapshot.sessions.first?.records, 515)
        XCTAssertEqual(pass.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertTrue(reactions(pass).isEmpty)
        XCTAssertTrue(pass.snapshot.petActivity.liveEvents.isEmpty)
        XCTAssertTrue(pass.snapshot.petActivity.notices.isEmpty, "First-read history never would have reacted")
        XCTAssertEqual(pass.snapshot.petActivity.summary(now: now).count(.working), 1)
    }

    func testUncheckedNoticeBufferCannotSilentlyLoseCommittedSlicesToCapacityOrExpiry() throws {
        let home = try SyntheticHome()
        let urls = try (0..<18).map { try home.events("overflow-lane-\($0)", [record("session.start")]) }
        let collector = home.collector(persistent: true)
        let baseline = collector.runPass(now: now)
        XCTAssertTrue(baseline.snapshot.petActivity.notices.isEmpty)
        XCTAssertEqual(baseline.snapshot.sessions.filter { $0.readState == .caughtUp }.count, 18)
        let overflow = try jsonLines((0...256).map {
            completion(agent: "saturation-\($0)", call: "saturation-call-\($0)", at: 1)
        })
        for url in urls { try home.append(url, overflow) }
        let publishedAt = now.addingTimeInterval(1)
        let burst = collector.runPass(now: publishedAt)
        XCTAssertTrue(burst.committedNewData)
        XCTAssertFalse(burst.moreWorkPending)
        XCTAssertEqual(burst.snapshot.sessions.filter { $0.records == 258 && $0.readState == .caughtUp }.count, 18,
                       "All overflowed slices commit before the first opportunity to consume the snapshot")
        XCTAssertTrue(reactions(burst).isEmpty)
        XCTAssertTrue(burst.snapshot.petActivity.liveEvents.isEmpty)

        func checkAccountability(_ frame: PetActivityFrame, scenario: String) {
            var history = PetActivityLog()
            history.observeNotices(baseline.snapshot.petActivity.notices)
            history.observeNotices(frame.notices)
            let entries = history.entries
            let exact = entries.filter { $0.event == .observationUnchecked(.completionsUnchecked) }
            // A truthful aggregate/gap notice can account for an omitted
            // individual notice, but an ordinary per-slice entry cannot.
            let visibleGap = entries.contains {
                guard $0.stage == .notSampled, $0.event != .observationUnchecked(.completionsUnchecked) else { return false }
                return ($0.event.title + " " + $0.event.detail).localizedCaseInsensitiveContains("notice")
            }
            XCTAssertTrue(exact.count == 18 || visibleGap,
                          "\(scenario): committed 18 unchecked slices, history exposes \(exact.count) and no missing-notice marker")
        }

        func checkExactGap(_ frame: PetActivityFrame, omitted: Int, retained: Int) {
            var history = PetActivityLog()
            XCTAssertTrue(history.observeNotices(frame.notices))
            XCTAssertEqual(history.entries.map(\.event), [.noticesNotSeen(omitted: omitted)]
                + Array(repeating: .observationUnchecked(.completionsUnchecked), count: retained))
            XCTAssertEqual(history.noticeCursor, 18)
            XCTAssertEqual(history.liveCursor, 0, "Notice sequences are independent of live categories")
            XCTAssertFalse(history.observeNotices(frame.notices), "A retained newest notice is not a new loss")
            XCTAssertEqual(history.entries.count, retained + 1)
        }

        checkAccountability(burst.snapshot.petActivity, scenario: "capacity before first publish")
        XCTAssertEqual(burst.snapshot.petActivity.notices.map(\.sequence), Array(UInt64(3)...18))
        checkExactGap(burst.snapshot.petActivity, omitted: 2, retained: 16)
        let limit = collector.runPass(now: publishedAt.addingTimeInterval(60))
        XCTAssertFalse(limit.committedNewData)
        XCTAssertEqual(limit.snapshot.petActivity.notices, burst.snapshot.petActivity.notices)
        let expired = collector.runPass(now: publishedAt.addingTimeInterval(60.001))
        XCTAssertFalse(expired.committedNewData)
        checkAccountability(expired.snapshot.petActivity, scenario: "late observation after 60 s retention")
        XCTAssertEqual(expired.snapshot.petActivity.notices.map(\.sequence), [18])
        checkExactGap(expired.snapshot.petActivity, omitted: 17, retained: 1)
    }

    func testExpiredNoticeGapReportsExactCountBeyondCommonLiveEventCap() {
        var buffer = PetLiveEventLog()
        var history = PetActivityLog()
        buffer.noteOverflow(.completionsUnchecked, now: now)
        history.observeNotices(buffer.recentNotices(now: now))
        // Model a delayed subscriber over many passes without fabricating a
        // sequence jump: the real notice buffer assigns every sequence.
        for offset in 1...10_001 {
            buffer.noteOverflow(.completionsUnchecked, now: now.addingTimeInterval(Double(offset)))
        }
        let next = now.addingTimeInterval(10_062)
        buffer.prune(now: next)
        let retained = buffer.recentNotices(now: next)
        XCTAssertEqual(retained.map(\.sequence), [10_002])
        XCTAssertTrue(history.observeNotices(retained))
        XCTAssertEqual(history.entries.dropFirst().map(\.event),
                       [.noticesNotSeen(omitted: 10_000), .observationUnchecked(.completionsUnchecked)],
                       "The number of lost notices is known, even though the number of unchecked records is not")
        XCTAssertFalse(history.observeNotices(retained))
    }

    func testCommittedCompletionBurstSurvivesInterleavedWorkAndFeedsFiftyWaitingSlots() throws {
        let home = try SyntheticHome()
        let urls = try (0...30).map { try home.events("synthetic-burst-\($0)", [record("session.start")]) }
        let collector = home.collector(persistent: true)
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        func observe(_ pass: PassResult) {
            let snapshot = pass.snapshot
            rhythm.observe(
                .init(frame: snapshot.petActivity, generatedAt: snapshot.generatedAt,
                      backfillInProgress: snapshot.backfillInProgress),
                factualState: .running, statusIsHealth: false, completionReactions: true,
                canAnimate: true, now: snapshot.generatedAt
            )
        }
        let baseline = collector.runPass(now: now)
        XCTAssertFalse(baseline.moreWorkPending)
        XCTAssertTrue(baseline.snapshot.petActivity.liveEvents.isEmpty)
        observe(baseline)
        for (index, url) in urls.enumerated() {
            // One committed slice deliberately exceeds the separate short
            // reaction history's bound; the other slices interleave work.
            let completed = (0..<(index == 0 ? 21 : 1)).map {
                completion(agent: "burst-agent-\($0)", call: "burst-call-\($0)", at: 1)
            }
            try home.append(url, jsonLines([record("assistant.turn_start", at: 1)] + completed))
        }
        let began = now.addingTimeInterval(1)
        let burst = collector.runPass(now: began)
        XCTAssertTrue(burst.committedNewData)
        XCTAssertFalse(burst.snapshot.backfillInProgress)
        let events = burst.snapshot.petActivity.liveEvents
        let completions = events.filter { $0.kind == .subagentCompleted }.map(\.token)
        let work = events.filter { $0.kind == .workAdded || $0.kind == .workStarted }.map(\.token)
        XCTAssertEqual(completions.count, 51, "Short display history cannot clip a committed live slice")
        XCTAssertEqual(work.count, 16, "Only the independent work window is intentionally truncated")
        let first = try XCTUnwrap(completions.first)
        let last = try XCTUnwrap(completions.last)
        XCTAssertTrue(work.contains { first < $0 && $0 < last }, "The burst is interleaved before admission")
        XCTAssertEqual(Set(events.map(\.token)).count, 67)
        var journal = PetActivityLog()
        journal.observeLiveEvents(events)
        let omitted = journal.entries.compactMap { entry -> Int? in
            if case .observationGap(let count) = entry.event { return count }
            return nil
        }.reduce(0, +)
        XCTAssertEqual(omitted, 15, "Only the work-window overflow is recorded as not sampled")
        XCTAssertEqual(journal.entries.filter { $0.event == .observed(.subagentCompleted) }.count, 51)
        observe(burst)
        let projection = rhythm.queueSnapshot(at: began)
        let jump = try XCTUnwrap(projection.playing)
        XCTAssertEqual(jump.event, .subagentCompleted)
        XCTAssertEqual(jump.row, .jumping)
        XCTAssertEqual(jump.startedAt, began)
        XCTAssertEqual(jump.endsAt, began.addingTimeInterval(5.04))
        XCTAssertEqual(projection.pending.count, 50)
        XCTAssertTrue(projection.pending.allSatisfy {
            $0.event == .subagentCompleted && $0.row == .jumping && $0.queuedAt == began
                && $0.notBefore == began && $0.expiresAt == began.addingTimeInterval(60)
        })
        XCTAssertEqual(rhythm.queue.flatMap(\.liveTokens), Array(completions.dropFirst()))
        let admission = rhythm.takeReports()
        XCTAssertEqual(admission.filter { $0.event == .reactionStarted(.jumping) }.flatMap(\.liveTokens), [first])
        XCTAssertEqual(admission.filter {
            if case .reactionQueued = $0.event { return true }; return false
        }.flatMap(\.liveTokens), completions)
        XCTAssertFalse(admission.contains { $0.event == .reactionSkipped(.queueFull) })

        let atLimit = collector.runPass(now: began.addingTimeInterval(60))
        XCTAssertEqual(atLimit.snapshot.petActivity.liveEvents, events,
                       "The collector window is inclusive at sixty seconds, independently of short reaction display")
        XCTAssertFalse(atLimit.committedNewData)
        observe(atLimit)
        XCTAssertEqual(rhythm.takeReports().filter { $0.event == .reactionStarted(.jumping) }.flatMap(\.liveTokens),
                       Array(completions.dropFirst().prefix(1)), "One waiting reaction can start at its exact TTL")
        let afterLimit = collector.runPass(now: began.addingTimeInterval(60.001))
        XCTAssertTrue(afterLimit.snapshot.petActivity.liveEvents.isEmpty)
        observe(afterLimit)
        let expiry = rhythm.takeReports().filter { $0.event == .reactionSkipped(.expired) }
        XCTAssertEqual(expiry.flatMap(\.liveTokens),
                       Array(completions.dropFirst(2)), "Every expired queue item must be accounted for")
        let expiryLinks = expiry.map {
            journal.record($0.event, surface: .desktop, at: $0.at, liveTokens: $0.liveTokens)
        }
        XCTAssertEqual(expiryLinks.flatMap(\.links).count, 49)
        XCTAssertTrue(expiryLinks.allSatisfy { $0.unlinkedSources == 0 })
        let after = rhythm.queueSnapshot(at: afterLimit.snapshot.generatedAt)
        XCTAssertTrue(after.pending.isEmpty)
        XCTAssertEqual(after.playing?.startedAt, atLimit.snapshot.generatedAt, "Pending expiry cannot cut the playing jump")
    }

    func testCommittedSnapshotReservesSixtyFourCompletionsApartFromWork() throws {
        let home = try SyntheticHome()
        let urls = try (0..<32).map { try home.events("synthetic-reserve-\($0)", [record("session.start")]) }
        let collector = home.collector(persistent: true)
        XCTAssertTrue(collector.runPass(now: now).snapshot.petActivity.liveEvents.isEmpty)
        for (index, url) in urls.enumerated() {
            try home.append(url, jsonLines([
                completion(agent: "reserve-\(index)-a", call: "reserve-call-\(index)-a", at: 1),
                record("assistant.turn_start", at: 1),
                completion(agent: "reserve-\(index)-b", call: "reserve-call-\(index)-b", at: 1)
            ]))
        }
        let burst = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertTrue(burst.committedNewData)
        XCTAssertFalse(burst.snapshot.backfillInProgress)
        let events = burst.snapshot.petActivity.liveEvents
        let completions = events.filter { $0.kind == .subagentCompleted }
        let work = events.filter { $0.kind == .workAdded || $0.kind == .workStarted }
        XCTAssertEqual(completions.count, 64, "The collector reserve exceeds the 51 visible surface slots")
        XCTAssertEqual(work.count, 16, "Interleaved work has a separate bound")
        XCTAssertEqual(Set(events.map(\.token)).count, 80)
    }

    func testFreshCompletionCanClaimCapacityFreedByPromotionOrExpiryInSameCheck() {
        for (nextCheck, expired) in [(6.041, false), (62.0, true)] {
            var rhythm = PetVisualRhythm(reportsTransitions: true)
            func observe(at offset: TimeInterval, tokens: ClosedRange<UInt64>?) {
                let time = now.addingTimeInterval(offset)
                let events = tokens?.map { PetLiveEvent(kind: .subagentCompleted, at: time, token: $0) } ?? []
                rhythm.observe(
                    .init(frame: .init(sessions: [], ingestionPaused: false, liveEvents: events),
                          generatedAt: time, backfillInProgress: false),
                    factualState: .idle, statusIsHealth: false, completionReactions: true, canAnimate: true, now: time
                )
            }
            observe(at: 0, tokens: nil)
            observe(at: 1, tokens: 1...51)
            XCTAssertEqual(rhythm.queueSnapshot(at: now.addingTimeInterval(1)).pending.count, 50)
            _ = rhythm.takeReports()
            // A fresh completion is present on the same check that frees a slot.
            observe(at: nextCheck, tokens: 52...52)
            let reports = rhythm.takeReports()
            XCTAssertEqual(reports.filter { $0.event == .reactionSkipped(.queueFull) }.flatMap(\.liveTokens), [],
                           "A due promotion or expiry at \(nextCheck) must make space before admission")
            XCTAssertEqual(reports.filter { $0.event == .reactionSkipped(.expired) }.flatMap(\.liveTokens),
                           expired ? Array(2...51) : [])
            XCTAssertEqual(reports.filter { $0.event == .reactionStarted(.jumping) }.flatMap(\.liveTokens),
                           expired ? [52] : [2])
            XCTAssertEqual(rhythm.queue.flatMap(\.liveTokens), expired ? [] : Array(3...52),
                           "A new eligible completion either plays or waits behind retained FIFO work")
        }
    }

    func testFirstReadSuppressesFreshHistoryThenTrueLiveAppendReactsOnce() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start"), completion()])
        let collector = home.collector()
        let history = collector.runPass(now: now)
        XCTAssertEqual(history.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertTrue(reactions(history).isEmpty, "Fresh record timestamps do not make the first read live")
        try home.append(source, jsonLines([completion(agent: "new-live-agent", call: "new-live-call", at: 1)]))
        let live = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(reactions(live), [.init(kind: .subagentCompleted, at: now.addingTimeInterval(1), token: 1)])
        let unchanged = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(reactions(unchanged), reactions(live))
        XCTAssertEqual(unchanged.snapshot.sessions.first?.records, 3)
    }

    func testRestartUnchangedEOFCanEstablishBoundaryForSubsequentTrueLiveAppend() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start"), completion()])
        var original: Collector? = home.collector(persistent: true)
        XCTAssertTrue(reactions(try XCTUnwrap(original).runPass(now: now)).isEmpty)
        original = nil
        let restarted = home.collector(persistent: true)
        let unchanged = restarted.runPass(now: now.addingTimeInterval(1))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertTrue(reactions(unchanged).isEmpty)
        XCTAssertEqual(unchanged.snapshot.sessions.first?.records, 2)
        try home.append(source, jsonLines([completion(agent: "post-restart-agent", call: "post-restart-call", at: 2)]))
        let live = restarted.runPass(now: now.addingTimeInterval(2))
        XCTAssertEqual(reactions(live).map(\.token), [1])
        XCTAssertEqual(reactions(live).first?.at, now.addingTimeInterval(2))
        XCTAssertFalse(restarted.runPass(now: now.addingTimeInterval(3)).committedNewData)
    }

    func testFirstChangedFileReadAfterRestartIsHistoryButNextAppendIsLive() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start")])
        var original: Collector? = home.collector(persistent: true)
        _ = try XCTUnwrap(original).runPass(now: now)
        original = nil
        try home.append(source, jsonLines([completion(agent: "while-stopped", call: "stopped-call", at: 1)]))
        let restarted = home.collector(persistent: true)
        let changed = restarted.runPass(now: now.addingTimeInterval(2))
        XCTAssertTrue(changed.committedNewData)
        XCTAssertTrue(reactions(changed).isEmpty, "The first changed read in a new process has no live proof")
        XCTAssertEqual(changed.snapshot.sessions.first?.records, 2)
        try home.append(source, jsonLines([completion(agent: "after-catch-up", call: "caught-up-call", at: 3)]))
        XCTAssertEqual(reactions(restarted.runPass(now: now.addingTimeInterval(3))).map(\.token), [1])
    }

    func testRootMalformedUnlinkedIdleAndFailureRecordsAreNotCompletionReactions() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start", at: -1), linkedStart()])
        let collector = home.collector()
        _ = collector.runPass(now: now)
        var malformedNotification = notification()
        malformedNotification["agentId"] = NSNull()
        let ignored = [
            record("subagent.completed", data: ["toolCallId": "root-call"], at: 1),
            record("subagent.completed", data: ["toolCallId": "bad-agent-call"], agent: NSNull(), at: 1),
            record("subagent.completed", data: ["toolCallId": NSNull()], agent: "bad-call-agent", at: 1),
            record("subagent.completed", agent: "missing-call-agent", at: 1),
            notification(agent: "unlinked-agent"), notification(kind: "agent_idle"),
            malformedNotification,
            record("subagent.failed", data: ["toolCallId": "failed-call"], agent: "failed-agent", at: 1)
        ]
        try home.append(source, jsonLines(ignored))
        let result = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertTrue(reactions(result).isEmpty)
        XCTAssertEqual(result.snapshot.petActivity.summary(now: now.addingTimeInterval(1)).count(.working), 1)
        XCTAssertEqual(result.snapshot.petActivity.summary(now: now.addingTimeInterval(1)).count(.closed), 0)
        // A rejected notification must not prevent a later explicit, valid completion.
        try home.append(source, jsonLines([completion(agent: "unlinked-agent", call: "now-explicit", at: 2)]))
        XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(2))).map(\.token), [1])
    }

    func testNotificationsRequireAnUnconflictedLinkFromStoredStateOrTheCommittedSlice() throws {
        for mode in ["stored-link", "same-slice-link", "conflicting-link", "unlinked"] {
            let home = try SyntheticHome()
            var initial = [record("session.start")]
            if mode == "stored-link" || mode == "conflicting-link" { initial.append(linkedStart()) }
            let source = try home.events("session-a", initial)
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: now)
            var appended: [[String: Any]] = []
            if mode == "same-slice-link" { appended.append(linkedStart()) }
            if mode == "conflicting-link" { appended.append(linkedStart(call: "different-call")) }
            appended.append(notification())
            try home.append(source, jsonLines(appended))
            let result = collector.runPass(now: now.addingTimeInterval(1))
            XCTAssertEqual(reactions(result).count, mode == "stored-link" || mode == "same-slice-link" ? 1 : 0, mode)
        }
    }

    func testMixedNotificationLifecycleDedupAndNewerWriteAgentRearmReachSnapshots() throws {
        for notificationFirst in [false, true] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", [record("session.start"), linkedStart()])
            let collector = home.collector()
            _ = collector.runPass(now: now)
            let lifecycle = completion(at: 1)
            let notified = notification(at: 1)
            try home.append(source, jsonLines(notificationFirst ? [notified, lifecycle] : [lifecycle, notified]))
            let first = collector.runPass(now: now.addingTimeInterval(1))
            XCTAssertEqual(reactions(first).map(\.token), [1], "notificationFirst=\(notificationFirst)")
            try home.append(source, jsonLines([notified, lifecycle]))
            XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(2))).map(\.token), [1])
            try home.append(source, jsonLines([
                record("tool.execution_start", data: [
                    "toolName": "write_agent", "arguments": ["agent_id": "synthetic-agent", "message": "SYNTHETIC_RESUME"]
                ], at: 3),
                notification(at: 4), completion(at: 4)
            ]))
            let resumed = collector.runPass(now: now.addingTimeInterval(4))
            XCTAssertEqual(reactions(resumed).map(\.token), [1, 2])
            XCTAssertEqual(resumed.snapshot.petActivity.summary(now: now.addingTimeInterval(4)).count(.working), 1,
                           "Acknowledging a child must not end root work")
            let presentation = PetActivityResolver.resolve(
                frame: resumed.snapshot.petActivity, generatedAt: resumed.snapshot.generatedAt,
                pollIntervalSeconds: 10, now: now.addingTimeInterval(4), acknowledgesCompletions: true
            )
            XCTAssertEqual(presentation.state, .running)
        }
    }

    func testSameRawAgentAndCallAcrossSessionsAndDistinctAgentsDoNotDedupEachOther() throws {
        let home = try SyntheticHome()
        let a = try home.events("session-a", [record("session.start")])
        let b = try home.events("session-b", [record("session.start")])
        let collector = home.collector()
        _ = collector.runPass(now: now)
        try home.append(a, jsonLines([completion(at: 1), completion(agent: "second-agent", call: "second-call", at: 1)]))
        try home.append(b, jsonLines([completion(at: 1)]))
        let result = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(reactions(result).map(\.token), [1, 2, 3])
        XCTAssertEqual(result.snapshot.sessions.count, 2)
        XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(2))).map(\.token), [1, 2, 3])
    }

    func testFailedLiveCommitPublishesNothingAndRetryReactsExactlyOnceWithoutPersistence() throws {
        for table in ["cursors", "subagent_followups"] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", [record("session.start")])
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: now)
            let store = try AggregateStore(location: .directory(home.storeURL))
            let before = try XCTUnwrap(store.loadCursors()[syntheticCursorKey])
            let beforeFollowUps = try store.followUps(sessionKey: "session-a")
            try store.db.execute("""
            CREATE TRIGGER synthetic_reaction_commit_failure BEFORE INSERT ON \(table)
            BEGIN SELECT RAISE(ABORT, 'synthetic reaction commit failure'); END;
            """)
            let rawAgent = "SYNTHETIC_REACTION_RAW_AGENT_NOT_FOR_DISK"
            let rawCall = "SYNTHETIC_REACTION_RAW_CALL_NOT_FOR_DISK"
            try home.append(source, jsonLines([
                completion(agent: rawAgent, call: rawCall, at: 1),
                notification(agent: rawAgent, at: 1)
            ]))
            let failed = collector.runPass(now: now.addingTimeInterval(1))
            guard case .writeFailed = failed.snapshot.store else {
                return XCTFail("Expected injected write failure for \(table)")
            }
            XCTAssertTrue(failed.snapshot.petActivity.ingestionPaused)
            XCTAssertTrue(reactions(failed).isEmpty, table)
            XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.offset, before.offset)
            XCTAssertEqual(try store.followUps(sessionKey: "session-a"), beforeFollowUps)
            XCTAssertEqual(failed.snapshot.sessions.first?.records, 1)
            try store.db.execute("DROP TRIGGER synthetic_reaction_commit_failure")
            let retry = collector.runPass(now: now.addingTimeInterval(2))
            XCTAssertFalse(retry.snapshot.petActivity.ingestionPaused)
            XCTAssertEqual(reactions(retry), [.init(kind: .subagentCompleted, at: now.addingTimeInterval(2), token: 1)], table)
            XCTAssertEqual(retry.snapshot.sessions.first?.records, 3)
            XCTAssertEqual(try store.loadCursors()[syntheticCursorKey]?.offset, Int64(try Data(contentsOf: source).count))
            let unchanged = collector.runPass(now: now.addingTimeInterval(3))
            XCTAssertFalse(unchanged.committedNewData)
            XCTAssertEqual(reactions(unchanged), reactions(retry))
            let restarted = home.collector(persistent: true).runPass(now: now.addingTimeInterval(4))
            XCTAssertTrue(reactions(restarted).isEmpty, "Reactions and tokens are not persisted")
            var tables: [String] = []
            try store.db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").query { tables.append($0.text(0)) }
            XCTAssertFalse(tables.contains { $0.lowercased().contains("pet") })
            for file in try FileManager.default.contentsOfDirectory(at: home.storeURL, includingPropertiesForKeys: nil)
                where !file.hasDirectoryPath {
                let bytes = try Data(contentsOf: file)
                for sentinel in [rawAgent, rawCall, "SYNTHETIC_NOTIFICATION_NOT_FOR_DISK"] {
                    XCTAssertNil(bytes.range(of: Data(sentinel.utf8)), "\(table): \(sentinel)")
                }
            }
        }
    }

    func testRotationAndInPlaceRewriteSuppressNewGenerationThenAllowNextAppend() throws {
        for rotate in [false, true] {
            let home = try SyntheticHome()
            let source = try home.events("session-a", [record("session.start"), completion()])
            let collector = home.collector(persistent: true)
            _ = collector.runPass(now: now)
            if rotate {
                try FileManager.default.moveItem(at: source, to: home.path("synthetic-rotated-log"))
            }
            try home.events("session-a", [
                record("session.start"), completion(agent: "generation-agent", call: "generation-call", at: 1)
            ])
            let replacement = collector.runPass(now: now.addingTimeInterval(1))
            XCTAssertTrue(reactions(replacement).isEmpty, "rotate=\(rotate)")
            XCTAssertEqual(replacement.snapshot.coverage.first { $0.kind == .sessionEvents }?.generationResets, 1)
            try home.append(source, jsonLines([completion(agent: "next-live-agent", call: "next-live-call", at: 2)]))
            XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(2))).map(\.token), [1], "rotate=\(rotate)")
        }
    }

    func testSameIdentityRediscoveryDoesNotReuseTheOldLiveBoundary() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [record("session.start")])
        let collector = home.collector(persistent: true)
        _ = collector.runPass(now: now)
        let parked = home.path("synthetic-undiscovered-log")
        try FileManager.default.moveItem(at: source, to: parked)
        let missing = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(missing.snapshot.sessions.first?.readState, .sourceNotPresent)
        try home.append(parked, jsonLines([completion(agent: "while-undiscovered", call: "undiscovered-call", at: 2)]))
        try FileManager.default.moveItem(at: parked, to: source)
        let rediscovered = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertEqual(rediscovered.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertTrue(reactions(rediscovered).isEmpty, "A missed listing breaks in-process live proof even if the inode survives")
        // Let any erroneous reaction expire, so the next assertion independently
        // checks that catching up re-establishes live proof.
        try home.append(source, jsonLines([completion(agent: "after-rediscovery", call: "rediscovered-call", at: 33)]))
        let live = collector.runPass(now: now.addingTimeInterval(33))
        XCTAssertEqual(reactions(live).count, 1)
        XCTAssertEqual(reactions(live).first?.at, now.addingTimeInterval(33))
    }

    func testUnavailableSessionRootRestorationInvalidatesEveryFilesLiveProof() throws {
        let home = try SyntheticHome()
        let a = try home.events("session-a", [record("session.start")])
        let b = try home.events("session-b", [record("session.start")])
        let collector = home.collector(persistent: true)
        let initial = collector.runPass(now: now)
        XCTAssertEqual(initial.snapshot.sessions.count, 2)
        XCTAssertTrue(initial.snapshot.sessions.allSatisfy { $0.readState == .caughtUp })
        XCTAssertTrue(reactions(initial).isEmpty)

        // Rename only this test-owned root, preserving both log identities.
        // This exercises SourceRoots.open failure, not an available root's
        // complete enumeration with a missing individual file.
        let root = home.path(".copilot/session-state")
        let parked = home.path("synthetic-unavailable-session-root")
        try FileManager.default.moveItem(at: root, to: parked)
        let unavailable = collector.runPass(now: now.addingTimeInterval(1))
        XCTAssertEqual(unavailable.snapshot.coverage.first { $0.kind == .sessionEvents }?.rootStatus, .missing)
        XCTAssertTrue(reactions(unavailable).isEmpty)
        for session in ["session-a", "session-b"] {
            try home.append(parked.appendingPathComponent("\(session)/events.jsonl"), jsonLines([
                completion(agent: "\(session)-while-unavailable", call: "\(session)-unavailable-call", at: 2)
            ]))
        }
        try FileManager.default.moveItem(at: parked, to: root)
        let restored = collector.runPass(now: now.addingTimeInterval(3))
        XCTAssertEqual(restored.snapshot.coverage.first { $0.kind == .sessionEvents }?.rootStatus, .available)
        XCTAssertTrue(restored.snapshot.sessions.allSatisfy { $0.readState == .caughtUp })
        XCTAssertTrue(reactions(restored).isEmpty, "Unavailable root must invalidate all old live proofs, even for preserved inodes")

        try home.append(a, jsonLines([completion(agent: "a-after-restoration", call: "a-restored-call", at: 4)]))
        try home.append(b, jsonLines([completion(agent: "b-after-restoration", call: "b-restored-call", at: 4)]))
        let live = collector.runPass(now: now.addingTimeInterval(4))
        XCTAssertEqual(reactions(live).map(\.token), [1, 2])
        XCTAssertTrue(reactions(live).allSatisfy { $0.at == now.addingTimeInterval(4) })
        let unchanged = collector.runPass(now: now.addingTimeInterval(5))
        XCTAssertFalse(unchanged.committedNewData)
        XCTAssertEqual(reactions(unchanged), reactions(live))
    }

    func testBoundedBackfillNeverReactsUntilHistoryHasActuallyCaughtUp() throws {
        let home = try SyntheticHome()
        // The reader may overrun a slice by one max-sized record. Lower that
        // existing setting and keep each inert record below it, so the fixture
        // cannot fit in one slice merely because the default is 1 MiB.
        let padding = record("synthetic.inert", data: ["padding": String(repeating: "x", count: 3_500)])
        let source = try home.events("session-a", [record("session.start")]
            + Array(repeating: padding, count: 192)
            + [completion(agent: "backfilled-agent", call: "backfilled-call")])
        let collector = home.collector(settings: .init(
            maxRecordBytes: MonitorSettings.recordBytesRange.lowerBound,
            maxBytesPerPass: MonitorSettings.bytesPerPassRange.lowerBound
        ))
        var caughtUp = false
        var passes = 0
        for index in 0..<8 {
            let result = collector.runPass(now: now.addingTimeInterval(Double(index)))
            passes += 1
            XCTAssertTrue(reactions(result).isEmpty, "Historical slice \(index) must not react")
            if result.snapshot.sessions.first?.readState == .caughtUp {
                caughtUp = true
                break
            }
        }
        XCTAssertTrue(caughtUp, "Synthetic history must fit the bounded pass limit")
        XCTAssertGreaterThan(passes, 1, "This fixture must exercise multiple slices")
        guard caughtUp else { return }
        try home.append(source, jsonLines([completion(agent: "after-backfill", call: "after-backfill-call", at: 10)]))
        XCTAssertEqual(reactions(collector.runPass(now: now.addingTimeInterval(10))).map(\.token), [1])
    }

    func testFinishingAnAlreadyObservedPartialHistoricalRecordIsNotATrueLiveAppend() throws {
        let home = try SyntheticHome()
        let completedLine = try jsonLines([completion(agent: "partial-history", call: "partial-call")])
        let prefix = completedLine.dropLast() // Complete JSON, but not yet newline-terminated.
        let source = try home.write(".copilot/session-state/session-a/events.jsonl",
                                    try jsonLines([record("session.start")]) + Data(prefix))
        let collector = home.collector(persistent: true)
        let first = collector.runPass(now: now)
        XCTAssertEqual(first.snapshot.sessions.first?.readState, .pendingTail(bytes: Int64(prefix.count)))
        XCTAssertTrue(reactions(first).isEmpty)
        XCTAssertTrue(reactions(collector.runPass(now: now.addingTimeInterval(1))).isEmpty)
        try home.append(source, Data([0x0A]))
        let finishedHistory = collector.runPass(now: now.addingTimeInterval(2))
        XCTAssertEqual(finishedHistory.snapshot.sessions.first?.readState, .caughtUp)
        XCTAssertTrue(reactions(finishedHistory).isEmpty,
                      "Only a trailing delimiter is new; the completion record was already present on first read")
        try home.append(source, jsonLines([completion(agent: "after-partial-history", call: "after-partial-call", at: 33)]))
        let live = collector.runPass(now: now.addingTimeInterval(33))
        XCTAssertEqual(reactions(live).count, 1)
        XCTAssertEqual(reactions(live).first?.at, now.addingTimeInterval(33))
    }
}
