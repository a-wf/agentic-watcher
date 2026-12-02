import Foundation

// Pet activity log: one in-memory, chronological history (shown under the
// Pets page's "Actions") of what the pet observed and did:
//
// - observed: the anonymous live Copilot categories the collector already
//   publishes (`PetLiveEvent`; see `PetLiveEvents.swift`), each once, in
//   collector order, from the first snapshot the app reads. Nothing is
//   backfilled or replayed; history read at launch never produces one.
// - interpreted: what a surface's existing rules made of them (the header
//   and desktop reaction rhythm, `PetVisualRhythm`; the optional local-model
//   accent, `PetExpressionController`).
// - applied: a cue, accent, walk or Actions move actually set on that
//   surface's pet state. The log never claims what pixels were drawn.
// - suppressed: a known reason it was not applied, held or was cut short.
// - not sampled: live events the collector's short windows (16 starts/
//   openings and 64 completions, 60 s) dropped before the app read them
//   are counted, never invented.
//
// Spontaneous resting life, gestures and walks, the user's Actions presses,
// rapid clicks on the desktop pet (Oops) and the pet's replies to the user's
// mouse (hover wave, double-click jump) are logged as such (separate
// origins), never as Copilot activity. Following the mouse pointer is not logged per run (it
// would flood the log); only what it interrupts is, with its reason. No
// pointer location is ever logged. A sub-agent start's anonymous agent-type
// category (review, plan/test, other/unknown; `PetAgentRole.swift`) is logged with
// its observation, never an agent name. Entries carry only fixed enum
// payloads (categories, agent-type categories, animation rows, expressions,
// model animations, reasons, a rounded duration or a count): no prompt,
// model text, session, agent, name, path, project, time of record or
// identifier. Memory only: nothing is stored or sent automatically (the
// user may export it by hand, `PetActivityLogExport.swift`), and it is gone
// when the app quits.
//
// Ongoing Copilot activity poses (Work, Review, Plan/Test, Input requested)
// are logged per surface when they are actually set as the animation shown,
// interrupted by another animation, shown again, replaced by another pose,
// ended (with why: a native idle, unconfirmed evidence, nothing current, a
// status row) or no longer shown because the pet was hidden
// (`PetPresentationTracker`): transitions only, never per frame.
//
// Bounds: at most `capacity` entries, oldest dropped first (FIFO). Order is
// the log's own sequence number (assigned on record, never reused, never
// reset by `removeAllEntries`), so wall-clock changes cannot reorder it.
// Links point only from a later entry to retained observation entries of
// the same live events (by the collector's anonymous in-run token, which is
// never shown); a source that was cleared or dropped is counted as unlinked,
// never guessed. When FIFO eviction drops an observation, every retained
// link to it (including on the entry whose append caused the eviction) is
// turned into an unlinked count in the same append. Clearing keeps the live-event cursor, so cleared events
// are never logged again.

/// Where a log entry came from.
public enum PetActivityLogOrigin: String, Sendable, CaseIterable {
    /// Observed Copilot activity and what the pet did about it.
    case copilot
    /// Spontaneous resting animation (means nothing happened).
    case resting
    /// Spontaneous desktop walk (wandering).
    case walk
    /// The user's Actions press.
    case manual
    /// Spontaneous short gesture (means nothing happened; never a completion).
    case gesture
    /// The user's clicks on the desktop pet (never an error).
    case interaction
    /// The user's mouse on the desktop pet: its hover wave and double-click jump.
    case pointer

    public var label: String {
        switch self {
        case .copilot: return "Copilot"
        case .resting: return "Resting"
        case .walk: return "Walk"
        case .manual: return "Manual"
        case .gesture: return "Gesture"
        case .interaction: return "Clicks"
        case .pointer: return "Mouse"
        }
    }
}

/// Lifecycle stage of a log entry.
public enum PetActivityLogStage: String, Sendable, CaseIterable {
    case observed
    case interpreted
    /// Held for later (it may still be dropped).
    case deferred
    /// Set on a surface's pet state (not a claim about drawn pixels).
    case applied
    /// A cue, walk or move that ran its full course.
    case ended
    case suppressed
    /// Not observed (e.g. dropped before the app read it).
    case notSampled

