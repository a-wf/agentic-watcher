import Foundation
import XCTest
@testable import CAMCore

// Contract tests: memory-only history, anonymous correlation and real
// synthetic collector slices. No current-user roots or model service.
final class PetActivityLogC1Tests: XCTestCase {
    private func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: seconds)
    }

    private func live(_ token: UInt64, at seconds: TimeInterval = 0) -> PetLiveEvent {
        .init(kind: .workStarted, at: date(seconds), token: token)
    }

    func testNewTypedEntriesKeepGestureClicksAndCopilotOriginsDistinctAndClearSafe() {
        var log = PetActivityLog()
        let events = [
            PetLiveEvent(kind: .subagentActive, at: date(0), token: 1, agentRole: .review),
            .init(kind: .subagentActive, at: date(0), token: 2, agentRole: .planTest),
            .init(kind: .subagentActive, at: date(0), token: 3, agentRole: .other)
        ]
        log.observeLiveEvents(events)
        XCTAssertEqual(log.entries.map(\.event), [.observedSubagent(.review), .observedSubagent(.planTest), .observedSubagent(.other)])
        for row in [PetAnimationState.waving, .jumping] {
            let event = PetActivityLogEvent.gestureStarted(row)
            XCTAssertEqual(event.origin, .gesture)
            XCTAssertEqual(event.stage, .applied)
            XCTAssertFalse(event.title.contains("attention"))
            XCTAssertFalse(event.title.contains("completed"))
            log.record(event, surface: .desktop, at: date(1))
        }
        XCTAssertEqual(PetActivityLogEvent.oopsStarted.origin, .interaction)
        XCTAssertEqual(PetActivityLogEvent.oopsStarted.origin.label, "Clicks")
        for index in 0..<500 {
            log.record(.oopsStarted, surface: .desktop, at: date(Double(index)))
        }
        XCTAssertEqual(log.entries.count, 500)
        XCTAssertTrue(log.entries.allSatisfy { $0.event == .oopsStarted && $0.links.isEmpty })
        let sequence = log.entries.last?.sequence
        log.removeAllEntries()
        XCTAssertFalse(log.observeLiveEvents(events), "New typed observations obey the same clear cursor")
        let next = log.record(.modelAnimationStarted(.review), surface: .desktop, at: date(501), liveTokens: [1])
        XCTAssertEqual(next.sequence, (sequence ?? 0) + 1)
        XCTAssertEqual(next.unlinkedSources, 1)
    }

    func testExpressionAndModelPoseDetailsDescribeTheirDifferentDisplayTimes() {
        var log = PetActivityLog()
        log.record(.accentShown(.focus), surface: .shared, at: date(1))
        log.record(.accentShown(.sparkle), surface: .shared, at: date(2))
        log.record(.modelAnimationStarted(.wait), surface: .desktop, at: date(3))
        let details = log.entries.map(\.event.detail)
        guard details.count == 3 else { return XCTFail("Expected focus, sparkle and model-pose details") }
        XCTAssertTrue(details[0].contains("15–30 s"))
        XCTAssertTrue(details[0].contains("ends with its paired pose"))
        XCTAssertFalse(details[0].contains("2.5 s"))
        XCTAssertTrue(details[1].contains("2.5 s"))
        XCTAssertFalse(details[1].contains("15–30 s"))
        XCTAssertTrue(details[2].contains("3 s on the desktop pet"))
        XCTAssertTrue(details[2].contains("15–30 s with Focus"))
        XCTAssertTrue(details[2].contains("changes no status"))
    }

    func testMouseEntriesUseFixedUncorrelatedDesktopDescriptionsNotCopilotActivity() {
        var log = PetActivityLog()
        log.observeLiveEvents([live(1)])
        let wave = log.record(.pointerCueStarted(.waving), surface: .desktop, at: date(0))
        let interruption = log.record(.pointerCueStopped(.waving, .interactionPlaying), surface: .desktop, at: date(1))
        let jump = log.record(.pointerCueStarted(.jumping), surface: .desktop, at: date(1))
        let mouse = [wave, interruption, jump]
        XCTAssertEqual(log.entries.map(\.origin), [.copilot, .pointer, .pointer, .pointer])
        XCTAssertEqual(mouse.map(\.stage), [.applied, .suppressed, .applied])
        XCTAssertEqual(mouse.map(\.event.title), [
            "Wave set (your pointer on the pet)", "Wave cut short", "Jump set (double-click on the pet)"
        ])
        XCTAssertEqual(PetActivityLogOrigin.pointer.label, "Mouse")
        XCTAssertTrue(wave.event.detail.contains("Not an alert"))
        XCTAssertEqual(interruption.event.detail, PetActivityLogReason.interactionPlaying.text)
        XCTAssertTrue(jump.event.detail.contains("Not a completion"))
        XCTAssertTrue(mouse.allSatisfy {
            $0.surface == .desktop && $0.links.isEmpty && $0.unlinkedSources == 0
        }, "The mouse action records its fixed kind and time, not the nearby live event or pointer coordinates")
    }

    func testFiveHundredAndFirstEntryEvictsOldestWithoutWallClockReordering() {
        var log = PetActivityLog()
        for index in 1...501 {
            log.record(.manualStarted(.waving), surface: .desktop, at: date(-Double(index)))
        }
        XCTAssertEqual(log.entries.count, 500)
        XCTAssertEqual(log.entries.map(\.sequence), Array(UInt64(2)...501))
        XCTAssertEqual(log.entries.first?.at, date(-2))
        XCTAssertEqual(log.entries.last?.at, date(-501))
        XCTAssertEqual(log.liveCursor, 0, "Manual life cannot invent an observed Copilot event")
    }

    func testOutOfOrderDuplicatesGapsAndUnknownSourcesNeverInventAssociations() {
        var log = PetActivityLog()
        XCTAssertTrue(log.observeLiveEvents([live(4, at: -20), live(2, at: 20), live(1), live(4)]))
        XCTAssertEqual(log.entries.map(\.event), [
            .observed(.workStarted), .observed(.workStarted),
            .observationGap(omitted: 1), .observed(.workStarted)
        ])
        XCTAssertEqual(log.entries.map(\.at), [date(0), date(20), date(-20), date(-20)])
        XCTAssertEqual(log.liveCursor, 4)
        XCTAssertFalse(log.observeLiveEvents([live(1), live(3), live(4)]))
        let decision = log.record(
            .reactionChosen(.workStarted, considered: 3), surface: .header, at: date(-100),
            liveTokens: [4, 2, 2, 3, 99]
        )
        XCTAssertEqual(decision.links, [2, 4], "Only matching retained observations, not nearest times")
        XCTAssertEqual(decision.unlinkedSources, 2)
        XCTAssertEqual(decision.sequence, 5)
        let spontaneous = log.record(.walkStarted, surface: .desktop, at: date(20))
        XCTAssertTrue(spontaneous.links.isEmpty)
        XCTAssertEqual(spontaneous.unlinkedSources, 0)
    }

    func testClearKeepsCursorAndOrderAndCannotReplayOldTokens() {
        var log = PetActivityLog()
        log.observeLiveEvents([live(1), live(2)])
        log.record(.reactionStarted(.running), surface: .header, at: date(1), liveTokens: [2])
        log.removeAllEntries()
        log.removeAllEntries()
        XCTAssertTrue(log.entries.isEmpty)
        XCTAssertEqual(log.liveCursor, 2)
        XCTAssertFalse(log.hasNewLiveEvents([live(1), live(2)]))
        XCTAssertFalse(log.observeLiveEvents([live(1), live(2)]))
        let late = log.record(.accentAnswered(.noAccent), surface: .shared, at: date(-1), liveTokens: [2])
        XCTAssertEqual(late.sequence, 4)
        XCTAssertTrue(late.links.isEmpty)
        XCTAssertEqual(late.unlinkedSources, 1)
        log.observeLiveEvents([live(2), live(3)])
        XCTAssertEqual(log.entries.map(\.sequence), [4, 5])
        XCTAssertEqual(log.entries.map(\.event), [.accentAnswered(.noAccent), .observed(.workStarted)])
        let newRun = PetActivityLog()
        XCTAssertTrue(newRun.entries.isEmpty, "No shared or persisted history")
        XCTAssertEqual(newRun.liveCursor, 0)
        XCTAssertTrue(newRun.hasNewLiveEvents([live(1)]))
    }

    func testCorrelationsAreDeduplicatedAndBoundedEvenForOversizedInput() {
        var log = PetActivityLog()
        let tokens = Array(UInt64(1)...84)
        log.observeLiveEvents(tokens.map { live($0) })
        let entry = log.record(
            .reactionSkipped(.expired), surface: .header, at: date(0),
            liveTokens: tokens + [1, 2, 84]
        )
        XCTAssertEqual(entry.links, Array(UInt64(5)...84))
        XCTAssertEqual(entry.unlinkedSources, 4)
        let unknown = log.record(.accentSkipped(.unknown), surface: .shared, at: date(0), liveTokens: [999])
        XCTAssertTrue(unknown.links.isEmpty)
        XCTAssertEqual(unknown.unlinkedSources, 1)
        XCTAssertEqual(unknown.event.detail, "Reason not recorded.")
    }

    func testRetainedDecisionDoesNotKeepLinkToEvictedObservation() throws {
        var log = PetActivityLog()
        log.observeLiveEvents([live(1)])
        log.record(.reactionStarted(.running), surface: .header, at: date(0), liveTokens: [1])
        for index in 0..<499 {
            log.record(.manualStarted(.idle), surface: .desktop, at: date(Double(index)))
        }
        let retainedDecision = try XCTUnwrap(log.entries.first)
        XCTAssertEqual(retainedDecision.sequence, 2)
        XCTAssertEqual(retainedDecision.event, .reactionStarted(.running))
        XCTAssertTrue(retainedDecision.links.isEmpty, "A visible # link must refer to an observation still listed")
        XCTAssertEqual(retainedDecision.unlinkedSources, 1, "Evicted sources must become explicitly unlinked")
        let next = log.record(.reactionSkipped(.cooldown), surface: .header, at: date(500), liveTokens: [1])
        XCTAssertTrue(next.links.isEmpty)
        XCTAssertEqual(next.unlinkedSources, 1)
    }

    func testRecordingAtCapacityCannotLinkToObservationItEvicts() {
        var log = PetActivityLog()
        log.observeLiveEvents([live(1)])
        for index in 0..<499 {
            log.record(.manualStarted(.idle), surface: .desktop, at: date(Double(index)))
        }
        log.record(.reactionStarted(.running), surface: .header, at: date(500), liveTokens: [1])
        XCTAssertEqual(log.entries.count, 500)
        XCTAssertEqual(log.entries.first?.sequence, 2)
        XCTAssertTrue(log.entries.last?.links.isEmpty == true, "Append itself evicted the source")
        XCTAssertEqual(log.entries.last?.unlinkedSources, 1)
    }

    func testMultipleDecisionsLoseEachEvictedSourceExactlyOnceAndClearNeverReplays() throws {
        var log = PetActivityLog()
        let sources = [live(1), live(2), live(3)]
        log.observeLiveEvents(sources)
        let chosen = log.record(
            .reactionChosen(.workStarted, considered: 2), surface: .header, at: date(0),
            liveTokens: [1, 2, 2, 999]
        )
        let applied = log.record(
            .reactionStarted(.running), surface: .desktop, at: date(0), liveTokens: [1, 2, 3, 3]
        )
        XCTAssertEqual(chosen.links, [1, 2])
        XCTAssertEqual(chosen.unlinkedSources, 1, "One genuinely unknown source before any eviction")
        XCTAssertEqual(applied.links, [1, 2, 3])
        for offset in 0..<495 {
            log.record(.manualStarted(.idle), surface: .desktop, at: date(Double(offset)))
        }
        XCTAssertEqual(log.entries.count, 500)
        for evicted in 1...3 {
            log.record(.manualStarted(.idle), surface: .desktop, at: date(-Double(evicted)))
            let retainedChosen = try XCTUnwrap(log.entries.first { $0.sequence == chosen.sequence })
            let retainedApplied = try XCTUnwrap(log.entries.first { $0.sequence == applied.sequence })
            XCTAssertEqual(retainedChosen.links, [UInt64(1), 2].filter { $0 > UInt64(evicted) })
            XCTAssertEqual(retainedChosen.unlinkedSources, 1 + min(evicted, 2),
                           "Previously removed links must not count again; source 3 never belonged to this decision")
            XCTAssertEqual(retainedApplied.links, [UInt64(1), 2, 3].filter { $0 > UInt64(evicted) })
            XCTAssertEqual(retainedApplied.unlinkedSources, evicted)
        }
        // The next append evicts a decision, not an observation. The other
        // decision is still retained and must not acquire more unknowns.
        log.record(.manualStarted(.idle), surface: .desktop, at: date(-4))
        let remaining = try XCTUnwrap(log.entries.first { $0.sequence == applied.sequence })
        XCTAssertTrue(remaining.links.isEmpty)
        XCTAssertEqual(remaining.unlinkedSources, 3)
        XCTAssertFalse(log.observeLiveEvents(sources))
        let lastSequence = try XCTUnwrap(log.entries.last).sequence
        log.removeAllEntries()
        XCTAssertEqual(log.liveCursor, 3)
        XCTAssertFalse(log.observeLiveEvents(sources))
        let late = log.record(
            .accentAnswered(.noAccent), surface: .shared, at: date(-5), liveTokens: [1, 2, 3, 3]
        )
        XCTAssertEqual(late.sequence, lastSequence + 1)
        XCTAssertTrue(late.links.isEmpty)
        XCTAssertEqual(late.unlinkedSources, 3)
        log.record(.manualStarted(.idle), surface: .desktop, at: date(-6))
        XCTAssertFalse(log.observeLiveEvents(sources))
        XCTAssertEqual(log.entries.first?.unlinkedSources, 3)
        log.observeLiveEvents(sources + [live(4)])
        let fresh = try XCTUnwrap(log.entries.last)
        XCTAssertEqual(log.entries.filter { $0.stage == .observed }.map(\.sequence), [fresh.sequence])
        let next = log.record(
            .reactionStarted(.running), surface: .header, at: date(-7), liveTokens: [3, 4, 4]
        )
        XCTAssertEqual(next.links, [fresh.sequence], "Only the genuinely new observation is linked after Clear")
        XCTAssertEqual(next.unlinkedSources, 1)
    }

    func testRealWindowEvictionReportsMissingCountNotMadeUpEventsOrReasons() {
        var collectorWindow = PetLiveEventLog()
        collectorWindow.appendCompletions(69, now: date(0))
        var log = PetActivityLog()
        log.observeLiveEvents(collectorWindow.recent(now: date(0)))
        XCTAssertEqual(log.entries.count, 65)
        XCTAssertEqual(log.entries.first?.event, .observationGap(omitted: 5))
        XCTAssertEqual(log.entries.dropFirst().map(\.event), Array(repeating: .observed(.subagentCompleted), count: 64))
        XCTAssertEqual(log.liveCursor, 69)
        collectorWindow.prune(now: date(61))
        XCTAssertTrue(collectorWindow.recent(now: date(61)).isEmpty)
        XCTAssertFalse(log.observeLiveEvents(collectorWindow.recent(now: date(61))))
        collectorWindow.appendCompletions(1, now: date(61))
        log.observeLiveEvents(collectorWindow.recent(now: date(61)))
        XCTAssertEqual(log.entries.last?.event, .observed(.subagentCompleted))
        XCTAssertEqual(log.entries.filter { $0.stage == .notSampled }.count, 1)
        log.observeLiveEvents([live(1_000_000, at: 62)])
        XCTAssertEqual(log.entries.dropLast().last?.event, .observationGap(omitted: 9_999))
        XCTAssertFalse(log.entries.contains { $0.stage == .suppressed }, "A gap does not prove why activity was missed")
    }

    func testActualCollectorBackfillNoiseAndLiveSliceRouteToOneTruthfulChain() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: syntheticTimestamp))
        let secret = "SYNTHETIC_PRIVATE_PROMPT_CODE_NAME_PATH_ID"
        func record(_ type: String, _ offset: TimeInterval, child: Bool = false) -> [String: Any] {
            var object = event(type, [
                "prompt": secret, "content": secret, "name": secret, "path": "/synthetic/\(secret)",
                "toolCallId": secret
            ], timestamp: ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)))
            if child { object["agentId"] = secret }
            return object
        }
        let home = try SyntheticHome()
        let padding = event("synthetic.inert", ["padding": String(repeating: "x", count: 3_500)])
        let source = try home.events("session-a", [record("session.start", -1)]
            + Array(repeating: padding, count: 192) + [record("assistant.turn_start", 0)])
        let collector = home.collector(settings: .init(
            maxRecordBytes: MonitorSettings.recordBytesRange.lowerBound,
            maxBytesPerPass: MonitorSettings.bytesPerPassRange.lowerBound
        ))
        var log = PetActivityLog()
        var rhythm = PetVisualRhythm(reportsTransitions: true)
        func route(_ result: PassResult) {
            let snapshot = result.snapshot
            log.observeLiveEvents(snapshot.petActivity.liveEvents)
            rhythm.observe(
                .init(frame: snapshot.petActivity, generatedAt: snapshot.generatedAt,
                      backfillInProgress: snapshot.backfillInProgress),
                factualState: .running, statusIsHealth: false, completionReactions: true,
                canAnimate: true, now: snapshot.generatedAt
            )
            for report in rhythm.takeReports() {
                log.record(report.event, surface: .header, at: report.at, liveTokens: report.liveTokens)
            }
        }
        var caughtUp = false
        var passes = 0
        for offset in 0..<8 {
            let pass = collector.runPass(now: now.addingTimeInterval(Double(offset)))
            passes += 1
            route(pass)
            XCTAssertTrue(log.entries.isEmpty, "Historical/backfill slice \(offset) cannot fabricate activity")
            if pass.snapshot.sessions.first?.readState == .caughtUp { caughtUp = true; break }
        }
        XCTAssertGreaterThan(passes, 1)
        XCTAssertTrue(caughtUp)
        guard caughtUp else { return }
        try home.append(source, jsonLines([
            record("assistant.turn_end", 10), record("subagent.failed", 10, child: true),
            record("user.input_needed", 10), record("session.shutdown", 10),
            record("assistant.turn_start", -121)
        ]))
        route(collector.runPass(now: now.addingTimeInterval(10)))
        XCTAssertTrue(log.entries.isEmpty, "Root end, errors, unsupported input-needed and stale records are not categories")
        try home.append(source, jsonLines([
            record("session.resume", 63), record("assistant.turn_start", 64),
            record("subagent.started", 64, child: true), record("subagent.completed", 64, child: true)
        ]))
        let livePass = collector.runPass(now: now.addingTimeInterval(64))
        route(livePass)
        XCTAssertEqual(log.entries.map(\.event), [
            .observed(.sessionOpened), .observed(.workStarted), .observedSubagent(.other),
            .observed(.subagentCompleted), .reactionNotUsed(.waveReserved),
            .reactionNotUsed(.continuousActivity), .reactionNotUsed(.continuousActivity),
            .reactionQueued(.subagentCompleted, position: 1),
            .reactionStarted(.jumping)
        ])
        XCTAssertEqual(log.entries.suffix(2).map(\.links), [[4], [4]])
        XCTAssertEqual(rhythm.acknowledgment?.row, .jumping, "Applied is verified pet state, not a pixels claim")
        XCTAssertTrue(log.entries.suffix(2).allSatisfy { $0.unlinkedSources == 0 })
        let text = log.entries.map { $0.event.title + $0.event.detail }.joined()
        XCTAssertFalse(text.contains(secret))
        XCTAssertFalse(String(describing: log).contains(secret))
        XCTAssertEqual(Set(Mirror(reflecting: log.entries[0]).children.compactMap(\.label)),
                       ["sequence", "at", "surface", "event", "links", "unlinkedSources"])
        let saved = log.entries
        route(collector.runPass(now: now.addingTimeInterval(65)))
        XCTAssertEqual(log.entries, saved, "Unchanged/repeated source cannot replay a chain")
        log.removeAllEntries()
        route(collector.runPass(now: now.addingTimeInterval(80)))
        XCTAssertTrue(log.entries.isEmpty, "Clear preserves the source and surface cursors")
    }
}
