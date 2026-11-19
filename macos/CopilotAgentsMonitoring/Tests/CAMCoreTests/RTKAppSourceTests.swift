import Foundation
import XCTest

final class RTKAppSourceTests: XCTestCase {
    func testStrictOptInPreferenceWithIsolatedDefaultsAndNoOtherPersistence() throws {
        let home = try SyntheticHome(createRoots: false)
        let package = packageURL
        let binary = home.path("rtk-preference-checks")
        try compileAndRun(
            sources: [
                package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PresentationPreferences.swift"),
                package.appendingPathComponent("Tests/AppSourceHarness/RTKPreferenceChecks.swift")
            ], binary: binary, linkCore: false
        )
    }

    func testProductionAppStateLifecycleAndIndependentPresentationWithSyntheticBoundaries() throws {
        let home = try SyntheticHome(createRoots: false)
        let package = packageURL
        let source = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/AppModel.swift"
        ))
        let end = try XCTUnwrap(source.range(of: "/// Mutable mirror of `MonitorSettings`"))
        var probe = String(source[..<end.lowerBound])
        // Compile all production AppModel methods and property observers.
        // Only external boundaries are replaced: defaults, collector, RTK
        // service/metadata, in-memory pricing cache, and app termination.
        // In particular refresh/cancel/disable/quit guards are NOT rewritten.
        probe = probe.replacingOccurrences(of: "import CAMCore", with: "@testable import CAMCore")
            .replacingOccurrences(of: "final class AppModel: ObservableObject", with: "final class AppModel")
            .replacingOccurrences(of: "@Published ", with: "")
            .replacingOccurrences(of: "CollectorService", with: "RTKProbeCollector")
            .replacingOccurrences(of: "RTKDiagnosticsService", with: "RTKProbeService")
            .replacingOccurrences(of: "CopilotSRTKExportMonitor", with: "RTKProbeExportMonitor")
            .replacingOccurrences(of: "RTKExecutableValidator", with: "RTKProbeValidator")
            .replacingOccurrences(of: "ModelPricingService()", with: "ModelPricingService(storeLocation: .inMemory)")
            .replacingOccurrences(of: "NSApp.terminate(nil)", with: "RTKProbeApplication.terminate(nil)")
            // Do not register live system observers; the exact update/tick
            // methods below are exercised explicitly by the fixture.
            .replacingOccurrences(of: "        observeClockChanges()\n", with: "")
        let close = try XCTUnwrap(probe.range(of: "\n}", options: .backwards))
        probe.insert(contentsOf: """

            func checkedRTKService() -> RTKProbeService { rtkService }
            func checkedExportMonitor() -> RTKProbeExportMonitor? { copilotSRTKMonitor }
            func checkedCollector() -> RTKProbeCollector { service! }
            func checkedFrame(_ frame: AccountingFrame) { accounting = frame }
            func checkedTick() { requestAccounting() }
            func checkedCleanUp() { dayRolloverTask?.cancel(); stopCopilotSRTKMonitor() }
        """, at: close.lowerBound)
        let draftStart = try XCTUnwrap(source.range(of: "struct SettingsDraft {"))
        let draftEnd = try XCTUnwrap(source.range(of: "/// Stores only the numeric settings"))
        let headerStart = try XCTUnwrap(source.range(of: "struct HeaderTokenSummary: Equatable {"))
        probe += "\n" + source[draftStart.lowerBound..<draftEnd.lowerBound]
        probe += "\n" + source[headerStart.lowerBound...]
        let probeURL = home.path("RTKAppProbe.swift")
        try probe.write(to: probeURL, atomically: true, encoding: .utf8)

        let preferences = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/PresentationPreferences.swift"
        )).replacingOccurrences(of: "defaults: UserDefaults = .standard",
                                with: "defaults: UserDefaults = RTKProbeDefaults.value")
        let preferencesURL = home.path("RTKIsolatedPreferences.swift")
        try preferences.write(to: preferencesURL, atomically: true, encoding: .utf8)
        try compileAndRun(sources: [
            probeURL, preferencesURL,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PanelTabs.swift"),
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Format.swift"),
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/TokenFormat.swift"),
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/RTKDiagnosticsPresentation.swift"),
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/CopilotSRTKExportPresentation.swift"),
            package.appendingPathComponent("Tests/AppSourceHarness/CopilotSRTKExportAppChecks.swift"),
            package.appendingPathComponent("Tests/AppSourceHarness/RTKAppChecks.swift")
        ], binary: home.path("rtk-app-checks"), linkCore: true)
    }

    func testOptionalHomeCardUsesExplicitActionsAndDisplaysConsentWithoutAppearTask() throws {
        // Supplemental source wiring checks, not a substitute for the dynamic
        // production AppModel tests above or a claim of rendered UI coverage.
        let tokens = try String(contentsOf: packageURL.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/TokensTabView.swift"
        ))
        XCTAssertNotNil(tokens.range(
            of: #"if\s+destination\s*==\s*nil,\s*model\.tokensView\s*==\s*\.home,\s*model\.rtkDiagnosticsEnabled\s*\{\s*RTKDiagnosticsCard\(model:\s*model\)"#,
            options: .regularExpression
        ), "Global RTK card is opt-in and only on top-level Tokens Home")
        let card = try String(contentsOf: packageURL.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/RTKDiagnosticsCard.swift"
        ))
        for action in ["approveRTKAndRefresh()", "refreshRTK()", "cancelRTKRefresh()",
                       "findRTKExecutable()", "selectRTKExecutable(path:"] {
            XCTAssertTrue(card.contains("model." + action), "Missing explicit action \(action)")
        }
        XCTAssertTrue(card.contains("RTKText.consentLines(identity)"))
        XCTAssertTrue(card.contains("RTKText.estimateNote"))
        XCTAssertTrue(card.contains("RTKText.scopeText"))
        XCTAssertTrue(card.contains("RTKText.readLine(snapshot"))
        XCTAssertFalse(card.contains(".onAppear"))
        XCTAssertNil(card.range(of: #"\.task\s*(\(|\{)"#, options: .regularExpression))
    }

    func testExportCardUpdatesPassivelyWithoutManualActionAndHasNoChildInheritance() throws {
        let views = packageURL.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views")
        let card = try String(contentsOf: views.appendingPathComponent("CopilotSRTKExportCard.swift"))
        XCTAssertFalse(card.contains("model.readCopilotSRTKExport()"))
        XCTAssertFalse(card.contains("Button("), "automatic publication card needs no manual read action")
        XCTAssertTrue(card.contains("snapshot.publications.prefix(ExportText.maxListedRuns)"))
        XCTAssertTrue(card.contains("ExportText.omittedLine(totalRuns: snapshot.publications.count)"))
        XCTAssertFalse(card.contains(".onAppear"))
        XCTAssertNil(card.range(of: #"\.task\s*(\(|\{)"#, options: .regularExpression))
        let sessions = try String(contentsOf: views.appendingPathComponent("SessionViews.swift"))
        let child = try XCTUnwrap(sessions.range(of: "struct InvocationRow: View {"))
        XCTAssertFalse(sessions[child.lowerBound...].contains("RTK"),
                       "No child-to-launch proof exists: the complete child row must not reference RTK")
        let reader = try String(contentsOf: packageURL.appendingPathComponent(
            "Sources/CAMCore/Diagnostics/CopilotSRTKExportReader.swift"))
        for forbidden in ["Process()", "RTKDiagnosticsService(", "history.db", "load_run("] {
            XCTAssertFalse(reader.contains(forbidden), "Watcher must be a passive publication reader: \(forbidden)")
        }
    }

    private var packageURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func compileAndRun(sources: [URL], binary: URL, linkCore: Bool) throws {
        var arguments = ["swiftc", "-Onone"]
        if linkCore {
            let build = Bundle(for: RTKAppSourceTests.self).bundleURL.deletingLastPathComponent()
            let objects: [URL]
            let modules: URL
            // Swift 6.3's default swiftbuild engine emits one linked object;
            // the repository's older native-engine harness uses per-file .o's.
            if FileManager.default.fileExists(atPath: build.appendingPathComponent("CAMCore.o").path) {
                objects = [build.appendingPathComponent("CAMCore.o")]
                modules = build
            } else {
                objects = try FileManager.default.contentsOfDirectory(
                    at: build.appendingPathComponent("CAMCore.build"), includingPropertiesForKeys: nil
                ).filter { $0.pathExtension == "o" }.sorted { $0.path < $1.path }
                modules = build.appendingPathComponent("Modules")
            }
            XCTAssertFalse(objects.isEmpty)
            guard !objects.isEmpty else { return }
            arguments += ["-I", modules.path]
            arguments += objects.map(\.path) + ["-lsqlite3"]
        }
        arguments += sources.map(\.path) + ["-o", binary.path]
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = arguments
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, "RTK production app-source harness must compile")
        guard compiler.terminationStatus == 0 else { return }
        let checks = Process()
        checks.executableURL = binary
        try checks.run()
        checks.waitUntilExit()
        XCTAssertEqual(checks.terminationStatus, 0, "RTK dynamic checks failed; see FAIL lines")
    }
}
