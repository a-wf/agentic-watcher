import Foundation
@testable import CAMCore
#if MENU_BAR_PROBE
import AppKit
#endif
#if MENU_BAR_PROBE || TOKENS_PERIOD_PROBE
import SwiftUI
#endif

#if TOKENS_PERIOD_PROBE
@MainActor
private func checkTokensPresentation(_ app: PricingAppProbe, transport: PricingRecordingService) async throws {
    let now = app.headerCalendar.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 12))!
    AccountingProbeClock.override = now
    var lane = TokenLaneStatus()
    lane.state = .caughtUp

    func frame(_ request: PricingRecordingService.Request, tokens: [Int64]) -> AccountingFrame {
        let rows = zip([0, -2, -30], tokens).map { offset, tokens in
            let date = request.calendar.date(byAdding: .day, value: offset, to: now)!
            var counts = TokenCounts()
            counts.calls = 1
            counts.input = TokenStat(sum: tokens, known: 1)
            counts.output = TokenStat(sum: 0, known: 1)
            counts.billedCalls = 1
            counts.billedNanoAiu = tokens * 1_000_000_000
            return StoredRecordUsage(quarter: QuarterBucket.of(date), sessionKey: "fixture-\(offset)",
                                     provider: "OpenAI", model: "gpt-5", counts: counts, latestAt: date)
        }
        return TokenUsageBuilder.accountingFrame(
            periods: request.periods, selected: request.selected, calendar: request.calendar, now: now,
            pricing: request.pricing, rows: rows, tools: [], quotas: [], earliestQuarter: rows.map(\.quarter).min(),
            hasAnyData: !rows.isEmpty, lane: lane, retentionDays: 180, title: { _ in nil }
        )
    }

    var previewSession = SessionSnapshot(
        key: "observer-only", firstEventAt: now, lastEventAt: now, records: 1,
        latestSelectedModel: nil, models: [], shutdownRecords: 0, lastShutdownAt: nil,
        invocations: [], perCallUsage: [], summaryUsage: [],
        subagentSelfReportedTotal: TokenStat(), readState: .caughtUp
    )
    previewSession.observer = SessionObserverOverlay(
        heartbeatAt: now, marks: PetSessionActivityMarks(),
        usage: NativeUsagePreview(since: now, calls: 79, dropped: true, input: 987_654, output: 1)
    )
    app.snapshot = presentationSnapshot(now: now, sessions: [previewSession])

    // Evaluate stored builder values, not the native view graph. This
    // detects construction of old content (even under an opacity modifier).
    func body(route: [TokenDetailDestination] = []) -> Any {
        TokensTabView(checkedModel: app, route: route).body
    }
    func checkPlaceholder(
        _ expected: String, unavailable: Bool, route: [TokenDetailDestination] = [.cost],
        file: StaticString = #file, line: UInt = #line
    ) {
        let built = body(route: route)
        let text = probeTexts(in: built)
        assert(text.contains(expected), "Expected \(expected), built \(text)", file: file, line: line)
        assert(!text.contains(where: { unavailable && ($0.hasPrefix("Loading") || $0.hasPrefix("正在加载")) }),
               "Failure must not keep the loading message", file: file, line: line)
        assert(probeViews(TokensHomeView.self, in: built).isEmpty && probeViews(TokensDetailView.self, in: built).isEmpty
               && probeViews(TokensModelsView.self, in: built).isEmpty && probeViews(TokensSessionsView.self, in: built).isEmpty
               && probeViews(TokensToolsView.self, in: built).isEmpty,
               "A missing projection built previous-period totals or drill-downs", file: file, line: line)
        assert(TokensTabView.checkedEmptyCopy(in: built).isEmpty,
               "Missing/failed data must not be presented as an empty successful read", file: file, line: line)
        assert(!text.contains("Back") && !text.contains("Cost & AI credits"),
               "A retained detail route must not build its old title or Back control", file: file, line: line)
        let pricing = probeViews(ModelPricingCard.self, in: built)
        if unavailable {
            assert(pricing.count == 1 && pricing[0].usage == nil,
                   "Callable fallback prices must not get a stale period count after failure", file: file, line: line)
        } else {
            assert(pricing.isEmpty && probeViews(LiveObserverPreviewCard.self, in: built).isEmpty,
                   "Pending selection must not build old usage cards or pricing controls", file: file, line: line)
        }
    }
    func checkTotals(
        _ period: TokenPeriod, tokens: Int64, calls: Int64,
        file: StaticString = #file, line: UInt = #line
    ) {
        let built = body()
        let home = probeViews(TokensHomeView.self, in: built).map(\.usage)
        assert(home.map(\.period) == [period], "Wrong period built: \(home.map(\.period))", file: file, line: line)
        assert(home.first?.totals.displayedTokens == tokens && home.first?.totals.calls == calls,
               "Wrong usage totals for \(period): \(home.map { $0.totals })", file: file, line: line)
        assert(home.first?.cost.billedNanoAiu == tokens * 1_000_000_000,
               "Only stored usage-record billing belongs in cost", file: file, line: line)
        let prices = probeViews(ModelPricingCard.self, in: built).compactMap(\.usage)
        assert(prices.map(\.period) == [period] && prices.first?.totals.displayedTokens == tokens,
               "Price card must use the same projection as totals", file: file, line: line)
        let detail = probeViews(TokensDetailView.self, in: body(route: [.cost]))
        assert(detail.count == 1 && detail.first?.destination == .cost && detail.first?.usage.period == period
               && detail.first?.usage.totals.displayedTokens == tokens,
               "A retained route must reopen with the selected period's payload", file: file, line: line)
    }

    app.checkedHeaderRequest()
    checkPlaceholder("Loading Day…", unavailable: false)
    let initial = transport.requests[0]
    initial.completion(frame(initial, tokens: [11, 20, 100]))
    try await waitForPresentation { app.accounting != nil }
    checkTotals(.day, tokens: 11, calls: 1)
    app.tokenPeriod = .month
    checkTotals(.month, tokens: 31, calls: 2)
    assert(transport.requests.count == 1, "The Month cache hit must be usable before any fetch")
    let previews = probeViews(LiveObserverPreviewCard.self, in: body())
    assert(previews.count == 1)
    let rows = LiveObserverPreviewCard.rows(previews[0].sessions, now: now)
    assert(rows.map(\.session.key) == [previewSession.key])
    assert(rows.first?.usage.input == 987_654 && rows.first?.usage.dropped == true)

    app.tokenPeriod = .total
    checkPlaceholder("Loading Total…", unavailable: false)
    for tab in [TokensView.models, .sessions, .tools, .home] {
        app.tokensView = tab
        checkPlaceholder("Loading Total…", unavailable: false, route: [])
    }
    let firstTotal = transport.requests[1]
    app.tokenPeriod = .day
    checkTotals(.day, tokens: 11, calls: 1)
    app.tokenPeriod = .total
    let latestTotal = transport.requests[2]
    checkPlaceholder("Loading Total…", unavailable: false)
    firstTotal.completion(frame(firstTotal, tokens: [999, 888, 777]))
    initial.completion(nil)
    // Drain superseded replies before examining the active request.
    try await Task.sleep(nanoseconds: 20_000_000)
    checkPlaceholder("Loading Total…", unavailable: false)
    InterfaceLanguage.shared.apply(.simplifiedChinese)
    checkPlaceholder("正在加载“总计”…", unavailable: false)
    latestTotal.completion(nil)
    try await waitForPresentation { app.tokenPeriodUnavailable == .total }
    checkPlaceholder("“总计”不可用：无法读取已存储的用量记录。", unavailable: true)
    InterfaceLanguage.shared.apply(.english)
    checkPlaceholder("Total unavailable: stored usage records could not be read.", unavailable: true)
    app.tokenPeriod = .month
    checkTotals(.month, tokens: 31, calls: 2)
    app.tokenPeriod = .total
    checkPlaceholder("Loading Total…", unavailable: false)
    let recovery = transport.requests[3]
    recovery.completion(frame(recovery, tokens: [12, 23, 104]))
    try await waitForPresentation { app.accounting?.projection(.total) != nil }
    checkTotals(.total, tokens: 139, calls: 3)
    assert(app.accounting?.history.last?.counts.displayedTokens == 12)
    assert(app.accounting?.history.last?.cost.billedNanoAiu == 12_000_000_000)
    assert(app.accounting?.todaySessions[previewSession.key] == nil,
           "Nonempty observer-only usage must not affect per-session, daily history or billed data")

    app.resetHistory()
    let empty = transport.requests.last!
    empty.completion(frame(empty, tokens: []))
    try await waitForPresentation { app.accounting != nil }
    assert(TokensTabView.checkedEmptyCopy(in: body()).contains("No usage-record data"))
    assert(probeViews(TokensHomeView.self, in: body()).isEmpty)
    app.checkedRestart()
    let zero = transport.requests.last!
    zero.completion(frame(zero, tokens: [0]))
    try await waitForPresentation { app.accounting?.today.totals.calls == 1 }
    checkTotals(.total, tokens: 0, calls: 1)
    assert(TokensTabView.checkedEmptyCopy(in: body()).isEmpty)
    assert(app.accounting?.today.cost.state == .billed && app.accounting?.today.cost.totalUSD == 0)

    app.resetHistory()
    transport.requests.last!.completion(nil)
    try await waitForPresentation { app.accountingUnavailable }
    checkPlaceholder("Total unavailable: stored usage records could not be read.", unavailable: true)
    let requestsBeforeSwitch = transport.requests.count
    app.tokenPeriod = .month
    assert(transport.requests.count == requestsBeforeSwitch + 1 && transport.requests.last?.selected == .month)
    checkPlaceholder("Loading Month…", unavailable: false)
    print("PASS Tokens builder: exact cache, pending, stale callbacks, localized failures, empty vs zero, recovery, and separate preview")
}

