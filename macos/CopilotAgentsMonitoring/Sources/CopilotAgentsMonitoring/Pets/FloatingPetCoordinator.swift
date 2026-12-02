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
    var minimumReactionDuration: @MainActor () -> TimeInterval = { PetReactionDuration.standard }
    /// Ambient resting gap; nil (the default, and Discreet) means none.
    var ambientInterval: @MainActor () -> TimeInterval? = { nil }
    /// Frequent: with wandering on, the desktop pet's resting life becomes
    /// companion life (see `FloatingPetCoordinator`); false by default.
    var wandersOften: @MainActor () -> Bool = { false }
    /// Selected minimum spacing between decorative starts (15/8/6 s; never
    /// applied to Copilot activity or reactions); 0 by default.
    var decorativeSpacing: @MainActor () -> TimeInterval = { 0 }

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
            minimumReactionDuration: { [weak model] in model?.petMinimumReactionDuration ?? PetReactionDuration.standard },
            ambientInterval: { [weak model] in model?.petReactionFrequency.ambientInterval },
            wandersOften: { [weak model] in model?.petReactionFrequency.wandersOften ?? false },
            decorativeSpacing: { [weak model] in model?.petReactionFrequency.decorativeSpacing ?? 15 }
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
    /// The system double-click interval, seconds (read when a click is
    /// registered; validated by `FloatingPetDoubleClick.validInterval`).
    var doubleClickInterval: @MainActor () -> TimeInterval = { NSEvent.doubleClickInterval }
    /// The mouse buttons held now, laid out as `NSEvent.pressedMouseButtons`
    /// (bit 0 primary, 1 secondary, 2… others; read only, never consumed).
    /// When set, it is the pointer probe's only button reading: one sample
    /// per probe, primary bit included (`primaryButtonDown` is then not
    /// consulted). Used to keep the panel from taking the pointer while a
    /// button pressed elsewhere is held, to suppress a hover wave while any
    /// button is held, and to notice the release of a button pressed on the
    /// pet. Nil: `primaryButtonDown` alone is read (bit 0 only).
    var pressedButtons: (@MainActor () -> Int)? = nil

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
            random: { Double.random(in: $0) },
            pressedButtons: { NSEvent.pressedMouseButtons }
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
    /// The same, with the press event's own click count (`NSEvent.clickCount`).
    func floatingPetDragBegan(at pointer: CGPoint, clickCount: Int) -> Bool
    func floatingPetDragMoved(to pointer: CGPoint)
    func floatingPetDragEnded(at pointer: CGPoint)
    /// A secondary or other button (`NSEvent.buttonNumber`, 1 or more) went
    /// down on the panel. It never drags or clicks the pet; a press on the
    /// sprite only counts as the pet's own until that button is up.
    func floatingPetButtonPressed(_ button: Int, at pointer: CGPoint)
    /// That button's release, when the panel receives it (the pointer probe
    /// also notices a release delivered elsewhere or missed).
    func floatingPetButtonReleased(_ button: Int)
}

extension FloatingPetInteraction {
    func floatingPetDragBegan(at pointer: CGPoint, clickCount: Int) -> Bool {
        floatingPetDragBegan(at: pointer)
    }

    func floatingPetButtonPressed(_ button: Int, at pointer: CGPoint) {}
    func floatingPetButtonReleased(_ button: Int) {}
}

typealias FloatingPetSurfaceFactory = @MainActor (_ frame: CGRect, _ content: FloatingPetContent) -> FloatingPetSurface

/// What the floating view renders. Set only by the coordinator, except
/// `isOccluded`, which the panel reports (animation pauses while hidden
/// behind other windows, on a sleeping display or a locked screen).
@MainActor
final class FloatingPetContent: ObservableObject {
    @Published fileprivate(set) var sheet: PetSpriteSheet?
    /// Looping Copilot activity pose, rest or health row, or directional
    /// running only during actual roaming/following. Factual activity
    /// remains private to the coordinator for roaming eligibility.
    @Published fileprivate(set) var state: PetAnimationState = .idle
    /// `state` is a startup/stale/paused health row (cues and drawings hide).
    @Published fileprivate(set) var isHealthRow = false
    /// What the pet animates now, for its small visible and accessible
    /// source badge (Copilot · Live/Log, Pet, Mouse, You, Model; none at rest).
    @Published fileprivate(set) var provenance: PetShownProvenance = .none
    /// The cue shown first: a running Actions preview, else the Oops for
    /// rapid clicks, else the user's pointer cue (a double-click jump or a
    /// hover wave), else a live event cue (or a local-model pose when no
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
/// - Activity and cues (`PetVisualRhythm`): ongoing Copilot activity (Work,
///   Review, Plan/Test, Input requested) is the factual row and loops for as
///   long as it is valid; finite Copilot reactions (a verified completion's
///   jump, opt-in) wait in one FIFO queue (50 waiting, 60 s each, no
///   cooldown) and each plays at least the shortest reaction, completed to
///   a whole sprite cycle; and, at Moderate/Frequent and only at rest, an
///   occasional ambient Idle cue (life sampled once in 3–10 s from
///   `motion.random`; a queued reaction waits only for its current sprite
///   cycle and the life then yields; one arriving on a cycle boundary
///   pauses it and it resumes at the same elapsed time/frame after it). They are
///   checked on the 5 s activity tick, activity/occlusion/hover/Reduce
///   Motion changes and one one-shot `ticker` check at the next cue
///   deadline (a queued reaction's protection end or residence limit, the
///   reaction end or the ambient end), which exists only while a cue is
///   shown or queued. Hidden,
///   occluded, pressed/dragged, busy, Reduce Motion or a new sheet clears
///   them at once (no resume). Ordinary arbitration never truncates a
///   sprite cycle (`naturalBoundary`): a new user cue (Actions, Oops,
///   pointer cue) waits for the end of a Copilot reaction or another user
///   cue playing, and for decoration (resting life, gesture, local-model
///   pose) to finish its current cycle, which then ends there; a queued
///   reaction likewise waits for decoration's cycle end, and while a user
///   cue plays queued reactions keep waiting. A walk or run step ends
///   ambient at its current cycle end (speeds unchanged). Cues
///   never change status, placement or roaming eligibility. With the shared `idleLease`, an Idle life (interval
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
///   is idle and the pet is shown, unoccluded, not hovered (the pointer on
///   an opaque pixel of the row shown, whether or not the panel takes it),
///   pressed (any button, until it is up) or dragged, not
///   running after the pointer, no event cue, Oops, pointer cue or
///   local-model pose plays, no import is busy and Reduce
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
///   outranks Copilot reactions (one playing is cut; queued ones wait) and
///   is cut by hiding, occlusion, Reduce Motion, a busy import, a drag, a
///   health row or a new sheet.
/// - Pointer cues (`pointerCue`, purely visual, in place, never saved):
///   - Visible entries and exits (`probePointer`, independent of the
///     capture latch), judged from the pointer's own movement between two
///     probes against the sprite as drawn now (row shown, current frame). A
///     still pointer never enters or leaves: a row change, the capture being
///     released by it, or the pet moving under/away from it is neither.
///     When the pet's own frame moved between two probes (walk, run after
///     the pointer, drop, Actions shift, size or display change), an exit
///     spot is forgotten; a pointer that itself moved and ended off the
///     sprite, having been on it where the pet was then (or now out of the
///     panel or in empty space), leaves (conservatively: who caused the
///     separation cannot be told); a still pointer the pet moved away from
///     is no longer with it, and nothing is cleared. Row changes keep the
///     frame.
///     Exit (ends both click sequences and a held-back jump), only for a
///     pointer with the pet (seen on the visible sprite, by any cause, or
///     pressed on it since its last exit): a move onto a
///     pixel the row shown does not draw that (a) crossed the outline as
///     drawn now, (b) left the panel, or (c) ended on a pixel neither the
///     row shown nor the rest row draws, more than 3 pt from where the
///     pointer was last on the visible sprite. A pointer the animation left
///     on a now-empty pixel does not leave by jitter within 3 pt of it, by
///     moves within the rest row's pixels while a cue hides them, or by
///     moving straight onto the sprite. Entry (hover notification only; never ends a click sequence):
///     a move from a pixel empty as drawn now onto an opaque one, with no
///     button held (any button, from the probe's sampled button state) and
///     the panel not already holding the pointer, or, after
///     an exit, the pointer's first own move on the visible sprite while it
///     stayed around the exit spot (within 3 pt, on rest-row pixels, or
///     covered again by the sprite without moving). Moves within the sprite
///     are no entry otherwise (also after the pet moved under a still
///     pointer). A
///     primary press seen off the sprite (it went to another app) also ends
///     the click sequences.
///   - Hover wave: one Waving cue (2 cycles, 1.4 s, greeting strokes) on
///     each entry, unless a click burst is under way (a click within the
///     Oops window, a pending first click or a held-back jump that is not
///     already more than 0.5 s overdue — a stale one is dropped first: the pointer
///     is still clicking, and a wave could make the next click's pixel
///     transparent), and never over a wave or jump playing or held back. A
///     blocked entry's wave is dropped, never
///     replayed. It starts even where the Waving row is transparent under
///     the pointer: the row change then releases the capture at once, so no
///     transparent pixel takes a click.
///   - Double-click jump: two real clicks (as for the Oops, released on an
///     opaque pixel of the row shown) whose second press starts within the
///     system double-click interval (`motion.doubleClickInterval`) of the
///     first release and, per the press event's own `clickCount` (AppKit's
///     time and distance rules; synthetic presses without one: at most 4 pt
///     apart), is a repeat click, play one Jumping cycle (0.84 s, stars) in
///     place. A third click starts a new pair. The fourth rapid click's Oops
///     takes precedence (it drops a jump held back, and starts when a jump
///     still playing ends — never cutting it). Drags, holds, a missed mouse-up, a release on a transparent
///     pixel, a press off the sprite, a genuine exit and hiding forget a
///     pending click (all but a missed mouse-up also reset the Oops count).
///   The pointer mask is always exactly the row shown: a pixel transparent
///   in the playing cue's row passes clicks through. A jump whose clicked
///   pixel the Jumping row does not draw (a mask edge: jumping would make
///   further clicks of the burst reach the app behind) is held back while
///   the 4-click Oops could still be reached — until the Oops window (2 s)
///   after the last click, or the double-click interval when longer or
///   during the Oops cooldown — then starts (dropped if more than 0.5 s
///   late); the Oops, a genuine exit, a hold, a drag, a press off the
///   sprite, a missed mouse-up, hiding or any blocker drops it. Marks are
///   never part of the mask. A jump waits for a wave or jump playing to end
///   (never cutting it); a wave is dropped while a reaction, the Oops or a
///   pointer cue plays, and waits only for decoration's cycle end.
///   They rank below an Actions preview (which is refused while they play)
///   and the Oops, above Copilot reactions (which they never cut; queued ones wait),
///   model poses, ambient life, wandering and following; hover itself never
///   suppresses them. Hiding, occlusion, Reduce Motion, a busy import, a
///   health row, an actual pickup (at once; nothing resumes after the drop)
///   or a new sheet cut them. Their end uses the existing one-shot cue
///   check, scheduled for the end `Date` (`startedAt + duration`); a cue
///   plays while `startedAt <= now < end` compared as `Date`s, so that check
///   always retires it (an ended cue is also retired by the next probe or
///   movement tick; a clock before its start retires it too), and it never
///   keeps blocking following or wandering. Whenever the shown row changes
///   (start, end, cut, rest/run row), a capture whose last known pointer is
///   no longer on an opaque pixel of the new row is released at once
///   (`releaseCaptureOffShownRow`; release only, no refresh, click
///   sequences kept). Logged under
///   "Mouse" (started, cut short); a refused one is not logged.
/// - Following ("Follow mouse cursor", `followsCursor`, off by default,
///   independent of wandering; `FloatingPetFollowState`): while on and
///   allowed, fresh pointer movement more than 56 pt from the panel makes
///   the pet run (directional rows, 60 pt/s, steps capped at 0.1 s) towards
///   the pointer until it is 24 pt away or the visible area's edge stops it,
///   continuously for as long as it stays on. It uses only the location the
///   existing pointer probe reads, on that probe's tick (kept at the near
///   rate while running; no new timer, monitor or tap), only while the
///   pointer is on the pet's current display, and never leaves that
///   display's visible area. It never runs while the pet is hidden or
///   occluded, hovered, pressed or dragged, Reduce Motion is on, an import
///   is busy, a health row shows, an Actions preview, Oops,
///   pointer cue, event cue or model pose plays, or the geometry is
///   unusable. A press on the sprite with any button keeps it paused until
///   that button is up (`petPressedButtons`), even after the pointer left
///   the pet. Clicks and drags that started away from the pet, with any
///   button, do not interrupt a run; while such a button is held the panel
///   never takes the pointer over the sprite (dragging still uses only the
///   primary button). Each pause
///   forgets the baseline, so only fresh movement resumes it. A gap of
///   more than 1 s between samples or a clock moving backwards (sleep, a
///   stalled main thread) also ends the run; that sample is only a new
///   baseline. Probe ticks carry a generation, so a cancelled
///   tick (an old panel's or before a rate change) never reads or acts. Its position is the transient Actions shift (never saved;
///   only a drag saves): turning it off keeps the pet where it is; a new
///   home (size, display or saved position), Reset Position or hiding drops
///   it like an Actions shift, and so does turning wandering off while
///   following is off (with following on, wandering off keeps the pet where
///   it stands). A display-change notification or a new home also drops the
///   baseline and any run. One movement owner: a run first folds any
///   wandering offset into that shift and abandons the walk (logged with
///   reason following), wandering stays paused while it runs and restarts
///   from a fresh rest where the pet stands when it ends; ambient life is
///   cleared by an actual step. Runs are not logged.
/// - Local-model poses (`PetModelAnimationSink`): a validated, fresh
///   choice from `PetExpressionController` plays its row for 3 s with its
///   drawing — after a reaction that is showing or a resting life's current
///   cycle (held exactly until then, if still within the request's
///   freshness), never over an Actions preview, an Oops, hover/drag, a
///   health row, Reduce Motion, occlusion, a busy import, ongoing Copilot
///   activity, another pose playing or a queued reaction; a reaction or
///   user cue arriving later ends it at its current cycle end. Ambient and
///   wandering wait meanwhile. Nothing here runs without a model.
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
///   (`startAmbientLife`, 3–10 s); then rest again. It never runs during
///   ongoing Copilot activity (decoration never replaces the activity
///   pose) or health rows, and only under every other roaming guard. A
///   reaction pauses it: a walk stops in place and continues to the same
///   destination after the reaction (no catch-up, no new draw); an Idle
///   life resumes at its elapsed time as before. A cleared Idle life only
///   leads to a new rest.
/// - Actions (`FloatingPetActions.swift`): a Pets-page press plays one of
///   the nine verified rows for at least 3 s, ending on a whole sprite cycle
///   (`playAction`), only while the pet is shown and could animate, its
///   health is not startup/stale/paused, no reaction, Oops or pointer cue
///   plays and no other preview runs (no queue); behind decoration it starts
///   at that decoration's current cycle end. It then
///   outranks automatic life: roaming pauses, ambient is cleared and Copilot
///   reactions arriving meanwhile wait in the queue (within its 60 s limit).
///   Run left/right move the pet on the current display with a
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
///   "Clicks", never an error), the hover wave and double-click jump
///   (origin "Mouse") and local-model poses (held/started/not shown), each at the
///   transition with the reason the existing rules took it for (`unknown`
///   when not proven). No pointer location is ever logged. Recording never
///   changes a decision and adds no timer, tick or check.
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
    /// "Follow mouse cursor" (off by default, independent of `roams`).
    @Published private(set) var followsCursor: Bool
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
    /// `statusState` is a startup/stale/paused health row.
    private var statusIsHealth = false
    /// Ongoing Copilot activity (or an open question) loops: decoration waits.
    private var statusIsActivity = false
    private var statusSource: PetActivityProvenance?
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
    /// Copilot activity began during an autonomous walk: the walk's current
    /// sprite cycle ends here, then the walk pauses and the activity shows
    /// (nil: no such yield in progress).
    private var walkYieldAt: Date?
    private var reduceMotionChanges: AnyCancellable?

