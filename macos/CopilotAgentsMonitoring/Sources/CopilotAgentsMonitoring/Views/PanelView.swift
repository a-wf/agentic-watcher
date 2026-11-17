import CAMCore
import SwiftUI

/// Anchored menu-bar popover root. Two tabs toggled from the header: Agents (all observed
/// sessions, each with its observed sub-agent invocations nested beneath it)
/// and Tokens (see `TokensTabView`). Every primary usage figure (Agents
/// Today/history/session usage, header, Tokens) is a projection of the one
/// shared usage-record frame (`AppModel.accounting`).
struct PanelView: View {
    static let contentWidth: CGFloat = 468
    static let contentHeight: CGFloat = 660

    @ObservedObject var model: AppModel
    let isPinned: Bool
    let togglePin: () -> Void
    @State private var showCoverage = false
    @State private var showSettings = false
    /// Set by the Tokens tab's gear; consumed when the Agents tab appears.
    @State private var pendingSettingsScroll = false

    var body: some View {
        VStack(spacing: 0) {
            HeaderView(model: model, isPinned: isPinned, togglePin: togglePin)
            Divider().overlay(Theme.stroke)
            switch model.panelTab {
            case .agents:
                agentsContent
                Divider().overlay(Theme.stroke)
                FooterBar(model: model)
            case .tokens:
                TokensTabView(model: model, openSettings: openSettings)
            }
        }
        .frame(width: Self.contentWidth, height: Self.contentHeight)
        .background(Theme.background)
        .foregroundStyle(Theme.textPrimary)
        .environment(\.colorScheme, .dark)
    }

    /// The Tokens tab reuses the existing settings: switch to Agents, expand
    /// the settings card and scroll to it.
    private func openSettings() {
        showSettings = true
        pendingSettingsScroll = true
        model.panelTab = .agents
    }

    private var agentsContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let snapshot = model.snapshot {
                        SessionsSection(model: model, snapshot: snapshot)
                        // Usage-record accounting: projections of the same
                        // frame as the header and the Tokens tab.
                        // Re-filtered on the header's 1 s clock, so a
                        // previous day's frame disappears here exactly
                        // when it does in the header.
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let frame = model.displayedAccounting(now: context.date)
                            VStack(alignment: .leading, spacing: 12) {
                                TodayUsageCard(
                                    frame: frame, unavailable: model.accountingUnavailable,
                                    listedSessionKeys: Set(snapshot.sessions.map(\.key))
                                )
                                AccountingHistoryStrip(frame: frame, unavailable: model.accountingUnavailable)
                            }
                        }
                        // Other usage sources: diagnostics only, never added.
                        UsageDiagnosticsCard(snapshot: snapshot)
                        CoverageCard(snapshot: snapshot, expanded: $showCoverage)
                    } else {
                        Card {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Discovering sessions…").foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                    SettingsCard(model: model, expanded: $showSettings)
                        .id(Self.settingsAnchor)
                }
                .padding(14)
            }
            .onAppear {
                guard pendingSettingsScroll else { return }
                pendingSettingsScroll = false
                DispatchQueue.main.async { proxy.scrollTo(Self.settingsAnchor, anchor: .top) }
            }
        }
    }

    private static let settingsAnchor = "settings-card"
}

// MARK: - Header

