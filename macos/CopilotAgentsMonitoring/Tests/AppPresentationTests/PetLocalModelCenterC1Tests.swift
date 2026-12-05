import CryptoKit
import Combine
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

// Fake availability/runtime opens and tiny local bytes only. Engine-path
// checks cancel while fake open is held, or return unavailable before load.
final class PetLocalModelCenterC1Tests: XCTestCase {
    @MainActor
    func testRealControllerQwenPathJoinsCancelledFakeOpenAfterSwitchOffWithoutModelWorkOrReplay() async throws {
        try XCTSkipUnless(QwenExpressionEngine.energyAllows, "Energy gate currently prevents synthetic Qwen requests")
        let entered = expectation(description: "fake runtime open entered")
        let gate = DispatchSemaphore(value: 0)
        let rig = try await LocalControllerEngineRig(runtimeOpen: {
            guard !Thread.isMainThread else {
                XCTFail("Runtime open must not block the main thread")
                return .unavailable("Synthetic main-thread guard")
            }
            entered.fulfill()
            guard gate.wait(timeout: .now() + 5) == .success else {
                XCTFail("Bounded fake runtime open was not released")
                return .unavailable("Synthetic open timed out")
            }
            // No runtime was opened. The cancelled token must stop the real
            // engine before it asks the store for a model or attempts a load.
            return .ready
        })
        defer {
            rig.controller.setProvider(.off)
            gate.signal()
            rig.finish()
        }
        try await rig.waitUntil { rig.center.qwenReady }
        XCTAssertFalse(rig.center.qwenLoaded)
        XCTAssertEqual(rig.probes.counts.open, 0, "Selection and activation do not open the runtime")
        await rig.publish() // Baseline.
        try XCTSkipUnless(QwenExpressionEngine.energyAllows, "Energy gate changed before synthetic request")
        await rig.publish(.workStarted)
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(rig.controller.requestsStarted, 1)
        XCTAssertTrue(rig.controller.hasRequestInFlight)
        await rig.publish(.workAdded) // Pending work must be discarded by Off.
        rig.controller.setProvider(.off)
        XCTAssertFalse(rig.controller.isEnabled)
        XCTAssertTrue(rig.controller.hasRequestInFlight, "Cancel is not completion of the blocked open")
        XCTAssertEqual(rig.controller.timeline.count, 0)
        XCTAssertNil(rig.controller.overlay)
        gate.signal()
        try await rig.waitUntil { !rig.controller.hasRequestInFlight }
        XCTAssertFalse(rig.center.qwenLoaded)
        XCTAssertFalse(rig.center.qwenLoadFailed)
        XCTAssertNil(rig.center.qwenMessage)
        XCTAssertNil(rig.content.expression)
        await rig.publish(.subagentActive, after: 11)
        rig.controller.setProvider(.integratedQwen)
        await rig.publish() // Rejoin takes a baseline, not old pending work.
        XCTAssertEqual(rig.controller.requestsStarted, 1)
        XCTAssertEqual(rig.probes.counts.open, 1)
        XCTAssertEqual(rig.probes.counts.fetch, 1, "Only the explicit synthetic install fetched")
        XCTAssertEqual(rig.probes.counts.apple, 0)
        XCTAssertEqual(LocalEngineNoNetwork.requestsStarted, 0)
        XCTAssertNil(rig.controller.overlay)
    }

