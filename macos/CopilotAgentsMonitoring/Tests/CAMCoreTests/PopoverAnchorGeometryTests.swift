import Foundation
import XCTest

/// PIN-DISPLAY c1: compile the actual pure production declaration using the
/// existing app-source harness pattern. Never initialize AppModel, open a
/// popover, or infer native multi-monitor behavior from value tests.
final class PopoverAnchorGeometryTests: XCTestCase {
    func testSameDisplayResizePreservesTopAndHorizontalOffsets() throws {
        try runGeometryChecks("resizing")
    }

    func testChangedOriginAndFallbackUseDestinationDisplayCoordinates() throws {
        try runGeometryChecks("origin-and-fallback")
    }

    func testFallbackClampsPopupSpaceIncludingUndersizedDisplays() throws {
        try runGeometryChecks("clamping")
    }

    private func runGeometryChecks(_ group: String) throws {
        let home = try SyntheticHome(createRoots: false)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/CopilotAgentsMonitoringApp.swift"
        ))
        let start = try XCTUnwrap(source.range(of: "enum PopoverAnchorGeometry {"))
        let end = try XCTUnwrap(source.range(
            of: "@MainActor\nprivate final class StatusPopoverController",
            range: start.upperBound..<source.endIndex
        ))
        let productionHelper = home.path("PopoverAnchorGeometry.swift")
        try ("import AppKit\n" + source[start.lowerBound..<end.lowerBound])
            .write(to: productionHelper, atomically: true, encoding: .utf8)
        let binary = home.path("popover-anchor-geometry-checks")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = [
            "swiftc", "-Onone", productionHelper.path,
            package.appendingPathComponent("Tests/AppSourceHarness/PopoverAnchorGeometryChecks.swift").path,
            "-o", binary.path
        ]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, "Actual production geometry declaration must compile")
        guard compiler.terminationStatus == 0 else { return }
        let checks = Process()
        checks.executableURL = binary
        checks.arguments = [group]
        try checks.run()
        checks.waitUntilExit()
        XCTAssertEqual(checks.terminationStatus, 0, "Production geometry checks failed: \(group)")
    }
}