@MainActor
private func waitForPresentation(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(3)
    while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
    assert(condition(), "Timed out waiting for the recorded accounting response")
}

@MainActor
func probeViews<T>(_: T.Type, in value: Any, depth: Int = 36) -> [T] {
    if let match = value as? T { return [match] }
    guard depth > 0 else { return [] }
    if let scroll = value as? ProbeScrollContent {
        return probeViews(T.self, in: scroll.probeContent, depth: depth - 1)
    }
    return Mirror(reflecting: value).children.flatMap { probeViews(T.self, in: $0.value, depth: depth - 1) }
}

extension View {
    func probeResolvedContent() -> some View { self }
}

@MainActor
func probeTexts(in value: Any) -> [String] {
    probeViews(Text.self, in: value).flatMap { probeViews(String.self, in: $0) }
}

@MainActor
private protocol ProbeScrollContent {
    var probeContent: Any { get }
}

extension ScrollView: ProbeScrollContent {
    fileprivate var probeContent: Any { content }
}
#endif

#if SESSION_EMPTY_PROBE
private func checkSessionEmptyPresentation() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let otel = SourceCoverage(kind: .otel, rootStatus: .available)
    func copy(_ root: RootStatus, adjust: (inout SourceCoverage) -> Void = { _ in }) -> String {
        var events = SourceCoverage(kind: .sessionEvents, rootStatus: root)
        adjust(&events)
        events.finalize()
        return sessionEmptyCopy(presentationSnapshot(now: now, coverage: [otel, events]))
    }
    assert(sessionEmptyCopy(presentationSnapshot(now: now, coverage: [otel]))
           == "No session data from the latest pass. Check Sources & coverage below.")
    assert(copy(.missing).hasPrefix("Session log folder not found at ~/.copilot/session-state/."))
    assert(copy(.homeUnavailable) == "Session root home directory unavailable. Check Sources & coverage below.")
    assert(copy(.available).hasPrefix("No session logs found in ~/.copilot/session-state/."))
    let readFailure = "No sessions observed yet. Some logs could not be listed or read. Check Sources & coverage below."
    assert(copy(.available) { $0.enumerationFailed = true } == readFailure)
    assert(copy(.available) { $0.enumerationTruncated = true } == readFailure)
    assert(copy(.available) {
        $0.filesDiscovered = 2
        $0.filesExcludedByWindow = 1
        $0.rejected = [.permissionDenied: 1]
    } == readFailure)
    func excluded(_ count: Int, discovered: Int, pending: Int64 = 0) -> String {
        copy(.available) {
            $0.filesDiscovered = discovered
            $0.filesExcludedByWindow = count
            $0.pendingBackfillBytes = pending
        }
    }
    let days = MonitorSettings.default.backfillWindowDays
    assert(excluded(2, discovered: 2).hasPrefix("The logs found are outside the \(days)-day backfill window."))
    assert(excluded(1, discovered: 2) ==
           "Session logs were found, but no sessions have been recognized. Check Sources & coverage below.")
    assert(excluded(1, discovered: 2, pending: 1_024) ==
           "Session logs are still being read. More can appear as history is backfilled.")
    Localization.language = .simplifiedChinese
    assert(excluded(2, discovered: 2).hasPrefix("找到的日志均在 \(days) 天的回填窗口之外。"))
    assert(copy(.available) { $0.enumerationFailed = true }.contains("部分日志无法列出或读取。"))
    print("PASS session empty presentation: missing data/root, listing and read failures, full/mixed exclusion, backfill, Chinese guidance")
}
#endif

#if TOKENS_PERIOD_PROBE || SESSION_EMPTY_PROBE
private func presentationSnapshot(
    now: Date, sessions: [SessionSnapshot] = [], coverage: [SourceCoverage] = []
) -> MonitorSnapshot {
    MonitorSnapshot(
        generatedAt: now, passDuration: 0, lastNewDataAt: nil, sessions: sessions, unmatchedMeasuredUsage: [],
        todayPerCall: [], todaySubagentSelfReported: TokenStat(), daily: [], coverage: coverage,
        store: .inMemory, backfillInProgress: coverage.contains { $0.pendingBackfillBytes > 0 }, settings: .default
    )
}
#endif

enum AccountingProbeClock {
    private static let lock = NSLock()
    private static var value: Date?
    static var override: Date? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
    static func current() -> Date { override ?? Date() }
}