private struct HeaderView: View {
    @ObservedObject var model: AppModel
    let isPinned: Bool
    let togglePin: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LinearGradient(colors: [Theme.measured.opacity(0.9), Theme.open.opacity(0.8)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "rectangle.stack")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.black.opacity(0.75))
                }
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Agentic Watcher")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                    Text(verbatim: freshness(now: context.date))
                        .font(.system(size: 10.5, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .help(freshnessDetails(now: context.date))
                        .accessibilityLabel(freshnessDetails(now: context.date))
                }
                Spacer()
                headerSummary(now: context.date)
                    .fixedSize()
                    .layoutPriority(1)
                watchChip
                    .fixedSize()
                    .layoutPriority(1)
                Button {
                    model.panelTab = model.panelTab == .tokens ? .agents : .tokens
                } label: {
                    Image(systemName: model.panelTab == .tokens ? "rectangle.stack" : "chart.bar.xaxis")
                }
                .buttonStyle(.borderless)
                .help(model.panelTab == .tokens ? "Show agents" : "Show token usage")
                .accessibilityLabel(model.panelTab == .tokens ? "Show agents" : "Show token usage")
                .keyboardShortcut("t")
                Button(action: togglePin) {
                    Image(systemName: isPinned ? "pin.slash" : "pin")
                }
                .buttonStyle(.borderless)
                .help(isPinned
                      ? "Unpin this popup; outside clicks will dismiss it"
                      : "Keep this popup open when you click elsewhere")
                .accessibilityLabel(isPinned ? "Unpin popup" : "Pin popup")
                .keyboardShortcut("p", modifiers: [.command, .shift])
                Button(action: model.refresh) {
                    if model.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(model.isRefreshing)
                .help(model.isRefreshing ? "Refreshing: waiting for a collection pass to finish" : "Scan now")
                .accessibilityLabel(model.isRefreshing ? "Refreshing" : "Scan now")
                .keyboardShortcut("r")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    /// Tokens and estimated cost (usage-record basis) for the header period
    /// (Today or Month), always labelled with that period, including while
    /// loading or unavailable. Clicking toggles the period in place (no
    /// navigation); the context menu opens the Tokens tab on that period.
    /// A summary that no longer describes the current local day/month is
    /// never shown (checked against the 1 s timeline as well as by the model).
    private func headerSummary(now: Date) -> some View {
        let period = model.headerTokenPeriod
        // Same currentness filter as the Agents tab's usage views.
        let summary = model.displayedAccounting(now: now)
            .flatMap { $0.projection(period.tokenPeriod) }
            .map { HeaderTokenSummary($0, period: period) }
        let details = headerSummaryDetails(summary, period: period)
        return Button {
            model.toggleHeaderTokenPeriod()
        } label: {
            VStack(alignment: .trailing, spacing: 0) {
                HStack(spacing: 4) {
                    Text(verbatim: period.shortLabel.uppercased())
                        .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                    if let summary {
                        Text(verbatim: TokenFormat.compact(summary.tokens))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    } else if model.headerSummaryUnavailable {
                        Text(verbatim: "—")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                }
                Text(verbatim: summary.map { TokenFormat.headerCost($0.cost) }
                     ?? (model.headerSummaryUnavailable ? "unavailable" : "loading…"))
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(details)
        .contextMenu {
            Button("Open Tokens tab") { model.openTokensTabForHeaderPeriod() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(details)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Switches the header to \(period.toggled.title.lowercased()). Open the context menu to show the Tokens tab for \(period.title.lowercased()).")
        .accessibilityAction(named: "Open Tokens tab") { model.openTokensTabForHeaderPeriod() }
    }

    private func headerSummaryDetails(_ summary: HeaderTokenSummary?, period: HeaderTokenPeriod) -> String {
        let toggle = "Click to show \(period.toggled.title.lowercased()) · right-click to open Tokens · \(period == .day ? "Day" : "Month")"
        guard let summary else {
            let state = model.headerSummaryUnavailable ? "Unavailable" : "Loading…"
            return [period.title, state, toggle].joined(separator: "\n")
        }
        let since = summary.periodStart.map { "Since \(TokenFormat.shortDate($0, calendar: model.headerCalendar))" }
            ?? (period == .day ? "Today" : "This month")
        return ([
            period.title,
            since,
            "\(TokenFormat.grouped(summary.tokens)) tokens (input \(TokenFormat.grouped(summary.input)), output \(TokenFormat.grouped(summary.output)))",
            TokenFormat.calls(summary.calls),
        ] + TokenFormat.costDetails(summary.cost, updatingBilling: summary.billingUpdating) + [
            "Usage records · updated \(Format.dateTime(summary.generatedAt))",
            toggle,
        ]).joined(separator: "\n")
    }

    private var watchChip: some View {
        switch model.watchMode {
        case .starting:
            return Chip(text: "Starting", symbol: "hourglass")
        case .fileEvents:
            return Chip(text: "Live · poll \(model.settings.pollIntervalSeconds)s", symbol: "dot.radiowaves.left.and.right", tint: Theme.measured)
        case .pollingOnly:
            return Chip(text: "Polling \(model.settings.pollIntervalSeconds)s", symbol: "timer", tint: Theme.warning)
        }
    }

    private func freshness(now: Date) -> String {
        Format.freshness(
            generatedAt: model.snapshot?.generatedAt, refreshing: model.isRefreshing,
            status: model.refreshStatus, completedAt: model.lastManualRefreshAt,
            backfilling: model.snapshot?.backfillInProgress == true, now: now
        )
    }

    private func freshnessDetails(now: Date) -> String {
        var parts = [freshness(now: now)]
        if let status = model.refreshStatus { parts.append(status) }
        if let date = model.lastManualRefreshAt {
            parts.append("Last completed manual scan \(Format.dateTime(date))")
        }
        switch model.watchMode {
        case .starting: parts.append("Watch starting")
        case .fileEvents: parts.append("File events with polling fallback every \(model.settings.pollIntervalSeconds) seconds")
        case .pollingOnly: parts.append("Polling only every \(model.settings.pollIntervalSeconds) seconds")
        }
        guard let snapshot = model.snapshot else { return parts.joined(separator: " · ") }
        parts.append("Scanned \(Format.dateTime(snapshot.generatedAt))")
        parts.append(snapshot.lastNewDataAt.map { "new data \(Format.relative($0, now: now))" } ?? "no new data this run")
        parts.append(snapshot.backfillInProgress ? "Updating history; more bounded passes remain" : "No history backfill pending")
        parts.append("A completed scan confirms one bounded pass, not complete source coverage")
        return parts.joined(separator: " · ")
    }
}

// MARK: - Footer

private struct FooterBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack {
            if let snapshot = model.snapshot {
                Label(storeText(snapshot.store), systemImage: storeSymbol(snapshot.store))
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Quit", action: model.quit)
                .buttonStyle(.borderless)
                .keyboardShortcut("q")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func storeText(_ status: StoreStatus) -> String {
        switch status {
        case .persistent: return "Aggregates & cursors stored locally · no raw events"
        case .inMemory: return "Memory only"
        case .inMemoryFallback(let message), .writeFailed(let message), .resetFailed(let message): return message
        }
    }

    private func storeSymbol(_ status: StoreStatus) -> String {
        switch status {
        case .persistent: return "lock.shield"
        case .inMemory: return "memorychip"
        case .inMemoryFallback, .writeFailed, .resetFailed: return "exclamationmark.triangle"
        }
    }
}