    @MainActor
    func testRealControllerQwenRuntimeUnavailableFailsClosedWithoutAnotherRequestOrFallback() async throws {
        try XCTSkipUnless(QwenExpressionEngine.energyAllows, "Energy gate currently prevents synthetic Qwen requests")
        let failure = "Synthetic unavailable runtime"
        let rig = try await LocalControllerEngineRig(runtimeOpen: {
            XCTAssertFalse(Thread.isMainThread)
            return .unavailable(failure)
        })
        defer { rig.finish() }
        try await rig.waitUntil { rig.center.qwenReady }
        await rig.publish()
        try XCTSkipUnless(QwenExpressionEngine.energyAllows, "Energy gate changed before synthetic request")
        await rig.publish(.workStarted)
        try await rig.waitUntil {
            rig.center.runtime == .unavailable(failure) && !rig.controller.hasRequestInFlight
        }
        XCTAssertEqual(rig.controller.requestsStarted, 1)
        XCTAssertFalse(rig.center.qwenReady)
        XCTAssertNil(rig.center.requester(for: .integratedQwen))
        XCTAssertNil(rig.center.choiceRequester(for: .integratedQwen))
        XCTAssertFalse(rig.center.qwenLoaded)
        XCTAssertFalse(rig.center.qwenLoadFailed, "Runtime failure is not a model-load failure")
        XCTAssertNil(rig.controller.overlay)
        await rig.publish(.workAdded, after: 11)
        rig.controller.setProvider(.off)
        rig.controller.setProvider(.integratedQwen)
        await rig.publish()
        await rig.publish(.subagentActive, after: 11)
        XCTAssertEqual(rig.controller.requestsStarted, 1, "An unavailable runtime never retries or substitutes an engine")
        XCTAssertEqual(rig.probes.counts.open, 1)
        XCTAssertEqual(rig.probes.counts.check, 1)
        XCTAssertEqual(rig.probes.counts.fetch, 1)
        XCTAssertEqual(rig.probes.counts.apple, 0)
        XCTAssertEqual(LocalEngineNoNetwork.requestsStarted, 0)
        XCTAssertNil(rig.content.expression)
    }

    @MainActor
    func testOffAndLegacyDoNotCheckDownloadOpenActivateOrPersistOnStartup() async {
        let suite = "PetLocalModels-off-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let probes = LocalModelProbes()
        let center = PetLocalModelCenter(
            store: .init(location: .inMemory, transport: .init { _, _, _, _ in
                XCTFail("No explicit download")
                throw QwenModelError.unavailable
            }), defaults: defaults,
            appleAvailability: { XCTFail("Off and legacy do not read Apple's model"); return .available },
            runtimeCheck: { probes.check(); return .ready },
            runtimeOpen: { probes.open(); return .ready }
        )
        center.activate(provider: .off)
        center.activate(provider: .legacyOllama)
        center.download()
        center.setQwenActivated(true)
        XCTAssertNil(center.requester(for: .off))
        XCTAssertNil(center.requester(for: .legacyOllama))
        XCTAssertNil(center.choiceRequester(for: .off))
        XCTAssertNil(center.choiceRequester(for: .legacyOllama))
        XCTAssertFalse(center.qwenActivated)
        XCTAssertFalse(center.qwenLoaded)
        XCTAssertEqual(center.runtime, .unchecked)
        XCTAssertEqual(center.qwenPhase, .checking)
        XCTAssertNil(defaults.persistentDomain(forName: suite))
        XCTAssertEqual(probes.counts.check, 0)
        XCTAssertEqual(probes.counts.open, 0)
        center.shutdown()
        for provider in PetExpressionProvider.allCases {
            XCTAssertNil(center.requester(for: provider))
            XCTAssertNil(center.choiceRequester(for: provider))
        }
    }

