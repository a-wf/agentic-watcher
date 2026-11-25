import CAMCore
import Foundation
import SwiftUI

/// Keeps the ambient Idle lives of the header pet and the desktop pet from
/// overlapping. Both surfaces keep their own `PetVisualRhythm` (frequency,
/// protection, pause/resume and suppression rules unchanged); each one
/// reports its animated Idle life right after its own rhythm decisions
/// (`update`), and asks before starting one (`allowsIdle`).
///
/// - Only an animated ambient Idle life counts (running, or paused behind
///   an event cue until its shifted end, so a resume cannot overlap). The
///   still resting frame, event cues, spontaneous gestures, local-model
///   poses/Focus pairings, Oops, Actions, drags and walks are never
///   coordinated or blocked here.
/// - A hold ends by itself at the life's end, so a surface that disappears
///   without reporting can never block the other one (no deadlock); every
///   clearing (hidden, status row, Reduce Motion, walking, a cut event cue,
///   teardown) is reported as an empty update and releases it at once.
/// - Expiry is irreversible: every call first advances the lease to its
///   `now`; a hold whose end the lease has reached is removed for good. A
///   wall clock moving backwards (now before the latest time seen) neither
///   revives a removed hold nor stretches a live one: each live hold keeps
///   only the time it had left at the latest time seen, re-based on the new
///   now (as a monotonic clock would). The holder's own rhythm treats the
///   jump as a discontinuity and clears its life at its next check, which
///   then releases the hold. A reported hold is also never longer than
///   `maximumHold` from its report (the longest legitimate one: a full
///   life plus one event-cue pause), so an inconsistent date cannot block
///   the other surface for long.
/// - It never schedules, observes, logs or replays anything; a deferred
///   life is the caller's own (see `PetVisualRhythm.observeAmbient` and the
///   desktop pet's `deferredIdleLife`).
///
/// One instance per app run, created by the app delegate; main actor only,
/// so a start and its report happen before the other surface's next check.
/// Both surfaces must report with the same wall clock.
@MainActor
final class PetAmbientIdleLease {
    /// Longest hold from its report: a full ambient life plus one event cue
    /// (a paused life resumes at the cue end with at most its full life
    /// left), seconds.
    static let maximumHold: TimeInterval =
        PetVisualRhythm.ambientDurationRange.upperBound + PetReactionDuration.range.upperBound

    /// Each surface's Idle life end; only ends after `latest` are kept.
    private var holds: [PetActivityLogSurface: Date] = [:]
    /// The latest time any call was made at (nil before the first call).
    private var latest: Date?

    init() {}

    /// Whether `surface` may start an Idle life at `now`: no other surface
    /// has an animated Idle life (running or paused) at that moment.
    func allowsIdle(for surface: PetActivityLogSurface, at now: Date) -> Bool {
        advance(to: now)
        return !holds.keys.contains { $0 != surface }
    }

    /// The surface's current Idle life, from its rhythm after a decision
    /// (none, an ended one or a gesture releases it).
    func update(_ surface: PetActivityLogSurface, rhythm: PetVisualRhythm, at now: Date) {
        advance(to: now)
        guard let end = rhythm.activeIdleLifeEnd(at: now), end > now else {
            holds[surface] = nil
            return
        }
        holds[surface] = min(end, now.addingTimeInterval(Self.maximumHold))
    }

    /// The surface has no Idle life (hidden, torn down).
    func release(_ surface: PetActivityLogSurface) {
        holds[surface] = nil
    }

    /// End of `surface`'s Idle life as held at `now` (nil: none or ended).
    func idleEnd(of surface: PetActivityLogSurface, at now: Date) -> Date? {
        advance(to: now)
        return holds[surface]
    }

    /// Removes reached holds for good and re-bases live ones after a
    /// backwards clock jump (see the type comment).
    private func advance(to now: Date) {
        if let latest, now < latest {
            // Only holds still live at `latest` survive, each with the time
            // it had left then.
            let shift = now.timeIntervalSince(latest)
            holds = holds.compactMapValues { end in
                end > latest ? end.addingTimeInterval(shift) : nil
            }
        } else {
            holds = holds.filter { $0.value > now }
        }
        latest = now
    }
}

/// Header access to the shared lease (not observed: nothing re-renders).
private struct PetAmbientIdleLeaseKey: EnvironmentKey {
    static let defaultValue: PetAmbientIdleLease? = nil
}

extension EnvironmentValues {
    var petAmbientIdleLease: PetAmbientIdleLease? {
        get { self[PetAmbientIdleLeaseKey.self] }
        set { self[PetAmbientIdleLeaseKey.self] = newValue }
    }
}