@MainActor
final class PricingRecordingService {
    struct Request {
        let periods: Set<TokenPeriod>
        let selected: TokenPeriod?
        let calendar: Calendar
        let pricing: ModelPricingSnapshot
        let completion: @Sendable (AccountingFrame?) -> Void
    }
    var requests: [Request] = []
    var resets = 0
    func requestAccountingFrame(periods: Set<TokenPeriod>, selected: TokenPeriod?, calendar: Calendar,
                                pricing: ModelPricingSnapshot,
                                completion: @escaping @Sendable (AccountingFrame?) -> Void) {
        requests.append(Request(periods: periods, selected: selected, calendar: calendar,
                                pricing: pricing, completion: completion))
    }
    func resetHistory() { resets += 1 }
}

private final class AppPricingHTTPStub: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    private static var calls = 0
    private static var shouldHold = false
    static var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    static func hold() { lock.lock(); shouldHold = true; lock.unlock() }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.calls += 1
        let hold = Self.shouldHold
        Self.lock.unlock()
        guard !hold else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: 503,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
enum ModelPricingAppChecks {
    @MainActor
    static func main() async throws {
        let now = Date()
        let config: @Sendable () -> URLSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [AppPricingHTTPStub.self]
            return configuration
        }
        let pricingService = ModelPricingService(storeLocation: .inMemory, sessionConfiguration: config, now: { now })
        let transport = PricingRecordingService()
        let app = PricingAppProbe(transport, pricingService: pricingService)
        #if MENU_BAR_PROBE
        if CommandLine.arguments.contains("--menu-bar") {
            await checkMenuBar(app, transport: transport)
            return
        }
        #endif
        #if TOKENS_PERIOD_PROBE
        try await checkTokensPresentation(app, transport: transport)
        return
        #endif
        #if SESSION_EMPTY_PROBE
        checkSessionEmptyPresentation()
        return
        #endif
        let refreshed = ModelPricingSnapshot(revision: 1, source: .modelsDev, fetchedAt: now,
                                             coverage: ModelsDevCatalog.Coverage(), entries: [:])
        func usage(_ request: PricingRecordingService.Request, pricing: ModelPricingSnapshot? = nil,
                   tokens: Int64 = 10, at date: Date? = nil, calendar: Calendar? = nil,
                   lane: TokenLaneStatus = TokenLaneStatus(), partial: Bool = false) -> AccountingFrame {
            let date = date ?? AccountingProbeClock.current()
            var counts = TokenCounts()
            counts.calls = tokens == 0 ? 0 : 1
            counts.input = TokenStat(sum: tokens, known: 1)
            counts.output = TokenStat(sum: 0, known: partial ? 0 : 1)
            return TokenUsageBuilder.accountingFrame(
                periods: request.periods, selected: request.selected,
                calendar: calendar ?? request.calendar, now: date, pricing: pricing ?? request.pricing,
                rows: tokens == 0 ? [] : [
                    StoredRecordUsage(quarter: QuarterBucket.of(date), sessionKey: "fixture",
                                      provider: "", model: "", counts: counts, latestAt: date)
                ],
                tools: [], quotas: [], earliestQuarter: tokens == 0 ? nil : QuarterBucket.of(date),
                hasAnyData: tokens != 0, lane: lane, retentionDays: 180, title: { _ in nil }
            )
        }
        func settle() async { try? await Task.sleep(nanoseconds: 20_000_000) }
        func until(_ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(3)
            while !condition(), Date() < deadline { await settle() }
            assert(condition(), "Timed out waiting for fixture callback")
        }
        if CommandLine.arguments.contains("--missing-total-read") {
            AccountingProbeClock.override = now
            app.checkedHeaderRequest()
            let initial = transport.requests.last!
            initial.completion(usage(initial, tokens: 10))
            await settle()
            let kept = app.accounting!
            let keptHeader = app.headerSummary
            assert(kept.projection(.total) == nil, "This must start without an already-published Total")
            assert(kept.projection(.day) != nil && kept.projection(.month) != nil)
            app.tokenPeriod = .total
            assert(transport.requests.count == 2 && transport.requests.last!.selected == .total)
            assert(app.tokenPeriodUnavailable == nil, "The first Total read is loading, not failed")
            transport.requests.last!.completion(nil)
            await settle()
            assert(app.tokenPeriodUnavailable == .total,
                   "A failed missing-period read must stop being indistinguishable from loading")
            assert(!app.accountingUnavailable && !app.headerSummaryUnavailable,
                   "A failed Total read must not make compatible Day/Month accounting globally unavailable")
            assert(app.headerSummary == keptHeader)
            let agents = app.displayedAccounting(now: AccountingProbeClock.current())!
            assert(agents.generatedAt == kept.generatedAt && agents.today.totals == kept.today.totals)
            assert(agents.today.cost == kept.today.cost && agents.history.last?.counts == kept.history.last?.counts)
            assert(agents.today.models.map(\.model) == kept.today.models.map(\.model))
            assert(app.todayUsage(forSession: "fixture", now: AccountingProbeClock.current())?.counts
                   == kept.todaySessions["fixture"]?.counts)
            assert(app.tokenUsage?.period == .day && app.tokenPeriod == .total,
                   "The compatibility accessor still falls back to Day; the Tokens tab needs an exact projection")

            app.checkedRestart()
            assert(app.tokenPeriodUnavailable == nil && app.headerSummary == keptHeader,
                   "Restart must return the failed selection to loading without clearing the compatible frame")
            transport.requests.last!.completion(nil)
            await settle()
            assert(app.tokenPeriodUnavailable == .total)
            // An ordinary update does not restart the generation or clear
            // the error first: the successful response itself must clear it.
            AccountingProbeClock.override = now.addingTimeInterval(3)
            app.checkedHeaderRequest()
            assert(transport.requests.count == 4 && app.tokenPeriodUnavailable == .total)
            let recovered = transport.requests.last!
            recovered.completion(usage(recovered, tokens: 20))
            await settle()
            assert(app.tokenPeriodUnavailable == nil && app.tokenUsage?.period == .total)
            assert(app.tokenUsage?.totals.displayedTokens == 20 && app.headerSummary?.tokens == 20)
            assert(app.displayedAccounting(now: AccountingProbeClock.current())?.today.totals.displayedTokens == 20)
            assert(!app.accountingUnavailable && !app.headerSummaryUnavailable)
            print("PASS accounting selected-period failure: fresh missing Total, retained Day/Month, explicit unavailable, restart loading, successful recovery")
            return
        }
        if CommandLine.arguments.contains("--manual-refresh-accounting") {
            AccountingProbeClock.override = now
            app.panelTab = .agents // Exercise the normal 10-second spacing.
            app.checkedHeaderRequest()
            let initial = transport.requests.last!
            initial.completion(usage(initial, tokens: 10))
            await settle()
            let keptHeader = app.headerSummary
            let kept = app.accounting!
            app.checkedRestart()
            let oldInFlight = transport.requests.last!
            assert(transport.requests.count == 2)
            AccountingProbeClock.override = now.addingTimeInterval(0.1)
            app.requestAccountingAfterManualRefresh()
            assert(transport.requests.count == 3,
                   "Completed manual refresh must re-query immediately inside 10 seconds, even with an older read in flight")
            assert(app.headerSummary == keptHeader && app.accounting?.generatedAt == kept.generatedAt,
                   "Immediate re-query must preserve the compatible frame")
            let manual = transport.requests.last!
            oldInFlight.completion(usage(oldInFlight, tokens: 999))
            initial.completion(nil)
            await settle()
            assert(app.headerSummary == keptHeader && transport.requests.count == 3)
            assert(!app.accountingUnavailable && app.tokenPeriodUnavailable == nil,
                   "Superseded callbacks may neither replace nor mark the retained frame unavailable")
            manual.completion(usage(manual, tokens: 20))
            await settle()
            assert(app.headerSummary?.tokens == 20 && app.tokenUsage?.totals.displayedTokens == 20)
            assert(app.displayedAccounting(now: AccountingProbeClock.current())?.today.totals.displayedTokens == 20)
            oldInFlight.completion(usage(oldInFlight, tokens: 888))
            await settle()
            assert(app.headerSummary?.tokens == 20, "A late old callback cannot overwrite manual-refresh accounting")
            let beforeTicks = transport.requests.count
            for offset in 0..<60 {
                let tick = AccountingProbeClock.current().addingTimeInterval(Double(offset))
                _ = app.displayedAccounting(now: tick)
                _ = app.checkedDisplayedHeader(now: tick)
                _ = app.todayUsage(forSession: "fixture", now: tick)
                _ = app.tokenUsage
            }
            await settle()
            assert(transport.requests.count == beforeTicks, "Current display ticks must not turn into manual re-queries")

            let tomorrow = app.headerCalendar.date(byAdding: .day, value: 1, to: now)!
            AccountingProbeClock.override = tomorrow
            app.requestAccountingAfterManualRefresh()
            assert(transport.requests.count == beforeTicks + 1 && app.accounting == nil,
                   "Manual refresh across a boundary must clear the incompatible frame and request immediately")
            manual.completion(usage(manual, tokens: 777))
            await settle()
            assert(app.accounting == nil, "A pre-boundary manual-refresh callback cannot resurrect accounting")
            let current = transport.requests.last!
            current.completion(usage(current, tokens: 30))
            await settle()
            assert(app.tokenUsage?.totals.displayedTokens == 30)
            app.service = nil
            let stoppedCount = transport.requests.count
            app.requestAccountingAfterManualRefresh()
            assert(transport.requests.count == stoppedCount && app.tokenUsage?.totals.displayedTokens == 30,
                   "Without a service the helper must neither query nor discard compatible accounting")
            print("PASS accounting manual refresh: immediate 10s-spacing bypass, retained frame, superseded callbacks, no per-tick queries, rollover, absent service")
            return
        }
        if CommandLine.arguments.contains("--midnight") {
            var failures: [String] = []
            func check(_ condition: Bool, _ message: String) {
                if !condition {
                    failures.append(message)
                    print("FAIL accounting midnight coherence: \(message)")
                }
            }
            let start = app.headerCalendar.startOfDay(for: Date())
            let beforeMidnight = app.headerCalendar.date(byAdding: .day, value: 1, to: start)!
                .addingTimeInterval(-3_600)
            let nextDay = app.headerCalendar.date(byAdding: .day, value: 1, to: start)!
            AccountingProbeClock.override = beforeMidnight
            // Build all three periods so checking any primary Tokens
            // projection cannot itself trigger a missing-period restart.
            app.tokenPeriod = .total
            let request = transport.requests.last!
            request.completion(usage(request, tokens: 55))
            await settle()
            assert(app.displayedAccounting(now: beforeMidnight)?.today.totals.displayedTokens == 55)
            assert(app.todayUsage(forSession: "fixture", now: beforeMidnight)?.counts.displayedTokens == 55)
            let beforeTicks = transport.requests.count
            for offset in 0..<60 {
                let tick = beforeMidnight.addingTimeInterval(Double(offset))
                _ = app.displayedAccounting(now: tick)
                _ = app.todayUsage(forSession: "fixture", now: tick)
                _ = app.checkedDisplayedHeader(now: tick)
                _ = app.tokenUsage
            }
            await settle()
            check(transport.requests.count == beforeTicks, "Same-day display ticks issued an accounting query")
            app.checkedRestart()
            let preRollover = transport.requests.last!
            let beforeRollover = transport.requests.count
            AccountingProbeClock.override = nextDay

            // Raw storage may remain until the queued main-actor rollover.
            // Validate actual display projections rather than requiring
            // synchronous mutation of that implementation detail.
            for _ in 0..<20 {
                check(app.displayedAccounting(now: nextDay) == nil,
                      "Agents Today/history still exposes the previous day's frame")
                check(app.todayUsage(forSession: "fixture", now: nextDay) == nil,
                      "Session Today still exposes yesterday's usage")
                check(app.checkedDisplayedHeader(now: nextDay) == nil,
                      "Header still exposes yesterday's frame")
            }
            for period in TokenPeriod.allCases {
                app.tokenPeriod = period
                check(app.tokenUsage == nil,
                      "Tokens \(period.rawValue) still exposes 55 previous-day tokens while header/Agents hide the frame")
            }
            check(transport.requests.count == beforeRollover,
                  "Display reads synchronously issued a query during a view update")
            await until { transport.requests.count == beforeRollover + 1 }
            check(app.accounting == nil && app.tokenUsage == nil,
                  "Queued rollover failed to clear every page")
            // Even a current-day payload cannot resurrect a superseded
            // ticket; the old-day payload is discarded as well.
            request.completion(usage(request, tokens: 999))
            preRollover.completion(usage(preRollover, tokens: 888, at: beforeMidnight))
            await settle()
            check(app.accounting == nil && transport.requests.count == beforeRollover + 1,
                  "Pre-rollover callbacks published or disturbed the new request")
            let current = transport.requests.last!
            current.completion(usage(current, tokens: 66))
            await settle()
            check(app.displayedAccounting(now: nextDay)?.today.totals.displayedTokens == 66,
                  "A valid next-day frame failed to resolve Agents Today")
            check(app.displayedAccounting(now: nextDay)?.history.last?.counts.displayedTokens == 66,
                  "A valid next-day frame failed to resolve history")
            check(app.todayUsage(forSession: "fixture", now: nextDay)?.counts.displayedTokens == 66,
                  "A valid next-day frame failed to resolve Session Today")
            check(app.checkedDisplayedHeader(now: nextDay)?.tokens == 66,
                  "A valid next-day frame failed to resolve the header")
            for period in TokenPeriod.allCases {
                app.tokenPeriod = period
                check(app.tokenUsage?.totals.displayedTokens == 66,
                      "A valid next-day frame failed to resolve Tokens \(period.rawValue)")
            }
            print("CHECKED accounting midnight: Agents/header/session filters, queued rollover, stale callbacks, next-day resolution")

            // Exercise the actual midnight task without any display tick,
            // collection or day-change notification to initiate rollover.
            let timerTransport = PricingRecordingService()
            let timerApp = PricingAppProbe(timerTransport, pricingService: pricingService)
            AccountingProbeClock.override = nextDay.addingTimeInterval(-0.05)
            timerApp.checkedHeaderRequest()
            let timerRequest = timerTransport.requests.last!
            timerRequest.completion(usage(timerRequest, tokens: 77))
            await settle()
            assert(timerApp.accounting?.today.totals.displayedTokens == 77)
            AccountingProbeClock.override = nextDay
            await until { timerTransport.requests.count == 2 }
            check(timerApp.accounting == nil && timerApp.tokenUsage == nil,
                  "Midnight timer failed to clear accounting without a display/collector update")
            timerRequest.completion(usage(timerRequest, tokens: 777))
            await settle()
            check(timerApp.accounting == nil, "Pre-timer callback resurrected old accounting")
            let postTimer = timerTransport.requests.last!
            postTimer.completion(usage(postTimer, tokens: 88))
            await settle()
            check(timerApp.tokenUsage?.totals.displayedTokens == 88,
                  "Post-timer frame failed to publish")
            let afterTimer = timerTransport.requests.count
            for _ in 0..<20 { _ = timerApp.displayedAccounting(now: nextDay) }
            await settle()
            check(timerTransport.requests.count == afterTimer, "Current frame ticks caused repeated queries")
            print("CHECKED accounting midnight: timer-only rollover, callback invalidation and resolution; no per-tick queries")

            // Same display contract when an accepted frame's zone becomes
            // incompatible. Inject the old-zone frame instead of changing
            // the machine's actual system time-zone preference.
            var oldZone = timerApp.headerCalendar
            oldZone.timeZone = TimeZone(
                secondsFromGMT: timerApp.headerCalendar.timeZone.secondsFromGMT() == 0 ? 3_600 : 0
            )!
            timerApp.accounting = usage(postTimer, tokens: 88, calendar: oldZone)
            let beforeZone = timerTransport.requests.count
            check(timerApp.displayedAccounting(now: nextDay) == nil,
                  "Agents Today/history displays a frame from another time zone")
            check(timerApp.todayUsage(forSession: "fixture", now: nextDay) == nil,
                  "Session Today displays a frame from another time zone")
            check(timerApp.checkedDisplayedHeader(now: nextDay) == nil,
                  "Header displays a frame from another time zone")
            check(timerApp.tokenUsage == nil,
                  "Tokens still displays 88 old-zone tokens while header/Agents hide the frame")
            await until { timerTransport.requests.count == beforeZone + 1 }
            check(timerApp.accounting == nil, "Time-zone rollover failed to clear all pages")
            let afterZone = timerTransport.requests.last!
            afterZone.completion(usage(afterZone, tokens: 99))
            await settle()
            check(timerApp.tokenUsage?.totals.displayedTokens == 99,
                  "Current-zone response failed to publish")
            print("CHECKED accounting midnight: time-zone display invalidation and resolution")
            if !failures.isEmpty { exit(1) }
            return
        }
        assert(AppPricingHTTPStub.count == 0)
        app.checkedHeaderRequest()
        assert(transport.requests.count == 1, "Header and Tokens must share one batch")
        let old = transport.requests[0]
        old.completion(usage(old))
        await settle()
        assert(app.headerSummary?.tokens == 10)
        assert(app.tokenUsage?.pricingRevision == 0)

