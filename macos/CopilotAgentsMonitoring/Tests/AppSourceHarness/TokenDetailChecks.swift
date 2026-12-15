import Foundation
import SwiftUI
@testable import CAMCore

/// Exercises the actual route declaration and the snapshot contracts consumed
/// by details. This is not a test of SwiftUI gestures, @State, or view rendering.
enum TokenDetailChecks {
    static func toolkitCoverage() {
        let previousLanguage = Localization.language
        defer { Localization.language = previousLanguage }
        let usage = build(Date(timeIntervalSince1970: 1_800_000_000), rows: [])
        for (language, phrases) in [
            (UILanguage.english, ["1 billion = $0.01", "unbilled calls at API list prices",
                                  "OpenTelemetry chat spans", "per-token prices and checkpoints", "coverage can differ"]),
            (.simplifiedChinese, ["10 亿等于 0.01 美元", "按 API 标价估算未计费的调用",
                                   "OpenTelemetry 聊天跨度", "价格和检查点", "覆盖范围可能不同"])
        ] {
            Localization.language = language
            let text = viewText(TokensDetailView(usage: usage, destination: .cost).body)
            assert(text.contains { line in line.contains("session.usage_record") && phrases.allSatisfy(line.contains) },
                   "Cost detail must explain both sources, pricing and coverage (\(language)); got \(text)")
        }
    }

    // Read stored view-builder values only, not a rendered SwiftUI host.
    private static func viewText(_ value: Any, underText: Bool = false, depth: Int = 24) -> [String] {
        if underText, let string = value as? String { return [string] }
        guard depth > 0 else { return [] }
        let withinText = underText || value is Text
        return Mirror(reflecting: value).children.flatMap {
            viewText($0.value, underText: withinText, depth: depth - 1)
        }
    }

    static func targets() {
        let day = Date(timeIntervalSince1970: 1_794_312_000)
        let cases: [(TokenDetailDestination, String)] = [
            (.tokens, "Token breakdown"), (.cost, "Cost & AI credits"),
            (.calls, "Model calls"), (.cache, "Cache & reasoning"),
            (.limits, "Copilot limits"), (.models, "Model breakdown"),
            (.sessions, "Session breakdown"), (.tools, "Tool calls"),
            (.provider("same-id"), "Provider usage"), (.model("same-id"), "Model usage"),
            (.session("same-id"), "Session usage"), (.tool("same-id"), "Tool usage"),
            (.activity, "Daily activity"), (.day(day), "Day activity"),
            (.trend, "Token trend"), (.trendPoint(day), "Trend interval"),
            (.availability, "Data availability")
        ]
        for (index, item) in cases.enumerated() {
            assert(item.0.title == item.1)
            for other in cases.dropFirst(index + 1) {
                assert(item.0 != other.0, "Different navigation targets must not alias")
            }
        }
        // Empty/unknown labels and provider-qualified model IDs are valid IDs.
        for id in ["", "provider|gpt-5", "synthetic session 🧪"] {
            assert(TokenDetailDestination.provider(id) == .provider(id))
            assert(TokenDetailDestination.model(id) == .model(id))
            assert(TokenDetailDestination.session(id) == .session(id))
            assert(TokenDetailDestination.tool(id) == .tool(id))
            assert(TokenDetailDestination.model(id) != .model(id + "-other"))
        }
        assert(TokenDetailDestination.day(day) == .day(Date(timeIntervalSince1970: day.timeIntervalSince1970)))
        assert(TokenDetailDestination.trendPoint(day) != .trendPoint(day.addingTimeInterval(3_600)),
               "Distinct intervals, including repeated local hours, must remain distinct")
    }

