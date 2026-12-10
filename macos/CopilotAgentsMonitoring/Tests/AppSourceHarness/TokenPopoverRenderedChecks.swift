
import AppKit
@testable import CAMCore

// Same-file test access only: leave every production body/attachment intact.
extension ActivityHeatmapCard {
    fileprivate init(probeUsage: TokenUsageSnapshot, day: Date) {
        self.usage = probeUsage
        self._selectedDay = State(initialValue: day)
    }
}

extension TrendCard {
    fileprivate init(probeUsage: TokenUsageSnapshot, start: Date) {
        self.usage = probeUsage
        self._selectedStart = State(initialValue: start)
    }
}

@MainActor
private final class TokenPopoverProbeState: ObservableObject {
    @Published var presented = false
}

private enum TokenProbeAttachment {
    case direct, dailyCard, trendCard, missingDay
}

private struct TokenPopoverProbeHost: View {
    @ObservedObject var state: TokenPopoverProbeState
    let content: AnyView
    let attachment: TokenProbeAttachment
    let usage: TokenUsageSnapshot

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        switch attachment {
                        case .direct:
                            Color.clear.frame(width: 11.5, height: 11.5)
                                .popover(isPresented: $state.presented, arrowEdge: .top) { content }
                        case .dailyCard:
                            if state.presented, let day = usage.heatmap.last?.day {
                                ActivityHeatmapCard(probeUsage: usage, day: day)
                            } else {
                                ActivityHeatmapCard(usage: usage)
                            }
                        case .trendCard:
                            if state.presented, let start = usage.trend.last?.start {
                                TrendCard(probeUsage: usage, start: start)
                            } else {
                                TrendCard(usage: usage)
                            }
                        case .missingDay:
                            Color.clear.frame(width: 11.5, height: 11.5)
                                .popover(isPresented: $state.presented, arrowEdge: .top) {
                                    // Diagnostic for the same conditional root
                                    // type as production's disappearing-day case.
                                    if let point = usage.heatmap.first(where: { $0.day == .distantPast }) {
                                        TokenBucketPopover(label: "Missing", tokens: point.tokens)
                                    } else {
                                        Text(L("Day no longer available")).padding()
                                    }
                                }
                        }
                    }
                    .padding(14)
                }
                .opacity(1)
                .disabled(false)
                .allowsHitTesting(true)
                .accessibilityHidden(false)
            }
        }
        // Actual outer-panel dimensions, not numeric popover-content sizing.
        .frame(width: 468, height: 660)
        .background(Theme.background)
        .foregroundStyle(Theme.textPrimary)
        .environment(\.colorScheme, .dark)
        .environment(\.locale, Locale.autoupdatingCurrent)
    }
}

@main
private enum TokenPopoverRenderedChecks {
    private struct Measurement {
        let window: CGSize
        let ideal: CGSize
        let natural: CGSize
        let screenWidth: CGFloat
        var excessHeight: CGFloat { window.height - ideal.height }
        var excessWidth: CGFloat { window.width - min(natural.width, screenWidth) }
    }