        app.checkedActivate(refreshed)
        assert(app.headerSummary == nil)
        assert(app.tokenUsage == nil, "No page may retain old-priced accounting")
        assert(transport.requests.count == 2, "All visible accounting re-queries in one immediate batch")
        let new = transport.requests[1]
        assert(new.pricing.revision == 1)
        old.completion(usage(old, tokens: 999))
        await settle()
        assert(app.headerSummary == nil, "Old-generation header response must not reappear")
        assert(app.tokenUsage?.totals.input.sum != 999, "Superseded token ticket must not apply")
        // Even a current ticket is unusable if its pricing revision is old.
        new.completion(usage(new, pricing: .bundled, tokens: 888))
        await settle()
        assert(app.headerSummary == nil && !app.headerSummaryUnavailable)
        assert(app.tokenUsage == nil,
               "Wrong-priced response must not restore either old or newly returned wrong-priced data")
        app.checkedRestart()
        let accepted = transport.requests.last!
        accepted.completion(usage(accepted, tokens: 20))
        await settle()
        assert(app.tokenUsage?.pricingRevision == 1 && app.headerSummary?.tokens == 20,
               "Current Tokens response also supplies the matching header")
        old.completion(usage(old, tokens: 999))
        new.completion(usage(new, tokens: 888))
        await settle()
        assert(app.headerSummary?.tokens == 20 && app.tokenUsage?.totals.input.sum == 20,
               "Reversed callbacks must not replace the accepted newer generation")

