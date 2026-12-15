import CAMCore
import SwiftUI

/// Format bucket boundaries in the snapshot's local time zone.
func tokenBucketLabel(_ date: Date, timeZoneIdentifier: String, includesTime: Bool = false) -> String {
    var calendar = Calendar.current
    calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? calendar.timeZone
    let formatter = DateFormatter()
    if !Localization.isEnglish { formatter.locale = Localization.formatLocale }
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.dateStyle = .medium
    formatter.timeStyle = includesTime ? .short : .none
    return formatter.string(from: date)
}

/// Presentation-only routes. Never retain a snapshot or a row in navigation
/// state: period switches and collector updates must also update open details.
enum TokenDetailDestination: Equatable {
    case tokens, cost, calls, cache, limits, models, sessions, tools
    case provider(String), model(String), session(String), tool(String)
    case activity, day(Date), trend, trendPoint(Date), availability

    var title: String {
        switch self {
        case .tokens: return L("Token breakdown")
        case .cost: return L("Cost & AI credits")
        case .calls: return L("Model calls")
        case .cache: return L("Cache & reasoning")
        case .limits: return L("Copilot limits")
        case .models: return L("Model breakdown")
        case .sessions: return L("Session breakdown")
        case .tools: return L("Tool calls")
        case .provider: return L("Provider usage")
        case .model: return L("Model usage")
        case .session: return L("Session usage")
        case .tool: return L("Tool usage")
        case .activity: return L("Daily activity")
        case .day: return L("Day activity")
        case .trend: return L("Token trend")
        case .trendPoint: return L("Trend interval")
        case .availability: return L("Data availability")
        }
    }
}

private struct OpenTokenDetailKey: EnvironmentKey {
    static let defaultValue: (TokenDetailDestination) -> Void = { _ in }
}

extension EnvironmentValues {
    var openTokenDetail: (TokenDetailDestination) -> Void {
        get { self[OpenTokenDetailKey.self] }
        set { self[OpenTokenDetailKey.self] = newValue }
    }
}

private struct TokenDrillDown: ViewModifier {
    @Environment(\.openTokenDetail) private var open
    @State private var hovered = false
    let destination: TokenDetailDestination

    func body(content: Content) -> some View {
        Button {
            open(destination)
        } label: {
            content
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(hovered ? Color.white.opacity(0.06) : Color.clear)
        )
        .onHover { hovered = $0 }
        .accessibilityHint(L("Opens {0} in this panel", destination.title))
    }
}

extension View {
    func tokenDrillDown(_ destination: TokenDetailDestination) -> some View {
        modifier(TokenDrillDown(destination: destination))
    }
}