    public var label: String {
        switch self {
        case .observed: return "Observed"
        case .interpreted: return "Interpreted"
        case .deferred: return "Waiting"
        case .applied: return "Applied"
        case .ended: return "Ended"
        case .suppressed: return "Suppressed"
        case .notSampled: return "Not sampled"
        }
    }
}

/// The surface a log entry concerns.
public enum PetActivityLogSurface: String, Sendable, CaseIterable {
    /// The collector (observation, not a pet surface).
    case watcher
    /// The header pet in the menu-bar panel.
    case header
    /// The floating desktop pet.
    case desktop
    /// The shared local-model accent state (header and desktop pet).
    case shared

    public var label: String {
        switch self {
        case .watcher: return "Watcher"
        case .header: return "Header pet"
        case .desktop: return "Desktop pet"
        case .shared: return "Header and desktop accent"
        }
    }
}

/// Known reasons, from the existing rules only; `unknown` when not proven.
public enum PetActivityLogReason: String, Sendable, CaseIterable {
    case cooldown
    case replaced
    case expired
    case stale
    case cannotAnimate
    case notPresentable
    case statusRow
    case watcherNotCaughtUp
    case completionReactionsOff
    case reactionPlaying
    case actionPlaying
    case pointer
    case hidden
    case placementChanged
    case settingChanged
    case reduceMotion
    case busy
    case copilotActive
    case walking
    case modelUnavailable
    case unsupported
    case petChanged
    case discontinuity
    case waveReserved
    case interactionPlaying
    case following
    /// The finite reaction queue already held its maximum (50 waiting).
    case queueFull
    /// A start of ongoing activity: shown as the looping activity pose for
    /// as long as it is valid, not as a finite reaction.
    case continuousActivity
    /// Another finite animation was playing; ordinary arbitration never
    /// cuts one midway.
    case cyclePlaying
    /// A native idle was reported for the sessions that were working.
    case copilotIdle
    /// No new work evidence within the evidence window (never idle).
    case evidenceStale
    /// The Copilot activity is no longer current (ended, closed, only
    /// opened, or nothing recent).
    case copilotEnded
    /// A Copilot reaction was waiting: it goes before mouse and manual
    /// animations (a mouse animation playing ends at its current cycle end;
    /// waiting ones keep waiting behind it).
    case copilotPriority
    /// All 50 waiting places were taken and a newer Copilot reaction needed
    /// one: the most recently requested waiting mouse or Actions animation
    /// gave its place up.
    case displacedByCopilot
    /// The pointer genuinely left the pet (or pressed elsewhere) before a
    /// waiting wave or jump for it could play.
    case pointerLeft
    case unknown

    public var text: String {
        switch self {
        case .cooldown: return "Too soon after the previous one."
        case .replaced: return "A newer event took its place."
        case .expired: return "It waited too long."
        case .stale: return "It was already too old when this surface saw it."
        case .cannotAnimate:
            return "The pet could not animate here then (hidden or just appearing, covered, pointer on it, walking, loading, Reduce Motion or an Actions move)."
        case .notPresentable:
            return "No pet was on screen, it was being dragged, or a starting, stale or paused status was showing."
        case .statusRow: return "A starting, stale or paused status took precedence."
        case .watcherNotCaughtUp: return "The watcher was paused, catching up or had no data."
        case .completionReactionsOff: return "Reactions to finished sub-agents are off."
        case .reactionPlaying: return "An activity reaction was playing."
        case .actionPlaying: return "An Actions move was playing."
        case .pointer: return "The pointer was on the pet or it was dragged."
        case .hidden: return "The pet was hidden, covered or closed."
        case .placementChanged: return "Its display, size or position changed."
        case .settingChanged: return "A pet setting changed."
        case .reduceMotion: return "Reduce Motion is on."
        case .busy: return "A pet was loading."
        case .copilotActive: return "Copilot activity was showing; decoration (wandering, local-model poses) never replaces it."
        case .walking: return "The pet was walking."
        case .modelUnavailable: return "The chosen local model was not available."
        case .unsupported: return "This pet has no such move."
        case .petChanged: return "The selected pet or its image changed."
        case .discontinuity: return "A gap between checks or a clock change restarted the resting wait."
        case .waveReserved:
            return "No reaction for a session opening: waving is only an occasional spontaneous gesture, never a reply to an event or a request for your attention."
        case .interactionPlaying: return "A reaction to your clicks or pointer was playing."
        case .following: return "The pet was following your mouse pointer."
        case .queueFull:
            return "50 reactions were already waiting; newer ones are not added. A full queue does not mean all 50 play within their 60 s limit."
        case .continuousActivity:
            return "Ongoing activity is shown as its looping pose (Work, Review or Plan/Test) while new activity keeps confirming it (within the evidence window), not as a queued reaction."
        case .cyclePlaying: return "Another animation was playing; it is never cut midway."
        case .copilotIdle:
            return "The native observer reported idle for the sessions that were working (idle is not success)."
        case .evidenceStale:
            return "No new Copilot turn or tool start within the evidence window. No idle was reported, so this is not idle or finished; the pet rests until new activity arrives."
        case .copilotEnded:
            return "The Copilot activity is no longer current (it ended, its session closed or only opened, or nothing is recent)."
        case .copilotPriority:
            return "A Copilot reaction was waiting. Copilot reactions go first: a mouse animation playing ends at the end of its current cycle; your waiting mouse and Actions animations keep waiting and play after the reactions (each at most 60 s)."
        case .pointerLeft:
            return "Your pointer left the pet (or pressed somewhere else) before this wave or jump could play, so it no longer applies."
        case .displacedByCopilot:
            return "All 50 waiting places were taken when a newer Copilot reaction arrived. Copilot reactions keep all 50 places, so this most recently requested waiting animation gave its place up."
        case .unknown: return "Reason not recorded."
        }
    }
}

