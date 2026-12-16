import AppKit
import CAMCore
import Foundation
import SwiftUI

/// Main-actor UI state. Holds the latest display snapshot; transient detail
/// text inside it lives only in memory.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var snapshot: MonitorSnapshot?
    @Published private(set) var watchMode: CollectorService.WatchMode = .starting
    @Published private(set) var lastUpdateAt: Date?
    @Published private(set) var settings: MonitorSettings
    @Published var iconOnly: Bool {
        didSet { PresentationPreferences.saveIconOnly(iconOnly) }
    }
    /// Menu-bar text: main-session count (default) or Today's tokens and
    /// cost; persisted as `menuBarDisplay.v1`. Presentation only: Today
    /// comes from the shared accounting frame (no separate query).
    @Published var menuBarDisplay: MenuBarDisplay {
        didSet {
            guard menuBarDisplay != oldValue else { return }
            PresentationPreferences.saveMenuBarDisplay(menuBarDisplay)
        }
    }
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshStatus: String?
    @Published private(set) var lastManualRefreshAt: Date?
    @Published var expandedSessions: Set<String> = []
    @Published var collapsedSessions: Set<String> = []

    // MARK: Tokens tab (presentation choices persisted; data memory only)

    @Published var panelTab: PanelTab {
        didSet {
            guard panelTab != oldValue else { return }
            PresentationPreferences.saveChoice(panelTab, key: PresentationPreferences.panelTabKey)
            // Shown: fetch a fresh frame (including the selected period) now,
            // keeping the compatible current frame visible meanwhile.
            if panelTab == .tokens { restartAccounting(clear: false) }
        }
    }
    @Published var tokensView: TokensView {
        didSet {
            guard tokensView != oldValue else { return }
            PresentationPreferences.saveChoice(tokensView, key: PresentationPreferences.tokensViewKey)
        }
    }
    @Published var tokenPeriod: TokenPeriod {
        didSet {
            guard tokenPeriod != oldValue else { return }
            PresentationPreferences.saveChoice(tokenPeriod, key: PresentationPreferences.tokensPeriodKey)
            // Day and Month are in every frame; only a period the accepted
            // frame lacks (Total) needs a new one. The compatible frame
            // remains available to views that use its other periods.
            if panelTab == .tokens, accounting?.projection(tokenPeriod) == nil { restartAccounting(clear: false) }
        }
    }

    // MARK: Shared usage-record accounting

    /// The one accepted usage-record accounting frame. Agents-tab Today,
    /// 14-day history and per-session Today usage, the header summary and
    /// the Tokens tab are all projections of this single immutable value
    /// (one read, one `now`, calendar and pricing snapshot), so the pages
    /// always agree. `nil` while loading and after a history reset, pricing
    /// change, local day rollover or time-zone change (an incompatible
    /// frame is never shown as current).
    @Published private(set) var accounting: AccountingFrame?
    /// The latest usable-generation response was missing (service not
    /// running or stored aggregates unreadable) and no frame is displayed.
    @Published private(set) var accountingUnavailable = false
    /// The Tokens-tab period whose latest read failed (stored aggregates
    /// unreadable) while a compatible frame without that period (e.g. Day
    /// and Month, Total selected) stays displayed for the header and the
    /// Agents tab. Distinguishes "could not be read" from "loading"; reset
    /// to `nil` (loading) by every new restart and cleared by a frame that
    /// contains the period. Never shown as zero usage.
    @Published private(set) var tokenPeriodUnavailable: TokenPeriod?
    /// Pure serial/generation/in-flight/spacing decisions for frame requests
    /// (CAMCore, testable); this model only performs the side effects it
    /// returns. One coordinator for every page: update-driven refreshes are
    /// spaced `HeaderSummaryGate.defaultRefreshInterval` apart (the tighter
    /// `TokenRequestGate.defaultRefreshInterval` while the Tokens tab is
    /// visible); refreshes arriving meanwhile are coalesced into one
    /// follow-up and never block publication of the in-flight response.
    /// Its period is always `.day`: Today is the strictest rollover check
    /// (a month rollover is also a day rollover).
    private var accountingGate = HeaderSummaryGate(period: .day)
    /// Periods built into every frame: both header periods, so toggling the
    /// header or switching the Tokens tab between them is instant.
    static let framePeriods: Set<TokenPeriod> = [.day, .month]

    /// Tokens-tab projection: the selected period from the frame displayable
    /// now (same currentness filter as the header and Agents tab; a previous
    /// day's or time zone's frame is never exposed); while a frame for a
    /// newly selected period (Total) is loading, falls back to another
    /// period. For display, Tokens requests the exact projection instead.
    var tokenUsage: TokenUsageSnapshot? {
        guard let accounting = displayedAccounting(now: Date()) else { return nil }
        return accounting.projection(tokenPeriod)
            ?? accounting.selectedPeriod.flatMap(accounting.projection)
            ?? accounting.today
    }

    /// Header token summary (tokens + cost) for `headerTokenPeriod`, from
    /// the frame displayable now. `nil` while loading or unavailable.
    var headerSummary: HeaderTokenSummary? {
        displayedAccounting(now: Date())?.projection(headerTokenPeriod.tokenPeriod)
            .map { HeaderTokenSummary($0, period: headerTokenPeriod) }
    }
    /// Nothing is displayed because the latest response was missing.
    var headerSummaryUnavailable: Bool { accounting == nil && accountingUnavailable }

    /// Today's usage-record sums for a listed session (exact session key,
    /// uncapped) from the frame displayable at `now`. `nil` when the session
    /// has no usage records today or no current frame is available.
    func todayUsage(forSession key: String, now: Date) -> SessionTokenUsage? {
        displayedAccounting(now: now)?.todaySessions[key]
    }
    /// A non-current frame was seen at a view tick; one rollover check is
    /// queued (outside the view update).
    private var rolloverCheckScheduled = false
    /// Local start of the day after the accepted frame's day, and the task
    /// that re-checks for rollover then (so every page clears at midnight,
    /// not at the next collection pass).
    private var dayRolloverBoundary: Date?
    private var dayRolloverTask: Task<Void, Never>?

    /// Header period (Month or Today); persisted as `headerTokenPeriod.v1`.
    /// Both periods are in every frame, so changing it only re-projects.
    @Published var headerTokenPeriod: HeaderTokenPeriod {
        didSet {
            guard headerTokenPeriod != oldValue else { return }
            PresentationPreferences.saveChoice(headerTokenPeriod, key: PresentationPreferences.headerTokenPeriodKey)
        }
    }
    /// Local calendar used for day/month currency checks (follows system
    /// changes). Each request passes a fixed `Calendar.current` copy.
    let headerCalendar = Calendar.autoupdatingCurrent

    // MARK: Agents tab presentation

    @Published var showsSessionMap = false
    @Published var sessionMapDimension = PresentationPreferences.loadChoice(
        PresentationPreferences.sessionMapDimensionKey, fallback: SessionMapDimension.flat
    ) {
        didSet {
            guard sessionMapDimension != oldValue else { return }
            PresentationPreferences.saveChoice(sessionMapDimension, key: PresentationPreferences.sessionMapDimensionKey)
        }
    }
    @Published var sessionMapColor = PresentationPreferences.loadChoice(
        PresentationPreferences.sessionMapColorKey, fallback: SessionMapColor.role
    ) {
        didSet {
            guard sessionMapColor != oldValue else { return }
            PresentationPreferences.saveChoice(sessionMapColor, key: PresentationPreferences.sessionMapColorKey)
        }
    }

    /// Local acknowledgements affect presentation only, not lifecycle or counts.
    @Published var readFailures: Set<ReadFailureIdentity> = PresentationPreferences.loadReadFailures() {
        didSet {
            guard readFailures != oldValue else { return }
            PresentationPreferences.saveReadFailures(readFailures)
        }
    }

    /// The pet briefly acknowledges verified sub-agent completions
    /// (`petCompletionReactions.v1`, off by default). Presentation only.
    @Published var petCompletionReactions: Bool = PresentationPreferences.loadPetCompletionReactions() {
        didSet {
            guard petCompletionReactions != oldValue else { return }
            PresentationPreferences.savePetCompletionReactions(petCompletionReactions)
        }
    }

    /// Shared header/desktop visual cadence. Edits only persist the choice:
    /// they do not observe events or start a reaction.
    @Published var petReactionFrequency: PetReactionFrequency = PresentationPreferences.loadPetReactionFrequency() {
        didSet {
            guard petReactionFrequency != oldValue else { return }
            PresentationPreferences.savePetReactionFrequency(petReactionFrequency)
        }
    }

    @Published private(set) var petMinimumReactionDuration = PetReactionPreference.load()

    /// Shows every origin badge (Copilot · Live/Log, Pet, Mouse, You, Model)
    /// on the desktop and header pets (`petShowsOriginBadges.v1`, inheriting
    /// the legacy Copilot-only choice; on by default). Hiding them never
    /// hides the source on the Pets page, in help text, in the activity
    /// history or for VoiceOver. Saved only when the user changes it.
    @Published var petShowsOriginBadges: Bool = PresentationPreferences.loadPetShowsOriginBadges() {
        didSet {
            guard petShowsOriginBadges != oldValue else { return }
            PresentationPreferences.savePetShowsOriginBadges(petShowsOriginBadges)
        }
    }

    /// Interface language (Settings → General; `appLanguage.v1`, English
    /// by default and for existing installations). Changing it applies at
    /// once to the popover, open pet windows and the status item text, help
    /// and VoiceOver label (they observe it); monitoring, history and pet
    /// state are untouched. Saved only when the user changes it.
    @Published var appLanguage: AppLanguage = PresentationPreferences.loadAppLanguage() {
        didSet {
            guard appLanguage != oldValue else { return }
            InterfaceLanguage.shared.apply(UILanguage(rawValue: appLanguage.rawValue) ?? .english)
            PresentationPreferences.saveAppLanguage(appLanguage)
        }
    }

    /// How long one Copilot work record keeps the activity pose (1, 3 or 5
    /// minutes; default 3). A freshness limit, not a polling interval.
    @Published var petEvidenceWindow: PetEvidenceWindow = PetEvidenceWindow(
        rawValue: PresentationPreferences.loadPetEvidenceWindowSeconds()
    ) ?? .standard {
        didSet {
            guard petEvidenceWindow != oldValue else { return }
            PresentationPreferences.savePetEvidenceWindowSeconds(petEvidenceWindow.rawValue)
        }
    }

    /// Use the optional native observer feed when it is connected
    /// (`petUsesNativeObserver.v1`, on by default). Only the app's own
    /// reading is switched; nothing is installed, enabled or approved in the
    /// Copilot CLI.
    @Published var petUsesNativeObserver: Bool = PresentationPreferences.loadPetUsesNativeObserver() {
        didSet {
            guard petUsesNativeObserver != oldValue else { return }
            PresentationPreferences.savePetUsesNativeObserver(petUsesNativeObserver)
            service?.setNativeFeedEnabled(petUsesNativeObserver)
        }
    }

    /// Applies to the next Copilot cue that starts, not one already playing.
    func setPetMinimumReactionDuration(_ seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        let clamped = PetReactionDuration.clamped(seconds)
        guard clamped != petMinimumReactionDuration else { return }
        petMinimumReactionDuration = clamped
        PetReactionPreference.save(clamped)
    }

    /// Order of each session's completed sub-agents; one global persisted
    /// choice (`completedSubagentSort.v1`).
    @Published var completedSubagentSort: CompletedSubagentSort {
        didSet {
            guard completedSubagentSort != oldValue else { return }
            PresentationPreferences.saveChoice(completedSubagentSort, key: PresentationPreferences.completedSubagentSortKey)
        }
    }

    // MARK: Fallback model pricing

    /// The one active fallback-pricing snapshot. Every accounting-frame
    /// request carries it; frames built with another revision are dropped.
    @Published private(set) var pricing: ModelPricingSnapshot
    /// Cache state found at startup (offline load, no network).
    let pricingCacheState: ModelPricingCacheState
    /// A manual price refresh is running.
    @Published private(set) var isRefreshingPricing = false
    /// Last manual refresh failure (cleared by the next attempt).
    @Published private(set) var pricingRefreshError: String?
    private let pricingService: ModelPricingService
    private var pricingTask: Task<Void, Never>?
    /// Bumped per refresh and at shutdown: a completion from an older
    /// operation publishes nothing.
    private var pricingOperation = 0

    private var clockObservers: [NSObjectProtocol] = []

    private var service: CollectorService?

    init() {
        // The stored interface language applies before any text is built.
        InterfaceLanguage.shared.apply(UILanguage(rawValue: PresentationPreferences.loadAppLanguage().rawValue) ?? .english)
        settings = SettingsPersistence.load()
        iconOnly = PresentationPreferences.loadIconOnly()
        menuBarDisplay = PresentationPreferences.loadMenuBarDisplay()
        panelTab = PresentationPreferences.loadChoice(PresentationPreferences.panelTabKey, fallback: PanelTab.agents)
        tokensView = PresentationPreferences.loadChoice(PresentationPreferences.tokensViewKey, fallback: TokensView.home)
        tokenPeriod = PresentationPreferences.loadChoice(PresentationPreferences.tokensPeriodKey, fallback: TokenPeriod.day)
        headerTokenPeriod = PresentationPreferences.loadChoice(
            PresentationPreferences.headerTokenPeriodKey, fallback: HeaderTokenPeriod.defaultValue
        )
        completedSubagentSort = PresentationPreferences.loadChoice(
            PresentationPreferences.completedSubagentSortKey, fallback: CompletedSubagentSort.defaultValue
        )
        // Offline cache load only; the network is used solely by
        // `refreshModelPricing()` (explicit user action).
        let pricingService = ModelPricingService()
        self.pricingService = pricingService
        pricing = pricingService.initialSnapshot
        pricingCacheState = pricingService.initialCacheState
        let service = CollectorService(settings: settings) { [weak self] update in
            Task { @MainActor [weak self] in self?.apply(update) }
        }
        self.service = service
        // The app's observer choice applies before the first pass.
        service.setNativeFeedEnabled(petUsesNativeObserver)
        service.start()
        requestAccounting()
        observeClockChanges()
    }

    private func apply(_ update: CollectorService.Update) {
        snapshot = update.snapshot
        watchMode = update.watchMode
        lastUpdateAt = Date()
        // Each pass (including idle polling) refreshes the shared frame at
        // the gate's spacing and is also a rollover check.
        requestAccounting()
    }

    // MARK: - Tokens tab data

    /// The accepted frame if it still describes the local day (and time
    /// zone) containing `now`, else `nil`. Every page renders through this
    /// with its own clock date (header, Agents Today/history/session usage),
    /// so none can show a previous day's frame as current while another
    /// already hides it. Seeing a stale frame queues one rollover check
    /// (clear + immediate request) on the next main-actor turn; nothing is
    /// published during the view update.
    func displayedAccounting(now: Date) -> AccountingFrame? {
        guard let accounting else { return nil }
        if accounting.isCurrent(now: now, calendar: headerCalendar) { return accounting }
        scheduleRolloverCheck()
        return nil
    }

    private func scheduleRolloverCheck() {
        guard !rolloverCheckScheduled else { return }
        rolloverCheckScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.rolloverCheckScheduled = false
            self.requestAccounting()
        }
    }

    /// Re-checks for rollover just after the next local midnight following
    /// `frame`'s day (wake/clock/time-zone notifications cover sleep and
    /// clock changes). Rescheduled only when the boundary changes.
    private func scheduleDayRollover(after frame: AccountingFrame) {
        guard let start = frame.today.periodStart,
              let next = headerCalendar.date(byAdding: .day, value: 1, to: start) else { return }
        let boundary = headerCalendar.startOfDay(for: next)
        guard boundary != dayRolloverBoundary else { return }
        dayRolloverBoundary = boundary
        dayRolloverTask?.cancel()
        let delay = max(0.5, boundary.timeIntervalSinceNow + 0.5)
        dayRolloverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.dayRolloverBoundary = nil
            self.requestAccounting()
        }
    }

    /// Update-driven request (collection pass, wake, clock/day/time-zone
    /// change, coalesced follow-up). First clears a frame that no longer
    /// describes the current local day or time zone (and restarts
    /// immediately); otherwise at most one request is in flight and requests
    /// are spaced by the gate, with one delayed request serving everything
    /// coalesced. Never queried per view tick.
    private func requestAccounting() {
        guard service != nil else { return }
        let now = Date()
        if checkAccountingRollover(now: now) { return }
        let spacing = panelTab == .tokens
            ? TokenRequestGate.defaultRefreshInterval : HeaderSummaryGate.defaultRefreshInterval
        switch accountingGate.refreshRequested(now: now, interval: spacing) {
        case .queued, .alreadyScheduled:
            break
        case .requestNow:
            startAccountingRequest(accountingGate.begin(now: now))
        case .scheduleAfter(let delay, let generation):
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                // A delayed request from an older generation is dropped.
                guard let self, self.accountingGate.delayedRefreshFired(generation: generation) else { return }
                self.requestAccounting()
            }
        }
    }

    /// Invalidates older callbacks and delayed work, resets spacing and
    /// requests a frame now. `clear`: the displayed frame is incompatible
    /// (history reset, pricing change, rollover) and is removed; otherwise
    /// (Tokens tab shown, new selected period) it stays visible until the
    /// new frame arrives.
    private func restartAccounting(clear: Bool, now: Date = Date()) {
        if clear { accounting = nil }
        guard service != nil else { return }
        // An immediate retry starts a new generation. Don't present the
        // previous request's failure while waiting for this one.
        if accountingUnavailable { accountingUnavailable = false }
        tokenPeriodUnavailable = nil
        startAccountingRequest(accountingGate.restart(period: .day, now: now))
    }

    /// A manual scan ("Scan now") completed: request a frame immediately,
    /// bypassing the update spacing, so every page reflects the scan rather
    /// than a frame up to one spacing interval old. Supersedes any in-flight
    /// request (its late callback is stale) and keeps the compatible frame
    /// visible meanwhile; a previous day's/zone's frame is cleared through
    /// the rollover check instead. One request per completed scan (manual
    /// refresh is single-flight); never per clock tick.
    func requestAccountingAfterManualRefresh() {
        guard service != nil else { return }
        if checkAccountingRollover(now: Date()) { return }
        restartAccounting(clear: false)
    }

    /// Returns whether a rollover (local day or time-zone change) was
    /// detected (and a clearing restart issued).
    @discardableResult
    private func checkAccountingRollover(now: Date) -> Bool {
        guard let accounting, !accounting.isCurrent(now: now, calendar: headerCalendar) else { return false }
        restartAccounting(clear: true, now: now)
        return true
    }

    private func startAccountingRequest(_ ticket: HeaderSummaryGate.Ticket) {
        guard let service else { return }
        service.requestAccountingFrame(
            periods: Self.framePeriods,
            selected: panelTab == .tokens ? tokenPeriod : nil,
            calendar: Calendar.current,
            pricing: pricing
        ) { [weak self] frame in
            Task { @MainActor [weak self] in self?.receiveAccounting(frame, ticket: ticket) }
        }
    }

    private func receiveAccounting(_ response: AccountingFrame?, ticket: HeaderSummaryGate.Ticket) {
        let now = Date()
        // A frame priced with a superseded snapshot, or built for another
        // day/time zone, is unusable (handled like a missing one for
        // display, so the gate's in-flight/queued state still advances).
        let priced = response.flatMap { $0.pricingRevision == pricing.revision ? $0 : nil }
        let frame = priced.flatMap { $0.isCurrent(now: now, calendar: headerCalendar) ? $0 : nil }
        let decision = accountingGate.complete(
            ticket,
            responsePeriod: priced?.today.period,
            responsePeriodStart: frame?.today.periodStart,
            now: now, calendar: headerCalendar
        )
        switch decision {
        case .stale:
            // Superseded (newer ticket or generation): touch nothing.
            return
        case .accepted(let refetch):
            guard let frame else { return }
            accounting = frame
            accountingUnavailable = false
            if let failed = tokenPeriodUnavailable, frame.projection(failed) != nil { tokenPeriodUnavailable = nil }
            scheduleDayRollover(after: frame)
            // The Tokens tab was shown or its period changed after this
            // request was issued without restarting (defensive): fetch the
            // selected period now, keeping this frame visible.
            if panelTab == .tokens, frame.projection(tokenPeriod) == nil, frame.selectedPeriod != tokenPeriod {
                restartAccounting(clear: false)
            } else if refetch {
                requestAccounting()
            }
        case .rejected(let refetch):
            // A compatible displayed frame is kept (shown as of its own
            // time); "unavailable" only when nothing is shown.
            if accounting == nil {
                accountingUnavailable = response == nil
            } else if response == nil, panelTab == .tokens, accounting?.projection(tokenPeriod) == nil {
                // The read for a period the kept frame lacks (Total) failed:
                // report it for that period instead of "Loading" forever;
                // the header and Agents tab keep the compatible frame. A
                // later successful frame with the period clears it.
                tokenPeriodUnavailable = tokenPeriod
            }
            if refetch { requestAccounting() }
        }
    }

    // MARK: - Header token summary

    /// Wake from sleep, local day change, time-zone or clock change: check
    /// for a rollover (calendar intervals, not fixed durations).
    private func observeClockChanges() {
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in self?.requestAccounting() }
        }
        clockObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: handler
        ))
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange, .NSSystemClockDidChange] {
            clockObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main, using: handler
            ))
        }
    }

    /// Header click: switch between Month and Today without navigating.
    func toggleHeaderTokenPeriod() {
        headerTokenPeriod = headerTokenPeriod.toggled
    }

    /// Header context menu: open the Tokens tab on the header's period.
    func openTokensTabForHeaderPeriod() {
        tokenPeriod = headerTokenPeriod.tokenPeriod
        panelTab = .tokens
    }

    // MARK: - Fallback model pricing

    /// Manual refresh (the only network access): one models.dev GET via
    /// `ModelPricingService` (single flight, no retries). Success activates
    /// the saved snapshot; failure keeps the current one.
    func refreshModelPricing() {
        guard !isRefreshingPricing else { return }
        isRefreshingPricing = true
        pricingRefreshError = nil
        pricingOperation &+= 1
        let operation = pricingOperation
        let pricingService = pricingService
        pricingTask = Task { [weak self] in
            let result = await pricingService.refresh()
            guard let self, self.pricingOperation == operation else { return }
            self.isRefreshingPricing = false
            self.pricingTask = nil
            switch result {
            case .success(let snapshot):
                self.activatePricing(snapshot)
            case .failure(let error):
                self.pricingRefreshError = error.message
            }
        }
    }

    /// Activates a newer snapshot: the displayed frame (priced with the old
    /// one) is cleared, in-flight frame requests become stale and stored
    /// aggregates are re-queried at once (read-only: nothing is re-ingested
    /// or re-accounted), for every page together.
    private func activatePricing(_ snapshot: ModelPricingSnapshot) {
        guard snapshot.revision > pricing.revision else { return }
        pricing = snapshot
        restartAccounting(clear: true)
    }

    /// Shutdown: cancels the request; a late completion publishes nothing.
    private func cancelPricingRefresh() {
        pricingOperation &+= 1
        pricingTask?.cancel()
        pricingTask = nil
        isRefreshingPricing = false
    }

    // MARK: - Menu bar

    /// Status-item title, help and accessibility label for the chosen
    /// `menuBarDisplay`. The session count uses `menuBarText` /
    /// `menuBarAccessibilityLabel` unchanged (help = accessibility label, as
    /// before). Today's usage uses the frame displayable at `now` (a previous
    /// day's or time zone's frame is never shown; seeing one queues the
    /// usual rollover check), its Today projection regardless of the header
    /// or Tokens-tab period. "Menu bar icon only" hides the title in the
    /// status item; help and accessibility keep the chosen content.
    func menuBarPresentation(now: Date) -> TokenFormat.MenuBarUsage {
        switch menuBarDisplay {
        case .sessionCount:
            return TokenFormat.MenuBarUsage(
                title: menuBarText, help: menuBarAccessibilityLabel, accessibility: menuBarAccessibilityLabel
            )
        case .todayUsage:
            // Exactly the header's Today summary (same frame filter,
            // projection and HeaderTokenSummary), whatever the header period.
            let period = HeaderTokenPeriod.day
            let summary = displayedAccounting(now: now)
                .flatMap { $0.projection(period.tokenPeriod) }
                .map { HeaderTokenSummary($0, period: period) }
            return TokenFormat.menuBarToday(summary, unavailable: headerSummaryUnavailable, calendar: headerCalendar)
        }
    }

    var menuBarText: String {
        guard let snapshot else { return "AW" }
        var text = Format.counted(snapshot.mainSessionsWithoutShutdownSinceLatestOpening, "session")
        if snapshot.overallCoverage != .complete { text += " ·" }
        return text
    }

    var menuBarAccessibilityLabel: String {
        guard let snapshot else { return L("Agentic Watcher, starting") }
        let count = snapshot.mainSessionsWithoutShutdownSinceLatestOpening
        return L("Agentic Watcher, {0} without a shutdown record, or with none since a later recorded resume ({1} reopened), not working/running; coverage {2}",
                 Format.counted(count, "main session"), snapshot.reopenedMainSessions, LD(snapshot.overallCoverage.rawValue))
    }

    // MARK: - Expansion

    func isExpanded(_ session: SessionSnapshot) -> Bool {
        if expandedSessions.contains(session.key) { return true }
        if collapsedSessions.contains(session.key) { return false }
        return session.activeInvocations > 0
    }

    func toggle(_ session: SessionSnapshot) {
        if isExpanded(session) {
            expandedSessions.remove(session.key)
            collapsedSessions.insert(session.key)
        } else {
            collapsedSessions.remove(session.key)
            expandedSessions.insert(session.key)
        }
    }

    // MARK: - Actions

    func refresh() {
        guard !isRefreshing else { return }
        guard let service else {
            refreshStatus = "Refresh unavailable"
            return
        }
        isRefreshing = true
        refreshStatus = nil
        service.requestScan { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRefreshing = false
                switch result {
                case .completed(let scannedAt):
                    self.lastManualRefreshAt = scannedAt
                    self.refreshStatus = "Refreshed"
                    self.requestAccountingAfterManualRefresh()
                case .notRunning:
                    self.refreshStatus = "Refresh unavailable"
                case .cancelled:
                    self.refreshStatus = "Refresh cancelled"
                }
            }
        }
    }

    func updateSettings(_ transform: (inout SettingsDraft) -> Void) {
        var draft = SettingsDraft(settings)
        transform(&draft)
        let next = draft.build()
        guard next != settings else { return }
        settings = next
        SettingsPersistence.save(next)
        service?.update(settings: next)
    }

    func resetHistory() {
        expandedSessions.removeAll()
        collapsedSessions.removeAll()
        service?.resetHistory()
        // New generation: pre-reset frames and any delayed request are
        // dropped; the post-reset request starts immediately, after the
        // reset on the collector queue.
        restartAccounting(clear: true)
    }

    func quit() {
        cancelPricingRefresh()
        service?.stop()
        NSApp.terminate(nil)
    }
}