    static func snapshots() {
        let now = Date(timeIntervalSince1970: 1_794_312_000)
        var counts = TokenCounts()
        counts.calls = 1
        counts.input = TokenStat(sum: 100, known: 1)
        counts.output = TokenStat(sum: 20, known: 1)
        counts.cacheRead = TokenStat(sum: 40, known: 1)
        counts.cacheWrite = TokenStat(sum: 10, known: 1)
        counts.reasoning = TokenStat(sum: 5, known: 1)
        let a = row(now, session: "a", provider: "A", counts: counts)
        var larger = counts
        larger.input.sum = 200
        let b = row(now, session: "b", provider: "B", counts: larger)
        let first = build(now, rows: [a, b], toolCalls: 1, title: "Original")
        let oldModel = first.models.first { $0.provider == "A" }!
        let oldSession = first.sessions.first { $0.id == "a" }!
        assert(first.models.map(\.provider) == ["B", "A"])
        assert(oldModel.cost.state == .estimate)
        assert(oldModel.counts.displayedTokens == 120,
               "Cache and reasoning are subsets, not extra tokens")

        var refreshedCounts = counts
        refreshedCounts.merge(counts)
        refreshedCounts.billedCalls = 2
        refreshedCounts.billedNanoAiu = 246_000_000_000
        refreshedCounts.billedTokens = refreshedCounts.displayedTokens
        let refreshed = build(now.addingTimeInterval(1), rows: [
            row(now, session: "a", provider: "A", counts: refreshedCounts), b
        ], toolCalls: 3, title: "Renamed")
        let freshModel = refreshed.models.first { $0.provider == "A" }!
        let freshSession = refreshed.sessions.first { $0.id == "a" }!
        assert(refreshed.models.map(\.provider) == ["A", "B"])
        assert(TokenDetailDestination.model(oldModel.id) == .model(freshModel.id))
        assert(TokenDetailDestination.provider(first.providers.first { $0.provider == "A" }!.id)
               == .provider(refreshed.providers.first { $0.provider == "A" }!.id))
        assert(TokenDetailDestination.session(oldSession.id) == .session(freshSession.id))
        assert(TokenDetailDestination.tool(first.tools[0].id) == .tool(refreshed.tools[0].id))
        assert(oldSession.title == "Original" && freshSession.title == "Renamed")
        assert(oldModel.counts.calls == 1 && freshModel.counts.calls == 2)
        assert(freshModel.cost.isExact && TokenFormat.cost(freshModel.cost) == "$2.46")
        assert(TokenFormat.aiCredits(freshModel.cost) == "246 AI credits")
        assert(refreshed.cost.state == .billedPartial,
               "One exact model must not make an estimated provider's calls exact")
        assert(refreshed.tools[0].calls == 3 && first.tools[0].calls == 1)
        assert(refreshed.generatedAt != first.generatedAt)

        // Snapshot membership, not a row index or title, defines availability.
        let nextDay = build(now.addingTimeInterval(86_400), rows: [a, b])
        assert(nextDay.hasAnyData && nextDay.models.isEmpty && nextDay.providers.isEmpty)
        assert(nextDay.sessions.isEmpty && nextDay.tools.isEmpty)
        assert(nextDay.totals.calls == 0 && nextDay.cost.state == .unavailable)
        assert(nextDay.heatmap.first { $0.day == utc.startOfDay(for: now) }?.tokens == 340,
               "Activity remains independent of the selected period")
        let expired = build(now, rows: [])
        assert(!expired.hasAnyData && expired.models.isEmpty && expired.sessions.isEmpty)
        assert(expired.cost.state == .unavailable && expired.activeDays == 0)
    }

    static func sessionBound() {
        let now = Date(timeIntervalSince1970: 1_794_312_000)
        var counts = TokenCounts()
        counts.calls = 1
        let rows = (0...TokenUsageBuilder.maxSessionRows).map {
            row(now.addingTimeInterval(Double(-$0)), session: "session-\($0)", counts: counts)
        }
        let usage = build(now, rows: rows)
        assert(usage.sessionCount == 201 && usage.sessions.count == 200)
        assert(usage.totals.calls == 201, "Totals include sessions outside the bounded detail list")
        assert(usage.sessions.first?.id == "session-0")
        assert(usage.sessions.last?.id == "session-199")
        assert(!usage.sessions.contains { $0.id == "session-200" })
        assert(usage.totals.input.isUnknown && usage.totals.output.isUnknown)
        assert(usage.totals.cacheHitRatio == nil && usage.totals.outputTokensPerSecond == nil,
               "Missing fields are unavailable, not measured zero")
    }

