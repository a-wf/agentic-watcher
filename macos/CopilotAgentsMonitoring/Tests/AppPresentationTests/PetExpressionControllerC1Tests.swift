import Combine
import Foundation
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

// Headless: fake snapshots/availability, private temporary defaults, a
// manually advanced clock and cancellable manually released sleeps.
// No AppModel, GUI, collector service, actual logs or model/network service.
final class PetExpressionControllerC1Tests: XCTestCase {
    @MainActor
    func testDisabledDefaultStrictPreferenceAndOnlyExplicitProviderChoiceIsPersisted() async {
        let h = ExpressionControllerHarness(enabled: false)
        XCTAssertFalse(h.controller.isEnabled)
        XCTAssertNil(h.defaults.object(forKey: PresentationPreferences.petExpressionsKey))
        h.publish([.workStarted])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 0)
        h.controller.setProvider(.appleIntelligence)
        XCTAssertEqual(h.controller.provider, .appleIntelligence)
        XCTAssertEqual(h.defaults.string(forKey: PresentationPreferences.petExpressionProviderKey), "apple-intelligence")
        XCTAssertEqual(h.defaults.object(forKey: PresentationPreferences.petExpressionsKey) as? Bool, false)
        h.publish()
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 0, "Enabling takes a fresh baseline")
        h.controller.setProvider(.off)
        XCTAssertEqual(h.defaults.object(forKey: PresentationPreferences.petExpressionsKey) as? Bool, false)
        XCTAssertEqual(Set(h.defaults.persistentDomain(forName: h.suiteName)?.keys.map { $0 } ?? []),
                       [PresentationPreferences.petExpressionsKey, PresentationPreferences.petExpressionProviderKey])
        await h.finish()
        // Real defaults accept property-list values only. Absence is checked
        // above; attempting to persist NSNull is an invalid Foundation fixture.
        let invalid: [Any] = [1, 0, "true", ["enabled": true]]
        for value in invalid {
            let suite = "PetExpression-invalid-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.set(value, forKey: PresentationPreferences.petExpressionsKey)
            XCTAssertNotNil(defaults.object(forKey: PresentationPreferences.petExpressionsKey))
            XCTAssertFalse(PresentationPreferences.loadPetExpressions(defaults: defaults))
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @MainActor
    func testHiddenDraggingAndUnavailableStatusLaunchNothingAndRecoveryDoesNotReplay() async {
        for gate in 0..<3 {
            let h = ExpressionControllerHarness()
            h.publish()
            await drainExpressionTasks()
            h.block(gate)
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted, .subagentActive])
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.requestsStarted, 0, "gate=\(gate)")
            XCTAssertTrue(h.requests.calls.isEmpty)
            h.restore()
            h.advance(1)
            h.publish()
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.requestsStarted, 0, "Availability alone cannot replay an observed event")
            h.advance(1)
            h.publish([.workAdded])
            await drainExpressionTasks()
            XCTAssertEqual(h.requests.calls.map(\.event), [.workAdded])
            h.requests.reply(0, .spark)
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.overlay?.expression, .spark)
            await h.finish()
        }
    }

    @MainActor
    func testFakeClientNoneInvalidAndMismatchedRepliesKeepBaselineAndFactualFrameUnchanged() async {
        let transport = ControllerReplyTransport(bodies: [
            ControllerReplyTransport.reply("none"),
            Data("invalid synthetic reply".utf8),
            ControllerReplyTransport.reply("sparkle"), // Not allowed for work_started.
            ControllerReplyTransport.reply("focus")
        ])
        let client = OllamaExpressionClient(transport: .init { request, _ in await transport.send(request) })
        let h = ExpressionControllerHarness(requester: { event, prompt in
            await client.expression(for: event, prompt: prompt)
        })
        h.publish()
        await drainExpressionTasks()
        for index in 0..<4 {
            h.advance(index == 0 ? 1 : 11)
            h.publish([.workStarted])
            await drainExpressionTasks()
            if index < 3 { XCTAssertNil(h.controller.overlay) }
            else { XCTAssertEqual(h.controller.overlay?.expression, .focus) }
            XCTAssertEqual(h.controller.requestsStarted, index + 1)
            h.advance(0.1)
            h.publish()
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.requestsStarted, index + 1, "Bad/none results must not lose the consumed baseline")
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 4)
        XCTAssertTrue(requests.allSatisfy { $0.url == OllamaExpressionClient.endpoint })
        XCTAssertEqual(h.snapshots.first?.frame.sessions, h.snapshots.last?.frame.sessions,
                       "Meaningful live events work even when the factual activity marks never change")
        XCTAssertEqual(h.controller.timeline.sequence(now: h.clock), Array(repeating: .workStarted, count: 4))
        XCTAssertEqual(h.content.state, .idle, "The expression controller never replaces the factual animation row")
        XCTAssertEqual(h.content.expression, h.controller.overlay)
        await h.finish()
    }

    @MainActor
    func testCancelledRequestMustActuallyReturnBeforeReenabledGenerationStartsAnother() async {
        let h = ExpressionControllerHarness()
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        XCTAssertTrue(h.controller.hasRequestInFlight)
        h.controller.setProvider(.off)
        await drainExpressionTasks()
        XCTAssertTrue(h.controller.hasRequestInFlight, "Cancel is not completion of an uncooperative requester")
        XCTAssertEqual(h.controller.timeline.count, 0)
        h.advance(10)
        h.controller.setProvider(.appleIntelligence)
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workAdded])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 1)
        XCTAssertEqual(h.requests.active, 1)
        h.requests.reply(0, .focus) // Deliberately delivers a valid result despite cancellation.
        await drainExpressionTasks()
        XCTAssertNil(h.controller.overlay, "The previous generation cannot resurrect an accent")
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted, .workAdded])
        XCTAssertEqual(h.requests.maximumActive, 1)
        XCTAssertEqual(h.requests.cancelledAtReturn, [true])
        h.requests.reply(1, .spark)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .spark)
        XCTAssertEqual(h.controller.timeline.sequence(now: h.clock), [.workAdded])
        await h.finish()
    }

    @MainActor
    func testSupersedingWhileInFlightKeepsOnlyLatestCandidateInCollectorOrder() async {
        let h = ExpressionControllerHarness()
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.advance(8)
        h.publish([.sessionOpened])
        await drainExpressionTasks()
        h.advance(2)
        h.publish([.workAdded, .subagentActive])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 1)
        h.requests.reply(0, .focus)
        await drainExpressionTasks()
        XCTAssertNil(h.controller.overlay, "The old candidate is already stale")
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted, .workAdded], "Only the latest significant event drains")
        XCTAssertEqual(h.requests.maximumActive, 1)
        XCTAssertTrue(h.requests.calls.last?.prompt.contains(
            "oldest first): work_started > session_opened > work_added > subagent_active"
        ) ?? false)
        h.requests.reply(1, .spark)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .spark)
        await h.finish()
    }

    @MainActor
    func testCooldownDropsStalePendingWithoutRetryAndFreshLatestCanStartAtBoundary() async {
        let h = ExpressionControllerHarness()
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.requests.reply(0, PetExpression.none)
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.sessionOpened])
        await drainExpressionTasks()
        XCTAssertTrue(h.delays.hasWait(9))
        h.advance(1)
        h.publish([.subagentActive])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 1)
        h.advance(8)
        h.delays.wake(9)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 1, "Latest candidate aged past 6 s during cooldown is dropped")
        h.advance(1)
        h.publish([.workAdded])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 2)
        h.requests.reply(1, PetExpression.none)
        await drainExpressionTasks()
        h.advance(8)
        h.publish([.sessionOpened])
        await drainExpressionTasks()
        XCTAssertTrue(h.delays.hasWait(2))
        h.advance(1)
        h.publish([.subagentActive])
        await drainExpressionTasks()
        h.advance(1)
        h.delays.wake(2)
        await drainExpressionTasks()
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted, .workAdded, .subagentActive])
        XCTAssertEqual(h.requests.maximumActive, 1)
        h.requests.reply(2, .focus)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .focus)
        await h.finish()
    }

    @MainActor
    func testPauseBackfillAndCompletionPreferenceAdvanceBaselineWithoutRequests() async {
        let h = ExpressionControllerHarness()
        h.publish([.sessionOpened]) // The initial snapshot is baseline only.
        await drainExpressionTasks()
        h.advance(1)
        h.paused = true
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.advance(1)
        h.paused = false
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.backfill = true
        h.publish([.subagentActive])
        await drainExpressionTasks()
        h.advance(1)
        h.backfill = false
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.completions = false
        h.publish([.subagentCompleted])
        await drainExpressionTasks()
        h.advance(1)
        h.completions = true
        h.change()
        h.publish()
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 0)
        XCTAssertEqual(h.controller.timeline.count, 0)
        h.advance(1)
        h.publish([.subagentCompleted])
        await drainExpressionTasks()
        XCTAssertEqual(h.requests.calls.map(\.event), [.subagentCompleted])
        h.requests.reply(0, .sparkle)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .sparkle)
        await h.finish()
    }

    @MainActor
    func testLateResultsAndExistingAccentsAreDiscardedOnHideDragStaleDisableAndShutdown() async {
        for gate in 0..<5 {
            for replyBeforeBlocking in [false, true] {
                let h = ExpressionControllerHarness()
                h.publish()
                await drainExpressionTasks()
                h.advance(1)
                h.publish([.workStarted])
                await drainExpressionTasks()
                if replyBeforeBlocking {
                    h.requests.reply(0, .focus)
                    await drainExpressionTasks()
                    XCTAssertNotNil(h.controller.overlay)
                }
                h.block(gate)
                await drainExpressionTasks()
                XCTAssertNil(h.controller.overlay, "gate=\(gate)")
                XCTAssertNil(h.content.expression)
                if !replyBeforeBlocking {
                    XCTAssertTrue(h.controller.hasRequestInFlight)
                    h.requests.reply(0, .focus)
                    await drainExpressionTasks()
                    XCTAssertEqual(h.requests.cancelledAtReturn, [true])
                }
                h.restore()
                if gate == 3 { h.controller.setProvider(.appleIntelligence) }
                if gate == 4 {
                    h.controller.shutdown()
                    h.controller.setProvider(.appleIntelligence)
                    XCTAssertTrue(h.controller.isShutDown)
                    XCTAssertEqual(PresentationPreferences.loadPetExpressionProvider(defaults: h.defaults), .legacyOllama,
                                  "Shutdown preserves the saved choice")
                }
                h.advance(11)
                h.publish()
                h.delays.wakeAll()
                await drainExpressionTasks()
                XCTAssertNil(h.controller.overlay, "Late result/clear task/recovery cannot resurrect an accent")
                XCTAssertNil(h.content.expression)
                XCTAssertEqual(h.controller.requestsStarted, 1)
                await h.finish()
            }
        }
    }

    @MainActor
    func testApplyFreshnessBoundaryAndExplicitAccentExpiryWithoutTimerRequests() async {
        for age in [6.0, 6.001] {
            let h = ExpressionControllerHarness()
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted])
            await drainExpressionTasks()
            h.advance(age)
            h.requests.reply(0, .focus)
            await drainExpressionTasks()
            if age == 6 {
                XCTAssertEqual(h.controller.overlay?.expression, .focus)
                XCTAssertEqual(h.controller.overlay?.expiresAt, h.clock.addingTimeInterval(2.5))
                XCTAssertTrue(h.delays.hasWait(2.5))
                h.advance(2.5)
                h.delays.wake(2.5)
                await drainExpressionTasks()
                XCTAssertNil(h.controller.overlay)
                XCTAssertNil(h.content.expression)
            } else {
                XCTAssertNil(h.controller.overlay, "A result more than 6 s old is not shown")
            }
            h.advance(20)
            h.publish()
            h.delays.wakeAll()
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.requestsStarted, 1, "No timer/unchanged frame retries")
            await h.finish()
        }
    }

    @MainActor
    func testProviderSwitchCancelsAndJoinsOldRequestDropsPendingAndNeverReplays() async {
        let h = ExpressionControllerHarness()
        XCTAssertEqual(h.controller.provider, .legacyOllama)
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.sessionOpened]) // Pending work belonging to the old engine.
        await drainExpressionTasks()
        h.controller.setProvider(.appleIntelligence)
        XCTAssertEqual(h.controller.timeline.count, 0)
        h.publish([.subagentActive]) // Fresh baseline, not a request.
        await drainExpressionTasks()
        h.controller.setProvider(.integratedQwen)
        h.publish()
        await drainExpressionTasks()
        h.advance(10)
        h.publish([.workAdded])
        await drainExpressionTasks()
        XCTAssertTrue(h.controller.hasRequestInFlight)
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted])
        h.requests.reply(0, .focus)
        await drainExpressionTasks()
        XCTAssertNil(h.controller.overlay, "A cancelled engine's valid result is discarded")
        XCTAssertEqual(h.requests.cancelledAtReturn, [true])
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted, .workAdded])
        XCTAssertEqual(h.requests.maximumActive, 1, "Switching must join, not merely cancel")
        h.requests.reply(1, nil)
        await drainExpressionTasks()
        h.advance(20)
        h.publish()
        h.delays.wakeAll()
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 2, "A failed selected provider never retries or falls back")
        XCTAssertEqual(h.controller.timeline.sequence(now: h.clock), [.workAdded])
        await h.finish()
    }

    @MainActor
    func testSameProviderAndForbiddenLegacyChoiceAreNoOpsAndShutdownIsFinal() async {
        let h = ExpressionControllerHarness()
        h.controller.setProvider(.integratedQwen)
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        let saved = h.defaults.persistentDomain(forName: h.suiteName)! as NSDictionary
        h.controller.setProvider(.integratedQwen)
        h.controller.setProvider(.legacyOllama)
        XCTAssertEqual(h.controller.provider, .integratedQwen)
        XCTAssertEqual(h.defaults.persistentDomain(forName: h.suiteName)! as NSDictionary, saved)
        XCTAssertEqual(h.controller.timeline.count, 1)
        h.requests.reply(0, .focus)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .focus, "No-op choices must not cancel")
        h.controller.shutdown()
        h.controller.shutdown()
        h.controller.setProvider(.off)
        h.advance(20)
        h.publish([.workAdded])
        h.delays.wakeAll()
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.provider, .integratedQwen)
        XCTAssertEqual(h.defaults.persistentDomain(forName: h.suiteName)! as NSDictionary, saved)
        XCTAssertEqual(h.controller.requestsStarted, 1)
        XCTAssertNil(h.controller.overlay)
        await h.finish()
    }

    @MainActor
    func testUnavailableSelectedProvidersCannotStartOrFallbackWithoutEngineCenter() async {
        for provider in [PetExpressionProvider.appleIntelligence, .integratedQwen] {
            let h = ExpressionControllerHarness(enabled: false, injectRequester: false)
            h.controller.setProvider(provider)
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted])
            await drainExpressionTasks()
            h.change()
            h.advance(20)
            h.publish()
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.provider, provider)
            XCTAssertEqual(h.controller.requestsStarted, 0)
            XCTAssertFalse(h.controller.hasRequestInFlight)
            XCTAssertNil(h.controller.overlay)
            await h.finish()
        }
    }
}

