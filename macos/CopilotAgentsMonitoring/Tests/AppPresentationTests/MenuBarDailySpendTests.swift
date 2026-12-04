import AppKit
import Combine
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

    func testLanguageSubscriptionReformatsExistingStatusItemContentWithoutChangingUSDValue() {
        let language = InterfaceLanguage.shared
        let original = language.language
        defer { language.apply(original) }
        language.apply(.english)
        let activity = [row("synthetic", billedNanoAiu: 456_000_000_000)]
        let english = present(activity)
        XCTAssertEqual(english.lines, ["1.2M", "$4.56"])
        var updates: [TokenFormat.MenuBarUsage] = []
        let subscription = language.$language.dropFirst().sink { _ in
            // Read while the notification is delivered, as a surface may do.
            updates.append(self.present(activity))
        }
        defer { subscription.cancel() }

        language.apply(.simplifiedChinese)
        language.apply(.simplifiedChinese)
        XCTAssertEqual(updates.count, 1, "Selecting the current language must not republish")
        XCTAssertEqual(updates.first?.lines, ["1.2M", "US$4.56"])
        XCTAssertTrue(updates.first?.help.contains("每日用量（本地日）") == true)
        XCTAssertTrue(updates.first?.help.contains("1,200,000 Token（输入 800,000，输出 400,000）") == true)
        XCTAssertTrue(updates.first?.accessibility.contains("US$4.56") == true)
        XCTAssertEqual(TokenFormat.dollars(0.001), "<US$0.01")
        XCTAssertEqual(TokenFormat.dollars(1_234.56), "US$1,234.56")

        language.apply(.english)
        XCTAssertEqual(updates.count, 2)
        XCTAssertEqual(updates.last, english, "Returning to English restores the whole status-item presentation")
    }

    func testRepresentativeAppOwnedCopyOnEachPageHasChineseAndEnglishPresentation() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = package.appendingPathComponent("Sources/CopilotAgentsMonitoring")
        // Fixed controls, headings, accessibility copy and empty states
        // actually used by these views. Do not inventory data, model/provider
        // names, platform chrome or arbitrary strings used only by tests.
        let inventory: [(file: String, copy: [(english: String, chinese: String)])] = [
            ("Views/PanelView.swift", [("Pin popup", "固定弹窗")]),
            ("Views/CoverageAndSettingsViews.swift", [("Settings", "设置"), ("General", "通用"), ("Language", "语言")]),
            ("Views/VersionUpdatesSection.swift", [("Version & Updates", "版本与更新"), ("Check for Updates", "检查更新")]),
            ("Views/SessionViews.swift", [("Mark as read", "标记为已读"), ("Top-level session", "顶层会话")]),
            ("Views/UsageViews.swift", [("Today · diagnostic sources", "今日 · 诊断来源")]),
            ("Views/AccountingViews.swift", [("No usage records retained yet.", "尚未保留任何用量记录。")]),
            ("Views/TokensTabView.swift", [("Models", "模型"), ("Tokens views", "Token 视图")]),
            ("Views/TokensSubviews.swift", [
                ("Live observer preview", "观察器实时预览"),
                ("Context window (latest report)", "上下文窗口（最新报告）"),
                ("No model calls counted since the observer connected.", "自观察器连接以来未计入任何模型调用。"),
                ("Some observed calls could not be counted.", "部分观察到的调用无法计入。"),
                ("No current usage preview: the latest report is no longer fresh.", "当前没有用量预览：最新报告已过期。"),
            ]),
            ("Views/TokensDetailView.swift", [("Token breakdown", "Token 细分"), ("Coverage & source", "覆盖范围与来源")]),
            ("Pets/PetViews.swift", [("Pets", "宠物"), ("Show origin badges on the pets", "在宠物上显示来源标记")]),
            ("Pets/PetController.swift", [("Check", "检查")]),
            ("Pets/PetActivityLogView.swift", [("Activity history", "活动历史"), ("Export Pet Activity History", "导出宠物活动历史")]),
        ]
        let original = Localization.language
        defer { Localization.language = original }
        for entry in inventory {
            let source = try String(contentsOf: sources.appendingPathComponent(entry.file), encoding: .utf8)
            for (english, chinese) in entry.copy {
                let context = "\(entry.file): \(english)"
                XCTAssertTrue(source.contains("L(\(String(reflecting: english)))"),
                              "Expected a production localization call in \(context)")
                Localization.language = .english
                XCTAssertEqual(L(english), english, context)
                Localization.language = .simplifiedChinese
                XCTAssertEqual(L(english), chinese, context)
            }
        }
        let preview = try String(contentsOf: sources.appendingPathComponent("Views/TokensSubviews.swift"), encoding: .utf8)
        let counted = "Since observer connected {0} · {1} counted"
        XCTAssertTrue(preview.contains("L(\(String(reflecting: counted)),"))
        XCTAssertFalse(preview.contains("Since observer connected {0} · {1} observed"))
        XCTAssertFalse(preview.contains("No observer is connected right now."),
                       "an expired usage report says nothing about the observer connection")
        Localization.language = .english
        XCTAssertEqual(L(counted, "a moment ago", "0 calls"), "Since observer connected a moment ago · 0 calls counted")
        Localization.language = .simplifiedChinese
        XCTAssertEqual(L(counted, "刚刚", "0 次"), "自观察器连接（刚刚）以来 · 已计入 0 次")
    }

    @MainActor
    func testLiveUsageCardIncludesDroppedOnlyWarningRowsAndUsesEachSnapshotsDeadline() throws {
        let connected = now.addingTimeInterval(-25)
        func session(_ key: String, dropped: Bool, reportAge: TimeInterval = 20) -> SessionSnapshot {
            SessionSnapshot(
                key: key, firstEventAt: now, lastEventAt: now, records: 1,
                latestSelectedModel: nil, models: [], shutdownRecords: 0, lastShutdownAt: nil,
                invocations: [], perCallUsage: [], summaryUsage: [],
                subagentSelfReportedTotal: TokenStat(), readState: .caughtUp,
                observer: SessionObserverOverlay(
                    heartbeatAt: now, marks: PetSessionActivityMarks(),
                    usage: NativeUsagePreview(since: connected, calls: 0, dropped: dropped),
                    usageHeartbeatAt: now.addingTimeInterval(-reportAge)
                )
            )
        }
        let dropped = session("synthetic-dropped-only", dropped: true)
        let empty = session("synthetic-without-reports", dropped: false)
        XCTAssertFalse(LiveObserverPreviewCard.hasPreview([empty]))
        XCTAssertTrue(LiveObserverPreviewCard.hasPreview([dropped]))
        let rows = LiveObserverPreviewCard.rows([empty, dropped], now: now)
        XCTAssertEqual(rows.map(\.session.key), [dropped.key])
        XCTAssertEqual(rows.first?.usage.dropped, true, "the only row must carry the warning condition")
        XCTAssertEqual(rows.first?.usage.calls, 0)
        XCTAssertNil(rows.first?.usage.input)

        func entries(_ sessions: [SessionSnapshot]) -> [Date] {
            Array(ObserverDeadlineSchedule(
                period: 5, deadlines: sessions.compactMap { $0.observer?.usageValidUntil }
            ).entries(from: now, mode: .normal).prefix(5))
        }
        let deadline = now.addingTimeInterval(10)
        let first = entries([dropped])
        let redraw = try XCTUnwrap(first.first(where: { $0 > deadline }))
        XCTAssertEqual(redraw, deadline.addingTimeInterval(0.05))
        XCTAssertEqual(LiveObserverPreviewCard.rows([dropped], now: deadline).count, 1)
        XCTAssertEqual(dropped.observer?.isCurrent(now: redraw), true)
        XCTAssertTrue(LiveObserverPreviewCard.rows([dropped], now: redraw).isEmpty,
                      "a live activity heartbeat must not keep an expired usage row visible")

        let updated = session(dropped.key, dropped: true, reportAge: 17)
        let replacementTick = now.addingTimeInterval(13).addingTimeInterval(0.05)
        let replacement = entries([updated])
        XCTAssertEqual(replacement, [now, now.addingTimeInterval(5), deadline,
                                     replacementTick, now.addingTimeInterval(15)])
        XCTAssertEqual(LiveObserverPreviewCard.rows([updated], now: redraw).count, 1,
                       "a replacement snapshot keeps the row past the old deadline")
        XCTAssertTrue(LiveObserverPreviewCard.rows([updated], now: replacementTick).isEmpty)
    }

    func testObserverDeadlineScheduleOrdersExtraTicksAndSkipsPastAndDuplicateEntries() {
        let atFive = now.addingTimeInterval(5)
        let atSix = now.addingTimeInterval(6)
        let earlyDeadline = now.addingTimeInterval(1.2)
        let schedule = ObserverDeadlineSchedule(period: 5, deadlines: [
            atSix.addingTimeInterval(-0.05), now.addingTimeInterval(-2), earlyDeadline,
            atFive.addingTimeInterval(-0.05), earlyDeadline,
        ])
        XCTAssertEqual(Array(schedule.entries(from: now, mode: .normal).prefix(5)), [
            now, earlyDeadline.addingTimeInterval(0.05), atFive, atSix, now.addingTimeInterval(10),
        ], "past ticks disappear, deadlines interleave with the periodic cadence, and equal ticks occur once")
        let resumed = now.addingTimeInterval(5.5)
        XCTAssertEqual(Array(schedule.entries(from: resumed, mode: .lowFrequency).prefix(3)), [
            resumed, atSix, resumed.addingTimeInterval(5),
        ], "starting later must not replay old deadline ticks")
    }

    func testDisplayCalendarLocalizesMonthNamesWithoutChangingWeekOrDaySemantics() throws {
        let original = Localization.language
        defer { Localization.language = original }
        var input = Calendar(identifier: .gregorian)
        input.locale = Locale(identifier: "en-GB")
        input.timeZone = TimeZone(secondsFromGMT: -8 * 3_600)!
        let date = try XCTUnwrap(input.date(from: DateComponents(year: 2026, month: 6, day: 3, hour: 21)))

        Localization.language = .english
        XCTAssertEqual(Localization.displayCalendar(input), input)
        XCTAssertEqual(TokenFormat.shortDate(date, calendar: input), "Jun 3, 2026")

        Localization.language = .simplifiedChinese
        let display = Localization.displayCalendar(input)
        XCTAssertEqual(display.shortMonthSymbols[5], "6月")
        XCTAssertEqual(display.timeZone, input.timeZone)
        XCTAssertEqual(display.startOfDay(for: date), input.startOfDay(for: date))
        XCTAssertEqual(display.firstWeekday, input.firstWeekday, "Display locale must not move the start of the week")
        XCTAssertEqual(display.minimumDaysInFirstWeek, input.minimumDaysInFirstWeek,
                       "Display locale must not change week numbering")
        XCTAssertEqual(TokenFormat.shortDate(date, calendar: input), "2026年6月3日")
    }

    func testLocalizedUsageAndSessionTemplatesKeepRawModelAndUserTitleVerbatim() {
        let original = Localization.language
        defer { Localization.language = original }
        let model = TokenFormat.modelName("synthetic-model:{1}")
        let userTitle = "General · /synthetic/{1}/{=1}/{#1}/宠物"

        Localization.language = .english
        XCTAssertEqual(L("{0}: {1} tokens, {2}", model, "1,234", "25%"), "\(model): 1,234 tokens, 25%")
        XCTAssertEqual(L("{0}, name from {1}", userTitle, "session ID"), "\(userTitle), name from session ID")

        Localization.language = .simplifiedChinese
        XCTAssertEqual(L("General"), "通用")
        XCTAssertEqual(L("Unmapped synthetic UI copy"), "Unmapped synthetic UI copy")
        XCTAssertEqual(L("{0}: {1} tokens, {2}", model, "1,234", "25%"), "\(model)：1,234 Token，25%")
        XCTAssertEqual(L("{0}, name from {1}", userTitle, "会话 ID"), "\(userTitle)，名称来源 会话 ID")
        let rawName = "General"
        XCTAssertEqual(LD("Bundle \(rawName) (build 42)"), "捆绑包 \(rawName)（构建 42）",
                       "Reverse-matched display copy must not translate a captured raw value that is also a UI key")
        let placeholderName = "\(rawName){1}{=1}{#1}"
        XCTAssertEqual(LD("Bundle \(placeholderName) (build 42)"), "捆绑包 \(placeholderName)（构建 42）",
                       "Reverse-matched data must not be interpreted as more placeholders")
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
