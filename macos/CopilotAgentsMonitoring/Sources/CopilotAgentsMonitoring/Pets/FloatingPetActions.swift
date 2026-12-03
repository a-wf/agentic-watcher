import CAMCore
import CoreGraphics
import Foundation
import SwiftUI

// "Actions": a manual, visual-only preview of the nine verified Petdex rows
// (`PetAnimationState`; never the unverified version 2 rows) on the floating
// desktop pet, started only by a press in the Pets page. Pure rules here;
// `FloatingPetCoordinator` decides when one may run and drives it from the
// existing injected tickers and clock (no new timer kinds, no work while
// hidden).
//
// Visual priority (documented in the coordinator and README):
// - An Actions preview never cuts a Copilot reaction, the Oops, a pointer
//   cue or another preview (no overlap) and never starts under
//   startup/stale/paused health rows. Each press made while one of them
//   plays or waits (or while earlier requests wait) is its own waiting
//   entry (Copilot reactions go first; presses stay available while there
//   is room among the 50 waiting places; each at most 60 s, then logged as
//   expired) and they start in press order; a
//   decorative cue (resting life, gesture, local-model pose) first
//   finishes its current sprite cycle and the preview starts then. It plays
//   at least 3 s, ending on a whole cycle.
// - Once started it outranks automatic life: wandering pauses, ambient
//   resting animation is cleared, and Copilot reactions arriving meanwhile
//   wait in the reaction queue (within its 60 s limit; nothing is replayed
//   from history). Factual status, completion text, the header pet and
//   local-model requests are unaffected.
// - It plays for its whole-cycle `playDuration` unless an immediate
//   (safety) suppression ends it first (hidden, occluded, an actual drag
//   — a click or a held press without moving never ends it; a Run pauses in
//   place while the pointer is on the pet — Reduce Motion, busy import,
//   new sheet, display/placement change, health row); an ended preview is
//   never resumed.

/// One running Actions preview.
struct FloatingPetManualAction: Equatable {
    /// Every preview plays at least this long, then completes the sprite
    /// cycle it is in (`playDuration`; never a truncated cycle).
    static let duration: TimeInterval = 3
    /// Run left / Run right speed, points per second (about 120 pt in 3 s).
    static let runSpeed: CGFloat = 40
    /// Longest elapsed time one movement step may use: a late tick never
    /// makes the pet jump to catch up.
    static let maximumStep: TimeInterval = 0.2

    /// The nine verified rows, in the order the Pets page shows them.
    static let rows: [PetAnimationState] = [
        .idle, .waving, .jumping,
        .runningLeft, .runningRight, .running,
        .waiting, .review, .failed
    ]

    let row: PetAnimationState
    let startedAt: Date
    /// Distinguishes previews (late timer callbacks of an ended one are ignored).
    let generation: UInt64
    /// Time already turned into movement (start, then the last step).
    private(set) var movedUntil: Date

    init(row: PetAnimationState, startedAt: Date, generation: UInt64) {
        self.row = row
        self.startedAt = startedAt
        self.generation = generation
        movedUntil = startedAt
    }

    /// At least `duration`, rounded up to whole cycles of the row.
    var playDuration: TimeInterval { PetVisualRhythm.finiteDuration(for: row, minimum: Self.duration) }

    var endsAt: Date { startedAt.addingTimeInterval(playDuration) }

    /// Only Run left / Run right move the pet; every other row plays in place.
    var direction: FloatingPetLocomotion? {
        switch row {
        case .runningLeft: return .left
        case .runningRight: return .right
        default: return nil
        }
    }

    /// The row looped from `startedAt` for `playDuration` by the shared
    /// sprite timeline (it stops showing at the end even before any check).
    var cue: PetVisualAcknowledgment {
        PetVisualAcknowledgment(row: row, startedAt: startedAt, duration: playDuration)
    }

    func isPlaying(at date: Date) -> Bool {
        date >= startedAt && date < endsAt
    }

    /// Horizontal shifts that keep `home` inside `visibleFrame` (the current
    /// display only); nil when it cannot fit or the geometry is unusable.
    static func shiftRange(home: CGRect, visibleFrame: CGRect) -> ClosedRange<CGFloat>? {
        guard FloatingPetPlacement.isUsable(home), FloatingPetPlacement.fits(home.size, in: visibleFrame) else {
            return nil
        }
        let lower = visibleFrame.minX - home.minX
        let upper = visibleFrame.maxX - home.maxX
        guard lower.isFinite, upper.isFinite, lower <= upper else { return nil }
        return lower...upper
    }

