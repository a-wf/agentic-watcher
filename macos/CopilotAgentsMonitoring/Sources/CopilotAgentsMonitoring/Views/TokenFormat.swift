import CAMCore
import Foundation

/// Pure, SwiftUI-free presentation helpers for the Tokens tab. Compiled by
/// the app-source harness together with the test-built CAMCore (like
/// `Format.swift`), so every function is deterministic for given inputs
/// (calendars and "now" are parameters).
enum TokenFormat {
    // MARK: Numbers

    /// Compact count with at most one decimal, trailing ".0" dropped:
    /// 950, 7K, 440.7K, 7M, 11.7M, 1.2B. Rounding that reaches the next unit
    /// moves up (999,960 → "1M", not "1000K"). Negative values are "0".
    static func compact(_ value: Int64) -> String {
        guard value > 0 else { return "0" }
        if value < 1_000 { return "\(value)" }
        let units: [(Double, String)] = [(1e3, "K"), (1e6, "M"), (1e9, "B"), (1e12, "T")]
        let v = Double(value)
        for (index, (scale, suffix)) in units.enumerated() {
            let scaled = (v / scale * 10).rounded() / 10
            let isLast = index == units.count - 1
            if scaled < 1_000 || isLast {
                return oneDecimal(scaled) + suffix
            }
        }
        return "\(value)"
    }

    private static func oneDecimal(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() { return String(format: "%.0f", rounded) }
        return String(format: "%.1f", rounded)
    }

