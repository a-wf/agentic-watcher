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

    func testTokensBuildsOnlyTheSelectedPeriodWhileRequestsChange() throws {
        try runProductionChecks(arguments: ["--tokens-period-presentation"])
    }

    func testSessionEmptyCopyDistinguishesMissingIncompleteExcludedAndUnrecognizedLogs() throws {
        try runProductionChecks(arguments: ["--session-empty-presentation"])
    }

    func testManualRefreshImmediatelyRequeriesAndRejectsSupersededCallbacks() throws {
        try runProductionChecks(arguments: ["--manual-refresh-accounting"])
    }

    func testMenuBarTracksAccountingAndPreferencesWithoutOpeningPopover() throws {
        try runProductionChecks(arguments: ["--menu-bar"])
    }

    private func excerpt(_ source: String, after prefix: String, before suffix: String = "\n") throws -> String {
        let start = try XCTUnwrap(source.range(of: prefix), "Missing production anchor: \(prefix)")
        let end = try XCTUnwrap(source.range(of: suffix, range: start.upperBound..<source.endIndex),
                                "Missing production terminator after: \(prefix)")
        return String(source[start.upperBound..<end.lowerBound])
    }

    private func runProductionChecks(arguments: [String] = []) throws {
        let home = try SyntheticHome(createRoots: false)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let checksMenuBar = arguments.contains("--menu-bar")
        let checksTokens = arguments.contains("--tokens-period-presentation")
        let checksSessionEmpty = arguments.contains("--session-empty-presentation")
        let hasObservedModel = checksMenuBar || checksTokens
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
            .replacingOccurrences(of: "@Published ", with: hasObservedModel ? "@Published " : "")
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
        let interfaceStartup = checksMenuBar
            ? try excerpt(source, after: "    init() {\n", before: "        settings = SettingsPersistence.load()")
                .replacingOccurrences(of: "PresentationPreferences.", with: "ProbePreferences.")
            : ""
        // Existing app-source harness convention: execute the exact production
        // method bodies, with a recording transport and deterministic fields.
        // No real AppModel init, defaults, collector, observer or NSApplication.
        var probeSource = """
        import AppKit
        import Combine
        import Foundation
        import SwiftUI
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
            static func loadAppLanguage() -> AppLanguage {
                PresentationPreferences.loadAppLanguage(defaults: defaults)
            }
            static func saveAppLanguage(_ value: AppLanguage) {
                PresentationPreferences.saveAppLanguage(value, defaults: defaults)
            }
            static func loadPetShowsOriginBadges() -> Bool {
                PresentationPreferences.loadPetShowsOriginBadges(defaults: defaults)
            }
            static func savePetShowsOriginBadges(_ value: Bool) {
                PresentationPreferences.savePetShowsOriginBadges(value, defaults: defaults)
            }
        #endif
        }
        @MainActor
        final class PricingAppProbe\(hasObservedModel ? ": ObservableObject" : "") {
        """
        probeSource += "\n" + state + "\n"
        probeSource += """
        #if MENU_BAR_PROBE || TOKENS_PERIOD_PROBE
            @Published var snapshot: MonitorSnapshot?
        #endif
        #if TOKENS_PERIOD_PROBE
            let pricingCacheState: ModelPricingCacheState = .notPersisted
            func quit() { fatalError("The headless probe must not quit the app") }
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
        \(interfaceStartup)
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
            // Compile the actual @Published values and didSet observers.
            // Redirect only their persistence calls to the test-owned suite.
            let properties = try XCTUnwrap(source.range(of: "    @Published var petShowsOriginBadges:"))
            let prefsEnd = try XCTUnwrap(source.range(of: "    /// How long one Copilot work record",
                                                      range: properties.upperBound..<source.endIndex))
            probeSource += "\n" + source[properties.lowerBound..<prefsEnd.lowerBound]
                .replacingOccurrences(of: "PresentationPreferences.", with: "ProbePreferences.")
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
            probeSource += try surfaceBindings(package: package, app: status, panel: panel)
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
        var presentationSources: [String] = []
        let views = package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views")
        if checksTokens || checksSessionEmpty {
            let session = try String(contentsOf: views.appendingPathComponent("SessionViews.swift"))
            if checksTokens {
                // Compile the actual view, backing its observations with the same
                // isolated model and request callbacks as the accounting tests.
                let tab = try String(contentsOf: views.appendingPathComponent("TokensTabView.swift"))
                let file = home.path("TokensTabView.swift")
                let probeTab = tab
                    .replacingOccurrences(of: "Date()", with: "AccountingProbeClock.current()")
                    // SwiftUI stores an environment write behind a deferred
                    // view. Expose only its already-selected input for this
                    // unmounted probe; do not simulate its action or host.
                    .replacingOccurrences(
                        of: #".environment(\.openTokenDetail, { details.append($0) })"#,
                        with: ".probeResolvedContent()"
                    )
                try (probeTab + """

                typealias AppModel = PricingAppProbe
                extension TokensTabView {
                    init(checkedModel: AppModel, route: [TokenDetailDestination]) {
                        self.init(model: checkedModel, openSettings: {})
                        _details = State(initialValue: route)
                    }

                    static func checkedEmptyCopy(in value: Any) -> [String] {
                        probeViews(TokensEmptyCard.self, in: value).flatMap { probeTexts(in: $0.body) }
                    }

                }
                """).write(to: file, atomically: true, encoding: .utf8)
                let schedule = try XCTUnwrap(session.range(of: "struct ObserverDeadlineSchedule:"))
                probeSource += "\n" + session[schedule.lowerBound...]
                presentationSources += ["-D", "TOKENS_PERIOD_PROBE", file.path]
                presentationSources += ["TokensSubviews.swift", "TokensDetailView.swift", "ModelPricingCard.swift",
                                        "Format.swift", "TokenFormat.swift", "Theme.swift"].map {
                    views.appendingPathComponent($0).path
                }
            }
            if checksSessionEmpty {
                let empty = try excerpt(session, after: "    private var emptyText: String {\n", before: "\n    }\n}")
                probeSource += """

                func sessionEmptyCopy(_ snapshot: MonitorSnapshot) -> String {
                \(empty)
                }
                """
                presentationSources += ["-D", "SESSION_EMPTY_PROBE"]
            }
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
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/TokenFormat.swift").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Theme.swift").path
        ] : []
        compiler.arguments = [
            "swiftc", "-Onone", "-I", build.appendingPathComponent("Modules").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PanelTabs.swift").path,
            probe.path,
            package.appendingPathComponent("Tests/AppSourceHarness/ModelPricingAppChecks.swift").path
        ] + menuBarSources + presentationSources + objects.map(\.path) + ["-lsqlite3", "-o", binary.path]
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

    private func surfaceBindings(package: URL, app: String, panel: String) throws -> String {
        let sources = package.appendingPathComponent("Sources/CopilotAgentsMonitoring")
        func read(_ name: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
        }
        let settings = try read("Views/CoverageAndSettingsViews.swift")
        let pets = try read("Pets/PetViews.swift")
        let floating = try read("Pets/FloatingPetPanel.swift")
        let coordinator = try read("Pets/FloatingPetCoordinator.swift")
        let headerView = try excerpt(pets, after: "struct PetHeaderButton: View {", before: "struct PetHeaderRhythm")
        let desktopView = try excerpt(floating, after: "struct FloatingPetView: View {",
                                      before: "let badge = ")
        let desktopSource = try excerpt(coordinator, after: "static func model(_ model: AppModel)",
                                        before: "/// Display/pointer input")
        let picker = try excerpt(settings, after: #"Text(L("General"))"#, before: ".pickerStyle(.menu)")
        // Headless: check the owning views still observe the model/language
        // and the app mounts them. The real expressions below are then
        // compiled and driven against the same preference model.
        XCTAssertTrue(app.contains("PanelView(model: model,"))
        XCTAssertTrue(panel.contains("SettingsCard(model: model,"))
        XCTAssertTrue(panel.contains("PetHeaderButton(model: model,"))
        XCTAssertTrue(panel.contains(#".environment(\.locale, model.appLanguage"#))
        XCTAssertTrue(headerView.contains("@ObservedObject var model: AppModel"))
        XCTAssertTrue(headerView.contains("!badge.isEmpty"))
        XCTAssertTrue(app.contains("activity: .model(model)"))
        XCTAssertTrue(desktopSource.contains("changes: model.objectWillChange"))
        XCTAssertTrue(floating.contains("NSHostingView(rootView: FloatingPetView(content: content))"))
        XCTAssertTrue(desktopView.contains("@ObservedObject var content: FloatingPetContent"))
        XCTAssertTrue(desktopView.contains("@ObservedObject private var interfaceLanguage = InterfaceLanguage.shared"))
        XCTAssertTrue(picker.contains("ForEach(AppLanguage.allCases"))
        XCTAssertTrue(picker.contains("Text(verbatim: choice.nativeName).tag(choice)"))
        let language = try excerpt(picker, after: #"Picker(L("Language"), selection: "#, before: ") {")
        let origins = try excerpt(pets, after: #"Toggle(L("Show origin badges on the pets"), isOn: "#, before: ")\n")
        let header = try excerpt(headerView, after: "let badge = ")
        let desktopInput = try excerpt(desktopSource, after: "            showsCopilotBadge: ")
        let desktopBadge = try excerpt(floating, after: "let badge = ")
        let desktopText = try excerpt(floating, after: "                    PetProvenanceBadge(\n                        text: ", before: ",\n")
        return """

        @MainActor
        struct PresentationBindingsProbe {
            @ObservedObject var model: PricingAppProbe
            var language: Binding<AppLanguage> { \(language) }
            var originBadges: Binding<Bool> { \(origins) }
            func headerBadge(_ shown: PetShownProvenance) -> String {
                \(header)
            }
            func desktopBadge(_ shown: PetShownProvenance) -> String {
                let model = self.model
                let showsBadge: @MainActor () -> Bool = \(desktopInput)
                let content = (provenance: shown, showsCopilotBadge: showsBadge())
                let badge = \(desktopBadge)
                return \(desktopText)
            }
        }
        """
    }
}
