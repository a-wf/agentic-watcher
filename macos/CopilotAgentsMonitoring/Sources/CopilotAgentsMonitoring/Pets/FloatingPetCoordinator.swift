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
    var minimumReactionDuration: @MainActor () -> TimeInterval = { PetReactionDuration.standard }
    /// Ambient resting gap; nil (the default, and Discreet) means none.
    var ambientInterval: @MainActor () -> TimeInterval? = { nil }
    /// Frequent: with wandering on, the desktop pet's resting life becomes
    /// companion life (see `FloatingPetCoordinator`); false by default.
    var wandersOften: @MainActor () -> Bool = { false }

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
            minimumReactionDuration: { [weak model] in model?.petMinimumReactionDuration ?? PetReactionDuration.standard },
            ambientInterval: { [weak model] in model?.petReactionFrequency.ambientInterval },
            wandersOften: { [weak model] in model?.petReactionFrequency.wandersOften ?? false }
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
    /// ambient cue's 3–10 s life, sampled once per cue; the companion
    /// walk/Idle draw in 0...1, once per opportunity).
    var random: @MainActor (ClosedRange<Double>) -> Double
    var roaming: FloatingPetRoamConfiguration = .standard
    /// Purely visual pickup/sway/landing timing (`FloatingPetDragMotion`);
    /// its dates come from the coordinator's injected `now`.
    var dragMotion: FloatingPetDragMotionConfiguration = .standard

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
/// the coordinator validates every call (a press must also hit the sprite's
/// opaque pixels as drawn at that moment, not only a stale capture).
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
    /// The cue shown first: a running Actions preview, else the Oops for
    /// rapid clicks, else a live event cue (or a local-model pose when no
    /// event cue shows), else the optional ambient Idle cue or gesture
    /// (`PetVisualRhythm.displayedCue`).
    @Published fileprivate(set) var acknowledgment: PetVisualAcknowledgment?
    /// An ambient cue paused by the event cue, shifted to resume exactly at
    /// the event end (`PetVisualRhythm.resumingCue`), or a local-model pose
    /// held to start exactly when the event cue ends.
    @Published fileprivate(set) var resumingCue: PetVisualAcknowledgment?
    /// Small drawing for `acknowledgment` (nil: none; never for ambient,
    /// walks or rest). It restates the cue's already established context.
    @Published fileprivate(set) var cueMark: PetCueMark?
    /// Small drawing for `resumingCue` (a held local-model pose only).
    @Published fileprivate(set) var resumingMark: PetCueMark?
    @Published var isOccluded = false
    /// A drag of the sprite is in progress (mirrors the coordinator; read
    /// by the optional expression accents, which never show during a drag).
    @Published fileprivate(set) var isDragging = false
    /// The press became an actual drag (moved past the threshold). Cues are
    /// hidden only then, so a click does not blank the Oops it may extend.
    @Published fileprivate(set) var isCarried = false
    /// Purely visual pickup/sway/landing motion of the sprite (nil at rest,
    /// under Reduce Motion and while occluded). The view and the pointer
    /// mask evaluate the same transform from it; the panel never moves for it.
    @Published fileprivate(set) var dragMotion: FloatingPetDragMotion?
    /// Optional local-model accent shown now (`expression(at:)` on the
    /// content's clock). Set only by `PetExpressionController`.
    var expression: PetExpressionOverlay? {
        get { expression(at: clock()) }
        set { accent = newValue }
    }
    /// The accent set by `PetExpressionController`.
    @Published private var accent: PetExpressionOverlay?
    /// A Focus target paired with the local-model pose `pairedCue` (held or
    /// playing; set only by the coordinator). It is part of the pose's own
    /// timeline: shown exactly while that pose is, so a late handoff check
    /// can never leave the pose rendered without its target.
    @Published fileprivate(set) var pairedTarget: PetExpressionOverlay?
    @Published fileprivate(set) var pairedCue: PetVisualAcknowledgment?
    /// The coordinator's clock (for `expression`).
    fileprivate(set) var clock: @MainActor () -> Date = { Date() }

    /// The accent to draw at `date`: the paired target while its pose plays
    /// (it outranks any older accent), else the controller's accent. The
    /// pair's own target never outlives its pose: from the shared expiry on
    /// (or before the pose starts) it is not drawn, even if the cleanup that
    /// clears it has not run yet; an older, unrelated accent is unaffected.
    func expression(at date: Date) -> PetExpressionOverlay? {
        if let target = pairedTarget, let cue = pairedCue {
            if cue.state(at: date) != nil { return target }
            if accent?.id == target.id { return nil }
        }
        return accent
    }

    /// When `expression(at:)` may change without a publish (pose start/end).
    var expressionDates: [Date] {
        guard pairedTarget != nil, let cue = pairedCue else { return [] }
        return [cue.startedAt, cue.startedAt.addingTimeInterval(cue.duration)]
    }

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
///   position) by display changes. A purely visual `FloatingPetDragMotion`
///   (pickup squash, bounded sway, on-the-spot landing) transforms only the
///   drawn sprite inside the panel; the mask undoes it. Reduce Motion,
///   occlusion, hide, a new sheet/size/display/position, an Actions
///   preview or a new drag drop it at once; it adds no timer.
/// - Cues (`PetVisualRhythm`): a fresh verified event cue (3–30 s; start-to-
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
///   cooldown (ambient). With the shared `idleLease`, an Idle life (interval
///   or companion opportunity) is not started while the header pet's Idle
///   life runs or is paused: an interval one waits for a later check, a
///   companion opportunity's Idle life waits on the movement tick
///   (`deferredIdleLife`; dropped like a cleared life if roaming stops or
///   any other rule refuses it). The
///   desktop Idle life is reported to the lease after every publication and
///   released on hide/shutdown. Gestures, event cues, poses and walks are
///   never held back by it.
/// - Roaming (opt-in): a transient 2D walk near home (left/right, up/down
///   and diagonals; straight lines at one constant speed per walk, 1×,
///   1.5× or 2× of 16 pt/s drawn once; the baseline walk's duration, raised
///   to the user's shortest walk (`minimumWalkDuration`, 2–10 s, default
///   3 s), so faster walks go farther in the same time; at most 240 pt
///   horizontally and 160 pt vertically from home, always inside the
///   display's visible area: without room for the drawn speed over the
///   whole duration it turns or walks at a lower multiplier — the duration
///   is never shortened — never leaving it) on its own movement tick, only while Copilot
///   is idle and the pet is shown, unoccluded, not hovered or dragged, no
///   event cue, Oops or local-model pose plays, no import is busy and Reduce
///   Motion is off. Never persisted; `runningLeft`/`runningRight` are shown
///   only while it actually moves (facing follows the horizontal part; a
///   vertical walk keeps the last facing — there are no up/down rows).
///   With resting life on (Moderate/Frequent), a finished walk may end with
///   one short spontaneous gesture (2 cycles): a wave at most once per
///   45–90 s or a hop at most once per 90–180 s (first gaps from when the
///   pet is shown at their lower bounds, then sampled; when both are due the
///   one due longest first; at least 20 s between any two gestures), started
///   through the rhythm's ambient rules (`startAmbientLife(gesture:)`).
///   Outside companion life (wandering off, or on at Moderate) a due wave or
///   hop also replaces the next interval Idle life on the existing ambient
///   checks (`observeAmbient(gesture:)`; no new timer). Logged as a gesture — never
///   as a completion or a request for attention. A hop shows the stars like
///   every jump; a wave its greeting strokes; never the exclamation mark.
/// - Clicks: 4 quick clicks (each press ≤ 0.5 s without moving 3 pt,
///   released on the sprite's own mouse-up) within 2 s play the Oops row
///   once (2 cycles) with a small drop-and-flame drawing; then 10 s of
///   cooldown during which clicks do not count. Drags, holds, hover, a
///   pointer leaving the sprite, a missed mouse-up or clicks elsewhere never
///   count and reset the sequence. It is the user's interaction, never an
///   error (no verified error record exists), and is logged as such. It
///   outranks event cues (which are consumed meanwhile, never replayed) and
///   is cut by hiding, occlusion, Reduce Motion, a busy import, a drag, a
///   health row or a new sheet.
/// - Local-model poses (`PetModelAnimationSink`): a validated, fresh
///   choice from `PetExpressionController` plays its row for 3 s with its
///   drawing — after an event cue that is showing (held exactly until its
///   end, if still within the request's freshness), never over an Actions
///   preview, an Oops, hover/drag, a health row, Reduce Motion, occlusion or
///   a busy import; a later fresh event cue cuts it. Ambient and wandering
///   wait meanwhile. Nothing here runs without a model.
/// - Drawings (`PetCueMark`, `FloatingPetGraffiti.swift`): Work laptop,
///   Review magnifier, Wait bubble, Jump stars (every jump shown: verified
///   completion, model pose, spontaneous hop, preview; stars never imply a
///   completion), yellow Wave greeting strokes (spontaneous wave, preview),
///   Oops Apple splashes/fire emoji swapping sides every 0.6 s.
///   The attention mark is reserved for a verified request
///   for action, which no source provides yet, so it is never shown (not
///   with Wave, live or previewed). Drawn inside the panel,
///   never hit-tested (the pointer mask is the sprite's), hidden with their
///   cue; none for walks, rest or an Idle life.
/// - Companion life (roaming on at Frequent; `wandersOften`): the movement
///   tick becomes the single resting-life clock and the rhythm's 20 s
///   interval start is off. After each visible 6–10 s rest, one opportunity
///   draws once: about half the time a short walk near home (directional
///   rows only while moving), otherwise the existing Idle life
///   (`startAmbientLife`, 3–10 s); then rest again. It also runs while
///   factual Working rests on Idle (never startup/stale/paused health rows),
///   under every other roaming guard. A fresh event cue pauses it: a walk
///   stops in place and continues to the same destination after the 3 s
///   cue (no catch-up, no new draw); an Idle life resumes at its elapsed
///   time as before. Suppressed events never replay; a cleared Idle life
///   only leads to a new rest.
/// - Actions (`FloatingPetActions.swift`): a Pets-page press plays one of
///   the nine verified rows for exactly 3 s (`playAction`), only while the
///   pet is shown and could animate, its health is not startup/stale/paused,
///   no event cue is playing and no other preview runs (no queue). It then
///   outranks automatic life: roaming pauses, ambient is cleared and events
///   arriving meanwhile are consumed without a cue (never replayed; cooldown
///   untouched). Run left/right move the pet on the current display with a
///   transient shift (clamped; stops at an edge; never persisted, dropped on
///   hide, drag, a new home or Reset Position/wandering off); other rows play
///   in place. Any immediate suppression ends it for good. It uses the
///   activity `ticker` for its end and the movement tick only while running
///   (roaming's tick is stopped meanwhile: one movement tick at a time). In
///   companion life, when it ends the pet starts over with a fresh 6–10 s
///   rest where it stands (`restartCompanionLife`): the wandering offset
///   joins the transient shift, nothing interrupted is resumed.
/// - While enabled, the pet-state and screen-parameters observers stay
///   active even while the panel is hidden, so a reconnected or resized
///   display (or a newly loaded sheet) shows it again; both are cancelled
///   on disable/shutdown.
/// - While hidden (disabled, no sheet, no usable display) there is no
///   panel, hosting view, clock, movement/probe tick or activity observer.
/// - `shutdown()` (called before the pets/model shut down) stops everything;
///   later callbacks are ignored.
/// - Activity log (optional `activityLog`, surface "Desktop pet"): the
///   rhythm's actual decisions (`PetVisualRhythm.reportsTransitions`), walk
///   start/pause/resume/finish/abandon (phase changes this coordinator
///   makes; no position or destination) and Actions start/finish/early end
///   or refusal, spontaneous gestures, the Oops for clicks (origin
///   "Clicks", never an error) and local-model poses (held/started/not
///   shown), each at the transition with the reason the existing rules
///   took it for (`unknown` when not proven). Recording never changes a
///   decision and adds no timer, tick or check.
@MainActor
final class FloatingPetCoordinator: ObservableObject, FloatingPetInteraction, PetModelAnimationSink {
    /// Pointer travel before a press on the sprite becomes a drag.
    static let dragThreshold: CGFloat = 3

