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
// - An Actions preview never starts while a verified Copilot event cue is
//   playing, while another preview plays (no queue, no overlap) or under
//   startup/stale/paused health rows.
// - Once started it outranks automatic life: wandering pauses, ambient
//   resting animation is cleared, and fresh events arriving meanwhile are
//   consumed without a cue (never held or replayed later; the event cooldown
//   is untouched). Factual status, completion text, the header pet and
//   local-model requests are unaffected.
// - It plays for exactly `duration` unless an immediate suppression ends it
//   first (hidden, occluded, hovered or dragged, Reduce Motion, busy import,
//   new sheet, display/placement change, health row); an ended preview is
//   never resumed.

/// One running Actions preview.
struct FloatingPetManualAction: Equatable {
    /// Every preview plays for exactly this long (like an event cue).
    static let duration: TimeInterval = PetVisualRhythm.eventDuration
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

    var endsAt: Date { startedAt.addingTimeInterval(Self.duration) }

    /// Only Run left / Run right move the pet; every other row plays in place.
    var direction: FloatingPetLocomotion? {
        switch row {
        case .runningLeft: return .left
        case .runningRight: return .right
        default: return nil
        }
    }

    /// The row looped from `startedAt` for exactly `duration` by the shared
    /// sprite timeline (it stops showing at the end even before any check).
    var cue: PetVisualAcknowledgment {
        PetVisualAcknowledgment(row: row, startedAt: startedAt, duration: Self.duration)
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

    /// One movement step at `now` from `shift` within `range`. Moves only in
    /// the requested direction, by at most `speed * maximumStep`, never past
    /// `endsAt`; at an edge it stays put (no reversal, no jump). In-place rows
    /// and a clock moving backwards return `shift` unchanged.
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
        case .idle: return "Rest"
        case .runningRight: return "Run right"
        case .runningLeft: return "Run left"
        case .waving: return "Wave"
        case .jumping: return "Jump"
        case .failed: return "Oops"
        case .waiting: return "Wait"
        case .running: return "Work"
        case .review: return "Review"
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
        case .idle: return "Rest, idle animation"
        case .runningRight: return "Run right"
        case .runningLeft: return "Run left"
        case .waving: return "Wave"
        case .jumping: return "Jump"
        case .failed: return "Oops, failed animation"
        case .waiting: return "Wait, waiting animation"
        case .running: return "Work, running animation"
        case .review: return "Review"
        }
    }
}

/// The Pets page "Actions" section: one button per verified move. Buttons
/// only ask the coordinator to play; they never enable the desktop pet, open
/// windows or take focus. Unavailable previews show disabled buttons with
/// the reason underneath.
struct PetActionsSection: View {
    @ObservedObject var floatingPet: FloatingPetCoordinator

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        let availability = floatingPet.actionAvailability()
        VStack(alignment: .leading, spacing: 6) {
            Text("Actions")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(FloatingPetManualAction.rows, id: \.self) { row in
                    button(row, availability: availability)
                }
            }
            Text(verbatim: status(availability))
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Plays a move on the desktop pet for 3 seconds. Run left and Run right walk it along the current screen (not saved); the others play in place. Only a preview: status, activity reactions and local-model touches are unchanged.")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func button(_ row: PetAnimationState, availability: FloatingPetActionAvailability) -> some View {
        let enabled = availability.isAvailable && floatingPet.supportsAction(row)
        let playing = availability == .playing(row)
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
        .help(enabled ? "Play \(row.actionTitle) on the desktop pet for 3 seconds." : status(availability))
        .accessibilityLabel(row.actionAccessibilityLabel)
        .accessibilityValue(playing ? "Playing" : "")
        .accessibilityHint(enabled
            ? "Plays this move on the desktop pet for 3 seconds. A preview only; it does not change status."
            : status(availability))
    }

    private func status(_ availability: FloatingPetActionAvailability) -> String {
        switch availability {
        case .available: return "Ready."
        case .playing(let row): return "Playing \(row.actionTitle)…"
        case .unavailable(let reason): return reason
        }
    }
}
