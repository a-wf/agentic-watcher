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
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared

    static let listHeight: CGFloat = 160

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                surface(L("Desktop pet"), desktop)
                surface(L("Header pet"), header)
                Text(L("Only what each pet really holds is listed; nothing is predicted. Up to {0} animations of any origin wait besides the one playing, each at most {1} s. Copilot reactions go first: each Actions press, Oops or pointer request you make meanwhile keeps its own place and plays after them, in the order you made them. Copilot reactions keep all 50 places: if a newer one needs a place, your most recently requested waiting animation gives it up. A full list cannot all play within 60 s; overflowing, displaced or expired ones are recorded with their reason in the history below. Ongoing Copilot activity (Work, Review, Plan/Test, Input requested) is not a waiting slot: it loops while new evidence arrives within the evidence window. Each pet has its own list (the same reaction may wait on both).", PetAnimationSchedule.pendingCapacity, Int(PetVisualRhythm.maxQueueResidence)))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(L("Animation schedule"))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                Text(verbatim: L("Desktop: {0} · Header: {1}", Self.summary(desktop), Self.summary(header)))
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(L("Animation schedule. Desktop pet: {0}. Header pet: {1}.", Self.summary(desktop), Self.summary(header)))
        }
        .accessibilityElement(children: .contain)
    }

    /// "Work (Copilot sessions · Session log) · waiting 0/50", or "not shown".
    static func summary(_ schedule: PetAnimationSchedule?) -> String {
        guard let schedule else { return L("not shown") }
        let now = schedule.current.map { "\(LD($0.title)) (\(LD($0.source.label)))" } ?? L("resting")
        return L("{0} · waiting {1}/{2}", now, schedule.pending.count, PetAnimationSchedule.pendingCapacity)
    }

    @ViewBuilder
    private func surface(_ name: String, _ schedule: PetAnimationSchedule?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: name)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            if let schedule {
                line(L("Now: {0}", Self.describe(schedule.current, now: now) ?? L("resting (no animation)")),
                     style: schedule.current == nil ? Theme.textTertiary : Theme.textPrimary)
                if let underlying = schedule.underlying {
                    line(L("Then (if still valid): {0}", Self.describe(underlying, now: now) ?? ""), style: Theme.textSecondary)
                }
                if let note = schedule.note {
                    line(LD(note), style: Theme.textTertiary)
                }
                line(L("Playing {0}/{1} · waiting {2}/{3} (Copilot {4})", schedule.playingCount, PetAnimationSchedule.playingCapacity, schedule.pending.count, PetAnimationSchedule.pendingCapacity, schedule.pendingCopilot),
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
                    .accessibilityLabel(L("{0} waiting animations, in order", name))
                }
                ForEach(Array(schedule.paused.enumerated()), id: \.offset) { _, item in
                    line(L("Paused: {0} ({1}) — {2}", LD(item.title), LD(item.source.label), LD(item.note)), style: Theme.textSecondary)
                }
                if let next = schedule.next {
                    line(LD(next), style: Theme.textTertiary)
                }
            } else {
                line(L("Not shown."), style: Theme.textTertiary)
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
        var parts = ["\(LD(entry.title)) — \(LD(entry.source.label))"]
        if let start = entry.startedAt { parts.append(L("{0} elapsed", seconds(now.timeIntervalSince(start)))) }
        switch entry.kind {
        case .continuous:
            if let end = entry.endsAt {
                parts.append(L("this pose ends in {0} unless new activity for it (another current pose or rest follows; not idle)", seconds(end.timeIntervalSince(now))))
            } else if let note = entry.endNote {
                parts.append(LD(note))
            }
        case .finite, .locomotion:
            if let end = entry.endsAt {
                parts.append(L("ends in {0} (planned {1})", seconds(end.timeIntervalSince(now)), entry.startedAt.map { seconds(end.timeIntervalSince($0)) } ?? "–"))
            } else if let note = entry.endNote {
                parts.append(LD(note))
            }
        }
        return parts.joined(separator: " · ")
    }

    /// One waiting animation: title, source, time waited, start and limit.
    static func describe(_ item: PetAnimationSchedule.Pending, now: Date) -> String {
        var parts = ["\(LD(item.title)) — \(LD(item.source.label))"]
        if let queued = item.queuedAt { parts.append(L("waiting {0}", seconds(now.timeIntervalSince(queued)))) }
        if let notBefore = item.notBefore, notBefore > now {
            parts.append(L("starts in {0} at the earliest", seconds(notBefore.timeIntervalSince(now))))
        }
        if let expires = item.expiresAt { parts.append(L("expires in {0}", seconds(expires.timeIntervalSince(now)))) }
        return parts.joined(separator: " · ")
    }

    static func seconds(_ interval: TimeInterval) -> String {
        guard interval.isFinite else { return "–" }
        let value = Int(max(0, interval).rounded())
        return value < 120 ? "\(value) s" : L("{0} min {1} s", value / 60, value % 60)
    }
}