@MainActor
private final class ExpressionControllerHarness {
    let suiteName = "PetExpression-controller-\(UUID().uuidString)"
    let defaults: UserDefaults
    let subject = PassthroughSubject<PetExpressionSnapshot, Never>()
    let changes = PassthroughSubject<Void, Never>()
    let requests = ControlledExpressionRequester()
    let delays = ManualExpressionDelays()
    let content = FloatingPetContent()
    var controller: PetExpressionController!
    private let origin = Date(timeIntervalSince1970: 1_794_312_000)
    var clock = Date(timeIntervalSince1970: 1_794_312_000)
    var visible = true
    var dragging = false
    var allowsAccent = true
    var completions = true
    var paused = false
    var backfill = false
    private var token: UInt64 = 0
    private var events: [PetLiveEvent] = []
    private(set) var snapshots: [PetExpressionSnapshot] = []

    init(enabled: Bool = true, requester external: PetExpressionRequester? = nil, injectRequester: Bool = true) {
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        if enabled { PresentationPreferences.savePetExpressions(true, defaults: defaults) }
        let requests = self.requests
        let delays = self.delays
        controller = PetExpressionController(
            inputs: .init(
                snapshots: subject.eraseToAnyPublisher(),
                completionReactions: { [weak self] in self?.completions ?? false },
                surfaceVisible: { [weak self] in self?.visible ?? false },
                dragging: { [weak self] in self?.dragging ?? true },
                statusAllowsAccent: { [weak self] _ in self?.allowsAccent ?? false },
                changes: changes.eraseToAnyPublisher()
            ),
            floatingContent: content,
            requester: injectRequester ? (external ?? { event, prompt in await requests.request(event, prompt) }) : nil,
            sleeper: { seconds in await delays.sleep(seconds) },
            defaults: defaults, now: { [weak self] in self?.clock ?? .distantPast }
        )
    }