    static func dateLabels() {
        // Each harness group runs in its own child process. Change only that
        // process's default zone, not the machine's settings or saved defaults.
        let originalZone = NSTimeZone.default
        defer { NSTimeZone.default = originalZone }
        for (hostID, snapshotID) in [
            ("Etc/UTC", "Pacific/Kiritimati"),
            ("America/Los_Angeles", "Pacific/Kiritimati"),
            ("Etc/UTC", "America/Los_Angeles"),
            ("Etc/UTC", "Asia/Kolkata")
        ] {
            let hostZone = TimeZone(identifier: hostID)!
            NSTimeZone.default = hostZone
            var calendar = Calendar(identifier: .gregorian)
            // Match the localized calendar used by the real heatmap. A bare
            // Gregorian calendar has placeholder month symbols ("M01", …).
            calendar.locale = Locale.current
            calendar.timeZone = TimeZone(identifier: snapshotID)!
            let midnight = calendar.date(from: DateComponents(year: 2026, month: 1, day: 2))!
            let before = midnight.addingTimeInterval(-1_800)
            let after = midnight.addingTimeInterval(1_800)
            let noon = midnight.addingTimeInterval(12 * 3_600)
            let late = midnight.addingTimeInterval(23.5 * 3_600)
            assert(Calendar.current.timeZone.secondsFromGMT(for: midnight)
                   == hostZone.secondsFromGMT(for: midnight), "The host-zone fixture must take effect")
            assert(Calendar.current.isDate(before, inSameDayAs: after),
                   "The snapshot must roll to a new date while the host stays on one date")
            assert(!Calendar.current.isDate(after, inSameDayAs: late),
                   "The host must roll to a new date while the snapshot stays on one date")

            // Help/AX text has a fixed date-only prefix. Parse that text as a
            // date rather than reproducing the production date formatter.
            let heatDateParser = DateFormatter()
            heatDateParser.locale = calendar.locale
            heatDateParser.calendar = calendar
            heatDateParser.timeZone = calendar.timeZone
            heatDateParser.dateFormat = "MMM d, yyyy"
            for sample in [before, midnight, after, late] {
                let cell = TokenFormat.HeatCell(day: sample, tokens: 0, calls: 0, level: 0)
                let text = TokenFormat.heatCellAccessibility(cell, calendar: calendar)
                assert(text.contains(": no usage"),
                       "Heatmap accessibility keeps the no-usage status before appended cost coverage")
                let dateText = String(text.split(separator: ":", maxSplits: 1)[0])
                assert(heatDateParser.date(from: dateText) == calendar.startOfDay(for: sample),
                       "Heatmap help/AX must describe the snapshot date: \(text), zone \(snapshotID), host \(hostID)")
            }

            for period in [TokenPeriod.day, .month] {
                let usage = build(noon, rows: [], calendar: calendar, period: period)
                assert(usage.timeZoneIdentifier == snapshotID)
                assert(usage.trendGranularity == (period == .day ? .hour : .day))
                let view = TokensDetailView(usage: usage, destination: .day(midnight))
                let daily = view.checkedBucketLabel(midnight)
                assert(daily == view.checkedBucketLabel(midnight, includesTime: false))
                assert(daily == view.checkedBucketLabel(after)
                       && daily == view.checkedBucketLabel(noon)
                       && daily == view.checkedBucketLabel(late),
                       "Daily labels omit midnight/clock time and stay on the snapshot's date")
                assert(daily != view.checkedBucketLabel(before)
                       && daily != view.checkedBucketLabel(midnight.addingTimeInterval(86_400)),
                       "Daily labels change at the snapshot's day boundary, not the host's")
                assert(usage.heatmap.last?.day == midnight)
                assert(daily == view.checkedBucketLabel(usage.heatmap.last!.day),
                       "Activity uses the actual snapshot day bucket")

                if usage.trendGranularity == .day {
                    let point = usage.trend.last!
                    assert(point.start == midnight)
                    assert(view.checkedBucketLabel(point.start) == daily,
                           "Daily trend labels have the same date-only contract as activity")
                } else {
                    // Parse rendered hourly text in the declared snapshot zone
                    // and compare to real bucket instants: no expected formatter
                    // implementation or hard-coded locale-specific strings.
                    let parser = DateFormatter()
                    parser.calendar = Calendar.current
                    parser.timeZone = calendar.timeZone
                    parser.dateStyle = .medium
                    parser.timeStyle = .short
                    var labels: Set<String> = []
                    for point in usage.trend {
                        let label = view.checkedBucketLabel(point.start, includesTime: true)
                        assert(label != daily, "Hourly labels must include a clock time")
                        guard let parsed = parser.date(from: label) else {
                            fatalError("Hourly label did not include a parseable date and time: \(label)")
                        }
                        assert(parsed == point.start,
                               "Hourly text must represent the snapshot hour, including half-hour zone offsets")
                        labels.insert(label)
                    }
                    assert(labels.count == usage.trend.count,
                           "Adjacent hourly buckets must not collapse to a daily label")
                }
            }
        }
    }

