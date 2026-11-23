import AppKit
import Foundation
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

final class MenuBarDailySpendTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    func testMenuBarPreferenceRoundTripsWithoutChangingIconOnlyAndRejectsMalformedValues() throws {
        let suite = "MenuBarDailySpendTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(PresentationPreferences.loadMenuBarDisplay(defaults: defaults), .sessionCount)
        XCTAssertNil(defaults.persistentDomain(forName: suite), "Loading the default should not write it")
        for value in ["future-choice", "", true, 1, ["today-usage"]] as [Any] {
            defaults.set(value, forKey: PresentationPreferences.menuBarDisplayKey)
            let before = defaults.persistentDomain(forName: suite)
            XCTAssertEqual(PresentationPreferences.loadMenuBarDisplay(defaults: defaults), .sessionCount, "\(value)")
            XCTAssertEqual(defaults.persistentDomain(forName: suite) as NSDictionary?, before as NSDictionary?)
        }

        PresentationPreferences.saveIconOnly(true, defaults: defaults)
        PresentationPreferences.saveMenuBarDisplay(.todayUsage, defaults: defaults)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(PresentationPreferences.loadMenuBarDisplay(defaults: reopened), .todayUsage)
        XCTAssertEqual(reopened.object(forKey: "menuBarDisplay.v1") as? String, "today-usage")
        XCTAssertTrue(PresentationPreferences.loadIconOnly(defaults: reopened))
        PresentationPreferences.saveMenuBarDisplay(.sessionCount, defaults: reopened)
        XCTAssertEqual(PresentationPreferences.loadMenuBarDisplay(defaults: defaults), .sessionCount)
        XCTAssertEqual(defaults.object(forKey: "menuBarDisplay.v1") as? String, "session-count")
        XCTAssertTrue(PresentationPreferences.loadIconOnly(defaults: defaults))
    }

    func testBilledEstimatedMixedAndUnpricedAmountsKeepDistinctTitleHelpAndAccessibility() {
        let billed = row("billed", billedNanoAiu: 456_000_000_000)
        let estimated = row("estimate")
        let unpriced = row("unpriced", model: "synthetic-unpriced")

        // All rows have 800,000 input and 400,000 output; cache and reasoning
        // are subsets, not another 600,000 tokens. The fixture list price for
        // each unbilled priced call is $1.00 + $0.20 + $0.30 + $1.60.
        let cases: [([StoredRecordUsage], [String], [String])] = [
            ([billed], ["1.2M", "$4.56"],
             ["1,200,000 tokens (input 800,000, output 400,000)", "1 call", "$4.56 (Copilot billed)"]),
            ([estimated], ["1.2M", "$3.10 est."],
             ["Estimated cost $3.10 est.", "estimated from API list prices"]),
            ([billed, estimated, unpriced], ["3.6M", "$7.66* est."],
             ["$4.56 · 456 AI credits billed by Copilot for 1 of 3 calls",
              "$3.10 estimated from API list prices", "are not included"]),
            ([unpriced], ["1.2M", "—"],
             ["Cost unavailable", "without a usable list price"])
        ]
        for (rows, lines, details) in cases {
            let label = present(rows)
            let title = lines.joined(separator: " · ")
            XCTAssertEqual(label.lines, lines, "Tokens must be above correctly qualified cost")
            XCTAssertEqual(label.title, title)
            XCTAssertTrue(label.help.contains("Daily usage (local day)"), label.help)
            XCTAssertFalse(label.help.contains("Today's tokens"), label.help)
            for detail in details {
                XCTAssertTrue(label.help.contains(detail), "\(title): \(label.help)")
                XCTAssertTrue(label.accessibility.contains(detail), "\(title): \(label.accessibility)")
            }
            XCTAssertTrue(label.help.contains("Usage records · updated"), label.help)
            XCTAssertTrue(label.accessibility.contains(title), label.accessibility)
        }
    }

    func testSparseTokenFieldsUseHeaderCountAndPartialEstimateWithBillingDetail() {
        let label = present([row("missing-output", output: nil)], updatingBilling: true)
        XCTAssertEqual(label.lines, ["800K", "$1.50* est."])
        XCTAssertEqual(label.title, "800K · $1.50* est.")
        for detail in ["800,000 tokens (input 800,000, output 0)", "Estimated cost $1.50 partial est.",
                       "Some estimated calls lacked token fields", "Updating billing from session history"] {
            XCTAssertTrue(label.help.contains(detail), label.help)
            XCTAssertTrue(label.accessibility.contains(detail), label.accessibility)
        }
    }

    func testOnlyResolvedFrameStacksEvenWhenEmpty() {
        let empty = present([])
        XCTAssertEqual(empty.lines, ["0", "—"])
        XCTAssertEqual(empty.title, "0 · —")
        for (unavailable, title, state) in [(false, "…", "Loading…"), (true, "—", "Unavailable")] {
            let label = TokenFormat.menuBarToday(nil, unavailable: unavailable, calendar: calendar)
            XCTAssertEqual(label.title, title)
            XCTAssertNil(label.lines)
            XCTAssertTrue(label.help.contains("Daily usage (local day)\n\(state)"), label.help)
            XCTAssertTrue(label.accessibility.contains("daily usage (local day): \(state)"), label.accessibility)
        }
    }

    func testStackedLabelFitsTypicalStatusBarAndProducesTemplateImage() throws {
        let lines = ["76M", "$1,234.56* est."]
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        icon.isTemplate = true
        let font = MenuBarStackedLabel.font
        let lineHeight = font.ascender - font.descender
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        for height in [24, 28] as [CGFloat] {
            let layout = MenuBarStackedLabel.layout(lines: lines, iconSize: icon.size, height: height)
            XCTAssertEqual(layout.size.height, height)
            let (top, bottom) = (try XCTUnwrap(layout.lineOrigins.first), try XCTUnwrap(layout.lineOrigins.last))
            XCTAssertEqual(layout.lineOrigins.count, 2)
            XCTAssertGreaterThanOrEqual(top.y, bottom.y + lineHeight, "Token and cost lines must not overlap")
            XCTAssertGreaterThanOrEqual(bottom.y, 0)
            XCTAssertLessThanOrEqual(top.y + lineHeight, height)
            XCTAssertEqual(top.x, bottom.x)
            XCTAssertGreaterThan(top.x, layout.iconRect.maxX)
            XCTAssertGreaterThanOrEqual(layout.iconRect.minY, 0)
            XCTAssertLessThanOrEqual(layout.iconRect.maxY, height)
            for (line, origin) in zip(lines, layout.lineOrigins) {
                let width = (line as NSString).size(withAttributes: attributes).width
                XCTAssertGreaterThanOrEqual(layout.size.width, origin.x + width, "Clipped text: \(line)")
            }
            let shortCost = MenuBarStackedLabel.layout(lines: ["76M", "—"], iconSize: icon.size, height: height)
            XCTAssertGreaterThan(layout.size.width, shortCost.size.width)
            let image = MenuBarStackedLabel.image(icon: icon, lines: lines, height: height)
            XCTAssertEqual(image.size, layout.size)
            XCTAssertTrue(image.isTemplate, "AppKit must be able to tint the composite image")
        }
    }

    private func row(
        _ key: String, model: String = "gpt-5", output: Int64? = 400_000, billedNanoAiu: Int64? = nil
    ) -> StoredRecordUsage {
        var counts = TokenCounts()
        counts.calls = 1
        counts.input.add(800_000)
        counts.output.add(output)
        counts.cacheRead.add(200_000)
        counts.cacheWrite.add(100_000)
        counts.reasoning.add(output.map { _ in 300_000 })
        if let billedNanoAiu {
            counts.addBilled(nanoAiu: billedNanoAiu, tokens: counts.displayedTokens)
        }
        return StoredRecordUsage(
            quarter: QuarterBucket.of(now), sessionKey: key, provider: "OpenAI",
            model: model, counts: counts, latestAt: now
        )
    }

    private func present(_ rows: [StoredRecordUsage], updatingBilling: Bool = false) -> TokenFormat.MenuBarUsage {
        let entry = ModelPricingSnapshot.Entry(
            price: ModelPrice(input: 2, output: 4, cacheRead: 1, cacheWrite: 3), metadataUpdated: nil
        )
        let pricing = ModelPricingSnapshot(
            revision: 1, source: .modelsDev, fetchedAt: now, coverage: nil, entries: ["openai/gpt-5": entry]
        )
        var lane = TokenLaneStatus()
        lane.state = .caughtUp
        if updatingBilling { lane.billingBackfillFiles = 1 }
        let frame = TokenUsageBuilder.accountingFrame(
            periods: [.day, .month], selected: nil, calendar: calendar, now: now, pricing: pricing,
            rows: rows, tools: [], quotas: [], earliestQuarter: rows.first?.quarter, hasAnyData: !rows.isEmpty,
            lane: lane, retentionDays: 180, title: { _ in nil }
        )
        return TokenFormat.menuBarToday(
            HeaderTokenSummary(frame.today, period: .day), unavailable: false, calendar: calendar
        )
    }
}