    func advance(_ seconds: TimeInterval) { clock = clock.addingTimeInterval(seconds) }
    func change() { changes.send(()) }

    func publish(_ kinds: [PetExpressionEvent] = []) {
        for kind in kinds {
            token += 1
            events.append(.init(kind: kind, at: clock, token: token))
        }
        let snapshot = PetExpressionSnapshot(
            frame: .init(
                sessions: [.init(rootOpening: origin.addingTimeInterval(-1), rootWork: origin, latestEvent: origin)],
                ingestionPaused: paused, liveEvents: events
            ), generatedAt: clock, backfillInProgress: backfill
        )
        snapshots.append(snapshot)
        subject.send(snapshot)
    }

    func block(_ gate: Int) {
        switch gate {
        case 0: visible = false
        case 1: dragging = true
        case 2: allowsAccent = false
        case 3: controller.setProvider(.off)
        default: controller.shutdown()
        }
        change()
    }

    func restore() { visible = true; dragging = false; allowsAccent = true; change() }

    func finish() async {
        controller.shutdown()
        requests.replyAll()
        delays.wakeAll()
        await drainExpressionTasks()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

// Intentionally ignores cancellation until explicitly released: verifies that
// controller cancellation does not allow concurrent requesters/late accents.
@MainActor
private final class ControlledExpressionRequester {
    struct Call { let event: PetExpressionEvent; let prompt: String }
    private(set) var calls: [Call] = []
    private(set) var active = 0
    private(set) var maximumActive = 0
    private(set) var cancelledAtReturn: [Bool] = []
    private var continuations: [Int: CheckedContinuation<PetExpression?, Never>] = [:]

    func request(_ event: PetExpressionEvent, _ prompt: String) async -> PetExpression? {
        let index = calls.count
        calls.append(.init(event: event, prompt: prompt))
        active += 1
        maximumActive = max(maximumActive, active)
        let result: PetExpression? = await withCheckedContinuation { continuations[index] = $0 }
        active -= 1
        cancelledAtReturn.append(Task.isCancelled)
        return result
    }

    func reply(_ index: Int, _ expression: PetExpression?) {
        guard let continuation = continuations.removeValue(forKey: index) else {
            XCTFail("Expected held fake request \(index), observed \(calls.count) calls")
            return
        }
        continuation.resume(returning: expression)
    }

    func replyAll() {
        let held = Array(continuations.values)
        continuations.removeAll()
        held.forEach { $0.resume(returning: nil) }
    }
}

@MainActor
private final class ManualExpressionDelays {
    private struct Wait { let seconds: TimeInterval; let continuation: CheckedContinuation<Void, Never> }
    private var nextID = 0
    private var waits: [Int: Wait] = [:]

    func sleep(_ seconds: TimeInterval) async {
        let id = nextID
        nextID += 1
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(); return }
                waits[id] = Wait(seconds: seconds, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in self.resume(id) }
        }
    }

