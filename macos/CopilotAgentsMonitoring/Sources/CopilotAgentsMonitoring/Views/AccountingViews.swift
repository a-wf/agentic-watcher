import CAMCore
import SwiftUI

// Agents-tab views of the shared usage-record accounting frame
// (`AppModel.accounting`). Same source, period bounds, token totals, costs,
// formatters and qualifiers as the header and the Tokens tab; other usage
// sources are shown only in `UsageDiagnosticsCard`, never added here.

/// Footnote shared by the canonical Agents-tab usage views.
enum AccountingCopy {
    static var basis: String { L("Usage records (session.usage_record), the same accounting as the header and the Tokens tab.") }
    static var tokens: String { L("Tokens = input + output; cache and reasoning are part of those counts, never added again. * = only some calls reported the field; — = not reported.") }
    static var unavailable: String { L("Usage records unavailable: stored aggregates could not be read.") }
    static var loading: String { L("Loading usage records…") }
}

/// Today (usage-record basis): exactly the header's Today and the Tokens
/// tab's Day projection of the same frame.
struct TodayUsageCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let frame: AccountingFrame?
    let unavailable: Bool
    /// Keys of the sessions listed on the Agents tab. Usage of other
    /// sessions stays in Today's totals and is never re-attributed.
    let listedSessionKeys: Set<String>

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(text: L("Today"), trailing: L("usage records"))
                if let frame {
                    content(frame.today, frame: frame)
                } else {
                    AccountingPlaceholder(unavailable: unavailable)
                }
                Text(verbatim: AccountingCopy.basis + " " + AccountingCopy.tokens)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func content(_ usage: TokenUsageSnapshot, frame: AccountingFrame) -> some View {
        AccountingLaneNote(lane: usage.lane)
        if usage.totals.calls == 0 {
            Text(verbatim: usage.hasAnyData ? L("No usage records today.") : L("No usage records retained yet."))
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
        } else {
            AccountingTotals(counts: usage.totals, cost: usage.cost, updatingBilling: usage.lane.isUpdatingBilling)
            if !usage.models.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(usage.models) { row in
                        AccountingModelRow(row: row)
                    }
                }
            }
            if let note = unlistedNote(frame) {
                Label(note, systemImage: "info.circle")
                    .font(.system(size: 9.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        Text(verbatim: L("Updated {0}", Format.dateTime(frame.generatedAt)))
            .font(.system(size: 9.5, design: .rounded))
            .foregroundStyle(Theme.textTertiary)
    }

    /// Calls today from sessions not listed on this tab (outside the
    /// lifecycle window or listing). Informational only: never subtracted
    /// from or added to the totals above.
    private func unlistedNote(_ frame: AccountingFrame) -> String? {
        var counts = TokenCounts()
        var sessions = 0
        for (key, usage) in frame.todaySessions where !listedSessionKeys.contains(key) {
            counts.merge(usage.counts)
            sessions += 1
        }
        guard sessions > 0, counts.calls > 0 else { return nil }
        return L("{0} ({1} tokens) today came from {2} not listed above; they are included in Today's totals and not assigned to a listed session.", TokenFormat.calls(counts.calls), TokenFormat.compact(counts.displayedTokens), Format.counted(sessions, "session"))
    }
}

/// Loading / unavailable state for a missing frame.
struct AccountingPlaceholder: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let unavailable: Bool

    var body: some View {
        if unavailable {
            Label(AccountingCopy.unavailable, systemImage: "exclamationmark.triangle")
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(verbatim: AccountingCopy.loading)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

/// Lane progress/health, worded exactly as on the Tokens tab.
struct AccountingLaneNote: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let lane: TokenLaneStatus

    var body: some View {
        if let message = TokensLaneBanner.message(for: lane) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: message.symbol).foregroundStyle(message.tint)
                Text(verbatim: message.text)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// Tokens (input + output), input, output, calls and cost with the Tokens
/// tab's formatters and qualifiers.
struct AccountingTotals: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let counts: TokenCounts
    let cost: CostEstimate
    let updatingBilling: Bool
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                figure(L("tokens"), TokenFormat.grouped(counts.displayedTokens), tint: Theme.measured)
                figure(L("in"), Format.stat(counts.input, facts: counts.calls), tint: Theme.textPrimary)
                figure(L("out"), Format.stat(counts.output, facts: counts.calls), tint: Theme.textPrimary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("{0} tokens, input {1}, output {2}", TokenFormat.grouped(counts.displayedTokens), Format.statAccessibility(counts.input, facts: counts.calls), Format.statAccessibility(counts.output, facts: counts.calls)))
            HStack(spacing: 6) {
                Text(verbatim: TokenFormat.calls(counts.calls))
                Text(verbatim: "·").foregroundStyle(Theme.textTertiary)
                Text(verbatim: TokenFormat.cost(cost))
                    .help(TokenFormat.costDetails(cost, updatingBilling: updatingBilling).joined(separator: "\n"))
                    .accessibilityLabel(TokenFormat.costAccessibility(cost))
                if cost.billedCalls > 0 {
                    Text(verbatim: TokenFormat.aiCredits(cost))
                        .foregroundStyle(Theme.textTertiary)
                }
                if updatingBilling && !cost.isExact {
                    Chip(text: L("Updating billing…"), symbol: "arrow.triangle.2.circlepath", tint: Theme.open)
                        .help(L("Older usage records are being re-read for Copilot billed amounts; until then they are estimated."))
                }
                if counts.calls > 0 && !counts.isComplete {
                    Chip(text: L("Partial"), symbol: "circle.lefthalf.filled", tint: Theme.warning)
                        .help(L("Some usage records did not report input or output tokens; those calls add only what they reported."))
                }
            }
            .font(.system(size: compact ? 10.5 : 11, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
            .monospacedDigit()
        }
    }

    private func figure(_ label: String, _ value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: value)
                .font(.system(size: compact ? 13 : 20, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label)
                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        }
    }
}

/// One (provider, model) usage-record row: tokens and cost.
struct AccountingModelRow: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let row: TokenModelRow

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "cpu")
                .imageScale(.small)
                .foregroundStyle(Theme.measured)
                .accessibilityHidden(true)
            Text(verbatim: row.model.isEmpty ? L("model not reported") : TokenFormat.modelName(row.model))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(row.model.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            if !row.provider.isEmpty {
                Text(verbatim: TokenFormat.providerName(row.provider))
                    .font(.system(size: 9.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(verbatim: L("{0} tok · {1} · {2}", TokenFormat.compact(row.counts.displayedTokens), TokenFormat.calls(row.counts.calls), TokenFormat.costShort(row.cost)))
                .font(.system(size: 10.5, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Theme.textSecondary)
                .help(TokenFormat.costDetails(row.cost).joined(separator: "\n"))
        }
        .accessibilityElement(children: .combine)
    }
}

/// Usage-record tokens for the last 14 local days (oldest first); the last
/// day is exactly Today. Selecting a day shows its counts, cost and models.
struct AccountingHistoryStrip: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let frame: AccountingFrame?
    let unavailable: Bool
    @State private var selectedDay: Date?

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Usage records · last {0} days", AccountingFrame.historyDays), trailing: L("tokens, local days"))
                if let frame {
                    content(frame)
                } else {
                    AccountingPlaceholder(unavailable: unavailable)
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ frame: AccountingFrame) -> some View {
        let days = frame.history
        if !days.contains(where: { $0.counts.calls > 0 }) {
            Text(verbatim: frame.today.hasAnyData
                 ? L("No usage records in the last {0} days.", AccountingFrame.historyDays)
                 : L("No usage records retained yet."))
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            AccountingLaneNote(lane: frame.lane)
        } else {
            let peak = max(days.map(\.counts.displayedTokens).max() ?? 0, 1)
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                    Button {
                        selectedDay = day.day
                    } label: {
                        VStack(spacing: 3) {
                            ZStack(alignment: .bottom) {
                                RoundedRectangle(cornerRadius: 3).fill(Theme.surfaceRaised).frame(height: 48)
                                if day.counts.calls > 0 {
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Theme.measured.opacity(index == days.count - 1 ? 1 : 0.7))
                                        .frame(height: max(2, 48 * CGFloat(Double(max(0, day.counts.displayedTokens)) / Double(peak))))
                                }
                                Text(verbatim: marker(day))
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                    .frame(maxHeight: .infinity, alignment: .top)
                            }
                            .frame(height: 48)
                            Text(Format.dayLabel(day.day))
                                .font(.system(size: 8.5, design: .rounded))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(selectedDay == day.day ? Theme.measured : Color.clear))
                    .help(summary(day))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(Format.date(day.day)): \(summary(day))")
                    .accessibilityHint(L("Show day details"))
                    .accessibilityAddTraits(selectedDay == day.day ? .isSelected : [])
                }
            }
            Text(L("Select a day for details · — no usage records · * partial"))
                .font(.system(size: 9.5, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let day = days.first(where: { $0.day == selectedDay }) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: Format.date(day.day, style: .complete))
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                    if day.counts.calls == 0 {
                        Text(L("No usage records"))
                            .font(.system(size: 10.5, design: .rounded))
                            .foregroundStyle(Theme.textTertiary)
                    } else {
                        AccountingTotals(counts: day.counts, cost: day.cost,
                                         updatingBilling: frame.lane.isUpdatingBilling, compact: true)
                        ForEach(day.models) { row in
                            AccountingModelRow(row: row)
                        }
                    }
                }
                .accessibilityElement(children: .contain)
            }
            AccountingLaneNote(lane: frame.lane)
        }
    }

    private func marker(_ day: AccountingDay) -> String {
        if day.counts.calls == 0 { return "—" }
        return day.counts.isComplete ? "" : "*"
    }

    private func summary(_ day: AccountingDay) -> String {
        guard day.counts.calls > 0 else { return L("No usage records") }
        return L("{0} tokens (input {1}, output {2}) · {3} · {4}", TokenFormat.grouped(day.counts.displayedTokens), Format.stat(day.counts.input, facts: day.counts.calls), Format.stat(day.counts.output, facts: day.counts.calls), TokenFormat.calls(day.counts.calls), TokenFormat.cost(day.cost))
    }
}

