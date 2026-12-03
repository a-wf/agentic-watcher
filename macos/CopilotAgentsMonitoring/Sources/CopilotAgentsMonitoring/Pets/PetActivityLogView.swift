import AppKit
import CAMCore
import SwiftUI
import UniformTypeIdentifiers

/// The Pets page "Activity history" (under Actions): the memory-only
/// `PetActivityLogStore` history, newest first, in a bounded-height
/// scrolling list that updates while open, inside a collapsible group
/// (collapsed at first; collapsing only hides it — logging continues and
/// nothing is cleared). Text comes only from the entries' fixed enums (no
/// prompt, model text, name, path or identifier). Clear empties this list
/// only. Export writes the current history as JSON or CSV only when you
/// press it, to the file you choose (`PetActivityLogExport`); nothing is
/// saved automatically.
struct PetActivityLogSection: View {
    @ObservedObject var store: PetActivityLogStore
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    @State private var isExpanded = false
    @State private var exportMessage: String?

    static let listHeight: CGFloat = 200

    var body: some View {
        let entries = store.log.entries
        DisclosureGroup(isExpanded: $isExpanded) {
            content(entries)
                .padding(.top, 4)
        } label: {
            HStack(spacing: 8) {
                Text(L("Activity history"))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text(verbatim: L("{0} of {1}", entries.count, PetActivityLog.capacity))
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .monospacedDigit()
                    .accessibilityLabel(L("{0} of at most {1} entries", entries.count, PetActivityLog.capacity))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Pet activity history"))
    }

    @ViewBuilder
    private func content(_ entries: [PetActivityLogEntry]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button(L("Export JSON…")) { export(.json) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .disabled(entries.isEmpty)
                    .help(L("Saves the current history as JSON to a file you choose."))
                    .accessibilityHint(L("Saves the listed history entries, anonymous categories and times only, to a JSON file you choose. Nothing is saved automatically."))
                Button(L("Export CSV…")) { export(.csv) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .disabled(entries.isEmpty)
                    .help(L("Saves the current history as CSV to a file you choose."))
                    .accessibilityHint(L("Saves the listed history entries, anonymous categories and times only, to a CSV file you choose. Nothing is saved automatically."))
                Spacer(minLength: 4)
                Button(L("Clear")) { store.clearEntries() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .disabled(entries.isEmpty)
                    .help(L("Clears this list only."))
                    .accessibilityHint(L("Clears the activity log only. Pets, settings and watcher data are not changed, and cleared events are not added again."))
            }
            if let exportMessage {
                // Stored in English; shown in the interface language.
                Text(verbatim: LD(exportMessage))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if entries.isEmpty {
                Text(L("Nothing logged yet. Fresh Copilot activity seen while the app runs (with a sub-agent's anonymous type: review, plan/test or other/unknown), the pet's reactions to it, local-model choices, resting animations and spontaneous gestures, walks, Actions moves, and the pet's replies to your pointer and clicks on the desktop pet (wave, jump, Oops) appear here, each labelled by origin. Earlier history is never added."))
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
            Text(L("Newest first, memory only (at most {0} entries, gone when the app quits; never sent, and saved only when you export it). “Applied” means set on that pet's state, not proof it was drawn. Links (#) point only to observations still listed; events the watcher dropped before the app read them are counted, not listed.", PetActivityLog.capacity))
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private enum ExportFormat {
        case json, csv
    }

    /// Takes the history as it is now, asks where to save it, and writes it
    /// only to that file (atomically). Cancelling writes nothing.
    private func export(_ format: ExportFormat) {
        let entries = store.log.entries
        let exportedAt = Date()
        let data: Data
        do {
            switch format {
            case .json: data = try PetActivityLogExport.json(entries, exportedAt: exportedAt)
            case .csv: data = Data(PetActivityLogExport.csv(entries).utf8)
            }
        } catch {
            exportMessage = "The history could not be prepared for export."
            return
        }
        let panel = NSSavePanel()
        panel.title = L("Export Pet Activity History")
        panel.prompt = L("Export")
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [format == .json ? .json : .commaSeparatedText]
        panel.nameFieldStringValue = "pet-activity-history.\(format == .json ? "json" : "csv")"
        // A menu-bar app is usually inactive: bring the panel forward.
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
                exportMessage = "Exported \(entries.count) \(entries.count == 1 ? "entry" : "entries")."
            } catch {
                exportMessage = "The file could not be written."
            }
        }
    }

    private func row(_ entry: PetActivityLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(entry.at, format: .dateTime.hour().minute().second())
                    .monospacedDigit()
                Text(verbatim: "#\(entry.sequence)")
                    .monospacedDigit()
                Text(verbatim: "· \(LD(entry.surface.label)) · \(LD(entry.origin.label)) · \(LD(entry.stage.label))")
                    .lineLimit(1)
            }
            .font(.system(size: 9.5))
            .foregroundStyle(Theme.textTertiary)
            // The entry keeps its fixed English text (exports use it);
            // only the display is translated.
            Text(verbatim: LD(entry.event.title))
                .font(.system(size: 11))
                .foregroundStyle(entry.stage == .suppressed || entry.stage == .notSampled
                                 ? Theme.textSecondary : Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: LD(entry.event.detail))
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
            return missing == 1 ? L("Its observed event is no longer listed.") : L("Its {0} observed events are no longer listed.", missing)
        case (false, 0): return L("From {0}.", listed)
        case (false, let missing): return L("From {0} (and {1} no longer listed).", listed, missing)
        }
    }

    static func accessibilityText(_ entry: PetActivityLogEntry) -> String {
        let time = Localization.isEnglish
            ? entry.at.formatted(date: .omitted, time: .standard)
            : entry.at.formatted(Date.FormatStyle(date: .omitted, time: .standard).locale(Localization.formatLocale))
        var parts = [
            L("Entry {0}, {1}", entry.sequence, time), LD(entry.surface.label), LD(entry.origin.label), LD(entry.stage.label),
            LD(entry.event.title), LD(entry.event.detail)
        ]
        if let links = linkText(entry) { parts.append(links) }
        return parts.joined(separator: ". ")
    }
}
