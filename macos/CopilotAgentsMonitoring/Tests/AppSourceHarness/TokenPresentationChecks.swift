import Foundation
@testable import CAMCore

/// Runs beside the actual app helpers, without importing/starting the app or
/// reading UserDefaults.standard. Assertions are enabled by the -Onone harness.
enum TokenPresentationChecks {
    static func billing() {
        var exact = CostEstimate()
        exact.billedCalls = 1
        exact.billedNanoAiu = 123_000_000_000
        assert(TokenFormat.cost(exact) == "$1.23")
        assert(TokenFormat.costShort(exact) == "$1.23")
        assert(TokenFormat.headerCost(exact) == "$1.23")
        assert(TokenFormat.aiCredits(exact) == "123 AI credits")
        assert(TokenFormat.costDetails(exact) == [
            "Cost $1.23 (Copilot billed)",
            "123 AI credits (Copilot billed) · 1 call"
        ])
        assert(TokenFormat.costAccessibility(exact) == "Copilot billed cost $1.23, 123 AI credits")
        assert(!TokenFormat.costDetails(exact, updatingBilling: true).contains {
            $0.contains("Updating billing")
        }, "An already exact period does not need an updating-billing warning")
        assert(TokenFormat.costNote(exact, billingNote: "BILLING", pricingNote: "PRICING") == "BILLING")

        var estimate = CostEstimate()
        estimate.pricedCalls = 1
        estimate.usd = 1.23
        assert(TokenFormat.costShort(estimate) == "~$1.23")
        assert(TokenFormat.headerCost(estimate) == "$1.23 est.")
        assert(TokenFormat.aiCredits(estimate) == "0 AI credits", "Table estimates are not Copilot credits")
        assert(TokenFormat.costAccessibility(estimate) == "Estimated cost $1.23")
        assert(TokenFormat.costDetails(estimate).contains {
            $0.contains("without Copilot billing data estimated from API list prices")
        })
        assert(TokenFormat.costNote(estimate, billingNote: "BILLING", pricingNote: "PRICING") == "PRICING")
        assert(TokenFormat.costDetails(estimate, updatingBilling: true).last
               == "Updating billing from session history…")

        var partial = CostEstimate()
        partial.billedCalls = 1
        partial.billedNanoAiu = 100_000_000_000
        partial.pricedCalls = 1
        partial.usd = 0.5
        assert(TokenFormat.costShort(partial) == "$1.50*")
        assert(TokenFormat.headerCost(partial) == "$1.50* est.")
        assert(TokenFormat.aiCredits(partial) == "100 AI credits")
        assert(TokenFormat.costAccessibility(partial)
               == "Partially estimated cost $1.50: $1.00 billed by Copilot, $0.50 estimated")
        let details = TokenFormat.costDetails(partial)
        assert(details.contains("$1.00 · 100 AI credits billed by Copilot for 1 of 2 calls"))
        assert(details.contains("+ $0.50 estimated from API list prices for 1 call without Copilot billing data"))
        assert(TokenFormat.costNote(partial, billingNote: "BILLING", pricingNote: "PRICING")
               == "BILLING Copilot billing data covers 1 of 2 calls. PRICING")
        partial.unpricedCalls = 1
        partial.incompleteFields = true
        assert(TokenFormat.costAccessibility(partial)
               == "Partially estimated cost $1.50: $1.00 billed by Copilot, $0.50 estimated, 1 call without billing data not included (no list price)")
        for count in [Int64(1), 2] {
            var excluded = exact
            excluded.unpricedCalls = count
            let noun = count == 1 ? "call" : "calls"
            let text = TokenFormat.costAccessibility(excluded)
            assert(text == "Partially estimated cost $1.23: $1.23 billed by Copilot, \(count) \(noun) without billing data not included (no list price)")
            assert(!text.contains("$0.00 estimated"),
                   "Unpriced calls are excluded, not a zero-dollar estimate")
        }
        let incomplete = TokenFormat.costDetails(partial, updatingBilling: true)
        assert(incomplete.contains { $0.contains("not included") })
        assert(incomplete.contains { $0.contains("lacked token fields") })
        assert(incomplete.last == "Updating billing from session history…")
        assert(TokenFormat.cost(CostEstimate()) == "—")
        assert(TokenFormat.costShort(CostEstimate()) == "—")
        assert(TokenFormat.headerCost(CostEstimate()) == "—")
        assert(TokenFormat.costAccessibility(CostEstimate()) == "Cost unavailable")
        for (number, expected) in [
            (0.0, "0 credits"), (0.1, "<1 credit"), (1.0, "1 credit"),
            (1234.0, "1,234 credits")
        ] {
            assert(TokenFormat.credits(number) == expected)
        }
        for invalid in [Double.nan, .infinity, -1] {
            assert(TokenFormat.credits(invalid) == "—")
        }
        var free = CostEstimate()
        free.billedCalls = 1
        assert(TokenFormat.costShort(free) == "$0.00")
        assert(TokenFormat.aiCredits(free) == "0 AI credits")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = ISO8601DateFormatter().date(from: "2026-11-10T12:00:00Z")!
        for pending in [0, 2] {
            var lane = TokenLaneStatus()
            lane.state = .pausedAtDedupeBound
            lane.billingBackfillFiles = pending
            let usage = TokenUsageBuilder(calendar: calendar, now: now, period: .day).build(
                rows: [], tools: [], quotas: [], earliestQuarter: nil, hasAnyData: false,
                lane: lane, retentionDays: 180, title: { _ in nil }
            )
            let header = HeaderTokenSummary(usage, period: .day)
            assert(header.billingUpdating == (pending > 0))
            assert(header.billingUpdating == usage.lane.isUpdatingBilling)
            assert(header.cost == usage.cost)
        }
    }

