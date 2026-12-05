import CAMCore
import SwiftUI

/// Per-source coverage and freshness. Content-free: counts and states only.
struct CoverageCard: View {
    let snapshot: MonitorSnapshot
    @Binding var expanded: Bool
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Button { expanded.toggle() } label: {
                    HStack {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                        SectionTitle(text: L("Sources & coverage"))
                        CoverageBadge(level: snapshot.overallCoverage)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? L("Expanded") : L("Collapsed"))

                ForEach(snapshot.coverage) { source in
                    SourceRow(source: source, expanded: expanded)
                }
                SavedNamesRow(status: snapshot.savedNames)

                if expanded {
                    Text(L("Source schemas are candidate mappings from public SDK/OpenTelemetry documentation and are not verified against local files. Unrecognized shapes are counted, never guessed. No hierarchy or status is inferred from timing, names, or order."))
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: L("Last pass took {0} ms · record bound {1} · backfill window {2} d",
                                     String(format: "%.0f", snapshot.passDuration * 1000),
                                     Format.bytes(Int64(snapshot.settings.maxRecordBytes)), snapshot.settings.backfillWindowDays))
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }
}

private struct SourceRow: View {
    let source: SourceCoverage
    let expanded: Bool
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared

    var body: some View {
        let presentation = CoveragePresentation(source: source)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: Theme.symbol(for: source.level))
                    .foregroundStyle(Theme.color(for: source.level))
                    .accessibilityHidden(true)
                Text(source.kind == .otel ? L("Telemetry") : LD(source.kind.displayName))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .help(source.kind == .otel ? L("OpenTelemetry chat span source") : LD(source.kind.displayName))
                Spacer()
                Text(LD(source.level.rawValue))
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
            .accessibilityElement(children: .combine)

