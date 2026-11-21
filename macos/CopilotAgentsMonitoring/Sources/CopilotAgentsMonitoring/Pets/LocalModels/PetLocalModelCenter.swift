import CAMCore
import Combine
import Foundation

/// State and explicit actions for the on-device pet-expression engines
/// (Pet page), and the gate that decides whether a provider may run now.
///
/// - Apple Intelligence: only Apple's on-device model, only while its
///   availability is `.available` (re-read before each request).
/// - Integrated Qwen: usable only when the runtime in this app passed
///   validation, the pinned model is installed (verified record), and the
///   user explicitly activated it. Download, verification and removal run
///   only on explicit actions, one at a time, and are cancellable; removal
///   and re-download first stop the engine and wait for running native work
///   to return. Leaving the Qwen choice, deactivating, removal and shutdown
///   cancel and unload it.
/// - Nothing here falls back to another engine or network service.
@MainActor
final class PetLocalModelCenter: ObservableObject {
    enum QwenPhase: Equatable {
        case checking
        case unavailable
        case notInstalled
        case downloading(received: Int64)
        case installed
        case needsVerification
        case verifying(checked: Int64)
        case verificationFailed
        case removing

        var isBusy: Bool {
            switch self {
            case .downloading, .verifying, .removing: return true
            default: return false
            }
        }
    }

    @Published private(set) var qwenPhase: QwenPhase = .checking {
        didSet { syncEngine() }
    }
    /// Last explicit-operation or load failure (fixed text, no URLs/paths).
    @Published private(set) var qwenMessage: String?
    @Published private(set) var qwenActivated: Bool {
        didSet { syncEngine() }
    }
    /// The model is currently in memory.
    @Published private(set) var qwenLoaded = false
    /// Set when a load failed; blocks further loads until verified,
    /// re-downloaded, removed or the app restarts.
    @Published private(set) var qwenLoadFailed = false {
        didSet { syncEngine() }
    }
    @Published private(set) var runtime: LlamaRuntimeAvailability = .unchecked {
        didSet { syncEngine() }
    }
    @Published private(set) var apple: AppleIntelligenceAvailability = .unavailable

    private let store: QwenModelStore
    private let engine: QwenExpressionEngine
    private let defaults: UserDefaults
    private let appleAvailability: () -> AppleIntelligenceAvailability
    private var operation: Task<Void, Never>?
    private var stateRefresh: Task<Void, Never>?
    private var runtimeCheckTask: Task<Void, Never>?
    private let checkRuntime: @Sendable () -> LlamaRuntimeAvailability
    private var activeProvider: PetExpressionProvider = .off
    private var engineEnabled = false
    private(set) var isShutDown = false

    init(
        store: QwenModelStore = QwenModelStore(),
        defaults: UserDefaults = .standard,
        appleAvailability: @escaping () -> AppleIntelligenceAvailability = { AppleIntelligenceExpressionEngine.availability() },
        runtimeCheck: @escaping @Sendable () -> LlamaRuntimeAvailability = { LlamaRuntime.check() },
        runtimeOpen: @escaping @Sendable () -> LlamaRuntimeAvailability = { LlamaRuntime.open() }
    ) {
        self.store = store
        checkRuntime = runtimeCheck
        self.defaults = defaults
        self.appleAvailability = appleAvailability
        qwenActivated = PresentationPreferences.loadPetQwenActivation(defaults: defaults)
        let relay = QwenEngineEventRelay()
        engine = QwenExpressionEngine(
            modelPath: { [store] in store.loadablePath() },
            openRuntime: runtimeOpen,
            onEvent: { event in relay.deliver(event) }
        )
        relay.target = self
    }

    // MARK: - Gate

    /// Integrated Qwen may run now (before per-request energy checks).
    var qwenReady: Bool {
        !isShutDown && qwenPhase == .installed && qwenActivated && !qwenLoadFailed && runtime == .ready
    }

    /// The choice requester (accent and optional animation) for `provider`,
    /// or nil when it may not run now. Same gate as `requester(for:)`.
    func choiceRequester(for provider: PetExpressionProvider) -> PetExpressionChoiceRequester? {
        guard requester(for: provider) != nil else { return nil }
        switch provider {
        case .off, .legacyOllama:
            return nil
        case .appleIntelligence:
            return { query, prompt in await AppleIntelligenceExpressionEngine.choice(for: query, prompt: prompt) }
        case .integratedQwen:
            let engine = self.engine
            return { query, prompt in await engine.choice(for: query, prompt: prompt) }
        }
    }

