import Foundation
import XCTest
@testable import CAMCore

// Lot 2 only. Synthetic records; no collector rooted in the user's home,
// rendered pet, inferred statuses, or changes to the motion test batch.
final class PetReactionC1Tests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!

    private func record(
        _ type: String, data: [String: Any] = [:], agent: Any? = nil,
        at offset: TimeInterval? = 0
    ) -> [String: Any] {
        var result = event(type, data, timestamp: offset.map {
            ISO8601DateFormatter().string(from: now.addingTimeInterval($0))
        })
        if let agent { result["agentId"] = agent }
        return result
    }

    private func completion(agent: String = "synthetic-agent", at offset: TimeInterval = 0) -> [String: Any] {
        record("subagent.completed", data: ["toolCallId": "synthetic-call"], agent: agent, at: offset)
    }

    private func notification(
        agent: Any = "synthetic-agent", kind: String = "agent_completed", at offset: TimeInterval = 0
    ) -> [String: Any] {
        record("system.notification", data: [
            "kind": ["type": kind, "agentId": agent],
            "prompt": "SYNTHETIC_IGNORED_NOTIFICATION_CONTENT"
        ], at: offset)
    }

    private func observer(_ records: [[String: Any]], session: String = "session-a") -> PetReactionObserver {
        var result = PetReactionObserver()
        for object in records { result.observe(object, sessionKey: session, now: now) }
        return result
    }

    private func frame(
        at: Date? = nil, sessions: [PetSessionActivityMarks] = [], paused: Bool = false
    ) -> PetActivityFrame {
        PetActivityFrame(sessions: sessions, ingestionPaused: paused, reactions: [
            PetReaction(kind: .subagentCompleted, at: at ?? now, token: 1)
        ])
    }

    func testAgentAttributedCompletionRequiresBothBoundedIdentifiersAndAValidTimestamp() {
        let valid = observer([completion()])
        guard case let .completion(agent, at, source)? = valid.signals.first else {
            return XCTFail("A valid agent-attributed completion must be observed")
        }
        XCTAssertEqual(valid.signals.count, 1)
        XCTAssertEqual(agent, SessionEventAdapter.agentDigest(sessionKey: "session-a", agentId: "synthetic-agent"))
        XCTAssertNotEqual(agent, "synthetic-agent")
        XCTAssertEqual(at, now)
        XCTAssertEqual(source, .subagentCompleted)

        let invalidIDs: [Any] = [NSNull(), 1, true, "", ["id": "agent"], ["agent"], String(repeating: "x", count: 257)]
        var rejected = [
            record("subagent.completed", data: ["toolCallId": "call"]),
            record("subagent.completed", agent: "agent"),
            record("subagent.completed", data: ["toolCallID": "wrong-key"], agent: "agent"),
            record("subagent.completed", data: ["toolCallId": "call"], agent: "agent", at: nil),
            completion(at: PetActivityObserver.maxFutureSkew + 1)
        ]
        for invalid in invalidIDs {
            rejected.append(record("subagent.completed", data: ["toolCallId": "call"], agent: invalid))
            rejected.append(record("subagent.completed", data: ["toolCallId": invalid], agent: "agent"))
        }
        var badDate = completion(); badDate["timestamp"] = "not-an-iso-date"
        var badData = completion(); badData["data"] = ["not-a-dictionary"]
        rejected += [badDate, badData]
        XCTAssertTrue(observer(rejected).signals.isEmpty)

        var log = PetReactionLog()
        log.apply(valid, live: true, now: now, isScoped: { _ in false })
        XCTAssertEqual(log.reactions, [.init(kind: .subagentCompleted, at: now, token: 1)],
                       "An explicit agent/call completion does not require a prior start")
    }

    func testNestedCompletedNotificationRequiresScopeAndRejectsMalformedAttributionOrIdle() {
        let completed = observer([notification()])
        XCTAssertEqual(completed.signals.count, 1, "The verified notification envelope can be root-authored")
        var unlinked = PetReactionLog()
        unlinked.apply(completed, live: true, now: now, isScoped: { _ in false })
        XCTAssertTrue(unlinked.reactions.isEmpty)
        XCTAssertEqual(unlinked.dedupCount, 0, "An unlinked notification must not poison later linked evidence")
        unlinked.apply(completed, live: true, now: now, isScoped: { _ in true })
        XCTAssertEqual(unlinked.reactions.count, 1)

        var malformedAttribution = notification()
        malformedAttribution["agentId"] = NSNull()
        let rejected = [
            malformedAttribution,
            notification(agent: NSNull()),
            notification(agent: ""),
            notification(kind: "agent_idle"),
            notification(kind: "subagent.completed"),
            record("system.notification", data: ["kind": "agent_completed", "agentId": "agent"]),
            record("system.notification", data: ["type": "agent_completed", "agentId": "agent"]),
            record("agent_completed", agent: "agent"),
            record("subagent.failed", data: ["toolCallId": "call"], agent: "agent"),
            record("session.shutdown"), record("assistant.turn_end")
        ]
        XCTAssertTrue(observer(rejected).signals.isEmpty)
    }

    func testSessionAndAgentIdentitiesAreIsolatedWithoutExposingThemInReactions() {
        let sameAgentA = observer([completion()], session: "session-a")
        let sameAgentB = observer([completion()], session: "session-b")
        let otherAgentA = observer([completion(agent: "other-agent")], session: "session-a")
        var log = PetReactionLog()
        for slice in [sameAgentA, sameAgentB, otherAgentA, sameAgentA] {
            log.apply(slice, live: true, now: now, isScoped: { _ in true })
        }
        XCTAssertEqual(log.dedupCount, 3)
        XCTAssertEqual(log.reactions.map(\.token), [1, 2, 3])
        XCTAssertTrue(log.reactions.allSatisfy { $0.kind == .subagentCompleted && $0.at == now })
        XCTAssertEqual(Set(Mirror(reflecting: log.reactions[0]).children.compactMap(\.label)), ["kind", "at", "token"])
    }

    func testMixedLifecycleAndNotificationCompletionDeduplicatesInEitherOrderAcrossSlices() {
        for notificationFirst in [false, true] {
            for oneSlice in [false, true] {
                var log = PetReactionLog()
                let records = notificationFirst ? [notification(), completion()] : [completion(), notification()]
                if oneSlice {
                    log.apply(observer(records), live: true, now: now, isScoped: { _ in true })
                } else {
                    for object in records {
                        log.apply(observer([object]), live: true, now: now, isScoped: { _ in true })
                    }
                }
                log.apply(observer(records.reversed().map { $0 }), live: true, now: now, isScoped: { _ in true })
                XCTAssertEqual(log.reactions.map(\.token), [1], "notificationFirst=\(notificationFirst), oneSlice=\(oneSlice)")
                XCTAssertEqual(log.dedupCount, 1)
            }
        }
    }

    func testOnlyStrictlyNewerWriteAgentRearmsAndObjectOrJSONStringArgumentsAgree() throws {
        for jsonArguments in [false, true] {
            var log = PetReactionLog()
            log.apply(observer([completion()]), live: true, now: now, isScoped: { _ in true })
            func resume(_ tool: String, at offset: TimeInterval) throws -> [String: Any] {
                let arguments = ["agent_id": "synthetic-agent", "message": "SYNTHETIC_IGNORED_MESSAGE"]
                let value: Any = jsonArguments
                    ? String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
                    : arguments
                return record("tool.execution_start", data: ["toolName": tool, "arguments": value], at: offset)
            }
            let rejectedRearms = [
                try resume("write_agent", at: -1), try resume("write_agent", at: 0),
                try resume("read_agent", at: 1),
                record("tool.execution_start", data: ["toolName": "write_agent", "arguments": ["agent_id": NSNull()]], at: 1),
                record("tool.execution_start", data: ["toolName": "write_agent", "arguments": "not-json"], at: 1),
                completion(at: 2)
            ]
            log.apply(observer(rejectedRearms), live: true, now: now, isScoped: { _ in true })
            XCTAssertEqual(log.reactions.count, 1)
            log.apply(observer([try resume("write_agent", at: 3), completion(at: 0), notification(at: 4), completion(at: 4)]),
                      live: true, now: now, isScoped: { _ in true })
            XCTAssertEqual(log.reactions.map(\.token), [1, 2], "jsonArguments=\(jsonArguments)")
            log.apply(observer([notification(at: 5)]), live: true, now: now, isScoped: { _ in true })
            XCTAssertEqual(log.reactions.count, 2, "A newer completion alone is not a resume")
        }
    }

    func testHistoricalAndStaleCompletionsNeverReactAndHistoryStillDeduplicates() {
        var log = PetReactionLog()
        let historic = observer([completion()])
        log.apply(historic, live: false, now: now, isScoped: { _ in true })
        XCTAssertTrue(log.reactions.isEmpty)
        XCTAssertEqual(log.dedupCount, 1)
        log.apply(observer([notification()]), live: true, now: now, isScoped: { _ in true })
        XCTAssertTrue(log.reactions.isEmpty, "A live duplicate must not turn a first-read completion into a reaction")
        log.apply(observer([
            completion(agent: "age-90", at: -PetReactionLog.maxRecordAge),
            completion(agent: "age-91", at: -PetReactionLog.maxRecordAge - 1)
        ]), live: true, now: now, isScoped: { _ in true })
        XCTAssertEqual(log.reactions.count, 1)
        XCTAssertEqual(log.reactions.first?.at, now, "Display age starts at committed detection, not record time")
    }

    func testSignalOverflowFailsClosedAndReactionDedupRetentionStayBounded() {
        let overflow = observer((0...PetReactionObserver.maxSignals).map { completion(agent: "overflow-\($0)") })
        XCTAssertTrue(overflow.overflowed)
        XCTAssertEqual(overflow.signals.count, PetReactionObserver.maxSignals)
        var log = PetReactionLog()
        log.apply(overflow, live: true, now: now, isScoped: { _ in true })
        XCTAssertTrue(log.reactions.isEmpty)
        XCTAssertEqual(log.dedupCount, 0)
        for batch in 0..<3 {
            let signals = observer((0..<PetReactionObserver.maxSignals).map { completion(agent: "batch-\(batch)-\($0)") })
            log.apply(signals, live: true, now: now, isScoped: { _ in true })
        }
        XCTAssertEqual(log.reactions.count, PetReactionLog.maxReactions)
        XCTAssertEqual(log.dedupCount, PetReactionLog.dedupCapacity)
        XCTAssertEqual(log.reactions.map(\.token), Array(UInt64(761)...UInt64(768)))
        XCTAssertEqual(log.recent(now: now.addingTimeInterval(PetReactionLog.retention)).count, PetReactionLog.maxReactions)
        XCTAssertTrue(log.recent(now: now.addingTimeInterval(PetReactionLog.retention + 1)).isEmpty)
        log.prune(now: now.addingTimeInterval(PetReactionLog.dedupLifetime + 1))
        XCTAssertTrue(log.reactions.isEmpty)
        XCTAssertEqual(log.dedupCount, 0)
        log.apply(observer([completion(agent: "after-prune")]), live: true, now: now, isScoped: { _ in true })
        log.removeAll()
        XCTAssertTrue(log.reactions.isEmpty)
        XCTAssertEqual(log.dedupCount, 0)
    }

    func testCompletionRecordsNeverChangeRootActivityOrInventTurnEnds() {
        var activity = PetActivityObserver()
        activity.observe(record("session.start", at: -3), now: now)
        activity.observe(record("assistant.turn_start", at: -2), now: now)
        let working = activity.marks
        for object in [completion(), notification(), notification(kind: "agent_idle"), record("subagent.failed", agent: "agent")] {
            activity.observe(object, now: now)
        }
        XCTAssertEqual(activity.marks, working)
        XCTAssertEqual(activity.marks.state(now: now), .working)
        XCTAssertNil(activity.marks.rootTurnEnd)
        activity.observe(record("session.shutdown", at: -1), now: now)
        let closed = activity.marks
        activity.observe(completion(), now: now)
        activity.observe(notification(), now: now)
        XCTAssertEqual(activity.marks, closed)
        XCTAssertEqual(activity.marks.state(now: now), .closed)
    }

    func testResolverOptInDefaultsOffAndJumpingHasExactLifetimeAndNoFutureReaction() {
        func resolve(_ frame: PetActivityFrame, optIn: Bool = true) -> PetActivityPresentation {
            PetActivityResolver.resolve(frame: frame, generatedAt: now, pollIntervalSeconds: 10, now: now,
                                        acknowledgesCompletions: optIn)
        }
        let recent = frame()
        let defaultResult = PetActivityResolver.resolve(frame: recent, generatedAt: now, pollIntervalSeconds: 10, now: now)
        XCTAssertEqual(defaultResult.state, .idle)
        XCTAssertFalse(defaultResult.detail.contains("reported completion"))
        XCTAssertEqual(resolve(recent, optIn: false).state, .idle)
        XCTAssertEqual(resolve(recent).state, .jumping)
        XCTAssertEqual(resolve(frame(at: now.addingTimeInterval(-PetReaction.displayLifetime))).state, .jumping)
        XCTAssertEqual(resolve(frame(at: now.addingTimeInterval(-PetReaction.displayLifetime - 0.001))).state, .idle)
        XCTAssertEqual(resolve(frame(at: now.addingTimeInterval(0.001))).state, .idle)
        XCTAssertEqual(resolve(.empty).state, .idle, "History suppression supplies no reaction, even when opted in")
        let simultaneous = PetActivityFrame(sessions: [], ingestionPaused: false, reactions: [
            .init(kind: .subagentCompleted, at: now, token: 2),
            .init(kind: .subagentCompleted, at: now.addingTimeInterval(-1), token: 9),
            .init(kind: .subagentCompleted, at: now, token: 3)
        ])
        XCTAssertEqual(simultaneous.acknowledgedReaction(now: now)?.token, 3)
    }

    func testResolverStartupPausedStaleAndWorkingAllTakePrecedenceOverJumping() {
        func resolve(_ frame: PetActivityFrame?, generatedAt: Date?) -> PetActivityPresentation {
            PetActivityResolver.resolve(frame: frame, generatedAt: generatedAt, pollIntervalSeconds: 10, now: now,
                                        acknowledgesCompletions: true)
        }
        XCTAssertEqual(resolve(nil, generatedAt: now).headline, "Watcher starting")
        XCTAssertEqual(resolve(frame(), generatedAt: nil).headline, "Watcher starting")
        XCTAssertEqual(resolve(frame(paused: true), generatedAt: now.addingTimeInterval(-1_000)).headline, "Collector paused")
        XCTAssertEqual(resolve(frame(), generatedAt: now.addingTimeInterval(-121)).headline, "Watcher data stale")
        XCTAssertEqual(resolve(frame(), generatedAt: now.addingTimeInterval(-120)).state, .jumping)
        let working = frame(sessions: [.init(rootWork: now, latestEvent: now)])
        let presentation = resolve(working, generatedAt: now)
        XCTAssertEqual(presentation.state, .running)
        XCTAssertTrue(presentation.detail.contains("work continues"))
        XCTAssertEqual(working.summary(now: now).count(.working), 1)
        XCTAssertEqual(working.summary(now: now).count(.idle), 0)
        let optedOut = PetActivityResolver.resolve(frame: working, generatedAt: now, pollIntervalSeconds: 10, now: now)
        XCTAssertEqual(optedOut.state, .running)
        XCTAssertFalse(optedOut.detail.contains("reported completion"))
    }
}