    /// The surface currently takes pointer events (sprite hovered/dragged).
    private(set) var capturesPointer = false {
        didSet { if oldValue != capturesPointer { holdRunClockAtHoverChange() } }
    }
    /// The pointer is on the pet for every pointer suppression (wandering,
    /// automatic cues and ambient life, Actions, local-model poses): a drag,
    /// the capture, or hovering the row shown without it (a press made
    /// elsewhere held over the sprite).
    private var pointerOnPet: Bool { drag != nil || capturesPointer || pointerOverSprite }
    /// The latest probe saw the pointer on an opaque pixel of the row shown,
    /// whether or not the panel takes it (a drag that started elsewhere
    /// crossing the sprite never does): hovering pauses wandering either way.
    private var pointerOverSprite = false {
        didSet { if oldValue != pointerOverSprite { holdRunClockAtHoverChange() } }
    }
    /// Buttons (as `NSEvent.pressedMouseButtons`) pressed on the sprite and
    /// not yet released: the primary from an accepted press, others from the
    /// panel's own secondary/other mouse-down. A bit ends with the panel's
    /// mouse-up or when the probe sees that button up (a release delivered
    /// elsewhere or missed); hiding forgets them. Buttons pressed elsewhere
    /// are never in it, so they never pause following or wandering.
    private var petPressedButtons = 0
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
    /// The user's pointer cue: a hover wave or a double-click jump (nil when none).
    private(set) var pointerCue: PetVisualAcknowledgment?
    private var doubleClick = FloatingPetDoubleClick()
    /// The pointer is with the pet: seen on the visible sprite (by any cause,
    /// also the pet moving under it) or pressed on it since its last genuine
    /// departure. Only such a pointer can depart.
    private var pointerWithPet = false
    /// Where the pointer genuinely departed, while it stays around there:
    /// its first own move on the visible sprite is an entry even if the
    /// sprite came back under it meanwhile.
    private var reentryOrigin: CGPoint?
    /// The panel frame the previous probe judged entries and exits against
    /// (a different frame now means the pet itself moved meanwhile).
    private var lastEvaluatedFrame: CGRect?
    /// Where the pointer was last seen on an opaque pixel of the row shown
    /// (a probe or a press/release on the sprite): the origin for telling a
    /// move into empty space from jitter around a spot the animation emptied.
    private var lastOnSpritePointer: CGPoint?
    /// The previous probe's pointer (visible entries and exits are judged
    /// from it against the sprite as drawn now; see `probePointer`).
    private var lastProbePointer: CGPoint?
    /// The latest pointer location known from a probe or a panel mouse event
    /// (re-checks the capture when the shown row changes; never read anew).
    private var lastKnownPointer: CGPoint?
    /// A jump held back at a mask edge (see `requestPointerCue`).
    private struct PendingPointerCue: Equatable {
        let row: PetAnimationState
        /// When it was asked for (the hover arrival or the double click).
        let since: Date
        /// A jump starts at this time unless the clicking continues.
        var startsAt: Date
    }
    private var pendingPointerCue: PendingPointerCue?
    /// Identifies the live pointer probe tick: a cancelled tick's late
    /// callback (an old panel's, or before a rate change) never acts.
    private var probeGeneration: UInt64 = 0
    /// Cursor following (runs only on the pointer probe's tick).
    private(set) var follow = FloatingPetFollowState()
    /// The current display's full frame (the pointer must be on it to follow).
    private var homeDisplayFrame: CGRect?
    /// A local-model pose, held behind an event cue or playing.
    private struct ModelCue {
        let animation: PetModelAnimation
        /// Shortened (never mid-cycle) when it must give way.
        var cue: PetVisualAcknowledgment
        let liveTokens: [UInt64]
        /// Its start was logged (a held pose logs when it starts).
        var announced: Bool
        /// A Focus accent paired with it: told when the pose really starts
        /// and when it is removed (see `PetModelAnimationPairing`).
        let pairing: PetModelAnimationPairing?
        /// Set when it was shortened to a cycle end to give way (logged
        /// when it ends there).
        var endReason: PetActivityLogReason?
    }
    private var modelCue: ModelCue?
    /// Clicks reached an Oops while another finite cue played: it starts at
    /// that cue's natural boundary (nil: none).
    private var pendingOopsAt: Date?
    /// An Actions press waiting for a decorative cue to finish its cycle.
    private var pendingAction: (row: PetAnimationState, startsAt: Date)?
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
        /// The press event's own click count (nil: synthetic, unknown).
        let clickCount: Int?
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
        followsCursor = FloatingPetPreference.loadFollowsCursor(defaults: defaults)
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

    /// Persists roaming; turning it off returns the pet to its home (with
    /// cursor following on, it stays where it stands instead: following
    /// owns its transient position).
    func setRoams(_ value: Bool) {
        guard !isShutDown, value != roams else { return }
        roams = value
        FloatingPetPreference.saveRoams(value, defaults: defaults)
        if !value {
            if followsCursor, surface != nil, let placed = placedHomeFrame, let visible = homeVisibleFrame {
                // No jump: the wandering offset (and any Run shift) joins the
                // transient shift where the pet stands.
                stopRoaming(reason: nil)
                endManualAction(reason: .settingChanged)
                holdCurrentPosition(placed: placed, visible: visible, reason: .settingChanged)
            } else {
                stopRoaming(reason: nil)
                resetRoam(reason: .settingChanged)
                // Back home also from an Actions run or following shift (ends a preview).
                endManualAction(reason: .settingChanged)
                manualShift = 0
                manualShiftY = 0
                follow.reset()
            }
        }
        update()
    }

    /// Persists cursor following ("Follow mouse cursor"). Turning it off
    /// stops a run at once and keeps the pet where it stands (transient, never
    /// saved); turning it on starts nothing until the pointer moves afresh.
    func setFollowsCursor(_ value: Bool) {
        guard !isShutDown, value != followsCursor else { return }
        followsCursor = value
        FloatingPetPreference.saveFollowsCursor(value, defaults: defaults)
        pauseFollow()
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
        follow.reset()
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
        beginPress(at: pointer, clickCount: nil)
    }

    func floatingPetDragBegan(at pointer: CGPoint, clickCount: Int) -> Bool {
        beginPress(at: pointer, clickCount: clickCount)
    }