    @MainActor
    static func main() throws {
        _ = NSApplication.shared
        InterfaceLanguage.shared.apply(.english)
        print("TOKEN_PROBE_VARIANT \(CommandLine.arguments.dropFirst().joined(separator: " "))")
        print("TOKEN_PROBE_OS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        let usage = fixture()
        let day = usage.heatmap.last!
        let point = usage.trend.last!
        let trend = AnyView(TokenBucketPopover(
            label: tokenBucketLabel(point.start, timeZoneIdentifier: usage.timeZoneIdentifier, includesTime: true),
            tokens: point.tokens
        ))
        let daily = AnyView(TokenBucketPopover(
            label: tokenBucketLabel(day.day, timeZoneIdentifier: usage.timeZoneIdentifier),
            tokens: day.tokens, calls: day.calls, cost: day.cost, updatingBilling: true
        ))
        let longDaily = AnyView(TokenBucketPopover(
            label: String(repeating: "A long localized daily activity description ", count: 40),
            tokens: day.tokens, calls: day.calls, cost: day.cost, updatingBilling: true
        ))
        let cases: [(String, TokenProbeAttachment, AnyView)] = [
            ("direct-trend", .direct, trend),
            ("direct-daily", .direct, daily),
            ("production-daily-if-let", .dailyCard, daily),
            ("production-chart-positioned-1pt", .trendCard, trend),
            ("daily-missing-fallback", .missingDay, AnyView(Text(L("Day no longer available")).padding())),
            ("daily-screen-constrained", .direct, longDaily),
        ]
        var results: [String: Measurement] = [:]
        var failures: [String] = []
        var failedCases = Set<String>()
        for (name, attachment, content) in cases {
            do {
                let result = try present(name, content: content, attachment: attachment, usage: usage)
                results[name] = result
                if result.excessHeight > 40 || result.excessHeight < -1 {
                    failedCases.insert(name)
                    failures.append("\(name): window \(result.window), required layout \(result.ideal), excess height \(result.excessHeight)")
                }
                if abs(result.excessWidth) > 40 {
                    failedCases.insert(name)
                    failures.append("\(name): width does not follow text/screen; window \(result.window), natural \(result.natural)")
                }
            } catch {
                failedCases.insert(name)
                failures.append("\(name): \(error)")
            }
        }
        if let daily = results["direct-daily"], let trend = results["direct-trend"],
           daily.window.width <= trend.window.width {
            failures.append("Ordinary daily text must naturally make the popover wider than the short trend")
        }
        if let long = results["daily-screen-constrained"], let daily = results["direct-daily"],
           long.natural.width <= long.screenWidth || long.ideal.height <= daily.ideal.height {
            failures.append("Screen-constrained text must wrap vertically without a numeric fixed popover width")
        }
        for failure in failures { fputs("TOKEN_POPOVER_FAILURE \(failure)\n", stderr) }
        print("TOKEN_PROBE_CASES passed=\(cases.count - failedCases.count) failed=\(failedCases.count) assertionFailures=\(failures.count)")
        let summary: [String: Any] = [
            "passed": cases.count - failedCases.count,
            "failed": failedCases.count,
            "measurements": results.mapValues { value -> [String: Any] in
                ["width": value.window.width, "height": value.window.height,
                 "idealHeight": value.ideal.height, "naturalWidth": value.natural.width,
                 "screenWidth": value.screenWidth]
            },
        ]
        let data = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
        print("TOKEN_PROBE_SUMMARY " + String(decoding: data, as: UTF8.self))
        if !failures.isEmpty { exit(1) }
    }

    @MainActor
    private static func present(
        _ name: String, content: AnyView, attachment: TokenProbeAttachment, usage: TokenUsageSnapshot
    ) throws -> Measurement {
        let state = TokenPopoverProbeState()
        let controller = NSHostingController(rootView: TokenPopoverProbeHost(
            state: state, content: content, attachment: attachment, usage: usage
        ))
        let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        let window = NSWindow(contentRect: NSRect(x: 200, y: 300, width: 30, height: 30),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = anchor
        let outer = NSPopover()
        outer.animates = false
        outer.behavior = .applicationDefined
        outer.contentSize = NSSize(width: 468, height: 660)
        outer.contentViewController = controller
        defer {
            state.presented = false
            settle()
            outer.close()
            window.close()
        }
        // Own synthetic process only; no app activation or Watcher interaction.
        window.orderFront(nil)
        outer.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        settle()
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        state.presented = true
        settle()
        guard outer.isShown,
              let presented = NSApp.windows.first(where: {
                  !existing.contains(ObjectIdentifier($0)) && $0.isVisible
              }), let presentedView = presented.contentView else {
            throw NSError(domain: "TokenPopoverRenderedChecks", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Native child did not open: \(name)"])
        }
        let initial = presented.frame
        settle()
        let settled = presented.frame
        let sizingHost = NSHostingController(rootView:
            content.frame(width: presentedView.bounds.width).fixedSize(horizontal: false, vertical: true)
                .environment(\.colorScheme, .dark)
        )
        let ideal = sizingHost.sizeThatFits(in: NSSize(
            width: presentedView.bounds.width, height: CGFloat.greatestFiniteMagnitude
        ))
        let naturalHost = NSHostingController(rootView: content.fixedSize())
        let natural = naturalHost.sizeThatFits(in: NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude
        ))
        let screenWidth = presented.screen?.visibleFrame.width ?? 0
        let result = Measurement(window: settled.size, ideal: ideal, natural: natural, screenWidth: screenWidth)
        print("TOKEN_POPOVER \(name): initial=\(initial) settled=\(settled) contentBounds=\(presentedView.bounds.size) ideal=\(ideal) natural=\(natural) screenWidth=\(screenWidth) excessHeight=\(result.excessHeight) excessWidth=\(result.excessWidth)")
        state.presented = false
        settle()
        if presented.isVisible { presented.close() }
        return result
    }

    @MainActor
    private static func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
    }

    private static func fixture() -> TokenUsageSnapshot {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 23, minute: 30))!
        func row(_ key: String, model: String, billed: Bool = false) -> StoredRecordUsage {
            var counts = TokenCounts()
            counts.calls = 1
            counts.input.add(800_000)
            counts.output.add(400_000)
            if billed { counts.addBilled(nanoAiu: 456_000_000_000, tokens: counts.displayedTokens) }
            return StoredRecordUsage(quarter: QuarterBucket.of(now), sessionKey: key,
                                     provider: "OpenAI", model: model, counts: counts, latestAt: now)
        }
        let pricing = ModelPricingSnapshot(
            revision: 1, source: .modelsDev, fetchedAt: now, coverage: nil,
            entries: ["openai/gpt-5": .init(
                price: ModelPrice(input: 2, output: 4, cacheRead: 1, cacheWrite: 3), metadataUpdated: nil)]
        )
        var lane = TokenLaneStatus()
        lane.state = .caughtUp
        lane.billingBackfillFiles = 1
        return TokenUsageBuilder(calendar: calendar, now: now, period: .day, pricing: pricing).build(
            rows: [row("billed", model: "gpt-5", billed: true),
                   row("estimated", model: "gpt-5"), row("unpriced", model: "synthetic-unpriced")],
            tools: [], quotas: [], earliestQuarter: QuarterBucket.of(now), hasAnyData: true,
            lane: lane, retentionDays: 180, title: { _ in nil }
        )
    }
}