    @MainActor
    func testAppleAvailabilityIsReReadAtRequestGateAndCannotFallbackToQwenOrLegacy() {
        let suite = "PetLocalModels-apple-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var availability = AppleIntelligenceAvailability.unavailable
        var reads = 0
        let center = PetLocalModelCenter(
            store: .init(location: .inMemory), defaults: defaults,
            appleAvailability: { reads += 1; return availability },
            runtimeCheck: { XCTFail("Apple choice must not check Qwen"); return .ready },
            runtimeOpen: { XCTFail("No native engine may open"); return .ready }
        )
        defer { center.shutdown() }
        center.activate(provider: .appleIntelligence)
        for state in [AppleIntelligenceAvailability.unsupportedOS, .notInThisBuild, .deviceNotEligible,
                      .appleIntelligenceNotEnabled, .modelNotReady, .unavailable, .available] {
            availability = state
            XCTAssertEqual(center.requester(for: .appleIntelligence) != nil, state == .available)
            XCTAssertEqual(center.choiceRequester(for: .appleIntelligence) != nil, state == .available)
            XCTAssertEqual(center.apple, state)
            XCTAssertNil(center.requester(for: .integratedQwen))
            XCTAssertNil(center.requester(for: .legacyOllama))
            XCTAssertNil(center.choiceRequester(for: .integratedQwen))
            XCTAssertNil(center.choiceRequester(for: .legacyOllama))
            XCTAssertNil(center.choiceRequester(for: .off))
        }
        XCTAssertEqual(reads, 15, "Activation once, then the same availability gate for both requester forms")
        center.shutdown()
        availability = .unavailable
        center.refresh()
        center.activate(provider: .appleIntelligence)
        XCTAssertNil(center.requester(for: .appleIntelligence))
        for provider in PetExpressionProvider.allCases {
            XCTAssertNil(center.choiceRequester(for: provider))
        }
        XCTAssertEqual(reads, 15, "Shutdown prevents even availability reads")
    }

