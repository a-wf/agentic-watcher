import CAMCore
import Charts
import SwiftUI

// MARK: - Home

struct TokensHomeView: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot

    var body: some View {
        TokenTotalHeader(usage: usage)
            .padding(.bottom, 2)
        LimitsCard(quotas: usage.quotas, now: usage.generatedAt, usage: usage)
        ModelsSummaryCard(usage: usage)
        ActivityHeatmapCard(usage: usage)
        TrendCard(usage: usage)
        TokensDataNote(usage: usage)
    }
}

/// Copilot quota snapshot (from `model.model_call_success`), if any was
/// found in local logs; otherwise "Unavailable".
struct LimitsCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let quotas: [QuotaCategorySnapshot]
    let now: Date
    /// When set, the period's Copilot-billed AI credits are shown under the
    /// quota rows ($ primary, credits secondary).
    var usage: TokenUsageSnapshot? = nil

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle(text: L("Limits"))
                    HStack {
                        Text(L("GitHub Copilot")).font(.system(size: 12, weight: .semibold, design: .rounded))
                        Spacer()
                        if let reset = TokenFormat.resetDate(visible) {
                            Text(verbatim: L("Reset {0}", TokenFormat.resetCountdown(to: reset, now: now)))
                                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                .foregroundStyle(Theme.textSecondary)
                                .help(L("Resets {0}", Format.dateTime(reset)))
                        }
                    }
                    if visible.isEmpty {
                        Text(L("Unavailable — no quota snapshot found in local session logs."))
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ForEach(visible) { quota in
                            quotaRow(quota)
                        }
                        if let observed = visible.map(\.observedAt).max() {
                            Text(verbatim: L("Last observed {0} · from local logs, not live", Format.relative(observed, now: now)))
                                .font(.system(size: 9.5))
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .tokenDrillDown(.limits)
                if let usage, usage.cost.billedCalls > 0 {
                    creditsRow(usage)
                        .tokenDrillDown(.cost)
                }
            }
        }
    }

    /// AI credits billed by Copilot in the selected period.
    private func creditsRow(_ usage: TokenUsageSnapshot) -> some View {
        let cost = usage.cost
        let period = TokenFormat.periodTitle(usage.period)
        return HStack {
            Text(verbatim: L("AI credits billed · {0}", period)).font(.system(size: 11, design: .rounded))
            Spacer()
            Text(verbatim: TokenFormat.dollars(cost.billedUSD))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
            Text(verbatim: TokenFormat.aiCredits(cost))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
        }
        .help(TokenFormat.costDetails(cost, updatingBilling: usage.lane.isUpdatingBilling).joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("AI credits billed by Copilot, {0}: {1}, {2}", period, TokenFormat.dollars(cost.billedUSD), TokenFormat.aiCredits(cost))
                            + (cost.isExact ? "" : L(", other calls estimated")))
    }

    /// Premium and chat are shown; completions only when it is the sole data.
    private var visible: [QuotaCategorySnapshot] {
        let preferred = quotas.filter { $0.category != "completions" }
        return preferred.isEmpty ? quotas : preferred
    }

    private func quotaRow(_ quota: QuotaCategorySnapshot) -> some View {
        let label = TokenFormat.quotaLabel(quota.category)
        let remaining = TokenFormat.remaining(quota)
        // Unknown remaining (and not unlimited): no bar, rather than an
        // empty "warning" bar that would read as 0% left.
        let fraction: Double? = quota.isUnlimited == true ? 1 : quota.remainingPercentage.map { $0 / 100 }
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: label).font(.system(size: 11, design: .rounded))
                Spacer()
                Text(verbatim: remaining)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
            }
            if let fraction {
                ShareBar(fraction: fraction, tint: fraction < 0.15 ? Theme.warning : Theme.success)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(remaining)" + (quota.entitlementRequests.map { L(", entitlement {0} requests", $0) } ?? ""))
    }
}