    static func billingCostContract() {
        var exact = CostEstimate()
        exact.billedCalls = 1
        exact.billedNanoAiu = 123_000_000_000
        var estimate = CostEstimate()
        estimate.pricedCalls = 1
        estimate.usd = 1.23
        var partial = exact
        partial.pricedCalls = 1
        partial.usd = 0.27
        let cases: [(CostEstimate, String, String, String)] = [
            (exact, "$1.23", "$1.23", "$1.23"),
            (estimate, "$1.23 est.", "~$1.23", "$1.23 est."),
            (partial, "$1.50 partial est.", "$1.50*", "$1.50* est."),
            (CostEstimate(), "—", "—", "—")
        ]
        for (value, cost, short, header) in cases {
            assert(TokenFormat.cost(value) == cost,
                   "TokenFormat.cost: expected \(cost), got \(TokenFormat.cost(value))")
            assert(TokenFormat.costShort(value) == short,
                   "TokenFormat.costShort: expected \(short), got \(TokenFormat.costShort(value))")
            assert(TokenFormat.headerCost(value) == header,
                   "TokenFormat.headerCost: expected \(header), got \(TokenFormat.headerCost(value))")
        }
    }

    static func format() {
        let compactExamples: [(Int64, String)] = [
            (-1, "0"), (0, "0"), (950, "950"), (7_000, "7K"),
            (440_700, "440.7K"), (7_000_000, "7M"), (11_700_000, "11.7M"),
            (999_960, "1M"), (1_200_000_000, "1.2B")
        ]
        for (value, text) in compactExamples {
            assert(TokenFormat.compact(value) == text, "Compact \(value) should be \(text)")
        }
        assert(TokenFormat.grouped(29_106_891) == "29,106,891")
        assert(TokenFormat.grouped(.min) == "-9,223,372,036,854,775,808")
        assert(TokenFormat.share(2, of: 5) == "40%")
        assert(TokenFormat.share(1, of: 1_000) == "<1%")
        assert(TokenFormat.share(999, of: 1_000) == ">99%")
        assert(TokenFormat.share(1, of: 1) == "100%")
        assert(TokenFormat.share(0, of: 10) == "0%")
        assert(TokenFormat.share(1, of: 0) == "—")
        assert(TokenFormat.fraction(5, of: 4) == 1)
        assert(TokenFormat.fraction(-1, of: 4) == 0)
        assert(TokenFormat.fraction(5, of: 0) == 0)
        assert(TokenFormat.tokensPerSecond(48.2) == "48 tok/s")
        assert(TokenFormat.tokensPerSecond(7.5) == "7.5 tok/s")
        assert(TokenFormat.tokensPerSecond(0) == "0 tok/s")
        assert(TokenFormat.cacheHit(0.56) == "56%")
        assert(TokenFormat.cacheHit(2) == "100%")
        for invalid in [nil, -1, Double.nan, Double.infinity] as [Double?] {
            assert(TokenFormat.tokensPerSecond(invalid) == nil)
            assert(TokenFormat.cacheHit(invalid) == nil)
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = TimeZone(identifier: "Asia/Kathmandu")!
        let formatter = ISO8601DateFormatter()
        let now = formatter.date(from: "2026-11-01T18:16:00Z")! // Nov 2, 00:01 local
        let prior = now.addingTimeInterval(-120) // Same UTC day, previous local day.
        assert(TokenFormat.sessionTime(now, now: now, calendar: calendar) == "00:01")
        assert(TokenFormat.sessionTime(prior, now: now, calendar: calendar) == "11/01 23:59")
        let countdownExamples: [(TimeInterval, String)] = [
            (18 * 86_400 + 10 * 3_600, "18d 10h"), (5 * 3_600 + 12 * 60, "5h 12m"),
            (12 * 60, "12m"), (59, "<1m"), (0, "due"), (-1, "due")
        ]
        for (seconds, text) in countdownExamples {
            assert(TokenFormat.resetCountdown(to: now.addingTimeInterval(seconds), now: now) == text)
        }
        var counts = TokenCounts()
        counts.calls = 4
        counts.input = TokenStat(sum: 100, known: 4)
        counts.output = TokenStat(sum: 96, known: 4)
        counts.cacheRead = TokenStat(sum: 56, known: 4)
        counts.timedOutput = 96
        counts.timedDurationMs = 2_000
        assert(TokenFormat.sessionStats(latestAt: now, counts: counts, now: now, calendar: calendar)
               == "00:01 · 4 calls · 56% · 48 tok/s")
        assert(TokenFormat.sessionStats(latestAt: nil, counts: TokenCounts(), now: now, calendar: calendar)
               == "0 calls", "Unknown optional metrics must be omitted, not shown as zero")

        var cost = CostEstimate()
        assert(TokenFormat.cost(cost) == "—")
        cost.pricedCalls = 1
        cost.usd = 16.12
        assert(TokenFormat.cost(cost) == "$16.12 est.")
        cost.unpricedCalls = 1
        assert(TokenFormat.cost(cost) == "$16.12 partial est.")
        assert(TokenFormat.costShort(cost) == "$16.12*")
        assert(TokenFormat.dollars(0.001) == "<$0.01")
        assert(TokenFormat.dollars(.nan) == "—")
        let premium = QuotaCategorySnapshot(
            category: "premium_interactions", entitlementRequests: nil, isUnlimited: nil,
            remainingPercentage: 93.25, resetDate: now.addingTimeInterval(60), observedAt: now
        )
        let chat = QuotaCategorySnapshot(
            category: "chat", entitlementRequests: nil, isUnlimited: true,
            remainingPercentage: nil, resetDate: now.addingTimeInterval(30), observedAt: now
        )
        assert(TokenFormat.remaining(premium) == "93% left")
        assert(TokenFormat.remaining(chat) == "Unlimited")
        assert(TokenFormat.resetDate([chat, premium]) == premium.resetDate)
        assert(TokenFormat.resetDate([chat]) == chat.resetDate)

        // A week crossing a month boundary must keep each day once, even
        // when the calendar's first weekday differs from the system default.
        calendar.firstWeekday = 2
        let first = calendar.startOfDay(for: prior)
        let days = (0..<8).map { offset in
            TokenDayPoint(day: calendar.date(byAdding: .day, value: offset, to: first)!,
                          tokens: Int64(offset * 10), calls: offset == 0 ? 0 : 1)
        }
        let columns = TokenFormat.heatmapColumns(days, calendar: calendar)
        let cells = columns.flatMap { $0.compactMap { $0 } }
        assert(cells.map(\.day) == days.map(\.day))
        assert(columns.allSatisfy { $0.count == 7 })
        assert(cells.first?.level == 0)
        assert(cells.dropFirst().allSatisfy { (1...4).contains($0.level) })
    }

    static func heatmapCost() {
        let previousLanguage = Localization.language
        defer { Localization.language = previousLanguage }
        Localization.language = .english

        var partial = CostEstimate()
        partial.billedCalls = 1
        partial.billedNanoAiu = 100_000_000_000
        partial.pricedCalls = 1
        partial.usd = 0.5
        partial.unpricedCalls = 1

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = ISO8601DateFormatter().date(from: "2026-11-10T00:00:00Z")!
        let point = TokenDayPoint(day: day, tokens: 120, calls: 3, cost: partial)
        let cell = TokenFormat.heatmapColumns([point], calendar: calendar)
            .flatMap { $0.compactMap { $0 } }.first!
        assert(cell.cost == partial, "The heatmap cell must retain its day's cost coverage")

        let accessibility = TokenFormat.heatCellAccessibility(cell, calendar: calendar)
        assert(accessibility.contains("$1.00"), "Accessibility output includes the Copilot-billed amount")
        assert(accessibility.contains("$0.50"), "Accessibility output includes the estimated amount")
        assert(accessibility.contains("billed by Copilot for 1 of 3 calls"))
        assert(accessibility.contains("estimated from API list prices for 1 call"))
        assert(accessibility.contains("1 call without billing data use models without a usable list price and are not included"),
               "Accessibility output must preserve unpriced-call coverage")

        let defaultPoint = TokenDayPoint(day: day, tokens: 0, calls: 0)
        assert(defaultPoint.cost.state == .unavailable,
               "Older callers that omit optional day cost remain safe")
        let emptyCell = TokenFormat.heatmapColumns([defaultPoint], calendar: calendar)
            .flatMap { $0.compactMap { $0 } }.first!
        assert(TokenFormat.heatCellAccessibility(emptyCell, calendar: calendar).contains("Cost unavailable"))

        Localization.language = .simplifiedChinese
        let chineseAccessibility = TokenFormat.heatCellAccessibility(cell, calendar: calendar)
        assert(chineseAccessibility.contains("US$1.00"), "Chinese heatmap accessibility keeps the billed amount")
        assert(chineseAccessibility.contains("US$0.50"), "Chinese heatmap accessibility keeps the estimate")
        assert(chineseAccessibility.contains("由 Copilot"), "Chinese heatmap accessibility identifies billed coverage")
        assert(chineseAccessibility.contains("按 API 标价估算"), "Chinese heatmap accessibility identifies estimates")
        assert(chineseAccessibility.contains("没有可用标价") && chineseAccessibility.contains("未计入"),
               "Chinese heatmap accessibility preserves unpriced coverage")

        let chinesePopoverLines = TokenFormat.costDetails(partial)
        assert(chinesePopoverLines.contains { $0.contains("US$1.00") })
        assert(chinesePopoverLines.contains { $0.contains("US$0.50") })
        assert(chinesePopoverLines.contains { $0.contains("按 API 标价估算") })
        assert(chinesePopoverLines.contains { $0.contains("没有可用标价") && $0.contains("未计入") })
    }

    static func preferences() {
        let suite = "CAMTokenPreferenceTests.\(UUID().uuidString)"
        let otherSuite = "CAMTokenPreferenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let other = UserDefaults(suiteName: otherSuite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            other.removePersistentDomain(forName: otherSuite)
        }
        assert(PresentationPreferences.loadChoice("panelTab.v1", fallback: PanelTab.agents, defaults: defaults) == .agents)
        assert(PresentationPreferences.loadChoice("tokensView.v1", fallback: TokensView.home, defaults: defaults) == .home)
        assert(PresentationPreferences.loadChoice("tokensPeriod.v1", fallback: TokenPeriod.day, defaults: defaults) == .day)
        assert(PresentationPreferences.loadChoice(
            "headerTokenPeriod.v1", fallback: HeaderTokenPeriod.defaultValue, defaults: defaults
        ) == .month)
        assert(PresentationPreferences.loadChoice(
            "completedSubagentSort.v1", fallback: CompletedSubagentSort.defaultValue, defaults: defaults
        ) == .newestFirst)
        assert(defaults.persistentDomain(forName: suite) == nil, "Loading missing choices must not write defaults")
        let numeric = Data("synthetic untouched collector settings".utf8)
        defaults.set(numeric, forKey: "monitorSettings.v1")
        PresentationPreferences.saveIconOnly(true, defaults: defaults)
        func check<Choice: RawRepresentable & CaseIterable>(_ key: String, _ fallback: Choice)
            where Choice.RawValue == String {
            for value in Choice.allCases {
                PresentationPreferences.saveChoice(value, key: key, defaults: defaults)
                let reloaded = PresentationPreferences.loadChoice(
                    key, fallback: fallback, defaults: UserDefaults(suiteName: suite)!
                )
                assert(reloaded.rawValue == value.rawValue)
                assert(defaults.persistentDomain(forName: suite)?[key] as? String == value.rawValue)
                assert(PresentationPreferences.loadChoice(key, fallback: fallback, defaults: other).rawValue
                       == fallback.rawValue)
            }
            for invalid in ["unknown-future-case", 123, ["bad"]] as [Any] {
                defaults.set(invalid, forKey: key)
                assert(PresentationPreferences.loadChoice(key, fallback: fallback, defaults: defaults).rawValue
                       == fallback.rawValue)
            }
        }
        check(PresentationPreferences.panelTabKey, PanelTab.agents)
        check(PresentationPreferences.tokensViewKey, TokensView.home)
        check(PresentationPreferences.tokensPeriodKey, TokenPeriod.day)
        check(PresentationPreferences.headerTokenPeriodKey, HeaderTokenPeriod.defaultValue)
        check(PresentationPreferences.completedSubagentSortKey, CompletedSubagentSort.defaultValue)
        // Pets is a persisted destination, not transient manager visibility.
        // Existing Tokens choices survive every page change and can change
        // without replacing the selected Pets destination.
        PresentationPreferences.saveChoice(
            PanelTab.pets, key: PresentationPreferences.panelTabKey, defaults: defaults
        )
        PresentationPreferences.saveChoice(
            TokensView.tools, key: PresentationPreferences.tokensViewKey, defaults: defaults
        )
        PresentationPreferences.saveChoice(
            TokenPeriod.total, key: PresentationPreferences.tokensPeriodKey, defaults: defaults
        )
        assert(defaults.persistentDomain(forName: suite)?[PresentationPreferences.panelTabKey] as? String == "pets")
        for destination in [PanelTab.pets, .tokens, .agents, .pets] {
            PresentationPreferences.saveChoice(
                destination, key: PresentationPreferences.panelTabKey, defaults: defaults
            )
            let restored = UserDefaults(suiteName: suite)!
            assert(PresentationPreferences.loadChoice(
                PresentationPreferences.panelTabKey, fallback: PanelTab.agents, defaults: restored
            ) == destination)
            assert(PresentationPreferences.loadChoice(
                PresentationPreferences.tokensViewKey, fallback: TokensView.home, defaults: restored
            ) == .tools)
            assert(PresentationPreferences.loadChoice(
                PresentationPreferences.tokensPeriodKey, fallback: TokenPeriod.day, defaults: restored
            ) == .total)
        }
        defaults.set("total", forKey: "headerTokenPeriod.v1")
        assert(PresentationPreferences.loadChoice(
            PresentationPreferences.headerTokenPeriodKey, fallback: HeaderTokenPeriod.defaultValue, defaults: defaults
        ) == .month, "The Tokens tab's Total choice is invalid for the header")
        // A header toggle and completed-order selection remain independent of
        // each other and of Tokens-tab navigation, including a fresh instance.
        PresentationPreferences.saveChoice(
            HeaderTokenPeriod.month.toggled, key: PresentationPreferences.headerTokenPeriodKey, defaults: defaults
        )
        PresentationPreferences.saveChoice(
            CompletedSubagentSort.fewestTokensFirst, key: PresentationPreferences.completedSubagentSortKey,
            defaults: defaults
        )
        let reloaded = UserDefaults(suiteName: suite)!
        assert(PresentationPreferences.loadChoice(
            "headerTokenPeriod.v1", fallback: HeaderTokenPeriod.month, defaults: reloaded
        ) == .day)
        assert(PresentationPreferences.loadChoice(
            "completedSubagentSort.v1", fallback: CompletedSubagentSort.newestFirst, defaults: reloaded
        ) == .fewestTokensFirst)
        for raw in [nil, "total", "unknown"] as [String?] {
            assert(HeaderTokenPeriod(storedRawValue: raw) == .month)
            assert(CompletedSubagentSort(storedRawValue: raw) == .newestFirst)
        }
        for value in HeaderTokenPeriod.allCases {
            assert(HeaderTokenPeriod(storedRawValue: value.rawValue) == value)
        }
        for value in CompletedSubagentSort.allCases {
            assert(CompletedSubagentSort(storedRawValue: value.rawValue) == value)
        }
        assert(defaults.data(forKey: "monitorSettings.v1") == numeric)
        assert(PresentationPreferences.loadIconOnly(defaults: defaults))
        assert(other.persistentDomain(forName: otherSuite) == nil)
        assert(Set(defaults.persistentDomain(forName: suite)!.keys) == Set([
            "panelTab.v1", "tokensView.v1", "tokensPeriod.v1", "monitorSettings.v1", "menuBarIconOnly.v1",
            "headerTokenPeriod.v1", "completedSubagentSort.v1"
        ]), "Presentation choices must use independent versioned keys")
    }
}