    private func beginPress(at pointer: CGPoint, clickCount: Int?) -> Bool {
        guard !isShutDown, isEnabled, surface != nil, drag == nil,
              let frame = surfaceFrame, let visible = homeVisibleFrame,
              pointer.x.isFinite, pointer.y.isFinite else { return false }
        lastKnownPointer = pointer
        // The capture is a probe-time latch (polled): a press delivered while
        // it is still set but landing on transparent pixels of the row shown
        // *now* is not a press on the sprite — no drag, no click. The capture
        // is dropped at once so the next press passes through again, and the
        // click sequences end (a press that did not reach the pet).
        guard hitsSprite(pointer, in: frame) else {
            setCapturesPointer(false)
            endClickSequences()
            return false
        }
        // A press on the sprite: the pointer is on the pet (no entry pending).
        pointerWithPet = true
        reentryOrigin = nil
        lastOnSpritePointer = pointer
        let displays = screens.displays()
        let current = displays.first { $0.id == retainedDisplayID && FloatingPetPlacement.fits(frame.size, in: $0.visibleFrame) }
            ?? FloatingPetDisplay(id: retainedDisplayID, frame: visible, visibleFrame: visible)
        // A drag ends any Actions preview at once (never resumed), and any
        // landing still playing (the new pickup starts from rest).
        endManualAction(reason: .pointer)
        cancelDragMotion()
        drag = DragSession(
            pressedAt: now(), startPointer: pointer, startFrame: frame, displays: displays,
            display: current, frame: frame, moved: false, clickCount: clickCount
        )
        // The primary press is the pet's own until it is up (also if the
        // drag is cancelled meanwhile, e.g. by a display change).
        petPressedButtons |= 1
        setCapturesPointer(true)
        updateRoaming()
        return true
    }

    func floatingPetDragMoved(to pointer: CGPoint) {
        guard !isShutDown, surface != nil, var session = drag else { return }
        if pointer.x.isFinite, pointer.y.isFinite { lastKnownPointer = pointer }
        let date = now()
        if !session.moved {
            let dx = pointer.x - session.startPointer.x, dy = pointer.y - session.startPointer.y
            guard dx.isFinite, dy.isFinite, (dx * dx + dy * dy).squareRoot() >= Self.dragThreshold else { return }
            session.moved = true
            // A drag is never a click: the click sequences (and a jump held
            // back for them) start over.
            endClickSequences()
            // An actual pickup ends the user's wave or jump for good: nothing
            // resumes after the drop.
            if pointerCue != nil {
                stopPointerCue(reason: .pointer)
                publishCue()
            }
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
        // The panel's own mouse-up: the primary press is over.
        let wasPressed = (petPressedButtons & 1) != 0
        petPressedButtons &= ~1
        guard drag != nil else {
            // A drag cancelled meanwhile (e.g. a display change): only the
            // held press was still pausing wandering.
            if wasPressed, !isShutDown, surface != nil { updateRoaming() }
            return
        }
        finishDrag(at: pointer, released: true)
    }

    /// A secondary/other press delivered to the panel. On an opaque pixel of
    /// the row shown (or during a drag) it is the pet's own: following and
    /// wandering pause until that button is up, wherever the pointer goes
    /// meanwhile. On a transparent pixel under a stale capture it is not a
    /// press on the pet (as for the primary button): the capture is dropped
    /// at once so the next press passes through again. Never a drag or click.
    func floatingPetButtonPressed(_ button: Int, at pointer: CGPoint) {
        guard !isShutDown, isEnabled, surface != nil, let frame = surfaceFrame,
              Self.trackedButtons.contains(button), pointer.x.isFinite, pointer.y.isFinite else { return }
        lastKnownPointer = pointer
        guard drag != nil || hitsSprite(pointer, in: frame) else {
            setCapturesPointer(false)
            return
        }
        petPressedButtons |= 1 << button
        pauseFollow()
        updateRoaming()
    }

    func floatingPetButtonReleased(_ button: Int) {
        guard Self.trackedButtons.contains(button), (petPressedButtons & (1 << button)) != 0 else { return }
        petPressedButtons &= ~(1 << button)
        guard !isShutDown, surface != nil else { return }
        updateRoaming()
    }

    /// Non-primary button numbers tracked (`NSEvent.pressedMouseButtons` bits).
    private static let trackedButtons = 1...31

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
        // Following re-samples on the new geometry (no stale run or baseline).
        follow.reset()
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
              let sheet = available, let placed = placement() else {
            hide()
            return
        }
        let target = placed.target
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
            // Following re-samples from the new home (no stale geometry).
            follow.reset()
        }
        placedHomeFrame = target.frame
        homeVisibleFrame = target.visibleFrame
        homeDisplayFrame = placed.displayFrame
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

