import AppKit
import CAMCore
import Combine
import SwiftUI

/// The shared activity input: the same resolver and snapshot as the header
/// pet (`PetHeaderButton.presentation`), plus when that input changes.
struct FloatingPetActivitySource {
    var presentation: @MainActor (Date) -> PetActivityPresentation
    var changes: AnyPublisher<Void, Never>
    /// Anonymous, already committed categories; absent for presentation-only sources.
    var rhythmSnapshot: @MainActor () -> PetExpressionSnapshot? = { nil }
    var completionReactions: @MainActor () -> Bool = { false }
    var reactionCooldown: @MainActor () -> TimeInterval = { PetVisualRhythm.cooldown }
    /// Ambient resting gap; nil (the default, and Discreet) means none.
    var ambientInterval: @MainActor () -> TimeInterval? = { nil }

    @MainActor
    static func model(_ model: AppModel) -> FloatingPetActivitySource {
        FloatingPetActivitySource(
            presentation: { [weak model] now in
                guard let model else {
                    return PetActivityResolver.resolve(frame: nil, generatedAt: nil, pollIntervalSeconds: 1, now: now)
                }
                return PetHeaderButton.presentation(model: model, now: now)
            },
            changes: model.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            rhythmSnapshot: { [weak model] in
                model.flatMap { PetHeaderButton.rhythmSnapshot(model: $0) }
            },
            completionReactions: { [weak model] in model?.petCompletionReactions ?? false },
            reactionCooldown: { [weak model] in model?.petReactionFrequency.cooldown ?? PetVisualRhythm.cooldown },
            ambientInterval: { [weak model] in model?.petReactionFrequency.ambientInterval }
        )
    }
}

/// Display/pointer input (injectable; the system one reads `NSScreen`).
struct FloatingPetScreens {
    var displays: @MainActor () -> [FloatingPetDisplay]
    var mainDisplayID: @MainActor () -> CGDirectDisplayID?
    var pointer: @MainActor () -> CGPoint

    static var system: FloatingPetScreens {
        FloatingPetScreens(
            displays: { NSScreen.screens.map { FloatingPetDisplay(screen: $0) } },
            mainDisplayID: { NSScreen.main.flatMap { FloatingPetDisplay(screen: $0).id } },
            pointer: { NSEvent.mouseLocation }
        )
    }
}

extension FloatingPetDisplay {
    @MainActor
    init(screen: NSScreen) {
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        self.init(id: number?.uint32Value, frame: screen.frame, visibleFrame: screen.visibleFrame)
    }
}

/// Starts a repeating main-actor tick; cancelling the result stops it.
typealias FloatingPetTicker = @MainActor (_ interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) -> AnyCancellable

enum FloatingPetClock {
    /// Re-resolves time-dependent activity (stale data, 10-minute expiry)
    /// while shown. Frame animation is SwiftUI's own and stops with the view.
    static let tickInterval: TimeInterval = 5
    /// Roaming steps (only while roaming may run; see the coordinator).
    static let roamInterval: TimeInterval = 1.0 / 15
    /// Pointer probe while shown (no event monitors or taps;
    /// it only reads the location and button state): fast near the pet,
    /// slower otherwise. Best effort, even near: polling can miss a pointer
    /// that reaches the sprite and presses within one interval, and that
    /// press goes to the app behind. The wide near zone switches ordinary
    /// approaches to the fast rate well before the pet; a brief pause over
    /// the pet before pressing is what makes a drag reliable.
    static let probeNearInterval: TimeInterval = 1.0 / 30
    static let probeFarInterval: TimeInterval = 0.1
    /// Pointer distance from the panel that switches to the near rate
    /// (with far-rate slack, approaches slower than ~1,450 pt/s switch to
    /// the near rate before reaching the panel).
    static let probeNearDistance: CGFloat = 160
    /// Timer slack for movement/probe ticks, as a fraction of the interval
    /// (10 ms at the far probe rate); the activity tick keeps its 1/5.
    static let motionToleranceFraction: Double = 0.1
    /// Shortest one-shot cue check (a deadline at or before now).
    static let cueCheckMinimumWait: TimeInterval = 0.05