    /// Exact count with "," grouping (locale-independent): 29,106,891.
    static func grouped(_ value: Int64) -> String {
        let digits = String(value.magnitude)
        var out = ""
        for (index, character) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(character)
        }
        return value < 0 ? "-" + out : out
    }

    /// Share of `part` in `total` as a 0…1 fraction (0 when total ≤ 0).
    static func fraction(_ part: Int64, of total: Int64) -> Double {
        guard total > 0, part > 0 else { return 0 }
        return min(1, Double(part) / Double(total))
    }

    /// Rounded percent: "40%". A nonzero share that rounds to 0 is "<1%";
    /// a share short of the whole never rounds to "100%" (shows ">99%").
    /// "—" when the total is unknown/zero.
    static func share(_ part: Int64, of total: Int64) -> String {
        guard total > 0 else { return "—" }
        guard part > 0 else { return "0%" }
        let percent = Double(part) / Double(total) * 100
        if percent < 0.5 { return "<1%" }
        if part < total, percent >= 99.5 { return ">99%" }
        return "\(Int(percent.rounded()))%"
    }

    // MARK: Cost

    /// "$65.43" (every call billed by Copilot: exact) / "$16.12 est." (API
    /// list-price estimate) / "$3.10 partial est." (billed + estimate, or
    /// some calls unpriced) / "—" (nothing billed or priced). Amounts below
    /// one cent show "<$0.01".
    static func cost(_ estimate: CostEstimate) -> String {
        switch estimate.state {
        case .unavailable: return "—"
        case .billed: return dollars(estimate.totalUSD)
        case .estimate: return dollars(estimate.totalUSD) + " est."
        case .partial, .billedPartial: return dollars(estimate.totalUSD) + " partial est."
        }
    }

    /// Short form for rows: "$1.23" (billed), "~$1.23" (estimate), "$1.23*"
    /// (partial), "—".
    static func costShort(_ estimate: CostEstimate) -> String {
        switch estimate.state {
        case .unavailable: return "—"
        case .billed: return dollars(estimate.totalUSD)
        case .estimate: return "~" + dollars(estimate.totalUSD)
        case .partial, .billedPartial: return dollars(estimate.totalUSD) + "*"
        }
    }

    /// Header form: "$65.43" (billed), "$16.12 est.", "$3.10* est.", "—".
    static func headerCost(_ estimate: CostEstimate) -> String {
        switch estimate.state {
        case .unavailable: return "—"
        case .billed: return dollars(estimate.totalUSD)
        case .estimate: return dollars(estimate.totalUSD) + " est."
        case .partial, .billedPartial: return dollars(estimate.totalUSD) + "* est."
        }
    }

    /// GitHub AI credits (1 credit = $0.01), whole credits like cents:
    /// "6,543 credits", "1 credit", "<1 credit", "0 credits".
    static func credits(_ credits: Double, unit: String = "credit") -> String {
        guard credits.isFinite, credits >= 0 else { return "—" }
        if credits > 0, credits < 0.5 { return "<1 \(unit)" }
        let whole = Int64(credits.rounded())
        return "\(grouped(whole)) \(unit)\(whole == 1 ? "" : "s")"
    }

    /// "6,543 AI credits", from the Copilot-billed part only.
    static func aiCredits(_ estimate: CostEstimate) -> String {
        credits(estimate.billedCredits, unit: "AI credit")
    }

    /// Detail lines for tooltips/accessibility: what is billed by Copilot,
    /// what is estimated, and coverage. `updatingBilling` = the v6 billing
    /// backfill is still reading history (older calls may turn exact).
    static func costDetails(_ estimate: CostEstimate, updatingBilling: Bool = false) -> [String] {
        var lines: [String] = []
        switch estimate.state {
        case .unavailable:
            lines.append("Cost unavailable")
            if estimate.unpricedCalls > 0 {
                lines.append("\(calls(estimate.unpricedCalls)) without Copilot billing data use models without a usable list price.")
            }
        case .billed:
            lines.append("Cost \(dollars(estimate.totalUSD)) (Copilot billed)")
            lines.append("\(aiCredits(estimate)) (Copilot billed) · \(calls(estimate.billedCalls))")
        case .billedPartial:
            lines.append("Cost \(cost(estimate))")
            lines.append("\(dollars(estimate.billedUSD)) · \(aiCredits(estimate)) billed by Copilot for \(grouped(estimate.billedCalls)) of \(calls(estimate.calls))")
            if estimate.pricedCalls > 0 {
                lines.append("+ \(dollars(estimate.usd)) estimated from API list prices for \(calls(estimate.pricedCalls)) without Copilot billing data")
            }
            if estimate.unpricedCalls > 0 {
                lines.append("\(calls(estimate.unpricedCalls)) without billing data use models without a usable list price and are not included.")
            }
        case .estimate, .partial:
            lines.append("Estimated cost \(cost(estimate))")
            lines.append("No Copilot billing data for these calls; estimated from API list prices.")
            if estimate.unpricedCalls > 0 {
                lines.append("\(calls(estimate.unpricedCalls)) use models without a usable list price and are not included.")
            }
        }
        if estimate.unbilledCalls > 0, estimate.incompleteFields {
            lines.append("Some estimated calls lacked token fields (missing cache counts are priced as uncached input).")
        }
        if updatingBilling, estimate.state != .billed {
            lines.append("Updating billing from session history…")
        }
        return lines
    }

    /// Accessibility wording that states exact vs estimated.
    static func costAccessibility(_ estimate: CostEstimate) -> String {
        switch estimate.state {
        case .unavailable: return "Cost unavailable"
        case .billed:
            return "Copilot billed cost \(dollars(estimate.totalUSD)), \(aiCredits(estimate))"
        case .billedPartial:
            var parts = ["Partially estimated cost \(dollars(estimate.totalUSD)): \(dollars(estimate.billedUSD)) billed by Copilot"]
            if estimate.pricedCalls > 0 {
                parts.append("\(dollars(estimate.usd)) estimated")
            }
            if estimate.unpricedCalls > 0 {
                parts.append("\(calls(estimate.unpricedCalls)) without billing data not included (no list price)")
            }
            return parts.joined(separator: ", ")
        case .estimate: return "Estimated cost \(dollars(estimate.totalUSD))"
        case .partial: return "Partially estimated cost \(dollars(estimate.totalUSD))"
        }
    }

    /// Provenance footnote for a period's cost: Copilot billing source when
    /// any call is billed, the fallback table note when any call is
    /// estimated, and coverage when mixed.
    static func costNote(_ estimate: CostEstimate, billingNote: String, pricingNote: String) -> String {
        if estimate.billedCalls == 0 { return pricingNote }
        if estimate.unbilledCalls == 0 { return billingNote }
        return "\(billingNote) Copilot billing data covers \(grouped(estimate.billedCalls)) of \(calls(estimate.calls)). \(pricingNote)"
    }

    static func dollars(_ usd: Double) -> String {
        guard usd.isFinite, usd >= 0 else { return "—" }
        if usd > 0, usd < 0.005 { return "<$0.01" }
        return "$" + groupedDecimal(usd)
    }

    private static func groupedDecimal(_ value: Double) -> String {
        let cents = Int64((value * 100).rounded())
        let whole = grouped(cents / 100)
        let fraction = cents % 100
        return whole + "." + (fraction < 10 ? "0" : "") + "\(fraction)"
    }

    // MARK: Menu bar (daily usage)

    /// Status-item text, multi-line help and one-line accessibility label
    /// for the menu-bar choice. `lines` (daily usage with a summary only):
    /// the visible text stacked top to bottom beside the icon (tokens, then
    /// cost); `nil` shows `title` as the ordinary one-line button title.
    /// `title` is always the one-line form of the same text.
    struct MenuBarUsage: Equatable {
        let title: String
        let help: String
        let accessibility: String
        var lines: [String]? = nil
    }

    /// Menu-bar daily usage with the popup header's Today values
    /// (`PanelView.headerSummary`): `summary` is the header's
    /// `HeaderTokenSummary` for the local day from the frame displayable now
    /// (`nil` while loading or unavailable), always the day whatever the
    /// header's period. Same limitations as the header; no extra markers.
    ///
    /// Visible text: only the header's compact tokens and cost, no labels,
    /// on two stacked `lines`: ["76M", "$23.33"] (Copilot billed),
    /// ["76M", "$23.33 est."], ["76M", "$23.33* est."], ["76M", "—"] (cost
    /// unavailable), ["0", "—"] (no usage records); one-line `title`
    /// "76M · $23.33" etc. While loading "…" and when unavailable "—"
    /// (one line, `lines` nil).
    /// Help: "Daily usage (local day)" plus the header's detail lines
    /// (without its period label and click hint). Accessibility: the same
    /// context with the title (or state word), then those lines.
    static func menuBarToday(_ summary: HeaderTokenSummary?, unavailable: Bool, calendar: Calendar) -> MenuBarUsage {
        let heading = "Daily usage (local day)"
        let title: String
        let state: String
        let details: [String]
        var lines: [String]?
        if let summary {
            let stacked = [compact(summary.tokens), headerCost(summary.cost)]
            lines = stacked
            title = stacked.joined(separator: " · ")
            state = title
            details = [
                summary.periodStart.map { "Since \(shortDate($0, calendar: calendar))" } ?? "Current local day",
                "\(grouped(summary.tokens)) tokens (input \(grouped(summary.input)), output \(grouped(summary.output)))",
                calls(summary.calls),
            ] + costDetails(summary.cost, updatingBilling: summary.billingUpdating) + [
                "Usage records · updated \(Format.dateTime(summary.generatedAt))",
            ]
        } else {
            title = unavailable ? "—" : "…"
            state = unavailable ? "Unavailable" : "Loading…"
            details = [state]
        }
        return MenuBarUsage(
            title: title,
            help: (["Agentic Watcher · \(heading)"] + details).joined(separator: "\n"),
            accessibility: (["Agentic Watcher, daily usage (local day): \(state)"]
                + (summary == nil ? [] : details)).joined(separator: "; "),
            lines: lines
        )
    }

    // MARK: Rates

    /// Cache hit (cache-read share of input): "56%"; `nil` when unknown.
    static func cacheHit(_ ratio: Double?) -> String? {
        guard let ratio, ratio.isFinite, ratio >= 0 else { return nil }
        return "\(Int((min(ratio, 1) * 100).rounded()))%"
    }

    /// Output throughput: "48 tok/s", "7.5 tok/s" (< 10), `nil` when unknown.
    static func tokensPerSecond(_ value: Double?) -> String? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        if value < 10 { return oneDecimal(value) + " tok/s" }
        return "\(Int(value.rounded())) tok/s"
    }

    static func calls(_ count: Int64) -> String {
        "\(grouped(count)) \(count == 1 ? "call" : "calls")"
    }

    // MARK: Time

    /// "HH:mm" when `date` is on the same local day as `now`, else
    /// "MM/dd HH:mm" (24-hour, zero-padded).
    static func sessionTime(_ date: Date, now: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = pad(parts.hour ?? 0) + ":" + pad(parts.minute ?? 0)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        return pad(parts.month ?? 0) + "/" + pad(parts.day ?? 0) + " " + time
    }

    private static func pad(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }

    /// Countdown to a quota reset: "18d 10h", "5h 12m", "12m", "<1m";
    /// "due" once the reset time has passed.
    static func resetCountdown(to reset: Date, now: Date) -> String {
        let seconds = reset.timeIntervalSince(now)
        guard seconds > 0 else { return "due" }
        let minutes = Int(seconds / 60)
        let days = minutes / 1_440
        let hours = (minutes % 1_440) / 60
        let mins = minutes % 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        if mins > 0 { return "\(mins)m" }
        return "<1m"
    }

    /// Caption under the big total: "Today", "November 2026",
    /// "Total · since Jun 3, 2026" (or "Total · no data retained").
    static func periodCaption(_ period: TokenPeriod, earliest: Date?, now: Date, calendar: Calendar) -> String {
        switch period {
        case .day:
            return "Today"
        case .month:
            let month = calendar.component(.month, from: now)
            let year = calendar.component(.year, from: now)
            let symbols = calendar.monthSymbols
            let name = (1...symbols.count).contains(month) ? symbols[month - 1] : "\(month)"
            return "\(name) \(year)"
        case .total:
            guard let earliest else { return "Total · no data retained" }
            return "Total · since " + shortDate(earliest, calendar: calendar)
        }
    }

    /// "Jun 3, 2026" from the calendar's locale month symbols.
    static func shortDate(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let symbols = calendar.shortMonthSymbols
        let month = parts.month.flatMap { (1...symbols.count).contains($0) ? symbols[$0 - 1] : nil } ?? "?"
        return "\(month) \(parts.day ?? 0), \(parts.year ?? 0)"
    }

    static func periodTitle(_ period: TokenPeriod) -> String {
        switch period {
        case .day: return "Day"
        case .month: return "Month"
        case .total: return "Total"
        }
    }

    // MARK: Quotas

    static func quotaLabel(_ category: String) -> String {
        switch category {
        case "premium_interactions": return "Premium"
        case "chat": return "Chat"
        case "completions": return "Completions"
        default: return category
        }
    }

    /// "93% left", "Unlimited", or "—" (unknown).
    static func remaining(_ quota: QuotaCategorySnapshot) -> String {
        if quota.isUnlimited == true { return "Unlimited" }
        guard let percent = quota.remainingPercentage else { return "—" }
        return "\(Int(percent.rounded(.down)))% left"
    }

    /// Reset time shown on the limits card: the premium category's, else
    /// the earliest known.
    static func resetDate(_ quotas: [QuotaCategorySnapshot]) -> Date? {
        if let premium = quotas.first(where: { $0.category == "premium_interactions" })?.resetDate { return premium }
        return quotas.compactMap(\.resetDate).min()
    }

    // MARK: Sessions

    /// "GitHub Copilot · gpt-6.1-terra", "GitHub Copilot · 5 models",
    /// "Unknown provider · model not reported".
    static func sessionHeadline(providers: [String], models: [String]) -> String {
        let provider: String
        switch providers.count {
        case 0: provider = "Unknown provider"
        case 1: provider = providers[0]
        default: provider = "\(providers.count) providers"
        }
        let model: String
        switch models.count {
        case 0: model = "model not reported"
        case 1: model = models[0]
        default: model = "\(models.count) models"
        }
        return provider + " · " + model
    }

    /// "14:26 · 4 calls · 56% · 48 tok/s"; unknown parts are omitted.
    static func sessionStats(latestAt: Date?, counts: TokenCounts, now: Date, calendar: Calendar) -> String {
        var parts: [String] = []
        if let latestAt { parts.append(sessionTime(latestAt, now: now, calendar: calendar)) }
        parts.append(calls(counts.calls))
        if let hit = cacheHit(counts.cacheHitRatio) { parts.append(hit) }
        if let rate = tokensPerSecond(counts.outputTokensPerSecond) { parts.append(rate) }
        return parts.joined(separator: " · ")
    }

    // MARK: Models

    enum ModelFamily: String {
        case anthropic, openai, google, xai, other
    }

    static func family(of model: String) -> ModelFamily {
        let id = model.lowercased()
        if id.hasPrefix("claude") { return .anthropic }
        if id.hasPrefix("gpt") || id.hasPrefix("o1") || id.hasPrefix("o3") || id.hasPrefix("o4") { return .openai }
        if id.hasPrefix("gemini") { return .google }
        if id.hasPrefix("grok") { return .xai }
        return .other
    }

    static func modelName(_ model: String) -> String {
        model.isEmpty ? "Model not reported" : model
    }

    static func providerName(_ provider: String) -> String {
        provider.isEmpty ? "Unknown provider" : provider
    }

    // MARK: Heatmap

    /// One cell of the activity heatmap.
    struct HeatCell: Equatable {
        let day: Date
        let tokens: Int64
        let calls: Int64
        /// 0 = no activity, 1…4 = quartile of the nonzero days' tokens.
        let level: Int
    }

    /// Week columns (oldest first) × 7 weekday rows ordered from the
    /// calendar's `firstWeekday`. Cells before the first point or after the
    /// last are `nil` (rendered empty).
    static func heatmapColumns(_ points: [TokenDayPoint], calendar: Calendar) -> [[HeatCell?]] {
        guard let first = points.first else { return [] }
        let thresholds = levelThresholds(points.map(\.tokens))
        var columns: [[HeatCell?]] = []
        var column: [HeatCell?] = Array(repeating: nil, count: 7)
        var previous = first.day
        for point in points {
            let row = weekdayRow(point.day, calendar: calendar)
            // A new column starts at the first weekday, or whenever a week
            // boundary was crossed (gaps in the input).
            if point.day != first.day,
               row == 0 || !calendar.isDate(point.day, equalTo: previous, toGranularity: .weekOfYear) {
                columns.append(column)
                column = Array(repeating: nil, count: 7)
            }
            previous = point.day
            column[row] = HeatCell(day: point.day, tokens: point.tokens, calls: point.calls,
                                   level: level(point.tokens, thresholds: thresholds, active: point.calls > 0))
        }
        columns.append(column)
        return columns
    }

    /// 0-based row of `date` counted from `calendar.firstWeekday`.
    static func weekdayRow(_ date: Date, calendar: Calendar) -> Int {
        let weekday = calendar.component(.weekday, from: date)
        return ((weekday - calendar.firstWeekday) % 7 + 7) % 7
    }

    /// Quartile upper bounds of the positive values (ascending, 3 values),
    /// or empty when there are none.
    static func levelThresholds(_ values: [Int64]) -> [Int64] {
        let positive = values.filter { $0 > 0 }.sorted()
        guard !positive.isEmpty else { return [] }
        func quantile(_ q: Double) -> Int64 {
            positive[min(positive.count - 1, Int((Double(positive.count - 1) * q).rounded()))]
        }
        return [quantile(0.25), quantile(0.5), quantile(0.75)]
    }

    static func level(_ value: Int64, thresholds: [Int64], active: Bool) -> Int {
        guard value > 0 else { return active ? 1 : 0 }
        guard thresholds.count == 3 else { return 4 }
        if value <= thresholds[0] { return 1 }
        if value <= thresholds[1] { return 2 }
        if value <= thresholds[2] { return 3 }
        return 4
    }

    /// Month labels for columns whose first visible day starts a new month
    /// (column index, short month symbol). Labels closer than 3 columns to
    /// the previous one are dropped to avoid overlap.
    static func monthLabels(_ columns: [[HeatCell?]], calendar: Calendar) -> [(column: Int, label: String)] {
        var out: [(column: Int, label: String)] = []
        var lastMonth: Int?
        for (index, column) in columns.enumerated() {
            guard let day = column.compactMap({ $0 }).first?.day else { continue }
            let month = calendar.component(.month, from: day)
            guard month != lastMonth else { continue }
            lastMonth = month
            let symbols = calendar.shortMonthSymbols
            let label = (1...symbols.count).contains(month) ? symbols[month - 1] : "\(month)"
            // Too close to the previous label: keep the newer month.
            if let previous = out.last, index - previous.column < 3 { out.removeLast() }
            out.append((index, label))
        }
        return out
    }

    /// Accessibility text for one heatmap day.
    static func heatCellAccessibility(_ cell: HeatCell, calendar: Calendar) -> String {
        let date = shortDate(cell.day, calendar: calendar)
        guard cell.calls > 0 || cell.tokens > 0 else { return "\(date): no usage" }
        return "\(date): \(grouped(cell.tokens)) tokens, \(calls(cell.calls))"
    }
}