    @MainActor
    func testQwenDownloadAndActivationAreSeparateExplicitActionsAndNeitherLoadsRuntime() async throws {
        let suite = "PetLocalModels-qwen-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PetLocalModels-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let bytes = Data([0x47, 0x47, 0x55, 0x46, 3, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0,
                          1, 0, 0, 0, 0, 0, 0, 0]) + Data(repeating: 42, count: 40)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let artifact = QwenModelArtifact(fileName: "synthetic.gguf", byteCount: 64, sha256: digest)
        let probes = LocalModelProbes()
        let store = QwenModelStore(location: .directory(root), artifact: artifact, transport: .init { fd, _, _, _ in
            probes.fetch()
            let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            guard count == bytes.count else { throw QwenModelError.storageFailed }
            return digest
        }, reserveBytes: 0)
        let center = PetLocalModelCenter(
            store: store, defaults: defaults, appleAvailability: { .unavailable },
            runtimeCheck: { probes.check(); return .ready },
            runtimeOpen: { probes.open(); return .unavailable("Synthetic runtime: never opened") }
        )
        defer { center.shutdown() }
        center.activate(provider: .integratedQwen)
        try await waitForLocalState { center.runtime == .ready && center.qwenPhase == .notInstalled }
        center.setQwenActivated(true)
        XCTAssertFalse(center.qwenActivated, "Activation requires installation")
        XCTAssertFalse(center.qwenReady)
        XCTAssertNil(center.requester(for: .integratedQwen))
        XCTAssertNil(center.choiceRequester(for: .integratedQwen))
        XCTAssertEqual(probes.counts.fetch, 0)
        XCTAssertEqual(probes.counts.open, 0)
        center.download() // Represents the caller's explicit consent action, not UI consent validation.
        center.download() // Duplicate action while busy is ignored.
        try await waitForLocalState { center.qwenPhase == .installed }
        XCTAssertEqual(probes.counts.fetch, 1)
        XCTAssertFalse(center.qwenReady, "Downloading alone is not lazy-load consent")
        XCTAssertFalse(center.qwenLoaded)
        XCTAssertNil(center.requester(for: .integratedQwen))
        XCTAssertNil(center.choiceRequester(for: .integratedQwen), "Installation without activation is not consent")
        center.setQwenActivated(true)
        XCTAssertTrue(center.qwenReady)
        XCTAssertEqual(center.choiceRequester(for: .integratedQwen) != nil,
                       center.requester(for: .integratedQwen) != nil,
                       "Both forms include the same current energy gate, without running inference")
        XCTAssertTrue(PresentationPreferences.loadPetQwenActivation(defaults: defaults))
        XCTAssertEqual(probes.counts.open, 0, "Even activation never opens or loads until a new eligible event")
        center.activate(provider: .off)
        XCTAssertEqual(probes.counts.open, 0)
        center.remove()
        try await waitForLocalState { center.qwenPhase == .notInstalled }
        XCTAssertFalse(center.qwenActivated)
        XCTAssertFalse(PresentationPreferences.loadPetQwenActivation(defaults: defaults))
        XCTAssertNil(store.loadablePath())
        XCTAssertNil(center.requester(for: .integratedQwen))
        XCTAssertNil(center.choiceRequester(for: .integratedQwen))
        center.shutdown()
        let saved = defaults.persistentDomain(forName: suite)! as NSDictionary
        center.download()
        center.verify()
        center.remove()
        center.setQwenActivated(true)
        center.refresh()
        XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, saved)
        XCTAssertEqual(probes.counts.fetch, 1)
        XCTAssertEqual(probes.counts.open, 0)
    }

    @MainActor
    func testQwenVerificationBlocksAccentsAndPresentsChecksumFailureWithoutOpeningRuntime() async throws {
        let rig = try await LocalControllerEngineRig(runtimeOpen: {
            XCTFail("State presentation and verification must not open the runtime")
            return .unavailable("Unexpected synthetic open")
        })
        defer { rig.finish() }
        let language = InterfaceLanguage.shared
        let previous = language.language
        let previousLookup = Localization.language
        defer { language.apply(previous); Localization.language = previousLookup }
        func copy(_ value: Any, depth: Int = 26) -> [String] {
            guard depth > 0 else { return [] }
            return Mirror(reflecting: value).children.flatMap { child in
                if let string = child.value as? String { return [string] }
                return copy(child.value, depth: depth - 1)
            }
        }
        let view = PetExpressionSettingsView(expressions: rig.controller, localModels: rig.center)
        try await rig.waitUntil { rig.center.qwenReady }
        language.apply(.english)
        rig.center.setQwenActivated(false)
        XCTAssertFalse(rig.center.qwenReady)
        rig.center.setQwenActivated(true)
        XCTAssertTrue(rig.center.qwenReady)
        XCTAssertFalse(rig.center.qwenLoaded)
        let file = try XCTUnwrap(rig.store.loadablePath())
        var changed = try Data(contentsOf: URL(fileURLWithPath: file))
        changed[changed.count - 1] ^= 1 // Keep the size and header, fail only the pinned digest.
        try changed.write(to: URL(fileURLWithPath: file))
        rig.center.verify()
        XCTAssertEqual(rig.center.qwenPhase, .verifying(checked: 0))
        XCTAssertFalse(rig.center.qwenReady)
        XCTAssertNil(rig.center.requester(for: .integratedQwen))
        try await rig.waitUntil { rig.center.qwenPhase == .verificationFailed }
        // Inspect the built warning, not the mounted progress view or its focus.
        let failure = "The model file does not match the pinned checksum. Remove it or download it again."
        XCTAssertTrue(copy(view.body).contains(failure))
        language.apply(.simplifiedChinese)
        let translated = copy(view.body)
        XCTAssertTrue(translated.contains { $0.contains("固定的校验和") || $0.contains("固定校验和") })
        XCTAssertFalse(translated.contains(failure))
        XCTAssertTrue(rig.center.qwenActivated, "A persisted activation is not proof of availability")
        XCTAssertFalse(rig.center.qwenReady)
        XCTAssertFalse(rig.center.qwenLoaded)
        XCTAssertEqual(rig.probes.counts.open, 0)
        XCTAssertEqual(rig.probes.counts.fetch, 1, "Only the synthetic fixture setup installed a model")
    }

    @MainActor
    func testShutdownIgnoresHeldRuntimeCheckResultAndCannotRejoinAsReady() async throws {
        let suite = "PetLocalModels-shutdown-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = expectation(description: "fake runtime check started")
        let ended = expectation(description: "fake runtime check ended")
        let gate = DispatchSemaphore(value: 0)
        let center = PetLocalModelCenter(
            store: .init(location: .inMemory), defaults: defaults,
            appleAvailability: { .unavailable },
            runtimeCheck: {
                started.fulfill()
                gate.wait()
                ended.fulfill()
                return .ready
            },
            runtimeOpen: { XCTFail("Never open a runtime"); return .ready }
        )
        center.activate(provider: .integratedQwen)
        await fulfillment(of: [started], timeout: 2)
        center.shutdown()
        center.shutdown()
        gate.signal()
        await fulfillment(of: [ended], timeout: 2)
        for _ in 0..<16 { await Task.yield() }
        XCTAssertTrue(center.isShutDown)
        XCTAssertEqual(center.runtime, .unchecked)
        XCTAssertFalse(center.qwenReady)
        XCTAssertNil(center.requester(for: .integratedQwen))
        XCTAssertNil(center.choiceRequester(for: .integratedQwen))
        XCTAssertNil(defaults.persistentDomain(forName: suite))
    }

    @MainActor
    func testRealCenterUnavailableProviderLogsSkippedWithoutOverridesPoseOrNetworkFallback() async throws {
        for provider in [PetExpressionProvider.appleIntelligence, .integratedQwen] {
            let suite = "PetLocalModels-unavailable-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            PresentationPreferences.savePetExpressionProvider(provider, defaults: defaults)
            let probes = LocalModelProbes()
            let center = PetLocalModelCenter(
                store: .init(location: .inMemory, transport: .init { _, _, _, _ in
                    probes.fetch()
                    XCTFail("No install or fallback is permitted")
                    throw QwenModelError.unavailable
                }), defaults: defaults,
                appleAvailability: { .unavailable },
                runtimeCheck: { probes.check(); return .ready },
                runtimeOpen: { probes.open(); XCTFail("Unavailable provider must not open a runtime"); return .ready }
            )
            let snapshots = PassthroughSubject<PetExpressionSnapshot, Never>()
            let log = PetActivityLogStore()
            log.observeLiveEvents(from: snapshots.map { $0.frame.liveEvents }.eraseToAnyPublisher())
            let sink = UnavailableLocalAnimationSink()
            let origin = Date(timeIntervalSince1970: 1_794_312_000)
            let date = origin.addingTimeInterval(1)
            LocalEngineNoNetwork.reset()
            URLProtocol.registerClass(LocalEngineNoNetwork.self)
            let controller = PetExpressionController(
                inputs: .init(
                    snapshots: snapshots.eraseToAnyPublisher(), completionReactions: { true },
                    surfaceVisible: { true }, dragging: { false }, statusAllowsAccent: { _ in true },
                    changes: Empty<Void, Never>().eraseToAnyPublisher()
                ),
                localModels: center, animationSink: sink, defaults: defaults, now: { date }, activityLog: log
                // No requester/choiceRequester override: follows the real center gate.
            )
            defer {
                controller.shutdown()
                URLProtocol.unregisterClass(LocalEngineNoNetwork.self)
                defaults.removePersistentDomain(forName: suite)
            }
            if provider == .integratedQwen {
                try await waitForLocalState { center.runtime == .ready && center.qwenPhase == .unavailable }
            }
            var frame = PetActivityFrame(
                sessions: [.init(rootOpening: origin.addingTimeInterval(-1), rootWork: origin, latestEvent: origin)],
                ingestionPaused: false
            )
            snapshots.send(.init(frame: frame, generatedAt: origin, backfillInProgress: false))
            for _ in 0..<16 { await Task.yield() }
            // Wait for the baseline main-queue delivery, not only actor tasks.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            frame.liveEvents = [.init(kind: .subagentActive, at: date, token: 1, agentRole: .review)]
            snapshots.send(.init(frame: frame, generatedAt: date, backfillInProgress: false))
            try await waitForLocalState { log.log.entries.contains { $0.event == .accentSkipped(.modelUnavailable) } }
            XCTAssertEqual(log.log.entries.map(\.event), [.observedSubagent(.review), .accentSkipped(.modelUnavailable)])
            XCTAssertEqual(controller.requestsStarted, 0)
            XCTAssertFalse(controller.hasRequestInFlight)
            XCTAssertNil(controller.overlay)
            XCTAssertTrue(sink.requests.isEmpty)
            XCTAssertEqual(probes.counts.open, 0)
            XCTAssertEqual(probes.counts.fetch, 0)
            XCTAssertEqual(LocalEngineNoNetwork.requestsStarted, 0)
            let saved = log.log.entries
            snapshots.send(.init(frame: frame, generatedAt: date, backfillInProgress: false))
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            XCTAssertEqual(log.log.entries, saved, "An unavailable provider does not replay the consumed event")
        }
    }

    func testDisabledEngineAndInvalidPromptsNeverOpenRuntimeAndShutdownCannotReenable() async {
        let probes = LocalModelProbes()
        let engine = QwenExpressionEngine(
            modelPath: { XCTFail("Never ask for model path"); return nil },
            openRuntime: { probes.open(); return .ready }, onEvent: { _ in }
        )
        let disabled = await engine.expression(for: .workStarted, prompt: "synthetic")
        XCTAssertNil(disabled)
        engine.setEnabled(true)
        for prompt in ["", "<|im_start|>", String(repeating: "a", count: 1_025)] {
            let result = await engine.expression(for: .workStarted, prompt: prompt)
            XCTAssertNil(result)
        }
        engine.shutdown()
        engine.setEnabled(true)
        let stopped = await engine.expression(for: .workStarted, prompt: "synthetic")
        XCTAssertNil(stopped)
        XCTAssertEqual(probes.counts.open, 0)
    }

    func testDeadlineCancelsButWaitsForUncooperativeSyntheticWorkToActuallyReturn() async {
        let started = expectation(description: "synthetic work held")
        let cancelled = expectation(description: "deadline cancelled held work")
        let held = HeldLocalWork(started: started, cancelled: cancelled)
        let task = Task {
            let result = await PetLocalDeadline.run(seconds: 0) { await held.run() }
            await held.markDeadlineReturned()
            return result
        }
        await fulfillment(of: [started, cancelled], timeout: 2)
        let returnedEarly = await held.deadlineReturned
        XCTAssertFalse(returnedEarly, "Cancellation is not completion of the held worker")
        await held.release()
        let result = await task.value
        let cancelledAtReturn = await held.cancelledAtReturn
        XCTAssertNil(result)
        XCTAssertTrue(cancelledAtReturn, "Timeout must cancel and join the worker")
    }

    @MainActor
    private func waitForLocalState(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(predicate(), "Synthetic local-model state did not settle")
    }
}

