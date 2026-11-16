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
            if panelTab == .tokens { requestTokenUsage() }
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
            requestTokenUsage()
        }
    }
    /// Latest response matching `tokenPeriod`; stale responses are dropped.
    @Published private(set) var tokenUsage: TokenUsageSnapshot?

    /// Pure serial/period/in-flight/spacing decisions (CAMCore, testable);
    /// this model only performs the side effects it returns. Update-driven
    /// refreshes are spaced `TokenRequestGate.defaultRefreshInterval` apart
    /// so bounded backfill passes are not slowed by repeated queries.
    private var tokenGate = TokenRequestGate()

    /// Header token summary (tokens + cost) for `headerTokenPeriod`,
    /// fetched independently of the Tokens tab (and `tokenGate`) with its own
    /// 10 s spacing (`HeaderSummaryGate`). Accepted Tokens-tab responses for
    /// the same period and current calendar interval are reused. `nil` while
    /// loading, after a period change/reset/rollover, or when unavailable.
    @Published private(set) var headerSummary: HeaderTokenSummary?
    /// The latest usable-generation header response was missing (service not
    /// running) and nothing is displayed.
    @Published private(set) var headerSummaryUnavailable = false
    /// Header period (Month or Today); persisted as `headerTokenPeriod.v1`.
    /// Changing it clears the displayed summary, invalidates older callbacks
    /// and delayed work, resets spacing and requests immediately.
    @Published var headerTokenPeriod: HeaderTokenPeriod {
        didSet {
            guard headerTokenPeriod != oldValue else { return }
            PresentationPreferences.saveChoice(headerTokenPeriod, key: PresentationPreferences.headerTokenPeriodKey)
            restartHeaderSummary()
        }
    }
    /// Pure header request decisions (CAMCore, testable).
    private var headerGate: HeaderSummaryGate
    /// Local calendar used for header period bounds (follows system changes).
    let headerCalendar = Calendar.autoupdatingCurrent

    // MARK: Agents tab presentation

    /// Order of each session's completed sub-agents; one global persisted
    /// choice (`completedSubagentSort.v1`).
    @Published var completedSubagentSort: CompletedSubagentSort {
        didSet {
            guard completedSubagentSort != oldValue else { return }
            PresentationPreferences.saveChoice(completedSubagentSort, key: PresentationPreferences.completedSubagentSortKey)
        }
    }

    // MARK: Fallback model pricing

    /// The one active fallback-pricing snapshot. Every Tokens-tab and header
    /// request carries it; responses built with another revision are dropped.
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
        settings = SettingsPersistence.load()
        iconOnly = PresentationPreferences.loadIconOnly()
        panelTab = PresentationPreferences.loadChoice(PresentationPreferences.panelTabKey, fallback: PanelTab.agents)
        tokensView = PresentationPreferences.loadChoice(PresentationPreferences.tokensViewKey, fallback: TokensView.home)
        tokenPeriod = PresentationPreferences.loadChoice(PresentationPreferences.tokensPeriodKey, fallback: TokenPeriod.day)
        let headerPeriod = PresentationPreferences.loadChoice(
            PresentationPreferences.headerTokenPeriodKey, fallback: HeaderTokenPeriod.defaultValue
        )
        headerTokenPeriod = headerPeriod
        headerGate = HeaderSummaryGate(period: headerPeriod)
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
        service.start()
        if panelTab == .tokens { requestTokenUsage() }
        requestHeaderSummary()
        observeClockChanges()
    }

    private func apply(_ update: CollectorService.Update) {
        snapshot = update.snapshot
        watchMode = update.watchMode
        lastUpdateAt = Date()
        scheduleTokenRefresh()
        // Each pass (including idle polling) is also a rollover check.
        requestHeaderSummary()
    }

    // MARK: - Tokens tab data

    /// User-driven request (tab shown, period changed, reset): issued now;
    /// any older in-flight response will be discarded.
    func requestTokenUsage() {
        guard let service, let serial = tokenGate.begin(tabVisible: panelTab == .tokens, now: Date()) else { return }
        let period = tokenPeriod
        let headerGeneration = headerGate.generation
        service.requestTokenUsage(period: period, pricing: pricing) { [weak self] result in
            Task { @MainActor [weak self] in
                self?.receiveTokenUsage(result, serial: serial, period: period, headerGeneration: headerGeneration)
            }
        }
    }

    private func receiveTokenUsage(_ response: TokenUsageSnapshot?, serial: Int, period: TokenPeriod, headerGeneration: Int) {
        // A response priced with a superseded snapshot is unusable (handled
        // like a missing one, so the gate's in-flight/queued state advances).
        let result = currentPricing(response)
        let decision = tokenGate.accept(
            serial: serial, responsePeriod: result?.period, requestedPeriod: period, currentPeriod: tokenPeriod
        )
        switch decision {
        case .discard, .ignore:
            break
        case .apply:
            tokenUsage = result
            adoptForHeader(result, generation: headerGeneration)
        case .refetch:
            scheduleTokenRefresh()
        case .applyAndRefetch:
            tokenUsage = result
            adoptForHeader(result, generation: headerGeneration)
            scheduleTokenRefresh()
        }
    }

    // MARK: - Header token summary

    /// Adopts an accepted Tokens-tab response when it matches the header
    /// period and the current calendar interval, was requested in the current
    /// header generation (not before a period change or reset), and is not
    /// older than the displayed summary, and was priced with the active
    /// pricing snapshot.
    private func adoptForHeader(_ result: TokenUsageSnapshot?, generation: Int) {
        guard let result, result.pricingRevision == pricing.revision,
              let period = HeaderTokenPeriod(tokenPeriod: result.period), period == headerTokenPeriod,
              headerGate.shouldAdopt(
                  responsePeriod: result.period, responsePeriodStart: result.periodStart,
                  responseGeneratedAt: result.generatedAt, requestGeneration: generation,
                  displayed: headerSummary.map { ($0.periodStart, $0.generatedAt) },
                  now: Date(), calendar: headerCalendar
              ) else { return }
        headerSummary = HeaderTokenSummary(result, period: period)
        headerSummaryUnavailable = false
    }

    /// Update-driven request (pass, wake, clock/day change, refetch). First
    /// clears a summary that no longer describes the current local day or
    /// month (and restarts immediately); otherwise at most one request is in
    /// flight and requests are spaced `HeaderSummaryGate.defaultRefreshInterval`
    /// apart, with one delayed request serving everything coalesced.
    private func requestHeaderSummary() {
        guard service != nil else { return }
        let now = Date()
        if checkHeaderRollover(now: now) { return }
        switch headerGate.refreshRequested(now: now) {
        case .queued, .alreadyScheduled:
            break
        case .requestNow:
            startHeaderRequest(headerGate.begin(now: now))
        case .scheduleAfter(let delay, let generation):
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                // A delayed request from an older generation is dropped.
                guard let self, self.headerGate.delayedRefreshFired(generation: generation) else { return }
                self.requestHeaderSummary()
            }
        }
    }

    /// Period change, history reset or rollover: clear what is shown,
    /// invalidate older callbacks/delayed work, reset spacing, request now.
    private func restartHeaderSummary(now: Date = Date()) {
        headerSummary = nil
        headerSummaryUnavailable = false
        let ticket = headerGate.restart(period: headerTokenPeriod, now: now)
        startHeaderRequest(ticket)
    }

    /// Returns whether a rollover was detected (and a restart issued).
    @discardableResult
    private func checkHeaderRollover(now: Date) -> Bool {
        guard let summary = headerSummary,
              HeaderSummaryGate.needsRollover(
                  displayedPeriodStart: summary.periodStart, period: headerTokenPeriod, now: now, calendar: headerCalendar
              ) else { return false }
        restartHeaderSummary(now: now)
        return true
    }

    private func startHeaderRequest(_ ticket: HeaderSummaryGate.Ticket) {
        guard let service else { return }
        service.requestTokenUsage(period: ticket.period.tokenPeriod, pricing: pricing) { [weak self] result in
            Task { @MainActor [weak self] in self?.receiveHeaderSummary(result, ticket: ticket) }
        }
    }

    private func receiveHeaderSummary(_ response: TokenUsageSnapshot?, ticket: HeaderSummaryGate.Ticket) {
        let now = Date()
        let result = currentPricing(response)
        let decision = headerGate.complete(
            ticket, responsePeriod: result?.period, responsePeriodStart: result?.periodStart,
            now: now, calendar: headerCalendar
        )
        switch decision {
        case .stale:
            // Superseded (newer ticket or generation): touch nothing.
            return
        case .accepted(let refetch):
            if let result {
                let displayed = headerSummary.map { ($0.periodStart, $0.generatedAt) }
                if headerGate.shouldAdopt(
                    responsePeriod: result.period, responsePeriodStart: result.periodStart,
                    responseGeneratedAt: result.generatedAt, requestGeneration: ticket.generation,
                    displayed: displayed, now: now, calendar: headerCalendar
                ) {
                    headerSummary = HeaderTokenSummary(result, period: ticket.period)
                }
                headerSummaryUnavailable = false
            }
            if refetch { requestHeaderSummary() }
        case .rejected(let refetch):
            if headerSummary == nil { headerSummaryUnavailable = response == nil }
            if refetch { requestHeaderSummary() }
        }
    }

    /// Wake from sleep, local day change, time-zone or clock change: check
    /// for a day/month rollover (calendar intervals, not fixed durations).
    private func observeClockChanges() {
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in self?.requestHeaderSummary() }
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

    /// Update-driven refresh: at most one request in flight and at most one
    /// every `TokenRequestGate.refreshInterval` seconds; skipped while the tab
    /// is hidden.
    private func scheduleTokenRefresh() {
        switch tokenGate.refreshRequested(tabVisible: panelTab == .tokens, now: Date()) {
        case .skip, .queued, .alreadyScheduled:
            break
        case .requestNow:
            requestTokenUsage()
        case .scheduleAfter(let delay):
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self else { return }
                self.tokenGate.delayedRefreshFired()
                self.scheduleTokenRefresh()
            }
        }
    }

    // MARK: - Fallback model pricing

    /// `response` if it was priced with the active snapshot, else `nil`.
    private func currentPricing(_ response: TokenUsageSnapshot?) -> TokenUsageSnapshot? {
        guard let response, response.pricingRevision == pricing.revision else { return nil }
        return response
    }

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

    /// Activates a newer snapshot, invalidates in-flight token/header work
    /// priced with the old one and re-queries stored aggregates (read-only:
    /// nothing is re-ingested or re-accounted). The Tokens tab is re-queried
    /// when visible (otherwise its stale response is dropped and the tab
    /// re-queries when opened); the header always restarts, through the same
    /// gates as a period change.
    private func activatePricing(_ snapshot: ModelPricingSnapshot) {
        guard snapshot.revision > pricing.revision else { return }
        pricing = snapshot
        // Header first: the new generation lets the Tokens-tab response below
        // be adopted by the header too.
        restartHeaderSummary()
        if panelTab == .tokens {
            requestTokenUsage()
        } else {
            tokenUsage = nil
        }
    }

    /// Shutdown: cancels the request; a late completion publishes nothing.
    private func cancelPricingRefresh() {
        pricingOperation &+= 1
        pricingTask?.cancel()
        pricingTask = nil
        isRefreshingPricing = false
    }

    // MARK: - Menu bar

    var menuBarText: String {
        guard let snapshot else { return "AW" }
        var text = Format.counted(snapshot.mainSessionsWithoutShutdownSinceLatestOpening, "session")
        if snapshot.overallCoverage != .complete { text += " ·" }
        return text
    }

    var menuBarAccessibilityLabel: String {
        guard let snapshot else { return "Agentic Watcher, starting" }
        let count = snapshot.mainSessionsWithoutShutdownSinceLatestOpening
        return "Agentic Watcher, \(Format.counted(count, "main session")) without a shutdown record, or with none since a later recorded resume (\(snapshot.reopenedMainSessions) reopened), not working/running; coverage \(snapshot.overallCoverage.rawValue)"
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
        tokenUsage = nil
        service?.resetHistory()
        requestTokenUsage()
        // New generation: pre-reset header responses (own or Tokens-tab) and
        // any delayed request are dropped; the post-reset request starts
        // immediately, after the reset on the collector queue.
        restartHeaderSummary()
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