    @Published private(set) var isEnabled: Bool
    @Published private(set) var size: FloatingPetSize
    @Published private(set) var roams: Bool
    /// The user's shortest walk, seconds (`FloatingPetWalkDuration.range`;
    /// default 3): shorter planned walks are stretched to it.
    @Published private(set) var minimumWalkDuration: TimeInterval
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
    private let activityLog: PetActivityLogStore?
    /// Shared with the header pet: Idle lives of the two never overlap.
    private let idleLease: PetAmbientIdleLease?

    private var surface: FloatingPetSurface? {
        didSet {
            let showing = surface != nil
            if isShowing != showing { isShowing = showing }
        }
    }
    private(set) var surfaceFrame: CGRect?
    /// Default corner or saved anchor (plus any transient Actions run shift),
    /// before the roaming offset.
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
    /// Companion life: the Idle life this opportunity drew waits (the roam
    /// stays `living`) only because the header pet's Idle life is running
    /// or paused; it starts on the first movement tick the lease allows.
    /// At most one, never replayed: any other refusal, roaming stopping
    /// (guards, hover/drag, event cue, hide, Reduce Motion…), a reset or
    /// leaving companion life drops it, and the next rest follows as for a
    /// cleared Idle life.
    private(set) var deferredIdleLife = false
    private var roamTick: AnyCancellable?
    private var reduceMotionChanges: AnyCancellable?

    /// The surface currently takes pointer events (sprite hovered/dragged).
    private(set) var capturesPointer = false
    private var probeTick: AnyCancellable?
    private var probeIsNear = false
    /// Per-row masks for `maskImage` only (at most one per animated row).
    private var masks: [Int: FloatingPetOpacityMask?] = [:]
    private var maskImage: CGImage?

    /// The Actions preview playing now (published at start/end only).
    @Published private(set) var playingAction: PetAnimationState?
    private var manualAction: FloatingPetManualAction?
    private var manualGeneration: UInt64 = 0
    /// One-shot end check (activity `ticker`) and Run movement tick.
    private var manualEnd: AnyCancellable?
    private var manualTick: AnyCancellable?
    /// Transient horizontal shift left by a Run action (never persisted).
    private var manualShift: CGFloat = 0
    /// Transient vertical shift (a 2D wandering offset folded in when an
    /// Actions preview starts or ends; never persisted).
    private var manualShiftY: CGFloat = 0

    /// The Oops played for rapid clicks (nil when none).
    private(set) var interactionCue: PetVisualAcknowledgment?
    private var clickCounter = FloatingPetClickCounter()
    /// A local-model pose, held behind an event cue or playing.
    private struct ModelCue {
        let animation: PetModelAnimation
        let cue: PetVisualAcknowledgment
        let liveTokens: [UInt64]
        /// Its start was logged (a held pose logs when it starts).
        var announced: Bool
        /// A Focus accent paired with it: told when the pose really starts
        /// and when it is removed (see `PetModelAnimationPairing`).
        let pairing: PetModelAnimationPairing?
    }
    private var modelCue: ModelCue?
    /// Earliest next spontaneous hop / wave (nil: not sampled yet; both
    /// reset on hide).
    private var gestureNotBefore: Date?
    private var waveNotBefore: Date?
    /// Placement target (default corner or saved anchor) without any shift.
    private var placedHomeFrame: CGRect?