private final class LocalModelProbes: @unchecked Sendable {
    private let lock = NSLock()
    private var checks = 0
    private var opens = 0
    private var fetches = 0
    private var appleReads = 0
    var counts: (check: Int, open: Int, fetch: Int, apple: Int) {
        lock.lock(); defer { lock.unlock() }
        return (checks, opens, fetches, appleReads)
    }
    func check() { lock.lock(); checks += 1; lock.unlock() }
    func open() { lock.lock(); opens += 1; lock.unlock() }
    func fetch() { lock.lock(); fetches += 1; lock.unlock() }
    func apple() { lock.lock(); appleReads += 1; lock.unlock() }
}

@MainActor
private final class LocalControllerEngineRig {
    let suite: String
    let defaults: UserDefaults
    let root: URL
    let probes: LocalModelProbes
    let store: QwenModelStore
    let center: PetLocalModelCenter
    let content = FloatingPetContent()
    let snapshots = PassthroughSubject<PetExpressionSnapshot, Never>()
    let changes = PassthroughSubject<Void, Never>()
    var controller: PetExpressionController!
    private let origin = Date(timeIntervalSince1970: 1_794_312_000)
    private var clock = Date(timeIntervalSince1970: 1_794_312_000)
    private var events: [PetLiveEvent] = []
    private var token: UInt64 = 0

