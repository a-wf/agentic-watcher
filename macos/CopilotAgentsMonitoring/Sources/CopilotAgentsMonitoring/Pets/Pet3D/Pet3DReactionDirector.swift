import AppKit
import CAMCore
import Combine
import Foundation

// Reactions of the experimental 3D pet (Day 4): verified Copilot cues and
// postures, a proximity greeting toward the desktop pet, and optional coarse
// keyboard activity. Owned by `Pet3DCoordinator`; wholly independent of the
// 2D pets' scheduling: it only *reads* the authoritative snapshot, the
// user's existing pet settings and the desktop pet's public frame and
// visibility. It never enqueues, delays, waits on or modifies 2D actions,
// and nothing here is persisted or logged.
//
// Interruption order (`Pet3DCuePriority`): lifecycle / Reduce Motion >
// manual pointer press or drag > verified watcher cue > proximity >
// opt-in keyboard activity > ambient. One bounded cue at a time (≤ 2 s);
// refused or preempted cues are dropped, never queued or replayed. Every
// activation, pause, resume and shutdown bumps `epoch`, clears transient
// state and rebaselines; every scheduled callback carries its epoch and a
// per-slot serial, so late callbacks do nothing, and every snapshot emission
// is stamped with its epoch before its deferred delivery, so one emitted
// before a pause or activation only joins the baseline.

/// What the director needs from its owner (the coordinator).
@MainActor
protocol Pet3DReactionHost: AnyObject {
    /// Delivers a typed command to the surface of `generation` (dropped if
    /// that surface is gone). Never waited on.
    func reactionSend(_ command: Pet3DBridgeCommand, generation: Int)
    /// The 3D window's live screen rectangle and actual display, while
    /// shown and active for `generation`.
    func reactionPlacement(generation: Int) -> Pet3DScreenPlacement?
}

/// Everything the reactions read, injectable for headless checks.
struct Pet3DReactionInputs {
    /// Authoritative collector snapshots as anonymous pet frames, emitted on
    /// the main thread. Each emission is stamped with the director's epoch
    /// at once, then handed to `deliverSnapshot`.
    var snapshots: AnyPublisher<PetExpressionSnapshot, Never>
    /// The user's existing settings (completion opt-in, evidence window,
    /// poll interval), read live.
    var settings: @MainActor () -> Pet3DWatcherSettings
    /// Any of `settings` may have changed (delivered on the main thread).
    var settingsChanges: AnyPublisher<Void, Never>
    /// The desktop pet's live frame and display while it is shown and not
    /// occluded; nil otherwise (read-only).
    var peer: @MainActor () -> Pet3DScreenPlacement?
    /// The desktop pet's visibility may have changed (main thread).
    var peerChanges: AnyPublisher<Void, Never>
    /// Elapsed seconds since the last key-down (see `Pet3DKeyboardActivity.swift`).
    var keyboardSource: Pet3DKeyboardElapsedSource = { Pet3DSystemKeyboard.secondsSinceLastKeyDown() }
    /// Wall clock (snapshot pass times are wall-clock dates).
    var now: @MainActor () -> Date = { Date() }
    /// Monotonic seconds (cue expiry, proximity cooldown, keyboard samples).
    var uptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// One-shot main-actor timer.
    var schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Pet3DCancellable
    /// Runs one already-stamped snapshot delivery (the app: on the next
    /// main-queue turn, since `$snapshot` emits in willSet). A delivery
    /// stamped with an older epoch (emitted before the latest pause or
    /// activation) only joins the baseline. Default: at once.
    var deliverSnapshot: @MainActor (@escaping @MainActor () -> Void) -> Void = { $0() }

