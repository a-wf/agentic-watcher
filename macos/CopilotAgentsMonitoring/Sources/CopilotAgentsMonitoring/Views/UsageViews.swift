import CAMCore
import SwiftUI

/// Diagnostics: today's usage from the other (non-usage-record) sources,
/// one block per basis. Bases are never summed together and never added to
/// the shared usage-record accounting (`TodayUsageCard`). Shown inside
/// `UsageDiagnosticsCard`.
struct LegacyBasesDiagnostics: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let snapshot: MonitorSnapshot

    private var measured: [UsageLine] { snapshot.todayPerCall.filter { $0.basis == .otelChatSpan } }
    private var eventCalls: [UsageLine] { snapshot.todayPerCall.filter { $0.basis == .eventAssistantUsage } }
    private var otelRootAvailable: Bool {
        snapshot.coverage.first { $0.kind == .otel }?.rootStatus == .available
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionTitle(text: L("Today · diagnostic sources"))
                CoverageBadge(level: snapshot.overallCoverage)
            }
            HStack(alignment: .top, spacing: 10) {
                BasisBlock(
                    title: L("Measured"),
                    subtitle: L("chat spans"),
                    tint: Theme.measured,
                    totals: merged(measured),
                    emptyText: otelRootAvailable ? L("No measured usage today") : L("Telemetry root not present · unavailable")
                )
                .help(L("Measured basis: OpenTelemetry chat span source; never added to source-reported bases."))
                BasisBlock(
                    title: L("Event log"),
                    subtitle: "assistant.usage",
                    tint: Theme.reported,
                    totals: merged(eventCalls),
                    emptyText: L("No assistant.usage events today")
                )
                .help(L("Event-log basis: assistant.usage events; diagnostic only, not the usage-record accounting."))
            }
            HStack(spacing: 6) {
                Image(systemName: "person.2.wave.2").foregroundStyle(Theme.reported)
                Text(L("Sub-agent self-reports today:"))
                    .foregroundStyle(Theme.textSecondary)
                Text(verbatim: snapshot.todaySubagentSelfReported.isUnknown
                     ? L("none reported")
                     : L("{0} tokens · {1}", Format.tokens(snapshot.todaySubagentSelfReported.sum), Format.counted(snapshot.todaySubagentSelfReported.known, "agent run")))
                    .monospacedDigit()
            }
            .font(.system(size: 11, design: .rounded))
            .accessibilityElement(children: .combine)

            let models = (measured + eventCalls).filter { $0.model != nil || $0.totals.facts > 0 }
            if !models.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(models) { line in
                        ModelUsageRow(line: line)
                    }
                }
            }
            Text(L("Diagnostic totals per basis are shown separately, never added together or to the usage-record totals. “—” means not reported; * means only some records reported the field. Cache and reasoning are shown as reported, not added to input/output."))
                .font(.system(size: 9.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func merged(_ lines: [UsageLine]) -> UsageTotals {
        var totals = UsageTotals()
        for line in lines { totals.merge(line.totals) }
        return totals
    }
}

private struct BasisBlock: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let title: String
    let subtitle: String
    let tint: Color
    let totals: UsageTotals
    let emptyText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(title).font(.system(size: 11, weight: .semibold, design: .rounded))
                Text(subtitle).font(.system(size: 10, design: .rounded)).foregroundStyle(Theme.textTertiary)
            }
            if totals.facts == 0 {
                Text(emptyText)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    BigNumber(label: L("in"), value: Format.stat(totals.input, facts: totals.facts), tint: tint)
                    BigNumber(label: L("out"), value: Format.stat(totals.output, facts: totals.facts), tint: tint)
                }
                Text(verbatim: L("{0} · cache read {1} · cache write {2} · reasoning {3}", Format.counted(totals.facts, "call"), Format.stat(totals.cacheRead, facts: totals.facts), Format.stat(totals.cacheWrite, facts: totals.facts), Format.stat(totals.reasoning, facts: totals.facts)))
                    .font(.system(size: 9.5, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(tint.opacity(0.18), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(totals.facts == 0 ? "\(title), \(subtitle): \(emptyText)" : L("{0}, {1}: input {2}, output {3}, {4}", title, subtitle, Format.statAccessibility(totals.input, facts: totals.facts), Format.statAccessibility(totals.output, facts: totals.facts), Format.counted(totals.facts, "call")))
    }
}

private struct BigNumber: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let label: String
    let value: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: value)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
            Text(label)
                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        }
    }
}

