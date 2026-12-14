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

    func testHeatmapCostTooltipPopoverAndAccessibilityCoverage() throws {
        try runPresentationChecks(groups: ["tokens-heatmap-cost"])
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/TokensSubviews.swift"
        ))
        let popoverStart = try XCTUnwrap(source.range(of: "private struct TokenBucketPopover: View {"))
        let popoverEnd = try XCTUnwrap(source.range(of: "/// Provenance and coverage footnote.", range: popoverStart.upperBound..<source.endIndex))
        let popover = source[popoverStart.lowerBound..<popoverEnd.lowerBound]
        XCTAssertTrue(popover.contains("TokenFormat.costDetails(cost, updatingBilling: updatingBilling)"),
                      "The day popover must render billed/estimated/unpriced coverage details")
        XCTAssertTrue(source.contains("cost: point.cost"),
                      "The popover receives the cost attached to that day")

        let cellStart = try XCTUnwrap(source.range(of: "    private func cellView("))
        let cell = source[cellStart.lowerBound..<popoverStart.lowerBound]
        XCTAssertTrue(cell.contains(".help(TokenFormat.heatCellAccessibility(cell, calendar: calendar"))
        XCTAssertTrue(cell.contains(".accessibilityLabel(TokenFormat.heatCellAccessibility(cell, calendar: calendar"),
                      "Tooltip and accessibility label must use the cost-aware day formatter")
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

    func testInvocationModelChipUsesReportedModelOrHonestFallbackForEveryLifecycleState() throws {
        let home = try SyntheticHome(createRoots: false)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/SessionViews.swift"
        ))
        XCTAssertEqual(
            source.components(separatedBy: "Chip(text: L(\"Fusion: Not recorded · Unverified\")").count - 1,
            2,
            "Both the parent session and invocation row label Fusion as unrecorded"
        )
        XCTAssertTrue(source.contains("Unverified: Workbench v3.0–v3.3 persistent run/task reports do not record actual Fusion participation; Auto, model name, and advisory pool/profile cannot establish it."),
                      "The Fusion label must explain that participation is not verified")
        XCTAssertTrue(source.contains("Observed from session.start or session.model_change selected-model records; this is not evidence of Fusion participation."),
                      "The parent model must remain explicitly observed, not inferred as Fusion-selected")
        XCTAssertTrue(source.contains("return L(\"Selected model (observed): {0}\", model)"))
        XCTAssertTrue(source.contains("return L(\"Self-reported model: {0}\", model)"))
        XCTAssertTrue(source.contains("return L(\"Self-reported model; not a Fusion-selected model.\")"))
        XCTAssertTrue(source.contains("Cost unavailable · unattributed"))
        XCTAssertTrue(source.contains("no proven usage-call-to-invocation association"),
                      "Sub-agent cost stays unassigned without a proven association")
        XCTAssertTrue(source.contains("if let tokens = invocation.selfReportedTotalTokens"))
        XCTAssertTrue(source.contains("if let duration = invocation.selfReportedDurationMs"))
        XCTAssertTrue(source.contains("Text(verbatim: report + \" · \" + L(\"Cost unavailable · unattributed\"))"))
        let treeStart = try XCTUnwrap(source.range(of: "struct TreeConnector: View {"))
        let treeEnd = try XCTUnwrap(source.range(of: "/// The main session itself", range: treeStart.upperBound..<source.endIndex))
        let rowStart = try XCTUnwrap(source.range(of: "struct InvocationRow: View {"))
        let titleStart = try XCTUnwrap(source.range(of: "    private var titleLine:", range: rowStart.upperBound..<source.endIndex))
        let body = source[rowStart.upperBound..<titleStart.lowerBound].filter { !$0.isWhitespace }
        // Bounded source integration check: the same CPU chip is unconditional,
        // including open/unknown agents, and is not buried inside the meta line.
        XCTAssertTrue(body.contains("Chip(text:modelLabel,symbol:\"cpu\",tint:Theme.textSecondary)"))
        XCTAssertTrue(body.contains("questionmark.circle"))
        XCTAssertTrue(body.contains("metaLine"))
        let metaStart = try XCTUnwrap(source.range(of: "    private var metaLine:", range: rowStart.upperBound..<source.endIndex))
        let metaEnd = try XCTUnwrap(source.range(of: "    @ViewBuilder", range: metaStart.upperBound..<source.endIndex))
        XCTAssertFalse(source[metaStart.lowerBound..<metaEnd.lowerBound].contains("invocation.model"),
                       "The model must not be duplicated in the usage/timing metadata")
        let probe = home.path("InvocationRow.swift")
        // Compile the actual complete row and its connector, exposing only the
        // pure model formatter. Do not initialize AppModel or render a window.
        try ("""
        import SwiftUI
        import CAMCore

        """ + source[treeStart.lowerBound..<treeEnd.lowerBound] + source[rowStart.lowerBound...] + """

        extension InvocationRow {
            func checkedModelLabel() -> String { modelLabel }
            func checkedModelHelp() -> String { modelHelp }
        }

        """).write(to: probe, atomically: true, encoding: .utf8)
        let build = Bundle(for: PresentationHelpersTests.self).bundleURL.deletingLastPathComponent()
        let coreBuild = try camCoreBuildDirectories(relativeTo: build)
        let objects = try FileManager.default.contentsOfDirectory(
            at: coreBuild.objects, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "o" }.sorted { $0.path < $1.path }
        XCTAssertFalse(objects.isEmpty)
        guard !objects.isEmpty else { return }
        let binary = home.path("invocation-model-checks")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = [
            "swiftc", "-Onone", "-I", coreBuild.module.path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Format.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Theme.swift").path,
            probe.path,
            package.appendingPathComponent("Tests/AppSourceHarness/InvocationModelChecks.swift").path
        ] + objects.map(\.path) + ["-lsqlite3", "-o", binary.path]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, "Production InvocationRow must compile in the existing source harness")
        guard compiler.terminationStatus == 0 else { return }
        let checks = Process()
        checks.executableURL = binary
        try checks.run()
        checks.waitUntilExit()
        XCTAssertEqual(checks.terminationStatus, 0, "InvocationRow model checks failed; see assertion output")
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
        let sessionSource = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/SessionViews.swift"
        ))
        let schedule = try XCTUnwrap(sessionSource.range(of: "struct ObserverDeadlineSchedule:"))
        let scheduleSource = home.path("ObserverDeadlineSchedule.swift")
        try ("import SwiftUI\n" + sessionSource[schedule.lowerBound...])
            .write(to: scheduleSource, atomically: true, encoding: .utf8)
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
        let coreBuild = try camCoreBuildDirectories(relativeTo: build)
        let objects = try FileManager.default.contentsOfDirectory(
            at: coreBuild.objects, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "o" }.sorted { $0.path < $1.path }
        XCTAssertFalse(objects.isEmpty, "The active CAMCore build must supply the harness objects")
        guard !objects.isEmpty else { return }
        let binary = home.path("presentation-helpers-checks")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        var arguments: [String] = [
            "swiftc", "-Onone", "-I", coreBuild.module.path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Format.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/TokenFormat.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Theme.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PanelTabs.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PresentationPreferences.swift").path,
            headerSource.path,
            detailProbeSource.path,
            subviewsProbeSource.path,
            scheduleSource.path,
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

    private func camCoreBuildDirectories(relativeTo productBuildDirectory: URL) throws
        -> (objects: URL, module: URL) {
        let fileManager = FileManager.default
        let standard = productBuildDirectory.appendingPathComponent("CAMCore.build")
        let standardModules = productBuildDirectory.appendingPathComponent("Modules")
        if fileManager.fileExists(atPath: standard.path),
           fileManager.fileExists(atPath: standardModules.path) {
            return (standard, standardModules)
        }

        // SwiftPM/Xcode-style package builds place the testable CAMCore objects
        // under Intermediates.noindex rather than beside the test product.
        let outputRoot = productBuildDirectory.deletingLastPathComponent().deletingLastPathComponent()
        let objectRoot = outputRoot.appendingPathComponent(
            "Intermediates.noindex/CopilotAgentsMonitoring.build/\(productBuildDirectory.lastPathComponent)/CAMCore-t.build/Objects-normal"
        )
        let architectures = try fileManager.contentsOfDirectory(
            at: objectRoot, includingPropertiesForKeys: [.isDirectoryKey]
        )
        let moduleDirectory = architectures.first {
            fileManager.fileExists(atPath: $0.appendingPathComponent("CAMCore.swiftmodule").path)
        }
        let resolved = try XCTUnwrap(moduleDirectory, "Could not locate the active testable CAMCore module")
        return (resolved, resolved)
    }
}