    func hasWait(_ seconds: TimeInterval) -> Bool {
        waits.values.contains { abs($0.seconds - seconds) < 0.000_001 }
    }

    func wake(_ seconds: TimeInterval) {
        let ids = waits.filter { abs($0.value.seconds - seconds) < 0.000_001 }.map(\.key)
        ids.forEach { resume($0) }
    }

    private func resume(_ id: Int) { waits.removeValue(forKey: id)?.continuation.resume() }
    func wakeAll() { Array(waits.keys).forEach { resume($0) } }
}

private actor ControllerReplyTransport {
    var bodies: [Data]
    private(set) var requests: [URLRequest] = []

    init(bodies: [Data]) { self.bodies = bodies }
    func send(_ request: URLRequest) -> Data {
        requests.append(request)
        return bodies.isEmpty ? Data() : bodies.removeFirst()
    }

    nonisolated static func reply(_ expression: String) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "done": true, "model": OllamaExpressionClient.model,
            "response": "{\"expression\":\"\(expression)\"}"
        ])
    }
}

// Drain queued Combine/MainActor work, not time. All policy time and sleeps
// are controlled by the harness; barriers do not advance its clock.
@MainActor
private func drainExpressionTasks() async {
    for _ in 0..<16 {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        await Task.yield()
    }
}
