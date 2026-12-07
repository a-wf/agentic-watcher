import Foundation
import XCTest

final class Pet3DInteractionChecksTests: XCTestCase {
    func testProductionInteractionAndWebHostPoliciesWithoutWindowsOrWebKit() throws {
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Pets/Pet3D")
        let panel = try String(contentsOf: sources.appendingPathComponent("Pet3DPanel.swift"), encoding: .utf8)
        let surface = try String(contentsOf: sources.appendingPathComponent("Pet3DSurface.swift"), encoding: .utf8)
        let host = try String(contentsOf: sources.appendingPathComponent("Pet3DWebHost.swift"), encoding: .utf8)
        let model = try String(contentsOf: sources.appendingPathComponent("Pet3DReactionModel.swift"), encoding: .utf8)
        let fixtures = try String(contentsOf: package.appendingPathComponent(
            "Tests/AppSourceHarness/Pet3DInteractionChecks.swift"
        ), encoding: .utf8)
        func section(_ source: String, from opening: String, to closing: String) throws -> Substring {
            let start = try XCTUnwrap(source.range(of: opening))
            let end = try XCTUnwrap(source.range(of: closing, range: start.upperBound..<source.endIndex))
            return source[start.lowerBound..<end.lowerBound]
        }

        // Compile the actual production logic as in the existing AppSourceHarness.
        // Only the panel/WebKit boundaries are replaced; no GUI objects get created.
        let router = try XCTUnwrap(panel.range(of: "@MainActor\nfinal class Pet3DPointerRouter"))
        let activity = try section(surface, from: "    func setActive(_ value:", to: "    func setReducedMotion(")
        let invalidate = try section(surface, from: "    func webHostDidRejectMessage(", to: "    // MARK: Transparency check")
        let reveal = try section(surface, from: "    private func finishProbe(", to: "    // MARK: Pet3DPanelInteraction")
        let acceptPress = try section(surface, from: "    func panelShouldAcceptPress(", to: "    func panelDragBegan()")
        let reactions = try section(surface, from: "    func panelDragBegan()", to: "    func panelClampedOrigin(")
        let surfaceSend = try section(
            surface, from: "    func send(_ command: Pet3DBridgeCommand, generation: Int) {\n",
            to: "    func close()"
        )
        let surfaceBridge = try section(surface, from: "    private func deliver(", to: "    private func occlusionChanged(")
        let hostSend = try section(host, from: "    /// Typed reaction command", to: "    /// Explicit teardown")
        let commands = try section(model, from: "enum Pet3DPose:", to: "// MARK: - Verified watcher facts")
        let gate = try XCTUnwrap(model.range(of: "// MARK: - Bridge coalescing"))
        let speciesInjection = try section(
            host, from: "        // Only the fixed enum token", to: "        webView ="
        )
        let load = try section(host, from: "    func load() {", to: "    /// Calls `window.pet3dNative")
        let policies = try section(
            host, from: "    // MARK: WKScriptMessageHandler",
            to: "    func webView(_ webView: WKWebView, didFail navigation:"
        )
        let probeSource = root.appendingPathComponent("Pet3DInteractionChecks.swift")
        try """
        \(fixtures)
        \(commands)
        \(model[gate.lowerBound...])
        \(panel[router.lowerBound...])
        extension HeadlessPet3DSurface {
        \(activity)
        \(invalidate)
        \(reveal)
        \(acceptPress)
        \(reactions)
        \(surfaceSend)
        \(surfaceBridge)
            func completeProbe(_ image: NSImage?) { finishProbe(image) }
            var hasBridgeTimeout: Bool { bridgeTimer?.isValid == true }
            func fireBridgeTimeout() { bridgeTimer?.fire() }
        }
        extension HeadlessPet3DWebHost {
            func configureSpecies(_ species: Pet3DSpecies, configuration: PreviewWebConfiguration) {
        \(speciesInjection)
            }
        \(load)
        \(policies)
        \(hostSend)
        }
        """.write(to: probeSource, atomically: true, encoding: .utf8)
        let binary = root.appendingPathComponent("pet3d-interaction-checks")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = [
            "swiftc", "-Onone", sources.appendingPathComponent("Pet3DModel.swift").path,
            sources.appendingPathComponent("Pet3DResources.swift").path, probeSource.path,
            "-o", binary.path,
        ]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, "Actual production interaction logic must compile")
        guard compiler.terminationStatus == 0 else { return }

        let checks = Process()
        checks.executableURL = binary
        try checks.run()
        checks.waitUntilExit()
        XCTAssertEqual(checks.terminationStatus, 0, "Headless 3D interaction checks failed; see assertion output")
    }
}