    /// Vertical shifts that keep `home` inside `visibleFrame` (a 2D
    /// wandering offset kept while a preview plays); nil when unusable.
    static func verticalShiftRange(home: CGRect, visibleFrame: CGRect) -> ClosedRange<CGFloat>? {
        guard FloatingPetPlacement.isUsable(home), FloatingPetPlacement.fits(home.size, in: visibleFrame) else {
            return nil
        }
        let lower = visibleFrame.minY - home.minY
        let upper = visibleFrame.maxY - home.maxY
        guard lower.isFinite, upper.isFinite, lower <= upper else { return nil }
        return lower...upper
    }

    /// One movement step at `now` from `shift` within `range`. Moves only in
    /// the requested direction, by at most `speed * maximumStep`, never past
    /// `endsAt`; at an edge it stays put (no reversal, no jump). In-place rows
    /// and a clock moving backwards return `shift` unchanged.
    /// Consumes the time up to `now` without moving (a hovered pet's run
    /// pauses in place; nothing is caught up afterwards).
    mutating func hold(now: Date) {
        let until = min(now, endsAt)
        if until > movedUntil { movedUntil = until }
    }

    mutating func step(now: Date, shift: CGFloat, range: ClosedRange<CGFloat>, speed: CGFloat = runSpeed) -> CGFloat {
        guard let direction, shift.isFinite else { return shift }
        let until = min(now, endsAt)
        let elapsed = min(max(until.timeIntervalSince(movedUntil), 0), Self.maximumStep)
        if until > movedUntil { movedUntil = until }
        let stride = speed * CGFloat(elapsed)
        guard stride.isFinite, stride > 0 else { return shift }
        switch direction {
        case .left:
            return min(shift, max(shift - stride, range.lowerBound))
        case .right:
            return max(shift, min(shift + stride, range.upperBound))
        }
    }
}

/// Rapid clicks on the desktop pet (pure rules; the coordinator feeds it
/// only real clicks: a press on the sprite's opaque pixels released by the
/// panel's own mouse-up within `maximumPress`, without moving the drag
/// threshold). `requiredClicks` within `window` reach an Oops; then every
/// click during `cooldown` is ignored and starts nothing (no backlog). The
/// sequence resets on a drag, a hold, the pointer leaving the sprite,
/// hiding, a clock moving backwards and after each Oops.
struct FloatingPetClickCounter: Equatable {
    static let requiredClicks = 4
    /// All `requiredClicks` releases fall within this many seconds.
    static let window: TimeInterval = 2
    /// No new Oops (and no counting) this long after the last one was reached.
    static let cooldown: TimeInterval = 10
    /// A longer press is a hold, not a click.
    static let maximumPress: TimeInterval = 0.5
    /// The Oops plays two cycles of the Failed row (2.44 s).
    static let oopsDuration: TimeInterval = Double(PetAnimationState.failed.loopMilliseconds) / 1_000 * 2

    enum Outcome: Equatable {
        /// Not a click (held too long, or the clock moved backwards): reset.
        case ignored
        /// Counted; `count` clicks in the current window.
        case counted(Int)
        /// Within the cooldown: not counted.
        case coolingDown
        /// `requiredClicks` reached: play an Oops (the cooldown starts now).
        case reached
    }

    private(set) var clicks: [Date] = []
    private(set) var lastReachedAt: Date?

    mutating func click(at date: Date, pressedAt: Date) -> Outcome {
        let press = date.timeIntervalSince(pressedAt)
        guard press.isFinite, press >= 0, press <= Self.maximumPress,
              clicks.last.map({ date >= $0 }) ?? true else {
            resetSequence()
            return .ignored
        }
        if let last = lastReachedAt {
            let since = date.timeIntervalSince(last)
            if since >= 0, since < Self.cooldown {
                resetSequence()
                return .coolingDown
            }
        }
        clicks.removeAll { date.timeIntervalSince($0) > Self.window }
        clicks.append(date)
        guard clicks.count >= Self.requiredClicks else { return .counted(clicks.count) }
        resetSequence()
        lastReachedAt = date
        return .reached
    }

    /// A counted click lies within the last `window` before `date` (a burst
    /// that could still grow).
    func isInProgress(at date: Date) -> Bool {
        clicks.contains {
            let age = date.timeIntervalSince($0)
            return age >= 0 && age <= Self.window
        }
    }