/// One listed session's Today usage records (exact session key lookup in
/// the shared frame, uncapped), shown in the session's details.
struct SessionTodayUsageView: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    /// `nil`: no usage records today for this session (when `frameState`
    /// is `.available`).
    let usage: SessionTokenUsage?
    let frameState: SessionAccountingState
    let updatingBilling: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Today · usage records"))
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
            switch frameState {
            case .loading:
                Text(verbatim: AccountingCopy.loading)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
            case .unavailable:
                Text(verbatim: AccountingCopy.unavailable)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            case .available:
                if let usage, usage.counts.calls > 0 {
                    AccountingTotals(counts: usage.counts, cost: usage.cost, updatingBilling: updatingBilling, compact: true)
                    ForEach(usage.models) { row in
                        AccountingModelRow(row: row)
                    }
                } else {
                    Text(L("No usage records today for this session."))
                        .font(.system(size: 10.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }
}

/// Whether the shared frame is available for per-session lookups.
enum SessionAccountingState: Equatable {
    case loading
    case unavailable
    case available
}

/// Other usage sources, for diagnostics only: OpenTelemetry chat spans,
/// `assistant.usage` per-call records, sub-agent self-reports and
/// unmatched measured usage. Collapsed by default; never added to Today,
/// the history, session usage, the header or the Tokens tab.
struct UsageDiagnosticsCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let snapshot: MonitorSnapshot
    @State private var expanded = false

    var body: some View {
        Card {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("Diagnostics only. These sources are not usage records: they are shown for comparison, never added to Today, history, session usage, the header or the Tokens tab, and may not match them."))
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    LegacyBasesDiagnostics(snapshot: snapshot)
                    HistoryStrip(days: snapshot.daily)
                    if !snapshot.unmatchedMeasuredUsage.isEmpty {
                        UnmatchedUsageCard(lines: snapshot.unmatchedMeasuredUsage)
                    }
                }
                .padding(.top, 6)
            } label: {
                Text(L("Diagnostics · other usage sources (not in totals)"))
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }
}
