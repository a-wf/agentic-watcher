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

    func testMenuBarTracksAccountingAndPreferencesWithoutOpeningPopover() throws {
        try runProductionChecks(arguments: ["--menu-bar"])
    }

    private func runProductionChecks(arguments: [String] = []) throws {
        let home = try SyntheticHome(createRoots: false)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let checksMenuBar = arguments.contains("--menu-bar")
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
        var state = source[stateStart.lowerBound..<stateEnd.lowerBound]
            .replacingOccurrences(of: "@Published ", with: checksMenuBar ? "@Published " : "")
            .replacingOccurrences(of: "private(set) ", with: "")
        if checksMenuBar {
            // Only the simulated zone is injectable. Keep the published
            // properties and actual rollover/currentness decisions.
            state = state.replacingOccurrences(of: "let headerCalendar =", with: "var headerCalendar =")
        }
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
        import Combine
        import Foundation
        @testable import CAMCore
        // Keep the property observers without touching standard defaults.
        enum ProbePreferences {
            static let panelTabKey = "panel"
            static let tokensViewKey = "view"
            static let tokensPeriodKey = "period"
            static let headerTokenPeriodKey = "header"
            static func saveChoice<T>(_ value: T, key: String) {}
        #if MENU_BAR_PROBE
            static let suite = "MenuBarStatusProbe.\\(UUID().uuidString)"
            static let defaults = UserDefaults(suiteName: suite)!
            static func saveIconOnly(_ value: Bool) {
                PresentationPreferences.saveIconOnly(value, defaults: defaults)
            }
            static func saveMenuBarDisplay(_ value: MenuBarDisplay) {
                PresentationPreferences.saveMenuBarDisplay(value, defaults: defaults)
            }
        #endif
        }
        @MainActor
        final class PricingAppProbe\(checksMenuBar ? ": ObservableObject" : "") {
        """
        probeSource += "\n" + state + "\n"
        probeSource += """
        #if MENU_BAR_PROBE
            @Published var snapshot: MonitorSnapshot?
        #endif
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
        #if MENU_BAR_PROBE
                iconOnly = PresentationPreferences.loadIconOnly(defaults: ProbePreferences.defaults)
                menuBarDisplay = PresentationPreferences.loadMenuBarDisplay(defaults: ProbePreferences.defaults)
        #endif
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
        if checksMenuBar {
            let iconOnly = try XCTUnwrap(source.range(of: "    @Published var iconOnly: Bool {"))
            let refresh = try XCTUnwrap(source.range(of: "    @Published private(set) var isRefreshing = false"))
            let expansion = try XCTUnwrap(source.range(of: "    // MARK: - Expansion"))
            probeSource += "\n" + source[iconOnly.lowerBound..<refresh.lowerBound]
            probeSource += "\n" + source[end.lowerBound..<expansion.lowerBound]
        }
        // Redirect extracted property observers, not the probe's calls to the
        // production helpers with explicitly isolated defaults.
        probeSource = probeSource
            .replacingOccurrences(of: "PresentationPreferences.saveChoice", with: "ProbePreferences.saveChoice")
            .replacingOccurrences(of: "key: PresentationPreferences.", with: "key: ProbePreferences.")
            .replacingOccurrences(of: "PresentationPreferences.saveIconOnly(iconOnly)", with: "ProbePreferences.saveIconOnly(iconOnly)")
            .replacingOccurrences(of: "PresentationPreferences.saveMenuBarDisplay(menuBarDisplay)",
                                  with: "ProbePreferences.saveMenuBarDisplay(menuBarDisplay)")
        probeSource += "\n}\n" + source[header.lowerBound...]
        if checksMenuBar {
            let status = try String(contentsOf: package.appendingPathComponent(
                "Sources/CopilotAgentsMonitoring/CopilotAgentsMonitoringApp.swift"
            ))
            let subscription = try XCTUnwrap(status.range(of: "        updateMenuBarLabel()\n"))
            let observers = try XCTUnwrap(status.range(
                of: "        NotificationCenter.default.addObserver(", range: subscription.upperBound..<status.endIndex
            ))
            let update = try XCTUnwrap(status.range(of: "    private func updateMenuBarLabel() {"))
            let toggle = try XCTUnwrap(status.range(of: "    @objc private func togglePopover()"))
            // Compile and run the real status binding and renderer against a
            // button double with a fixed bar height; no native status item is opened.
            let renderer = String(status[update.lowerBound..<toggle.lowerBound])
                .replacingOccurrences(of: "NSStatusBar.system.thickness", with: "statusBarHeight")
            probeSource += """

            @MainActor
            final class MenuBarStatusProbe {
                let model: PricingAppProbe
                let statusItem = StatusItemProbe()
                let statusBarHeight: CGFloat = 24
                let statusIcon = NSImage(size: NSSize(width: 16, height: 16))
                let popover = ClosedPopoverProbe()
                var stackedImage: (lines: [String], height: CGFloat, image: NSImage)?
                var labelUpdates: AnyCancellable?
                init(_ model: PricingAppProbe) {
                    self.model = model
                    statusIcon.isTemplate = true
                    statusItem.button?.image = statusIcon
            \(status[subscription.lowerBound..<observers.lowerBound])
                }
            \(renderer)
            }

            struct ClosedPopoverProbe { let isShown = false }
            struct StatusItemProbe { let button: StatusButtonProbe? = StatusButtonProbe() }
            final class StatusButtonProbe {
                enum Position { case imageOnly, imageLeading }
                var title = ""
                var image: NSImage?
                var imagePosition: Position = .imageOnly
                var toolTip: String?
                private(set) var accessibilityLabel: String?
                private(set) var renderCount = 0
                func setAccessibilityLabel(_ value: String?) {
                    accessibilityLabel = value
                    renderCount += 1
                }
            }
            """
        }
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
        let menuBarSources = checksMenuBar ? [
            "-D", "MENU_BAR_PROBE",
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/MenuBarStackedLabel.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PresentationPreferences.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Format.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/TokenFormat.swift").path
        ] : []
        compiler.arguments = [
            "swiftc", "-Onone", "-I", build.appendingPathComponent("Modules").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PanelTabs.swift").path,
            probe.path,
            package.appendingPathComponent("Tests/AppSourceHarness/ModelPricingAppChecks.swift").path
        ] + menuBarSources + objects.map(\.path) + ["-lsqlite3", "-o", binary.path]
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
