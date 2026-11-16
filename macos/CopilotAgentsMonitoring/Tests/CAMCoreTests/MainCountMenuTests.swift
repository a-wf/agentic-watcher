import Foundation
import XCTest

final class MainCountMenuTests: XCTestCase {
    func testProductionMenuTextAndAccessibilityUseSameReopenedStatusCount() throws {
        let home = try SyntheticHome(createRoots: false)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/AppModel.swift"
        ))
        // Existing app-source harness convention: compile the actual pure
        // computed properties, without initializing AppModel/CollectorService.
        let start = try XCTUnwrap(source.range(of: "    var menuBarText: String {"))
        let end = try XCTUnwrap(source.range(of: "    // MARK: - Expansion", range: start.upperBound..<source.endIndex))
        let probe = home.path("MainCountMenuProbe.swift")
        try ("""
        import Foundation
        import CAMCore
        struct MainCountMenuProbe {
            let snapshot: MonitorSnapshot?
        """ + "\n" + source[start.lowerBound..<end.lowerBound] + "\n}\n")
            .write(to: probe, atomically: true, encoding: .utf8)
        let build = Bundle(for: MainCountMenuTests.self).bundleURL.deletingLastPathComponent()
        let objects = try FileManager.default.contentsOfDirectory(
            at: build.appendingPathComponent("CAMCore.build"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "o" }.sorted { $0.path < $1.path }
        XCTAssertFalse(objects.isEmpty)
        guard !objects.isEmpty else { return }
        let binary = home.path("main-count-menu-checks")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = [
            "swiftc", "-Onone", "-I", build.appendingPathComponent("Modules").path,
            package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Views/Format.swift").path,
            probe.path,
            package.appendingPathComponent("Tests/AppSourceHarness/MainCountMenuChecks.swift").path
        ] + objects.map(\.path) + ["-lsqlite3", "-o", binary.path]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, "Production menu properties must compile")
        guard compiler.terminationStatus == 0 else { return }
        let checks = Process()
        checks.executableURL = binary
        try checks.run()
        checks.waitUntilExit()
        XCTAssertEqual(checks.terminationStatus, 0, "Production menu/status checks failed; see assertion output")
    }
}
