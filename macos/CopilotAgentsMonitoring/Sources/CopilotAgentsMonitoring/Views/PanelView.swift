import AppKit
import CAMCore
import SwiftUI

/// Anchored menu-bar popover root. Pages toggled from the header: Agents (all observed
/// sessions, each with its observed sub-agent invocations nested beneath it),
/// Tokens (see `TokensTabView`), and Pets (see `PetPageView`). Every primary usage figure (Agents
/// Today/history/session usage, header, Tokens) is a projection of the one
/// shared usage-record frame (`AppModel.accounting`).
struct PanelView: View {
    static let contentWidth: CGFloat = 468
    static let contentHeight: CGFloat = 660
    static let agentsViewport = "agents-viewport"

    @ObservedObject var model: AppModel
    let isPinned: Bool
    let isPopoverVisible: Bool
    let togglePin: () -> Void
    @State private var showCoverage = false
    @State private var showSettings = false
    /// Consumed by the Agents scroll view, whether already on screen or
    /// opened from the Tokens gear.
    @State private var pendingSettingsScroll = false

    var body: some View {
        VStack(spacing: 0) {
            HeaderView(model: model, isPinned: isPinned, togglePin: togglePin)
            Divider().overlay(Theme.stroke)
            switch model.panelTab {
            case .agents:
                GeometryReader { viewport in
                    agentsContent(visibleHeight: isPopoverVisible ? viewport.size.height : 0)
                }
                .coordinateSpace(name: Self.agentsViewport)
                Divider().overlay(Theme.stroke)
                FooterBar(model: model, openSettings: openSettings)
            case .tokens:
                TokensTabView(model: model, openSettings: openSettings)
            case .pets:
                PetPageView(model: model)
            }
        }
        .frame(width: Self.contentWidth, height: Self.contentHeight)
        .background(Theme.background)
        .foregroundStyle(Theme.textPrimary)
        .environment(\.colorScheme, .dark)
        // Dates/numbers SwiftUI formats itself follow the interface language
        // (re-evaluated when `model.appLanguage` changes).
        .environment(\.locale, model.appLanguage == .english ? Locale.autoupdatingCurrent : Localization.formatLocale)
    }

    private func openSettings() {
        showSettings = true
        pendingSettingsScroll = true
        if model.panelTab != .agents { model.panelTab = .agents }
    }