        app.panelTab = .agents
        let beforeHidden = transport.requests.count
        let next = ModelPricingSnapshot(revision: 2, source: .modelsDev, fetchedAt: now,
                                        coverage: nil, entries: [:])
        app.checkedActivate(next)
        assert(app.tokenUsage == nil && app.headerSummary == nil)
        assert(transport.requests.count == beforeHidden + 1, "Hidden tab still refreshes header only")
        let hidden = transport.requests.last!
        assert(hidden.pricing.revision == 2)
        assert(hidden.selected == nil && hidden.periods == [.day, .month])
        hidden.completion(usage(hidden, tokens: 30))
        await settle()
        assert(app.headerSummary?.tokens == 30)
        app.checkedActivate(refreshed)
        assert(app.pricing.revision == 2 && transport.requests.count == beforeHidden + 1,
               "Older activation must do nothing")

        app.panelTab = .tokens
        let preReset = transport.requests.last!
        app.resetHistory()
        assert(transport.resets == 1 && app.headerSummary == nil && app.tokenUsage == nil)
        assert(app.pricing.revision == 2, "History reset must not replace active prices")
        preReset.completion(usage(preReset, tokens: 777))
        hidden.completion(usage(hidden, tokens: 777))
        await settle()
        assert(app.headerSummary == nil && app.tokenUsage == nil, "Pre-reset callbacks must be discarded")
        transport.requests.last!.completion(usage(transport.requests.last!, tokens: 40))
        await settle()
        assert(app.headerSummary?.tokens == 40 && app.tokenUsage?.totals.input.sum == 40)

        let beforeSelection = transport.requests.count
        app.tokenPeriod = .month
        app.toggleHeaderTokenPeriod()
        assert(app.tokenUsage?.period == .month && app.headerSummary?.period == .month)
        assert(app.headerSummary?.cost == app.tokenUsage?.cost)
        assert(transport.requests.count == beforeSelection, "Covered period changes must not query")
        app.tokenPeriod = .total
        assert(transport.requests.count == beforeSelection + 1, "Missing Total bypasses refresh spacing")
        assert(app.accounting != nil, "Compatible frame stays visible while Total loads")
        let total = transport.requests.last!
        assert(total.selected == .total)
        app.tokenPeriod = .day
        total.completion(usage(total, tokens: 40))
        await settle()
        app.tokenPeriod = .total
        assert(transport.requests.count == beforeSelection + 1, "Already-built Total only re-projects")
        assert(app.tokenUsage?.period == .total)
        app.panelTab = .agents
        app.panelTab = .tokens
        assert(transport.requests.count == beforeSelection + 2, "Showing Tokens starts one immediate request")
        transport.requests.last!.completion(nil)
        await settle()
        assert(app.accounting != nil && app.headerSummary?.tokens == 40 && !app.headerSummaryUnavailable,
               "An unavailable read retains the last compatible frame on every page")