    static func chartMidpoints() {
        let originalZone = NSTimeZone.default
        defer { NSTimeZone.default = originalZone }
        let iso = ISO8601DateFormatter()
        func date(_ text: String) -> Date { iso.date(from: text)! }
        // Explicit instants give an independent oracle: notably a 23-hour
        // spring day, a 25-hour fall day, and both occurrences of local 01:00.
        let cases: [(zone: String, period: TokenPeriod, start: String, end: String, midpoint: String)] = [
            ("Etc/UTC", .day,
             "2026-01-02T10:00:00Z", "2026-01-02T11:00:00Z", "2026-01-02T10:30:00Z"),
            ("Asia/Kolkata", .day,
             "2026-01-01T18:30:00Z", "2026-01-01T19:30:00Z", "2026-01-01T19:00:00Z"),
            ("Pacific/Kiritimati", .month,
             "2026-01-01T10:00:00Z", "2026-01-02T10:00:00Z", "2026-01-01T22:00:00Z"),
            ("America/Los_Angeles", .month,
             "2026-03-08T08:00:00Z", "2026-03-09T07:00:00Z", "2026-03-08T19:30:00Z"),
            ("America/Los_Angeles", .month,
             "2026-11-01T07:00:00Z", "2026-11-02T08:00:00Z", "2026-11-01T19:30:00Z"),
            ("America/Los_Angeles", .day,
             "2026-11-01T08:00:00Z", "2026-11-01T09:00:00Z", "2026-11-01T08:30:00Z"),
            ("America/Los_Angeles", .day,
             "2026-11-01T09:00:00Z", "2026-11-01T10:00:00Z", "2026-11-01T09:30:00Z")
        ]
        for hostID in ["Etc/UTC", "America/Los_Angeles"] {
            NSTimeZone.default = TimeZone(identifier: hostID)!
            for item in cases {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(identifier: item.zone)!
                let start = date(item.start)
                let end = date(item.end)
                let expected = date(item.midpoint)
                let usage = build(end.addingTimeInterval(-1), rows: [], calendar: calendar, period: item.period)
                assert(usage.trend.contains { $0.start == start },
                       "The fixture must exercise an actual snapshot bucket: \(item)")
                assert(usage.trendGranularity == (item.period == .day ? .hour : .day))
                for sample in [start, start.addingTimeInterval(60), end.addingTimeInterval(-1)] {
                    let midpoint = checkedTrendMidpoint(sample, usage: usage)
                    assert(midpoint == expected,
                           "Chart bucket midpoint must use the snapshot's unit/zone: \(item), host \(hostID)")
                    assert(midpoint > start && midpoint < end)
                }
            }
        }
    }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private static func row(
        _ date: Date, session: String, provider: String = "A", counts: TokenCounts
    ) -> StoredRecordUsage {
        StoredRecordUsage(quarter: QuarterBucket.of(date), sessionKey: session,
                          provider: provider, model: "gpt-5", counts: counts, latestAt: date)
    }

    private static func build(
        _ now: Date, rows: [StoredRecordUsage], toolCalls: Int64 = 0, title: String = "Synthetic",
        calendar: Calendar = utc, period: TokenPeriod = .day
    ) -> TokenUsageSnapshot {
        TokenUsageBuilder(calendar: calendar, now: now, period: period).build(
            rows: rows,
            tools: toolCalls > 0 ? [(QuarterBucket.of(now), "read", toolCalls)] : [],
            quotas: [], earliestQuarter: rows.map(\.quarter).min(), hasAnyData: !rows.isEmpty,
            lane: TokenLaneStatus(), retentionDays: 180, title: { _ in (title, .savedName) }
        )
    }
}
