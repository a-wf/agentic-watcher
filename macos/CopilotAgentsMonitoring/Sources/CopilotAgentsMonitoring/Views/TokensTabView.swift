import CAMCore
import Charts
import Combine
import SwiftUI

/// Tokens tab: usage-record basis only (`session.usage_record`). Renders
/// `TokenUsageSnapshot`s; never opens sources or mixes accounting bases.
struct TokensTabView: View {
    @ObservedObject var model: AppModel
    let openSettings: () -> Void
    // Keep destinations, not copied rows: every render resolves against the
    // latest snapshot, including after a period change or retention expiry.
    @State private var details: [TokenDetailDestination] = []
    /// Currentness check on the header's 1 s cadence, without re-rendering
    /// the tab each second: a previous day's/zone's frame queues the shared
    /// rollover (clear + one request), whose publication re-renders the tab.
    /// Every render also filters through `model.tokenUsage`. No query per tick.
    private let currentnessClock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            topBar
            TokensSubTabs(selection: $model.tokensView)
            Divider().overlay(Theme.stroke)
            ZStack {
                // Keep the overview mounted at the same size while details
                // cover it, preserving its native macOS 13 scroll offset.
                usageScrollView()
                    .opacity(details.isEmpty ? 1 : 0)
                    .disabled(!details.isEmpty)
                    .allowsHitTesting(details.isEmpty)
                    .accessibilityHidden(!details.isEmpty)
                if let destination = details.last {
                    VStack(spacing: 0) {
                        HStack {
                            Button {
                                details.removeLast()
                            } label: {
                                Label(L("Back"), systemImage: "chevron.left")
                            }
                            .buttonStyle(.plain)
                            .keyboardShortcut("[", modifiers: .command)
                            .accessibilityLabel(L("Back to previous Tokens view"))
                            Spacer()
                            Text(verbatim: destination.title)
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        usageScrollView(destination: destination)
                            // Only detail navigation starts a fresh scroll
                            // view at the top; never recreate the overview.
                            .id(details.count)
                    }
                }
            }
            .onChange(of: model.tokensView) { _ in details.removeAll() }
            Divider().overlay(Theme.stroke)
            TokensBottomBar(model: model, openSettings: openSettings)
        }
        .onReceive(currentnessClock) { now in
            _ = model.displayedAccounting(now: now)
        }
    }

    private func usageScrollView(destination: TokenDetailDestination? = nil) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let usage = model.tokenUsage {
                    // The shown data may belong to the previous period
                    // until the new response arrives: dim it and say so.
                    let stale = usage.period != model.tokenPeriod
                    if stale && model.tokenPeriodUnavailable == model.tokenPeriod {
                        // The selected period's read failed: say so (never
                        // zero, never endless loading) and show no other
                        // period's numbers as if they were this one.
                        Card {
                            Label(L("{0} unavailable: stored usage records could not be read. Retrying with the next update.", TokenFormat.periodTitle(model.tokenPeriod)),
                                  systemImage: "exclamationmark.triangle")
                                .font(.system(size: 11, design: .rounded))
                                .foregroundStyle(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        if stale {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(verbatim: L("Loading {0}…", TokenFormat.periodTitle(model.tokenPeriod)))
                                    .font(.system(size: 10.5, design: .rounded))
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            if let destination {
                                TokensDetailView(usage: usage, destination: destination)
                            } else {
                                content(usage)
                            }
                        }
                        .environment(\.openTokenDetail, { details.append($0) })
                        .opacity(stale ? 0.4 : 1)
                        .allowsHitTesting(!stale)
                        .accessibilityHidden(stale)
                    }
                } else if model.accountingUnavailable {
                    Card {
                        Label(L("Token usage unavailable: stored usage records could not be read."),
                              systemImage: "exclamationmark.triangle")
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Card {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L("Loading token usage…")).foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                // Separate, partial live preview from the native observer
                // (memory only): never part of the usage-record totals,
                // billing or history above, and independent of their state.
                if destination == nil, model.tokensView == .home || model.tokensView == .sessions,
                   let sessions = model.snapshot?.sessions, LiveObserverPreviewCard.hasPreview(sessions) {
                    LiveObserverPreviewCard(sessions: sessions)
                }
                // Outside the usage/loading/no-data states: prices can be
                // refreshed whatever the data state. Cost views only.
                if destination == nil, model.tokensView == .home || model.tokensView == .models {
                    ModelPricingCard(model: model)
                }
            }
            .padding(14)
        }
    }

    private var topBar: some View {
        HStack {
            Label(TokensViewInfo.title(model.tokensView), systemImage: TokensViewInfo.symbol(model.tokensView))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
            Spacer()
            Picker(L("Period"), selection: $model.tokenPeriod) {
                ForEach(TokenPeriod.allCases, id: \.self) { period in
                    Text(TokenFormat.periodTitle(period)).tag(period)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)
            .accessibilityLabel(L("Period"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func content(_ usage: TokenUsageSnapshot) -> some View {
        TokensLaneBanner(usage: usage)
        if !usage.hasAnyData {
            TokensEmptyCard(usage: usage)
            if model.tokensView == .home { LimitsCard(quotas: usage.quotas, now: usage.generatedAt) }
        } else {
            switch model.tokensView {
            case .home: TokensHomeView(usage: usage)
            case .models: TokensModelsView(usage: usage)
            case .sessions: TokensSessionsView(usage: usage)
            case .tools: TokensToolsView(usage: usage)
            }
        }
    }
}

/// Titles/symbols for the Tokens sub-tabs.
enum TokensViewInfo {
    static func title(_ view: TokensView) -> String {
        switch view {
        case .home: return L("Home")
        case .models: return L("Models")
        case .sessions: return L("Sessions")
        case .tools: return L("Tools")
        }
    }

    static func symbol(_ view: TokensView) -> String {
        switch view {
        case .home: return "house"
        case .models: return "cpu"
        case .sessions: return "list.bullet.rectangle"
        case .tools: return "wrench.and.screwdriver"
        }
    }
}

// MARK: - Sub-tabs

/// Always-visible view switcher (replaces the former bottom-bar menu).
/// Each tab is a button exposing the selected trait; ⌘1–⌘4 select.
private struct TokensSubTabs: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    @Binding var selection: TokensView

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(TokensView.allCases.enumerated()), id: \.element) { index, view in
                let selected = selection == view
                Button {
                    selection = view
                } label: {
                    Label(TokensViewInfo.title(view), systemImage: TokensViewInfo.symbol(view))
                        .font(.system(size: 11, weight: selected ? .semibold : .regular, design: .rounded))
                        .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selected ? Color.white.opacity(0.1) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                .help("\(TokensViewInfo.title(view)) (⌘\(index + 1))")
                .accessibilityLabel(TokensViewInfo.title(view))
                .accessibilityAddTraits(selected ? [.isSelected] : [])
                .accessibilityHint(L("Tokens view {0} of {1}", index + 1, TokensView.allCases.count))
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Tokens views"))
    }
}

// MARK: - Bottom bar

private struct TokensBottomBar: View {
    @ObservedObject var model: AppModel
    let openSettings: () -> Void

    var body: some View {
        HStack {
            Spacer()
            // Keeps the panel-wide ⌘Q shortcut available in this tab.
            Button(L("Quit"), action: model.quit)
                .keyboardShortcut("q")
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            Button(action: openSettings) {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help(L("Settings (opens the Agents tab settings)"))
            .accessibilityLabel(L("Settings"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

// MARK: - Shared pieces

/// "TOTAL TOKENS" headline used by every view.
struct TokenTotalHeader: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot
    var caption = "Total tokens"

    var body: some View {
        let calendar = Calendar.autoupdatingCurrent
        VStack(alignment: .leading, spacing: 3) {
            SectionTitle(text: L(caption), trailing: TokenFormat.periodCaption(
                usage.period, earliest: usage.earliestObservation, now: usage.generatedAt, calendar: calendar
            ))
            Text(verbatim: TokenFormat.grouped(usage.totals.displayedTokens))
                .font(.system(size: 34, weight: .semibold, design: .monospaced))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .accessibilityLabel(L("{0} tokens", TokenFormat.grouped(usage.totals.displayedTokens)))
                .tokenDrillDown(.tokens)
            HStack(spacing: 6) {
                Text(verbatim: TokenFormat.cost(usage.cost))
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                    .help(costHelp)
                    .accessibilityLabel(TokenFormat.costAccessibility(usage.cost))
                if usage.cost.billedCalls > 0 {
                    // Secondary unit: GitHub AI credits of the billed part.
                    Text(verbatim: TokenFormat.aiCredits(usage.cost))
                        .font(.system(size: 10.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                        .help(costHelp)
                }
                if usage.lane.isUpdatingBilling && !usage.cost.isExact {
                    Chip(text: L("Updating billing…"), symbol: "arrow.triangle.2.circlepath", tint: Theme.open)
                        .help(L("Older usage records are being re-read for Copilot billed amounts; until then they are estimated."))
                }
                if usage.totals.calls > 0 && !usage.totals.isComplete {
                    Chip(text: L("Partial"), symbol: "circle.lefthalf.filled", tint: Theme.warning)
                        .help(L("Some usage records did not report input or output tokens; those calls add only what they reported."))
                }
            }
            .accessibilityElement(children: .combine)
            .tokenDrillDown(.cost)
            HStack(spacing: 12) {
                Label(TokenFormat.calls(usage.totals.calls), systemImage: "arrow.triangle.2.circlepath")
                    .tokenDrillDown(.calls)
                Label(L("Cache details"), systemImage: "tray.2")
                    .tokenDrillDown(.cache)
            }
            .font(.system(size: 10.5, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
        }
    }

    private var costHelp: String {
        (TokenFormat.costDetails(usage.cost, updatingBilling: usage.lane.isUpdatingBilling)
            + [TokenFormat.costNote(usage.cost, billingNote: LD(usage.billingNote), pricingNote: LD(usage.pricingNote))])
            .joined(separator: "\n")
    }
}

/// Thin proportion bar (`fraction` 0…1). Decorative: rows carry the text.
struct ShareBar: View {
    let fraction: Double
    var tint: Color = Theme.measured
    var height: CGFloat = 4

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.07))
                Capsule().fill(tint.opacity(0.85))
                    .frame(width: max(fraction > 0 ? 2 : 0, proxy.size.width * CGFloat(min(max(fraction, 0), 1))))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Small family glyph for a model ID.
struct ModelGlyph: View {
    let model: String

    var body: some View {
        let family = TokenFormat.family(of: model)
        ZStack {
            Circle().fill(Self.tint(family).opacity(0.2))
            Image(systemName: Self.symbol(family))
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Self.tint(family))
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }

    static func symbol(_ family: TokenFormat.ModelFamily) -> String {
        switch family {
        case .anthropic: return "asterisk"
        case .openai: return "circle.hexagongrid"
        case .google: return "sparkle"
        case .xai: return "xmark"
        case .other: return "cpu"
        }
    }

    static func tint(_ family: TokenFormat.ModelFamily) -> Color {
        switch family {
        case .anthropic: return Theme.reported
        case .openai: return Theme.measured
        case .google: return Theme.open
        case .xai: return Theme.textSecondary
        case .other: return Theme.textTertiary
        }
    }
}

/// Lane progress/health; shown only when not simply caught up. The same
/// wording is used on the Agents tab (`TokensLaneBanner.message(for:)`), so
/// both pages describe the shared accounting state identically.
struct TokensLaneBanner: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot

    var body: some View {
        if let message = Self.message(for: usage.lane) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: message.symbol).foregroundStyle(message.tint)
                Text(verbatim: message.text)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .tokenDrillDown(.availability)
        }
    }

    static func message(for lane: TokenLaneStatus) -> (text: String, symbol: String, tint: Color)? {
        let billing = lane.isUpdatingBilling
            ? (lane.billingBackfillFiles == 1
               ? L("Updating billing: re-reading {0} session log for Copilot billed amounts ({1} left); older calls are estimated until then.", lane.billingBackfillFiles, Format.bytes(lane.billingBackfillPendingBytes))
               : L("Updating billing: re-reading {0} session logs for Copilot billed amounts ({1} left); older calls are estimated until then.", lane.billingBackfillFiles, Format.bytes(lane.billingBackfillPendingBytes)))
            : nil
        switch lane.state {
        case .replaying:
            return (L("Reading usage records from retained session logs… {0} left. Totals grow as history is replayed.", Format.bytes(lane.pendingBytes)) + (billing.map { " " + $0 } ?? ""),
                    "arrow.triangle.2.circlepath", Theme.open)
        case .pausedAtDedupeBound:
            return (L("Usage-record ingestion paused: the de-duplication bound ({0} records) is full. Shown totals may be incomplete; ingestion resumes when retention frees space.", TokenFormat.grouped(Int64(lane.receiptCapacity))),
                    "pause.circle", Theme.warning)
        case .writeFailed:
            return (L("Usage-record history could not be written; retrying."), "exclamationmark.triangle", Theme.warning)
        case .rootUnavailable:
            return (L("Session logs unavailable; showing stored usage only."), "slash.circle", Theme.textTertiary)
        case .notStarted:
            return (L("Waiting for the first collection pass…"), "hourglass", Theme.textTertiary)
        case .caughtUp:
            if let billing { return (billing, "arrow.triangle.2.circlepath", Theme.open) }
            if lane.listingIncomplete {
                return (L("Session listing incomplete this pass; some logs were not read."), "circle.lefthalf.filled", Theme.warning)
            }
            return nil
        }
    }
}

private struct TokensEmptyCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let usage: TokenUsageSnapshot

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                Label(L("No usage-record data"), systemImage: "tray")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                Text(verbatim: detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tokenDrillDown(.availability)
        }
    }

    private var detail: String {
        switch usage.lane.state {
        case .replaying, .notStarted:
            return L("Retained session logs are still being read for session.usage_record events.")
        default:
            return L("No session.usage_record events were found in session logs modified within the last {0} days. This tab, the header and the Agents tab's Today, history and session usage all use only that source; other usage sources appear only as Agents-tab diagnostics.", usage.retentionDays)
        }
    }
}

/// Empty-period placeholder inside a card.
struct EmptyPeriodText: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    var text = "No usage in this period"

    var body: some View {
        Text(verbatim: L(text))
            .font(.system(size: 11, design: .rounded))
            .foregroundStyle(Theme.textTertiary)
    }
}