    /// Within the cooldown after an Oops (clicks do not count then).
    func isCoolingDown(at date: Date) -> Bool {
        guard let last = lastReachedAt else { return false }
        let since = date.timeIntervalSince(last)
        return since >= 0 && since < Self.cooldown
    }

    /// Forgets the current sequence (the cooldown is kept).
    mutating func resetSequence() {
        clicks.removeAll()
    }
}

/// Double-clicks on the desktop pet (pure rules; the coordinator feeds it the
/// same real clicks as `FloatingPetClickCounter`: verified opaque press and
/// release on the pet, no drag, the panel's own mouse-up). Two clicks are a
/// double click when the second press starts within `interval` (the system
/// double-click interval, read when the click is registered) of the first
/// click's release and close to it: with the system's own click count for
/// the second press (`NSEvent.clickCount`, from the panel's mouse-down) that
/// count must be at least 2 — AppKit's native time and distance tolerance;
/// without one (synthetic presses) the presses must be at most
/// `maximumDistance` apart. After a double click the next click starts a new
/// pair (a third click is never a second double). A hold, a clock moving
/// backwards or a reset (drag, the pointer leaving the sprite, a press that
/// did not reach the pet, a missed mouse-up, hiding) forgets the pending
/// first click. The coordinator lets the fourth rapid click's Oops take
/// precedence over a double click.
struct FloatingPetDoubleClick: Equatable {
    /// Used when the system interval is not a finite positive value.
    static let fallbackInterval: TimeInterval = 0.5
    /// Accepted system intervals (macOS offers about 0.15–5 s).
    static let intervalRange: ClosedRange<TimeInterval> = 0.1...5
    /// Without a system click count only: the farthest apart the two
    /// presses may be, points (a conservative stand-in for AppKit's small,
    /// undocumented tolerance; real panel presses use the system count).
    static let maximumDistance: CGFloat = 4

    /// Release of the pending first click (nil: none).
    private(set) var pendingRelease: Date?
    /// Press location of the pending first click.
    private(set) var pendingLocation: CGPoint?

    /// `interval` made safe (non-finite or non-positive: the fallback;
    /// otherwise clamped to `intervalRange`).
    static func validInterval(_ interval: TimeInterval) -> TimeInterval {
        guard interval.isFinite, interval > 0 else { return fallbackInterval }
        return min(max(interval, intervalRange.lowerBound), intervalRange.upperBound)
    }

    /// One click released at `date`, pressed at `pressedAt` at `location`
    /// (screen points). `systemClickCount`: the press event's own click
    /// count when known. Returns true when it completes a double click.
    mutating func click(
        at date: Date, pressedAt: Date, location: CGPoint, interval: TimeInterval, systemClickCount: Int? = nil
    ) -> Bool {
        let press = date.timeIntervalSince(pressedAt)
        guard press.isFinite, press >= 0, press <= FloatingPetClickCounter.maximumPress,
              location.x.isFinite, location.y.isFinite else {
            reset()
            return false
        }
        let limit = Self.validInterval(interval)
        if let first = pendingRelease, let firstLocation = pendingLocation {
            let gap = pressedAt.timeIntervalSince(first)
            let close: Bool
            if let systemClickCount {
                close = systemClickCount >= 2
            } else {
                let dx = location.x - firstLocation.x, dy = location.y - firstLocation.y
                close = (dx * dx + dy * dy).squareRoot() <= Self.maximumDistance
            }
            if gap.isFinite, gap >= 0, gap <= limit, close {
                reset()
                return true
            }
        }
        // A first click (or too slow, too far, or a clock that moved
        // backwards: start over here).
        pendingRelease = date
        pendingLocation = location
        return false
    }

    /// A first click is pending and a second press could still pair with it.
    func isPending(at date: Date, interval: TimeInterval) -> Bool {
        guard let first = pendingRelease else { return false }
        let age = date.timeIntervalSince(first)
        return age >= 0 && age <= Self.validInterval(interval)
    }

    mutating func reset() {
        pendingRelease = nil
        pendingLocation = nil
    }
}

/// The short cues the user's pointer plays on the desktop pet (see the
/// coordinator): a hover wave and a double-click jump. Purely visual, in
/// place, never saved; they never stand for an event, a completion or a
/// request for attention.
enum FloatingPetPointerCue {
    /// Wave on a hover entrance: two cycles of the Waving row (1.4 s), like a
    /// spontaneous wave.
    static let waveDuration: TimeInterval =
        Double(PetAnimationState.waving.loopMilliseconds) / 1_000 * PetVisualRhythm.gestureLoops
    /// Jump on a double click: one cycle of the Jumping row (0.84 s).
    static let jumpDuration: TimeInterval = Double(PetAnimationState.jumping.loopMilliseconds) / 1_000

