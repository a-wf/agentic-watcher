import CAMCore
import SwiftUI

/// The Pets page "Activity log" (under Actions): the memory-only
/// `PetActivityLogStore` history, newest first, in a bounded-height
/// scrolling list that updates while open. Text comes only from the
/// entries' fixed enums (no prompt, model text, name, path or identifier).
/// Clear empties this list only.
struct PetActivityLogSection: View {
    @ObservedObject var store: PetActivityLogStore

    static let listHeight: CGFloat = 200

    var body: some View {
        let entries = store.log.entries
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Activity log")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text(verbatim: "\(entries.count) of \(PetActivityLog.capacity)")
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityLabel("\(entries.count) of at most \(PetActivityLog.capacity) entries")
                Button("Clear") { store.clearEntries() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .disabled(entries.isEmpty)
                    .help("Clears this list only.")
                    .accessibilityHint("Clears the activity log only. Pets, settings and watcher data are not changed, and cleared events are not added again.")
            }
            if entries.isEmpty {
                Text("Nothing logged yet. Fresh Copilot activity seen while the app runs (with a sub-agent's anonymous type: review, plan/test or other/unknown), the pet's reactions to it, local-model choices, resting animations and spontaneous gestures, walks, Actions moves, and the pet's replies to your pointer and clicks on the desktop pet (wave, jump, Oops) appear here, each labelled by origin. Earlier history is never added.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(entries.reversed()) { entry in
                            row(entry)
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                }
                .frame(height: Self.listHeight)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.background.opacity(0.6)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.stroke, lineWidth: 1))
            }
            Text("Newest first, memory only (at most \(PetActivityLog.capacity) entries, gone when the app quits; never saved or sent). “Applied” means set on that pet's state, not proof it was drawn. Links (#) point only to observations still listed; events the watcher dropped before the app read them are counted, not listed.")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pet activity log")
    }

    private func row(_ entry: PetActivityLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(entry.at, format: .dateTime.hour().minute().second())
                    .monospacedDigit()
                Text(verbatim: "#\(entry.sequence)")
                    .monospacedDigit()
                Text(verbatim: "· \(entry.surface.label) · \(entry.origin.label) · \(entry.stage.label)")
                    .lineLimit(1)
            }
            .font(.system(size: 9.5))
            .foregroundStyle(Theme.textTertiary)
            Text(verbatim: entry.event.title)
                .font(.system(size: 11))
                .foregroundStyle(entry.stage == .suppressed || entry.stage == .notSampled
                                 ? Theme.textSecondary : Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: entry.event.detail)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let links = Self.linkText(entry) {
                Text(verbatim: links)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityText(entry))
    }

    /// Fixed link wording; nil when the entry concerns no live event.
    static func linkText(_ entry: PetActivityLogEntry) -> String? {
        let listed = entry.links.map { "#\($0)" }.joined(separator: ", ")
        switch (entry.links.isEmpty, entry.unlinkedSources) {
        case (true, 0): return nil
        case (true, let missing):
            return missing == 1 ? "Its observed event is no longer listed." : "Its \(missing) observed events are no longer listed."
        case (false, 0): return "From \(listed)."
        case (false, let missing): return "From \(listed) (and \(missing) no longer listed)."
        }
    }

    static func accessibilityText(_ entry: PetActivityLogEntry) -> String {
        let time = entry.at.formatted(date: .omitted, time: .standard)
        var parts = [
            "Entry \(entry.sequence), \(time)", entry.surface.label, entry.origin.label, entry.stage.label,
            entry.event.title, entry.event.detail
        ]
        if let links = linkText(entry) { parts.append(links) }
        return parts.joined(separator: ". ")
    }
}
