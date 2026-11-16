import Foundation

/// Pure roll-up of usage-record quarter-hour rows into a `TokenUsageSnapshot`
/// for one period, in one calendar/time zone. No I/O; the collector supplies
/// rows read on its serial queue.
struct TokenUsageBuilder {
    /// Sessions view bound (newest first); `sessionCount` reports the rest.
    static let maxSessionRows = 200
    /// Heatmap span in week columns (current week included).
    static let heatmapWeeks = 26

    let calendar: Calendar
    let now: Date
    let period: TokenPeriod
    /// Fallback rates for calls without a Copilot billed amount (one
    /// immutable snapshot per query).
    var pricing: ModelPricingSnapshot = .bundled

    var today: Date { calendar.startOfDay(for: now) }

    /// Local start of the selected period; `nil` for Total.
    var periodStart: Date? {
        switch period {
        case .day: return today
        case .month: return calendar.dateInterval(of: .month, for: now)?.start ?? today
        case .total: return nil
        }
    }

    /// Exclusive local end of the selected period; `nil` for Total.
    var periodEnd: Date? {
        switch period {
        case .day: return dayStart(offset: 1, from: today)
        case .month: return calendar.dateInterval(of: .month, for: now)?.end
        case .total: return nil
        }
    }

    /// First day of the heatmap: start of the week `heatmapWeeks - 1` weeks
    /// before the current week (per the calendar's first weekday).
    var heatmapStart: Date {
        let weekStart = calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let start = calendar.date(byAdding: .weekOfYear, value: -(Self.heatmapWeeks - 1), to: weekStart) ?? weekStart
        // Normalized: in zones whose DST starts at midnight that day has no
        // 00:00, and every day key must equal `startOfDay`.
        return calendar.startOfDay(for: start)
    }

    /// Local start of the day `offset` days after `base`'s day. Always
    /// computed from `base` (never by accumulating steps) and normalized
    /// with `startOfDay`, so a day without a midnight (DST starting at
    /// 00:00, e.g. America/Santiago) cannot shift later keys to 01:00.
    func dayStart(offset: Int, from base: Date) -> Date? {
        let anchor = calendar.startOfDay(for: base)
        guard let shifted = calendar.date(byAdding: .day, value: offset, to: anchor) else { return nil }
        return calendar.startOfDay(for: shifted)
    }

    /// Rows needed: the heatmap window plus the period (all for Total).
    var rowsSinceQuarter: Int64? {
        guard let periodStart else { return nil }
        return QuarterBucket.of(min(periodStart, heatmapStart))
    }

    var toolsSinceQuarter: Int64? { periodStart.map(QuarterBucket.of) }