        // A collector update arriving during a read must not starve that
        // response; it publishes first, followed by one spaced batch.
        let coalescedTransport = PricingRecordingService()
        let coalesced = PricingAppProbe(coalescedTransport, pricingService: pricingService)
        coalesced.checkedHeaderRequest()
        for _ in 0..<20 { coalesced.checkedHeaderRequest() }
        assert(coalescedTransport.requests.count == 1)
        let first = coalescedTransport.requests[0]
        first.completion(usage(first, tokens: 123))
        await settle()
        assert(coalesced.headerSummary?.tokens == 123 && coalesced.tokenUsage?.totals.input.sum == 123,
               "An in-flight update must publish even when more collection updates are pending")
        assert(coalescedTransport.requests.count == 1)
        await until { coalescedTransport.requests.count == 2 }
        let followup = coalescedTransport.requests[1]
        for _ in 0..<20 { coalesced.checkedHeaderRequest() }
        followup.completion(usage(followup, tokens: 124))
        await settle()
        assert(coalesced.headerSummary?.tokens == 124)
        assert(coalescedTransport.requests.count == 2)
        coalesced.resetHistory()
        let afterReset = coalescedTransport.requests.last!
        afterReset.completion(usage(afterReset, tokens: 0))
        await settle()
        assert(coalescedTransport.requests.count == 3 && coalesced.headerSummary?.tokens == 0)
        print("PASS accounting-app: single batch, covered/missing periods, reversed callbacks, inflight publication and follow-up")

        let unavailableTransport = PricingRecordingService()
        let unavailable = PricingAppProbe(unavailableTransport, pricingService: pricingService)
        unavailable.checkedHeaderRequest()
        unavailableTransport.requests.last!.completion(nil)
        await settle()
        assert(unavailable.accounting == nil && unavailable.headerSummaryUnavailable && unavailable.accountingUnavailable)
        unavailable.checkedRestart()
        let empty = unavailableTransport.requests.last!
        empty.completion(usage(empty, tokens: 0))
        await settle()
        assert(unavailable.accounting != nil && !unavailable.headerSummaryUnavailable)
        assert(unavailable.headerSummary?.tokens == 0 && unavailable.tokenUsage?.hasAnyData == false)
        unavailable.checkedRestart()
        let partialRequest = unavailableTransport.requests.last!
        var partialLane = TokenLaneStatus()
        partialLane.state = .replaying
        partialLane.pendingBytes = 99
        partialLane.billingBackfillFiles = 1
        partialRequest.completion(usage(partialRequest, tokens: 7, lane: partialLane, partial: true))
        await settle()
        assert(unavailable.accounting?.lane == partialLane && !unavailable.headerSummaryUnavailable)
        assert(unavailable.headerSummary?.billingUpdating == true && unavailable.tokenUsage?.totals.isComplete == false)
        assert(unavailable.todayUsage(forSession: "fixture", now: Date())?.counts.displayedTokens == 7)
        assert(unavailable.todayUsage(forSession: "Fixture", now: Date()) == nil)

        // Simulate day/time-zone changes at the model's real rollover entry
        // point. Responses from before either invalidation cannot reappear.
        let currentDate = Date()
        let tomorrow = unavailable.headerCalendar.date(byAdding: .day, value: 1, to: currentDate)!
        assert(unavailable.checkedRollover(now: tomorrow))
        assert(unavailable.accounting == nil && !unavailable.accountingUnavailable)
        partialRequest.completion(usage(partialRequest, tokens: 999))
        await settle()
        assert(unavailable.accounting == nil)
        let afterDay = unavailableTransport.requests.last!
        afterDay.completion(usage(afterDay, tokens: 8))
        await settle()
        assert(unavailable.headerSummary?.tokens == 8)
        var differentZone = unavailable.headerCalendar
        differentZone.timeZone = TimeZone(secondsFromGMT: unavailable.headerCalendar.timeZone.secondsFromGMT() == 0 ? 3_600 : 0)!
        unavailable.accounting = usage(afterDay, tokens: 8, calendar: differentZone)
        assert(unavailable.checkedRollover(now: Date()))
        assert(unavailable.accounting == nil)
        afterDay.completion(usage(afterDay, tokens: 999))
        await settle()
        assert(unavailable.accounting == nil)
        let afterZone = unavailableTransport.requests.last!
        afterZone.completion(usage(afterZone, tokens: 9))
        await settle()
        assert(unavailable.headerSummary?.tokens == 9)
        // Past-interval callbacks of the *current* ticket are also rejected
        // and refetched, not published as either empty or unavailable.
        unavailable.checkedRestart()
        let staleDay = unavailableTransport.requests.last!
        let beforeStaleDay = unavailableTransport.requests.count
        let yesterday = unavailable.headerCalendar.date(byAdding: .day, value: -1, to: Date())!
        staleDay.completion(usage(staleDay, tokens: 999, at: yesterday))
        await settle()
        assert(unavailable.headerSummary?.tokens == 9 && !unavailable.headerSummaryUnavailable)
        await until { unavailableTransport.requests.count == beforeStaleDay + 1 }
        let freshDay = unavailableTransport.requests.last!
        freshDay.completion(usage(freshDay, tokens: 10))
        await settle()
        assert(unavailable.headerSummary?.tokens == 10)
        let beforeTicks = unavailableTransport.requests.count
        for offset in 0..<60 {
            _ = unavailable.checkedDisplayedHeader(now: Date().addingTimeInterval(Double(offset)))
            _ = unavailable.todayUsage(forSession: "fixture", now: Date().addingTimeInterval(Double(offset)))
        }
        assert(unavailableTransport.requests.count == beforeTicks, "Display clock ticks must not query")
        assert(coalescedTransport.requests.count == 3, "Pre-reset delayed follow-up must stay invalid")
        print("PASS accounting-app: nil vs empty, compatible retention, partial/backfill, day/zone invalidation, no query per tick")