    /// The requester for `provider`, or nil when it may not run now.
    func requester(for provider: PetExpressionProvider) -> PetExpressionRequester? {
        guard !isShutDown else { return nil }
        switch provider {
        case .off, .legacyOllama:
            return nil
        case .appleIntelligence:
            refreshApple()
            guard apple == .available else { return nil }
            return { event, prompt in await AppleIntelligenceExpressionEngine.expression(for: event, prompt: prompt) }
        case .integratedQwen:
            guard qwenReady, QwenExpressionEngine.energyAllows else { return nil }
            let engine = self.engine
            return { event, prompt in await engine.expression(for: event, prompt: prompt) }
        }
    }

    /// The controller's current provider (enables/disables the engine).
    /// Reads only the chosen engine's state (offline; nothing is loaded).
    func activate(provider: PetExpressionProvider) {
        guard !isShutDown else { return }
        activeProvider = provider
        syncEngine()
        switch provider {
        case .appleIntelligence: refreshApple()
        case .integratedQwen: refreshQwen()
        case .off, .legacyOllama: break
        }
    }

    /// Re-reads cheap state when the Pet page is shown.
    func refresh() {
        guard !isShutDown else { return }
        refreshApple()
        if activeProvider == .integratedQwen { refreshQwen() }
    }

    /// Offline runtime validation (once) and the model's on-disk state.
    private func refreshQwen() {
        if runtime == .unchecked, runtimeCheckTask == nil {
            let check = checkRuntime
            runtimeCheckTask = Task { [weak self] in
                let result = await Task.detached(priority: .utility) { check() }.value
                guard let self, !self.isShutDown else { return }
                self.runtimeCheckTask = nil
                if self.runtime == .unchecked { self.runtime = result }
            }
        }
        refreshStoreState()
    }

    private func refreshApple() {
        let value = appleAvailability()
        if value != apple { apple = value }
    }

    private func refreshStoreState() {
        guard operation == nil, stateRefresh == nil, !qwenPhase.isBusy else { return }
        let store = self.store
        stateRefresh = Task { [weak self] in
            let state = await store.state()
            guard let self, !self.isShutDown else { return }
            self.stateRefresh = nil
            guard self.operation == nil else { return }
            self.apply(state)
        }
    }

    private func apply(_ state: QwenModelState) {
        switch state {
        case .unavailable: qwenPhase = .unavailable
        case .notInstalled: qwenPhase = .notInstalled
        case .installed: qwenPhase = .installed
        case .needsVerification:
            if qwenPhase != .verificationFailed { qwenPhase = .needsVerification }
        }
    }

    // MARK: - Explicit actions (the Pet page asks for consent first)

    /// Downloads and installs the pinned model. Never loads or runs it.
    func download() {
        guard !isShutDown, operation == nil else { return }
        switch qwenPhase {
        case .notInstalled, .needsVerification, .verificationFailed: break
        default: return
        }
        qwenMessage = nil
        qwenLoadFailed = false
        qwenPhase = .downloading(received: 0)
        let store = self.store
        let engine = self.engine
        let onProgress: @Sendable (Int64) -> Void = { [weak self] received in
            Task { @MainActor in
                guard let self, case .downloading = self.qwenPhase else { return }
                self.qwenPhase = .downloading(received: received)
            }
        }
        operation = Task { [weak self] in
            await engine.unload()
            var failure: QwenModelError?
            do {
                try await store.download(progress: onProgress)
            } catch {
                failure = (error as? QwenModelError) ?? .storageFailed
            }
            await self?.finishOperation(failure: failure)
        }
    }

