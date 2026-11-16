import Foundation
import XCTest

final class PresentationPreferencesTests: XCTestCase {
    func testActualAppPreferenceSourceWithIsolatedDefaults() throws {
        let home = try SyntheticHome(createRoots: false)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = home.path("presentation-preferences-checks")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = [
            "swiftc",
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/PresentationPreferences.swift").path,
            package.appendingPathComponent("Sources/CAMCore/Configuration/MonitorSettings.swift").path,
            package.appendingPathComponent("Tests/AppSourceHarness/PresentationPreferencesChecks.swift").path,
            "-o", binary.path
        ]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, "App-source preference harness must compile")
        guard compiler.terminationStatus == 0 else { return }
        let checks = Process()
        checks.executableURL = binary
        try checks.run()
        checks.waitUntilExit()
        XCTAssertEqual(checks.terminationStatus, 0, "Isolated preference harness failed; see assertion output")
    }
}