    /// The target and its display's full frame (from the same display read).
    private func placement() -> (target: FloatingPetTarget, displayFrame: CGRect)? {
        let displays = screens.displays()
        let petSize = size.points
        func displayFrame(of target: FloatingPetTarget) -> CGRect {
            displays.first { $0.id == target.displayID && $0.visibleFrame == target.visibleFrame }?.frame
                ?? target.visibleFrame
        }
        if let saved = FloatingPetPlacement.savedTarget(displays: displays, saved: savedPlacement, size: petSize) {
            retainedDisplayID = saved.displayID
            choosesByPointer = false
            return (saved, displayFrame(of: saved))
        }
        let pointer = choosesByPointer ? screens.pointer() : nil
        guard let target = FloatingPetPlacement.target(
            displays: displays, retained: retainedDisplayID,
            pointer: pointer, main: screens.mainDisplayID(), size: petSize
        ) else { return nil }
        retainedDisplayID = target.displayID
        choosesByPointer = false
        return (target, displayFrame(of: target))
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
        // A deferred user cue whose natural boundary has come starts first
        // (it refreshes everything itself).
        if allowAcknowledgment, surface != nil, startDueUserCue(at: date) { return }
        pruneDragMotion(at: date)
        refreshStatus(at: date)
        checkManualAction(now: date, allowed: allowAcknowledgment)
        checkInteractionCue(now: date, allowed: allowAcknowledgment)
        checkPointerCue(now: date, allowed: allowAcknowledgment)
        checkModelCue(now: date, allowed: allowAcknowledgment)
        // Safety (hidden, occluded, a press/drag, busy, Reduce Motion, a new
        // sheet) suppresses automatic cues at once. A plain hover is not a
        // safety reason: like a running Actions preview, Oops or pointer cue
        // (the user's own interaction) it holds new automatic cues — a cue
        // playing finishes its cycles, queued Copilot reactions wait — and
        // decoration ends at its current cycle end.
        let safe = allowAcknowledgment && surface != nil && !content.isOccluded
            && drag == nil && !pets.isBusy && !motion.reduceMotion()
        let hovered = pointerOnPet && drag == nil
        let interacting = manualAction != nil || interactionCue != nil || pointerCue != nil
        let canAnimate = safe && !interacting && !hovered
        // A local-model pose shown now is decoration: a queued reaction waits
        // for the end of its current sprite cycle, where it then ends.
        let modelPlaying = modelCue.map { $0.cue.state(at: date) != nil } ?? false
        let modelBoundary = modelPlaying ? modelCue?.cue.nextCycleBoundary(after: date) : nil
        rhythm.observe(
            activity.rhythmSnapshot(), factualState: statusState, statusIsHealth: statusIsHealth,
            completionReactions: activity.completionReactions(),
            canAnimate: canAnimate, holdsReactions: safe && (interacting || hovered),
            holdReason: manualAction != nil ? .actionPlaying : (interacting ? .interactionPlaying : .pointer),
            now: date, minimumReactionDuration: activity.minimumReactionDuration(),
            decorativeBoundary: modelBoundary
        )
        if rhythm.pending != nil, modelCue != nil {
            // Factual reactions are never delayed by decoration beyond a cycle.
            if modelPlaying {
                endModelCueAtCycleBoundary(at: date, reason: .reactionPlaying)
            } else if modelCue.map({ $0.cue.startedAt > date }) ?? false {
                dropModelCue(reason: .reactionPlaying)
            }
        }
        // A fresh reaction outranks a local-model pose (only one that would
        // overlap it; by construction a playing one has ended first).
        yieldModelCueToEvent(now: date)
        // Anything that now forbids following pauses it (the probe re-samples
        // a baseline before it may run again; callers update roaming).
        if follow.isActive, !mayFollow(at: date) { follow.reset() }
        // Ambient runs on these same refreshes; never during an actual
        // roaming step or a local-model pose. Companion life starts its Idle
        // lives only from roaming opportunities.
        // A due spontaneous wave or hop replaces an interval Idle life (same
        // clock; companion life has no interval starts and uses walk ends).
        let gesture = surface != nil && !companionLife ? dueGesture(at: date, allowsJump: true) : nil
        // Ordinary reasons (a walk or run step, a local-model pose) let a
        // resting life finish its current cycle; nothing new starts while a
        // pose is held or a user cue waits.
        let posing = modelCue.map { $0.cue.state(at: date) != nil } ?? false
        let yieldReason: PetActivityLogReason = hovered ? .pointer : roam.locomotion != nil ? .walking
            : (follow.locomotion != nil ? .following : .reactionPlaying)
        let gestured = rhythm.observeAmbient(
            interval: activity.ambientInterval(), factualState: statusState,
            canAnimate: safe && !interacting, now: date,
            startsOnInterval: !companionLife && modelCue == nil && !hasDeferredUserCue,
            gesture: gesture, idleAllowed: idleAllowed(at: date),
            yieldsAtCycleBoundary: hovered || roam.locomotion != nil || follow.locomotion != nil || posing,
            yieldReason: yieldReason, minimumDecorativeSpacing: activity.decorativeSpacing(),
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
        var deadline = surface == nil || isShutDown ? nil : nextCueDeadline(after: date)
        // A playing Actions preview's own end timer owns the next transition
        // (it refreshes and reschedules when it fires): a later deadline
        // (e.g. a queued reaction's 60 s limit) needs no second live timer.
        if let manual = manualAction, manualEnd != nil, let next = deadline, next >= manual.endsAt {
            deadline = nil
        }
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

    /// Priority: Actions preview > Oops (clicks) > pointer cue (double-click
    /// jump, hover wave) > event cue > local-model pose > ambient
    /// life/gesture (health rows are applied by the renderer and every check
    /// before this).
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
        } else if let pointer = pointerCue {
            // Greeting strokes for a wave, stars for a jump (never attention).
            cue = pointer
            mark = PetCueMark.forGesture(pointer.row)
        } else if let model = modelCue {
            if model.cue.startedAt > date, let before = rhythm.activeCue(at: date) {
                // Held behind a reaction or a resting life finishing its
                // cycle: switches exactly at its end, without a check.
                cue = before
                mark = before == rhythm.acknowledgment
                    ? PetCueMark.forReaction(before.row) : PetCueMark.forGesture(before.row)
                resuming = model.cue
                resumingMark = PetCueMark.forReaction(model.cue.row)
            } else if let event = rhythm.acknowledgment, event.state(at: date) != nil {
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
        var rowChanged = false
        if content.acknowledgment != cue {
            content.acknowledgment = cue
            rowChanged = true
            // A cue row shown during a landing stays inside the panel too.
            if let cue { includeDragBounds(for: cue.row) }
        }
        if content.cueMark != mark { content.cueMark = mark }
        if content.resumingCue != resuming {
            content.resumingCue = resuming
            rowChanged = true
            if let resuming { includeDragBounds(for: resuming.row) }
        }
        if content.resumingMark != resumingMark { content.resumingMark = resumingMark }
        if content.pairedCue != pairedCue { content.pairedCue = pairedCue }
        if content.pairedTarget != pairedTarget { content.pairedTarget = pairedTarget }
        // Every rhythm decision is followed by this publication: report the
        // Idle life (started, paused/shifted or cleared) to the shared lease.
        idleLease?.update(.desktop, rhythm: rhythm, at: date)
        updateProvenance(at: date)
        if rowChanged { releaseCaptureOffShownRow() }
    }

    /// Publishes the source badge of what is animating now.
    private func updateProvenance(at date: Date) {
        let shown = shownProvenance(at: date)
        if content.provenance != shown { content.provenance = shown }
    }

    // MARK: Arbitration at natural boundaries

    /// The earliest time a new finite cue may start without truncating the
    /// one shown now, and whether that one is decoration (which then ends
    /// there). Copilot reactions and the user's own cues (Actions, Oops,
    /// pointer cues) play to their end; a local-model pose or a resting
    /// life/gesture finishes only its current sprite cycle. Nil: nothing
    /// finite is shown.
    private func naturalBoundary(at date: Date) -> (date: Date, decorative: Bool, pointer: Bool)? {
        func end(_ cue: PetVisualAcknowledgment) -> Date { cue.startedAt.addingTimeInterval(cue.duration) }
        if let manual = manualAction, manual.isPlaying(at: date) { return (manual.endsAt, false, false) }
        if let oops = interactionCue, oops.state(at: date) != nil { return (end(oops), false, false) }
        if let pointer = pointerCue, Self.pointerCueIsPlaying(pointer, at: date) {
            // The user's own newer cue (a jump, the Oops, an Action) takes
            // over a wave or jump at the end of its current sprite cycle.
            return (pointer.nextCycleBoundary(after: date), false, true)
        }
        if let event = rhythm.acknowledgment, event.state(at: date) != nil { return (end(event), false, false) }
        if let model = modelCue, model.cue.state(at: date) != nil {
            let boundary = model.cue.nextCycleBoundary(after: date)
            return boundary > date ? (boundary, true, false) : nil
        }
        if let boundary = rhythm.ambientCycleBoundary(at: date), boundary > date { return (boundary, true, false) }
        return nil
    }

    /// A pointer cue playing ends at its current cycle end, for the user's
    /// newer cue (never midway; logged as ended early).
    private func endPointerCueAtCycleBoundary(at date: Date) {
        guard let cue = pointerCue, Self.pointerCueIsPlaying(cue, at: date) else { return }
        let boundary = cue.nextCycleBoundary(after: date)
        guard boundary < cue.startedAt.addingTimeInterval(cue.duration) else { return }
        pointerCue = cue.ending(at: boundary)
        audit(.pointerCueStopped(cue.row, .interactionPlaying))
    }

    /// Decoration gives way to a user cue waiting for `naturalBoundary`: a
    /// playing pose or resting life ends at its current cycle end; a held
    /// pose or a paused resting life (not visible) is dropped.
    private func yieldDecoration(at date: Date, reason: PetActivityLogReason) {
        if let model = modelCue {
            if model.cue.state(at: date) != nil {
                endModelCueAtCycleBoundary(at: date, reason: reason)
            } else if model.cue.startedAt > date {
                dropModelCue(reason: reason)
            }
        }
        rhythm.endAmbientAtCycleBoundary(now: date, reason: reason)
        recordRhythmReports()
        publishCue()
        scheduleCueCheck(now: date)
    }

    /// Shortens a playing local-model pose to the end of its current cycle.
    private func endModelCueAtCycleBoundary(at date: Date, reason: PetActivityLogReason) {
        guard var model = modelCue, model.cue.state(at: date) != nil else { return }
        let boundary = model.cue.nextCycleBoundary(after: date)
        guard boundary < model.cue.startedAt.addingTimeInterval(model.cue.duration) else { return }
        model.cue = model.cue.ending(at: boundary)
        if model.endReason == nil { model.endReason = reason }
        modelCue = model
    }

    /// A user cue (Actions, Oops, pointer cue) waits for a natural boundary.
    private var hasDeferredUserCue: Bool {
        pendingAction != nil || pendingOopsAt != nil || pendingPointerCue != nil
    }

    /// Starts a deferred user cue whose boundary has come (Actions first,
    /// then the Oops, then a pointer cue). Each start re-checks every rule
    /// and refreshes; returns whether one started.
    private func startDueUserCue(at date: Date) -> Bool {
        if let pending = pendingAction, date >= pending.startsAt {
            pendingAction = nil
            playingAction = nil
            if playAction(pending.row) { return true }
        }
        if let at = pendingOopsAt, date >= at {
            pendingOopsAt = nil
            if startOops(at: date) { return true }
        }
        if let pending = pendingPointerCue, drag == nil, date >= pending.startsAt {
            checkPendingPointerCue(at: date)
            if pointerCue.map({ Self.pointerCueIsPlaying($0, at: date) }) ?? false { return true }
        }
        return false
    }

    /// No header Idle life is running or paused (see `PetAmbientIdleLease`).
    private func idleAllowed(at date: Date) -> Bool {
        idleLease?.allowsIdle(for: .desktop, at: date) ?? true
    }

    private func activityChanged() {
        refreshActivity()
        updateRoaming()
    }

    /// The factual presentation at `date` (state, health, activity, source).
    private func refreshStatus(at date: Date) {
        let presentation = activity.presentation(date)
        statusState = presentation.state
        statusIsHealth = presentation.isHealth
        statusIsActivity = presentation.isActivity
        statusSource = presentation.source
    }

    /// The desktop pet's actual finite reaction scheduler at `date`, for the
    /// Pets page's read-only queue view (nil while the pet is not shown).
    func reactionQueueSnapshot(at date: Date) -> PetReactionQueueSnapshot? {
        guard surface != nil, !isShutDown else { return nil }
        return rhythm.queueSnapshot(at: date)
    }

    /// What the desktop pet animates at `date`, as a label (Pets page):
    /// the user's Actions or mouse, a Copilot reaction, a local-model pose,
    /// spontaneous life, the looping Copilot activity pose or rest.
    func shownProvenance(at date: Date) -> PetShownProvenance {
        guard surface != nil, !statusIsHealth else { return .none }
        if manualAction != nil { return .actions }
        if interactionCue?.state(at: date) != nil || pointerCuePlaying(at: date) || follow.locomotion != nil {
            return .mouse
        }
        if let event = rhythm.acknowledgment, event.state(at: date) != nil { return .copilot(.sessionLog) }
        if let model = modelCue, model.cue.state(at: date) != nil { return .localModel }
        if roam.locomotion != nil { return .pet }
        if let ambient = rhythm.ambient, ambient.state(at: date) != nil { return .pet }
        if statusIsActivity, let source = statusSource { return .copilot(source) }
        return .none
    }

    private func applyDisplayedState() {
        if content.isHealthRow != statusIsHealth { content.isHealthRow = statusIsHealth }
        updateProvenance(at: now())
        let state = follow.locomotion?.animationState ?? roam.locomotion?.animationState
            ?? PetVisualRhythm.restState(for: statusState)
        guard content.state != state else { return }
        content.state = state
        // Keep the new row's visible pixels inside the panel too.
        includeDragBounds(for: state)
        releaseCaptureOffShownRow()
    }

    /// On a change of the shown row (a cue starting, ending or being cut, or
    /// a new rest/run row), the capture follows the new row's pixels at once,
    /// not only on the next probe: when the last known pointer location is
    /// no longer on an opaque pixel of the row shown now, the panel stops
    /// taking the pointer. It only ever releases (taking the pointer stays
    /// the probe's job, so no arrival, wave or re-arm can come from here),
    /// never during a press/drag (latched until release), and does not
    /// refresh (no re-entrancy). The pointer has not left the sprite, so the
    /// click sequences (a pending Oops count or double click) are kept; the
    /// next probe reconciles everything else as usual.
    private func releaseCaptureOffShownRow() {
        guard capturesPointer, drag == nil, surface != nil, let frame = surfaceFrame,
              let pointer = lastKnownPointer, !hitsSprite(pointer, in: frame) else { return }
        objectWillChange.send()
        capturesPointer = false
        // The same check: the pointer is no longer over the row shown (the
        // next probe then sees no hover change, as before: no extra refresh).
        pointerOverSprite = false
        surface?.setCapturesPointer(false)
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
        stopPointerCue(reason: .hidden)
        pendingPointerCue = nil
        pendingOopsAt = nil
        doubleClick.reset()
        pointerWithPet = false
        reentryOrigin = nil
        lastEvaluatedFrame = nil
        lastOnSpritePointer = nil
        lastProbePointer = nil
        lastKnownPointer = nil
        follow.reset()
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
        homeDisplayFrame = nil
        capturesPointer = false
        pointerOverSprite = false
        petPressedButtons = 0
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
        if pointer.x.isFinite, pointer.y.isFinite { lastKnownPointer = pointer }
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
            follow.reset()
        }
        // A missed mouse-up (noticed by the probe) is never a click, and ends
        // the double-click pair (and a jump held back for it).
        if !released {
            doubleClick.reset()
            if pendingPointerCue?.row == .jumping { pendingPointerCue = nil }
        }
        update()
        guard released, !session.moved else { return }
        // A click is released on the sprite as shown now: a release on a
        // transparent pixel (even below the drag threshold) is none, and it
        // breaks both click sequences.
        if let frame = surfaceFrame, surface != nil, hitsSprite(pointer, in: frame) {
            lastOnSpritePointer = pointer
            registerClick(
                pressedAt: session.pressedAt, pressedAtLocation: session.startPointer,
                clickCount: session.clickCount, at: pointer
            )
        } else {
            endClickSequences()
        }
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
        // Hovered (also without the capture, while a press made elsewhere
        // is held over the sprite) or pressed on with any button.
        guard !pointerOnPet, petPressedButtons == 0 else { return .pointer }
        // Following owns the pet while it runs (one movement owner).
        guard !follow.chasing else { return .following }
        // Never during ongoing Copilot activity (its pose keeps looping).
        guard statusState == .idle
                || (companionLife && PetVisualRhythm.restState(for: statusState) == .idle) else {
            return statusIsHealth ? .statusRow : .copilotActive
        }
        guard !content.isOccluded else { return .hidden }
        guard !pets.isBusy else { return .busy }
        guard rhythm.acknowledgment?.state(at: now()) == nil else { return .reactionPlaying }
        guard interactionCue == nil, !pointerCuePlaying(at: now()) else { return .interactionPlaying }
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
        // During a walk's yield, decide on the activity valid now (work may
        // have ended or expired without a notification), never a cached one.
        if walkYieldAt != nil { refreshStatus(at: now()) }
        if let blocker = roamBlocker {
            var reason = blocker
            if blocker == .copilotActive {
                // Valid Copilot activity outranks an autonomous walk, but not
                // midway through a sprite cycle: the walk finishes its current
                // cycle (same speed), then pauses and the activity shows.
                if walkMayFinishCycle(at: now()) { return }
                // A safety or other priority reason stopping it sooner is
                // the reason it stopped.
                reason = walkYieldInterruption(at: now()) ?? blocker
            }
            stopRoaming(reason: reason)
            return
        }
        walkYieldAt = nil
        guard roamTick == nil else { return }
        roamTick = motion.ticker(FloatingPetClock.roamInterval) { [weak self] in self?.stepRoam() }
        if isWalking { audit(.walkResumed) }
    }

    /// Pauses (offset kept, no catch-up on resume) and shows the status.
    /// `reason` describes a paused walk in the activity log (nil when the
    /// caller abandons the walk right after, which it logs itself).
    private func stopRoaming(reason: PetActivityLogReason?) {
        walkYieldAt = nil
        let tick = roamTick
        roamTick = nil
        tick?.cancel()
        roam.pause()
        // A deferred Idle life is dropped: the resumed roam rests (`living` ends).
        deferredIdleLife = false
        if tick != nil, let reason, isWalking { audit(.walkPaused(reason)) }
        applyDisplayedState()
    }

    /// Whether an autonomous walk may keep moving at `date` only to finish
    /// the sprite cycle it is in, because valid Copilot activity began (the
    /// only roaming blocker then). Every safety or other priority reason
    /// (hidden, occluded, Reduce Motion, busy, hover/press/drag, health, a
    /// reaction, Oops, pointer cue, pose, Actions, following) still stops
    /// it at once. Sets the boundary once (the walk row's wall-clock cycle
    /// end, matching how the row is drawn); false at or after it.
    private func walkMayFinishCycle(at date: Date) -> Bool {
        guard roamTick != nil, let locomotion = roam.locomotion, walkYieldInterruption(at: date) == nil
        else { return false }
        let end = walkYieldAt ?? Self.wallClockCycleEnd(of: locomotion.animationState, after: date)
        walkYieldAt = end
        return date < end
    }

    /// The first safety or priority reason that stops a walk at once even
    /// while Copilot activity would let it finish its cycle (nil: none).
    private func walkYieldInterruption(at date: Date) -> PetActivityLogReason? {
        if surface == nil || isShutDown || content.isOccluded { return .hidden }
        if motion.reduceMotion() { return .reduceMotion }
        if pets.isBusy { return .busy }
        if pointerOnPet || petPressedButtons != 0 { return .pointer }
        if statusIsHealth { return .statusRow }
        if follow.chasing { return .following }
        if manualAction != nil { return .actionPlaying }
        if interactionCue != nil || pointerCuePlaying(at: date) { return .interactionPlaying }
        if modelCue != nil || rhythm.acknowledgment?.state(at: date) != nil { return .reactionPlaying }
        return nil
    }

    /// End of the wall-clock sprite cycle of `row` that `date` is in (the
    /// renderer loops locomotion rows on wall-clock phase); `date` itself
    /// when it is on a boundary.
    static func wallClockCycleEnd(of row: PetAnimationState, after date: Date) -> Date {
        let loop = Double(row.loopMilliseconds) / 1_000
        let time = date.timeIntervalSinceReferenceDate
        guard loop > 0, time.isFinite else { return date }
        let end = (time / loop).rounded(.up) * loop
        return end - time < 1e-6 ? date : Date(timeIntervalSinceReferenceDate: end)
    }

    /// A walk is under way (moving, or paused on the way).
    private var isWalking: Bool {
        if case .walking = roam.phase { return true }
        return false
    }

    /// Roaming back to a fresh rest at home; an unfinished walk is logged
    /// as abandoned for `reason`.
    private func resetRoam(reason: PetActivityLogReason) {
        walkYieldAt = nil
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
        retireEndedPointerCue(at: now())
        // At the walk's yield boundary, reconcile the activity valid now: if
        // the work ended or expired meanwhile (even unnotified), the walk
        // simply continues on this very tick; nothing stale is revived.
        if let yieldAt = walkYieldAt, now() >= yieldAt {
            refreshStatus(at: now())
            if roamBlocker == nil { walkYieldAt = nil }
        }
        // Only the walk's current cycle may still run while Copilot activity
        // waits for it (no new choice: an arrival stops it at once).
        let finishingCycle = walkYieldAt != nil && walkMayFinishCycle(at: now())
        guard mayRoam || finishingCycle, homeFrame != nil, homeVisibleFrame != nil else {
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
            let spacing = activity.decorativeSpacing()
            if rhythm.mayStartAmbientLife(now: date, minimumDecorativeSpacing: spacing), !idleAllowed(at: date) {
                // Only the header's Idle life is in the way: wait (`living`).
                deferredIdleLife = true
            } else if rhythm.startAmbientLife(
                now: date, idleAllowed: idleAllowed(at: date), minimumDecorativeSpacing: spacing,
                random: { self.motion.random($0) }
            ) {
                recordRhythmReports()
                publishCue()
                scheduleCueCheck(now: date)
            } else {
                roam.endLife(now: date, configuration: motion.roaming, random: { self.motion.random($0) })
            }
        }
        if roam.locomotion != nil, rhythm.ambient != nil {
            // Actual walking ends ambient (no resume) at the end of its
            // current sprite cycle, never midway; speeds are unchanged.
            rhythm.endAmbientAtCycleBoundary(now: date, reason: .walking)
            recordRhythmReports()
            publishCue()
            scheduleCueCheck(now: date)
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
        guard rhythm.mayStartAmbientLife(now: checked, minimumDecorativeSpacing: activity.decorativeSpacing()) else {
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
        guard !ambientLifeIsActive(at: date),
              rhythm.mayStartAmbientLife(now: date, minimumDecorativeSpacing: activity.decorativeSpacing()) else {
            dropDeferredIdleLife(at: date)
            return true
        }
        guard idleAllowed(at: date) else { return true }
        deferredIdleLife = false
        if rhythm.startAmbientLife(
            now: date, minimumDecorativeSpacing: activity.decorativeSpacing(), random: { self.motion.random($0) }
        ) {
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
        probePointer(generation: probeGeneration)
    }

    private func stopPointerProbe() {
        let tick = probeTick
        probeTick = nil
        probeIsNear = false
        probeGeneration &+= 1
        tick?.cancel()
    }

    private func scheduleProbe(near: Bool) {
        probeTick?.cancel()
        probeIsNear = near
        probeGeneration &+= 1
        let generation = probeGeneration
        probeTick = motion.ticker(near ? FloatingPetClock.probeNearInterval : FloatingPetClock.probeFarInterval) {
            [weak self] in self?.probePointer(generation: generation)
        }
    }

    /// Takes the pointer only over the sprite's opaque blocks. A press that
    /// starts elsewhere never acquires it; an ongoing drag keeps it until
    /// release (a missed mouse-up ends the drag here). The same reading also
    /// detects a hover arrival (wave) and drives cursor following; nothing
    /// else reads the pointer for them.
    private func probePointer(generation: UInt64) {
        guard generation == probeGeneration, probeTick != nil, surface != nil, surfaceFrame != nil else { return }
        pruneDragMotion(at: now())
        // A pointer cue whose time is over never keeps blocking following,
        // wandering or a new wave, whether or not its check has run.
        if retireEndedPointerCue(at: now()) {
            updateRoaming()
            guard generation == probeGeneration, probeTick != nil, surface != nil else { return }
        }
        let pointer = screens.pointer()
        // One coherent button sample per probe (a single system read).
        let pressed = motion.pressedButtons?() ?? (motion.primaryButtonDown() ? 1 : 0)
        let buttonDown = (pressed & 1) != 0
        // A press on the pet ends once its button is up, also when its
        // mouse-up went elsewhere or was missed.
        let releasedPetButtons = petPressedButtons & ~pressed
        petPressedButtons &= pressed
        let previousPointer = lastProbePointer
        lastProbePointer = pointer
        lastKnownPointer = pointer
        if drag != nil {
            if buttonDown {
                setCapturesPointer(true)
                return
            }
            finishDrag(at: pointer)
            guard probeTick != nil, surface != nil else { return }
        }
        guard let frame = surfaceFrame else { return }
        // Capture: exactly the row shown now (unchanged rule). It is taken
        // only with no button held that was pressed elsewhere (the primary
        // always counts: a primary press on the pet is a drag, handled
        // above), so a drag of any button that started in another app never
        // makes the panel take a later press over the sprite. Buttons pressed
        // on the pet do not prevent it; an existing capture is kept.
        let onShownRow = hitsSprite(pointer, in: frame)
        let heldElsewhere = buttonDown || (pressed & ~petPressedButtons) != 0
        let captures = (!heldElsewhere || capturesPointer) && onShownRow
        // Hovering pauses wandering whether or not the panel takes the
        // pointer (see `roamBlocker`).
        let hoverChanged = pointerOverSprite != onShownRow
        pointerOverSprite = onShownRow
        let pointerMoved = previousPointer.map {
            let dx = pointer.x - $0.x, dy = pointer.y - $0.y
            return dx.isFinite && dy.isFinite && (dx * dx + dy * dy).squareRoot() >= Self.hoverMovement
        } ?? false
        // Entry and exit are judged by the pointer's own movement against
        // the sprite as drawn now (row shown, current frame): the previous
        // probe position is evaluated in the current rendering, so a row
        // change or the pet moving under/away from a still pointer is
        // neither (a still pointer never enters or leaves).
        let previousOnShownRow = previousPointer.map { hitsSprite($0, in: frame) } ?? false
        // Hover entry (notification only): the pointer itself moved onto an
        // opaque pixel of the row shown, with no button held (any button, as
        // sampled now: a drag of any button from elsewhere crossing the
        // sprite never waves), either from a
        // pixel empty as drawn now while the panel did not already hold the
        // pointer (so not right after a drag or a press), or as its first
        // own move after a genuine departure while it stayed around the
        // departure spot (`reentryOrigin`; e.g. the rest row returned under
        // it when a wave ended). Moves within the sprite are no entry (also
        // after the pet moved under a still pointer). It waves, unless a
        // click burst is under way (a click within the Oops window, a pending
        // first click or a held-back jump that is not yet stale): then the
        // pointer is still interacting, and a wave could make the next
        // click's pixel transparent. An entry never ends the click sequences:
        // coming back from a spot the animation emptied under a still pointer
        // is not having left.
        dropStalePendingPointerCue(at: now())
        // The pet's own geometry moved since the previous evaluation (a walk,
        // a run after the pointer, a drop, an Actions shift, a size or
        // display change). Any departure spot is void (so the pet coming back
        // under a still pointer never counts as a return). Row changes alone
        // keep the frame and are unaffected.
        let priorFrame = lastEvaluatedFrame
        let geometryChanged = priorFrame != frame
        lastEvaluatedFrame = frame
        if geometryChanged { reentryOrigin = nil }
        let crossedIn = previousPointer != nil && !previousOnShownRow && !capturesPointer
        let entered = pressed == 0 && pointerMoved && onShownRow && (crossedIn || reentryOrigin != nil)
        if entered { reentryOrigin = nil }
        let arrived = entered && !clickBurstInProgress(at: now())
        // Exit (a genuine departure: ends the click sequences and a held-back
        // jump), only for a pointer that was with the pet (seen on the
        // visible sprite or pressed on it since its last departure): the
        // pointer itself moved off the pet — (a) across the outline as drawn
        // now (its previous position opaque in the row shown), (b) out of the
        // panel, or (c) into empty space: a pixel neither the row shown nor
        // the rest row draws, more than `strandTolerance` from where the
        // pointer was last on the visible sprite. Not an exit: a move
        // straight from a spot the animation emptied under the still pointer
        // onto the sprite, small moves (≤ the tolerance) around such a spot,
        // moves within the rest row's pixels while a cue hides them, or any
        // movement of a pointer that was not with the pet.
        //
        // When the pet's frame also moved in the same interval, the previous
        // position is judged where the pet was then (`priorFrame`): a pointer
        // that was on the sprite there and itself moved to a spot off it now
        // counts as leaving. Who caused the separation cannot be told apart
        // (no event monitors), so this errs towards ending the click
        // sequences whenever the pointer itself moved and ended off the
        // sprite; a pointer that did not move never leaves.
        if pointerMoved, !onShownRow, pointerWithPet {
            let wasOnSprite = geometryChanged
                ? (previousPointer.flatMap { previous in priorFrame.map { hitsSprite(previous, in: $0) } } ?? false)
                : previousOnShownRow
            let intoEmptySpace = !hitsSprite(pointer, in: frame, row: content.state)
                && (lastOnSpritePointer.map { Self.distance($0, pointer) > Self.strandTolerance } ?? true)
            if wasOnSprite || !FloatingPetPlacement.contains(frame, pointer) || intoEmptySpace {
                endClickSequences()
                pointerWithPet = false
                reentryOrigin = pointer
            }
        }
        // The pet moved away from a pointer that did not leave by its own
        // movement (still, or not judged an exit): it is no longer with the
        // pet, but nothing is cleared (not a departure, no departure spot).
        if geometryChanged, !onShownRow { pointerWithPet = false }
        // The departure spot stays valid while the pointer stays around it:
        // within the tolerance, on the rest row's pixels or covered by the
        // sprite again without moving. Moving on into other empty space (or
        // out of the panel) drops it; a later return is judged as a crossing.
        if let origin = reentryOrigin, !onShownRow, Self.distance(origin, pointer) > Self.strandTolerance,
           !hitsSprite(pointer, in: frame, row: content.state) {
            reentryOrigin = nil
        }
        // Where the pointer was last seen on the visible sprite.
        if onShownRow {
            lastOnSpritePointer = pointer
            pointerWithPet = true
        }
        // A primary press seen off the visible sprite went to another app
        // (the panel takes only the row shown): the click sequences on the
        // pet end (no monitors: only the button state). A genuine press on
        // the sprite not yet delivered is on the row shown, so it is kept.
        if buttonDown, drag == nil, !onShownRow { endClickSequences() }
        let captureChanges = captures != capturesPointer
        setCapturesPointer(captures)
        guard probeTick != nil, surface != nil else { return }
        // A capture change already announced, refreshed and re-evaluated
        // wandering. Hovering without it (only while a press made elsewhere
        // is held) is the pointer on the pet just the same: Actions
        // availability, a running preview, cues and model poses follow it.
        if !captureChanges, hoverChanged {
            objectWillChange.send()
            refreshActivity()
            updateRoaming()
            guard probeTick != nil, surface != nil else { return }
        } else if !captureChanges, releasedPetButtons != 0 {
            updateRoaming()
            guard probeTick != nil, surface != nil else { return }
        }
        if arrived {
            // One arrival, one chance: a blocked wave is dropped, never replayed.
            requestPointerCue(.waving, at: pointer, date: now())
            guard probeTick != nil, surface != nil else { return }
        }
        checkPendingPointerCue(at: now())
        guard probeTick != nil, surface != nil else { return }
        // Hover (also while a press made elsewhere kept the panel from
        // taking the pointer) and a held press on the pet pause following.
        stepFollow(pointer: pointer, onShownRow: onShownRow, at: now())
        guard probeTick != nil, let current = surfaceFrame else { return }
        // A run keeps the near rate wherever the pointer is.
        let near = Self.distance(from: pointer, to: current) <= FloatingPetClock.probeNearDistance || follow.chasing
        if near != probeIsNear, probeTick != nil { scheduleProbe(near: near) }
    }

    /// Pointer travel between two probes that counts as a moving pointer for
    /// a hover arrival or exit, points.
    static let hoverMovement: CGFloat = 0.5
    /// Moves into empty space this close to where the pointer was last on
    /// the visible sprite are jitter around a spot the animation emptied,
    /// not an exit, points (the drag threshold).
    static let strandTolerance: CGFloat = dragThreshold

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = a.x - b.x, dy = a.y - b.y
        return (dx * dx + dy * dy).squareRoot()
    }

    /// A click burst on the pet is under way: a counted click within the
    /// Oops window, a first click a second press could still pair with, or
    /// a held-back jump.
    private func clickBurstInProgress(at date: Date) -> Bool {
        clickCounter.isInProgress(at: date) || pendingPointerCue != nil
            || doubleClick.isPending(at: date, interval: motion.doubleClickInterval())
    }

    /// Ends both click sequences (Oops count, double-click pair) and drops a
    /// jump held back for them (the Oops cooldown is kept).
    private func endClickSequences() {
        clickCounter.resetSequence()
        doubleClick.reset()
        pendingPointerCue = nil
    }

    private func setCapturesPointer(_ captures: Bool) {
        guard captures != capturesPointer else { return }
        // Actions availability reads this: announce real transitions only
        // (not `@Published`, which would also fire on unchanged writes).
        objectWillChange.send()
        capturesPointer = captures
        surface?.setCapturesPointer(captures)
        // The click sequences end on a visible entry or exit of the pointer
        // itself or a press off the sprite (see `probePointer`), not on a
        // capture change (a row change under a still pointer is neither).
        refreshActivity()
        updateRoaming()
    }

    /// Whether `pointer` lies on an opaque block of `row` (default: the row
    /// shown now) as drawn in the panel at `frame`. Only the shown row's own
    /// pixels ever take the pointer.
    private func hitsSprite(_ pointer: CGPoint, in frame: CGRect, row explicitRow: PetAnimationState? = nil) -> Bool {
        let date = now()
        let row = explicitRow ?? displayedRow(at: date)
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
        if let waiting = pendingAction { return .playing(waiting.row) }
        if let reason = actionSuppressionReason() { return .unavailable(reason) }
        let current = date ?? now()
        // Health rows (startup/stale/paused) keep precedence, as for every cue.
        if activity.presentation(current).isHealth {
            return .unavailable("Unavailable while the watcher is starting, paused or out of date.")
        }
        // A verified Copilot event cue already playing is never interrupted.
        if rhythm.acknowledgment?.state(at: current) != nil {
            return .unavailable("The pet is reacting to Copilot activity. Try again in a moment.")
        }
        // The Oops for your clicks is not interrupted either (also one waiting).
        if interactionCue?.state(at: current) != nil || pendingOopsAt != nil {
            return .unavailable("The pet is reacting to your clicks. Try again in a moment.")
        }
        return .available
    }

    /// The current sheet has this verified row (never the unverified v2 rows).
    func supportsAction(_ row: PetAnimationState) -> Bool {
        guard FloatingPetManualAction.rows.contains(row), let sheet = content.sheet else { return false }
        return row.row < sheet.version.rows
    }

    /// Plays `row` on the desktop pet for its whole-cycle
    /// `FloatingPetManualAction.playDuration` (at least 3 s) when available;
    /// otherwise does nothing (presses during a preview are not queued).
    /// Behind a decorative cue it starts at that cue's current cycle end.
    /// Returns whether it started or was scheduled.
    @discardableResult
    func playAction(_ row: PetAnimationState) -> Bool {
        let date = now()
        guard actionAvailability(at: date) == .available, supportsAction(row) else {
            if activityLog != nil { audit(.manualNotStarted(row, actionRefusal(row, at: date))) }
            return false
        }
        // Your newer press supersedes a wave or jump for your pointer held
        // back for later (never replayed).
        pendingPointerCue = nil
        // A resting life, local-model pose or pointer cue finishes its
        // current sprite cycle first; the preview starts at that cycle end.
        if let boundary = naturalBoundary(at: date), boundary.decorative || boundary.pointer {
            yieldDecoration(at: date, reason: .actionPlaying)
            endPointerCueAtCycleBoundary(at: date)
            pendingAction = (row, boundary.date)
            playingAction = row
            scheduleCueCheck(now: date)
            return true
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
        manualEnd = ticker(action.endsAt.timeIntervalSince(action.startedAt)) { [weak self] in
            guard let self, self.manualAction?.generation == generation else { return }
            self.endManualAction(reason: nil)
            self.activityChanged()
        }
        if action.direction != nil {
            manualTick = motion.ticker(FloatingPetClock.roamInterval) { [weak self] in
                self?.stepManualAction(generation: generation)
            }
        }
        // Now that the preview's end timer exists, a later cue check it
        // covers is dropped (one live cue deadline).
        scheduleCueCheck(now: date)
        return true
    }

    /// Immediate suppressions shared by start and every later check.
    private func actionSuppressionReason(includingHover: Bool = true) -> String? {
        actionSuppression(includingHover: includingHover)?.message
    }

    /// The same suppressions with their activity-log reason.
    /// `includingHover` false: the checks that may end a preview already
    /// playing (a plain hover only blocks new starts; a press/drag ends it).
    private func actionSuppression(includingHover: Bool = true) -> (message: String, reason: PetActivityLogReason)? {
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
        if includingHover ? pointerOnPet : drag != nil {
            return (message: "Unavailable while the pointer is on the desktop pet.", reason: .pointer)
        }
        return nil
    }

    /// Why a press was refused (activity log only; mirrors `actionAvailability`).
    private func actionRefusal(_ row: PetAnimationState, at date: Date) -> PetActivityLogReason {
        if manualAction != nil { return .actionPlaying }
        if let suppression = actionSuppression() { return suppression.reason }
        if activity.presentation(date).isHealth { return .statusRow }
        if rhythm.acknowledgment?.state(at: date) != nil { return .reactionPlaying }
        if interactionCue?.state(at: date) != nil || pendingOopsAt != nil { return .interactionPlaying }
        return supportsAction(row) ? .unknown : .unsupported
    }

    /// Ends a running preview when it is over or any suppression applies
    /// (`allowed` false: a new sheet). Called on every activity refresh.
    private func checkManualAction(now date: Date, allowed: Bool) {
        guard let action = manualAction else { return }
        if !allowed || !action.isPlaying(at: date) || actionSuppressionReason(includingHover: false) != nil
            || statusIsHealth || !supportsAction(action.row) {
            // The reason is derived (re-reading the same guards) only for the log.
            let reason: PetActivityLogReason?
            if activityLog == nil || date >= action.endsAt {
                reason = nil // played its full duration (or nothing to log)
            } else if date < action.startedAt {
                reason = .unknown
            } else if !allowed {
                reason = .petChanged
            } else if let suppression = actionSuppression(includingHover: false) {
                reason = suppression.reason
            } else if statusIsHealth {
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
        if let waiting = pendingAction {
            // A press still waiting for a cycle end is dropped (never replayed).
            pendingAction = nil
            if playingAction == waiting.row { playingAction = nil }
            audit(.manualNotStarted(waiting.row, reason ?? .unknown))
        }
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
            // Its end timer no longer owns the next transition: a deadline
            // it covered (a queued reaction's limit) is scheduled again.
            if surface != nil, !isShutDown { scheduleCueCheck(now: now()) }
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

    /// A hover begins or ends (capture or over-sprite change): a Run
    /// preview's movement clock is advanced to now without moving, so only
    /// time after the pointer has left moves the pet (no catch-up for the
    /// hovered time, the speed is unchanged).
    private func holdRunClockAtHoverChange() {
        guard var action = manualAction, action.direction != nil else { return }
        action.hold(now: now())
        manualAction = action
    }

    /// One Run step on the movement tick (only while a Run preview plays).
    private func stepManualAction(generation: UInt64) {
        guard manualTick != nil, var action = manualAction, action.generation == generation else { return }
        let date = now()
        guard date >= action.startedAt, actionSuppressionReason(includingHover: false) == nil,
              !statusIsHealth,
              let placed = placedHomeFrame, let visible = homeVisibleFrame,
              let range = FloatingPetManualAction.shiftRange(home: placed, visibleFrame: visible) else {
            let reason: PetActivityLogReason
            if activityLog == nil || date < action.startedAt {
                reason = .unknown
            } else if let suppression = actionSuppression(includingHover: false) {
                reason = suppression.reason
            } else if statusIsHealth {
                reason = .statusRow
            } else {
                reason = .placementChanged
            }
            endManualAction(reason: reason)
            activityChanged()
            return
        }
        if pointerOnPet {
            // A hovered pet pauses its run in place (the preview keeps
            // playing; the speed is unchanged and nothing is caught up).
            action.hold(now: date)
        } else {
            manualShift = action.step(now: date, shift: manualShift, range: range)
        }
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
    /// Oops or pointer cue end, a held model pose's start (to log it) or a
    /// model pose's end.
    fileprivate func nextCueDeadline(after date: Date) -> Date? {
        var deadlines = [rhythm.nextDeadline(after: date)].compactMap { $0 }
        for cue in [interactionCue, pointerCue].compactMap({ $0 }) {
            let end = cue.startedAt.addingTimeInterval(cue.duration)
            if end > date { deadlines.append(end) }
        }
        if let model = modelCue {
            if !model.announced, model.cue.startedAt > date { deadlines.append(model.cue.startedAt) }
            let end = model.cue.startedAt.addingTimeInterval(model.cue.duration)
            if end > date { deadlines.append(end) }
        }
        // Deferred user cues start at their natural boundary.
        for start in [pendingAction?.startsAt, pendingOopsAt, pendingPointerCue?.startsAt].compactMap({ $0 }) {
            deadlines.append(max(start, date))
        }
        return deadlines.min()
    }

    // MARK: Oops

    /// One click (a short press released at `pointer` on the sprite as
    /// shown, without moving). The fourth rapid click's Oops takes
    /// precedence over a double click.
    fileprivate func registerClick(
        pressedAt: Date, pressedAtLocation: CGPoint, clickCount: Int?, at pointer: CGPoint
    ) {
        guard !isShutDown, surface != nil else { return }
        let date = now()
        let interval = motion.doubleClickInterval()
        let outcome = clickCounter.click(at: date, pressedAt: pressedAt)
        let doubled = doubleClick.click(
            at: date, pressedAt: pressedAt, location: pressedAtLocation, interval: interval,
            systemClickCount: clickCount
        )
        if outcome == .reached {
            doubleClick.reset()
            // The Oops wins over a jump held back for these clicks.
            pendingPointerCue = nil
            startOops(at: date)
        } else if doubled {
            requestPointerCue(.jumping, at: pointer, date: date)
        } else if outcome == .ignored {
            // A hold (or a clock moving backwards) ends the sequence and any
            // jump held back for it.
            if pendingPointerCue?.row == .jumping { pendingPointerCue = nil }
        } else if var pending = pendingPointerCue, pending.row == .jumping {
            // The clicking continues: the held-back jump waits until it stops.
            pending.startsAt = heldJumpStart(after: date)
            pendingPointerCue = pending
        }
    }

    /// Why an Oops may not play now (nil: it may).
    private func oopsBlocker(at date: Date) -> PetActivityLogReason? {
        guard !isShutDown, isEnabled, surface != nil, !content.isOccluded else { return .hidden }
        if motion.reduceMotion() { return .reduceMotion }
        if pets.isBusy { return .busy }
        if statusIsHealth { return .statusRow }
        if manualAction != nil { return .actionPlaying }
        if drag?.moved == true { return .pointer }
        return supportsAction(.failed) ? nil : .unsupported
    }

    @discardableResult
    private func startOops(at date: Date) -> Bool {
        refreshStatus(at: date)
        if let reason = oopsBlocker(at: date) {
            pendingOopsAt = nil
            audit(.oopsNotStarted(reason))
            return false
        }
        // Never truncates the cue shown now: it starts at that cue's natural
        // boundary (a reaction's or pointer cue's end, decoration's cycle end).
        if let boundary = naturalBoundary(at: date) {
            guard boundary.date.timeIntervalSince(date) <= PetVisualRhythm.maxQueueResidence else {
                audit(.oopsNotStarted(.cyclePlaying))
                return false
            }
            yieldDecoration(at: date, reason: .interactionPlaying)
            if boundary.pointer { endPointerCueAtCycleBoundary(at: date) }
            pendingOopsAt = boundary.date
            scheduleCueCheck(now: date)
            return false
        }
        pendingOopsAt = nil
        interactionCue = PetVisualAcknowledgment(
            row: .failed, startedAt: date, duration: FloatingPetClickCounter.oopsDuration
        )
        audit(.oopsStarted)
        // Started at a natural boundary: only an ended pointer cue or a held
        // (not yet visible) pose can remain; queued reactions wait.
        stopPointerCue(reason: .interactionPlaying)
        dropModelCue(reason: .interactionPlaying)
        refreshActivity()
        updateRoaming()
        return true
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

    // MARK: Pointer cues (hover wave, double-click jump)

    /// Why a pointer cue of `row` may not play now (nil: it may). `starting`
    /// adds the start-only rule: a wave never replaces a playing pointer cue
    /// (a jump does).
    private func pointerCueBlocker(row: PetAnimationState, at date: Date, starting: Bool) -> PetActivityLogReason? {
        guard !isShutDown, isEnabled, surface != nil, !content.isOccluded else { return .hidden }
        if motion.reduceMotion() { return .reduceMotion }
        if pets.isBusy { return .busy }
        if statusIsHealth { return .statusRow }
        if manualAction != nil { return .actionPlaying }
        if drag?.moved == true { return .pointer }
        if interactionCue != nil { return .interactionPlaying }
        if starting, row == .waving, pointerCuePlaying(at: date) { return .interactionPlaying }
        return supportsAction(row) ? nil : .unsupported
    }

    /// Plays `row` (`.waving` for a hover arrival, `.jumping` for a double
    /// click) in place for `FloatingPetPointerCue.duration(for:)`, or drops
    /// it (never queued or replayed). Returns whether it started.
    @discardableResult
    fileprivate func startPointerCue(_ row: PetAnimationState, at date: Date) -> Bool {
        refreshStatus(at: date)
        // A refused cue is not logged (one per pass of the pointer would flood
        // the log; refused rapid clicks are already reported by the Oops).
        guard pointerCueBlocker(row: row, at: date, starting: true) == nil else { return false }
        // Never truncates the cue shown now. A greeting is dropped behind a
        // reaction, the Oops or a pointer cue (as before for a wave over a
        // pointer cue); a jump waits for its end; both wait for decoration
        // to finish its current sprite cycle.
        if let boundary = naturalBoundary(at: date) {
            guard row != .waving || boundary.decorative,
                  boundary.date.timeIntervalSince(date) <= PetVisualRhythm.maxQueueResidence else { return false }
            yieldDecoration(at: date, reason: .interactionPlaying)
            if boundary.pointer { endPointerCueAtCycleBoundary(at: date) }
            pendingPointerCue = PendingPointerCue(row: row, since: date, startsAt: boundary.date)
            scheduleCueCheck(now: date)
            return false
        }
        // Only an ended pointer cue can remain here.
        stopPointerCue(reason: .interactionPlaying)
        pointerCue = PetVisualAcknowledgment(
            row: row, startedAt: date, duration: FloatingPetPointerCue.duration(for: row)
        )
        audit(.pointerCueStarted(row))
        // Started at a natural boundary: queued Copilot reactions wait; only
        // a held (not yet visible) pose can remain and is dropped.
        dropModelCue(reason: .interactionPlaying)
        refreshActivity()
        updateRoaming()
        return pointerCue != nil
    }

    /// Ends a finished pointer cue (silently) or one that may no longer play;
    /// a held-back one is dropped (never replayed) on the same rules.
    fileprivate func checkPointerCue(now date: Date, allowed: Bool) {
        if let pending = pendingPointerCue,
           !allowed || pointerCueBlocker(row: pending.row, at: date, starting: false) != nil {
            pendingPointerCue = nil
        }
        guard let cue = pointerCue else { return }
        if !Self.pointerCueIsPlaying(cue, at: date) {
            // Over (or the clock moved before its start): retired silently.
            pointerCue = nil
            return
        }
        if !allowed {
            stopPointerCue(reason: .petChanged)
        } else if let reason = pointerCueBlocker(row: cue.row, at: date, starting: false) {
            stopPointerCue(reason: reason)
        }
    }

    /// A pointer cue is playing at `date` (an ended one not yet retired is not).
    fileprivate func pointerCuePlaying(at date: Date) -> Bool {
        pointerCue.map { Self.pointerCueIsPlaying($0, at: date) } ?? false
    }

    /// The one timing rule for pointer cues: playing from `startedAt` up to,
    /// not including, the end `Date` (`startedAt + duration`, the very value
    /// the one-shot check is scheduled for). Comparing `Date`s rather than
    /// the elapsed interval (which can come out a rounding step short of the
    /// duration at the end date) means the check at the end always retires
    /// it. A clock before the start counts as not playing (retired, never
    /// replayed).
    fileprivate static func pointerCueIsPlaying(_ cue: PetVisualAcknowledgment, at date: Date) -> Bool {
        date >= cue.startedAt && date < cue.startedAt.addingTimeInterval(cue.duration)
    }

    /// Retires a pointer cue whose time is over even if its one-shot check
    /// has not run (or ran early): state, drawing and deadline follow at once.
    /// Returns whether it retired one.
    @discardableResult
    fileprivate func retireEndedPointerCue(at date: Date) -> Bool {
        guard let cue = pointerCue, !Self.pointerCueIsPlaying(cue, at: date) else { return false }
        pointerCue = nil
        restoreCurrentActivity(at: date)
        publishCue()
        scheduleCueCheck(now: date)
        return true
    }

    /// After a mouse-driven cue or movement ends (a wave or jump retired on
    /// the probe, a run after the pointer stopping), the pet shows the
    /// activity that is valid *now*: the factual presentation is read again
    /// (never the one cached when the interaction began), so ongoing
    /// Copilot work, review or plan/test returns at once, while one that
    /// ended or was superseded meanwhile is not revived.
    private func restoreCurrentActivity(at date: Date) {
        guard surface != nil, !isShutDown else { return }
        refreshStatus(at: date)
        applyDisplayedState()
    }

    /// A held-back jump that could not start within this long after its time
    /// (sleep, a stalled probe) is dropped, seconds.
    static let jumpLateness: TimeInterval = 0.5

    /// Asks for the user's wave or jump with the pointer at `pointer`
    /// (subject to `startPointerCue`'s rules; refused: dropped, never
    /// replayed).
    /// - Wave: starts at once on a genuine arrival, even where the Waving row
    ///   is transparent under the pointer; the row change then releases the
    ///   capture at once (`releaseCaptureOffShownRow`), so no transparent
    ///   pixel takes a click. It never replaces a held-back jump.
    /// - Jump: starts at once when the pointer's pixel is opaque in the
    ///   Jumping row. Otherwise (a mask edge: jumping would make the clicked
    ///   pixel transparent, so further clicks of the burst would reach the app
    ///   behind) it is held back while the 4-click Oops could still be
    ///   reached: until `heldJumpStart` after the last click (the Oops
    ///   window, 2 s, or the double-click interval when longer or during the
    ///   Oops cooldown). The Oops, a genuine exit, a hold, a drag, a press
    ///   off the sprite, a missed mouse-up, hiding or any blocker drops it.
    fileprivate func requestPointerCue(_ row: PetAnimationState, at pointer: CGPoint, date: Date) {
        if row == .waving {
            guard pendingPointerCue == nil else { return }
            startPointerCue(.waving, at: date)
            return
        }
        pendingPointerCue = nil
        if let frame = surfaceFrame, hitsSprite(pointer, in: frame, row: row) {
            startPointerCue(row, at: date)
            return
        }
        refreshStatus(at: date)
        // Blocked now: dropped, not held back.
        guard pointerCueBlocker(row: row, at: date, starting: true) == nil else { return }
        pendingPointerCue = PendingPointerCue(row: row, since: date, startsAt: heldJumpStart(after: date))
    }

    /// When a jump held back at a mask edge may start, for a last click
    /// released at `release`: once no Oops can be reached any more by further
    /// clicks (the Oops window after that click, unless the Oops is cooling
    /// down) and at least the double-click interval after it.
    private func heldJumpStart(after release: Date) -> Date {
        var wait = FloatingPetDoubleClick.validInterval(motion.doubleClickInterval())
        if !clickCounter.isCoolingDown(at: release) { wait = max(wait, FloatingPetClickCounter.window) }
        return release.addingTimeInterval(wait)
    }

    /// Drops a held-back jump that can no longer start (clock before its
    /// request, an actual pickup, or more than `jumpLateness` past its time,
    /// e.g. after a stalled probe), without starting anything. A valid one,
    /// due or not, is kept.
    fileprivate func dropStalePendingPointerCue(at date: Date) {
        guard let pending = pendingPointerCue else { return }
        let age = date.timeIntervalSince(pending.since)
        let late = date.timeIntervalSince(pending.startsAt)
        if !age.isFinite || age < 0 || drag?.moved == true || !late.isFinite || late > Self.jumpLateness {
            pendingPointerCue = nil
        }
    }

    /// Starts or drops a held-back jump (on the pointer probe's tick).
    fileprivate func checkPendingPointerCue(at date: Date) {
        guard let pending = pendingPointerCue else { return }
        let age = date.timeIntervalSince(pending.since)
        guard age.isFinite, age >= 0, drag?.moved != true else {
            pendingPointerCue = nil
            return
        }
        // A press on the pet in progress may continue the clicking.
        guard drag == nil, date >= pending.startsAt else { return }
        pendingPointerCue = nil
        // Late (sleep, a stalled probe): dropped, never replayed.
        guard date.timeIntervalSince(pending.startsAt) <= Self.jumpLateness else { return }
        startPointerCue(pending.row, at: date)
    }

    /// Cuts the pointer cue for good (never resumed); logged only while it played.
    fileprivate func stopPointerCue(reason: PetActivityLogReason) {
        guard let cue = pointerCue else { return }
        pointerCue = nil
        if Self.pointerCueIsPlaying(cue, at: now()) { audit(.pointerCueStopped(cue.row, reason)) }
    }

    // MARK: Following the mouse pointer

    /// Following may run now, before the probe checks the pointer location.
    fileprivate func mayFollow(at date: Date) -> Bool {
        guard followsCursor, !isShutDown, isEnabled, surface != nil, content.sheet != nil,
              !content.isOccluded, drag == nil, !capturesPointer, petPressedButtons == 0,
              !motion.reduceMotion(), !pets.isBusy,
              !statusIsHealth,
              manualAction == nil, interactionCue == nil, !pointerCuePlaying(at: date), modelCue == nil,
              rhythm.acknowledgment?.state(at: date) == nil,
              let placed = placedHomeFrame, let visible = homeVisibleFrame,
              FloatingPetManualAction.shiftRange(home: placed, visibleFrame: visible) != nil else { return false }
        return true
    }

    /// One following sample on the pointer probe's tick (the pointer it read).
    fileprivate func stepFollow(pointer: CGPoint, onShownRow: Bool, at date: Date) {
        guard followsCursor else { return }
        guard !onShownRow, mayFollow(at: date),
              let placed = placedHomeFrame, let visible = homeVisibleFrame,
              let display = homeDisplayFrame, FloatingPetPlacement.contains(display, pointer),
              let frame = surfaceFrame else {
            // Paused (or the pointer is on another display): forget the
            // baseline, so only fresh movement resumes it.
            pauseFollow()
            return
        }
        let wasChasing = follow.chasing
        let wasMoving = follow.locomotion != nil
        let next = follow.step(pointer: pointer, frame: frame, visibleFrame: visible, now: date)
        if follow.chasing, !wasChasing {
            // One movement owner: stand where the pet is (any wandering
            // offset joins the transient shift; no jump) and pause wandering.
            stopRoaming(reason: nil)
            holdCurrentPosition(placed: placed, visible: visible, reason: .following)
            updateRoaming()
        }
        if let next {
            manualShift = next.minX - placed.minX
            manualShiftY = next.minY - placed.minY
            homeFrame = shiftedHomeFrame()
            if rhythm.ambient != nil {
                // An actual run step ends ambient life (no resume) at the end
                // of its current sprite cycle; the run speed is unchanged.
                rhythm.endAmbientAtCycleBoundary(now: date, reason: .following)
                recordRhythmReports()
                publishCue()
                scheduleCueCheck(now: date)
            }
            applyFrame(displayedFrame())
        }
        if wasMoving, follow.locomotion == nil {
            // The run after the pointer ended: show the activity valid now.
            restoreCurrentActivity(at: date)
        } else if next != nil || wasMoving {
            applyDisplayedState()
        }
        // The run ended (arrived or held at an edge): wandering may resume
        // from a fresh rest where the pet stands.
        if wasChasing, !follow.chasing { updateRoaming() }
    }

    /// Stops any run and forgets the baseline; the pet stays where it is.
    fileprivate func pauseFollow() {
        guard follow.isActive else { return }
        let wasChasing = follow.chasing
        let wasMoving = follow.locomotion != nil
        follow.reset()
        guard surface != nil else { return }
        if wasMoving { restoreCurrentActivity(at: now()) }
        if wasChasing { updateRoaming() }
    }

    /// Keeps the pet exactly where it stands: its current offset from the
    /// placement (any wandering offset included, clamped to the display)
    /// becomes the transient shift and roaming restarts from a fresh rest
    /// there (an unfinished walk is logged as abandoned for `reason`).
    /// Callers stop the roaming tick first.
    fileprivate func holdCurrentPosition(placed: CGRect, visible: CGRect, reason: PetActivityLogReason) {
        if let range = FloatingPetManualAction.shiftRange(home: placed, visibleFrame: visible) {
            let current = (surfaceFrame ?? placed).minX - placed.minX
            manualShift = current.isFinite ? min(max(current, range.lowerBound), range.upperBound) : 0
        }
        manualShiftY = currentVerticalShift(placed: placed, visible: visible)
        resetRoam(reason: reason)
        homeFrame = shiftedHomeFrame()
        applyFrame(displayedFrame())
    }

    // MARK: Local-model poses (PetModelAnimationSink)

    /// Plays a validated, fresh model animation after any event cue that is
    /// showing, or drops it (logged on the desktop surface). Never over an
    /// Actions preview, an Oops, a pointer cue, hover/drag, a health row,
    /// Reduce Motion, occlusion or a busy import; never when it would start later than the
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
        refreshStatus(at: date)
        if let reason = modelCueBlocker(row: row) {
            audit(.modelAnimationSkipped(animation, reason), tokens: request.liveTokens)
            return false
        }
        // Decoration never replaces a playing pose midway nor delays a
        // queued Copilot reaction.
        if let current = modelCue, current.cue.state(at: date) != nil {
            audit(.modelAnimationSkipped(animation, .cyclePlaying), tokens: request.liveTokens)
            return false
        }
        if rhythm.pending != nil {
            audit(.modelAnimationSkipped(animation, .reactionPlaying), tokens: request.liveTokens)
            return false
        }
        var start = date
        if let event = rhythm.acknowledgment, event.state(at: date) != nil {
            start = event.startedAt.addingTimeInterval(event.duration)
        } else if let boundary = rhythm.ambientCycleBoundary(at: date), boundary > date {
            // A resting life finishes its current sprite cycle first.
            start = boundary
        }
        // The surface's one decorative gate: never sooner than the selected
        // spacing after its latest actual decorative start (resting life,
        // gesture, pose or accent).
        start = rhythm.earliestDecorativeStart(after: start, spacing: activity.decorativeSpacing())
        let age = start.timeIntervalSince(request.detectedAt)
        guard age >= 0, age <= request.freshness else {
            audit(.modelAnimationSkipped(animation, .reactionPlaying), tokens: request.liveTokens)
            return false
        }
        // Only a held (not yet visible) pose can be replaced.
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
        // Ambient yields to the pose at its current cycle end (a paused one,
        // not visible, is dropped); wandering waits.
        rhythm.endAmbientAtCycleBoundary(now: date, reason: .reactionPlaying)
        recordRhythmReports()
        refreshActivity()
        updateRoaming()
        // A pose that started now (and is still this one) starts its paired
        // accent; a held one does when it starts (`checkModelCue`).
        if !held, modelCue != nil { rhythm.noteDecorativeStart(at: start) }
        if !held, let pairing, modelCue?.pairing === pairing { pairing.started(at: start) }
        return modelCue != nil
    }

    /// The desktop pet's decorative gate (`PetModelAnimationSink`); a hidden
    /// pet shows nothing, so it never refuses then.
    func allowsDecorativeStart(at date: Date) -> Bool {
        guard surface != nil, !isShutDown else { return true }
        return rhythm.allowsDecorativeStart(at: date, spacing: activity.decorativeSpacing())
    }

    /// A standalone local-model accent started showing (it is drawn on the
    /// desktop pet too).
    func noteDecorativeStart(at date: Date) {
        guard surface != nil, !isShutDown else { return }
        rhythm.noteDecorativeStart(at: date)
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
        if pointerOnPet { return .pointer }
        if statusIsHealth { return .statusRow }
        // Secondary: a local-model pose never replaces ongoing Copilot activity.
        if statusIsActivity { return .copilotActive }
        if manualAction != nil { return .actionPlaying }
        if interactionCue != nil || pointerCuePlaying(at: now()) { return .interactionPlaying }
        return supportsAction(row) ? nil : .unsupported
    }

    /// Ends a finished pose (silently), logs a held one when it starts, and
    /// drops one that may no longer play.
    fileprivate func checkModelCue(now date: Date, allowed: Bool) {
        guard var model = modelCue else { return }
        if date >= model.cue.startedAt.addingTimeInterval(model.cue.duration) {
            modelCue = nil
            recordRenderedStart(of: model, at: date)
            if let reason = model.endReason {
                // It gave way at a cycle end.
                audit(.modelAnimationEnded(model.animation, reason), tokens: model.liveTokens)
            }
            model.pairing?.ended(reason: model.endReason)
            return
        }
        if !allowed {
            dropModelCue(reason: .petChanged)
            return
        }
        if let reason = modelCueBlocker(row: model.cue.row) {
            // Ordinary reasons — valid Copilot activity beginning, or a plain
            // hover — are not safety: a playing pose finishes its current
            // sprite cycle and yields there (then the activity row shows at
            // once); a held, unseen one is dropped. Safety reasons cut.
            let ordinary = reason == .copilotActive || (reason == .pointer && drag == nil)
            if ordinary, model.cue.state(at: date) != nil {
                endModelCueAtCycleBoundary(at: date, reason: reason)
            } else {
                dropModelCue(reason: reason)
            }
            return
        }
        if !model.announced, date >= model.cue.startedAt {
            model.announced = true
            modelCue = model
            rhythm.noteDecorativeStart(at: model.cue.startedAt)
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
            if let reason = model.endReason {
                audit(.modelAnimationEnded(model.animation, reason), tokens: model.liveTokens)
            }
            model.pairing?.ended(reason: model.endReason)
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
        rhythm.noteDecorativeStart(at: model.cue.startedAt)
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
        guard interactionCue == nil, !pointerCuePlaying(at: date), modelCue == nil, manualAction == nil else { return nil }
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
              rhythm.startAmbientLife(
                  now: start, gesture: gesture, minimumDecorativeSpacing: activity.decorativeSpacing(),
                  random: { self.motion.random($0) }
              ) else { return }
        noteGestureStarted(gesture, at: start)
        recordRhythmReports()
        publishCue()
        scheduleCueCheck(now: start)
    }
}