    /// The live app objects (read-only).
    @MainActor
    static func app(model: AppModel, floatingPet: FloatingPetCoordinator) -> Pet3DReactionInputs {
        let content = floatingPet.content
        return Pet3DReactionInputs(
            // `$snapshot` emits in willSet on the main actor; the director
            // stamps each emission synchronously and `deliverSnapshot`
            // defers it to the next main turn.
            snapshots: model.$snapshot
                .compactMap { snapshot in
                    snapshot.map {
                        PetExpressionSnapshot(
                            frame: $0.petActivity, generatedAt: $0.generatedAt,
                            backfillInProgress: $0.backfillInProgress
                        )
                    }
                }
                .eraseToAnyPublisher(),
            settings: { [weak model] in
                guard let model else { return .standard }
                return Pet3DWatcherSettings(
                    completionReactions: model.petCompletionReactions,
                    evidenceWindow: model.petEvidenceWindow.seconds,
                    pollIntervalSeconds: model.settings.pollIntervalSeconds
                )
            },
            settingsChanges: Publishers.MergeMany(
                model.$petCompletionReactions.map { _ in () }.eraseToAnyPublisher(),
                model.$petEvidenceWindow.map { _ in () }.eraseToAnyPublisher(),
                model.$settings.map { _ in () }.eraseToAnyPublisher()
            )
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher(),
            peer: { [weak floatingPet, weak content] in
                guard let floatingPet, let content, floatingPet.isShowing, !content.isOccluded,
                      let frame = floatingPet.surfaceFrame
                else { return nil }
                return Pet3DScreenPlacement(frame: frame, displayID: Pet3DDisplays.displayID(containing: frame))
            },
            peerChanges: Publishers.MergeMany(
                floatingPet.$isShowing.map { _ in () }.eraseToAnyPublisher(),
                content.$isOccluded.map { _ in () }.eraseToAnyPublisher()
            )
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher(),
            schedule: { delay, action in Pet3DDispatchCancellable(after: delay, action) },
            deliverSnapshot: { action in
                DispatchQueue.main.async { MainActor.assumeIsolated { action() } }
            }
        )
    }
}

/// Actual display identity (`NSScreenNumber`) of screens and rectangles.
@MainActor
enum Pet3DDisplays {
    static func displayID(of screen: NSScreen?) -> CGDirectDisplayID? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// The display containing the rectangle's centre (nil: none).
    static func displayID(containing frame: CGRect) -> CGDirectDisplayID? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return displayID(of: NSScreen.screens.first { $0.frame.contains(center) })
    }
}

@MainActor
final class Pet3DReactionDirector: ObservableObject {
    /// Session-only keyboard option: off at every launch, never saved.
    @Published private(set) var keyboardEnabled = false
    @Published private(set) var keyboardStatus: Pet3DKeyboardStatus = .off

    /// The director's one-shot timers (each at most once at a time).
    enum TimerKind: CaseIterable, Hashable, Sendable {
        /// The playing cue's end.
        case cue
        /// Pose re-evaluation (evidence window end / data turning stale).
        case pose
        /// Next proximity sample (only while both pets are shown).
        case proximity
        /// Next keyboard sample (only while the option is on and active).
        case keyboard
    }

    private let inputs: Pet3DReactionInputs
    private weak var host: Pet3DReactionHost?
    private let keyboard: Pet3DKeyboardActivityMonitor
    private var subscriptions: [AnyCancellable] = []

    /// The 3D pet is shown, visible and awake for `generation`.
    private(set) var isActive = false
    private(set) var generation: Int?
    /// Bumped on every activation, pause and shutdown.
    private(set) var epoch = 0
    private(set) var reducedMotion = false
    /// A pointer press or drag on the 3D pet is in progress.
    private(set) var manualHeld = false
    private(set) var isShutDown = false
    private(set) var keyboardUnavailable = false
    /// Latest snapshot (memory only; the same anonymous frame the app holds).
    private var latest: PetExpressionSnapshot?
    private var watcher = Pet3DWatcherReducer()
    private(set) var arbiter = Pet3DCueArbiter()
    private(set) var proximity = Pet3DProximityReducer()
    /// Last pose sent this activation (nil: none yet).
    private(set) var sentPose: Pet3DPose?
    /// A keyboard pulse may be pending in the bridge or showing on the page.
    /// Every invalidation (a cue, manual input, cancel, opt-out, Reduce
    /// Motion, pause, shutdown) sends a clear at once, which replaces a
    /// still-pending pulse in its bridge lane (latest wins) or follows an
    /// in-flight one with a newer revision (never dropped while that pulse
    /// is unacknowledged); the page also drops a pulse that arrives past its
    /// immutable deadline and ends a shown one there at the latest.
    private(set) var pulseShown = false

