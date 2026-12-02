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
/// It also carries each surface's latest actual decorative start (its own
/// 15/8/6 s gate, `PetVisualRhythm.lastDecorativeStart`) so that a
/// decoration drawn on a surface by someone else — a local-model accent on
/// the header pet — is checked against, and charged to, that surface's one
/// clock. Per surface only: the header's starts never gate the desktop pet
/// or the other way round, and Copilot or user cues are never involved.
///
/// One instance per app run, created by the app delegate; main actor only,
/// so a start and its report happen before the other surface's next check.
/// Both surfaces must report with the same wall clock.
@MainActor
final class PetAmbientIdleLease {
    /// Longest hold from its report: a full ambient life plus one finite
    /// reaction (a paused life resumes at the reaction end with at most its
    /// full life left; a reaction is at most 30 s plus its last cycle),
    /// seconds. Each queued reaction re-reports the hold.
    static let maximumHold: TimeInterval =
        PetVisualRhythm.ambientDurationRange.upperBound + PetVisualRhythm.maximumFiniteDuration

    /// Each surface's Idle life end; only ends after `latest` are kept.
    private var holds: [PetActivityLogSurface: Date] = [:]
    /// The latest time any call was made at (nil before the first call).
    private var latest: Date?
    /// Each surface's latest actual decorative start (kept across hiding:
    /// the spacing still applies when it shows again).
    private var decorativeStarts: [PetActivityLogSurface: Date] = [:]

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
        if let start = rhythm.lastDecorativeStart { noteDecorativeStart(surface, at: start) }
        advance(to: now)
        guard let end = rhythm.activeIdleLifeEnd(at: now), end > now else {
            holds[surface] = nil
            return
        }
        holds[surface] = min(end, now.addingTimeInterval(Self.maximumHold))
    }

    /// A decoration actually started showing on `surface` at `date` (later
    /// starts win; reporting the same start again changes nothing).
    func noteDecorativeStart(_ surface: PetActivityLogSurface, at date: Date) {
        if let known = decorativeStarts[surface], known >= date { return }
        decorativeStarts[surface] = date
    }

    /// `surface`'s latest actual decorative start (nil: none yet).
    func decorativeStart(of surface: PetActivityLogSurface) -> Date? {
        decorativeStarts[surface]
    }

    /// Whether a decoration may start on `surface` at `now`: at least
    /// `spacing` after its latest decorative start (a clock moving
    /// backwards allows one; nothing is caught up).
    func allowsDecorativeStart(_ surface: PetActivityLogSurface, at now: Date, spacing: TimeInterval) -> Bool {
        guard spacing.isFinite, spacing > 0, let last = decorativeStarts[surface], now >= last else { return true }
        return now.timeIntervalSince(last) >= spacing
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