    static var system: FloatingPetTicker {
        { interval, tick in
            Timer.publish(every: interval, tolerance: interval / 5, on: .main, in: .common)
                .autoconnect()
                .sink { _ in tick() }
        }
    }

    /// The system movement/probe ticker: like `system`, with tighter slack.
    static var motionSystem: FloatingPetTicker {
        { interval, tick in
            Timer.publish(every: interval, tolerance: interval * motionToleranceFraction, on: .main, in: .common)
                .autoconnect()
                .sink { _ in tick() }
        }
    }
}

/// Inputs for roaming and direct dragging, separate from the activity
/// clock (injectable; the system one uses timers, the workspace Reduce
/// Motion setting and the pressed-button state, with no event monitors).
struct FloatingPetMotionEnvironment {
    /// Movement/probe tick; independent of the 5 s activity `ticker`.
    var ticker: FloatingPetTicker
    var reduceMotion: @MainActor () -> Bool
    var reduceMotionChanges: AnyPublisher<Void, Never>
    /// The primary mouse button is down (read only, never consumed).
    var primaryButtonDown: @MainActor () -> Bool
    /// A value in the given range (roaming rests and destinations; the
    /// ambient cue's 3–10 s life, sampled once per cue).
    var random: @MainActor (ClosedRange<Double>) -> Double
    var roaming: FloatingPetRoamConfiguration = .standard

    static var system: FloatingPetMotionEnvironment {
        FloatingPetMotionEnvironment(
            ticker: FloatingPetClock.motionSystem,
            reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
            // Deferred: nothing is observed until roaming subscribes.
            reduceMotionChanges: Deferred {
                NSWorkspace.shared.notificationCenter
                    .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
                    .map { _ in () }
            }
            .eraseToAnyPublisher(),
            primaryButtonDown: { NSEvent.pressedMouseButtons & 1 != 0 },
            random: { Double.random(in: $0) }
        )
    }
}

/// The one on-screen surface (a panel in production, a fake in tests).
/// It exists only while the pet is shown; `close()` releases it entirely.
@MainActor
protocol FloatingPetSurface: AnyObject {
    func setFrame(_ frame: CGRect)
    func close()
    /// Whether the surface takes pointer events (false: every event passes
    /// through to the windows behind it). Starts false.
    func setCapturesPointer(_ captures: Bool)
}

extension FloatingPetSurface {
    func setCapturesPointer(_ captures: Bool) {}
}

/// Pointer callbacks from the surface (screen coordinates). The surface
/// sends them only while it captures the pointer and the press began on it;
/// the coordinator validates every call.
@MainActor
protocol FloatingPetInteraction: AnyObject {
    /// Returns whether a drag may start.
    func floatingPetDragBegan(at pointer: CGPoint) -> Bool
    func floatingPetDragMoved(to pointer: CGPoint)
    func floatingPetDragEnded(at pointer: CGPoint)
}

typealias FloatingPetSurfaceFactory = @MainActor (_ frame: CGRect, _ content: FloatingPetContent) -> FloatingPetSurface

/// What the floating view renders. Set only by the coordinator, except
/// `isOccluded`, which the panel reports (animation pauses while hidden
/// behind other windows, on a sleeping display or a locked screen).
@MainActor
final class FloatingPetContent: ObservableObject {
    @Published fileprivate(set) var sheet: PetSpriteSheet?
    /// Rest/health row, or directional running only during actual roaming.
    /// Factual activity remains private to the coordinator for roaming eligibility.
    @Published fileprivate(set) var state: PetAnimationState = .idle
    /// The cue shown first: a live event cue, else the optional ambient
    /// Idle cue (`PetVisualRhythm.displayedCue`).
    @Published fileprivate(set) var acknowledgment: PetVisualAcknowledgment?
    /// An ambient cue paused by the event cue, shifted to resume exactly at
    /// the event end (`PetVisualRhythm.resumingCue`).
    @Published fileprivate(set) var resumingCue: PetVisualAcknowledgment?
    @Published var isOccluded = false
    /// A drag of the sprite is in progress (mirrors the coordinator; read
    /// by the optional expression accents, which never show during a drag).
    @Published fileprivate(set) var isDragging = false
    /// Optional local-model accent, set only by `PetExpressionController`.
    @Published var expression: PetExpressionOverlay?
    /// Drag handler (the coordinator); not published.
    fileprivate(set) weak var interaction: FloatingPetInteraction?
}