/// What the local model returned (validated; never its text).
public enum PetActivityLogModelAnswer: Sendable, Equatable {
    /// A valid, allowed accent other than `none`.
    case accent(PetExpression)
    /// A valid `none` answer.
    case noAccent
    /// Failure, timeout, unavailable engine or output that did not validate
    /// (indistinguishable to the app, so never told apart).
    case noValidAnswer
    /// A valid answer with an allowed animation (and an accent, possibly none).
    case animation(PetModelAnimation, expression: PetExpression)
}

/// One log event: fixed, finite payloads only.
public enum PetActivityLogEvent: Sendable, Equatable {
    // Watcher
    case observed(PetExpressionEvent)
    /// A live sub-agent start with its anonymous agent-type category.
    case observedSubagent(PetAgentRole)
    /// Live events the collector's window dropped before the app read it.
    case observationGap(omitted: Int)
    /// A live slice too large to check: nothing from it reacted (count unknown).
    case observationUnchecked(PetObservationNoticeKind)
    /// Such notices that expired or were dropped before the app read them
    /// (exact, uncapped: notices are numbered consecutively; `Int.max`
    /// means at least that many).
    case noticesNotSeen(omitted: Int)
    // Activity reaction (header or desktop rhythm)
    case reactionNotUsed(PetActivityLogReason)
    case reactionChosen(PetExpressionEvent, considered: Int)
    case reactionHeld
    /// Joined the finite reaction queue at `position` (1 = next).
    case reactionQueued(PetExpressionEvent, position: Int)
    case reactionStarted(PetAnimationState, seconds: Int = Int(PetReactionDuration.standard))
    case reactionSkipped(PetActivityLogReason)
    case reactionStopped(PetActivityLogReason)
    // Resting life (header or desktop)
    case restingStarted(seconds: Int)
    case restingPaused
    case restingStopped(PetActivityLogReason)
    // Wandering (desktop)
    case walkStarted
    case walkFinished
    case walkPaused(PetActivityLogReason)
    case walkResumed
    case walkStopped(PetActivityLogReason)
    // Actions (desktop)
    case manualStarted(PetAnimationState)
    case manualFinished(PetAnimationState)
    case manualStopped(PetAnimationState, PetActivityLogReason)
    case manualNotStarted(PetAnimationState, PetActivityLogReason)
    // Spontaneous gesture (header or desktop)
    case gestureStarted(PetAnimationState)
    // Clicks on the desktop pet
    case oopsStarted
    case oopsNotStarted(PetActivityLogReason)
    case oopsStopped(PetActivityLogReason)
    // The user's mouse on the desktop pet: a hover wave (row `waving`) or a
    // double-click jump (row `jumping`). One that cannot play is not logged
    // (one entry per pass of the pointer would flood the log, and the Oops
    // already reports refused rapid clicks).
    case pointerCueStarted(PetAnimationState)
    case pointerCueStopped(PetAnimationState, PetActivityLogReason)
    /// A wave or jump that was waiting (behind Copilot reactions or a cycle
    /// end) did not start: expired after 60 s, displaced, replaced or no
    /// room among the 50 waiting places. Refusals at request time are
    /// still not logged (one per pass of the pointer would flood the log).
    case pointerCueNotStarted(PetAnimationState, PetActivityLogReason)
    // Local-model animation (desktop)
    case modelAnimationHeld(PetModelAnimation)
    case modelAnimationStarted(PetModelAnimation)
    case modelAnimationSkipped(PetModelAnimation, PetActivityLogReason)
    /// A playing pose ended early, at the end of a sprite cycle.
    case modelAnimationEnded(PetModelAnimation, PetActivityLogReason)
    // Local-model accent (shared)
    case accentRequested(PetExpressionEvent)
    case accentAnswered(PetActivityLogModelAnswer)
    case accentShown(PetExpression)
    case accentSkipped(PetActivityLogReason)
    case accentCancelled(PetActivityLogReason)
    case accentRemoved(PetActivityLogReason)
    // Ongoing Copilot activity pose actually set on a surface (header or
    // desktop; `PetPresentationTracker`): transitions only, never per frame.
    /// The looping pose became the animation shown (with its source).
    case poseShown(PetAnimationState, PetActivityProvenance)
    /// Another animation took its place while the activity stayed valid.
    case poseInterrupted(PetAnimationState, by: PetShownProvenance)
    /// Shown again after an interruption (the activity was still valid).
    case poseResumed(PetAnimationState)
    /// The leading ongoing activity changed its pose while shown.
    case poseReplaced(PetAnimationState, by: PetAnimationState)
    /// The pose is no longer shown: the activity ended, became
    /// unconfirmed, a status row took over or the surface was hidden.
    case poseEnded(PetAnimationState, PetActivityLogReason)