struct TokensDetailView: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot
    let destination: TokenDetailDestination

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: destination.title, trailing: TokenFormat.periodTitle(usage.period))
            note(L("Snapshot {0} · {1}. Values refresh with the Tokens snapshot.", Format.dateTime(usage.generatedAt), usage.timeZoneIdentifier))
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch destination {
        case .tokens, .calls, .cache:
            countsCard(usage.totals)
            if destination == .calls {
                note(L("A model call is one contributing session.usage_record event, not a user message or tool invocation. Tool counts are reported separately."))
            }
            modelList(usage.models)
            sessionList
        case .cost:
            costCard(usage.cost)
            note(L("Watcher uses session.usage_record billing (nano-AIU; 1 billion = $0.01) and estimates unbilled calls at API list prices. The CLI toolkit report instead estimates from OpenTelemetry chat spans, recorded per-token prices and checkpoints; coverage can differ."))
            modelList(usage.models)
            sessionList
        case .models:
            modelList(usage.models)
        case .provider(let id):
            if let row = usage.providers.first(where: { $0.id == id }) {
                heading(TokenFormat.providerName(row.provider))
                countsCard(row.counts)
                costCard(row.cost)
                modelList(row.models)
            } else {
                unavailable
            }
        case .model(let id):
            if let row = usage.models.first(where: { $0.id == id }) {
                heading(TokenFormat.modelName(row.model))
                note(L("Provider: {0}\nModel ID: {1}", TokenFormat.providerName(row.provider), row.model.isEmpty ? L("Not reported") : row.model))
                countsCard(row.counts)
                costCard(row.cost)
                note(L("This is the selected period's provider/model aggregate. Per-session attribution for this model is not included in the snapshot."))
            } else {
                unavailable
            }
        case .sessions:
            sessionList
        case .session(let id):
            if let row = usage.sessions.first(where: { $0.id == id }) {
                heading(row.title ?? row.sessionKey)
                note(L("Session: {0}", row.sessionKey))
                if let latest = row.latestAt { note(L("Latest usage: {0}", Format.dateTime(latest))) }
                countsCard(row.counts)
                costCard(row.cost)
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: L("Reported providers & models"))
                        ForEach(row.providers, id: \.self) { heading(TokenFormat.providerName($0)) }
                        ForEach(row.models, id: \.self) { heading(TokenFormat.modelName($0)) }
                        note(L("These are distinct labels seen in this session during the selected period. Per-model counts, costs, and provider/model pairings within a session are not available in this snapshot."))
                    }
                }
            } else {
                unavailable
            }
        case .limits:
            limits
        case .tools:
            toolList
        case .tool(let id):
            if let row = usage.tools.first(where: { $0.id == id }) {
                heading(row.tool)
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        metric(L("Reported tool calls"), TokenFormat.grouped(row.calls))
                        metric(L("Share of reported tool calls"), TokenFormat.share(row.calls, of: usage.toolCalls))
                        toolNote
                    }
                }
            } else {
                unavailable
            }
        case .activity:
            note(L("Fixed activity window, independent of the selected period. {0} days have reported tokens or calls. This is retained usage, not a complete account history.", usage.activeDays))
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(usage.heatmap.reversed()) { point in
                        metric(bucketLabel(point.day),
                               L("{0} tokens · {1}", TokenFormat.grouped(point.tokens), TokenFormat.calls(point.calls)))
                            .tokenDrillDown(.day(point.day))
                    }
                    if usage.heatmap.isEmpty { EmptyPeriodText(text: L("No activity window available")) }
                }
            }
        case .day(let day):
            if let point = usage.heatmap.first(where: { $0.day == day }) {
                heading(bucketLabel(point.day))
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        metric(L("Reported input + output"), TokenFormat.grouped(point.tokens))
                        metric(L("Model calls"), TokenFormat.grouped(point.calls))
                        note(L("Local calendar day in the fixed activity window, independent of the period selector. Zero means no reported usage in this bucket, not proof of no activity. Category, cost, and session breakdowns for this day are not included."))
                    }
                }
            } else {
                unavailable
            }
        case .trend:
            note(usage.trendGranularity == .hour
                 ? L("Reported input + output by local hour in the selected period. Missing token fields contribute only what was reported.")
                 : L("Reported input + output by local day in the selected period. Missing token fields contribute only what was reported."))
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(usage.trend) { point in
                        metric(bucketLabel(point.start, includesTime: usage.trendGranularity == .hour), L("{0} tokens", TokenFormat.grouped(point.tokens)))
                            .tokenDrillDown(.trendPoint(point.start))
                    }
                    if usage.trend.isEmpty { EmptyPeriodText() }
                }
            }
        case .trendPoint(let start):
            if let point = usage.trend.first(where: { $0.start == start }) {
                heading(bucketLabel(point.start, includesTime: usage.trendGranularity == .hour))
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        metric(L("Reported input + output"), TokenFormat.grouped(point.tokens))
                        note(usage.trendGranularity == .hour
                             ? L("Interval begins at this local hour. No category, cost, call-count, or session breakdown is available for this interval in the snapshot.")
                             : L("Interval begins at this local day. No category, cost, call-count, or session breakdown is available for this interval in the snapshot."))
                    }
                }
            } else {
                unavailable
            }
        case .availability:
            availability
        }
    }

    /// Day buckets have no meaningful clock time. Hour buckets retain it,
    /// but both must use the snapshot's zone rather than the device's zone.
    private func bucketLabel(_ date: Date, includesTime: Bool = false) -> String {
        tokenBucketLabel(date, timeZoneIdentifier: usage.timeZoneIdentifier, includesTime: includesTime)
    }

    private func countsCard(_ counts: TokenCounts) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Usage-record counts"))
                metric(L("Reported input + output"), TokenFormat.grouped(counts.displayedTokens))
                metric(L("Model calls"), TokenFormat.grouped(counts.calls))
                stat(L("Input (includes cache)"), counts.input, calls: counts.calls)
                stat(L("Output"), counts.output, calls: counts.calls)
                stat(L("Cache read · of input"), counts.cacheRead, calls: counts.calls)
                stat(L("Cache write · of input"), counts.cacheWrite, calls: counts.calls)
                stat(L("Reasoning · of output"), counts.reasoning, calls: counts.calls)
                metric(L("Cache hit ratio"), counts.cacheHitRatio.map { String(format: "%.1f%%", $0 * 100) } ?? L("Unavailable"))
                metric(L("Output tokens / second"), counts.outputTokensPerSecond.map { String(format: "%.1f", $0) } ?? L("Unavailable"))
                note(L("Total = reported input + output. Cache and reasoning are “of which” categories and are never added again. Unknown fields are not zero; partial sums include only reporting calls. Cache hit ratio requires input and cache-read counts for every call. Throughput uses only calls reporting both output and duration."))
            }
        }
    }

    private func stat(_ label: String, _ stat: TokenStat, calls: Int64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            metric(label, stat.isUnknown ? L("Unavailable") : TokenFormat.grouped(stat.sum))
            note(L("{0} of {1} calls reported this field", TokenFormat.grouped(stat.known), TokenFormat.grouped(calls)))
        }
    }

    private func costCard(_ cost: CostEstimate) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Cost & AI credits"))
                metric(L("Shown cost"), TokenFormat.cost(cost))
                    .accessibilityLabel(TokenFormat.costAccessibility(cost))
                ForEach(Array(TokenFormat.costDetails(cost, updatingBilling: usage.lane.isUpdatingBilling).enumerated()), id: \.offset) { _, line in
                    note(line)
                }
                metric(L("Copilot-billed calls"), TokenFormat.grouped(cost.billedCalls))
                metric(L("Fallback-priced calls"), TokenFormat.grouped(cost.pricedCalls))
                metric(L("Unpriced calls"), TokenFormat.grouped(cost.unpricedCalls))
                if cost.billedCalls == 0 {
                    note(L("Billed AI credits are unavailable for these calls; an API-price estimate is not a Copilot bill or an estimate of billed credits."))
                }
                note(L("1 billed AI credit = $0.01. Credits describe only the Copilot-billed portion; dollar and credit displays are rounded."))
                note(L("For aggregates mixing billed and unbilled calls, fallback pricing is scaled to the unbilled token share of each stored row (call share if no tokens were reported). It is approximate, not an exact per-call bill."))
                note(TokenFormat.costNote(cost, billingNote: LD(usage.billingNote), pricingNote: LD(usage.pricingNote)))
                note(LD(usage.pricingProvenance))
            }
        }
    }

    private func modelList(_ rows: [TokenModelRow]) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Models"), trailing: "\(rows.count)")
                if rows.isEmpty { EmptyPeriodText() }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        metric(TokenFormat.modelName(row.model), TokenFormat.grouped(row.counts.displayedTokens))
                        note("\(TokenFormat.providerName(row.provider)) · \(TokenFormat.calls(row.counts.calls)) · \(TokenFormat.cost(row.cost))")
                    }
                    .tokenDrillDown(.model(row.id))
                }
            }
        }
    }

    private var sessionList: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Sessions"), trailing: "\(usage.sessionCount)")
                if usage.sessions.isEmpty { EmptyPeriodText() }
                ForEach(usage.sessions) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        metric(row.title ?? row.sessionKey, TokenFormat.grouped(row.counts.displayedTokens))
                        note("\(TokenFormat.calls(row.counts.calls)) · \(TokenFormat.cost(row.cost))")
                    }
                    .tokenDrillDown(.session(row.id))
                }
                note(L("Showing {0} of {1} sessions, newest first. Totals can include sessions outside this bounded list.", usage.sessions.count, usage.sessionCount))
            }
        }
    }

    private var limits: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Latest local quota observations"))
                note(L("Quotas come from model.model_call_success, not a live account API. They are latest observations per category, independent of the selected usage period; they are not computed by subtracting this period's token or cost totals."))
                if usage.quotas.isEmpty {
                    EmptyPeriodText(text: L("Unavailable — no local quota snapshot found"))
                }
                ForEach(usage.quotas) { quota in
                    heading(TokenFormat.quotaLabel(quota.category))
                    metric(L("Remaining"), TokenFormat.remaining(quota))
                    metric(L("Entitlement (requests)"), quota.entitlementRequests.map { TokenFormat.grouped($0) } ?? L("Not reported"))
                    metric(L("Unlimited"), quota.isUnlimited.map { $0 ? L("Yes") : L("No") } ?? L("Not reported"))
                    metric(L("Reset"), quota.resetDate.map { Format.dateTime($0) } ?? L("Not reported"))
                    note(L("Observed {0}", Format.dateTime(quota.observedAt)))
                }
                note(L("Missing quota fields do not mean zero remaining. Reset dates and percentages are reported observations; no entitlement or remaining-credit amount is inferred."))
                metric(L("Period cost"), TokenFormat.cost(usage.cost)).tokenDrillDown(.cost)
            }
        }
    }

    private var toolList: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                metric(L("Reported tool calls"), TokenFormat.grouped(usage.toolCalls))
                toolNote
                if usage.tools.isEmpty { EmptyPeriodText(text: L("No tool counts reported in this period")) }
                ForEach(usage.tools) { row in
                    metric(row.tool, TokenFormat.grouped(row.calls))
                        .tokenDrillDown(.tool(row.id))
                }
            }
        }
    }

    private var toolNote: some View {
        note(L("Tool counts are reported by usage records, not reconstructed tool executions. No per-tool tokens, costs, sessions, or success/failure results are included. “other” groups names beyond the stored-name bound. Missing counts do not prove a tool was never used."))
    }

    private var availability: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Coverage & source"))
                // This note is also clickable on the overview; leave it static
                // here to avoid recursively opening the same destination.
                note(L("Only session.usage_record events contribute token totals. Other accounting bases on the Agents tab are not added. No additional logs are opened by these details."))
                note(L("Retention: {0} days. Total means retained history, not account lifetime.", usage.retentionDays))
                metric(L("Tracked files"), "\(usage.lane.filesTracked)")
                metric(L("Discovered files"), "\(usage.lane.filesDiscovered)")
                metric(L("Pending usage bytes"), Format.bytes(usage.lane.pendingBytes))
                metric(L("Accepted records · all periods"), "\(usage.lane.counters.accepted)")
                metric(L("Duplicates skipped"), "\(usage.lane.counters.duplicates)")
                metric(L("Undated skipped"), "\(usage.lane.counters.undated)")
                metric(L("Incomplete records"), "\(usage.lane.counters.incomplete)")
                metric(L("Malformed records"), "\(usage.lane.counters.malformed)")
                metric(L("Oversize records"), "\(usage.lane.counters.oversize)")
                note(laneExplanation)
                if usage.lane.listingIncomplete { note(L("The latest session listing was incomplete; some logs were not read.")) }
                if usage.lane.isUpdatingBilling {
                    note(L("Updating billing in {0} files; {1} pending. Older estimated calls may become billed as existing collection catches up.", usage.lane.billingBackfillFiles, Format.bytes(usage.lane.billingBackfillPendingBytes)))
                }
                if !usage.hasAnyData {
                    note(L("No retained usage-record data is available yet. Collection may still be reading history, or retained logs may not contain this event type. Details cannot recover missing fields."))
                } else if usage.totals.calls == 0 {
                    note(L("No usage records fall in the selected period; retained data exists in other periods."))
                }
            }
        }
    }

    private var laneExplanation: String {
        switch usage.lane.state {
        case .notStarted: return L("Waiting for the first collection pass.")
        case .replaying: return L("Reading retained history; totals can grow as existing collection catches up.")
        case .caughtUp: return L("Usage ingestion is caught up with the latest collection pass, not necessarily a complete account history.")
        case .pausedAtDedupeBound: return L("Ingestion is paused at the de-duplication bound; shown usage may be incomplete until retention frees space.")
        case .writeFailed: return L("History could not be written; existing collection will retry.")
        case .rootUnavailable: return L("Session logs are unavailable; only stored usage is shown.")
        }
    }

    private var unavailable: some View {
        Card {
            note(L("This item is not available in the current snapshot. It may have no usage in the selected period, have expired from retention, or fall outside the newest-session limit. Go Back or choose another period."))
        }
    }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: label)
                .font(.system(size: 11, design: .rounded))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Text(verbatim: value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