private struct ModelsSummaryCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot
    static let limit = 6

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Models"), trailing: usage.models.isEmpty ? nil : "\(usage.models.count)")
                    .tokenDrillDown(.models)
                if usage.models.isEmpty {
                    EmptyPeriodText()
                        .tokenDrillDown(.models)
                }
                ForEach(usage.models.prefix(Self.limit)) { row in
                    HStack(spacing: 8) {
                        ModelGlyph(model: row.model)
                        Text(verbatim: TokenFormat.modelName(row.model))
                            .font(.system(size: 11.5, design: .rounded))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(verbatim: TokenFormat.compact(row.counts.displayedTokens))
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        Text(verbatim: TokenFormat.share(row.counts.displayedTokens, of: usage.totals.displayedTokens))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 38, alignment: .trailing)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L("{0}: {1} tokens, {2}", TokenFormat.modelName(row.model), TokenFormat.grouped(row.counts.displayedTokens), TokenFormat.share(row.counts.displayedTokens, of: usage.totals.displayedTokens)))
                    .tokenDrillDown(.model(row.id))
                }
                if usage.models.count > Self.limit {
                    Text(verbatim: L("+{0} more in Models view", usage.models.count - Self.limit))
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                        .tokenDrillDown(.models)
                }
            }
        }
    }
}

/// GitHub-style activity grid: week columns × weekday rows, fixed ~26-week
/// window ending today (independent of the selected period).
private struct ActivityHeatmapCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot
    @State private var selectedDay: Date?
    private static let cell: CGFloat = 11.5
    private static let gap: CGFloat = 3

    var body: some View {
        let calendar: Calendar = {
            var calendar = Calendar.current
            calendar.timeZone = TimeZone(identifier: usage.timeZoneIdentifier) ?? calendar.timeZone
            return calendar
        }()
        let columns = TokenFormat.heatmapColumns(usage.heatmap, calendar: calendar)
        let labels = TokenFormat.monthLabels(columns, calendar: calendar)
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Activity"), trailing: usage.activeDays == 1 ? L("{0} active day", usage.activeDays) : L("{0} active days", usage.activeDays))
                    .tokenDrillDown(.activity)
                VStack(alignment: .leading, spacing: 4) {
                    ZStack(alignment: .topLeading) {
                        Color.clear.frame(height: 12)
                        ForEach(labels, id: \.column) { label in
                            Text(verbatim: label.label)
                                .font(.system(size: 9, design: .rounded))
                                .foregroundStyle(Theme.textTertiary)
                                .offset(x: CGFloat(label.column) * (Self.cell + Self.gap))
                        }
                    }
                    .onChange(of: usage.heatmap) { points in
                        if let selectedDay, !points.contains(where: { $0.day == selectedDay }) {
                            self.selectedDay = nil
                        }
                    }
                    .accessibilityHidden(true)
                    HStack(alignment: .top, spacing: Self.gap) {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                            VStack(spacing: Self.gap) {
                                ForEach(0..<7, id: \.self) { row in
                                    cellView(column[row], calendar: calendar)
                                }
                            }
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L("Daily token activity, last {0} weeks", columns.count))
                legend
            }
        }
    }

    @ViewBuilder
    private func cellView(_ cell: TokenFormat.HeatCell?, calendar: Calendar) -> some View {
        if let cell {
            Button {
                selectedDay = selectedDay == cell.day ? nil : cell.day
            } label: {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Self.color(level: cell.level))
                    .frame(width: Self.cell, height: Self.cell)
            }
            .buttonStyle(.plain)
            .help(TokenFormat.heatCellAccessibility(cell, calendar: calendar, updatingBilling: usage.lane.isUpdatingBilling))
            .accessibilityLabel(TokenFormat.heatCellAccessibility(cell, calendar: calendar, updatingBilling: usage.lane.isUpdatingBilling))
            .accessibilityHint(L("Shows day details"))
            .popover(isPresented: Binding(
                get: { selectedDay == cell.day },
                set: { if !$0 && selectedDay == cell.day { selectedDay = nil } }
            ), arrowEdge: .top) {
                if let point = usage.heatmap.first(where: { $0.day == cell.day }) {
                    TokenBucketPopover(
                        label: tokenBucketLabel(point.day, timeZoneIdentifier: usage.timeZoneIdentifier),
                        tokens: point.tokens, calls: point.calls, cost: point.cost,
                        updatingBilling: usage.lane.isUpdatingBilling
                    )
                } else {
                    Text(L("Day no longer available")).padding()
                }
            }
        } else {
            Color.clear.frame(width: Self.cell, height: Self.cell).accessibilityHidden(true)
        }
    }

    private var legend: some View {
        HStack(spacing: 3) {
            Spacer()
            Text(L("Less")).font(.system(size: 9)).foregroundStyle(Theme.textTertiary)
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Self.color(level: level))
                    .frame(width: 9, height: 9)
            }
            Text(L("More")).font(.system(size: 9)).foregroundStyle(Theme.textTertiary)
        }
        .accessibilityHidden(true)
    }

    static func color(level: Int) -> Color {
        switch level {
        case 0: return Color.white.opacity(0.06)
        case 1: return Theme.measured.opacity(0.28)
        case 2: return Theme.measured.opacity(0.5)
        case 3: return Theme.measured.opacity(0.72)
        default: return Theme.measured.opacity(0.95)
        }
    }
}