    public var origin: PetActivityLogOrigin {
        switch self {
        case .restingStarted, .restingPaused, .restingStopped: return .resting
        case .walkStarted, .walkFinished, .walkPaused, .walkResumed, .walkStopped: return .walk
        case .manualStarted, .manualFinished, .manualStopped, .manualNotStarted: return .manual
        case .gestureStarted: return .gesture
        case .oopsStarted, .oopsNotStarted, .oopsStopped: return .interaction
        case .pointerCueStarted, .pointerCueStopped, .pointerCueNotStarted: return .pointer
        default: return .copilot
        }
    }

    public var stage: PetActivityLogStage {
        switch self {
        case .observed, .observedSubagent: return .observed
        case .observationGap, .observationUnchecked, .noticesNotSeen: return .notSampled
        case .reactionNotUsed, .reactionSkipped, .reactionStopped, .restingStopped,
             .walkPaused, .walkStopped, .manualStopped, .manualNotStarted,
             .accentSkipped, .accentCancelled, .accentRemoved,
             .oopsNotStarted, .oopsStopped, .modelAnimationSkipped, .modelAnimationEnded,
             .pointerCueStopped, .pointerCueNotStarted:
            return .suppressed
        case .reactionChosen, .accentRequested, .accentAnswered: return .interpreted
        case .reactionHeld, .reactionQueued, .modelAnimationHeld: return .deferred
        case .poseInterrupted: return .suppressed
        case .poseEnded(_, let reason):
            switch reason {
            case .hidden, .statusRow, .cannotAnimate, .notPresentable: return .suppressed
            default: return .ended
            }
        case .poseShown, .poseResumed, .poseReplaced: return .applied
        case .reactionStarted, .restingStarted, .restingPaused, .walkStarted, .walkResumed,
             .manualStarted, .accentShown, .gestureStarted, .oopsStarted, .modelAnimationStarted,
             .pointerCueStarted:
            return .applied
        case .walkFinished, .manualFinished: return .ended
        }
    }