    func build(
        rows: [StoredRecordUsage],
        tools toolRows: [(quarter: Int64, tool: String, calls: Int64)],
        quotas: [QuotaCategorySnapshot],
        earliestQuarter: Int64?,
        hasAnyData: Bool,
        lane: TokenLaneStatus,
        retentionDays: Int,
        title: (String) -> (text: String, source: SessionTitleSource)?
    ) -> TokenUsageSnapshot {
        let periodQuarter = periodStart.map(QuarterBucket.of)
        let endQuarter = periodEnd.map(QuarterBucket.of)
        func inPeriod(_ quarter: Int64) -> Bool {
            if let periodQuarter, quarter < periodQuarter { return false }
            if let endQuarter, quarter >= endQuarter { return false }
            return true
        }
        var dayCache: [Int64: Date] = [:]
        func day(of quarter: Int64) -> Date {
            if let cached = dayCache[quarter] { return cached }
            let value = calendar.startOfDay(for: QuarterBucket.start(quarter))
            dayCache[quarter] = value
            return value
        }

        struct ModelKey: Hashable {
            let provider: String
            let model: String
        }
        struct SessionAccumulator {
            var counts = TokenCounts()
            var byModel: [ModelKey: TokenCounts] = [:]
            var cost = CostEstimate()
            var latest: Date?
        }
        // Cost is computed per stored row (quarter hour × session × provider
        // × model) and merged, so Copilot billed amounts stay exact and the
        // fallback estimate for unbilled calls is scaled within one row
        // only (see `CostEstimate`). Rates are resolved per (provider,
        // model): a refreshed catalog snapshot depends on the provider label.
        var prices: [ModelKey: ModelPrice?] = [:]
        func rowCost(_ row: StoredRecordUsage) -> CostEstimate {
            let key = ModelKey(provider: row.provider, model: row.model)
            let price: ModelPrice?
            if let cached = prices[key] {
                price = cached
            } else {
                price = pricing.price(provider: row.provider, model: row.model)
                prices[key] = .some(price)
            }
            return CostEstimate.estimate(price: price, counts: row.counts)
        }

        var totals = TokenCounts()
        var byModel: [ModelKey: TokenCounts] = [:]
        var modelCosts: [ModelKey: CostEstimate] = [:]
        var sessions: [String: SessionAccumulator] = [:]
        var daily: [Date: (tokens: Int64, calls: Int64)] = [:]
        var trendBuckets: [Date: Int64] = [:]

        for row in rows {
            let rowDay = day(of: row.quarter)
            let tokens = row.counts.displayedTokens
            var dayEntry = daily[rowDay] ?? (0, 0)
            dayEntry.tokens = TokenStat.saturatingAdd(dayEntry.tokens, tokens)
            dayEntry.calls = TokenStat.saturatingAdd(dayEntry.calls, row.counts.calls)
            daily[rowDay] = dayEntry

            guard inPeriod(row.quarter) else { continue }
            totals.merge(row.counts)
            let key = ModelKey(provider: row.provider, model: row.model)
            let cost = rowCost(row)
            byModel[key, default: TokenCounts()].merge(row.counts)
            modelCosts[key, default: CostEstimate()].merge(cost)
            var session = sessions[row.sessionKey] ?? SessionAccumulator()
            session.counts.merge(row.counts)
            session.byModel[key, default: TokenCounts()].merge(row.counts)
            session.cost.merge(cost)
            if let latest = row.latestAt, session.latest.map({ latest > $0 }) ?? true { session.latest = latest }
            sessions[row.sessionKey] = session

            if period == .day {
                let start = QuarterBucket.start(row.quarter)
                let hours = (start.timeIntervalSince(today) / 3_600).rounded(.down)
                let hourStart = today.addingTimeInterval(hours * 3_600)
                trendBuckets[hourStart] = TokenStat.saturatingAdd(trendBuckets[hourStart] ?? 0, tokens)
            }
        }

        // Models and providers.
        let modelRows = byModel.map { key, counts in
            TokenModelRow(provider: key.provider, model: key.model, counts: counts,
                          cost: modelCosts[key] ?? CostEstimate())
        }.sorted(by: Self.modelOrder)
        var cost = CostEstimate()
        for row in modelRows { cost.merge(row.cost) }
        let providers = Dictionary(grouping: modelRows, by: \.provider).map { provider, models in
            var counts = TokenCounts()
            var providerCost = CostEstimate()
            for model in models {
                counts.merge(model.counts)
                providerCost.merge(model.cost)
            }
            return TokenProviderRow(provider: provider, counts: counts, cost: providerCost, models: models)
        }.sorted { lhs, rhs in
            lhs.counts.displayedTokens != rhs.counts.displayedTokens
                ? lhs.counts.displayedTokens > rhs.counts.displayedTokens
                : lhs.provider < rhs.provider
        }

        // Sessions, newest first.
        let orderedSessions = sessions.sorted { lhs, rhs in
            switch (lhs.value.latest, rhs.value.latest) {
            case let (l?, r?): return l != r ? l > r : lhs.key < rhs.key
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return lhs.key < rhs.key
            }
        }
        let sessionRows: [TokenSessionRow] = orderedSessions.prefix(Self.maxSessionRows).map { key, session in
            var modelTokens: [String: Int64] = [:]
            var providerTokens: [String: Int64] = [:]
            for (modelKey, counts) in session.byModel {
                if !modelKey.model.isEmpty {
                    modelTokens[modelKey.model] = TokenStat.saturatingAdd(modelTokens[modelKey.model] ?? 0, counts.displayedTokens)
                }
                if !modelKey.provider.isEmpty {
                    providerTokens[modelKey.provider] = TokenStat.saturatingAdd(providerTokens[modelKey.provider] ?? 0, counts.displayedTokens)
                }
            }
            let resolved = title(key)
            return TokenSessionRow(
                sessionKey: key,
                title: resolved?.text,
                titleSource: resolved?.source,
                providers: Self.rankedNames(providerTokens),
                models: Self.rankedNames(modelTokens),
                latestAt: session.latest,
                counts: session.counts,
                cost: session.cost
            )
        }

        // Tools in the period.
        var toolTotals: [String: Int64] = [:]
        for row in toolRows {
            guard inPeriod(row.quarter) else { continue }
            toolTotals[row.tool] = TokenStat.saturatingAdd(toolTotals[row.tool] ?? 0, row.calls)
        }
        let tools = toolTotals.map { TokenToolRow(tool: $0.key, calls: $0.value) }
            .sorted { $0.calls != $1.calls ? $0.calls > $1.calls : $0.tool < $1.tool }
        let toolCalls = tools.reduce(Int64(0)) { TokenStat.saturatingAdd($0, $1.calls) }

        // Heatmap: fixed window ending today.
        let heatmap = days(from: heatmapStart, through: today).map { date in
            TokenDayPoint(day: date, tokens: daily[date]?.tokens ?? 0, calls: daily[date]?.calls ?? 0)
        }

        // Trend for the period.
        let earliest = earliestQuarter.map(QuarterBucket.start)
        let trend: [TokenTrendPoint]
        let granularity: TokenTrendGranularity
        switch period {
        case .day:
            granularity = .hour
            let tomorrow = dayStart(offset: 1, from: today) ?? today.addingTimeInterval(86_400)
            let hours = max(1, Int((tomorrow.timeIntervalSince(today) / 3_600).rounded(.up)))
            trend = (0..<hours).map { index in
                let start = today.addingTimeInterval(TimeInterval(index) * 3_600)
                return TokenTrendPoint(start: start, tokens: trendBuckets[start] ?? 0)
            }
        case .month, .total:
            granularity = .day
            let first: Date
            if let periodStart {
                first = periodStart
            } else if let earliest {
                first = min(calendar.startOfDay(for: earliest), today)
            } else {
                first = dayStart(offset: -29, from: today) ?? today
            }
            trend = days(from: first, through: today).map { date in
                TokenTrendPoint(start: date, tokens: daily[date]?.tokens ?? 0)
            }
        }

        return TokenUsageSnapshot(
            period: period,
            generatedAt: now,
            periodStart: periodStart,
            timeZoneIdentifier: calendar.timeZone.identifier,
            hasAnyData: hasAnyData,
            totals: totals,
            cost: cost,
            providers: providers,
            models: modelRows,
            sessions: sessionRows,
            sessionCount: sessions.count,
            tools: tools,
            toolCalls: toolCalls,
            heatmap: heatmap,
            trend: trend,
            trendGranularity: granularity,
            quotas: quotas.sorted { Self.quotaOrder($0.category) < Self.quotaOrder($1.category) },
            earliestObservation: earliest,
            lane: lane,
            retentionDays: retentionDays,
            pricingRevision: pricing.revision,
            pricingSource: pricing.source,
            pricingAsOf: pricing.asOf,
            pricingNote: pricing.note,
            pricingProvenance: pricing.provenance
        )
    }

    /// Local days `[from, through]`, both local starts of day. Bounded by
    /// the maximum retention so a corrupt bucket cannot explode the list.
    private func days(from start: Date, through end: Date) -> [Date] {
        var out: [Date] = []
        let first = calendar.startOfDay(for: start)
        let last = calendar.startOfDay(for: end)
        let limit = MonitorSettings.retentionDaysRange.upperBound + 400
        for offset in 0..<limit {
            guard let day = dayStart(offset: offset, from: first), day <= last else { break }
            // Defensive: never emit the same key twice.
            if day != out.last { out.append(day) }
        }
        return out
    }

    private static func modelOrder(_ lhs: TokenModelRow, _ rhs: TokenModelRow) -> Bool {
        if lhs.counts.displayedTokens != rhs.counts.displayedTokens {
            return lhs.counts.displayedTokens > rhs.counts.displayedTokens
        }
        return (lhs.provider, lhs.model) < (rhs.provider, rhs.model)
    }

    private static func rankedNames(_ tokens: [String: Int64]) -> [String] {
        tokens.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
    }

    private static func quotaOrder(_ category: String) -> Int {
        SessionEventAdapter.quotaCategories.firstIndex(of: category) ?? Int.max
    }
}