    private var timers: [TimerKind: Pet3DCancellable] = [:]
    /// Bumped on every cancel/re-arm: late callbacks of a slot do nothing.
    private var timerSerials: [TimerKind: Int] = [:]

    static let minimumRecheckDelay: TimeInterval = 0.5
    static let maximumRecheckDelay: TimeInterval = 300

    init(inputs: Pet3DReactionInputs, host: Pet3DReactionHost) {
        self.inputs = inputs
        self.host = host
        keyboard = Pet3DKeyboardActivityMonitor(source: inputs.keyboardSource)
        subscriptions = [
            inputs.snapshots.sink { [weak self] in self?.snapshotEmitted($0) },
            inputs.settingsChanges.sink { [weak self] _ in self?.settingsChanged() },
            inputs.peerChanges.sink { [weak self] _ in self?.updateProximitySampling() },
        ]
    }

    // MARK: Owner events

    /// The 3D pet's activity may have changed (shown, visible, awake,
    /// session active), or its surface was replaced (`generation`).
    func activityChanged(active: Bool, generation: Int, reducedMotion: Bool) {
        guard !isShutDown else { return }
        if active {
            if !isActive || self.generation != generation {
                if isActive { pause() }
                resume(generation: generation, reducedMotion: reducedMotion)
            } else if reducedMotion != self.reducedMotion {
                reduceMotionChanged(reducedMotion)
            }
        } else {
            self.reducedMotion = reducedMotion
            if isActive { pause() }
        }
    }

    /// Reduce Motion changed: it outranks every cue.
    func reduceMotionChanged(_ reduced: Bool) {
        guard !isShutDown, reduced != reducedMotion else { return }
        reducedMotion = reduced
        guard isActive else { return updateKeyboardStatus() }
        cancelCue { _ in true }
        clearPulse()
        proximity.rebaseline()
        cancelTimer(.proximity)
        updateProximitySampling()
        updateKeyboardPolling()
    }

    /// A pointer press (began) or its end on the 3D pet's own panel.
    func manualInput(began: Bool, generation: Int) {
        guard began else {
            manualHeld = false
            return
        }
        guard !isShutDown, isActive, generation == self.generation else { return }
        manualHeld = true
        cancelCue { $0 < .manual }
        clearPulse()
    }

    /// Session-only opt-in (checkbox). Any explicit change clears
    /// "unavailable"; turning it on is the only way to try again.
    func setKeyboardEnabled(_ enabled: Bool) {
        guard !isShutDown else { return }
        keyboardEnabled = enabled
        keyboardUnavailable = false
        stopKeyboard()
        updateKeyboardPolling()
    }

    /// App quit or coordinator shutdown: final, idempotent.
    func shutdown() {
        guard !isShutDown else { return }
        if isActive { pause() }
        isShutDown = true
        cancelTimers()
        subscriptions.forEach { $0.cancel() }
        subscriptions.removeAll()
        latest = nil
        keyboardEnabled = false
        keyboardUnavailable = false
        keyboardStatus = .off
    }

    // MARK: Activation

    private func resume(generation: Int, reducedMotion: Bool) {
        epoch &+= 1
        cancelTimers()
        isActive = true
        self.generation = generation
        self.reducedMotion = reducedMotion
        manualHeld = false
        arbiter.reset()
        sentPose = nil
        pulseShown = false
        proximity.rebaseline()
        keyboard.rebaseline()
        // Whatever is already in the latest snapshot is the baseline.
        watcher.rebaseline(latest, settings: inputs.settings())
        // The page may still hold a cue or pulse from before the pause.
        send(.playCue(nil))
        send(.setActivityPulse(false))
        refreshPose()
        updateProximitySampling()
        updateKeyboardPolling()
    }