    /// Short fixed title.
    public var title: String {
        switch self {
        case .observed(let kind): return "Copilot: \(Self.label(kind))"
        case .observedSubagent(let role):
            return "Copilot: \(Self.label(.subagentActive)) (agent type: \(role.label))"
        case .observationGap(let count):
            return count == 1 ? "1 live event not seen" : "\(count) live events not seen"
        case .observationUnchecked(.completionsUnchecked): return "Sub-agent completions not checked (count unknown)"
        case .observationUnchecked(.startsUnchecked): return "Copilot starts not checked (count unknown)"
        case .noticesNotSeen(let count):
            if count == Int.max { return "\(count) or more unchecked-read notices not seen" }
            return count == 1 ? "1 unchecked-read notice not seen" : "\(count) unchecked-read notices not seen"
        case .reactionNotUsed: return "Not used for a reaction"
        case .reactionChosen(let kind, _): return "Reaction picked for “\(Self.label(kind))”"
        case .reactionHeld: return "Reaction waiting"
        case .reactionQueued(let kind, let position):
            return "Reaction queued for “\(Self.label(kind))” (position \(position))"
        case .reactionStarted(.waiting, _): return "Reaction set: Waiting posture (not a wait)"
        case .reactionStarted(let row, _): return "Reaction set: \(row.displayName)"
        case .reactionSkipped: return "No reaction"
        case .reactionStopped: return "Reaction cut short"
        case .restingStarted(let seconds): return "Resting animation set (about \(seconds) s)"
        case .restingPaused: return "Resting animation paused"
        case .restingStopped: return "Resting animation cleared"
        case .walkStarted: return "Walk started"
        case .walkFinished: return "Walk finished"
        case .walkPaused: return "Walk paused"
        case .walkResumed: return "Walk resumed"
        case .walkStopped: return "Walk abandoned"
        case .manualStarted(let row): return "Action \(row.displayName) started"
        case .manualFinished(let row): return "Action \(row.displayName) finished"
        case .manualStopped(let row, _): return "Action \(row.displayName) ended early"
        case .manualNotStarted(let row, _): return "Action \(row.displayName) not started"
        case .gestureStarted(let row): return "Spontaneous gesture set: \(row.displayName)"
        case .oopsStarted: return "Oops set (rapid clicks on the pet)"
        case .oopsNotStarted: return "No Oops for the clicks"
        case .oopsStopped: return "Oops cut short"
        case .pointerCueStarted(.waving): return "Wave set (your pointer on the pet)"
        case .pointerCueStarted(let row): return "\(Self.pointerCueName(row)) set (double-click on the pet)"
        case .pointerCueStopped(let row, _): return "\(Self.pointerCueName(row)) cut short"
        case .pointerCueNotStarted(let row, _): return "Waiting \(Self.pointerCueName(row).lowercased()) not started"
        case .modelAnimationHeld(let animation): return "Local-model pose “\(animation.rawValue)” waiting"
        case .modelAnimationStarted(let animation): return "Local-model pose set: \(animation.rawValue)"
        case .modelAnimationSkipped(let animation, _): return "Local-model pose “\(animation.rawValue)” not shown"
        case .modelAnimationEnded(let animation, _):
            return "Local-model pose “\(animation.rawValue)” ended early at a cycle end"
        case .accentRequested(let kind): return "Local model asked about “\(Self.label(kind))”"
        case .accentAnswered(.accent(let expression)): return "Local model chose “\(expression.rawValue)”"
        case .accentAnswered(.noAccent): return "Local model chose no accent"
        case .accentAnswered(.noValidAnswer): return "No valid local-model answer"
        case .accentAnswered(.animation(let animation, let expression)):
            return expression == .none
                ? "Local model chose the “\(animation.rawValue)” pose"
                : "Local model chose “\(expression.rawValue)” and the “\(animation.rawValue)” pose"
        case .accentShown(let expression): return "Accent set: \(expression.rawValue)"
        case .accentSkipped: return "No accent"
        case .accentCancelled: return "Local-model request cancelled"
        case .accentRemoved: return "Accent cleared early"
        case .poseShown(let row, let source):
            return "Copilot pose shown: \(Self.poseName(row)) (\(source.label))"
        case .poseInterrupted(let row, let by):
            return "Copilot pose \(Self.poseName(row)) interrupted by \(by.label)"
        case .poseResumed(let row): return "Copilot pose \(Self.poseName(row)) shown again"
        case .poseReplaced(let row, let next):
            return "Copilot pose changed: \(Self.poseName(row)) → \(Self.poseName(next))"
        case .poseEnded(let row, .hidden): return "Copilot pose \(Self.poseName(row)) no longer shown (pet hidden)"
        case .poseEnded(let row, _): return "Copilot pose \(Self.poseName(row)) ended"
        }
    }