    /// Re-hashes an existing file (explicit "Verify").
    func verify() {
        guard !isShutDown, operation == nil else { return }
        switch qwenPhase {
        case .installed, .needsVerification, .verificationFailed: break
        default: return
        }
        qwenMessage = nil
        qwenPhase = .verifying(checked: 0)
        let store = self.store
        let engine = self.engine
        let onProgress: @Sendable (Int64) -> Void = { [weak self] checked in
            Task { @MainActor in
                guard let self, case .verifying = self.qwenPhase else { return }
                self.qwenPhase = .verifying(checked: checked)
            }
        }
        operation = Task { [weak self] in
            await engine.unload()
            var failure: QwenModelError?
            var matched = false
            do {
                matched = try await store.verify(progress: onProgress)
            } catch {
                failure = (error as? QwenModelError) ?? .storageFailed
            }
            guard let self else { return }
            if failure == nil, matched { self.qwenLoadFailed = false }
            // A cancelled check changes nothing and needs no message.
            await self.finishOperation(
                failure: failure == .cancelled ? nil : failure, verificationFailed: failure == nil && !matched
            )
        }
    }

    /// Stops the engine, waits for native work to return, then removes the
    /// model files. Activation is cleared (re-activation is explicit).
    func remove() {
        guard !isShutDown, operation == nil else { return }
        switch qwenPhase {
        case .installed, .needsVerification, .verificationFailed: break
        default: return
        }
        qwenMessage = nil
        setQwenActivated(false)
        qwenPhase = .removing
        let store = self.store
        let engine = self.engine
        operation = Task { [weak self] in
            await engine.unload()
            var failure: QwenModelError?
            do { try await store.remove() } catch { failure = (error as? QwenModelError) ?? .storageFailed }
            guard let self else { return }
            if failure == nil { self.qwenLoadFailed = false }
            await self.finishOperation(failure: failure)
        }
    }

    /// Cancels a running download or verification (it stops and cleans up
    /// before the state updates).
    func cancelOperation() {
        switch qwenPhase {
        case .downloading, .verifying: operation?.cancel()
        default: break
        }
    }

    /// Explicit activation (lazy-load consent). Persisted.
    func setQwenActivated(_ value: Bool) {
        guard !isShutDown, value != qwenActivated else { return }
        if value, qwenPhase != .installed { return }
        qwenActivated = value
        PresentationPreferences.savePetQwenActivation(value, defaults: defaults)
    }

    /// Frees the model now (it loads again lazily on the next event).
    func unloadQwen() {
        let engine = self.engine
        Task { await engine.unload() }
    }

    /// Cancels operations and stops the engine (bounded wait for running
    /// native work). Idempotent.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        operation?.cancel()
        stateRefresh?.cancel()
        runtimeCheckTask?.cancel()
        engineEnabled = false
        engine.shutdown()
    }

    // MARK: - Internals

    private func finishOperation(failure: QwenModelError?, verificationFailed: Bool = false) async {
        if let failure { qwenMessage = failure.message }
        let state = await store.state()
        operation = nil
        guard !isShutDown else { return }
        if verificationFailed, state == .needsVerification {
            qwenPhase = .verificationFailed
            qwenMessage = "The model file does not match the pinned checksum. Remove it or download it again."
        } else {
            qwenPhase = .checking
            apply(state)
        }
    }

    fileprivate func handleEngineEvent(_ event: QwenEngineEvent) {
        guard !isShutDown else { return }
        switch event {
        case .loaded: qwenLoaded = true
        case .unloaded: qwenLoaded = false
        case .runtimeUnavailable(let message): runtime = .unavailable(message)
        case .loadFailed:
            qwenLoadFailed = true
            qwenMessage = "The integrated model could not be loaded. Verify it, download it again, or remove it."
        }
    }

    /// Enables the engine only while Qwen is the choice and ready; any
    /// other state cancels a running request and frees the model.
    private func syncEngine() {
        let enable = !isShutDown && activeProvider == .integratedQwen && qwenReady
        guard enable != engineEnabled else { return }
        engineEnabled = enable
        engine.setEnabled(enable)
        if !enable {
            let engine = self.engine
            Task { await engine.unload() }
        }
    }
}

/// Hands engine events (from its private queue) to the main actor. The
/// target is set once in the center's initializer, before any event.
private final class QwenEngineEventRelay: @unchecked Sendable {
    weak var target: PetLocalModelCenter?

    func deliver(_ event: QwenEngineEvent) {
        let target = self.target
        Task { @MainActor in target?.handleEngineEvent(event) }
    }
}