private struct TrendCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot
    @State private var selectedStart: Date?

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Trend"), trailing: usage.peakTrendPoint.flatMap { $0.tokens > 0 ? L("Peak {0}", TokenFormat.compact($0.tokens)) : nil })
                    .tokenDrillDown(.trend)
                Group {
                    if usage.trend.isEmpty {
                        EmptyPeriodText()
                    } else {
                        chart
                            .frame(height: 120)
                            .accessibilityLabel(accessibilitySummary)
                        HStack {
                            Button(L("Previous interval")) {
                                selectAdjacentInterval(-1)
                            }
                            .disabled(selectedStart == usage.trend.first?.start)
                            Button(L("Next interval")) {
                                selectAdjacentInterval(1)
                            }
                            .disabled(selectedStart == usage.trend.last?.start)
                        }
                        .font(.system(size: 10, design: .rounded))
                    }
                }
            }
        }
        .onChange(of: usage.period) { _ in selectedStart = nil }
        .onChange(of: usage.trendGranularity) { _ in selectedStart = nil }
        .onChange(of: usage.trend) { points in
            if let selectedStart, !points.contains(where: { $0.start == selectedStart }) {
                self.selectedStart = nil
            }
        }
    }

    private var unit: Calendar.Component { usage.trendGranularity == .hour ? .hour : .day }

    private var chartCalendar: Calendar {
        var calendar = Calendar.current
        calendar.timeZone = TimeZone(identifier: usage.timeZoneIdentifier) ?? calendar.timeZone
        return calendar
    }

    private func midpoint(_ date: Date) -> Date {
        guard let interval = chartCalendar.dateInterval(of: unit, for: date) else { return date }
        return interval.start.addingTimeInterval(interval.duration / 2)
    }

    private func selectAdjacentInterval(_ direction: Int) {
        guard !usage.trend.isEmpty else { return }
        if let selectedStart, let index = usage.trend.firstIndex(where: { $0.start == selectedStart }) {
            let next = index + direction
            guard usage.trend.indices.contains(next) else { return }
            self.selectedStart = usage.trend[next].start
        } else {
            selectedStart = direction > 0 ? usage.trend.first?.start : usage.trend.last?.start
        }
    }

    private var chart: some View {
        Chart(usage.trend) { point in
            AreaMark(
                x: .value(L("Time"), point.start, unit: unit),
                y: .value(L("Tokens"), point.tokens)
            )
            .interpolationMethod(.monotone)
            .foregroundStyle(LinearGradient(
                colors: [Theme.measured.opacity(0.45), Theme.measured.opacity(0.03)],
                startPoint: .top, endPoint: .bottom
            ))
            .accessibilityLabel(pointLabel(point))
            .accessibilityValue(L("{0} tokens", TokenFormat.grouped(point.tokens)))
            LineMark(
                x: .value(L("Time"), point.start, unit: unit),
                y: .value(L("Tokens"), point.tokens)
            )
            .interpolationMethod(.monotone)
            .foregroundStyle(Theme.measured)
            .lineStyle(StrokeStyle(lineWidth: 1.5))
            .accessibilityHidden(true)
        }
        .environment(\.calendar, chartCalendar)
        .environment(\.timeZone, chartCalendar.timeZone)
        .environment(\.locale, Localization.formatLocale)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(Theme.stroke)
                AxisValueLabel {
                    if let tokens = value.as(Int64.self) {
                        Text(verbatim: TokenFormat.compact(tokens)).font(.system(size: 9))
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisValueLabel(format: usage.trendGranularity == .hour
                               ? .dateTime.hour()
                               : .dateTime.month(.abbreviated).day())
                    .font(.system(size: 9))
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                let plot = geometry[proxy.plotAreaFrame]
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                            guard plot.contains(value.location),
                                  let date: Date = proxy.value(atX: value.location.x - plot.minX),
                                  let point = usage.trend.min(by: {
                                      abs(midpoint($0.start).timeIntervalSince(date)) < abs(midpoint($1.start).timeIntervalSince(date))
                                  }) else { return }
                            selectedStart = selectedStart == point.start ? nil : point.start
                        })
                        .accessibilityHidden(true)
                    if let selectedStart,
                       let point = usage.trend.first(where: { $0.start == selectedStart }),
                       let x = proxy.position(forX: midpoint(point.start)),
                       let y = proxy.position(forY: point.tokens) {
                        Color.clear
                            .frame(width: 1, height: 1)
                            .popover(isPresented: Binding(
                                get: { self.selectedStart != nil },
                                set: { if !$0 { self.selectedStart = nil } }
                            ), arrowEdge: .top) {
                                TokenBucketPopover(label: bucketLabel(point.start), tokens: point.tokens)
                            }
                            .position(x: plot.minX + x, y: plot.minY + y)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }

    private func bucketLabel(_ date: Date) -> String {
        tokenBucketLabel(date, timeZoneIdentifier: usage.timeZoneIdentifier,
                         includesTime: usage.trendGranularity == .hour)
    }

    private func pointLabel(_ point: TokenTrendPoint) -> String {
        usage.trendGranularity == .hour
            ? (Localization.isEnglish
               ? point.start.formatted(date: .omitted, time: .shortened)
               : point.start.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(Localization.formatLocale)))
            : Format.date(point.start)
    }

    private var accessibilitySummary: String {
        var text = usage.trendGranularity == .hour
            ? L("Token trend, {0} hours", usage.trend.count)
            : L("Token trend, {0} days", usage.trend.count)
        if let peak = usage.peakTrendPoint, peak.tokens > 0 {
            text += L(", peak {0} tokens on {1}", TokenFormat.grouped(peak.tokens), pointLabel(peak))
        }
        return text
    }
}