    private func pause() {
        epoch &+= 1
        if arbiter.cancel() { send(.playCue(nil)) }
        clearPulse()
        cancelTimers()
        isActive = false
        manualHeld = false
        sentPose = nil
        proximity.rebaseline()
        keyboard.rebaseline()
        watcher.rebaseline(nil, settings: inputs.settings())
        updateKeyboardStatus()
    }

    private func cancelTimers() {
        for kind in TimerKind.allCases { cancelTimer(kind) }
    }

    // MARK: Verified watcher facts

    /// Stamps an emission with the current epoch *before* any deferred
    /// delivery, so a snapshot emitted before a pause/activation can never
    /// react after it.
    private func snapshotEmitted(_ snapshot: PetExpressionSnapshot) {
        guard !isShutDown else { return }
        let stamp = epoch
        inputs.deliverSnapshot { [weak self] in self?.receive(snapshot, emittedIn: stamp) }
    }

    private func receive(_ snapshot: PetExpressionSnapshot, emittedIn stamp: Int) {
        guard !isShutDown else { return }
        latest = snapshot
        guard isActive else { return }
        if stamp == epoch {
            if let cue = watcher.cue(for: snapshot, settings: inputs.settings(), now: inputs.now()) {
                offer(cue, priority: .watcher)
            }
        } else {
            // Emitted before this activation: like the snapshot the
            // activation rebaselined on, its events never react; it still
            // advances the baseline and is the newest data for the pose.
            watcher.absorb(snapshot, settings: inputs.settings())
        }
        refreshPose()
    }

    private func settingsChanged() {
        guard !isShutDown, isActive else { return }
        refreshPose()
    }

    /// Sends the current pose if it changed and re-evaluates it when its
    /// evidence expires or the data turns stale.
    private func refreshPose() {
        cancelTimer(.pose)
        guard isActive else { return }
        let now = inputs.now()
        let decision = Pet3DWatcherReducer.pose(snapshot: latest, settings: inputs.settings(), now: now)
        if decision.pose != sentPose {
            sentPose = decision.pose
            send(.setPose(decision.pose))
        }
        guard let recheckAt = decision.recheckAt else { return }
        let delay = min(max(recheckAt.timeIntervalSince(now), Self.minimumRecheckDelay), Self.maximumRecheckDelay)
        arm(.pose, after: delay) { $0.refreshPose() }
    }

    // MARK: Cues

    private func offer(_ cue: Pet3DCue, priority: Pet3DCuePriority) {
        guard isActive, !manualHeld, priority < .manual else { return }
        // Reduce Motion: decorative cues are dropped; verified watcher cues
        // reach the page, which shows them as a still glow only.
        if reducedMotion, priority < .watcher { return }
        guard let playing = arbiter.offer(cue, priority: priority, now: inputs.uptime()) else { return }
        // A cue replaces any pulse, including one still pending in the
        // bridge (it would otherwise be delivered after this cue).
        clearPulse()
        send(.playCue(cue))
        let serial = playing.serial
        arm(.cue, after: cue.duration) { director in
            // Expired natively: also cancel on the page. A still-pending cue
            // is replaced in its lane (latest wins); one already sent ends
            // by its own fixed deadline on the page, and the bridge still
            // follows it with this clear if it is unacknowledged or was
            // applied (otherwise the settled lane drops it).
            guard director.arbiter.finish(serial: serial) else { return }
            director.send(.playCue(nil))
        }
    }

    private func cancelCue(where matching: (Pet3DCuePriority) -> Bool) {
        guard arbiter.cancel(where: matching) else { return }
        cancelTimer(.cue)
        clearPulse()
        send(.playCue(nil))
    }

    // MARK: Proximity

    /// Samples only while the 3D pet is active (no Reduce Motion) and the
    /// desktop pet is shown and not occluded; otherwise no timer runs.
    private func updateProximitySampling() {
        guard !isShutDown else { return }
        if isActive, !reducedMotion, inputs.peer() != nil {
            guard !isTimerArmed(.proximity) else { return }
            sampleProximity()
            arm(.proximity, after: Pet3DProximityReducer.sampleInterval) { $0.updateProximitySampling() }
        } else {
            cancelTimer(.proximity)
            handle(proximity.sample(own: nil, peer: nil, now: inputs.uptime()))
            cancelCue { $0 == .proximity }
        }
    }

