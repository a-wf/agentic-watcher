import AppKit
import Combine

/// Cancels a scheduled one-shot action.
@MainActor
protocol Pet3DCancellable: AnyObject {
    func cancel()
}

/// Everything the coordinator touches outside itself, injectable so the
/// lifecycle can be driven headlessly (fake surface, manual scheduler).
struct Pet3DEnvironment {
    /// Reads and verifies the bundled resources; runs off the main actor.
    var loadResources: @Sendable () async -> Result<Pet3DResourcePayload, Pet3DFailure>
    /// Fails with `.noDisplay` or `.renderingUnavailable` (web view not configurable).
    var makeSurface: @MainActor (Pet3DSurfaceRequest, Pet3DSurfaceDelegate) -> Result<Pet3DSurface, Pet3DFailure>
    var reduceMotion: @MainActor () -> Bool
    /// Where sleep/wake, screen sleep, session and Reduce Motion
    /// notifications are posted (`NSWorkspace.shared.notificationCenter`).
    var workspaceCenter: NotificationCenter
    var schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Pet3DCancellable
    /// Bound for resources + page ready + transparency check.
    var loadTimeout: TimeInterval = 15

    @MainActor static var live: Pet3DEnvironment {
        Pet3DEnvironment(
            loadResources: {
                await Task.detached(priority: .utility) { Pet3DResourceLoader.loadFromMainBundle() }.value
            },
            makeSurface: { request, delegate in Pet3DWindowSurface.make(request: request, delegate: delegate) },
            reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
            workspaceCenter: NSWorkspace.shared.notificationCenter,
            schedule: { delay, action in Pet3DDispatchCancellable(after: delay, action) }
        )
    }
}

@MainActor
final class Pet3DDispatchCancellable: Pet3DCancellable {
    private var item: DispatchWorkItem?

    init(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        let item = DispatchWorkItem { MainActor.assumeIsolated { action() } }
        self.item = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancel() {
        item?.cancel()
        item = nil
    }
}

/// Owns the optional, experimental 3D pet window for this session.
///
/// Independent of the 2D pets (`PetController`, `FloatingPetCoordinator`)
/// and of the collector: they read none of its state. Its optional
/// reactions (`attachReactions`, `Pet3DReactionDirector`) only *read* the
/// authoritative snapshot, the existing pet settings and the desktop pet's
/// frame and visibility; nothing 2D ever waits on or is changed by it.
/// Off at every launch (nothing is persisted). Held by the app
/// delegate, so closing the status popover never affects it; `shutdown()`
/// at quit releases everything.
///
/// Every asynchronous callback (resource load, timeout, surface events)
/// carries the generation it was started for and is ignored once hidden,
/// failed, switched, retried or shut down. A failure tears the surface down and stays
/// failed until the user retries: there is no automatic restart.
@MainActor
final class Pet3DCoordinator: ObservableObject, Pet3DSurfaceDelegate {
    @Published private(set) var state: Pet3DState = .hidden
    @Published private(set) var species: Pet3DSpecies = .cat

    /// Bumped on every show, hide, species replacement, failure and shutdown.
    private(set) var generation = 0
    private(set) var isShutDown = false
    private var surface: Pet3DSurface?
    private var loadTask: Task<Void, Never>?
    private var timeout: Pet3DCancellable?
    /// Last panel origin this session (memory only).
    private(set) var lastOrigin: CGPoint?
    private let environment: Pet3DEnvironment
    private var observers: [NSObjectProtocol] = []
    /// Optional reactions (verified Copilot cues, proximity greeting,
    /// opt-in keyboard activity); nil until attached at app wiring.
    private(set) var reactions: Pet3DReactionDirector?

    private var surfaceVisible = true
    private var systemAwake = true
    private var screensAwake = true
    private var sessionActive = true

    init(environment: Pet3DEnvironment) {
        self.environment = environment
        observeSystem()
    }

    convenience init() {
        self.init(environment: .live)
    }

    /// Wires the reactions once (app launch). Headless checks may omit it.
    func attachReactions(_ inputs: Pet3DReactionInputs) {
        guard !isShutDown, reactions == nil else { return }
        reactions = Pet3DReactionDirector(inputs: inputs, host: self)
        updateActivity()
    }

    /// Whether the surface should animate and route input right now.
    var isActive: Bool {
        state == .shown && surfaceVisible && systemAwake && screensAwake && sessionActive
    }

    // MARK: User actions

    func setShown(_ shown: Bool) {
        if shown { show() } else { hide() }
    }

    func show() {
        guard !isShutDown, !state.isRequested else { return }
        generation &+= 1
        beginLoading()
    }

    func selectSpecies(_ species: Pet3DSpecies) {
        guard !isShutDown, self.species != species else { return }
        self.species = species
        guard state.isRequested else { return }
        tearDown()
        beginLoading()
    }