    private func agentsContent(visibleHeight: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let snapshot = model.snapshot {
                        SessionsSection(model: model, snapshot: snapshot, visibleHeight: visibleHeight)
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
                                    .accessibilityHidden(true)
                                Text(L("Waiting for the first session scan…"))
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                    SettingsCard(model: model, expanded: $showSettings)
                        .id(Self.settingsAnchor)
                }
                .padding(14)
            }
            .onAppear { scrollToSettingsIfNeeded(proxy) }
            .onChange(of: pendingSettingsScroll) { _ in scrollToSettingsIfNeeded(proxy) }
        }
    }

    private func scrollToSettingsIfNeeded(_ proxy: ScrollViewProxy) {
        guard pendingSettingsScroll else { return }
        pendingSettingsScroll = false
        DispatchQueue.main.async { proxy.scrollTo(Self.settingsAnchor, anchor: .top) }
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
                Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(L("Agentic Watcher"))
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                    Text(verbatim: freshness(now: context.date))
                        .font(.system(size: 10.5, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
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
                .help(model.panelTab == .tokens ? L("Show agents") : L("Show token usage"))
                .accessibilityLabel(model.panelTab == .tokens ? L("Show agents") : L("Show token usage"))
                .keyboardShortcut("t")
                // Pet (between Tokens and Pin): animates only while this
                // popover is open; see Pets/PetViews.swift.
                PetHeaderButton(model: model, now: context.date)
                Button(action: togglePin) {
                    Image(systemName: isPinned ? "pin.slash" : "pin")
                }
                .buttonStyle(.borderless)
                .help(isPinned
                      ? L("Unpin this popup; outside clicks will dismiss it")
                      : L("Keep this popup open when you click elsewhere"))
                .accessibilityLabel(isPinned ? L("Unpin popup") : L("Pin popup"))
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
                .help(model.isRefreshing ? L("Waiting for one scan pass to finish") : L("Scan now: request one bounded pass"))
                .accessibilityLabel(model.isRefreshing ? L("Waiting for one scan pass to finish") : L("Scan now"))
                .accessibilityHint(model.isRefreshing ? "" : L("Requests one bounded pass, not a full sync."))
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
                    Text(verbatim: LD(period.shortLabel).uppercased())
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
                     ?? (model.headerSummaryUnavailable ? L("unavailable") : L("loading…")))
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(details)
        .contextMenu {
            Button(L("Open Tokens tab")) { model.openTokensTabForHeaderPeriod() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(details)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(L("Switches the header to {0}. Open the context menu to show the Tokens tab for {1}.",
                             Self.lowercasedTitle(period.toggled.title), Self.lowercasedTitle(period.title)))
        .accessibilityAction(named: L("Open Tokens tab")) { model.openTokensTabForHeaderPeriod() }
    }

    /// A period title inside a sentence: lowercased in English (as before),
    /// unchanged in Chinese (which would otherwise lowercase "Token").
    private static func lowercasedTitle(_ title: String) -> String {
        Localization.isEnglish ? title.lowercased() : LD(title)
    }

    private func headerSummaryDetails(_ summary: HeaderTokenSummary?, period: HeaderTokenPeriod) -> String {
        let toggle = L("Click to show {0} · right-click to open Tokens · {1}",
                       Self.lowercasedTitle(period.toggled.title), period == .day ? L("Day") : L("Month"))
        guard let summary else {
            let state = model.headerSummaryUnavailable ? L("Unavailable") : L("Loading…")
            return [LD(period.title), state, toggle].joined(separator: "\n")
        }
        let since = summary.periodStart.map { L("Since {0}", TokenFormat.shortDate($0, calendar: model.headerCalendar)) }
            ?? (period == .day ? L("Today") : L("This month"))
        return ([
            LD(period.title),
            since,
            L("{0} tokens (input {1}, output {2})", TokenFormat.grouped(summary.tokens),
              TokenFormat.grouped(summary.input), TokenFormat.grouped(summary.output)),
            TokenFormat.calls(summary.calls),
        ] + TokenFormat.costDetails(summary.cost, updatingBilling: summary.billingUpdating) + [
            L("Usage records · updated {0}", Format.dateTime(summary.generatedAt)),
            toggle,
        ]).joined(separator: "\n")
    }

    private var watchChip: some View {
        switch model.watchMode {
        case .starting:
            return Chip(text: L("Starting"), symbol: "hourglass")
        case .fileEvents:
            return Chip(text: L("Live · poll {0}s", model.settings.pollIntervalSeconds), symbol: "dot.radiowaves.left.and.right", tint: Theme.measured)
        case .pollingOnly:
            return Chip(text: L("Polling {0}s", model.settings.pollIntervalSeconds), symbol: "timer", tint: Theme.warning)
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
        if let date = model.lastManualRefreshAt {
            parts.append(L("Last completed manual scan {0}", Format.dateTime(date)))
        }
        switch model.watchMode {
        case .starting: parts.append(L("Watch starting"))
        case .fileEvents: parts.append(L("File events with polling fallback every {0} seconds", model.settings.pollIntervalSeconds))
        case .pollingOnly: parts.append(L("Polling only every {0} seconds", model.settings.pollIntervalSeconds))
        }
        guard let snapshot = model.snapshot else { return parts.joined(separator: " · ") }
        parts.append(L("Latest scan snapshot: {0}", Format.dateTime(snapshot.generatedAt)))
        parts.append(snapshot.lastNewDataAt.map { L("new data {0}", Format.relative($0, now: now)) } ?? L("No new data recorded"))
        parts.append(snapshot.backfillInProgress ? L("Updating history; more bounded passes remain") : L("No history backfill pending"))
        parts.append(L("A completed scan confirms one bounded pass, not complete source coverage"))
        return parts.joined(separator: " · ")
    }
}

// MARK: - Footer

private struct FooterBar: View {
    @ObservedObject var model: AppModel
    let openSettings: () -> Void

    var body: some View {
        HStack {
            if let snapshot = model.snapshot {
                Label(storeText(snapshot.store), systemImage: storeSymbol(snapshot.store))
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .help(storeText(snapshot.store))
            }
            Spacer()
            Button(action: openSettings) {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help(L("Open Agents settings"))
            .accessibilityLabel(L("Open Agents settings"))
            Button(L("Quit"), action: model.quit)
                .buttonStyle(.borderless)
                .keyboardShortcut("q")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func storeText(_ status: StoreStatus) -> String {
        switch status {
        case .persistent: return L("Aggregates & cursors stored locally · no raw events")
        case .inMemory: return L("Memory only")
        case .inMemoryFallback(let message), .writeFailed(let message), .resetFailed(let message): return LD(message)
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
