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
        rollUp(
            rows: rows, tools: toolRows, quotas: quotas, earliestQuarter: earliestQuarter, hasAnyData: hasAnyData,
            lane: lane, retentionDays: retentionDays, includeSessionLookup: false, title: title
        ).snapshot
    }

    /// `build`, plus (when `includeSessionLookup`) every session's sums for
    /// the period keyed by exact session key, taken before the
    /// `maxSessionRows` presentation cap.
    func rollUp(
        rows: [StoredRecordUsage],
        tools toolRows: [(quarter: Int64, tool: String, calls: Int64)],
        quotas: [QuotaCategorySnapshot],
        earliestQuarter: Int64?,
        hasAnyData: Bool,
        lane: TokenLaneStatus,
        retentionDays: Int,
        includeSessionLookup: Bool,
        title: (String) -> (text: String, source: SessionTitleSource)?
    ) -> (snapshot: TokenUsageSnapshot, sessions: [String: SessionTokenUsage]) {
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

        typealias ModelKey = RowPricer.ModelKey
        struct SessionAccumulator {
            var counts = TokenCounts()
            var byModel: [ModelKey: TokenCounts] = [:]
            var modelCosts: [ModelKey: CostEstimate] = [:]
            var cost = CostEstimate()
            var latest: Date?
        }
        var pricer = RowPricer(pricing: pricing)

        var totals = TokenCounts()
        var byModel: [ModelKey: TokenCounts] = [:]
        var modelCosts: [ModelKey: CostEstimate] = [:]
        var sessions: [String: SessionAccumulator] = [:]
        var daily: [Date: (tokens: Int64, calls: Int64, cost: CostEstimate)] = [:]
        var trendBuckets: [Date: Int64] = [:]

        for row in rows {
            let rowDay = day(of: row.quarter)
            let tokens = row.counts.displayedTokens
            let inRequestedPeriod = inPeriod(row.quarter)
            let inHeatmap = rowDay >= heatmapStart && rowDay <= today
            // Price each canonical stored row once, then reuse that result
            // for the selected-period totals and the fixed heatmap window.
            // Observer previews and other diagnostic sources never enter
            // this accounting path.
            let rowCost = inRequestedPeriod || inHeatmap ? pricer.cost(row) : CostEstimate()
            var dayEntry = daily[rowDay] ?? (0, 0, CostEstimate())
            dayEntry.tokens = TokenStat.saturatingAdd(dayEntry.tokens, tokens)
            dayEntry.calls = TokenStat.saturatingAdd(dayEntry.calls, row.counts.calls)
            if inHeatmap { dayEntry.cost.merge(rowCost) }
            daily[rowDay] = dayEntry

            guard inRequestedPeriod else { continue }
            totals.merge(row.counts)
            let key = ModelKey(provider: row.provider, model: row.model)
            byModel[key, default: TokenCounts()].merge(row.counts)
            modelCosts[key, default: CostEstimate()].merge(rowCost)
            var session = sessions[row.sessionKey] ?? SessionAccumulator()
            session.counts.merge(row.counts)
            session.byModel[key, default: TokenCounts()].merge(row.counts)
            if includeSessionLookup { session.modelCosts[key, default: CostEstimate()].merge(rowCost) }
            session.cost.merge(rowCost)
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
        let modelRows = Self.modelRows(byModel, costs: modelCosts)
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
            TokenDayPoint(day: date, tokens: daily[date]?.tokens ?? 0, calls: daily[date]?.calls ?? 0,
                          cost: daily[date]?.cost ?? CostEstimate())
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

        var sessionLookup: [String: SessionTokenUsage] = [:]
        if includeSessionLookup {
            sessionLookup.reserveCapacity(sessions.count)
            for (key, session) in sessions {
                sessionLookup[key] = SessionTokenUsage(
                    counts: session.counts, cost: session.cost,
                    models: Self.modelRows(session.byModel, costs: session.modelCosts), latestAt: session.latest
                )
            }
        }

        let snapshot = TokenUsageSnapshot(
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
        return (snapshot, sessionLookup)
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

    private static func modelRows(
        _ counts: [RowPricer.ModelKey: TokenCounts], costs: [RowPricer.ModelKey: CostEstimate]
    ) -> [TokenModelRow] {
        counts.map { key, counts in
            TokenModelRow(provider: key.provider, model: key.model, counts: counts, cost: costs[key] ?? CostEstimate())
        }.sorted(by: modelOrder)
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

/// Per-row cost with a per-(provider, model) rate cache. Cost is computed
/// per stored row (quarter hour × session × provider × model) and merged,
/// so Copilot billed amounts stay exact and the fallback estimate for
/// unbilled calls is scaled within one row only (see `CostEstimate`). Rates
/// are resolved per (provider, model): a refreshed catalog snapshot depends
/// on the provider label.
struct RowPricer {
    struct ModelKey: Hashable {
        let provider: String
        let model: String
    }

    let pricing: ModelPricingSnapshot
    private var prices: [ModelKey: ModelPrice?] = [:]

    init(pricing: ModelPricingSnapshot) {
        self.pricing = pricing
    }

    mutating func cost(_ row: StoredRecordUsage) -> CostEstimate {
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
}

// MARK: - Shared accounting frame

extension TokenUsageBuilder {
    /// Earliest quarter a frame needs for usage rows and for tool rows:
    /// the union of the requested periods' windows (each includes the
    /// heatmap window, which covers the 14-day history). `nil` = all
    /// retained rows, only when Total is requested.
    static func frameWindow(
        periods: Set<TokenPeriod>, calendar: Calendar, now: Date
    ) -> (rowsSinceQuarter: Int64?, toolsSinceQuarter: Int64?) {
        var rows: Int64? = .max
        var tools: Int64? = .max
        for period in periods.union([.day]) {
            let builder = TokenUsageBuilder(calendar: calendar, now: now, period: period)
            rows = rows.flatMap { current in builder.rowsSinceQuarter.map { min(current, $0) } }
            tools = tools.flatMap { current in builder.toolsSinceQuarter.map { min(current, $0) } }
        }
        return (rows, tools)
    }

    /// Builds every requested projection, Today's uncapped session lookup
    /// and the 14-day history from one set of rows, one `now`, calendar and
    /// pricing snapshot. `rows`/`tools` must cover `frameWindow(periods:)`.
    static func accountingFrame(
        periods: Set<TokenPeriod>,
        selected: TokenPeriod?,
        calendar: Calendar,
        now: Date,
        pricing: ModelPricingSnapshot,
        rows: [StoredRecordUsage],
        tools: [(quarter: Int64, tool: String, calls: Int64)],
        quotas: [QuotaCategorySnapshot],
        earliestQuarter: Int64?,
        hasAnyData: Bool,
        lane: TokenLaneStatus,
        retentionDays: Int,
        title: (String) -> (text: String, source: SessionTitleSource)?
    ) -> AccountingFrame {
        func builder(_ period: TokenPeriod) -> TokenUsageBuilder {
            TokenUsageBuilder(calendar: calendar, now: now, period: period, pricing: pricing)
        }
        // Keep input order for per-row cost merging. Only allocate a subset
        // after finding an excluded row; already-windowed inputs stay shared.
        func windowed<Row>(
            _ input: [Row], since: Int64?, before: Int64? = nil,
            quarter: (Row) -> Int64
        ) -> [Row] {
            func includes(_ row: Row) -> Bool {
                let value = quarter(row)
                if let since, value < since { return false }
                if let before, value >= before { return false }
                return true
            }
            guard let firstExcluded = input.firstIndex(where: { !includes($0) }) else { return input }
            var result = Array(input[..<firstExcluded])
            for row in input.dropFirst(firstExcluded + 1) where includes(row) {
                result.append(row)
            }
            return result
        }
        let day = builder(.day)
        let dayRowsSince = day.rowsSinceQuarter
        let dayToolsSince = day.toolsSinceQuarter
        let dayRows = windowed(rows, since: dayRowsSince, quarter: { $0.quarter })
        let dayTools = windowed(tools, since: dayToolsSince, quarter: { $0.quarter })
        let today = day.rollUp(
            rows: dayRows, tools: dayTools, quotas: quotas, earliestQuarter: earliestQuarter, hasAnyData: hasAnyData,
            lane: lane, retentionDays: retentionDays, includeSessionLookup: true, title: title
        )
        var projections: [TokenPeriod: TokenUsageSnapshot] = [.day: today.snapshot]
        for period in periods.union(selected.map { [$0] } ?? []) where period != .day {
            let projection = builder(period)
            let projectionRows = period == .total ? rows : (
                projection.rowsSinceQuarter == dayRowsSince ? dayRows :
                    windowed(rows, since: projection.rowsSinceQuarter, quarter: { $0.quarter })
            )
            let projectionTools = period == .total ? tools : (
                projection.toolsSinceQuarter == dayToolsSince ? dayTools :
                    windowed(tools, since: projection.toolsSinceQuarter, quarter: { $0.quarter })
            )
            projections[period] = projection.build(
                rows: projectionRows, tools: projectionTools, quotas: quotas, earliestQuarter: earliestQuarter, hasAnyData: hasAnyData,
                lane: lane, retentionDays: retentionDays, title: title
            )
        }
        let historyRows = windowed(
            dayRows,
            since: day.dayStart(offset: -(AccountingFrame.historyDays - 1), from: day.today).map(QuarterBucket.of),
            before: day.dayStart(offset: 1, from: day.today).map(QuarterBucket.of),
            quarter: { $0.quarter }
        )
        return AccountingFrame(
            generatedAt: now,
            timeZoneIdentifier: calendar.timeZone.identifier,
            pricingRevision: pricing.revision,
            today: today.snapshot,
            projections: projections,
            selectedPeriod: selected,
            history: day.history(rows: historyRows, days: AccountingFrame.historyDays),
            todaySessions: today.sessions
        )
    }

    /// The last `days` local days ending today, oldest first. Day bounds
    /// use the same quarter rule as the Day period (`periodStart` …
    /// `periodEnd`), so the last day equals the Day projection exactly.
    func history(rows: [StoredRecordUsage], days: Int) -> [AccountingDay] {
        guard days > 0 else { return [] }
        let starts = (-(days - 1)...1).compactMap { dayStart(offset: $0, from: today) }
        guard starts.count == days + 1 else { return [] }
        let bounds = starts.map(QuarterBucket.of)
        typealias ModelKey = RowPricer.ModelKey
        var counts = [TokenCounts](repeating: TokenCounts(), count: days)
        var models = [[ModelKey: TokenCounts]](repeating: [:], count: days)
        var modelCosts = [[ModelKey: CostEstimate]](repeating: [:], count: days)
        var pricer = RowPricer(pricing: pricing)
        for row in rows {
            guard row.quarter >= bounds[0], row.quarter < bounds[days],
                  let index = (0..<days).last(where: { bounds[$0] <= row.quarter }) else { continue }
            let key = ModelKey(provider: row.provider, model: row.model)
            let cost = pricer.cost(row)
            counts[index].merge(row.counts)
            models[index][key, default: TokenCounts()].merge(row.counts)
            modelCosts[index][key, default: CostEstimate()].merge(cost)
        }
        return (0..<days).map { index in
            let rows = Self.modelRows(models[index], costs: modelCosts[index])
            // Merged in model-row order, exactly like a period's `cost`, so
            // the last day's USD equals the Day projection's bit for bit.
            var cost = CostEstimate()
            for row in rows { cost.merge(row.cost) }
            return AccountingDay(day: starts[index], counts: counts[index], cost: cost, models: rows)
        }
    }
}