/// Optional desktop mascot, off by default. While enabled and the selected
/// pet's sheet is decoded, one transparent, non-activating panel (never key
/// or main) shows the pet on one display, above ordinary app windows,
/// whether the menu-bar popover is open or closed.
///
/// - Shares `PetController`'s selected sheet (it only adds a sheet demand;
///   no extra store reads beyond that sheet, no network) and the header's
///   activity resolver and sprite view.
/// - Size: one of the bounded `FloatingPetSize` presets (default 96×104).
/// - Position: the default bottom-right corner, or the last dragged
///   position (display ID + normalized anchor, saved once per drag). The
///   saved display is used whenever it is connected; otherwise the display
///   under the pointer when enabled (else the main, then the first one),
///   retained while connected, at the default corner. The saved position is
///   kept for when its display returns. Re-placed on display changes.
/// - Direct dragging (always; there is no click-through mode, and the
///   retired `floatingPetClickThrough.v1` value is ignored): a pointer probe
///   (location and button state only; no monitors, taps or permissions)
///   lets the panel take the pointer only over the sprite's opaque blocks,
///   so the sprite can be dragged directly while transparent pixels and
///   background still pass clicks through. Polling is best effort: a press
///   made right as the pointer arrives can still reach the app behind. A
///   drag stays latched until release, is clamped to a display's visible
///   area, saves once at the end, and is cancelled (back to the saved/home
///   position) by display changes.
/// - Cues (`PetVisualRhythm`): a fresh verified event cue (3 s; start-to-
///   start cooldown 15/8/6 s) and, at Moderate/Frequent, an occasional
///   ambient Idle cue (life sampled once in 3–10 s from `motion.random`;
///   first 3 active seconds protected; a later event pauses it and it
///   resumes at the same elapsed time/frame after the event). They are
///   checked on the 5 s activity tick, activity/occlusion/hover/Reduce
///   Motion changes and one one-shot `ticker` check at the next cue
///   deadline (a held event's protection end, the event end or the ambient
///   end), which exists only while a cue is shown or held. Hidden,
///   occluded, hovered, dragged, busy, Reduce Motion or a new sheet clears
///   them at once (no resume); an actual roaming step clears ambient. Cues
///   never change status, placement, roaming eligibility or the event
///   cooldown (ambient).
/// - Roaming (opt-in): a transient horizontal walk near home on its own
///   movement tick, only while Copilot is idle and the pet is shown,
///   unoccluded, not hovered or dragged, no event cue plays, no import is
///   busy and Reduce Motion is off. Never persisted; `runningLeft`/
///   `runningRight` are shown only while it actually moves.
/// - While enabled, the pet-state and screen-parameters observers stay
///   active even while the panel is hidden, so a reconnected or resized
///   display (or a newly loaded sheet) shows it again; both are cancelled
///   on disable/shutdown.
/// - While hidden (disabled, no sheet, no usable display) there is no
///   panel, hosting view, clock, movement/probe tick or activity observer.
/// - `shutdown()` (called before the pets/model shut down) stops everything;
///   later callbacks are ignored.
@MainActor
final class FloatingPetCoordinator: ObservableObject, FloatingPetInteraction {
    /// Pointer travel before a press on the sprite becomes a drag.
    static let dragThreshold: CGFloat = 3

    @Published private(set) var isEnabled: Bool
    @Published private(set) var size: FloatingPetSize
    @Published private(set) var roams: Bool
    /// The dragged position; nil uses the default corner.
    @Published private(set) var savedPlacement: FloatingPetSavedPlacement?
    let content = FloatingPetContent()

