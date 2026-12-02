import CAMCore
import SwiftUI

/// The header pet's latest actual scheduler state (finite reactions and the
/// whole animation schedule), handed to the Pets page
/// (the header keeps its rhythm in view state). Written by the header after
/// each of its own checks, cleared when it disappears; read on the Pets
/// page's existing one-second refresh. Not observed (writing never
/// re-renders anything) and memory only. The desktop pet's state is read
/// from `FloatingPetCoordinator.reactionQueueSnapshot(at:)` directly.
@MainActor
final class PetQueueBoard {
    /// Nil while the header pet is not shown.
    private(set) var header: PetReactionQueueSnapshot?
    /// The header's whole animation schedule (nil while not shown).
    private(set) var headerSchedule: PetAnimationSchedule?

    init() {}

    func updateHeader(_ snapshot: PetReactionQueueSnapshot?, schedule: PetAnimationSchedule? = nil) {
        header = snapshot
        headerSchedule = snapshot == nil ? nil : schedule
    }
}

private struct PetQueueBoardKey: EnvironmentKey {
    static let defaultValue: PetQueueBoard? = nil
}

extension EnvironmentValues {
    var petQueueBoard: PetQueueBoard? {
        get { self[PetQueueBoardKey.self] }
        set { self[PetQueueBoardKey.self] = newValue }
    }
}

/// Pets page "Animation schedule": a read-only, collapsible (collapsed at
/// first) view of what each pet *actually* animates and holds, the desktop
/// pet and the header pet shown separately (never added together): the
/// animation set now with its source (Copilot sessions, manual Action,
/// mouse, free pet life, local model), elapsed time and planned end; the
/// ongoing Copilot pose behind it; finite animations really waiting, in
/// order, counted against the 50 waiting slots (playing x/1); decoration
/// paused behind a reaction; and a real free-life timer. Nothing is
/// predicted or invented. Collapsing only hides this view; scheduling and
/// logging continue and nothing is cleared.
struct PetAnimationScheduleSection: View {
    let desktop: PetAnimationSchedule?
    let header: PetAnimationSchedule?
    let now: Date
    @State private var isExpanded = false

    static let listHeight: CGFloat = 160

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                surface("Desktop pet", desktop)
                surface("Header pet", header)
                Text("Only what each pet really holds is listed; nothing is predicted. Up to \(PetAnimationSchedule.pendingCapacity) animations of any origin wait besides the one playing, each at most \(Int(PetVisualRhythm.maxQueueResidence)) s. Copilot reactions go first: each Actions press, Oops or pointer request you make meanwhile keeps its own place and plays after them, in the order you made them. Copilot reactions keep all 50 places: if a newer one needs a place, your most recently requested waiting animation gives it up. A full list cannot all play within 60 s; overflowing, displaced or expired ones are recorded with their reason in the history below. Ongoing Copilot activity (Work, Review, Plan/Test, Input requested) is not a waiting slot: it loops while new evidence arrives within the evidence window. Each pet has its own list (the same reaction may wait on both).")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text("Animation schedule")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                Text(verbatim: "Desktop: \(Self.summary(desktop)) · Header: \(Self.summary(header))")
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Animation schedule. Desktop pet: \(Self.summary(desktop)). Header pet: \(Self.summary(header)).")
        }
        .accessibilityElement(children: .contain)
    }

    /// "Work (Copilot sessions · Session log) · waiting 0/50", or "not shown".
    static func summary(_ schedule: PetAnimationSchedule?) -> String {
        guard let schedule else { return "not shown" }
        let now = schedule.current.map { "\($0.title) (\($0.source.label))" } ?? "resting"
        return "\(now) · waiting \(schedule.pending.count)/\(PetAnimationSchedule.pendingCapacity)"
    }

    @ViewBuilder
    private func surface(_ name: String, _ schedule: PetAnimationSchedule?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: name)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            if let schedule {
                line("Now: \(Self.describe(schedule.current, now: now) ?? "resting (no animation)")",
                     style: schedule.current == nil ? Theme.textTertiary : Theme.textPrimary)
                if let underlying = schedule.underlying {
                    line("Then (if still valid): \(Self.describe(underlying, now: now) ?? "")", style: Theme.textSecondary)
                }
                if let note = schedule.note {
                    line(note, style: Theme.textTertiary)
                }
                line("Playing \(schedule.playingCount)/\(PetAnimationSchedule.playingCapacity) · waiting \(schedule.pending.count)/\(PetAnimationSchedule.pendingCapacity) (Copilot \(schedule.pendingCopilot))",
                     style: Theme.textSecondary)
                if !schedule.pending.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(schedule.pending.enumerated()), id: \.offset) { index, item in
                                Text(verbatim: "\(index + 1). \(Self.describe(item, now: now))")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Theme.textSecondary)
                                    .monospacedDigit()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(4)
                    }
                    .frame(maxHeight: Self.listHeight)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.background.opacity(0.6)))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.stroke, lineWidth: 1))
                    .accessibilityLabel("\(name) waiting animations, in order")
                }
                ForEach(Array(schedule.paused.enumerated()), id: \.offset) { _, item in
                    line("Paused: \(item.title) (\(item.source.label)) — \(item.note)", style: Theme.textSecondary)
                }
                if let next = schedule.next {
                    line(next, style: Theme.textTertiary)
                }
            } else {
                line("Not shown.", style: Theme.textTertiary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func line(_ text: String, style: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5))
            .foregroundStyle(style)
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Title, source, elapsed time and planned end of the animation set now.
    static func describe(_ entry: PetAnimationSchedule.Entry?, now: Date) -> String? {
        guard let entry else { return nil }
        var parts = ["\(entry.title) — \(entry.source.label)"]
        if let start = entry.startedAt { parts.append("\(seconds(now.timeIntervalSince(start))) elapsed") }
        switch entry.kind {
        case .continuous:
            if let end = entry.endsAt {
                parts.append("this pose ends in \(seconds(end.timeIntervalSince(now))) unless new activity for it (another current pose or rest follows; not idle)")
            } else if let note = entry.endNote {
                parts.append(note)
            }
        case .finite, .locomotion:
            if let end = entry.endsAt {
                parts.append("ends in \(seconds(end.timeIntervalSince(now))) (planned \(entry.startedAt.map { seconds(end.timeIntervalSince($0)) } ?? "–"))")
            } else if let note = entry.endNote {
                parts.append(note)
            }
        }
        return parts.joined(separator: " · ")
    }

    /// One waiting animation: title, source, time waited, start and limit.
    static func describe(_ item: PetAnimationSchedule.Pending, now: Date) -> String {
        var parts = ["\(item.title) — \(item.source.label)"]
        if let queued = item.queuedAt { parts.append("waiting \(seconds(now.timeIntervalSince(queued)))") }
        if let notBefore = item.notBefore, notBefore > now {
            parts.append("starts in \(seconds(notBefore.timeIntervalSince(now))) at the earliest")
        }
        if let expires = item.expiresAt { parts.append("expires in \(seconds(expires.timeIntervalSince(now)))") }
        return parts.joined(separator: " · ")
    }

    static func seconds(_ interval: TimeInterval) -> String {
        guard interval.isFinite else { return "–" }
        let value = Int(max(0, interval).rounded())
        return value < 120 ? "\(value) s" : "\(value / 60) min \(value % 60) s"
    }
}
