import Foundation
import XCTest

final class ModelPricingAppTests: XCTestCase {
    func testProductionPricingAndResponseMethodsWithRecordedRequestsNotAppStartup() throws {
        try runProductionChecks()
    }

    func testMidnightDisplayCoherenceRolloverAndLateCallbacksAcrossAllPages() throws {
        try runProductionChecks(arguments: ["--midnight"])
    }

    func testMissingTotalReadFailurePreservesCompatibleFrameAndRecovers() throws {
        try runProductionChecks(arguments: ["--missing-total-read"])
    }

    func testManualRefreshImmediatelyRequeriesAndRejectsSupersededCallbacks() throws {
        try runProductionChecks(arguments: ["--manual-refresh-accounting"])
    }

    private func runProductionChecks(arguments: [String] = []) throws {
        let home = try SyntheticHome(createRoots: false)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/AppModel.swift"
        ))
        let start = try XCTUnwrap(source.range(of: "    // MARK: - Tokens tab data"))
        let end = try XCTUnwrap(source.range(of: "    // MARK: - Menu bar", range: start.upperBound..<source.endIndex))
        let resetStart = try XCTUnwrap(source.range(of: "    func resetHistory() {"))
        let resetEnd = try XCTUnwrap(source.range(of: "    func quit()", range: resetStart.upperBound..<source.endIndex))
        let header = try XCTUnwrap(source.range(of: "struct HeaderTokenSummary: Equatable {"))
        let stateStart = try XCTUnwrap(source.range(of: "    @Published var panelTab: PanelTab {"))
        let stateEnd = try XCTUnwrap(source.range(of: "    // MARK: Agents tab presentation"))
        let state = source[stateStart.lowerBound..<stateEnd.lowerBound]
            .replacingOccurrences(of: "@Published ", with: "")
            .replacingOccurrences(of: "private(set) ", with: "")
        let panel = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/PanelView.swift"
        ))
        let filterStart = try XCTUnwrap(panel.range(of: "        let period = model.headerTokenPeriod"))
        let filterEnd = try XCTUnwrap(panel.range(of: "        let details = headerSummaryDetails", range: filterStart.upperBound..<panel.endIndex))
        let probe = home.path("PricingAppProbe.swift")
        // Existing app-source harness convention: execute the exact production
        // method bodies, with a recording transport and deterministic fields.
        // No real AppModel init, defaults, collector, observer or NSApplication.
        var probeSource = """
        import AppKit
        import Foundation
        @testable import CAMCore
        // Keep the exact property observers, but never write real defaults.
        enum PresentationPreferences {
            static let panelTabKey = "panel"
            static let tokensViewKey = "view"
            static let tokensPeriodKey = "period"
            static let headerTokenPeriodKey = "header"
            static func saveChoice<T>(_ value: T, key: String) {}
        }
        @MainActor
        final class PricingAppProbe {
        """
        probeSource += "\n" + state + "\n"
        probeSource += """
            var clockObservers: [NSObjectProtocol] = []
            var expandedSessions: Set<String> = []
            var collapsedSessions: Set<String> = []
            var pricing = ModelPricingSnapshot.bundled
            var isRefreshingPricing = false
            var pricingRefreshError: String?
            let pricingService: ModelPricingService
            var pricingTask: Task<Void, Never>?
            var pricingOperation = 0
            var service: PricingRecordingService?
            init(_ service: PricingRecordingService, pricingService: ModelPricingService) {
                self.service = service
                self.pricingService = pricingService
                panelTab = .tokens
                tokensView = .home
                tokenPeriod = .day
                headerTokenPeriod = .day
            }
            func checkedHeaderRequest() { requestAccounting() }
            func checkedRestart() { restartAccounting(clear: false) }
            func checkedRollover(now: Date) -> Bool { checkAccountingRollover(now: now) }
            func checkedDisplayedHeader(now: Date) -> HeaderTokenSummary? {
                let model = self
        """
        probeSource += "\n" + String(panel[filterStart.lowerBound..<filterEnd.lowerBound]) + "\n"
        probeSource += """
                return summary
            }
            func checkedActivate(_ value: ModelPricingSnapshot) { activatePricing(value) }
            func checkedCancel() { cancelPricingRefresh() }
        """
        probeSource += "\n" + source[start.lowerBound..<end.lowerBound]
        probeSource += "\n" + source[resetStart.lowerBound..<resetEnd.lowerBound]
        probeSource += "\n}\n" + source[header.lowerBound...]
        // Move every no-argument wall-clock read together in the midnight
        // fixture (not only the header's explicit timeline date). Relative
        // sleeps remain real, so the actual rollover task still executes.
        // With no override, the existing pricing/gate cases use real time.
        probeSource = probeSource
            .replacingOccurrences(of: "Date()", with: "AccountingProbeClock.current()")
            .replacingOccurrences(of: ".timeIntervalSinceNow",
                                  with: ".timeIntervalSince(AccountingProbeClock.current())")
        try probeSource.write(to: probe, atomically: true, encoding: .utf8)
        let build = Bundle(for: ModelPricingAppTests.self).bundleURL.deletingLastPathComponent()
        let objects = try FileManager.default.contentsOfDirectory(
            at: build.appendingPathComponent("CAMCore.build"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "o" }.sorted { $0.path < $1.path }
        XCTAssertFalse(objects.isEmpty)
        guard !objects.isEmpty else { return }
        let binary = home.path("pricing-app-checks")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = [
            "swiftc", "-Onone", "-I", build.appendingPathComponent("Modules").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PanelTabs.swift").path,
            probe.path,
            package.appendingPathComponent("Tests/AppSourceHarness/ModelPricingAppChecks.swift").path
        ] + objects.map(\.path) + ["-lsqlite3", "-o", binary.path]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, "Production pricing methods must compile in harness")
        guard compiler.terminationStatus == 0 else { return }
        let checks = Process()
        checks.executableURL = binary
        checks.arguments = arguments
        try checks.run()
        checks.waitUntilExit()
        XCTAssertEqual(checks.terminationStatus, 0,
                       "Production pricing/accounting assertions failed \(arguments.joined(separator: " "))")
    }
}