    private struct DragSession {
        /// When the press began (a click is a short press without a move).
        let pressedAt: Date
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
            let carried = drag?.moved == true
            if content.isCarried != carried { content.isCarried = carried }
            // A drag that ends without a release (cancelled) drops its motion.
            if drag == nil, dragMotion?.releasedAt == nil { cancelDragMotion() }
        }
    }
    /// Visual drag motion (see `FloatingPetDragMotion`), mirrored to `content`.
    private var dragMotion: FloatingPetDragMotion? {
        didSet {
            if content.dragMotion != dragMotion { content.dragMotion = dragMotion }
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
        motion: FloatingPetMotionEnvironment = .system,
        activityLog: PetActivityLogStore? = nil,
        idleLease: PetAmbientIdleLease? = nil
    ) {
        self.pets = pets
        self.activityLog = activityLog
        self.idleLease = idleLease
        rhythm = PetVisualRhythm(reportsTransitions: activityLog != nil)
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
        minimumWalkDuration = FloatingPetPreference.loadMinimumWalkDuration(defaults: defaults)
        savedPlacement = FloatingPetPreference.loadPlacement(defaults: defaults)
        content.interaction = self
        content.clock = now
        if isEnabled { activate() }
    }

    /// The panel is ordered in. Published on every actual panel creation
    /// or release (including display removal), for observers that must
    /// react to the surface itself rather than to its causes.
    @Published private(set) var isShowing = false
    /// A drag of the sprite is in progress.
    var isDragging: Bool { drag != nil }
    /// The visual drag motion transform shown now (identity at rest).
    func dragMotionTransform(at date: Date) -> CGAffineTransform {
        guard let dragMotion, dragMotionAllowed else { return .identity }
        return dragMotion.transform(at: date)
    }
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
        cancelDragMotion()
        update()
    }

    /// Persists roaming; turning it off returns the pet to its home.
    func setRoams(_ value: Bool) {
        guard !isShutDown, value != roams else { return }
        roams = value
        FloatingPetPreference.saveRoams(value, defaults: defaults)
        if !value {
            stopRoaming(reason: nil)
            resetRoam(reason: .settingChanged)
            // Back home also from an Actions run shift (ends a preview).
            endManualAction(reason: .settingChanged)
            manualShift = 0
            manualShiftY = 0
        }
        update()
    }

    /// Persists the shortest walk duration (clamped to
    /// `FloatingPetWalkDuration.range`; non-finite values are ignored). It
    /// applies from the next planned walk: a walk under way, moving or
    /// paused, keeps its planned duration and speed.
    func setMinimumWalkDuration(_ value: TimeInterval) {
        guard !isShutDown, value.isFinite else { return }
        let clamped = FloatingPetPreference.clampedMinimumWalkDuration(value)
        guard clamped != minimumWalkDuration else { return }
        minimumWalkDuration = clamped
        FloatingPetPreference.saveMinimumWalkDuration(clamped, defaults: defaults)
    }

    /// Forgets the dragged position (back to the default corner of the
    /// current display).
    func resetPosition() {
        guard !isShutDown, savedPlacement != nil else { return }
        savedPlacement = nil
        FloatingPetPreference.savePlacement(nil, defaults: defaults)
        drag = nil
        cancelDragMotion()
        endManualAction(reason: .placementChanged)
        manualShift = 0
        manualShiftY = 0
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
        // The capture is a probe-time latch (polled): a press delivered while
        // it is still set but landing on transparent pixels of the row shown
        // *now* is not a press on the sprite — no drag, no click. The capture
        // is dropped at once so the next press passes through again.
        guard hitsSprite(pointer, in: frame) else {
            setCapturesPointer(false)
            return false
        }
        let displays = screens.displays()
        let current = displays.first { $0.id == retainedDisplayID && FloatingPetPlacement.fits(frame.size, in: $0.visibleFrame) }
            ?? FloatingPetDisplay(id: retainedDisplayID, frame: visible, visibleFrame: visible)
        // A drag ends any Actions preview at once (never resumed), and any
        // landing still playing (the new pickup starts from rest).
        endManualAction(reason: .pointer)
        cancelDragMotion()
        drag = DragSession(
            pressedAt: now(), startPointer: pointer, startFrame: frame, displays: displays,
            display: current, frame: frame, moved: false
        )
        setCapturesPointer(true)
        updateRoaming()
        return true
    }

    func floatingPetDragMoved(to pointer: CGPoint) {
        guard !isShutDown, surface != nil, var session = drag else { return }
        let date = now()
        if !session.moved {
            let dx = pointer.x - session.startPointer.x, dy = pointer.y - session.startPointer.y
            guard dx.isFinite, dy.isFinite, (dx * dx + dy * dy).squareRoot() >= Self.dragThreshold else { return }
            session.moved = true
            // A drag is never a click: the click sequence starts over.
            clickCounter.resetSequence()
            // An actual pickup (past the threshold): purely visual squash.
            startDragMotion(session, at: date)
        }
        if let step = FloatingPetPlacement.dragged(
            startFrame: session.startFrame, startPointer: session.startPointer, pointer: pointer,
            displays: session.displays, current: session.display
        ) {
            session.display = step.display
            session.frame = step.frame
            drag = session
            applyFrame(step.frame)
            // The sway follows the panel's actual (clamped) movement only.
            dragMotion?.handMoved(to: step.frame.minX, at: date)
        } else {
            drag = session
        }
    }

    func floatingPetDragEnded(at pointer: CGPoint) {
        finishDrag(at: pointer, released: true)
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
        cancelDragMotion()
        endManualAction(reason: .placementChanged)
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
        if sheetChanged {
            // Bounds/mask belong to the old sheet: stop at once (no resume).
            cancelDragMotion()
            content.sheet = sheet
        }
        if placedHomeFrame != target.frame || homeVisibleFrame != target.visibleFrame {
            // An Actions shift/preview from the old geometry is dropped
            // (ended first, so nothing from the old home is kept).
            endManualAction(reason: .placementChanged)
            // New home (display, size or anchor): roaming restarts from it.
            resetRoam(reason: .placementChanged)
            manualShift = 0
            manualShiftY = 0
        }
        placedHomeFrame = target.frame
        homeVisibleFrame = target.visibleFrame
        homeFrame = shiftedHomeFrame()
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

    /// Home shifted by the transient 2D roaming offset, kept inside the area.
    private func displayedFrame() -> CGRect? {
        guard let home = homeFrame else { return nil }
        guard roam.offset != 0 || roam.verticalOffset != 0, let visible = homeVisibleFrame else { return home }
        return FloatingPetPlacement.clamp(home.offsetBy(dx: roam.offset, dy: roam.verticalOffset), into: visible) ?? home
    }

    private func applyFrame(_ frame: CGRect?) {
        guard let surface, let frame, frame != surfaceFrame else { return }
        surfaceFrame = frame
        surface.setFrame(frame)
    }

    private func refreshActivity(allowAcknowledgment: Bool = true) {
        guard !isShutDown else { return }
        let date = now()
        pruneDragMotion(at: date)
        statusState = activity.presentation(date).state
        checkManualAction(now: date, allowed: allowAcknowledgment)
        checkInteractionCue(now: date, allowed: allowAcknowledgment)
        checkModelCue(now: date, allowed: allowAcknowledgment)
        // A running Actions preview or Oops outranks automatic cues: events
        // are consumed, never replayed.
        let canAnimate = allowAcknowledgment && surface != nil && !content.isOccluded
            && drag == nil && !capturesPointer && !pets.isBusy && !motion.reduceMotion()
            && manualAction == nil && interactionCue == nil
        rhythm.observe(
            activity.rhythmSnapshot(), factualState: statusState,
            completionReactions: activity.completionReactions(),
            canAnimate: canAnimate,
            now: date, reactionCooldown: activity.reactionCooldown(),
            minimumReactionDuration: activity.minimumReactionDuration()
        )
        // A fresh event cue outranks a local-model pose.
        yieldModelCueToEvent(now: date)
        // Ambient runs on these same refreshes; never during an actual
        // roaming step or a local-model pose. Companion life starts its Idle
        // lives only from roaming opportunities.
        // A due spontaneous wave or hop replaces an interval Idle life (same
        // clock; companion life has no interval starts and uses walk ends).
        let gesture = surface != nil && !companionLife ? dueGesture(at: date, allowsJump: true) : nil
        let gestured = rhythm.observeAmbient(
            interval: activity.ambientInterval(), factualState: statusState,
            canAnimate: canAnimate && roam.locomotion == nil && modelCue == nil, now: date,
            startsOnInterval: !companionLife, gesture: gesture, idleAllowed: idleAllowed(at: date),
            random: { self.motion.random($0) }
        )
        if gestured, let gesture { noteGestureStarted(gesture, at: date) }
        recordRhythmReports()
        publishCue()
        applyDisplayedState()
        scheduleCueCheck(now: date)
    }

    /// Keeps at most one one-shot check at the rhythm's next deadline, so a
    /// held event's 3 s handoff, the event end and the return to rest do not
    /// wait for the 5 s tick (the resumed ambient itself needs no check).
    private func scheduleCueCheck(now date: Date) {
        let deadline = surface == nil || isShutDown ? nil : nextCueDeadline(after: date)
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

    /// Priority: Actions preview > Oops (clicks) > event cue > local-model
    /// pose > ambient life/gesture (health rows are applied by the renderer
    /// and every check before this).
    private func publishCue() {
        let date = now()
        var cue: PetVisualAcknowledgment?
        var mark: PetCueMark?
        var resuming: PetVisualAcknowledgment?
        var resumingMark: PetCueMark?
        var pairedTarget: PetExpressionOverlay?
        var pairedCue: PetVisualAcknowledgment?
        if let manual = manualAction {
            cue = manual.cue
            mark = PetCueMark.forPreview(manual.row)
        } else if let oops = interactionCue {
            cue = oops
            mark = .oops
        } else if let model = modelCue {
            if let event = rhythm.acknowledgment, event.state(at: date) != nil {
                // Held: switches exactly at the event end, without a check.
                cue = event
                mark = PetCueMark.forReaction(event.row)
                resuming = model.cue
                resumingMark = PetCueMark.forReaction(model.cue.row)
            } else {
                cue = model.cue
                mark = PetCueMark.forReaction(model.cue.row)
            }
            // Its paired target switches on the very same timeline.
            if let pairing = model.pairing {
                pairedCue = model.cue
                pairedTarget = PetExpressionOverlay(
                    id: pairing.targetID, expression: pairing.target,
                    expiresAt: model.cue.startedAt.addingTimeInterval(model.cue.duration)
                )
            }
        } else {
            cue = rhythm.displayedCue
            // An event cue has its reaction drawing; an ambient gesture its
            // gesture drawing (stars, greeting); an Idle life none.
            if let event = rhythm.acknowledgment {
                mark = PetCueMark.forReaction(event.row)
            } else {
                mark = rhythm.ambient.flatMap { PetCueMark.forGesture($0.row) }
            }
            resuming = rhythm.resumingCue
            resumingMark = rhythm.resumingCue.flatMap { PetCueMark.forGesture($0.row) }
        }
        if content.acknowledgment != cue {
            content.acknowledgment = cue
            // A cue row shown during a landing stays inside the panel too.
            if let cue { includeDragBounds(for: cue.row) }
        }
        if content.cueMark != mark { content.cueMark = mark }
        if content.resumingCue != resuming {
            content.resumingCue = resuming
            if let resuming { includeDragBounds(for: resuming.row) }
        }
        if content.resumingMark != resumingMark { content.resumingMark = resumingMark }
        if content.pairedCue != pairedCue { content.pairedCue = pairedCue }
        if content.pairedTarget != pairedTarget { content.pairedTarget = pairedTarget }
        // Every rhythm decision is followed by this publication: report the
        // Idle life (started, paused/shifted or cleared) to the shared lease.
        idleLease?.update(.desktop, rhythm: rhythm, at: date)
    }

    /// No header Idle life is running or paused (see `PetAmbientIdleLease`).
    private func idleAllowed(at date: Date) -> Bool {
        idleLease?.allowsIdle(for: .desktop, at: date) ?? true
    }

    private func activityChanged() {
        refreshActivity()
        updateRoaming()
    }

    private func applyDisplayedState() {
        let state = roam.locomotion?.animationState ?? PetVisualRhythm.restState(for: statusState)
        guard content.state != state else { return }
        content.state = state
        // Keep the new row's visible pixels inside the panel too.
        includeDragBounds(for: state)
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
        endManualAction(reason: .hidden)
        manualShift = 0
        manualShiftY = 0
        stopInteractionCue(reason: .hidden)
        clickCounter.resetSequence()
        dropModelCue(reason: .hidden)
        gestureNotBefore = nil
        waveNotBefore = nil
        placedHomeFrame = nil
        let date = activityLog == nil ? nil : now()
        rhythm.suspend(at: date, reason: .hidden)
        rhythm.resetAmbient(at: date, reason: .hidden)
        idleLease?.release(.desktop)
        recordRhythmReports()
        cancelCueCheck()
        content.acknowledgment = nil
        content.resumingCue = nil
        content.cueMark = nil
        content.resumingMark = nil
        content.pairedCue = nil
        content.pairedTarget = nil
        drag = nil
        cancelDragMotion()
        stopPointerProbe()
        stopRoaming(reason: nil)
        resetRoam(reason: .hidden)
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
    /// a real move) and re-derives home from it. `released`: the panel's own
    /// mouse-up (only then can a press without a move count as a click; a
    /// release the probe noticed later never does).
    private func finishDrag(at pointer: CGPoint, released: Bool = false) {
        guard drag != nil else { return }
        floatingPetDragMoved(to: pointer)
        guard let session = drag else { return }
        // The landing plays on the spot, at the dropped frame (kept below).
        if session.moved, dragMotionAllowed {
            dragMotion?.release(at: now())
        } else {
            cancelDragMotion()
        }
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
            resetRoam(reason: .placementChanged)
            manualShift = 0
            manualShiftY = 0
        }
        update()
        if released, !session.moved { registerClick(pressedAt: session.pressedAt) }
    }

    // MARK: Drag motion (purely visual)

    /// Reduce Motion and occlusion suppress every transform (the drag itself
    /// is unchanged); so does a hidden surface.
    private var dragMotionAllowed: Bool {
        !isShutDown && surface != nil && !content.isOccluded && !motion.reduceMotion()
    }

    /// Starts the pickup motion for `session` (its grab point is the press
    /// location inside the panel). Never for Reduce Motion or occlusion.
    private func startDragMotion(_ session: DragSession, at date: Date) {
        cancelDragMotion()
        guard dragMotionAllowed else { return }
        let size = session.startFrame.size
        let grab = CGPoint(
            x: session.startPointer.x - session.startFrame.minX, y: session.startPointer.y - session.startFrame.minY
        )
        dragMotion = FloatingPetDragMotion(
            pickedUpAt: date, size: size, grab: grab, handX: session.startFrame.minX,
            contentBounds: dragContentBounds(for: displayedRow(at: date), size: size),
            configuration: motion.dragMotion
        )
        // The view shows the rest row while dragging: cover it as well.
        includeDragBounds(for: content.state)
    }

    /// Everything `row` draws (any alpha above zero, all its frames; not the
    /// pointer threshold), panel-local. Unknown (no sheet, unreadable row,
    /// nothing drawn): the whole panel, so nothing can ever be clipped.
    private func dragContentBounds(for row: PetAnimationState, size: CGSize) -> CGRect {
        let panel = CGRect(origin: .zero, size: size)
        guard let sheet = content.sheet, let mask = mask(for: sheet, state: row),
              let visible = mask.visibleBounds(in: size) else { return panel }
        return visible
    }

    /// Grows a running motion's contained bounds by `row` (a newly shown
    /// rest or cue row).
    private func includeDragBounds(for row: PetAnimationState) {
        guard let size = dragMotion?.size else { return }
        dragMotion?.include(contentBounds: dragContentBounds(for: row, size: size))
    }

    /// Drops the motion at once (no resume).
    private func cancelDragMotion() {
        if dragMotion != nil { dragMotion = nil }
    }

    /// Drops a finished landing, or any motion once it may not show.
    private func pruneDragMotion(at date: Date) {
        guard let dragMotion else { return }
        if !dragMotionAllowed || dragMotion.isFinished(at: date) { cancelDragMotion() }
    }

    // MARK: Roaming

    /// Frequent with wandering on: resting life is one clock on the
    /// movement tick (see `stepRoam`), and it may also run while factual
    /// Working rests on Idle. Never startup/stale/paused health rows.
    private var companionLife: Bool {
        roams && activity.wandersOften()
    }

    private var mayRoam: Bool { roamBlocker == nil }

    /// The first roaming guard that fails (nil: roaming may run), checked
    /// in the original order; the reason is used only by the activity log.
    private var roamBlocker: PetActivityLogReason? {
        // An Actions preview owns the pet while it plays.
        if manualAction != nil { return .actionPlaying }
        guard roams else { return .settingChanged }
        guard !isShutDown, isEnabled, surface != nil else { return .hidden }
        guard drag == nil, !capturesPointer else { return .pointer }
        guard statusState == .idle
                || (companionLife && PetVisualRhythm.restState(for: statusState) == .idle) else {
            return PetVisualRhythm.restState(for: statusState) == .idle ? .copilotActive : .statusRow
        }
        guard !content.isOccluded else { return .hidden }
        guard !pets.isBusy else { return .busy }
        guard rhythm.acknowledgment?.state(at: now()) == nil else { return .reactionPlaying }
        guard interactionCue == nil else { return .interactionPlaying }
        guard modelCue == nil else { return .reactionPlaying }
        guard let home = homeFrame, let visible = homeVisibleFrame,
              FloatingPetPlacement.fits(home.size, in: visible) else { return .placementChanged }
        return motion.reduceMotion() ? .reduceMotion : nil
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
        if let blocker = roamBlocker {
            stopRoaming(reason: blocker)
            return
        }
        guard roamTick == nil else { return }
        roamTick = motion.ticker(FloatingPetClock.roamInterval) { [weak self] in self?.stepRoam() }
        if isWalking { audit(.walkResumed) }
    }

    /// Pauses (offset kept, no catch-up on resume) and shows the status.
    /// `reason` describes a paused walk in the activity log (nil when the
    /// caller abandons the walk right after, which it logs itself).
    private func stopRoaming(reason: PetActivityLogReason?) {
        let tick = roamTick
        roamTick = nil
        tick?.cancel()
        roam.pause()
        // A deferred Idle life is dropped: the resumed roam rests (`living` ends).
        deferredIdleLife = false
        if tick != nil, let reason, isWalking { audit(.walkPaused(reason)) }
        applyDisplayedState()
    }

    /// A walk is under way (moving, or paused on the way).
    private var isWalking: Bool {
        if case .walking = roam.phase { return true }
        return false
    }

    /// Roaming back to a fresh rest at home; an unfinished walk is logged
    /// as abandoned for `reason`.
    private func resetRoam(reason: PetActivityLogReason) {
        if isWalking { audit(.walkStopped(reason)) }
        roam.reset()
        deferredIdleLife = false
    }

    /// One desktop entry in the activity log (no-op without a log).
    private func audit(_ event: PetActivityLogEvent, tokens: [UInt64] = []) {
        guard let activityLog else { return }
        activityLog.record(event, surface: .desktop, at: now(), liveTokens: tokens)
    }

    /// Moves the rhythm's decisions into the activity log, in order.
    private func recordRhythmReports() {
        guard let activityLog else { return }
        activityLog.record(rhythm.takeReports(), surface: .desktop)
    }

    /// One movement tick. Outside companion life this is the existing walk/
    /// rest cycle. In companion life (Frequent with wandering on) this tick
    /// is the only resting-life clock (the rhythm's interval start is off):
    /// rest `companionPause` (6–10 s) → one opportunity → walk or Idle life →
    /// rest again. An opportunity re-reads activity first (fresh status,
    /// cues and ambient eligibility), then takes exactly one draw; an Idle
    /// life the rhythm refuses is consumed (a new rest, no redraw per tick).
    /// One refused only because the header pet's Idle life is active waits
    /// instead (`deferredIdleLife`) and starts as soon as that ends.
    private func stepRoam() {
        guard roamTick != nil else { return }
        guard mayRoam, homeFrame != nil, homeVisibleFrame != nil else {
            updateRoaming()
            return
        }
        let companion = companionLife
        if !companion { deferredIdleLife = false }
        if companion {
            if roam.phase == .living, !ambientLifeIsActive(at: now()) {
                if deferredIdleLife {
                    // Still the same opportunity's Idle life: start it once
                    // allowed, after re-reading activity (a fresh event wins).
                    guard startDeferredIdleLife() else { return }
                } else {
                    // The Idle life ended or was cleared: rest; nothing resumes.
                    roam.endLife(now: now(), configuration: motion.roaming, random: { self.motion.random($0) })
                }
            }
            if roam.isOpportunityDue(at: now()) {
                // A decision step never moves the pet.
                roam.stand()
                refreshActivity()
                guard roamTick != nil, mayRoam, companionLife else {
                    updateRoaming()
                    return
                }
                if ambientLifeIsActive(at: now()) {
                    // An Idle life from before this mode is still playing: no draw.
                    roam.holdForLife()
                }
            }
        }
        guard let home = homeFrame, let visible = homeVisibleFrame else {
            updateRoaming()
            return
        }
        let date = now()
        // The roaming neighbourhood (baseline half ranges × the largest
        // speed multiplier), inside the display's visible area.
        let range = FloatingPetRoamState.offsetRange(
            home: home, visibleFrame: visible, halfRange: motion.roaming.roamingHalfRange
        )
        let verticalRange = FloatingPetRoamState.verticalOffsetRange(
            home: home, visibleFrame: visible, halfRange: motion.roaming.roamingVerticalHalfRange
        )
        let walkedBefore = isWalking
        let settledBefore = roam.isInside(range, vertical: verticalRange)
        let choice = roam.step(
            now: date, range: range, verticalRange: verticalRange, configuration: roamConfiguration,
            companion: companion, random: { self.motion.random($0) }
        )
        if !walkedBefore, isWalking {
            audit(.walkStarted)
        } else if walkedBefore, !isWalking {
            // Arrival is the only way a step ends a walk from inside its range.
            audit(settledBefore ? .walkFinished : .walkStopped(.placementChanged))
            if settledBefore { maybeStartGesture(at: date) }
        }
        if choice == .idle {
            if rhythm.mayStartAmbientLife(now: date), !idleAllowed(at: date) {
                // Only the header's Idle life is in the way: wait (`living`).
                deferredIdleLife = true
            } else if rhythm.startAmbientLife(
                now: date, idleAllowed: idleAllowed(at: date), random: { self.motion.random($0) }
            ) {
                recordRhythmReports()
                publishCue()
                scheduleCueCheck(now: date)
            } else {
                roam.endLife(now: date, configuration: motion.roaming, random: { self.motion.random($0) })
            }
        }
        if roam.locomotion != nil, rhythm.ambient != nil {
            // Actual walking is an immediate suppression for ambient (no resume).
            rhythm.resetAmbient(at: date, reason: .walking)
            recordRhythmReports()
            publishCue()
        }
        applyDisplayedState()
        applyFrame(displayedFrame())
    }

    /// Companion life: the deferred Idle life starts once the header's Idle
    /// life no longer holds the lease. While the lease blocks it, a tick
    /// only checks (no activity refresh, no draw). At the moment it could
    /// start, activity is re-read first, exactly like an opportunity (fresh
    /// status, event cues, Focus/model poses, Oops, Actions, hover/drag and
    /// every roaming guard): anything that now stops roaming wins, roaming
    /// stops and the deferral is dropped (no Idle draw; the resumed roam
    /// rests). Otherwise every rule is checked again at that same moment and
    /// the life starts with one draw of its duration, from now (nothing is
    /// caught up); any other refusal drops it for a new rest. Returns false
    /// when the movement step must end here (roaming was stopped).
    private func startDeferredIdleLife() -> Bool {
        guard deferredIdleLife, roam.phase == .living else {
            deferredIdleLife = false
            return true
        }
        let checked = now()
        guard rhythm.mayStartAmbientLife(now: checked) else {
            dropDeferredIdleLife(at: checked)
            return true
        }
        // Still blocked by the header's Idle life: keep waiting.
        guard idleAllowed(at: checked) else { return true }
        // The promotion moment: re-read activity first (a decision step
        // never moves the pet).
        roam.stand()
        refreshActivity()
        guard roamTick != nil, mayRoam, companionLife else {
            // A fresh event cue, pose, guard or mode change wins; stopping
            // roaming drops the deferral.
            deferredIdleLife = false
            updateRoaming()
            return false
        }
        guard deferredIdleLife, roam.phase == .living else {
            // Reset meanwhile (e.g. an ended Actions preview restarted life).
            deferredIdleLife = false
            return true
        }
        let date = now()
        guard !ambientLifeIsActive(at: date), rhythm.mayStartAmbientLife(now: date) else {
            dropDeferredIdleLife(at: date)
            return true
        }
        guard idleAllowed(at: date) else { return true }
        deferredIdleLife = false
        if rhythm.startAmbientLife(now: date, random: { self.motion.random($0) }) {
            recordRhythmReports()
            publishCue()
            scheduleCueCheck(now: date)
        } else {
            roam.endLife(now: date, configuration: motion.roaming, random: { self.motion.random($0) })
        }
        return true
    }

    /// Drops the deferred Idle life for a new rest (as a refused life),
    /// unless an ambient life is already playing (its end starts the rest).
    private func dropDeferredIdleLife(at date: Date) {
        deferredIdleLife = false
        guard roam.phase == .living, !ambientLifeIsActive(at: date) else { return }
        roam.endLife(now: date, configuration: motion.roaming, random: { self.motion.random($0) })
    }

    /// The injected roaming rules with the user's shortest walk duration
    /// (read when a walk is planned; a walk under way keeps its plan).
    private var roamConfiguration: FloatingPetRoamConfiguration {
        var configuration = motion.roaming
        configuration.minimumWalkDuration = minimumWalkDuration
        return configuration
    }

    /// An ambient Idle life is playing, or paused behind an event cue.
    private func ambientLifeIsActive(at date: Date) -> Bool {
        guard let ambient = rhythm.ambient else { return false }
        return date.timeIntervalSince(ambient.startedAt) < ambient.duration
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
        pruneDragMotion(at: now())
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
        // Actions availability reads this: announce real transitions only
        // (not `@Published`, which would also fire on unchanged writes).
        objectWillChange.send()
        capturesPointer = captures
        surface?.setCapturesPointer(captures)
        // Leaving the sprite ends a click sequence (clicks must be consecutive on it).
        if !captures { clickCounter.resetSequence() }
        refreshActivity()
        updateRoaming()
    }

    private func hitsSprite(_ pointer: CGPoint, in frame: CGRect) -> Bool {
        let date = now()
        let row = displayedRow(at: date)
        guard FloatingPetPlacement.contains(frame, pointer), let sheet = content.sheet,
              let mask = mask(for: sheet, state: row) else { return false }
        var local = CGPoint(x: pointer.x - frame.minX, y: pointer.y - frame.minY)
        // Aligned with the drawn sprite: undo the visual drag motion first.
        let transform = dragMotionTransform(at: date)
        if !transform.isIdentity {
            guard abs(transform.a * transform.d - transform.b * transform.c) > 1e-6 else { return false }
            local = local.applying(transform.inverted())
        }
        return mask.contains(local, in: frame.size)
    }

    /// The row the panel shows now (the mask and drag bounds use it).
    private func displayedRow(at date: Date) -> PetAnimationState {
        !motion.reduceMotion() && !content.isOccluded
            ? content.acknowledgment?.state(at: date) ?? content.resumingCue?.state(at: date) ?? content.state
            : content.state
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

// MARK: - Actions (manual preview; see `FloatingPetActions.swift`)

extension FloatingPetCoordinator {
    /// Whether a preview may start now. Never enables, shows or focuses
    /// anything; the reason is shown on the Pets page.
    func actionAvailability(at date: Date? = nil) -> FloatingPetActionAvailability {
        if let action = manualAction { return .playing(action.row) }
        if let reason = actionSuppressionReason() { return .unavailable(reason) }
        let current = date ?? now()
        // Health rows (startup/stale/paused) keep precedence, as for every cue.
        let health = activity.presentation(current).state
        if health == .waiting || health == .failed {
            return .unavailable("Unavailable while the watcher is starting, paused or out of date.")
        }
        // A verified Copilot event cue already playing is never interrupted.
        if rhythm.acknowledgment?.state(at: current) != nil {
            return .unavailable("The pet is reacting to Copilot activity. Try again in a moment.")
        }
        // The Oops for your clicks is not interrupted either.
        if interactionCue?.state(at: current) != nil {
            return .unavailable("The pet is reacting to your clicks. Try again in a moment.")
        }
        return .available
    }

    /// The current sheet has this verified row (never the unverified v2 rows).
    func supportsAction(_ row: PetAnimationState) -> Bool {
        guard FloatingPetManualAction.rows.contains(row), let sheet = content.sheet else { return false }
        return row.row < sheet.version.rows
    }

    /// Plays `row` on the desktop pet for exactly `FloatingPetManualAction.duration`
    /// when available; otherwise does nothing (presses during a preview are
    /// not queued). Returns whether it started.
    @discardableResult
    func playAction(_ row: PetAnimationState) -> Bool {
        let date = now()
        guard actionAvailability(at: date) == .available, supportsAction(row) else {
            if activityLog != nil { audit(.manualNotStarted(row, actionRefusal(row, at: date))) }
            return false
        }
        audit(.manualStarted(row))
        manualGeneration &+= 1
        let action = FloatingPetManualAction(row: row, startedAt: date, generation: manualGeneration)
        if action.direction != nil, let placed = placedHomeFrame, let visible = homeVisibleFrame,
           let range = FloatingPetManualAction.shiftRange(home: placed, visibleFrame: visible) {
            // Run from where the pet is now (no jump): a wandering offset
            // becomes part of the transient shift, and wandering later
            // restarts from there after its initial rest.
            let current = (surfaceFrame ?? placed).minX - placed.minX
            manualShift = current.isFinite ? min(max(current, range.lowerBound), range.upperBound) : 0
            manualShiftY = currentVerticalShift(placed: placed, visible: visible)
            resetRoam(reason: .actionPlaying)
            homeFrame = shiftedHomeFrame()
        }
        manualAction = action
        playingAction = row
        // A preview owns the pet: any landing still playing stops at once.
        cancelDragMotion()
        // Clears ambient, consumes pending/fresh events and pauses roaming.
        refreshActivity()
        updateRoaming()
        applyFrame(displayedFrame())
        guard manualAction?.generation == action.generation else { return false }
        let generation = action.generation
        manualEnd = ticker(FloatingPetManualAction.duration) { [weak self] in
            guard let self, self.manualAction?.generation == generation else { return }
            self.endManualAction(reason: nil)
            self.activityChanged()
        }
        if action.direction != nil {
            manualTick = motion.ticker(FloatingPetClock.roamInterval) { [weak self] in
                self?.stepManualAction(generation: generation)
            }
        }
        return true
    }

    /// Immediate suppressions shared by start and every later check.
    private func actionSuppressionReason() -> String? {
        actionSuppression()?.message
    }

    /// The same suppressions with their activity-log reason.
    private func actionSuppression() -> (message: String, reason: PetActivityLogReason)? {
        guard !isShutDown, isEnabled else {
            return (message: "Turn on “Show pet on the desktop” to use Actions.", reason: .hidden)
        }
        guard surface != nil, content.sheet != nil, let placed = placedHomeFrame, let visible = homeVisibleFrame,
              FloatingPetManualAction.shiftRange(home: placed, visibleFrame: visible) != nil else {
            let message = pets.library.selected == nil
                ? "Select a pet to use Actions."
                : "Unavailable while the desktop pet is not on screen."
            return (message: message, reason: .hidden)
        }
        if pets.isBusy { return (message: "Unavailable while a pet is loading.", reason: .busy) }
        if motion.reduceMotion() { return (message: "Unavailable while Reduce Motion is on.", reason: .reduceMotion) }
        if content.isOccluded {
            return (
                message: "Unavailable while the desktop pet is covered, its display sleeps or the screen is locked.",
                reason: .hidden
            )
        }
        if drag != nil || capturesPointer {
            return (message: "Unavailable while the pointer is on the desktop pet.", reason: .pointer)
        }
        return nil
    }

    /// Why a press was refused (activity log only; mirrors `actionAvailability`).
    private func actionRefusal(_ row: PetAnimationState, at date: Date) -> PetActivityLogReason {
        if manualAction != nil { return .actionPlaying }
        if let suppression = actionSuppression() { return suppression.reason }
        let health = activity.presentation(date).state
        if health == .waiting || health == .failed { return .statusRow }
        if rhythm.acknowledgment?.state(at: date) != nil { return .reactionPlaying }
        if interactionCue?.state(at: date) != nil { return .interactionPlaying }
        return supportsAction(row) ? .unknown : .unsupported
    }

    /// Ends a running preview when it is over or any suppression applies
    /// (`allowed` false: a new sheet). Called on every activity refresh.
    private func checkManualAction(now date: Date, allowed: Bool) {
        guard let action = manualAction else { return }
        if !allowed || !action.isPlaying(at: date) || actionSuppressionReason() != nil
            || statusState == .waiting || statusState == .failed || !supportsAction(action.row) {
            // The reason is derived (re-reading the same guards) only for the log.
            let reason: PetActivityLogReason?
            if activityLog == nil || date >= action.endsAt {
                reason = nil // played its full duration (or nothing to log)
            } else if date < action.startedAt {
                reason = .unknown
            } else if !allowed {
                reason = .petChanged
            } else if let suppression = actionSuppression() {
                reason = suppression.reason
            } else if statusState == .waiting || statusState == .failed {
                reason = .statusRow
            } else {
                reason = .petChanged
            }
            endManualAction(reason: reason)
        }
    }

    /// Stops the preview for good (nothing is resumed or replayed). Keeps
    /// the run shift; callers that re-home reset it themselves (after this
    /// call, since companion life may fold the wandering offset into it).
    /// `reason` nil means it played its full duration (activity log only).
    private func endManualAction(reason: PetActivityLogReason?) {
        let end = manualEnd, tick = manualTick
        manualEnd = nil
        manualTick = nil
        end?.cancel()
        tick?.cancel()
        let endedAction = manualAction
        let ended = endedAction != nil
        manualAction = nil
        if playingAction != nil { playingAction = nil }
        if let endedAction {
            if let reason {
                audit(.manualStopped(endedAction.row, reason))
            } else {
                audit(.manualFinished(endedAction.row))
            }
        }
        if ended, companionLife { restartCompanionLife() }
    }

    /// Companion life (Frequent with wandering on) after a preview: life
    /// starts over with a fresh `companionPause` rest from where the pet
    /// stands now. Any wandering offset becomes part of the transient shift
    /// (no jump, no catch-up); the interrupted walk or Idle life is not
    /// resumed and no draw is taken until that rest ends.
    private func restartCompanionLife() {
        guard let placed = placedHomeFrame, let visible = homeVisibleFrame,
              let range = FloatingPetManualAction.shiftRange(home: placed, visibleFrame: visible) else { return }
        let current = (surfaceFrame ?? placed).minX - placed.minX
        manualShift = current.isFinite ? min(max(current, range.lowerBound), range.upperBound) : 0
        manualShiftY = currentVerticalShift(placed: placed, visible: visible)
        resetRoam(reason: .actionPlaying)
        homeFrame = shiftedHomeFrame()
    }

    /// Where the pet stands vertically relative to its placement (a 2D
    /// wandering offset), clamped to the display: kept so a preview never
    /// makes it jump back down/up.
    private func currentVerticalShift(placed: CGRect, visible: CGRect) -> CGFloat {
        guard let range = FloatingPetManualAction.verticalShiftRange(home: placed, visibleFrame: visible) else { return 0 }
        let current = (surfaceFrame ?? placed).minY - placed.minY
        return current.isFinite ? min(max(current, range.lowerBound), range.upperBound) : 0
    }

    /// One Run step on the movement tick (only while a Run preview plays).
    private func stepManualAction(generation: UInt64) {
        guard manualTick != nil, var action = manualAction, action.generation == generation else { return }
        let date = now()
        guard date >= action.startedAt, actionSuppressionReason() == nil,
              statusState != .waiting, statusState != .failed,
              let placed = placedHomeFrame, let visible = homeVisibleFrame,
              let range = FloatingPetManualAction.shiftRange(home: placed, visibleFrame: visible) else {
            let reason: PetActivityLogReason
            if activityLog == nil || date < action.startedAt {
                reason = .unknown
            } else if let suppression = actionSuppression() {
                reason = suppression.reason
            } else if statusState == .waiting || statusState == .failed {
                reason = .statusRow
            } else {
                reason = .placementChanged
            }
            endManualAction(reason: reason)
            activityChanged()
            return
        }
        manualShift = action.step(now: date, shift: manualShift, range: range)
        manualAction = action
        homeFrame = shiftedHomeFrame()
        applyFrame(displayedFrame())
        if !action.isPlaying(at: date) {
            endManualAction(reason: nil)
            activityChanged()
        }
    }

    /// The placement target moved by the transient shift, inside the display.
    private func shiftedHomeFrame() -> CGRect? {
        guard let placed = placedHomeFrame else { return nil }
        guard manualShift != 0 || manualShiftY != 0, let visible = homeVisibleFrame else { return placed }
        return FloatingPetPlacement.clamp(placed.offsetBy(dx: manualShift, dy: manualShiftY), into: visible) ?? placed
    }
}

// MARK: - Clicks (Oops), local-model poses and spontaneous gestures

extension FloatingPetCoordinator {
    /// The next time a one-shot check is useful: the rhythm's deadline, the
    /// Oops end, a held model pose's start (to log it) or a model pose's end.
    fileprivate func nextCueDeadline(after date: Date) -> Date? {
        var deadlines = [rhythm.nextDeadline(after: date)].compactMap { $0 }
        if let oops = interactionCue {
            let end = oops.startedAt.addingTimeInterval(oops.duration)
            if end > date { deadlines.append(end) }
        }
        if let model = modelCue {
            if !model.announced, model.cue.startedAt > date { deadlines.append(model.cue.startedAt) }
            let end = model.cue.startedAt.addingTimeInterval(model.cue.duration)
            if end > date { deadlines.append(end) }
        }
        return deadlines.min()
    }

    // MARK: Oops

    /// One click (a short press released on the sprite without moving).
    fileprivate func registerClick(pressedAt: Date) {
        guard !isShutDown, surface != nil else { return }
        let date = now()
        guard clickCounter.click(at: date, pressedAt: pressedAt) == .reached else { return }
        startOops(at: date)
    }

    /// Why an Oops may not play now (nil: it may).
    private func oopsBlocker(at date: Date) -> PetActivityLogReason? {
        guard !isShutDown, isEnabled, surface != nil, !content.isOccluded else { return .hidden }
        if motion.reduceMotion() { return .reduceMotion }
        if pets.isBusy { return .busy }
        if statusState == .waiting || statusState == .failed { return .statusRow }
        if manualAction != nil { return .actionPlaying }
        if drag?.moved == true { return .pointer }
        return supportsAction(.failed) ? nil : .unsupported
    }

    private func startOops(at date: Date) {
        statusState = activity.presentation(date).state
        if let reason = oopsBlocker(at: date) {
            audit(.oopsNotStarted(reason))
            return
        }
        interactionCue = PetVisualAcknowledgment(
            row: .failed, startedAt: date, duration: FloatingPetClickCounter.oopsDuration
        )
        audit(.oopsStarted)
        // Outranks event cues and model poses; ambient and wandering wait.
        dropModelCue(reason: .interactionPlaying)
        refreshActivity()
        updateRoaming()
    }

    /// Ends a finished Oops (silently) or one that may no longer play.
    fileprivate func checkInteractionCue(now date: Date, allowed: Bool) {
        guard let cue = interactionCue else { return }
        if cue.state(at: date) == nil, date >= cue.startedAt {
            interactionCue = nil
            return
        }
        if !allowed {
            stopInteractionCue(reason: .petChanged)
        } else if let reason = oopsBlocker(at: date) {
            stopInteractionCue(reason: reason)
        }
    }

    /// Cuts the Oops for good (never resumed).
    fileprivate func stopInteractionCue(reason: PetActivityLogReason) {
        guard let cue = interactionCue else { return }
        interactionCue = nil
        if cue.state(at: now()) != nil { audit(.oopsStopped(reason)) }
    }

    // MARK: Local-model poses (PetModelAnimationSink)

    /// Plays a validated, fresh model animation after any event cue that is
    /// showing, or drops it (logged on the desktop surface). Never over an
    /// Actions preview, an Oops, hover/drag, a health row, Reduce Motion,
    /// occlusion or a busy import; never when it would start later than the
    /// request's freshness. A paired request (Focus) plays for its pairing's
    /// shared duration and is told its actual start and its removal.
    @discardableResult
    func playModelAnimation(_ request: PetModelAnimationRequest) -> Bool {
        let animation = request.animation
        guard let row = animation.row else { return false }
        let date = now()
        guard !isShutDown, isEnabled, surface != nil else {
            if activityLog != nil { audit(.modelAnimationSkipped(animation, .hidden), tokens: request.liveTokens) }
            return false
        }
        statusState = activity.presentation(date).state
        if let reason = modelCueBlocker(row: row) {
            audit(.modelAnimationSkipped(animation, reason), tokens: request.liveTokens)
            return false
        }
        var start = date
        if let event = rhythm.acknowledgment, event.state(at: date) != nil {
            start = event.startedAt.addingTimeInterval(event.duration)
        }
        let age = start.timeIntervalSince(request.detectedAt)
        guard age >= 0, age <= request.freshness else {
            audit(.modelAnimationSkipped(animation, .reactionPlaying), tokens: request.liveTokens)
            return false
        }
        dropModelCue(reason: .replaced)
        let held = start > date
        let pairing = request.pairing
        modelCue = ModelCue(
            animation: animation,
            cue: PetVisualAcknowledgment(
                row: row, startedAt: start, duration: pairing?.duration ?? 3
            ),
            liveTokens: request.liveTokens, announced: !held, pairing: pairing
        )
        pairing?.scheduledStart = start
        audit(held ? .modelAnimationHeld(animation) : .modelAnimationStarted(animation), tokens: request.liveTokens)
        // Ambient (running or paused) yields to the pose; wandering waits.
        rhythm.resetAmbient(at: date, reason: .reactionPlaying)
        recordRhythmReports()
        refreshActivity()
        updateRoaming()
        // A pose that started now (and is still this one) starts its paired
        // accent; a held one does when it starts (`checkModelCue`).
        if !held, let pairing, modelCue?.pairing === pairing { pairing.started(at: start) }
        return modelCue != nil
    }

    func cancelModelAnimation(reason: PetActivityLogReason) {
        guard modelCue != nil else { return }
        dropModelCue(reason: reason)
        guard surface != nil else { return }
        refreshActivity()
        updateRoaming()
    }

    private func modelCueBlocker(row: PetAnimationState) -> PetActivityLogReason? {
        guard !isShutDown, isEnabled, surface != nil, !content.isOccluded else { return .hidden }
        if motion.reduceMotion() { return .reduceMotion }
        if pets.isBusy { return .busy }
        if drag != nil || capturesPointer { return .pointer }
        if statusState == .waiting || statusState == .failed { return .statusRow }
        if manualAction != nil { return .actionPlaying }
        if interactionCue != nil { return .interactionPlaying }
        return supportsAction(row) ? nil : .unsupported
    }

    /// Ends a finished pose (silently), logs a held one when it starts, and
    /// drops one that may no longer play.
    fileprivate func checkModelCue(now date: Date, allowed: Bool) {
        guard var model = modelCue else { return }
        if date >= model.cue.startedAt.addingTimeInterval(model.cue.duration) {
            modelCue = nil
            recordRenderedStart(of: model, at: date)
            model.pairing?.ended(reason: nil)
            return
        }
        if !allowed {
            dropModelCue(reason: .petChanged)
            return
        }
        if let reason = modelCueBlocker(row: model.cue.row) {
            dropModelCue(reason: reason)
            return
        }
        if !model.announced, date >= model.cue.startedAt {
            model.announced = true
            modelCue = model
            audit(.modelAnimationStarted(model.animation), tokens: model.liveTokens)
            // The held pose starts now: so does its paired accent (with the
            // pose's own start, so both share one expiry).
            model.pairing?.started(at: model.cue.startedAt)
        }
    }

    /// A fresh event cue that overlaps the pose (any but the one it was held
    /// behind, which ends exactly at its start) takes precedence.
    fileprivate func yieldModelCueToEvent(now date: Date) {
        guard let model = modelCue, let event = rhythm.acknowledgment, event.state(at: date) != nil,
              event.startedAt.addingTimeInterval(event.duration) > model.cue.startedAt else { return }
        dropModelCue(reason: .reactionPlaying)
    }

    /// Drops the pose (held or playing) for good; logged only if it had not
    /// run its course. A paired accent is told either way.
    fileprivate func dropModelCue(reason: PetActivityLogReason) {
        guard let model = modelCue else { return }
        modelCue = nil
        let date = now()
        recordRenderedStart(of: model, at: date)
        guard date < model.cue.startedAt.addingTimeInterval(model.cue.duration) else {
            model.pairing?.ended(reason: nil)
            return
        }
        audit(.modelAnimationSkipped(model.animation, reason), tokens: model.liveTokens)
        model.pairing?.ended(reason: reason)
    }

    /// A held pose (and its paired target) is drawn from its start on the
    /// view's own timeline, without a check. When it is removed before the
    /// check that announces it ran (a late deadline callback), its start is
    /// recorded first, so the log never claims it was not shown; a pose
    /// removed before its start is not.
    private func recordRenderedStart(of model: ModelCue, at date: Date) {
        guard !model.announced, date >= model.cue.startedAt else { return }
        audit(.modelAnimationStarted(model.animation), tokens: model.liveTokens)
        model.pairing?.started(at: model.cue.startedAt)
    }

    // MARK: Spontaneous gesture

    /// The spontaneous gesture due now (nil: none). The gaps start when the
    /// pet is first refreshed while shown (at their lower bounds, without a
    /// random draw) and restart after each gesture (`noteGestureStarted`).
    /// When both are due, the one due longest goes first (the hop on a tie),
    /// so neither starves the other.
    fileprivate func dueGesture(at date: Date, allowsJump: Bool) -> PetAnimationState? {
        let roaming = motion.roaming
        if gestureNotBefore == nil { gestureNotBefore = date.addingTimeInterval(roaming.gestureGap.lowerBound) }
        if waveNotBefore == nil { waveNotBefore = date.addingTimeInterval(roaming.waveGap.lowerBound) }
        guard interactionCue == nil, modelCue == nil, manualAction == nil else { return nil }
        let jumpAt = allowsJump && supportsAction(.jumping) ? gestureNotBefore.flatMap { date >= $0 ? $0 : nil } : nil
        let waveAt = supportsAction(.waving) ? waveNotBefore.flatMap { date >= $0 ? $0 : nil } : nil
        switch (jumpAt, waveAt) {
        case let (jump?, wave?): return jump <= wave ? .jumping : .waving
        case (_?, nil): return .jumping
        case (nil, _?): return .waving
        case (nil, nil): return nil
        }
    }

    /// A gesture started: its own gap is sampled again and the other one is
    /// kept at least `gestureSpacing` away. Nothing is caught up.
    fileprivate func noteGestureStarted(_ gesture: PetAnimationState, at date: Date) {
        let roaming = motion.roaming
        func sample(_ gap: ClosedRange<Double>) -> Date {
            let value = motion.random(gap)
            let seconds = value.isFinite ? min(max(value, gap.lowerBound), gap.upperBound) : gap.upperBound
            return date.addingTimeInterval(seconds)
        }
        let spaced = date.addingTimeInterval(max(roaming.gestureSpacing, 0))
        if gesture == .jumping {
            gestureNotBefore = sample(roaming.gestureGap)
            waveNotBefore = max(waveNotBefore ?? spaced, spaced)
        } else {
            waveNotBefore = sample(roaming.waveGap)
            gestureNotBefore = max(gestureNotBefore ?? spaced, spaced)
        }
    }

    /// After a finished walk: one short spontaneous gesture when one is due
    /// and the rhythm's ambient rules allow it (resting life on, nothing
    /// shown or pending). Meaningless: never a completion, never a request
    /// for attention; nothing is caught up or replayed.
    fileprivate func maybeStartGesture(at date: Date) {
        guard dueGesture(at: date, allowsJump: true) != nil else { return }
        // The pet has arrived: stand, then let the rhythm's ambient check see
        // it at rest (a check during the walk cleared ambient eligibility).
        // That check may itself start a due wave (then nothing more here).
        roam.stand()
        refreshActivity()
        let start = now()
        guard roamTick != nil, mayRoam, let gesture = dueGesture(at: start, allowsJump: true),
              rhythm.startAmbientLife(now: start, gesture: gesture, random: { self.motion.random($0) }) else { return }
        noteGestureStarted(gesture, at: start)
        recordRhythmReports()
        publishCue()
        scheduleCueCheck(now: start)
    }
}