private struct TokenBucketPopover: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let label: String
    let tokens: Int64
    var calls: Int64? = nil
    var cost: CostEstimate? = nil
    var updatingBilling = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: label)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
            Text(L("{0} tokens", TokenFormat.grouped(tokens)))
                .font(.system(size: 11, design: .monospaced))
            if let calls {
                Text(L("{0} model calls", TokenFormat.grouped(calls)))
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
            if let cost {
                ForEach(Array(TokenFormat.costDetails(cost, updatingBilling: updatingBilling).enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if tokens == 0 && (calls == nil || calls == 0) {
                Text(calls == nil ? L("No reported tokens") : L("No reported activity"))
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
    }
}

/// Provenance and coverage footnote.
struct TokensDataNote: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot

    var body: some View {
        let c = usage.lane.counters
        var parts = [L("Source: session.usage_record events only; tokens = reported input (incl. cache read/write) + output, i.e. Copilot's billed tokens (cache and reasoning are not added again).")]
        var coverage = [L("{0} records counted", TokenFormat.grouped(Int64(c.accepted)))]
        if c.duplicates > 0 { coverage.append(L("{0} duplicates skipped", TokenFormat.grouped(Int64(c.duplicates)))) }
        if c.undated > 0 { coverage.append(L("{0} undated skipped", c.undated)) }
        if c.incomplete > 0 { coverage.append(L("{0} without token fields", c.incomplete)) }
        if c.malformed + c.oversize > 0 { coverage.append(L("{0} unreadable", c.malformed + c.oversize)) }
        parts.append(coverage.joined(separator: " · ") + ".")
        parts.append(L("History: {0}-day retention, local time zone {1}.", usage.retentionDays, usage.timeZoneIdentifier))
        parts.append(TokenFormat.costNote(usage.cost, billingNote: LD(usage.billingNote), pricingNote: LD(usage.pricingNote)))
        return Text(verbatim: parts.joined(separator: " "))
            .font(.system(size: 9.5))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .tokenDrillDown(.availability)
    }
}

// MARK: - Models

struct TokensModelsView: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot

    var body: some View {
        TokenTotalHeader(usage: usage)
        if usage.providers.isEmpty {
            Card { EmptyPeriodText() }
                .tokenDrillDown(.models)
        }
        ForEach(usage.providers) { provider in
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(verbatim: TokenFormat.providerName(provider.provider))
                                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                            Spacer()
                            Text(verbatim: TokenFormat.compact(provider.counts.displayedTokens))
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            Text(verbatim: TokenFormat.costShort(provider.cost))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Theme.textSecondary)
                        }
                        ShareBar(fraction: TokenFormat.fraction(provider.counts.displayedTokens, of: usage.totals.displayedTokens), height: 5)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L("{0}: {1} tokens, {2}", TokenFormat.providerName(provider.provider), TokenFormat.grouped(provider.counts.displayedTokens), TokenFormat.costAccessibility(provider.cost)))
                    .tokenDrillDown(.provider(provider.id))
                    ForEach(provider.models) { row in
                        modelRow(row, providerTotal: provider.counts.displayedTokens)
                    }
                }
            }
        }
        Text(verbatim: L("$ = Copilot billed · ~ estimate · * partial estimate. ")
             + TokenFormat.costNote(usage.cost, billingNote: LD(usage.billingNote), pricingNote: LD(usage.pricingNote)))
            .font(.system(size: 9.5))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func modelRow(_ row: TokenModelRow, providerTotal: Int64) -> some View {
        let share = TokenFormat.share(row.counts.displayedTokens, of: providerTotal)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                ModelGlyph(model: row.model)
                Text(verbatim: TokenFormat.modelName(row.model))
                    .font(.system(size: 11.5, design: .rounded))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: share)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                Text(verbatim: TokenFormat.grouped(row.counts.displayedTokens))
                    .font(.system(size: 11, design: .monospaced))
                Text(verbatim: TokenFormat.costShort(row.cost))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(minWidth: 44, alignment: .trailing)
            }
            ShareBar(fraction: TokenFormat.fraction(row.counts.displayedTokens, of: providerTotal), tint: ModelGlyph.tint(TokenFormat.family(of: row.model)), height: 3)
                .padding(.leading, 24)
        }
        .padding(.leading, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("{0}: {1} tokens, {2}, {3}, {4}", TokenFormat.modelName(row.model), TokenFormat.grouped(row.counts.displayedTokens), share, TokenFormat.calls(row.counts.calls), TokenFormat.costAccessibility(row.cost)))
        .tokenDrillDown(.model(row.id))
    }
}

