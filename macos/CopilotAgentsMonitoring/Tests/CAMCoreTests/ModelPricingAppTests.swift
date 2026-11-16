import Foundation
import XCTest

final class ModelPricingAppTests: XCTestCase {
    func testProductionPricingAndResponseMethodsWithRecordedRequestsNotAppStartup() throws {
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
        let probe = home.path("PricingAppProbe.swift")
        // Existing app-source harness convention: execute the exact production
        // method bodies, with a recording transport and deterministic fields.
        // No real AppModel init, defaults, collector, observer or NSApplication.
        try ("""
        import AppKit
        import Foundation
        @testable import CAMCore
        @MainActor
        final class PricingAppProbe {
            var panelTab = PanelTab.tokens
            var tokenPeriod = TokenPeriod.day
            var tokenUsage: TokenUsageSnapshot?
            var tokenGate = TokenRequestGate()
            var headerSummary: HeaderTokenSummary?
            var headerSummaryUnavailable = false
            var headerTokenPeriod = HeaderTokenPeriod.day
            var headerGate = HeaderSummaryGate(period: .day)
            let headerCalendar = Calendar.autoupdatingCurrent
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
            }
            func checkedHeaderRequest() { requestHeaderSummary() }
            func checkedActivate(_ value: ModelPricingSnapshot) { activatePricing(value) }
            func checkedCancel() { cancelPricingRefresh() }
        """ + "\n" + source[start.lowerBound..<end.lowerBound]
            + "\n" + source[resetStart.lowerBound..<resetEnd.lowerBound]
            + "\n}\n" + source[header.lowerBound...])
            .write(to: probe, atomically: true, encoding: .utf8)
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
        try checks.run()
        checks.waitUntilExit()
        XCTAssertEqual(checks.terminationStatus, 0, "Production pricing-state assertions failed")
    }
}
