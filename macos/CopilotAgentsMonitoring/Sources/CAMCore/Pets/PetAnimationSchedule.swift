import Foundation

// One pet surface's actual animation schedule (header or desktop), for the
// Pets page, and the presentation history of ongoing Copilot poses.
//
// `PetAnimationSchedule` is a read-only projection of the surface's real
// scheduler state at one instant, whatever the origin (Copilot sessions,
// the user's Actions, the user's mouse, free pet life, a local model):
// - `current`: the animation set on the pet now (a finite cue, a walk or a
//   run after the pointer, the looping Copilot pose, or nothing at rest),
//   with its start and planned end where they are known;
// - `underlying`: the looping Copilot pose that returns after the current
//   finite animation, if the activity is still valid then;
// - `pending`: finite animations really waiting to start, in start order,
//   whatever their origin. Copilot reactions go first (priority changes the
//   order, it rejects nothing); every accepted request of the user made
//   meanwhile (each Actions press, Oops burst, double-click or pointer
//   arrival is its own entry, never merged) follows in request order and
//   starts once no reaction plays or waits and the previous one ended. At most `pendingCapacity` (50) wait in total besides the one
//   playing, each at most 60 s (then dropped, logged as expired). Copilot
//   reactions keep all 50 places: when a newer reaction would exceed 50,
//   the most recently requested waiting user cue gives its place up
//   (logged); a user request finding no place is refused (logged "queue
//   full"); a 51st Copilot reaction with only reactions waiting is skipped
//   as "queue full" (logged), as before;
// - `paused`: decoration interrupted by a reaction that continues
//   afterwards (a resting animation, a walk): persistent state, not a slot;
// - `next`: a real timer of free pet life (its outcome is drawn only then),
//   never a predicted animation.
// Nothing is invented: an entry exists only when the surface holds it.
//
// `PetPresentationTracker` turns the surface's successive checks into
// presentation-history entries for the ongoing Copilot pose (shown,
// interrupted, shown again, replaced, ended with its reason, or no longer
// shown because the surface was hidden): transitions only, never per frame,
// and never a claim about drawn pixels.

/// One surface's actual animation schedule at one instant (see file comment).
public struct PetAnimationSchedule: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// Plays for a planned length, then ends (reaction, Action, mouse
        /// cue, local-model pose, resting animation, gesture).
        case finite
        /// Moves the pet (a walk, a run after the pointer).
        case locomotion
        /// Ongoing Copilot activity: loops while its evidence stays valid.
        case continuous
    }

    public struct Entry: Sendable, Equatable {
        public let row: PetAnimationState
        public let source: PetShownProvenance
        /// Plain name, e.g. "Jumping for “a sub-agent finished”".
        public let title: String
        public let kind: Kind
        /// When it started on this surface (nil: not known).
        public let startedAt: Date?
        /// Planned end (finite), or when an ongoing Copilot pose rests
        /// unless new evidence arrives (nil: open-ended or not known).
        public let endsAt: Date?
        /// How it ends, in words (e.g. "until the question closes").
        public let endNote: String?

        public init(
            row: PetAnimationState, source: PetShownProvenance, title: String, kind: Kind,
            startedAt: Date? = nil, endsAt: Date? = nil, endNote: String? = nil
        ) {
            self.row = row
            self.source = source
            self.title = title
            self.kind = kind
            self.startedAt = startedAt
            self.endsAt = endsAt
            self.endNote = endNote
        }
    }

    public struct Pending: Sendable, Equatable {
        public let row: PetAnimationState
        public let source: PetShownProvenance
        public let title: String
        /// When it started waiting (nil: not recorded).
        public let queuedAt: Date?
        /// Earliest start (a cycle end); may be in the past.
        public let notBefore: Date?
        /// Dropped (logged) if still waiting then (nil: no such limit).
        public let expiresAt: Date?

        public init(
            row: PetAnimationState, source: PetShownProvenance, title: String, queuedAt: Date? = nil,
            notBefore: Date? = nil, expiresAt: Date? = nil
        ) {
            self.row = row
            self.source = source
            self.title = title
            self.queuedAt = queuedAt
            self.notBefore = notBefore
            self.expiresAt = expiresAt
        }
    }

    public struct Paused: Sendable, Equatable {
        public let row: PetAnimationState
        public let source: PetShownProvenance
        public let title: String
        /// How it continues, in words.
        public let note: String

        public init(row: PetAnimationState, source: PetShownProvenance, title: String, note: String) {
            self.row = row
            self.source = source
            self.title = title
            self.note = note
        }
    }

    /// Finite animations that may wait besides the one playing.
    public static let pendingCapacity = PetVisualRhythm.maxPendingReactions
    public static let playingCapacity = 1

    /// The animation set now (nil: at rest).
    public let current: Entry?
    /// The ongoing Copilot pose behind a finite `current` (nil: none).
    public let underlying: Entry?
    public let pending: [Pending]
    public let paused: [Paused]
    /// A real timer of free pet life, in words (nil: none).
    public let next: String?
    /// Why nothing animates, when a status row or rest explains it.
    public let note: String?

    public init(
        current: Entry?, underlying: Entry? = nil, pending: [Pending] = [], paused: [Paused] = [],
        next: String? = nil, note: String? = nil
    ) {
        self.current = current
        self.underlying = underlying
        self.pending = pending
        self.paused = paused
        self.next = next
        self.note = note
    }

    /// A finite animation plays now (0 or 1 of `playingCapacity`).
    public var playingCount: Int { current?.kind == .finite ? 1 : 0 }

    /// Copilot reactions among the waiting ones.
    public var pendingCopilot: Int { pending.filter { $0.source.isCopilot }.count }

    /// Plain title of a Copilot reaction row for an event category.
    public static func reactionTitle(_ event: PetExpressionEvent, row: PetAnimationState) -> String {
        "\(row.displayName) for “\(event.anonymousLabel)”"
    }

    /// The looping Copilot pose entry for a factual presentation (nil when
    /// it is not ongoing activity). `since`: when this surface first showed
    /// it (nil: not shown yet).
    public static func continuous(
        _ presentation: PetActivityPresentation, since: Date?
    ) -> Entry? {
        guard presentation.isActivity, !presentation.isHealth else { return nil }
        let source = PetShownProvenance.copilot(presentation.source ?? .sessionLog)
        let note: String
        if presentation.state == .waiting, presentation.headline == "Input requested" {
            note = "until that question closes (reported by the native observer)"
        } else if presentation.confirmedUntil != nil {
            note = "this pose ends then unless new activity for it arrives (another current pose shows, or the pet rests — not idle)"
        } else {
            note = "while the activity stays valid"
        }
        return Entry(
            row: presentation.state, source: source,
            title: "\(presentation.headline) (\(PetActivityLogEvent.poseName(presentation.state)) pose)",
            kind: .continuous, startedAt: since, endsAt: presentation.confirmedUntil, endNote: note
        )
    }
}