// MARK: - Sessions

struct TokensSessionsView: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot

    var body: some View {
        let calendar = Calendar.autoupdatingCurrent
        let maxTokens = usage.sessions.map(\.counts.displayedTokens).max() ?? 0
        TokenTotalHeader(usage: usage)
        Card {
            VStack(alignment: .leading, spacing: 0) {
                SectionTitle(text: L("Sessions"), trailing: "\(usage.sessionCount)")
                    .padding(.bottom, 6)
                    .tokenDrillDown(.sessions)
                if usage.sessions.isEmpty { EmptyPeriodText().tokenDrillDown(.sessions) }
                ForEach(Array(usage.sessions.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Divider().overlay(Theme.stroke).padding(.vertical, 6) }
                    sessionRow(row, maxTokens: maxTokens, calendar: calendar)
                }
                if usage.sessionCount > usage.sessions.count {
                    Text(verbatim: L("Showing the newest {0} of {1} sessions", usage.sessions.count, usage.sessionCount))
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.top, 8)
                        .tokenDrillDown(.sessions)
                }
            }
        }
        Text(verbatim: L("% = cache hit (cache-read share of input). tok/s = output tokens per second of reported call duration. $ = Copilot billed · ~ estimate · * partial estimate."))
            .font(.system(size: 9.5))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func sessionRow(_ row: TokenSessionRow, maxTokens: Int64, calendar: Calendar) -> some View {
        let headline = TokenFormat.sessionHeadline(providers: row.providers, models: row.models)
        let stats = TokenFormat.sessionStats(latestAt: row.latestAt, counts: row.counts, now: usage.generatedAt, calendar: calendar)
        let name = row.title ?? row.sessionKey
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: headline)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(verbatim: TokenFormat.compact(row.counts.displayedTokens))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            }
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: stats)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Spacer()
                Text(verbatim: TokenFormat.costShort(row.cost))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
            }
            Text(verbatim: name)
                .font(.system(size: 10.5, design: row.title == nil ? .monospaced : .default))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .truncationMode(row.title == nil ? .middle : .tail)
                .help(row.title.map { "\($0)\n\(row.sessionKey)" } ?? row.sessionKey)
            ShareBar(fraction: TokenFormat.fraction(row.counts.displayedTokens, of: maxTokens), height: 2)
                .padding(.top, 3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("{0}. {1}. {2} tokens. {3}. {4}", name, headline, TokenFormat.grouped(row.counts.displayedTokens), stats, TokenFormat.costAccessibility(row.cost)))
        .tokenDrillDown(.session(row.id))
    }
}

