import Foundation
import XCTest

final class PresentationHelpersTests: XCTestCase {
    func testActualAppPresentationHelpersWithSyntheticValues() throws {
        try runPresentationChecks(groups: [
            "counts", "freshness", "coverage-scope", "coverage-warnings",
            "history-states", "history-partial-overflow", "tokens-format", "tokens-preferences"
        ])
    }

    func testCopilotBillingPresentationAndHeaderStatus() throws {
        try runPresentationChecks(groups: ["tokens-billing", "tokens-billing-cost-contract"])
    }

    func testTokenDetailTargetsAndSnapshotContracts() throws {
        try runPresentationChecks(groups: [
            "tokens-detail-targets", "tokens-detail-snapshots", "tokens-detail-session-bound"
        ])
    }

    func testTokenDetailBucketLabelsUseSnapshotZoneAndGranularity() throws {
        try runPresentationChecks(groups: ["tokens-detail-date-labels"])
    }

    func testTrendBucketMidpointsUseSnapshotCalendar() throws {
        try runPresentationChecks(groups: ["tokens-detail-chart-midpoints"])
    }

    private func runPresentationChecks(groups: [String]) throws {
        let home = try SyntheticHome(createRoots: false)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        // Compile the actual pure HeaderTokenSummary declaration, not a copied
        // test implementation. Exclude AppModel's app startup/SwiftUI code.
        let appSource = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/AppModel.swift"
        ))
        let declaration = try XCTUnwrap(appSource.range(of: "struct HeaderTokenSummary: Equatable {"))
        let headerSource = home.path("HeaderTokenSummary.swift")
        try ("import Foundation\nimport CAMCore\n" + appSource[declaration.lowerBound...])
            .write(to: headerSource, atomically: true, encoding: .utf8)
        // Compile the complete production detail view. A same-file extension
        // exposes its private pure formatter without copying its implementation
        // or rendering a view/starting AppModel.
        let detailSource = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/TokensDetailView.swift"
        ))
        let detailProbeSource = home.path("TokensDetailView.swift")
        try (detailSource + """

        extension TokensDetailView {
            func checkedBucketLabel(_ date: Date, includesTime: Bool = false) -> String {
                bucketLabel(date, includesTime: includesTime)
            }
        }

        """).write(to: detailProbeSource, atomically: true, encoding: .utf8)
        // Compile the complete production chart view too. The same-file probe
        // calls its private pure midpoint helper; it does not copy the chart's
        // selection algorithm or pretend to exercise SwiftUI gestures/@State.
        let subviewsSource = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/TokensSubviews.swift"
        ))
        let subviewsProbeSource = home.path("TokensSubviews.swift")
        try (subviewsSource + """

        extension TrendCard {
            fileprivate func checkedMidpoint(_ date: Date) -> Date {
                midpoint(date)
            }
        }

        extension TokenDetailChecks {
            static func checkedTrendMidpoint(_ date: Date, usage: TokenUsageSnapshot) -> Date {
                TrendCard(usage: usage).checkedMidpoint(date)
            }
        }

        """).write(to: subviewsProbeSource, atomically: true, encoding: .utf8)
        // Shared view dependencies live in the AppModel-dependent tab file.
        // Compile their actual declarations, not replacement UI stubs.
        let tabSource = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/TokensTabView.swift"
        ))
        let sharedViewsStart = try XCTUnwrap(tabSource.range(of: "struct TokenTotalHeader: View {"))
        let sharedViewsSource = home.path("TokenSharedViews.swift")
        try ("import CAMCore\nimport SwiftUI\n" + tabSource[sharedViewsStart.lowerBound...])
            .write(to: sharedViewsSource, atomically: true, encoding: .utf8)
        // Use the active test build, not a hard-coded architecture or a second
        // copy of the core. CAMCore is built with testability by swift test.
        let build = Bundle(for: PresentationHelpersTests.self).bundleURL.deletingLastPathComponent()
        let objects = try FileManager.default.contentsOfDirectory(
            at: build.appendingPathComponent("CAMCore.build"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "o" }.sorted { $0.path < $1.path }
        XCTAssertFalse(objects.isEmpty, "The active CAMCore build must supply the harness objects")
        guard !objects.isEmpty else { return }
        let binary = home.path("presentation-helpers-checks")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        var arguments: [String] = [
            "swiftc", "-Onone", "-I", build.appendingPathComponent("Modules").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Format.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/TokenFormat.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Theme.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PanelTabs.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PresentationPreferences.swift").path,
            headerSource.path,
            detailProbeSource.path,
            subviewsProbeSource.path,
            sharedViewsSource.path,
            package.appendingPathComponent("Tests/AppSourceHarness/TokenPresentationChecks.swift").path,
            package.appendingPathComponent("Tests/AppSourceHarness/TokenDetailChecks.swift").path,
            package.appendingPathComponent("Tests/AppSourceHarness/PresentationHelpersChecks.swift").path
        ]
        arguments.append(contentsOf: objects.map(\.path))
        arguments.append(contentsOf: ["-lsqlite3", "-o", binary.path])
        compiler.arguments = arguments
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, "Actual app presentation helpers must compile")
        guard compiler.terminationStatus == 0 else { return }
        for group in groups {
            let checks = Process()
            checks.executableURL = binary
            checks.arguments = [group]
            try checks.run()
            checks.waitUntilExit()
            XCTAssertEqual(checks.terminationStatus, 0,
                           "Presentation checks failed: \(group); see assertion output")
        }
    }
}