    private func beginLoading() {
        let current = generation
        state = .loading
        surfaceVisible = true
        timeout = environment.schedule(environment.loadTimeout) { [weak self] in
            self?.loadTimedOut(generation: current)
        }
        let load = environment.loadResources
        loadTask = Task { [weak self] in
            let result = await load()
            guard !Task.isCancelled else { return }
            self?.resourcesLoaded(result, generation: current)
        }
    }

    func hide() {
        guard state != .hidden else { return }
        tearDown()
        state = .hidden
    }

    /// Only from a failure; one attempt per press.
    func retry() {
        guard state.failure != nil else { return }
        show()
    }

    /// App quit: final, idempotent.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        tearDown()
        state = .hidden
        reactions?.shutdown()
        observers.forEach { environment.workspaceCenter.removeObserver($0) }
        observers.removeAll()
    }

    // MARK: Pet3DSurfaceDelegate

    func surfaceDidBecomeReady(generation: Int) {
        guard generation == self.generation, state == .loading, let surface else { return }
        timeout?.cancel()
        timeout = nil
        surfaceVisible = surface.isVisibleOnScreen
        state = .shown
        updateActivity()
    }

    func surfaceDidFail(generation: Int, failure: Pet3DFailure) {
        guard generation == self.generation, state.isRequested else { return }
        fail(failure)
    }

    func surfaceVisibilityChanged(generation: Int, visible: Bool) {
        guard generation == self.generation else { return }
        surfaceVisible = visible
        updateActivity()
    }

    func surfaceManualInput(generation: Int, began: Bool) {
        guard generation == self.generation || !began else { return }
        reactions?.manualInput(began: began, generation: generation)
    }

    // MARK: Private

    private func resourcesLoaded(_ result: Result<Pet3DResourcePayload, Pet3DFailure>, generation: Int) {
        guard generation == self.generation, state == .loading, surface == nil else { return }
        loadTask = nil
        switch result {
        case .failure(let failure):
            fail(failure)
        case .success(let payload):
            let request = Pet3DSurfaceRequest(
                generation: generation, payload: payload, origin: lastOrigin,
                reducedMotion: environment.reduceMotion(), species: species
            )
            switch environment.makeSurface(request, self) {
            case .failure(let failure):
                fail(failure)
            case .success(let surface):
                self.surface = surface
                surface.start()
            }
        }
    }

    private func loadTimedOut(generation: Int) {
        guard generation == self.generation, state == .loading else { return }
        fail(.loadTimedOut)
    }

    private func fail(_ failure: Pet3DFailure) {
        tearDown()
        state = .failed(failure)
    }

    /// Cancels everything in flight and invalidates late callbacks.
    private func tearDown() {
        generation &+= 1
        // Reactions pause first (their late sends then match no surface).
        reactions?.activityChanged(active: false, generation: generation, reducedMotion: environment.reduceMotion())
        loadTask?.cancel()
        loadTask = nil
        timeout?.cancel()
        timeout = nil
        if let surface {
            self.surface = nil
            if let origin = surface.currentOrigin, origin.x.isFinite, origin.y.isFinite { lastOrigin = origin }
            surface.setActive(false)
            surface.close()
        }
    }

    private func updateActivity() {
        surface?.setActive(isActive)
        reactions?.activityChanged(
            active: isActive && surface != nil, generation: generation, reducedMotion: environment.reduceMotion()
        )
    }

    private enum SystemFlag: Sendable {
        case systemAwake
        case screensAwake
        case sessionActive
    }

    private func setSystemFlag(_ flag: SystemFlag, _ value: Bool) {
        guard !isShutDown else { return }
        switch flag {
        case .systemAwake: systemAwake = value
        case .screensAwake: screensAwake = value
        case .sessionActive: sessionActive = value
        }
        updateActivity()
    }

    private func observeSystem() {
        let center = environment.workspaceCenter
        let flags: [(Notification.Name, SystemFlag, Bool)] = [
            (NSWorkspace.willSleepNotification, .systemAwake, false),
            (NSWorkspace.didWakeNotification, .systemAwake, true),
            (NSWorkspace.screensDidSleepNotification, .screensAwake, false),
            (NSWorkspace.screensDidWakeNotification, .screensAwake, true),
            (NSWorkspace.sessionDidResignActiveNotification, .sessionActive, false),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionActive, true),
        ]
        for (name, flag, value) in flags {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setSystemFlag(flag, value) }
            })
        }
        observers.append(center.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isShutDown else { return }
                let reduced = self.environment.reduceMotion()
                self.surface?.setReducedMotion(reduced)
                self.reactions?.reduceMotionChanged(reduced)
            }
        })
    }
}

// MARK: - Reactions host

extension Pet3DCoordinator: Pet3DReactionHost {
    /// Only to the current, shown surface; otherwise dropped.
    func reactionSend(_ command: Pet3DBridgeCommand, generation: Int) {
        guard !isShutDown, generation == self.generation, state == .shown, let surface else { return }
        surface.send(command, generation: generation)
    }

    func reactionPlacement(generation: Int) -> Pet3DScreenPlacement? {
        guard !isShutDown, generation == self.generation, isActive, let surface else { return nil }
        return surface.screenPlacement
    }
}
