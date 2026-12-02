import CAMCore
import SwiftUI

/// The header pet's latest actual scheduler state, handed to the Pets page
/// (the header keeps its rhythm in view state). Written by the header after
/// each of its own checks, cleared when it disappears; read on the Pets
/// page's existing one-second refresh. Not observed (writing never
/// re-renders anything) and memory only. The desktop pet's state is read
/// from `FloatingPetCoordinator.reactionQueueSnapshot(at:)` directly.
@MainActor
final class PetQueueBoard {
    /// Nil while the header pet is not shown.
    private(set) var header: PetReactionQueueSnapshot?

    init() {}

    func updateHeader(_ snapshot: PetReactionQueueSnapshot?) {
        header = snapshot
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

/// Pets page "Reaction queue": a read-only, collapsible (collapsed at
/// first) view of the *actual* finite reaction schedulers of the desktop pet
/// and the header pet, each shown separately (never added together):
/// pending X/50 and playing 0/1, the reaction playing, the waiting ones in
/// order with their animation, anonymous origin, wait so far and expiry.
/// Ongoing Copilot activity is shown on its own line: it is the looping
/// pose, never a queue slot. Collapsing only hides this view; scheduling
/// and logging continue and nothing is cleared.
struct PetReactionQueueSection: View {
    let desktop: PetReactionQueueSnapshot?
    let header: PetReactionQueueSnapshot?
    let presentation: PetActivityPresentation
    let now: Date
    @State private var isExpanded = false

    static let listHeight: CGFloat = 160

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                ongoing
                surface("Desktop pet", desktop)
                surface("Header pet", header)
                Text("Each pet has its own queue (the same reaction may wait on both). At most \(PetReactionQueueSnapshot.pendingCapacity) wait, each at most \(Int(PetVisualRhythm.maxQueueResidence)) s; with reactions of several seconds each, a full queue cannot all play before then — the rest expire and are listed under the history. Read only.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text("Reaction queue")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                Text(verbatim: "Desktop: \(Self.summary(desktop)) · Header: \(Self.summary(header))")
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Reaction queue. Desktop pet: \(Self.summary(desktop)). Header pet: \(Self.summary(header)).")
        }
        .accessibilityElement(children: .contain)
    }

    /// "pending X/50 · playing Y/1", or "not shown".
    static func summary(_ snapshot: PetReactionQueueSnapshot?) -> String {
        guard let snapshot else { return "not shown" }
        return "pending \(snapshot.pending.count)/\(PetReactionQueueSnapshot.pendingCapacity) · playing \(snapshot.playing == nil ? 0 : 1)/\(PetReactionQueueSnapshot.playingCapacity)"
    }

    private var ongoing: some View {
        let text: String
        if presentation.isActivity {
            let source = presentation.source.map { " · \($0.label)" } ?? ""
            text = "Ongoing (not a queue slot): \(presentation.headline) — \(presentation.state.displayName) row, looping while it lasts\(source)"
        } else {
            text = "Ongoing (not a queue slot): none"
        }
        return Text(verbatim: text)
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func surface(_ name: String, _ snapshot: PetReactionQueueSnapshot?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: "\(name): \(Self.summary(snapshot))")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            if let snapshot {
                if let playing = snapshot.playing {
                    Text(verbatim: "Playing: \(Self.describe(playing.event, row: playing.row)) — ends in \(Self.seconds(playing.endsAt.timeIntervalSince(now)))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Playing: nothing")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textTertiary)
                }
                if snapshot.pending.isEmpty {
                    Text("Waiting: none")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textTertiary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(snapshot.pending.enumerated()), id: \.offset) { index, item in
                                Text(verbatim: "\(index + 1). \(Self.describe(item.event, row: item.row)) — waiting \(Self.seconds(now.timeIntervalSince(item.queuedAt))), expires in \(Self.seconds(item.expiresAt.timeIntervalSince(now)))")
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
                    .accessibilityLabel("\(name) waiting reactions, in order")
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Animation row and anonymous origin (finite reactions are Copilot's).
    static func describe(_ event: PetExpressionEvent, row: PetAnimationState) -> String {
        "\(row.displayName) for “\(event.anonymousLabel)” (Copilot)"
    }

    static func seconds(_ interval: TimeInterval) -> String {
        guard interval.isFinite else { return "–" }
        return "\(Int(max(0, interval).rounded())) s"
    }
}