            if source.rootStatus == .available {
                Text(verbatim: summary)
                    .font(.system(size: 10, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let history = presentation.neutralHistory {
                Label(L("Outside history window"), systemImage: "clock")
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                Text(verbatim: history)
                    .font(.system(size: 9.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !presentation.warningReasons.isEmpty {
                Text(L("Skipped or incomplete data"))
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.warning)
                ForEach(presentation.warningReasons, id: \.self) { reason in
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if expanded {
                Text(verbatim: source.kind.displayRoot)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
            }
            if expanded && source.rootStatus == .available {
                Text(verbatim: details)
                    .font(.system(size: 9.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if !source.rejected.isEmpty {
                    Text(verbatim: L("Refused: ") + source.rejected.sorted { $0.key.rawValue < $1.key.rawValue }
                        .map { "\(LD($0.key.displayText)) ×\($0.value)" }.joined(separator: ", "))
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var summary: String {
        var parts = [L("{0} of {1} read", source.filesTracked, Format.counted(source.filesDiscovered, "file"))]
        parts.append(L("{0} of {1}", Format.bytes(source.committedBytes), Format.bytes(source.totalBytes)))
        if source.pendingBackfillBytes > 0 { parts.append(L("{0} pending", Format.bytes(source.pendingBackfillBytes))) }
        return parts.joined(separator: " · ")
    }

    private var details: String {
        let c = source.counters
        var lines = [
            L("records {0} · recognized {1} · blank {2}", c.records, c.recognized, c.blank),
            L("malformed {0} · non-object {1} · oversize {2} · unrecognized {3}", c.malformed, c.nonObject, c.oversize, c.unrecognized),
            L("missing id {0} · usage facts {1}", c.missingIdentifier, c.usageFacts)
        ]
        switch source.kind {
        case .sessionEvents:
            lines.append(L("sub-agent lifecycle records {0} · dirs without events.jsonl {1}", c.lifecycle, source.directoriesWithoutEventsFile))
        case .otel:
            lines.append(L("non-chat usage ignored {0} · duplicate spans {1} · metrics/logs ignored {2}", c.nonChatUsageIgnored, c.duplicates, c.ignoredTelemetry))
        }
        if source.ignoredEntries > 0 { lines.append(L("other entries ignored {0}", source.ignoredEntries)) }
        return lines.joined(separator: "\n")
    }
}

/// Optional saved session names (`~/.copilot-sessions`). Counts and fixed
/// reasons only; names, session IDs and paths are never shown here. Does not
/// affect the ingestion coverage badge.
private struct SavedNamesRow: View {
    let status: SavedNamesStatus
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: status.isDegraded ? "exclamationmark.circle" : "tag")
                    .foregroundStyle(status.isDegraded ? Theme.warning : Theme.textTertiary)
                    .accessibilityHidden(true)
                Text(L("Saved session names")).font(.system(size: 11, weight: .semibold, design: .rounded))
                Text(verbatim: SavedNamesStatus.displayPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
            }
            Text(verbatim: LD(status.displayText))
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Bounded, clamped settings. Changes apply from the next pass.
struct SettingsCard: View {
    @ObservedObject var model: AppModel
    @Binding var expanded: Bool
    @State private var confirmingReset = false

    private static let recordBounds = [64 << 10, 256 << 10, 1 << 20, 4 << 20, 16 << 20]
    private static let passBudgets = [4 << 20, 16 << 20, 64 << 20, 256 << 20]
    private static let windows = [1, 7, 14, 30, 90, 180, 365]
    /// Collector journal-scan fallback (file events still trigger passes at
    /// once); unrelated to pet cue timing. A stored value outside this list
    /// is still shown and kept (see `picker`).
    private static let polls = [2, 5, 6, 10, 30, 60, 300]
    private static let retentions = [30, 90, 180, 365, 730]

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Button { expanded.toggle() } label: {
                    HStack {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                        SectionTitle(text: L("Settings"))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? L("Expanded") : L("Collapsed"))

                if expanded {
                    // General: interface language. Each choice is shown in
                    // its own language; switching applies at once.
                    Text(L("General"))
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                    HStack {
                        Text(verbatim: L("Language") + (model.appLanguage == .english ? "" : " · Language"))
                            .font(.system(size: 11, design: .rounded))
                        Spacer()
                        Picker(L("Language"), selection: $model.appLanguage) {
                            ForEach(AppLanguage.allCases, id: \.self) { choice in
                                Text(verbatim: choice.nativeName).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 180)
                    }
                    .help(L("Interface language for the whole app (popup, pets, menu bar). Applies right away and is remembered; monitoring is not affected. Session titles, model names, paths and exports are never translated."))
                    Divider()
                    HStack {
                        Text(L("Menu bar shows")).font(.system(size: 11, design: .rounded))
                        Spacer()
                        Picker(L("Menu bar shows"), selection: $model.menuBarDisplay) {
                            ForEach(MenuBarDisplay.allCases, id: \.self) { choice in
                                Text(L(choice.label)).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 180)
                    }
                    .help(L("Main session count (default), or today's tokens and cost for the local calendar day, shown exactly as in the popup header's Today summary (even when the header shows Month). Applies right away and is remembered."))
                    Toggle(L("Menu bar icon only"), isOn: $model.iconOnly)
                        .font(.system(size: 11, design: .rounded))
                        .help(L("Hide the menu bar text (the session count and coverage dot, or today's tokens and cost); details remain in the menu bar help and accessibility label."))
                    picker(L("Polling fallback"), value: model.settings.pollIntervalSeconds, options: Self.polls, label: { L("{0} s", $0) }) { v in
                        model.updateSettings { $0.pollIntervalSeconds = v }
                    }
                    picker(L("Backfill window"), value: model.settings.backfillWindowDays, options: Self.windows, label: { L("{0} d", $0) }) { v in
                        model.updateSettings { $0.backfillWindowDays = v }
                    }
                    picker(L("Record size bound"), value: model.settings.maxRecordBytes, options: Self.recordBounds, label: { Format.bytes(Int64($0)) }) { v in
                        model.updateSettings { $0.maxRecordBytes = v }
                    }
                    picker(L("Read budget per pass"), value: model.settings.maxBytesPerPass, options: Self.passBudgets, label: { Format.bytes(Int64($0)) }) { v in
                        model.updateSettings { $0.maxBytesPerPass = v }
                    }
                    picker(L("History retention"), value: model.settings.retentionDays, options: Self.retentions, label: { L("{0} d", $0) }) { v in
                        model.updateSettings { $0.retentionDays = v }
                    }
                    Text(L("Retention is never shorter than the backfill window. Records over the size bound are skipped and counted. Stored: aggregates and read cursors only, in ~/Library/Application Support/CopilotAgentsMonitoring (owner-only). Source files are never modified."))
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if confirmingReset {
                            Text(L("Delete stored history and cursors?"))
                                .font(.system(size: 10.5, design: .rounded))
                            Spacer()
                            Button(L("Cancel")) { confirmingReset = false }
                            Button(L("Delete")) {
                                confirmingReset = false
                                model.resetHistory()
                            }
                        } else {
                            Button(L("Reset stored history…")) { confirmingReset = true }
                        }
                    }
                    .buttonStyle(.borderless)
                    Divider()
                    VersionUpdatesSection()
                }
            }
        }
    }

    private func picker(
        _ title: String,
        value: Int,
        options: [Int],
        label: @escaping (Int) -> String,
        set: @escaping (Int) -> Void
    ) -> some View {
        let all = options.contains(value) ? options : (options + [value]).sorted()
        return HStack {
            Text(title).font(.system(size: 11, design: .rounded))
            Spacer()
            Picker(title, selection: Binding(get: { value }, set: set)) {
                ForEach(all, id: \.self) { option in
                    Text(label(option)).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 120)
        }
    }
}