    /// One fixed sentence (state set, not pixels drawn).
    public var detail: String {
        switch self {
        case .observed: return "Anonymous live category from the watcher (no session, name or text)."
        case .observedSubagent(.other):
            return "Anonymous live category; its agent type is not on the exact local list or not linked (no name is kept)."
        case .observedSubagent:
            return "Anonymous live category; agent type from an exact local list of names (no name is kept). It says nothing about how long the helper works."
        case .observationGap:
            return "The watcher's short event window dropped them before the app read it; they are not listed."
        case .observationUnchecked(.completionsUnchecked):
            return "One read of a session log held more completion records than the watcher checks at once. To keep exact duplicate detection none of them reacted; how many were new is unknown."
        case .observationUnchecked(.startsUnchecked):
            return "One read of a session log held more start records than the watcher checks at once, so no start reaction came from it; ongoing activity is still shown. How many is unknown."
        case .noticesNotSeen:
            return "Notices of reads too large to check expired or were dropped before the app read them. Each stood for one read whose completions or starts did not react; which kind, and how many records, is unknown."
        case .reactionNotUsed(let reason), .reactionSkipped(let reason), .reactionStopped(let reason),
             .restingStopped(let reason), .walkPaused(let reason), .walkStopped(let reason),
             .manualStopped(_, let reason), .manualNotStarted(_, let reason),
             .accentSkipped(let reason), .accentRemoved(let reason),
             .oopsNotStarted(let reason), .oopsStopped(let reason), .modelAnimationSkipped(_, let reason),
             .modelAnimationEnded(_, let reason),
             .pointerCueStopped(_, let reason), .pointerCueNotStarted(_, let reason):
            return reason.text
        case .accentCancelled(let reason): return reason.text + " Its answer is never shown."
        case .reactionChosen(_, let count):
            return count == 1 ? "The one new event." : "The most significant of \(count) new events."
        case .reactionHeld: return "Held until the resting animation's protected first 3 seconds end."
        case .reactionQueued:
            return "Waits in order behind any reaction playing (at most 50 waiting, each at most 60 s, so not every waiting one may get to play); never collapsed into another event."
        case .reactionStarted(_, let seconds):
            return "Planned duration: about \(seconds) s (the shortest reaction, completed to a whole sprite cycle) on this pet's state; what was drawn is not recorded."
        case .restingStarted: return "Spontaneous; it means nothing happened."
        case .restingPaused: return "For a reaction; set to continue where it left off afterwards."
        case .walkStarted: return "Spontaneous short walk near its spot."
        case .walkFinished: return "Reached its spot."
        case .walkResumed: return "Continues to the same spot."
        case .manualStarted:
            return "Your press; applied to the desktop pet's state for at least 3 s, ending on a whole animation cycle."
        case .manualFinished: return "Played its full length (at least 3 s, whole cycles)."
        case .gestureStarted:
            return "Spontaneous life after a walk; it means nothing happened: not a completion and not a request for your attention."
        case .oopsStarted:
            return "Your 4 quick clicks on the desktop pet (within 2 s); not an error. At most one every 10 s."
        case .pointerCueStarted(.waving):
            return "Your pointer moved onto the desktop pet: one short greeting each time it comes on. Not an alert and not a request for your attention."
        case .pointerCueStarted:
            return "Your double-click on the desktop pet (within the system's double-click interval): one jump in place. Not a completion."
        case .modelAnimationHeld: return "Held until the activity reaction ends; dropped if no longer fresh."
        case .modelAnimationStarted:
            return "A validated, fresh local-model choice among the poses allowed for this category (or, for a Focus accent without one, the category's own allowed pose); 3 s on the desktop pet, 15–30 s with Focus. It changes no status."
        case .accentRequested: return "One request with categories only."
        case .accentAnswered(.noValidAnswer):
            return "Failed, timed out, unavailable or unusable output; nothing is shown."
        case .accentAnswered: return "Validated answer (closed lists only)."
        case .accentShown(.focus):
            return "Applied to the shared accent state for 15–30 s; on the desktop pet it shows and ends with its paired pose. What was drawn is not recorded."
        case .accentShown: return "Applied to the shared accent state for 2.5 s; what was drawn is not recorded."
        case .poseShown:
            return "Ongoing Copilot activity: its looping pose was set on this pet's state and stays while the activity is valid (one entry per change, never per frame; what was drawn is not recorded)."
        case .poseInterrupted:
            return "Another animation took the pet's place; the Copilot activity continues and its pose comes back afterwards if it is still valid then."
        case .poseResumed:
            return "The Copilot activity was still valid after the other animation, so its pose came back."
        case .poseReplaced:
            return "The leading ongoing activity changed (Review first, then Plan/Test, then Work)."
        case .poseEnded(_, let reason): return reason.text
        }
    }