/// Presentation history of one surface's ongoing Copilot pose (see the file
/// comment). Value type; the surface keeps one and moves its events into
/// the activity log.
public struct PetPresentationTracker: Sendable, Equatable {
    /// The pose valid now (shown or interrupted), nil when none.
    public private(set) var pose: PetAnimationState?
    /// When the current pose was first shown on this surface (kept across
    /// interruptions of that same pose; reset when the pose changes; nil
    /// until this pose is actually shown).
    public private(set) var shownSince: Date?
    /// The pose is the animation shown now.
    public private(set) var presented = false

    public init() {}

    /// One check of the surface.
    /// - Parameters:
    ///   - activeRow: the ongoing Copilot pose valid now (nil: none).
    ///   - source: its evidence source.
    ///   - coveredBy: what is shown instead of it now (nil: it is shown).
    ///   - visible: the surface is on screen.
    ///   - endReason: why there is no pose (used when one ends).
    /// - Returns: the transitions to log, in order (empty when unchanged).
    public mutating func observe(
        activeRow: PetAnimationState?, source: PetActivityProvenance?, coveredBy: PetShownProvenance?,
        visible: Bool, endReason: PetActivityLogReason?, now: Date
    ) -> [PetActivityLogEvent] {
        guard visible else { return end(.hidden) }
        guard let row = activeRow else { return end(endReason ?? .copilotEnded) }
        var events: [PetActivityLogEvent] = []
        let covered = coveredBy != nil
        let cover = coveredBy ?? PetShownProvenance.none
        if let current = pose, current != row {
            if presented, !covered {
                // Shown and still shown: the pose itself changed on screen.
                events.append(.poseReplaced(current, by: row))
                pose = row
                shownSince = now
                return events
            }
            if presented {
                events.append(.poseInterrupted(current, by: cover))
                presented = false
            }
            // The old pose was shown before but is over while not shown:
            // it ended (replaced); the new pose has never been shown yet.
            if shownSince != nil { events.append(.poseEnded(current, .replaced)) }
            pose = row
            shownSince = nil
        } else if pose == nil {
            pose = row
        }
        if presented, covered {
            events.append(.poseInterrupted(row, by: cover))
            presented = false
        } else if !presented, !covered {
            // First actual show of this pose, or shown again after an
            // interruption of this same pose (its first-show time is kept).
            events.append(shownSince == nil ? .poseShown(row, source ?? .sessionLog) : .poseResumed(row))
            if shownSince == nil { shownSince = now }
            presented = true
        }
        return events
    }

    private mutating func end(_ reason: PetActivityLogReason) -> [PetActivityLogEvent] {
        defer {
            self.pose = nil
            self.shownSince = nil
            self.presented = false
        }
        guard let shown = pose, shownSince != nil else { return [] }
        return [.poseEnded(shown, reason)]
    }
}
