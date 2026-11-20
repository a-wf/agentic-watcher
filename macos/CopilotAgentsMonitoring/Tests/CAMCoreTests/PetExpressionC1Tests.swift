import Foundation
import XCTest
@testable import CAMCore

final class PetExpressionC1Tests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!

    private func live(_ kind: PetExpressionEvent, _ token: UInt64, at offset: TimeInterval) -> PetLiveEvent {
        .init(kind: kind, at: now.addingTimeInterval(offset), token: token)
    }

    private func snapshot(
        _ offset: TimeInterval, events: [PetLiveEvent] = [], paused: Bool = false,
        backfill: Bool = false, sessions: [PetSessionActivityMarks] = []
    ) -> PetExpressionSnapshot {
        .init(frame: .init(sessions: sessions, ingestionPaused: paused, liveEvents: events),
              generatedAt: now.addingTimeInterval(offset), backfillInProgress: backfill)
    }

    private func reply(_ text: String, done: Any = true) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["done": done, "response": text])
    }

    func testInitialPausedAndBackfillSnapshotsRebaselineWithoutReplayingAndPreserveTokenOrder() {
        var detector = PetTransitionDetector()
        let first = live(.workStarted, 1, at: 0)
        XCTAssertTrue(detector.observe(snapshot(0, events: [first]), completionReactions: true).isEmpty)
        let reversed = [live(.sessionOpened, 3, at: 1), first, live(.workAdded, 2, at: 1)]
        XCTAssertEqual(detector.observe(snapshot(1, events: reversed), completionReactions: true),
                       [.workAdded, .sessionOpened])
        XCTAssertEqual(PetTransitionDetector.mostSignificant([.sessionOpened, .workAdded]), .workAdded)
        let paused = live(.workStarted, 4, at: 2)
        XCTAssertTrue(detector.observe(snapshot(2, events: [paused], paused: true), completionReactions: true).isEmpty)
        XCTAssertTrue(detector.observe(snapshot(3, events: [paused]), completionReactions: true).isEmpty)
        let backfilled = live(.subagentCompleted, 5, at: 4)
        XCTAssertTrue(detector.observe(snapshot(4, events: [backfilled], backfill: true), completionReactions: true).isEmpty)
        XCTAssertTrue(detector.observe(snapshot(5, events: [backfilled]), completionReactions: true).isEmpty)
        XCTAssertEqual(detector.observe(snapshot(6, events: [live(.subagentActive, 6, at: 6)]), completionReactions: true),
                       [.subagentActive])
    }

    func testStaleFutureDuplicateAndOutOfOrderSnapshotsCannotProduceLaterReplay() {
        var detector = PetTransitionDetector()
        XCTAssertTrue(detector.observe(snapshot(0), completionReactions: true).isEmpty)
        let events = [
            live(.workAdded, 4, at: 40.001), live(.workStarted, 2, at: 9.999),
            live(.sessionOpened, 1, at: 10), live(.subagentActive, 3, at: 40)
        ]
        XCTAssertEqual(detector.observe(snapshot(40, events: events), completionReactions: true),
                       [.sessionOpened, .subagentActive], "Exactly 30 s is fresh; older and future events are not")
        XCTAssertTrue(detector.observe(snapshot(40, events: [live(.subagentCompleted, 99, at: 40)]),
                                       completionReactions: true).isEmpty)
        XCTAssertTrue(detector.observe(snapshot(39, events: [live(.subagentCompleted, 100, at: 39)]),
                                       completionReactions: true).isEmpty)
        XCTAssertTrue(detector.observe(snapshot(41, events: events), completionReactions: true).isEmpty,
                      "A future event filtered out above must not resurrect when its time arrives")
        XCTAssertEqual(detector.observe(snapshot(42, events: [live(.workStarted, 5, at: 42)]), completionReactions: true),
                       [.workStarted], "Older snapshots must not poison the token baseline")
    }

    func testRepeatedLiveCategoriesDoNotRequireAChangedFactualFrameAndCompletionFollowsPreference() {
        var detector = PetTransitionDetector()
        let marks = PetSessionActivityMarks(rootOpening: now.addingTimeInterval(-1), rootWork: now, latestEvent: now)
        XCTAssertTrue(detector.observe(snapshot(0, sessions: [marks]), completionReactions: false).isEmpty)
        XCTAssertEqual(detector.status, .working)
        XCTAssertEqual(detector.observe(snapshot(1, events: [live(.workStarted, 1, at: 1)], sessions: [marks]),
                                        completionReactions: false), [.workStarted])
        XCTAssertEqual(detector.observe(snapshot(2, events: [live(.workStarted, 2, at: 2)], sessions: [marks]),
                                        completionReactions: false), [.workStarted])
        let completed = live(.subagentCompleted, 3, at: 3)
        XCTAssertTrue(detector.observe(snapshot(3, events: [completed], sessions: [marks]),
                                       completionReactions: false).isEmpty)
        XCTAssertTrue(detector.observe(snapshot(4, events: [completed], sessions: [marks]),
                                       completionReactions: true).isEmpty, "Enabling completion must not replay it")
        XCTAssertEqual(detector.observe(snapshot(5, events: [live(.subagentCompleted, 4, at: 5)], sessions: [marks]),
                                        completionReactions: true), [.subagentCompleted])
        XCTAssertTrue(detector.observe(snapshot(601, sessions: [marks]), completionReactions: true).isEmpty)
        XCTAssertEqual(detector.status, .quiet, "Inactivity changes context only, never invents completion")
        XCTAssertTrue(detector.observe(snapshot(602, sessions: [.init(rootOpening: now.addingTimeInterval(602))]),
                                       completionReactions: true).isEmpty, "A factual change alone is not a live event")
        XCTAssertEqual(detector.status, .opened)
    }

    func testSignificanceAndAllowedExpressionTablesAreExact() {
        let priority: [PetExpressionEvent] = [.subagentCompleted, .workStarted, .workAdded, .subagentActive, .sessionOpened]
        let allowed: [[PetExpression]] = [
            [.none, .nod, .sparkle], [.none, .nod, .focus, .spark], [.none, .nod, .spark],
            [.none, .nod, .focus], [.none, .nod]
        ]
        for index in priority.indices {
            XCTAssertEqual(PetTransitionDetector.mostSignificant(Array(priority[index...].reversed())), priority[index])
            XCTAssertEqual(priority[index].allowedExpressions, allowed[index])
        }
        XCTAssertNil(PetTransitionDetector.mostSignificant([]))
    }

    func testTimelineKeepsBoundedOrderedCategoriesAndOnlyFixedCounterBuckets() {
        var timeline = PetExpressionTimeline()
        let sequence: [PetExpressionEvent] = [
            .workStarted, .workStarted, .workStarted, .workStarted,
            .subagentActive, .subagentActive, .subagentCompleted, .sessionOpened
        ]
        sequence.forEach { timeline.record($0, at: now) }
        XCTAssertEqual(timeline.sequence(now: now), sequence)
        let buckets = timeline.buckets(now: now)
        XCTAssertEqual(buckets.map(\.0), [.subagentCompleted, .workStarted, .subagentActive, .sessionOpened])
        XCTAssertEqual(buckets.map(\.1), ["1", "4+", "2-3", "1"])
        timeline.record(.workAdded, at: now.addingTimeInterval(1))
        XCTAssertEqual(timeline.count, PetExpressionTimeline.capacity)
        XCTAssertEqual(timeline.sequence(now: now.addingTimeInterval(1)), Array(sequence.dropFirst()) + [.workAdded])
        XCTAssertTrue(timeline.buckets(now: now.addingTimeInterval(1)).allSatisfy { ["1", "2-3", "4+"].contains($0.1) })
        XCTAssertEqual(timeline.sequence(now: now.addingTimeInterval(60)).count, 8)
        XCTAssertEqual(timeline.sequence(now: now.addingTimeInterval(60.001)), [.workAdded])
        XCTAssertTrue(timeline.sequence(now: now.addingTimeInterval(-1)).isEmpty)
        timeline.record(.sessionOpened, at: now.addingTimeInterval(62))
        XCTAssertEqual(timeline.count, 1)
        timeline.removeAll()
        XCTAssertEqual(timeline.count, 0)
    }

    func testPromptIsBoundedCategoryOnlyAndDistinguishesReversedEventOrder() throws {
        let order: [PetExpressionEvent] = [.workStarted, .subagentActive, .subagentCompleted]
        func make(_ sequence: [PetExpressionEvent]) throws -> String {
            var timeline = PetExpressionTimeline()
            sequence.forEach { timeline.record($0, at: now) }
            return try XCTUnwrap(PetExpressionPrompt.make(
                event: .subagentCompleted, status: .working,
                sequence: timeline.sequence(now: now), recent: timeline.buckets(now: now)
            ))
        }
        let forward = try make(order)
        let reverse = try make(order.reversed().map { $0 })
        XCTAssertNotEqual(forward, reverse)
        XCTAssertTrue(forward.contains("oldest first): work_started > subagent_active > subagent_completed"))
        XCTAssertTrue(reverse.contains("oldest first): subagent_completed > subagent_active > work_started"))
        for event in PetExpressionEvent.allCases {
            for status in [PetExpressionStatus.working, .opened, .quiet] {
                let prompt = try XCTUnwrap(PetExpressionPrompt.make(
                    event: event, status: status,
                    sequence: Array(repeating: .subagentCompleted, count: 32),
                    recent: PetExpressionEvent.allCases.map { ($0, "4+") }
                ))
                XCTAssertLessThanOrEqual(prompt.utf8.count, 1_024)
                let lines = prompt.components(separatedBy: "\n")
                XCTAssertEqual(lines.first { $0.hasPrefix("Event: ") }, "Event: \(event.rawValue)")
                XCTAssertEqual(lines.first { $0.hasPrefix("Status: ") }, "Status: \(status.rawValue)")
                XCTAssertEqual(lines.first { $0.hasPrefix("Allowed: ") },
                               "Allowed: \(event.allowedExpressions.map(\.rawValue).joined(separator: ", "))")
                let history = try XCTUnwrap(lines.first { $0.hasPrefix("Recent order") })
                XCTAssertEqual(history.components(separatedBy: " > ").count, PetExpressionTimeline.capacity)
                XCTAssertFalse(prompt.contains(syntheticTimestamp))
                XCTAssertFalse(prompt.contains("SYNTHETIC_CONTENT"))
                XCTAssertFalse(prompt.contains("agentId"))
            }
        }
        XCTAssertNil(PetExpressionPrompt.make(event: .workStarted, status: .working, sequence: [],
                                             recent: [(.workStarted, String(repeating: "x", count: 1_025))]))
    }

    func testCompletedReplyRequiresOneAllowlistedExpressionAndRejectsInvalidOrEventMismatchedText() throws {
        for event in PetExpressionEvent.allCases {
            for expression in PetExpression.allCases {
                let body = try reply("{\"expression\":\"\(expression.rawValue)\"}")
                XCTAssertEqual(PetExpressionResponse.expression(from: body, event: event),
                               event.allowedExpressions.contains(expression) ? expression : nil)
            }
        }
        let invalid = [
            try reply("{\"expression\":\"nod\"}", done: false),
            try reply("{\"expression\":\"nod\"}", done: 1),
            try reply("{\"expression\":\"nod\",\"explanation\":\"no words\"}"),
            try reply("{\"expression\":\"NOD\"}"), try reply("{\"expression\":1}"),
            try reply("[{\"expression\":\"nod\"}]"), try reply("nod"),
            try reply("```json\n{\"expression\":\"nod\"}\n```"),
            try reply(String(repeating: " ", count: 257) + "{\"expression\":\"nod\"}"),
            Data("{\"response\":\"{\\\"expression\\\":\\\"nod\\\"}\"}".utf8),
            Data([0xFF]), Data(repeating: 0x20, count: OllamaExpressionClient.maxResponseBytes + 1)
        ]
        for body in invalid {
            XCTAssertNil(PetExpressionResponse.expression(from: body, event: .workStarted))
        }
    }

    func testLiveObserverUsesOnlyAllowlistedFreshShapesAndOverflowFailsClosed() {
        func object(_ type: String, agent: Any? = nil, age: TimeInterval = 0) -> [String: Any] {
            var result = event(type, ["text": "SYNTHETIC_IGNORED"], timestamp:
                ISO8601DateFormatter().string(from: now.addingTimeInterval(-age)))
            if let agent { result["agentId"] = agent }
            return result
        }
        var observer = PetLiveActivityObserver()
        [
            object("session.start"), object("assistant.turn_start", age: 90),
            object("subagent.started", agent: "synthetic-child"),
            object("session.resume", agent: "child"), object("assistant.turn_end"),
            object("tool.execution_start", agent: NSNull()), object("tool.execution_start", age: 91),
            object("tool.execution_start", age: -121), object("unverified.work")
        ].forEach { observer.observe($0, now: now) }
        XCTAssertEqual(observer.signals, [.opening, .work(child: false), .work(child: true)])
        var log = PetLiveEventLog()
        log.apply(observer, sessionKey: "synthetic-session", now: now)
        XCTAssertEqual(log.events.map(\.kind), [.sessionOpened, .workStarted, .subagentActive])
        var overflow = PetLiveActivityObserver()
        for _ in 0...PetLiveActivityObserver.maxSignals { overflow.observe(object("session.start"), now: now) }
        XCTAssertTrue(overflow.overflowed)
        log.apply(overflow, sessionKey: "other-session", now: now)
        XCTAssertEqual(log.events.count, 3)
        for _ in 0..<20 { log.apply(observer, sessionKey: "synthetic-session", now: now) }
        XCTAssertEqual(log.events.count, PetLiveEventLog.maxEvents)
        XCTAssertTrue(zip(log.events, log.events.dropFirst()).allSatisfy { pair in pair.0.token < pair.1.token })
        log.prune(now: now.addingTimeInterval(61))
        XCTAssertTrue(log.events.isEmpty)
    }
}