    /// Plain name of a continuous Copilot pose row.
    static func poseName(_ row: PetAnimationState) -> String {
        switch row {
        case .running: return "Work"
        case .review: return "Review"
        case .waiting: return "Waiting posture"
        default: return row.displayName
        }
    }

    /// An observation entry (links point to these).
    var isObservation: Bool {
        switch self {
        case .observed, .observedSubagent: return true
        default: return false
        }
    }

    /// Short name of a pointer cue's row (Wave, Jump).
    static func pointerCueName(_ row: PetAnimationState) -> String {
        switch row {
        case .waving: return "Wave"
        case .jumping: return "Jump"
        default: return row.displayName
        }
    }

    static func label(_ kind: PetExpressionEvent) -> String {
        switch kind {
        case .subagentCompleted: return "a sub-agent finished"
        case .workStarted: return "work started"
        case .workAdded: return "more work started alongside"
        case .subagentActive: return "a sub-agent started working"
        case .sessionOpened: return "a session opened"
        }
    }
}

/// One retained entry.
public struct PetActivityLogEntry: Sendable, Equatable, Identifiable {
    /// The log's own order (never reused; not reset by clearing).
    public let sequence: UInt64
    /// Wall-clock time of the transition (display only; order is `sequence`).
    public let at: Date
    public let surface: PetActivityLogSurface
    public let event: PetActivityLogEvent
    /// Sequences of retained observation entries for the same live events.
    /// Always retained: a link whose observation is evicted is removed and
    /// counted in `unlinkedSources` instead (never left dangling).
    public fileprivate(set) var links: [UInt64]
    /// Source live events no longer (or never) in the log.
    public fileprivate(set) var unlinkedSources: Int

    public var id: UInt64 { sequence }
    public var origin: PetActivityLogOrigin { event.origin }
    public var stage: PetActivityLogStage { event.stage }
}

/// Bounded, memory-only log (value type; the app wraps it for SwiftUI).
public struct PetActivityLog: Sendable {
    public static let capacity = 500
    /// Most links kept per entry (a collector frame holds at most this many
    /// events; a cut queue reports up to 51 at once).
    public static let maxLinks = PetLiveEventLog.maxFrameEvents
    /// Largest gap count reported (larger gaps report this value).
    public static let maxReportedGap = 9_999

    public private(set) var entries: [PetActivityLogEntry] = []
    private var nextSequence: UInt64 = 1
    /// Highest live token already logged (or skipped as a gap); never reset
    /// by `removeAllEntries`.
    public private(set) var liveCursor: UInt64 = 0
    /// Retained observation entries by anonymous live token.
    private var observationByToken: [UInt64: UInt64] = [:]
    /// Highest overflow notice already logged; never reset by `removeAllEntries`.
    public private(set) var noticeCursor: UInt64 = 0

    /// Logs the collector's overflow notices above the cursor, each once.
    /// Returns whether anything was logged.
    @discardableResult
    public mutating func observeNotices(_ notices: [PetObservationNotice]) -> Bool {
        let fresh = notices.filter { $0.sequence > noticeCursor }.sorted { $0.sequence < $1.sequence }
        guard !fresh.isEmpty else { return false }
        for notice in fresh where notice.sequence > noticeCursor {
            let missing = notice.sequence - noticeCursor - 1
            if missing > 0 {
                // Exact (notices are numbered consecutively), never capped
                // lower; one entry whatever the count. Only a count beyond
                // `Int.max` (unreachable in practice) saturates, and is then
                // worded as "or more".
                let count = Int(clamping: missing)
                append(.noticesNotSeen(omitted: count), surface: .watcher, at: notice.at, links: [], unlinked: 0)
            }
            append(.observationUnchecked(notice.kind), surface: .watcher, at: notice.at, links: [], unlinked: 0)
            noticeCursor = notice.sequence
        }
        return true
    }

