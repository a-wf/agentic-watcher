import CAMCore
import SwiftUI

/// Format bucket boundaries in the snapshot's local time zone.
func tokenBucketLabel(_ date: Date, timeZoneIdentifier: String, includesTime: Bool = false) -> String {
    var calendar = Calendar.current
    calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? calendar.timeZone
    let formatter = DateFormatter()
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
        case .tokens: return "Token breakdown"
        case .cost: return "Cost & AI credits"
        case .calls: return "Model calls"
        case .cache: return "Cache & reasoning"
        case .limits: return "Copilot limits"
        case .models: return "Model breakdown"
        case .sessions: return "Session breakdown"
        case .tools: return "Tool calls"
        case .provider: return "Provider usage"
        case .model: return "Model usage"
        case .session: return "Session usage"
        case .tool: return "Tool usage"
        case .activity: return "Daily activity"
        case .day: return "Day activity"
        case .trend: return "Token trend"
        case .trendPoint: return "Trend interval"
        case .availability: return "Data availability"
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
        .accessibilityHint("Opens \(destination.title) in this panel")
    }
}

extension View {
    func tokenDrillDown(_ destination: TokenDetailDestination) -> some View {
        modifier(TokenDrillDown(destination: destination))
    }
}

struct TokensDetailView: View {
    let usage: TokenUsageSnapshot
    let destination: TokenDetailDestination

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: destination.title, trailing: TokenFormat.periodTitle(usage.period))
            note("Snapshot \(Format.dateTime(usage.generatedAt)) · \(usage.timeZoneIdentifier). Values refresh with the Tokens snapshot.")
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch destination {
        case .tokens, .calls, .cache:
            countsCard(usage.totals)
            if destination == .calls {
                note("A model call is one contributing session.usage_record event, not a user message or tool invocation. Tool counts are reported separately.")
            }
            modelList(usage.models)
            sessionList
        case .cost:
            costCard(usage.cost)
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
                note("Provider: \(TokenFormat.providerName(row.provider))\nModel ID: \(row.model.isEmpty ? "Not reported" : row.model)")
                countsCard(row.counts)
                costCard(row.cost)
                note("This is the selected period's provider/model aggregate. Per-session attribution for this model is not included in the snapshot.")
            } else {
                unavailable
            }
        case .sessions:
            sessionList
        case .session(let id):
            if let row = usage.sessions.first(where: { $0.id == id }) {
                heading(row.title ?? row.sessionKey)
                note("Session: \(row.sessionKey)")
                if let latest = row.latestAt { note("Latest usage: \(Format.dateTime(latest))") }
                countsCard(row.counts)
                costCard(row.cost)
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: "Reported providers & models")
                        ForEach(row.providers, id: \.self) { heading(TokenFormat.providerName($0)) }
                        ForEach(row.models, id: \.self) { heading(TokenFormat.modelName($0)) }
                        note("These are distinct labels seen in this session during the selected period. Per-model counts, costs, and provider/model pairings within a session are not available in this snapshot.")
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
                        metric("Reported tool calls", TokenFormat.grouped(row.calls))
                        metric("Share of reported tool calls", TokenFormat.share(row.calls, of: usage.toolCalls))
                        toolNote
                    }
                }
            } else {
                unavailable
            }
        case .activity:
            note("Fixed activity window, independent of the selected period. \(usage.activeDays) days have reported tokens or calls. This is retained usage, not a complete account history.")
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(usage.heatmap.reversed()) { point in
                        metric(bucketLabel(point.day),
                               "\(TokenFormat.grouped(point.tokens)) tokens · \(TokenFormat.calls(point.calls))")
                            .tokenDrillDown(.day(point.day))
                    }
                    if usage.heatmap.isEmpty { EmptyPeriodText(text: "No activity window available") }
                }
            }
        case .day(let day):
            if let point = usage.heatmap.first(where: { $0.day == day }) {
                heading(bucketLabel(point.day))
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        metric("Reported input + output", TokenFormat.grouped(point.tokens))
                        metric("Model calls", TokenFormat.grouped(point.calls))
                        note("Local calendar day in the fixed activity window, independent of the period selector. Zero means no reported usage in this bucket, not proof of no activity. Category, cost, and session breakdowns for this day are not included.")
                    }
                }
            } else {
                unavailable
            }
        case .trend:
            note("Reported input + output by local \(usage.trendGranularity == .hour ? "hour" : "day") in the selected period. Missing token fields contribute only what was reported.")
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(usage.trend) { point in
                        metric(bucketLabel(point.start, includesTime: usage.trendGranularity == .hour), "\(TokenFormat.grouped(point.tokens)) tokens")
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
                        metric("Reported input + output", TokenFormat.grouped(point.tokens))
                        note("Interval begins at this local \(usage.trendGranularity == .hour ? "hour" : "day"). No category, cost, call-count, or session breakdown is available for this interval in the snapshot.")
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
                SectionTitle(text: "Usage-record counts")
                metric("Reported input + output", TokenFormat.grouped(counts.displayedTokens))
                metric("Model calls", TokenFormat.grouped(counts.calls))
                stat("Input (includes cache)", counts.input, calls: counts.calls)
                stat("Output", counts.output, calls: counts.calls)
                stat("Cache read · of input", counts.cacheRead, calls: counts.calls)
                stat("Cache write · of input", counts.cacheWrite, calls: counts.calls)
                stat("Reasoning · of output", counts.reasoning, calls: counts.calls)
                metric("Cache hit ratio", counts.cacheHitRatio.map { String(format: "%.1f%%", $0 * 100) } ?? "Unavailable")
                metric("Output tokens / second", counts.outputTokensPerSecond.map { String(format: "%.1f", $0) } ?? "Unavailable")
                note("Total = reported input + output. Cache and reasoning are “of which” categories and are never added again. Unknown fields are not zero; partial sums include only reporting calls. Cache hit ratio requires input and cache-read counts for every call. Throughput uses only calls reporting both output and duration.")
            }
        }
    }

    private func stat(_ label: String, _ stat: TokenStat, calls: Int64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            metric(label, stat.isUnknown ? "Unavailable" : TokenFormat.grouped(stat.sum))
            note("\(TokenFormat.grouped(stat.known)) of \(TokenFormat.grouped(calls)) calls reported this field")
        }
    }

    private func costCard(_ cost: CostEstimate) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: "Cost & AI credits")
                metric("Shown cost", TokenFormat.cost(cost))
                    .accessibilityLabel(TokenFormat.costAccessibility(cost))
                ForEach(Array(TokenFormat.costDetails(cost, updatingBilling: usage.lane.isUpdatingBilling).enumerated()), id: \.offset) { _, line in
                    note(line)
                }
                metric("Copilot-billed calls", TokenFormat.grouped(cost.billedCalls))
                metric("Fallback-priced calls", TokenFormat.grouped(cost.pricedCalls))
                metric("Unpriced calls", TokenFormat.grouped(cost.unpricedCalls))
                if cost.billedCalls == 0 {
                    note("Billed AI credits are unavailable for these calls; an API-price estimate is not a Copilot bill or an estimate of billed credits.")
                }
                note("1 billed AI credit = $0.01. Credits describe only the Copilot-billed portion; dollar and credit displays are rounded.")
                note("For aggregates mixing billed and unbilled calls, fallback pricing is scaled to the unbilled token share of each stored row (call share if no tokens were reported). It is approximate, not an exact per-call bill.")
                note(TokenFormat.costNote(cost, billingNote: usage.billingNote, pricingNote: usage.pricingNote))
                note(usage.pricingProvenance)
            }
        }
    }

    private func modelList(_ rows: [TokenModelRow]) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: "Models", trailing: "\(rows.count)")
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
                SectionTitle(text: "Sessions", trailing: "\(usage.sessionCount)")
                if usage.sessions.isEmpty { EmptyPeriodText() }
                ForEach(usage.sessions) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        metric(row.title ?? row.sessionKey, TokenFormat.grouped(row.counts.displayedTokens))
                        note("\(TokenFormat.calls(row.counts.calls)) · \(TokenFormat.cost(row.cost))")
                    }
                    .tokenDrillDown(.session(row.id))
                }
                note("Showing \(usage.sessions.count) of \(usage.sessionCount) sessions, newest first. Totals can include sessions outside this bounded list.")
            }
        }
    }

    private var limits: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: "Latest local quota observations")
                note("Quotas come from model.model_call_success, not a live account API. They are latest observations per category, independent of the selected usage period; they are not computed by subtracting this period's token or cost totals.")
                if usage.quotas.isEmpty {
                    EmptyPeriodText(text: "Unavailable — no local quota snapshot found")
                }
                ForEach(usage.quotas) { quota in
                    heading(TokenFormat.quotaLabel(quota.category))
                    metric("Remaining", TokenFormat.remaining(quota))
                    metric("Entitlement (requests)", quota.entitlementRequests.map { TokenFormat.grouped($0) } ?? "Not reported")
                    metric("Unlimited", quota.isUnlimited.map { $0 ? "Yes" : "No" } ?? "Not reported")
                    metric("Reset", quota.resetDate.map { Format.dateTime($0) } ?? "Not reported")
                    note("Observed \(Format.dateTime(quota.observedAt))")
                }
                note("Missing quota fields do not mean zero remaining. Reset dates and percentages are reported observations; no entitlement or remaining-credit amount is inferred.")
                metric("Period cost", TokenFormat.cost(usage.cost)).tokenDrillDown(.cost)
            }
        }
    }

    private var toolList: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                metric("Reported tool calls", TokenFormat.grouped(usage.toolCalls))
                toolNote
                if usage.tools.isEmpty { EmptyPeriodText(text: "No tool counts reported in this period") }
                ForEach(usage.tools) { row in
                    metric(row.tool, TokenFormat.grouped(row.calls))
                        .tokenDrillDown(.tool(row.id))
                }
            }
        }
    }

    private var toolNote: some View {
        note("Tool counts are reported by usage records, not reconstructed tool executions. No per-tool tokens, costs, sessions, or success/failure results are included. “other” groups names beyond the stored-name bound. Missing counts do not prove a tool was never used.")
    }

    private var availability: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: "Coverage & source")
                // This note is also clickable on the overview; leave it static
                // here to avoid recursively opening the same destination.
                note("Only session.usage_record events contribute token totals. Other accounting bases on the Agents tab are not added. No additional logs are opened by these details.")
                note("Retention: \(usage.retentionDays) days. Total means retained history, not account lifetime.")
                metric("Tracked files", "\(usage.lane.filesTracked)")
                metric("Discovered files", "\(usage.lane.filesDiscovered)")
                metric("Pending usage bytes", Format.bytes(usage.lane.pendingBytes))
                metric("Accepted records · all periods", "\(usage.lane.counters.accepted)")
                metric("Duplicates skipped", "\(usage.lane.counters.duplicates)")
                metric("Undated skipped", "\(usage.lane.counters.undated)")
                metric("Incomplete records", "\(usage.lane.counters.incomplete)")
                metric("Malformed records", "\(usage.lane.counters.malformed)")
                metric("Oversize records", "\(usage.lane.counters.oversize)")
                note(laneExplanation)
                if usage.lane.listingIncomplete { note("The latest session listing was incomplete; some logs were not read.") }
                if usage.lane.isUpdatingBilling {
                    note("Updating billing in \(usage.lane.billingBackfillFiles) files; \(Format.bytes(usage.lane.billingBackfillPendingBytes)) pending. Older estimated calls may become billed as existing collection catches up.")
                }
                if !usage.hasAnyData {
                    note("No retained usage-record data is available yet. Collection may still be reading history, or retained logs may not contain this event type. Details cannot recover missing fields.")
                } else if usage.totals.calls == 0 {
                    note("No usage records fall in the selected period; retained data exists in other periods.")
                }
            }
        }
    }

    private var laneExplanation: String {
        switch usage.lane.state {
        case .notStarted: return "Waiting for the first collection pass."
        case .replaying: return "Reading retained history; totals can grow as existing collection catches up."
        case .caughtUp: return "Usage ingestion is caught up with the latest collection pass, not necessarily a complete account history."
        case .pausedAtDedupeBound: return "Ingestion is paused at the de-duplication bound; shown usage may be incomplete until retention frees space."
        case .writeFailed: return "History could not be written; existing collection will retry."
        case .rootUnavailable: return "Session logs are unavailable; only stored usage is shown."
        }
    }

    private var unavailable: some View {
        Card {
            note("This item is not available in the current snapshot. It may have no usage in the selected period, have expired from retention, or fall outside the newest-session limit. Go Back or choose another period.")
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