    static func duration(for row: PetAnimationState) -> TimeInterval {
        row == .jumping ? jumpDuration : waveDuration
    }
}

/// Whether an Actions preview may start now (one answer for all rows).
enum FloatingPetActionAvailability: Equatable {
    case available
    /// A preview of this row is playing; no other may start meanwhile.
    case playing(PetAnimationState)
    /// Why previews cannot start now (shown under the buttons).
    case unavailable(String)

    var isAvailable: Bool { self == .available }
}

extension PetAnimationState {
    /// Short, friendly button title for the Actions section.
    var actionTitle: String {
        switch self {
        case .idle: return L("Rest")
        case .runningRight: return L("Run right")
        case .runningLeft: return L("Run left")
        case .waving: return L("Wave")
        case .jumping: return L("Jump")
        case .failed: return L("Oops")
        case .waiting: return L("Wait")
        case .running: return L("Work")
        case .review: return L("Review")
        }
    }

    var actionSymbol: String {
        switch self {
        case .idle: return "pause.circle"
        case .runningRight: return "arrow.right"
        case .runningLeft: return "arrow.left"
        case .waving: return "hand.wave"
        case .jumping: return "arrow.up"
        case .failed: return "exclamationmark.circle"
        case .waiting: return "hourglass"
        case .running: return "hammer"
        case .review: return "eye"
        }
    }

    /// VoiceOver label naming the move (and its Petdex row when the title differs).
    var actionAccessibilityLabel: String {
        switch self {
        case .idle: return L("Rest, idle animation")
        case .runningRight: return L("Run right")
        case .runningLeft: return L("Run left")
        case .waving: return L("Wave")
        case .jumping: return L("Jump")
        case .failed: return L("Oops, failed animation")
        case .waiting: return L("Wait, waiting animation")
        case .running: return L("Work, running animation")
        case .review: return L("Review")
        }
    }
}

/// The Pets page "Actions" section: one button per verified move. Buttons
/// only ask the coordinator to play; they never enable the desktop pet, open
/// windows or take focus. Unavailable previews show disabled buttons with
/// the reason underneath.
struct PetActionsSection: View {
    @ObservedObject var floatingPet: FloatingPetCoordinator
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        let availability = floatingPet.actionAvailability()
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Actions"))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(FloatingPetManualAction.rows, id: \.self) { row in
                    button(row, availability: availability)
                }
            }
            Text(verbatim: floatingPet.playingAction.map { L("Playing {0}… Further presses wait their turn.", $0.actionTitle) }
                 ?? status(availability))
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("Plays a move on the desktop pet for at least 3 seconds, ending on a whole animation cycle. Run left and Run right walk it along the current screen (not saved); the others play in place, with the small drawing that move uses, if any (Wave shows greeting strokes: it is only a friendly gesture, never an alert). Only a preview: status, activity reactions and local-model touches are unchanged."))
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func button(_ row: PetAnimationState, availability: FloatingPetActionAvailability) -> some View {
        let enabled = availability.isAvailable && floatingPet.supportsAction(row)
        // The preview playing (or waiting for a cycle end) is shown on its
        // button; other buttons stay usable to queue further presses.
        let playing = floatingPet.playingAction == row
        return Button {
            floatingPet.playAction(row)
        } label: {
            Label(row.actionTitle, systemImage: playing ? "play.fill" : row.actionSymbol)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .font(.system(size: 11))
        .disabled(!enabled)
        .help(enabled ? helpText(row) : status(availability))
        .accessibilityLabel(row.actionAccessibilityLabel)
        .accessibilityValue(playing ? L("Playing") : "")
        .accessibilityHint(enabled
            ? L("Plays this move on the desktop pet for at least 3 seconds (whole animation cycles). A preview only; it does not change status.")
            : status(availability))
    }

    private func helpText(_ row: PetAnimationState) -> String {
        let base = L("Play {0} on the desktop pet for at least 3 seconds.", row.actionTitle)
        guard let mark = PetCueMark.forPreview(row) else { return base }
        return base + L(" Shows {0}.", mark.accessibilityDescription)
    }

    private func status(_ availability: FloatingPetActionAvailability) -> String {
        switch availability {
        case .available: return L("Ready.")
        case .playing(let row): return L("Playing {0}…", row.actionTitle)
        case .unavailable(let reason): return LD(reason)
        }
    }
}