    private let pets: PetController
    private let activity: FloatingPetActivitySource
    private let defaults: UserDefaults
    private let screens: FloatingPetScreens
    private let notificationCenter: NotificationCenter
    private let makeSurface: FloatingPetSurfaceFactory
    private let ticker: FloatingPetTicker
    private let now: @MainActor () -> Date
    private let motion: FloatingPetMotionEnvironment

    private var surface: FloatingPetSurface? {
        didSet {
            let showing = surface != nil
            if isShowing != showing { isShowing = showing }
        }
    }
    private(set) var surfaceFrame: CGRect?
    /// Default corner or saved anchor, before the roaming offset.
    private(set) var homeFrame: CGRect?
    private var homeVisibleFrame: CGRect?
    private(set) var retainedDisplayID: CGDirectDisplayID?
    /// Choose by pointer on the next placement (set when enabled).
    private var choosesByPointer = false
    private var petChanges: AnyCancellable?
    /// Enabled-scoped (not shown-scoped): recovers after all displays were lost.
    private var screenChanges: AnyCancellable?
    private var shownObservers: [AnyCancellable] = []
    private(set) var isShutDown = false

    /// Latest factual Copilot activity state; calm appearance cannot enable roaming.
    private var statusState: PetAnimationState = .idle
    private var rhythm = PetVisualRhythm()
    /// One-shot check at the rhythm's next deadline (only while a cue is
    /// shown or pending), on the activity `ticker`.
    private var cueCheck: AnyCancellable?
    private var cueCheckDeadline: Date?
    private(set) var roam = FloatingPetRoamState()
    private var roamTick: AnyCancellable?
    private var reduceMotionChanges: AnyCancellable?

    /// The surface currently takes pointer events (sprite hovered/dragged).
    private(set) var capturesPointer = false
    private var probeTick: AnyCancellable?
    private var probeIsNear = false
    /// Per-row masks for `maskImage` only (at most one per animated row).
    private var masks: [Int: FloatingPetOpacityMask?] = [:]
    private var maskImage: CGImage?

    private struct DragSession {
        let startPointer: CGPoint
        let startFrame: CGRect
        /// Displays read once at the start; a display change cancels.
        let displays: [FloatingPetDisplay]
        var display: FloatingPetDisplay
        var frame: CGRect
        var moved: Bool
    }
    private var drag: DragSession? {
        didSet {
            let dragging = drag != nil
            if content.isDragging != dragging { content.isDragging = dragging }
        }
    }

    init(
        pets: PetController,
        activity: FloatingPetActivitySource,
        defaults: UserDefaults = .standard,
        screens: FloatingPetScreens = .system,
        notificationCenter: NotificationCenter = .default,
        makeSurface: @escaping FloatingPetSurfaceFactory = { FloatingPetWindowSurface(frame: $0, content: $1) },
        ticker: @escaping FloatingPetTicker = FloatingPetClock.system,
        now: @escaping @MainActor () -> Date = { Date() },
        motion: FloatingPetMotionEnvironment = .system
    ) {
        self.pets = pets
        self.activity = activity
        self.defaults = defaults
        self.screens = screens
        self.notificationCenter = notificationCenter
        self.makeSurface = makeSurface
        self.ticker = ticker
        self.now = now
        self.motion = motion
        // Loading only; nothing is written at startup.
        isEnabled = FloatingPetPreference.loadEnabled(defaults: defaults)
        size = FloatingPetPreference.loadSize(defaults: defaults)
        // The retired floatingPetClickThrough.v1 value is deliberately ignored.
        // Every shown pet uses alpha-gated direct dragging, including upgrades.
        roams = FloatingPetPreference.loadRoams(defaults: defaults)
        savedPlacement = FloatingPetPreference.loadPlacement(defaults: defaults)
        content.interaction = self
        if isEnabled { activate() }
    }