    init(runtimeOpen: @escaping @Sendable () -> LlamaRuntimeAvailability) async throws {
        let name = "PetControllerEngine-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: name)!
        suite = name
        defaults = preferences
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        root = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let counter = LocalModelProbes()
        probes = counter
        let bytes = Data([0x47, 0x47, 0x55, 0x46, 3, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0,
                          1, 0, 0, 0, 0, 0, 0, 0]) + Data(repeating: 42, count: 40)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let modelStore = QwenModelStore(
            location: .directory(folder),
            artifact: .init(fileName: "synthetic.gguf", byteCount: Int64(bytes.count), sha256: digest),
            transport: .init { fd, _, _, _ in
                counter.fetch()
                let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
                guard count == bytes.count else { throw QwenModelError.storageFailed }
                return digest
            }, reserveBytes: 0
        )
        store = modelStore
        try await modelStore.download(progress: { _ in }) // Explicit test-owned install.
        PresentationPreferences.savePetExpressionProvider(.integratedQwen, defaults: preferences)
        PresentationPreferences.savePetQwenActivation(true, defaults: preferences)
        center = PetLocalModelCenter(
            store: modelStore, defaults: preferences,
            appleAvailability: {
                counter.apple()
                XCTFail("Qwen must not fall back to Apple")
                return .unavailable
            },
            runtimeCheck: { counter.check(); return .ready },
            runtimeOpen: { counter.open(); return runtimeOpen() }
        )
        // Catch-all registration makes any accidental URLSession fallback fail
        // in process; the store itself uses only the synthetic transport above.
        LocalEngineNoNetwork.reset()
        URLProtocol.registerClass(LocalEngineNoNetwork.self)
        controller = PetExpressionController(
            inputs: .init(
                snapshots: snapshots.eraseToAnyPublisher(), completionReactions: { true },
                surfaceVisible: { true }, dragging: { false }, statusAllowsAccent: { _ in true },
                changes: changes.eraseToAnyPublisher()
            ),
            floatingContent: content, localModels: center, defaults: preferences,
            now: { [weak self] in self?.clock ?? .distantPast }
            // Intentionally no requesterOverride: follows center -> Qwen engine.
        )
    }