// MARK: - Live observer preview

/// Partial live usage preview from the native observer, for currently
/// observed, exactly matched sessions only (`NativeUsagePreview`). A
/// separate card: never a component of the usage-record totals, billing,
/// history or cost, and never a currency amount. Unknown values are shown
/// as unknown, never zero.
struct LiveObserverPreviewCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let sessions: [SessionSnapshot]
    static let limit = 8

    /// Any session of the snapshot carries a preview with something to show.
    static func hasPreview(_ sessions: [SessionSnapshot]) -> Bool {
        sessions.contains { $0.observer?.usage?.hasData == true }
    }

    /// Currently observed sessions with a preview (newest connection first).
    static func rows(_ sessions: [SessionSnapshot], now: Date) -> [(session: SessionSnapshot, usage: NativeUsagePreview)] {
        let rows = sessions.compactMap { session -> (session: SessionSnapshot, usage: NativeUsagePreview)? in
            // Both the activity feeds and the usage document must still be
            // fresh at display time (each on its own heartbeat).
            guard let usage = session.observer?.currentUsage(now: now), usage.hasData else { return nil }
            return (session, usage)
        }
        return Array(rows.sorted { lhs, rhs in
            lhs.usage.since != rhs.usage.since ? lhs.usage.since > rhs.usage.since : lhs.session.key < rhs.session.key
        }.prefix(limit))
    }

    var body: some View {
        // 5 s cadence plus a redraw just after each preview's own deadline
        // (activity feeds and usage document), so no expired figures stay.
        TimelineView(ObserverDeadlineSchedule(
            period: 5, deadlines: sessions.compactMap { $0.observer?.usageValidUntil }
        )) { context in
            let rows = Self.rows(sessions, now: context.date)
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle(text: L("Live observer preview"), trailing: L("partial"))
                    Text(L("Observed since observer connected • partial. Not included in the totals, billing or history, and never a cost: only the model calls a connected observer saw for this session (sub-agent calls may be included). Calls before it connected or while it was disconnected are missing."))
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    if rows.isEmpty {
                        // Only previews whose report expired get here (the
                        // card needs one in the snapshot): say that, not
                        // whether an observer is connected.
                        Text(L("No current usage preview: the latest report is no longer fresh."))
                            .font(.system(size: 10.5, design: .rounded))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(Array(rows.enumerated()), id: \.element.session.id) { index, row in
                        if index > 0 { Divider().overlay(Theme.stroke) }
                        sessionPreview(row.session, row.usage, now: context.date)
                    }
                }
            }
        }
    }

    private func sessionPreview(_ session: SessionSnapshot, _ usage: NativeUsagePreview, now: Date) -> some View {
        let name = session.resolvedTitle?.text ?? Format.shortKey(session.key)
        // `calls` are the counted calls; dropped ones are observed but not
        // counted and are flagged below.
        let window = L("Since observer connected {0} · {1} counted", Format.relative(usage.since, now: now), TokenFormat.calls(usage.calls))
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: name)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(L("{0}\nName source: {1}", session.key, session.resolvedTitle.map { LD($0.source.displayName) } ?? L("session ID")))
            Text(verbatim: window)
                .font(.system(size: 10.5, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
            if usage.calls > 0 {
                previewRow(L("Input (incl. cache)"), usage.input)
                previewRow(L("Cache read (part of input)"), usage.cacheRead, indent: true)
                previewRow(L("Cache write (part of input)"), usage.cacheWrite, indent: true)
                previewRow(L("Output (incl. reasoning)"), usage.output)
                previewRow(L("Reasoning (part of output)"), usage.reasoning, indent: true)
            } else {
                // Dropped-only previews still show the warning below.
                Text(L("No model calls counted since the observer connected."))
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
            }
            if usage.dropped {
                Label(L("Some observed calls could not be counted."), systemImage: "exclamationmark.triangle")
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.warning)
            }
            if let context = usage.context {
                contextRow(context, now: now)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func previewRow(_ label: String, _ value: Int64?, indent: Bool = false) -> some View {
        HStack {
            Text(verbatim: label)
                .font(.system(size: 10.5, design: .rounded))
                .foregroundStyle(indent ? Theme.textTertiary : Theme.textSecondary)
            Spacer()
            Text(verbatim: value.map(TokenFormat.grouped) ?? L("unknown"))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(value == nil ? Theme.textTertiary : Theme.textPrimary)
        }
        .padding(.leading, indent ? 12 : 0)
    }

    private func contextRow(_ context: NativeUsagePreview.ContextWindow, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(L("Context window (latest report)"))
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(verbatim: L("{0} of {1}", TokenFormat.grouped(context.currentTokens), TokenFormat.grouped(context.tokenLimit)))
                    .font(.system(size: 10.5, design: .monospaced))
            }
            if let fraction = context.fraction {
                ShareBar(fraction: fraction, tint: fraction >= 0.9 ? Theme.warning : Theme.open, height: 3)
            }
            Text(verbatim: L("Current size reported {0}; not cumulative and not billed.", Format.relative(context.reportedAt, now: now)))
                .font(.system(size: 9.5, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(.top, 2)
    }
}

// MARK: - Tools

struct TokensToolsView: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            SectionTitle(text: L("Tool calls"), trailing: TokenFormat.periodCaption(
                usage.period, earliest: usage.earliestObservation, now: usage.generatedAt, calendar: .autoupdatingCurrent
            ))
            Text(verbatim: TokenFormat.grouped(usage.toolCalls))
                .font(.system(size: 34, weight: .semibold, design: .monospaced))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .accessibilityLabel(L("{0} tool calls", TokenFormat.grouped(usage.toolCalls)))
            Text(verbatim: usage.tools.count == 1
                 ? L("{0} tool · from usage-record tool counts", usage.tools.count)
                 : L("{0} tools · from usage-record tool counts", usage.tools.count))
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
        }
        .tokenDrillDown(.tools)
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Tools"))
                    .tokenDrillDown(.tools)
                if usage.tools.isEmpty {
                    EmptyPeriodText(text: L("No tool calls reported in this period")).tokenDrillDown(.tools)
                }
                ForEach(usage.tools) { tool in
                    let share = TokenFormat.share(tool.calls, of: usage.toolCalls)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(verbatim: tool.tool)
                                .font(.system(size: 11.5, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(verbatim: TokenFormat.grouped(tool.calls))
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            Text(verbatim: share)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Theme.textTertiary)
                                .frame(width: 38, alignment: .trailing)
                        }
                        ShareBar(fraction: TokenFormat.fraction(tool.calls, of: usage.toolCalls), tint: Theme.open, height: 3)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(tool.tool): \(TokenFormat.calls(tool.calls)), \(share)")
                    .tokenDrillDown(.tool(tool.id))
                }
                if usage.tools.contains(where: { $0.tool == "other" }) {
                    Text(verbatim: L("\"other\" collects tool names beyond the stored-name bound."))
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }
}