    public init() {}

    /// Whether `events` holds a live event not yet logged.
    public func hasNewLiveEvents(_ events: [PetLiveEvent]) -> Bool {
        events.contains { $0.token > liveCursor }
    }

    /// Logs the snapshot's live events above the cursor in token order, each
    /// once, preceded by a not-sampled count where tokens were skipped (the
    /// collector numbers every live event consecutively within one run).
    /// Returns whether anything was logged.
    @discardableResult
    public mutating func observeLiveEvents(_ events: [PetLiveEvent]) -> Bool {
        let fresh = events.filter { $0.token > liveCursor }.sorted { $0.token < $1.token }
        guard !fresh.isEmpty else { return false }
        for event in fresh where event.token > liveCursor {
            let missing = event.token - liveCursor - 1
            if missing > 0 {
                let count = Int(min(missing, UInt64(Self.maxReportedGap)))
                append(.observationGap(omitted: count), surface: .watcher, at: event.at, links: [], unlinked: 0)
            }
            let observed: PetActivityLogEvent = event.kind == .subagentActive
                ? .observedSubagent(event.agentRole ?? .other) : .observed(event.kind)
            let entry = append(observed, surface: .watcher, at: event.at, links: [], unlinked: 0)
            observationByToken[event.token] = entry.sequence
            liveCursor = event.token
        }
        return true
    }

    /// Records one entry. `liveTokens` are the anonymous tokens of the live
    /// events it concerns; each is linked only to its retained observation.
    @discardableResult
    public mutating func record(
        _ event: PetActivityLogEvent, surface: PetActivityLogSurface, at: Date, liveTokens: [UInt64] = []
    ) -> PetActivityLogEntry {
        var links: [UInt64] = []
        var unlinked = 0
        for token in Set(liveTokens).sorted() {
            if let sequence = observationByToken[token] { links.append(sequence) } else { unlinked += 1 }
        }
        if links.count > Self.maxLinks {
            unlinked += links.count - Self.maxLinks
            links = Array(links.suffix(Self.maxLinks))
        }
        return append(event, surface: surface, at: at, links: links, unlinked: unlinked)
    }

    /// Clears the history only: sequence numbers and the live cursor are kept
    /// (cleared events are never logged again; later entries about them are
    /// unlinked).
    public mutating func removeAllEntries() {
        entries.removeAll()
        observationByToken.removeAll()
    }

    @discardableResult
    private mutating func append(
        _ event: PetActivityLogEvent, surface: PetActivityLogSurface, at: Date, links: [UInt64], unlinked: Int
    ) -> PetActivityLogEntry {
        let entry = PetActivityLogEntry(
            sequence: nextSequence, at: at, surface: surface, event: event, links: links, unlinkedSources: unlinked
        )
        nextSequence &+= 1
        entries.append(entry)
        if entries.count > Self.capacity {
            let overflow = entries.count - Self.capacity
            let evictedObservation = entries.prefix(overflow).contains { $0.event.isObservation }
            entries.removeFirst(overflow)
            // Sequences only grow, so everything below the oldest retained
            // sequence is gone. Drop those from the token map and from every
            // retained entry's links (including the one just appended, whose
            // own source may be the entry this append evicted).
            if let oldest = entries.first?.sequence, evictedObservation {
                observationByToken = observationByToken.filter { $0.value >= oldest }
                for index in entries.indices where entries[index].links.contains(where: { $0 < oldest }) {
                    let kept = entries[index].links.filter { $0 >= oldest }
                    entries[index].unlinkedSources += entries[index].links.count - kept.count
                    entries[index].links = kept
                }
            }
        }
        // The stored entry (its links may have been updated above).
        return entries[entries.count - 1]
    }
}

extension PetExpressionEvent {
    /// Fixed, anonymous wording of the category (no session, name or text).
    public var anonymousLabel: String { PetActivityLogEvent.label(self) }
}