        // Exercise the real async manual-refresh and shutdown suppression.
        app.refreshModelPricing()
        app.refreshModelPricing()
        assert(app.isRefreshingPricing)
        await until { !app.isRefreshingPricing }
        assert(AppPricingHTTPStub.count == 1, "Repeated click must not issue another request")
        assert(app.pricingRefreshError == ModelPricingRefreshError.httpStatus(503).message)
        assert(app.pricing.revision == 2 && app.headerSummary?.tokens == 40)
        AppPricingHTTPStub.hold()
        app.refreshModelPricing()
        assert(app.pricingRefreshError == nil)
        await until { AppPricingHTTPStub.count == 2 }
        app.checkedCancel()
        assert(!app.isRefreshingPricing)
        await settle()
        assert(app.pricingRefreshError == nil && app.pricing.revision == 2,
               "Late cancellation completion must publish neither error nor prices")
        print("PASS pricing-app: visible/hidden requery, revision gates, reset, manual failure, shutdown")

    }

    #if MENU_BAR_PROBE
    @MainActor
    private static func checkMenuBar(_ app: PricingAppProbe, transport: PricingRecordingService) async {
        defer { ProbePreferences.defaults.removePersistentDomain(forName: ProbePreferences.suite) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let beforeMidnight = calendar.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 23))!
        let midnight = calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: beforeMidnight)!)
        AccountingProbeClock.override = beforeMidnight
        app.headerCalendar = calendar
        app.panelTab = .agents
        let status = MenuBarStatusProbe(app)
        let button = status.statusItem.button!

        func expectButton(
            _ title: String, help: String, spoken: String, stacked: [String]? = nil,
            iconOnly: Bool = false, afterRender: Int = 0,
            file: StaticString = #file, line: UInt = #line
        ) async {
            let stackedSize = stacked.map {
                MenuBarStackedLabel.layout(lines: $0, iconSize: status.statusIcon.size, height: status.statusBarHeight).size
            }
            func matches() -> Bool {
                guard let image = button.image, image.isTemplate else { return false }
                let expectedImage = stackedSize.map { image !== status.statusIcon && image.size == $0 }
                    ?? (image === status.statusIcon)
                return expectedImage && !status.popover.isShown && button.renderCount > afterRender
                    && button.title == title
                    && button.imagePosition == (iconOnly || stacked != nil ? .imageOnly : .imageLeading)
                    && button.toolTip?.contains(help) == true && button.accessibilityLabel?.contains(spoken) == true
            }
            let deadline = Date().addingTimeInterval(3)
            while !matches(), Date() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            assert(matches(),
                   "Expected title '\(title)', help '\(help)', accessibility '\(spoken)', stacked \(stacked ?? []), icon-only \(iconOnly); got title '\(button.title)', help '\(button.toolTip ?? "nil")', accessibility '\(button.accessibilityLabel ?? "nil")', position \(button.imagePosition), image size \(String(describing: button.image?.size))",
                   file: file, line: line)
        }

        func expectStacked(
            _ tokens: String, cost: String, help: String, afterRender: Int = 0,
            file: StaticString = #file, line: UInt = #line
        ) async {
            await expectButton("", help: help, spoken: "\(tokens) · \(cost)", stacked: [tokens, cost],
                               afterRender: afterRender, file: file, line: line)
        }

        func assertTodayMatchesHeader(
            tokens: Int64, cost: String, file: StaticString = #file, line: UInt = #line
        ) {
            let now = AccountingProbeClock.current()
            guard let header = app.checkedDisplayedHeader(now: now) else {
                assertionFailure("Expected a displayable Today header", file: file, line: line)
                return
            }
            assert(header.period == .day && header == app.headerSummary, file: file, line: line)
            assert(header.periodStart == app.headerCalendar.startOfDay(for: now), file: file, line: line)
            let headerCost = TokenFormat.headerCost(header.cost)
            assert(header.tokens == tokens && headerCost == cost,
                   "Unexpected Today header: \(header.tokens) tokens, \(headerCost)", file: file, line: line)
            let menu = app.menuBarPresentation(now: now)
            let headerValues = [TokenFormat.compact(header.tokens), headerCost]
            assert(menu.lines == headerValues && menu.title == headerValues.joined(separator: " · "),
                   "Menu must stack the header's tokens above its cost: \(String(describing: menu.lines))",
                   file: file, line: line)
            let since = header.periodStart.map { "Since \(TokenFormat.shortDate($0, calendar: app.headerCalendar))" }!
            assert(menu.help.contains(since) && menu.accessibility.contains(since), file: file, line: line)
        }

        func frame(
            _ tokens: Int64?, history: Bool = false, model: String = "",
            billed: Bool = true, outputKnown: Bool = true
        ) -> AccountingFrame {
            let now = AccountingProbeClock.current()
            let calendar = app.headerCalendar
            func row(_ key: String, tokens: Int64, at date: Date) -> StoredRecordUsage {
                var counts = TokenCounts()
                counts.calls = 1
                counts.input = TokenStat(sum: tokens, known: 1)
                counts.output = TokenStat(sum: 0, known: outputKnown ? 1 : 0)
                counts.cacheRead = TokenStat(sum: 0, known: 1)
                counts.cacheWrite = TokenStat(sum: 0, known: 1)
                if billed { counts.addBilled(nanoAiu: 456_000_000_000, tokens: tokens) }
                return StoredRecordUsage(
                    quarter: QuarterBucket.of(date), sessionKey: key, provider: "", model: model,
                    counts: counts, latestAt: date
                )
            }
            var rows = tokens.map { [row("today", tokens: $0, at: now)] } ?? []
            if history {
                rows.append(row("yesterday", tokens: 333, at: calendar.date(byAdding: .day, value: -1, to: now)!))
                rows.append(row("last-month", tokens: 500, at: calendar.date(byAdding: .month, value: -1, to: now)!))
            }
            var lane = TokenLaneStatus()
            lane.state = .caughtUp
            return TokenUsageBuilder.accountingFrame(
                periods: [.day, .month, .total], selected: nil, calendar: calendar, now: now, pricing: app.pricing,
                rows: rows, tools: [], quotas: [], earliestQuarter: rows.map(\.quarter).min(), hasAnyData: !rows.isEmpty,
                lane: lane, retentionDays: 180, title: { _ in nil }
            )
        }

        assert(!status.popover.isShown)
        await expectButton("AW", help: "Agentic Watcher, starting", spoken: "Agentic Watcher, starting")
        var coverage = SourceCoverage(kind: .sessionEvents, rootStatus: .available)
        coverage.enumerationTruncated = true
        coverage.finalize()
        let openMain = SessionSnapshot(
            key: "synthetic-main", firstEventAt: beforeMidnight, lastEventAt: beforeMidnight, records: 1,
            latestSelectedModel: nil, models: [], shutdownRecords: 0, lastShutdownAt: nil,
            invocations: [], perCallUsage: [], summaryUsage: [], subagentSelfReportedTotal: TokenStat(),
            readState: .caughtUp
        )
        app.snapshot = MonitorSnapshot(
            generatedAt: beforeMidnight, passDuration: 0, lastNewDataAt: nil, sessions: [openMain],
            unmatchedMeasuredUsage: [], todayPerCall: [], todaySubagentSelfReported: TokenStat(),
            daily: [], coverage: [coverage], store: .inMemory, backfillInProgress: false, settings: .default
        )
        await expectButton("1 session ·", help: "1 main session without a shutdown record", spoken: "coverage partial")
        assert(button.toolTip == button.accessibilityLabel, "Session count still uses its original help")

        app.menuBarDisplay = .todayUsage
        let dailyHeading = "Daily usage (local day)"
        await expectButton("…", help: "\(dailyHeading)\nLoading…", spoken: "daily usage (local day): Loading…")
        assert(app.checkedDisplayedHeader(now: beforeMidnight) == nil && !app.headerSummaryUnavailable)
        assert(app.menuBarPresentation(now: beforeMidnight).lines == nil)
        assert(PresentationPreferences.loadMenuBarDisplay(defaults: ProbePreferences.defaults) == .todayUsage)
        assert(transport.requests.isEmpty, "A text preference change must not query accounting")
        app.checkedHeaderRequest()
        transport.requests.last!.completion(nil)
        await expectButton("—", help: "\(dailyHeading)\nUnavailable", spoken: "daily usage (local day): Unavailable")
        assert(app.checkedDisplayedHeader(now: beforeMidnight) == nil && app.headerSummaryUnavailable)
        assert(app.menuBarPresentation(now: beforeMidnight).lines == nil)

        app.checkedRestart()
        transport.requests.last!.completion(frame(40, history: true))
        await expectStacked("40", cost: "$4.56", help: "$4.56 (Copilot billed)")
        assertTodayMatchesHeader(tokens: 40, cost: "$4.56")
        let dayLabel = app.menuBarPresentation(now: beforeMidnight)
        assert(dayLabel.help.contains(dailyHeading) && !dayLabel.help.contains("Today's tokens"))
        let requestsBeforeSelection = transport.requests.count
        let dayRender = button.renderCount
        app.toggleHeaderTokenPeriod()
        let month = app.checkedDisplayedHeader(now: beforeMidnight)
        assert(month?.period == .month && month?.tokens == 373, "The selected Month has different usage from Today")
        assert(month.map { TokenFormat.headerCost($0.cost) } == "$9.12", "Month also has a different billed cost")
        app.tokenPeriod = .total
        assert(app.tokenUsage?.totals.displayedTokens == 873, "Total also differs from Today")
        await expectStacked("40", cost: "$4.56", help: "$4.56 (Copilot billed)", afterRender: dayRender)
        assert(app.menuBarPresentation(now: beforeMidnight) == dayLabel)
        assert(transport.requests.count == requestsBeforeSelection)

        app.iconOnly = true
        await expectButton("", help: "40 tokens", spoken: "40 · $4.56", iconOnly: true)
        app.requestAccountingAfterManualRefresh()
        transport.requests.last!.completion(frame(61))
        await expectButton("", help: "61 tokens", spoken: "61 · $4.56", iconOnly: true)
        app.iconOnly = false
        await expectStacked("61", cost: "$4.56", help: "61 tokens")
        app.toggleHeaderTokenPeriod()
        assertTodayMatchesHeader(tokens: 61, cost: "$4.56")

        let previousDayRequest = transport.requests.last!
        AccountingProbeClock.override = midnight
        assert(app.menuBarPresentation(now: midnight).title == "…", "Yesterday must be hidden before rollover runs")
        assert(app.checkedDisplayedHeader(now: midnight) == nil)
        await expectButton("…", help: "\(dailyHeading)\nLoading…", spoken: "daily usage (local day): Loading…")
        let nextDayRequest = transport.requests.last!
        nextDayRequest.completion(frame(72))
        await expectStacked("72", cost: "$4.56", help: "72 tokens")
        assertTodayMatchesHeader(tokens: 72, cost: "$4.56")
        previousDayRequest.completion(frame(999))

        // Same instant and midnight, distinct zone IDs. The old frame must
        // not survive even when the local date and offset did not change.
        calendar.timeZone = TimeZone(identifier: "America/Toronto")!
        assert(calendar.startOfDay(for: midnight) == midnight)
        app.headerCalendar = calendar
        assert(app.menuBarPresentation(now: midnight).title == "…")
        assert(app.checkedDisplayedHeader(now: midnight) == nil)
        await expectButton("…", help: "\(dailyHeading)\nLoading…", spoken: "daily usage (local day): Loading…")
        transport.requests.last!.completion(frame(83))
        await expectStacked("83", cost: "$4.56", help: "83 tokens")
        assert(app.accounting?.timeZoneIdentifier == "America/Toronto")
        assertTodayMatchesHeader(tokens: 83, cost: "$4.56")

        let outcomes: [(AccountingFrame, Int64, String, String, String)] = [
            (frame(1_000_000, model: "claude-sonnet-4-6", billed: false),
             1_000_000, "1M", "$3.00 est.", "estimated from API list prices"),
            (frame(1_000_000, model: "claude-sonnet-4-6", billed: false, outputKnown: false),
             1_000_000, "1M", "$3.00* est.", "Some estimated calls lacked token fields"),
            (frame(25, model: "synthetic-unpriced", billed: false),
             25, "25", "—", "Cost unavailable"),
            (frame(nil), 0, "0", "—", "0 tokens (input 0, output 0)")
        ]
        for (frame, tokens, compact, cost, detail) in outcomes {
            app.requestAccountingAfterManualRefresh()
            transport.requests.last!.completion(frame)
            await expectStacked(compact, cost: cost, help: detail)
            assert(button.accessibilityLabel?.contains(detail) == true)
            assertTodayMatchesHeader(tokens: tokens, cost: cost)
        }

        app.menuBarDisplay = .sessionCount
        await expectButton("1 session ·", help: "1 main session without a shutdown record", spoken: "coverage partial")
        app.menuBarDisplay = .todayUsage
        await expectStacked("0", cost: "—", help: "0 tokens (input 0, output 0)")
        print("PASS menu bar: stacked Today header parity, loading/empty/unavailable, count and icon-only round trips with closed popover, day/zone rollover")

        app.requestAccountingAfterManualRefresh()
        transport.requests.last!.completion(frame(1_200))
        await expectStacked("1.2K", cost: "$4.56", help: dailyHeading)
        let binding = PresentationBindingsProbe(model: app)
        let defaults = ProbePreferences.defaults
        let pendingRequests = transport.requests.count
        assert(binding.language.wrappedValue == .english && Localization.language == .english)
        assert(defaults.object(forKey: "appLanguage.v1") == nil, "Loading the default must not save it")
        for choice: AppLanguage in [.simplifiedChinese, .english, .simplifiedChinese, .english] {
            let before = button.renderCount
            // Mutate the exact Binding used by the General picker. There is
            // no test subscriber updating the status item.
            binding.language.wrappedValue = choice
            let chinese = choice == .simplifiedChinese
            let cost = chinese ? "US$4.56" : "$4.56"
            assert(app.appLanguage == choice && InterfaceLanguage.shared.language == (chinese ? .simplifiedChinese : .english))
            assert(defaults.string(forKey: "appLanguage.v1") == (chinese ? "zh-Hans" : "en"))
            await expectStacked("1.2K", cost: cost, help: chinese ? "每日用量（本地日）" : dailyHeading,
                                afterRender: before)
            let spoken = chinese ? "每日用量（本地日）" : "daily usage (local day)"
            assert(button.accessibilityLabel?.contains(spoken) == true)
            assert(binding.desktopBadge(.copilot(.sessionLog)) == (chinese ? "Copilot · 日志" : "Copilot · Log"))
        }
        assert(transport.requests.count == pendingRequests, "Language must not requery accounting")

        // Both actual render expressions consume the same setting as the
        // Pets toggle. Changing it must neither hide provenance nor
        // change unrelated language persistence.
        assert(binding.originBadges.wrappedValue)
        assert(defaults.object(forKey: "petShowsOriginBadges.v1") == nil)
        let source = PetShownProvenance.copilot(.sessionLog)
        let rawLabel = source.label
        for show in [false, true] {
            binding.originBadges.wrappedValue = show
            assert(defaults.object(forKey: "petShowsOriginBadges.v1") as? Bool == show)
            assert(binding.headerBadge(source) == (show ? "C" : ""), "The header must follow the toggle")
            assert(binding.desktopBadge(source) == (show ? "Copilot · Log" : ""), "The desktop must follow the toggle")
            assert(binding.headerBadge(.mouse) == (show ? "M" : ""))
            assert(binding.desktopBadge(.mouse) == (show ? "Mouse" : ""))
            assert(binding.headerBadge(.none).isEmpty && binding.desktopBadge(.none).isEmpty)
            assert(source.label == rawLabel && defaults.string(forKey: "appLanguage.v1") == "en")
        }
        print("PASS production General binding → AppModel → closed-popover status item and desktop badge; one persisted toggle drives both badges")
    }
    #endif
}