struct ModelUsageRow: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let line: UsageLine

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: line.basis.isMeasured ? "gauge.with.dots.needle.33percent" : "doc.text")
                .imageScale(.small)
                .foregroundStyle(Theme.color(for: line.basis))
                .accessibilityHidden(true)
            Text(verbatim: line.model ?? L("model not reported"))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(line.model == nil ? Theme.textTertiary : Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(Format.basisName(line.basis))
                .font(.system(size: 9.5, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
                .help(line.basis == .otelChatSpan ? L("OpenTelemetry chat span source ({0})", line.basis.rawValue) : LD(line.basis.displayName))
            Spacer(minLength: 4)
            Text(verbatim: L("in {0} · out {1}", Format.stat(line.totals.input, facts: line.totals.facts), Format.stat(line.totals.output, facts: line.totals.facts)))
                .font(.system(size: 10.5, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Theme.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct CoverageBadge: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let level: CoverageLevel

    var body: some View {
        Chip(text: L("Coverage: {0}", LD(level.rawValue)), symbol: Theme.symbol(for: level), tint: Theme.color(for: level))
            .help(L("Partial can reflect deliberate history-window exclusions as well as skipped or incomplete data. Complete means every discovered file in scope was read to its end with nothing skipped or excluded; it does not mean the source logs every event."))
    }
}

/// Diagnostics: 14-day measured usage (OTel input + output where reported).
/// Not the usage-record history (`AccountingHistoryStrip`).
struct HistoryStrip: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let days: [DailyUsage]
    @State private var selectedDay: Date?

    var body: some View {
        // Saturating, so a pathological total can never wrap negative.
        let values = days.map { HistoryDayPresentation(totals: $0.measured).knownValue }
        let peak = max(values.max() ?? 0, 1)
        let anyMeasured = days.contains { $0.measured.facts > 0 }
        Group {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("OTel measured · last 14 days (diagnostic)"), trailing: anyMeasured ? L("in + out, local days") : nil)
                if anyMeasured {
                    HStack(alignment: .bottom, spacing: 4) {
                        ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                            let value = values[index]
                            let detail = HistoryDayPresentation(totals: day.measured)
                            Button {
                                selectedDay = day.id
                            } label: {
                                VStack(spacing: 3) {
                                    ZStack(alignment: .bottom) {
                                        RoundedRectangle(cornerRadius: 3).fill(Theme.surfaceRaised).frame(height: 48)
                                        if detail.hasFacts && (!day.measured.input.isUnknown || !day.measured.output.isUnknown) {
                                            RoundedRectangle(cornerRadius: 3)
                                                .fill(Theme.measured.opacity(index == days.count - 1 ? 1 : 0.7))
                                                .frame(height: max(2, 48 * CGFloat(Double(value) / Double(peak))))
                                        }
                                        Text(detail.marker)
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(Theme.textPrimary)
                                            .frame(maxHeight: .infinity, alignment: .top)
                                    }
                                    Text(Format.dayLabel(day.day))
                                        .font(.system(size: 8.5, design: .rounded))
                                        .foregroundStyle(Theme.textTertiary)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .frame(maxWidth: .infinity)
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(selectedDay == day.id ? Theme.measured : Color.clear))
                            .help(historyDetails(day, detail: detail))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(Format.date(day.day)): \(detail.accessibility)")
                            .accessibilityHint(L("Show day details"))
                            .accessibilityAddTraits(selectedDay == day.id ? .isSelected : [])
                        }
                    }
                    Text(L("Select a day for details · — no data · ? unknown · 0 known zero · * partial"))
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let day = days.first(where: { $0.id == selectedDay }) {
                        Text(verbatim: historyDetails(day, detail: HistoryDayPresentation(totals: day.measured)))
                            .font(.system(size: 10.5, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                } else {
                    Text(L("No OpenTelemetry measured usage recorded in this window."))
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .help(L("Measured usage: OpenTelemetry chat span source. Input and output only where reported; separate from source-reported usage."))
        }
    }

    private func historyDetails(_ day: DailyUsage, detail: HistoryDayPresentation) -> String {
        var parts = [Format.date(day.day), detail.summary]
        if let caveat = detail.caveat { parts.append(caveat) }
        return parts.joined(separator: " · ")
    }
}

/// Diagnostics: measured usage that cannot be placed under a listed session.
struct UnmatchedUsageCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let lines: [UsageLine]
    @State private var expanded = false

    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("These OpenTelemetry measured calls (diagnostic) have no session ID, or an ID that does not match a listed session. They cannot safely be assigned to a session; totals remain separate."))
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup(isExpanded: $expanded) {
                    ForEach(lines) { line in
                        HStack(spacing: 6) {
                            Text(verbatim: line.sessionKey.map { L("key {0}", Format.shortKey($0)) } ?? L("unattributed"))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Theme.textTertiary)
                                .frame(width: 92, alignment: .leading)
                            ModelUsageRow(line: line)
                        }
                    }
                } label: {
                    Text(verbatim: L("Unmatched OTel measured usage · {0}", Format.counted(lines.count, "group")))
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .help(L("OpenTelemetry chat span source; these groups remain separate from session usage."))
                }
            }
        }
    }
}