    func publish(_ kind: PetExpressionEvent? = nil, after seconds: TimeInterval = 1) async {
        clock = clock.addingTimeInterval(seconds)
        if let kind { token += 1; events.append(.init(kind: kind, at: clock, token: token)) }
        snapshots.send(.init(frame: .init(
            sessions: [.init(rootOpening: origin.addingTimeInterval(-1), rootWork: origin, latestEvent: origin)],
            ingestionPaused: false, liveEvents: events
        ), generatedAt: clock, backfillInProgress: false))
        for _ in 0..<16 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            await Task.yield()
        }
    }

    func waitUntil(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        guard predicate() else {
            XCTFail("Synthetic controller/engine state did not settle within 2 seconds")
            throw NSError(domain: "LocalControllerEngineRig", code: 1)
        }
    }

    func finish() {
        controller.shutdown()
        URLProtocol.unregisterClass(LocalEngineNoNetwork.self)
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class UnavailableLocalAnimationSink: PetModelAnimationSink {
    private(set) var requests: [PetModelAnimationRequest] = []
    func playModelAnimation(_ request: PetModelAnimationRequest) -> Bool {
        requests.append(request)
        XCTFail("Unavailable engines must not send any pose to the sink")
        return false
    }
    func cancelModelAnimation(reason: PetActivityLogReason) {}
}

private final class LocalEngineNoNetwork: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var count = 0
    static var requestsStarted: Int { lock.lock(); defer { lock.unlock() }; return count }
    static func reset() { lock.lock(); count = 0; lock.unlock() }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.count += 1; Self.lock.unlock()
        XCTFail("No controller/engine scenario may use an actual network/provider")
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }
    override func stopLoading() {}
}

private actor HeldLocalWork {
    let started: XCTestExpectation
    let cancelled: XCTestExpectation
    var continuation: CheckedContinuation<String?, Never>?
    private(set) var cancelledAtReturn = false
    private(set) var deadlineReturned = false
    init(started: XCTestExpectation, cancelled: XCTestExpectation) { self.started = started; self.cancelled = cancelled }
    func run() async -> String? {
        let result: String? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation = $0; started.fulfill() }
        } onCancel: { cancelled.fulfill() }
        cancelledAtReturn = Task.isCancelled
        return result
    }
    func markDeadlineReturned() { deadlineReturned = true }
    func release() { continuation?.resume(returning: "synthetic"); continuation = nil }
}