    /// The panel is ordered in. Published on every actual panel creation
    /// or release (including display removal), for observers that must
    /// react to the surface itself rather than to its causes.
    @Published private(set) var isShowing = false
    /// A drag of the sprite is in progress.
    var isDragging: Bool { drag != nil }
    /// The movement tick is running (roaming may move the pet).
    var isRoaming: Bool { roamTick != nil }
    /// The pointer probe is running (alpha-gated direct dragging while shown).
    var isProbingPointer: Bool { probeTick != nil }

    /// Pet panel toggle; persists the choice.
    func setEnabled(_ value: Bool) {
        guard !isShutDown, value != isEnabled else { return }
        isEnabled = value
        FloatingPetPreference.saveEnabled(value, defaults: defaults)
        if value { activate() } else { deactivate() }
    }

    /// Persists the size; the saved anchor keeps the relative position.
    func setSize(_ value: FloatingPetSize) {
        guard !isShutDown, value != size else { return }
        size = value
        FloatingPetPreference.saveSize(value, defaults: defaults)
        drag = nil
        update()
    }

    /// Persists roaming; turning it off returns the pet to its home.
    func setRoams(_ value: Bool) {
        guard !isShutDown, value != roams else { return }
        roams = value
        FloatingPetPreference.saveRoams(value, defaults: defaults)
        if !value {
            stopRoaming()
            roam.reset()
        }
        update()
    }

    /// Forgets the dragged position (back to the default corner of the
    /// current display).
    func resetPosition() {
        guard !isShutDown, savedPlacement != nil else { return }
        savedPlacement = nil
        FloatingPetPreference.savePlacement(nil, defaults: defaults)
        drag = nil
        update()
    }