/// Mutable mirror of `MonitorSettings` (which clamps on construction).
struct SettingsDraft {
    var maxRecordBytes: Int
    var maxBytesPerPass: Int
    var backfillWindowDays: Int
    var pollIntervalSeconds: Int
    var retentionDays: Int

    init(_ s: MonitorSettings) {
        maxRecordBytes = s.maxRecordBytes
        maxBytesPerPass = s.maxBytesPerPass
        backfillWindowDays = s.backfillWindowDays
        pollIntervalSeconds = s.pollIntervalSeconds
        retentionDays = s.retentionDays
    }

    func build() -> MonitorSettings {
        MonitorSettings(
            maxRecordBytes: maxRecordBytes,
            maxBytesPerPass: maxBytesPerPass,
            backfillWindowDays: backfillWindowDays,
            pollIntervalSeconds: pollIntervalSeconds,
            retentionDays: retentionDays
        )
    }
}

/// Stores only the numeric settings in the app's user defaults. No paths,
/// identifiers, or content.
enum SettingsPersistence {
    private static let key = "monitorSettings.v1"

    static func load() -> MonitorSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let settings = try? JSONDecoder().decode(MonitorSettings.self, from: data) else {
            return .default
        }
        return settings
    }

    static func save(_ settings: MonitorSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

/// Header-sized slice of a Day or Month `TokenUsageSnapshot` (drops row
/// arrays).
struct HeaderTokenSummary: Equatable {
    let period: HeaderTokenPeriod
    let generatedAt: Date
    /// Local start of the summarized day or month.
    let periodStart: Date?
    let tokens: Int64
    let calls: Int64
    let input: Int64
    let output: Int64
    let cost: CostEstimate
    let hasAnyData: Bool
    /// The v6 billing backfill is still reading history (older calls may
    /// still be estimates).
    let billingUpdating: Bool

    init(_ usage: TokenUsageSnapshot, period: HeaderTokenPeriod) {
        self.period = period
        generatedAt = usage.generatedAt
        periodStart = usage.periodStart
        tokens = usage.totals.displayedTokens
        calls = usage.totals.calls
        input = usage.totals.input.sum
        output = usage.totals.output.sum
        cost = usage.cost
        hasAnyData = usage.hasAnyData
        billingUpdating = usage.lane.isUpdatingBilling
    }
}
