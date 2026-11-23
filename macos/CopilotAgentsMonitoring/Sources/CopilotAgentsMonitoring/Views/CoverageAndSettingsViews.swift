import CAMCore
import SwiftUI

/// Per-source coverage and freshness. Content-free: counts and states only.
struct CoverageCard: View {
    let snapshot: MonitorSnapshot
    @Binding var expanded: Bool

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Button { expanded.toggle() } label: {
                    HStack {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").imageScale(.small)
                        SectionTitle(text: "Sources & coverage")
                        CoverageBadge(level: snapshot.overallCoverage)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                ForEach(snapshot.coverage) { source in
                    SourceRow(source: source, expanded: expanded)
                }
                SavedNamesRow(status: snapshot.savedNames)

                if expanded {
                    Text("Source schemas are candidate mappings from public SDK/OpenTelemetry documentation and are not verified against local files. Unrecognized shapes are counted, never guessed. No hierarchy or status is inferred from timing, names, or order.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: "Last pass took \(String(format: "%.0f", snapshot.passDuration * 1000)) ms · record bound \(Format.bytes(Int64(snapshot.settings.maxRecordBytes))) · backfill window \(snapshot.settings.backfillWindowDays) d")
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

    var body: some View {
        let presentation = CoveragePresentation(source: source)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: Theme.symbol(for: source.level))
                    .foregroundStyle(Theme.color(for: source.level))
                    .accessibilityHidden(true)
                Text(source.kind == .otel ? "Telemetry" : source.kind.displayName)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .help(source.kind == .otel ? "OpenTelemetry chat span source" : source.kind.displayName)
                Spacer()
                Text(source.level.rawValue)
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
                Label("Outside history window", systemImage: "clock")
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                Text(verbatim: history)
                    .font(.system(size: 9.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !presentation.warningReasons.isEmpty {
                Text("Skipped or incomplete data")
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
                    Text(verbatim: "Refused: " + source.rejected.sorted { $0.key.rawValue < $1.key.rawValue }
                        .map { "\($0.key.displayText) ×\($0.value)" }.joined(separator: ", "))
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var summary: String {
        var parts = ["\(source.filesTracked) of \(Format.counted(source.filesDiscovered, "file")) read"]
        parts.append("\(Format.bytes(source.committedBytes)) of \(Format.bytes(source.totalBytes))")
        if source.pendingBackfillBytes > 0 { parts.append("\(Format.bytes(source.pendingBackfillBytes)) pending") }
        return parts.joined(separator: " · ")
    }

    private var details: String {
        let c = source.counters
        var lines = [
            "records \(c.records) · recognized \(c.recognized) · blank \(c.blank)",
            "malformed \(c.malformed) · non-object \(c.nonObject) · oversize \(c.oversize) · unrecognized \(c.unrecognized)",
            "missing id \(c.missingIdentifier) · usage facts \(c.usageFacts)"
        ]
        switch source.kind {
        case .sessionEvents:
            lines.append("sub-agent lifecycle records \(c.lifecycle) · dirs without events.jsonl \(source.directoriesWithoutEventsFile)")
        case .otel:
            lines.append("non-chat usage ignored \(c.nonChatUsageIgnored) · duplicate spans \(c.duplicates) · metrics/logs ignored \(c.ignoredTelemetry)")
        }
        if source.ignoredEntries > 0 { lines.append("other entries ignored \(source.ignoredEntries)") }
        return lines.joined(separator: "\n")
    }
}

/// Optional saved session names (`~/.copilot-sessions`). Counts and fixed
/// reasons only; names, session IDs and paths are never shown here. Does not
/// affect the ingestion coverage badge.
private struct SavedNamesRow: View {
    let status: SavedNamesStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: status.isDegraded ? "exclamationmark.circle" : "tag")
                    .foregroundStyle(status.isDegraded ? Theme.warning : Theme.textTertiary)
                    .accessibilityHidden(true)
                Text("Saved session names").font(.system(size: 11, weight: .semibold, design: .rounded))
                Text(verbatim: SavedNamesStatus.displayPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
            }
            Text(verbatim: status.displayText)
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
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").imageScale(.small)
                        SectionTitle(text: "Settings")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if expanded {
                    HStack {
                        Text("Menu bar shows").font(.system(size: 11, design: .rounded))
                        Spacer()
                        Picker("Menu bar shows", selection: $model.menuBarDisplay) {
                            ForEach(MenuBarDisplay.allCases, id: \.self) { choice in
                                Text(choice.label).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 180)
                    }
                    .help("Main session count (default), or today's tokens and cost for the local calendar day, shown exactly as in the popup header's Today summary (even when the header shows Month). Applies right away and is remembered.")
                    Toggle("Menu bar icon only", isOn: $model.iconOnly)
                        .font(.system(size: 11, design: .rounded))
                        .help("Hide the menu bar text (the session count and coverage dot, or today's tokens and cost); details remain in the menu bar help and accessibility label.")
                    Toggle("RTK diagnostics card (Tokens › Home)", isOn: $model.rtkDiagnosticsEnabled)
                        .font(.system(size: 11, design: .rounded))
                        .help("Optional card with RTK's global command-tracking summary. Off by default; enabling it runs nothing. RTK runs only when you approve it and press Refresh RTK on the card, and may then create or modify its own database. Agentic Watcher works without RTK.")
                    Toggle("copilot-s RTK per-launch card (Tokens › Home)", isOn: $model.copilotSRTKExportEnabled)
                        .font(.system(size: 11, design: .rounded))
                        .help("Optional, independent of the global RTK card. While on (including at app start), reads only \(CopilotSRTKExport.displayPath), which copilot-s --rtk launches update automatically: right away, when it changes and at least every \(Int(CopilotSRTKExportMonitor.defaultPollInterval)) s. While off, nothing there is read. Runs nothing. Sessions get an RTK badge only when a current publication proves the link.")
                    picker("Polling fallback", value: model.settings.pollIntervalSeconds, options: Self.polls, label: { "\($0) s" }) { v in
                        model.updateSettings { $0.pollIntervalSeconds = v }
                    }
                    picker("Backfill window", value: model.settings.backfillWindowDays, options: Self.windows, label: { "\($0) d" }) { v in
                        model.updateSettings { $0.backfillWindowDays = v }
                    }
                    picker("Record size bound", value: model.settings.maxRecordBytes, options: Self.recordBounds, label: { Format.bytes(Int64($0)) }) { v in
                        model.updateSettings { $0.maxRecordBytes = v }
                    }
                    picker("Read budget per pass", value: model.settings.maxBytesPerPass, options: Self.passBudgets, label: { Format.bytes(Int64($0)) }) { v in
                        model.updateSettings { $0.maxBytesPerPass = v }
                    }
                    picker("History retention", value: model.settings.retentionDays, options: Self.retentions, label: { "\($0) d" }) { v in
                        model.updateSettings { $0.retentionDays = v }
                    }
                    Text("Retention is never shorter than the backfill window. Records over the size bound are skipped and counted. Stored: aggregates and read cursors only, in ~/Library/Application Support/CopilotAgentsMonitoring (owner-only). Source files are never modified.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if confirmingReset {
                            Text("Delete stored history and cursors?")
                                .font(.system(size: 10.5, design: .rounded))
                            Spacer()
                            Button("Cancel") { confirmingReset = false }
                            Button("Delete") {
                                confirmingReset = false
                                model.resetHistory()
                            }
                        } else {
                            Button("Reset stored history…") { confirmingReset = true }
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