    private func sampleProximity() {
        guard isActive, let generation else { return }
        let own = host?.reactionPlacement(generation: generation)
        handle(proximity.sample(own: own, peer: inputs.peer(), now: inputs.uptime()))
    }

    private func handle(_ event: Pet3DProximityReducer.Event?) {
        switch event {
        case .encounter(let cue)?: offer(cue, priority: .proximity)
        case .separated?: cancelCue { $0 == .proximity }
        case nil: break
        }
    }

    // MARK: Keyboard activity

    private func updateKeyboardPolling() {
        guard !isShutDown else { return }
        if keyboardEnabled, !keyboardUnavailable, isActive, !reducedMotion {
            if !isTimerArmed(.keyboard) {
                keyboard.rebaseline()
                keyboardTick()
            }
        } else {
            stopKeyboard()
        }
        updateKeyboardStatus()
    }

    /// One sample (≤ 1 Hz). The first after a (re)start is a baseline.
    private func keyboardTick() {
        guard keyboardEnabled, !keyboardUnavailable, isActive, !reducedMotion else { return stopKeyboard() }
        switch keyboard.sample(at: inputs.uptime()) {
        case .unavailable:
            // Fail closed: stop and withdraw the opt-in (no implicit retry on
            // any lifecycle change); "unavailable" stays visible until the
            // user turns the option on again.
            keyboardUnavailable = true
            keyboardEnabled = false
            stopKeyboard()
            updateKeyboardStatus()
            return
        case .pulse:
            pulse()
        case .quiet:
            break
        }
        arm(.keyboard, after: Pet3DKeyboardPulseReducer.sampleInterval) { $0.keyboardTick() }
    }

    /// Dropped (not deferred) while anything above keyboard activity plays.
    private func pulse() {
        guard isActive, !manualHeld, !reducedMotion,
              !arbiter.isBusy(atOrAbove: .keyboard, now: inputs.uptime())
        else { return }
        pulseShown = true
        send(.setActivityPulse(true))
    }

    private func stopKeyboard() {
        cancelTimer(.keyboard)
        keyboard.rebaseline()
        clearPulse()
    }

    private func clearPulse() {
        guard pulseShown else { return }
        pulseShown = false
        send(.setActivityPulse(false))
    }

    private func updateKeyboardStatus() {
        let status: Pet3DKeyboardStatus
        if keyboardUnavailable {
            status = .unavailable
        } else if !keyboardEnabled {
            status = .off
        } else if isActive, !reducedMotion {
            status = .listening
        } else {
            status = .paused
        }
        if keyboardStatus != status { keyboardStatus = status }
    }

    // MARK: Plumbing

    private func send(_ command: Pet3DBridgeCommand) {
        guard let generation else { return }
        host?.reactionSend(command, generation: generation)
    }

    /// Whether a timer of `kind` is pending (no timer runs while inactive).
    func isTimerArmed(_ kind: TimerKind) -> Bool {
        timers[kind] != nil
    }

    private func cancelTimer(_ kind: TimerKind) {
        timers[kind]?.cancel()
        timers[kind] = nil
        timerSerials[kind, default: 0] &+= 1
    }

    /// Arms `kind` once; the callback runs only for the same epoch and
    /// serial (cancel, re-arm, pause and shutdown all invalidate it).
    private func arm(
        _ kind: TimerKind, after delay: TimeInterval, _ action: @escaping @MainActor (Pet3DReactionDirector) -> Void
    ) {
        cancelTimer(kind)
        let serial = timerSerials[kind, default: 0]
        let epoch = self.epoch
        timers[kind] = inputs.schedule(delay) { [weak self] in
            guard let self, !self.isShutDown, self.epoch == epoch, self.timerSerials[kind, default: 0] == serial
            else { return }
            self.timers[kind] = nil
            action(self)
        }
    }
}