    /// Idempotent; does not change the stored preferences.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        deactivate()
    }

    // MARK: - Drag (FloatingPetInteraction)

    func floatingPetDragBegan(at pointer: CGPoint) -> Bool {
        guard !isShutDown, isEnabled, surface != nil, drag == nil,
              let frame = surfaceFrame, let visible = homeVisibleFrame,
              pointer.x.isFinite, pointer.y.isFinite else { return false }
        let displays = screens.displays()
        let current = displays.first { $0.id == retainedDisplayID && FloatingPetPlacement.fits(frame.size, in: $0.visibleFrame) }
            ?? FloatingPetDisplay(id: retainedDisplayID, frame: visible, visibleFrame: visible)
        drag = DragSession(
            startPointer: pointer, startFrame: frame, displays: displays,
            display: current, frame: frame, moved: false
        )
        setCapturesPointer(true)
        updateRoaming()
        return true
    }

    func floatingPetDragMoved(to pointer: CGPoint) {
        guard !isShutDown, surface != nil, var session = drag else { return }
        if !session.moved {
            let dx = pointer.x - session.startPointer.x, dy = pointer.y - session.startPointer.y
            guard dx.isFinite, dy.isFinite, (dx * dx + dy * dy).squareRoot() >= Self.dragThreshold else { return }
            session.moved = true
        }
        if let step = FloatingPetPlacement.dragged(
            startFrame: session.startFrame, startPointer: session.startPointer, pointer: pointer,
            displays: session.displays, current: session.display
        ) {
            session.display = step.display
            session.frame = step.frame
            drag = session
            applyFrame(step.frame)
        } else {
            drag = session
        }
    }

    func floatingPetDragEnded(at pointer: CGPoint) {
        finishDrag(at: pointer)
    }

    // MARK: - Internals

    private func activate() {
        retainedDisplayID = nil
        choosesByPointer = true
        // objectWillChange precedes the mutation; read it on the next turn.
        petChanges = pets.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
        screenChanges = notificationCenter.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.screensChanged() }
        pets.setFloatingSheetDemand(true)
        update()
    }

    private func deactivate() {
        petChanges?.cancel()
        petChanges = nil
        screenChanges?.cancel()
        screenChanges = nil
        hide()
        retainedDisplayID = nil
        choosesByPointer = false
        pets.setFloatingSheetDemand(false)
    }

    /// Display geometry may be stale: cancel a drag (nothing saved), then
    /// re-place from the saved/home position.
    private func screensChanged() {
        drag = nil
        update()
    }

    /// Re-evaluates visibility and placement from current state.
    private func update() {
        guard !isShutDown, isEnabled else {
            hide()
            return
        }
        let available = pets.floatingSheet
        guard FloatingPetPolicy.isVisible(enabled: isEnabled, hasSheet: available != nil),
              let sheet = available, let target = placement() else {
            hide()
            return
        }
        let sheetChanged = content.sheet?.image !== sheet.image
        if sheetChanged { content.sheet = sheet }
        if homeFrame != target.frame || homeVisibleFrame != target.visibleFrame {
            // New home (display, size or anchor): roaming restarts from it.
            roam.reset()
        }
        homeFrame = target.frame
        homeVisibleFrame = target.visibleFrame
        refreshActivity(allowAcknowledgment: !sheetChanged)
        let frame = drag?.frame ?? displayedFrame() ?? target.frame
        if surface != nil {
            applyFrame(frame)
        } else {
            surfaceFrame = frame
            surface = makeSurface(frame, content)
            startShownObservers()
        }
        updatePointerProbe()
        updateRoaming()
    }

    private func placement() -> FloatingPetTarget? {
        let displays = screens.displays()
        let petSize = size.points
        if let saved = FloatingPetPlacement.savedTarget(displays: displays, saved: savedPlacement, size: petSize) {
            retainedDisplayID = saved.displayID
            choosesByPointer = false
            return saved
        }
        let pointer = choosesByPointer ? screens.pointer() : nil
        guard let target = FloatingPetPlacement.target(
            displays: displays, retained: retainedDisplayID,
            pointer: pointer, main: screens.mainDisplayID(), size: petSize
        ) else { return nil }
        retainedDisplayID = target.displayID
        choosesByPointer = false
        return target
    }

    /// Home shifted by the transient roaming offset, kept inside the area.
    private func displayedFrame() -> CGRect? {
        guard let home = homeFrame else { return nil }
        guard roam.offset != 0, let visible = homeVisibleFrame else { return home }
        return FloatingPetPlacement.clamp(home.offsetBy(dx: roam.offset, dy: 0), into: visible) ?? home
    }

    private func applyFrame(_ frame: CGRect?) {
        guard let surface, let frame, frame != surfaceFrame else { return }
        surfaceFrame = frame
        surface.setFrame(frame)
    }

    private func refreshActivity(allowAcknowledgment: Bool = true) {
        guard !isShutDown else { return }
        let date = now()
        statusState = activity.presentation(date).state
        let canAnimate = allowAcknowledgment && surface != nil && !content.isOccluded
            && drag == nil && !capturesPointer && !pets.isBusy && !motion.reduceMotion()
        rhythm.observe(
            activity.rhythmSnapshot(), factualState: statusState,
            completionReactions: activity.completionReactions(),
            canAnimate: canAnimate,
            now: date, reactionCooldown: activity.reactionCooldown()
        )
        // Ambient runs on these same refreshes; never during an actual roaming step.
        rhythm.observeAmbient(
            interval: activity.ambientInterval(), factualState: statusState,
            canAnimate: canAnimate && roam.locomotion == nil, now: date,
            random: { self.motion.random($0) }
        )
        publishCue()
        applyDisplayedState()
        scheduleCueCheck(now: date)
    }

    /// Keeps at most one one-shot check at the rhythm's next deadline, so a
    /// held event's 3 s handoff, the event end and the return to rest do not
    /// wait for the 5 s tick (the resumed ambient itself needs no check).
    private func scheduleCueCheck(now date: Date) {
        let deadline = surface == nil || isShutDown ? nil : rhythm.nextDeadline(after: date)
        guard deadline != cueCheckDeadline else { return }
        cancelCueCheck()
        guard let deadline else { return }
        cueCheckDeadline = deadline
        // Floor against zero-length or churning timers.
        let wait = max(deadline.timeIntervalSince(date), FloatingPetClock.cueCheckMinimumWait)
        cueCheck = ticker(wait) { [weak self] in
            guard let self, self.cueCheckDeadline == deadline else { return }
            self.cancelCueCheck()
            guard self.surface != nil else { return }
            self.activityChanged()
        }
    }

    private func cancelCueCheck() {
        let check = cueCheck
        cueCheck = nil
        cueCheckDeadline = nil
        check?.cancel()
    }

    private func publishCue() {
        let cue = rhythm.displayedCue
        if content.acknowledgment != cue { content.acknowledgment = cue }
        let resuming = rhythm.resumingCue
        if content.resumingCue != resuming { content.resumingCue = resuming }
    }

    private func activityChanged() {
        refreshActivity()
        updateRoaming()
    }

    private func applyDisplayedState() {
        let state = roam.locomotion?.animationState ?? PetVisualRhythm.restState(for: statusState)
        if content.state != state { content.state = state }
    }

    private func startShownObservers() {
        shownObservers = [
            ticker(FloatingPetClock.tickInterval) { [weak self] in
                guard let self, self.surface != nil else { return }
                self.activityChanged()
            },
            activity.changes
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, self.surface != nil else { return }
                    self.activityChanged()
                },
            content.$isOccluded
                .dropFirst()
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, self.surface != nil else { return }
                    self.activityChanged()
                }
        ]
    }

    private func hide() {
        rhythm.suspend()
        rhythm.resetAmbient()
        cancelCueCheck()
        content.acknowledgment = nil
        content.resumingCue = nil
        drag = nil
        stopPointerProbe()
        stopRoaming()
        roam.reset()
        reduceMotionChanges?.cancel()
        reduceMotionChanges = nil
        let observers = shownObservers
        shownObservers = []
        observers.forEach { $0.cancel() }
        let current = surface
        surface = nil
        surfaceFrame = nil
        homeFrame = nil
        homeVisibleFrame = nil
        capturesPointer = false
        current?.close()
        content.sheet = nil
        masks = [:]
        maskImage = nil
    }

    // MARK: Drag

    /// Applies the final pointer, then saves the position once (only after
    /// a real move) and re-derives home from it.
    private func finishDrag(at pointer: CGPoint) {
        guard drag != nil else { return }
        floatingPetDragMoved(to: pointer)
        guard let session = drag else { return }
        drag = nil
        if session.moved,
           let anchor = FloatingPetPlacement.anchor(of: session.frame, in: session.display.visibleFrame) {
            let placement = FloatingPetSavedPlacement(displayID: session.display.id, anchor: anchor)
            savedPlacement = placement
            FloatingPetPreference.savePlacement(placement, defaults: defaults)
            retainedDisplayID = session.display.id
            choosesByPointer = false
            // The released frame is the new home: drop the old transient
            // offset even when the (clamped) home is unchanged, so `update()`
            // shows the pet exactly there. Reset also restarts the initial
            // rest, so it never walks or catches up right after release.
            roam.reset()
        }
        update()
    }

    // MARK: Roaming

    private var mayRoam: Bool {
        guard roams, !isShutDown, isEnabled, surface != nil, drag == nil, !capturesPointer,
              statusState == .idle, !content.isOccluded, !pets.isBusy,
              rhythm.acknowledgment?.state(at: now()) == nil,
              let home = homeFrame, let visible = homeVisibleFrame,
              FloatingPetPlacement.fits(home.size, in: visible) else { return false }
        return !motion.reduceMotion()
    }

    private func updateRoaming() {
        // Reuse the existing display-options observer for cues even with wandering off.
        let observesReduceMotion = surface != nil && !isShutDown
        if observesReduceMotion, reduceMotionChanges == nil {
            reduceMotionChanges = motion.reduceMotionChanges
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.activityChanged() }
        } else if !observesReduceMotion {
            reduceMotionChanges?.cancel()
            reduceMotionChanges = nil
        }
        guard mayRoam else {
            stopRoaming()
            return
        }
        guard roamTick == nil else { return }
        roamTick = motion.ticker(FloatingPetClock.roamInterval) { [weak self] in self?.stepRoam() }
    }

    /// Pauses (offset kept, no catch-up on resume) and shows the status.
    private func stopRoaming() {
        let tick = roamTick
        roamTick = nil
        tick?.cancel()
        roam.pause()
        applyDisplayedState()
    }

    private func stepRoam() {
        guard roamTick != nil else { return }
        guard mayRoam, let home = homeFrame, let visible = homeVisibleFrame else {
            updateRoaming()
            return
        }
        let range = FloatingPetRoamState.offsetRange(
            home: home, visibleFrame: visible, halfRange: motion.roaming.halfRange
        )
        roam.step(now: now(), range: range, configuration: motion.roaming, random: { self.motion.random($0) })
        if roam.locomotion != nil, rhythm.ambient != nil {
            // Actual walking is an immediate suppression for ambient (no resume).
            rhythm.resetAmbient()
            publishCue()
        }
        applyDisplayedState()
        applyFrame(displayedFrame())
    }

    // MARK: Pointer probe (alpha-gated direct dragging)

    private func updatePointerProbe() {
        guard !isShutDown, isEnabled, surface != nil else {
            stopPointerProbe()
            setCapturesPointer(false)
            return
        }
        guard probeTick == nil else { return }
        scheduleProbe(near: false)
        probePointer()
    }

    private func stopPointerProbe() {
        let tick = probeTick
        probeTick = nil
        probeIsNear = false
        tick?.cancel()
    }

    private func scheduleProbe(near: Bool) {
        probeTick?.cancel()
        probeIsNear = near
        probeTick = motion.ticker(near ? FloatingPetClock.probeNearInterval : FloatingPetClock.probeFarInterval) {
            [weak self] in self?.probePointer()
        }
    }

    /// Takes the pointer only over the sprite's opaque blocks. A press that
    /// starts elsewhere never acquires it; an ongoing drag keeps it until
    /// release (a missed mouse-up ends the drag here).
    private func probePointer() {
        guard probeTick != nil, surface != nil, surfaceFrame != nil else { return }
        let pointer = screens.pointer()
        let buttonDown = motion.primaryButtonDown()
        if drag != nil {
            if buttonDown {
                setCapturesPointer(true)
                return
            }
            finishDrag(at: pointer)
            guard probeTick != nil, surface != nil else { return }
        }
        guard let frame = surfaceFrame else { return }
        let captures = (!buttonDown || capturesPointer) && hitsSprite(pointer, in: frame)
        setCapturesPointer(captures)
        let near = Self.distance(from: pointer, to: frame) <= FloatingPetClock.probeNearDistance
        if near != probeIsNear, probeTick != nil { scheduleProbe(near: near) }
    }

    private func setCapturesPointer(_ captures: Bool) {
        guard captures != capturesPointer else { return }
        capturesPointer = captures
        surface?.setCapturesPointer(captures)
        refreshActivity()
        updateRoaming()
    }

    private func hitsSprite(_ pointer: CGPoint, in frame: CGRect) -> Bool {
        let date = now()
        let row = !motion.reduceMotion() && !content.isOccluded
            ? content.acknowledgment?.state(at: date) ?? content.resumingCue?.state(at: date) ?? content.state
            : content.state
        guard FloatingPetPlacement.contains(frame, pointer), let sheet = content.sheet,
              let mask = mask(for: sheet, state: row) else { return false }
        return mask.contains(CGPoint(x: pointer.x - frame.minX, y: pointer.y - frame.minY), in: frame.size)
    }

    private func mask(for sheet: PetSpriteSheet, state: PetAnimationState) -> FloatingPetOpacityMask? {
        if maskImage !== sheet.image {
            masks = [:]
            maskImage = sheet.image
        }
        if let cached = masks[state.row] { return cached }
        let made = FloatingPetOpacityMask.make(sheet: sheet, state: state)
        masks[state.row] = .some(made)
        return made
    }

    private static func distance(from point: CGPoint, to frame: CGRect) -> CGFloat {
        guard point.x.isFinite, point.y.isFinite else { return .infinity }
        let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
        let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}
