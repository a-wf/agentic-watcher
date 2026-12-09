import Foundation
import XCTest
@testable import CopilotAgentsMonitoring

final class Pet3DInteractionChecksTests: XCTestCase {
    func testKeyboardSourcesUseOnlyElapsedQueryAndNoObservationSinks() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CopilotAgentsMonitoring/Pets/Pet3D")
        func code(_ file: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
                .replacingOccurrences(of: #"(?m)//.*$"#, with: "", options: .regularExpression)
        }
        let elapsedQuery = "CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)"
        let keyboardSource = "Pet3DKeyboardActivity.swift"
        XCTAssertEqual(try code(keyboardSource).components(separatedBy: elapsedQuery).count, 2)
        let keyboardSources = ["Pet3DKeyboardActivity.swift", "Pet3DReactionModel.swift", "Pet3DReactionDirector.swift"]
        let nativeBoundaries = ["Pet3DSection.swift", "Pet3DCoordinator.swift", "Pet3DPanel.swift",
                                "Pet3DSurface.swift", "Pet3DWebHost.swift"]
        // The panel and WebView handle mouse input; ban their key readers,
        // not legitimate mentions of the NSEvent type in mouse signatures.
        let keyReaders = #"\b(CGEvent|CGEventSource|CGEventTapCreate|AXIsProcessTrusted|CGRequestListenEventAccess|addGlobalMonitorForEvents|addLocalMonitorForEvents|keyCode|keyDown|keyUp|flagsChanged|charactersIgnoringModifiers|insertText|timestamp)\b|\.characters\b"#
        let logging = #"\b(NSLog|os_log\w*|os_signpost|Logger|OSLog|swift_log|print|debugPrint|dump|syslog|fprintf)\b|\.(?:log|debug|info|notice|warning|critical|fault)\s*\("#
        let storage = #"\b(UserDefaults|AppStorage|NSUbiquitousKeyValueStore|FileManager|FileHandle|NSFileHandle|NSKeyedArchiver|ModelContext|NSManagedObjectContext|sqlite3_open\w*|HTTPCookieStorage)\b|\.(?:write|writeToFile)\s*\("#
        let network = #"\b(URLSession|URLRequest|NSURLConnection|NWConnection|NWListener|CFSocket|CFStream|URLProtocol|URLCache|socket|loadHTMLString|loadFileURL|loadSimulatedRequest)\b|\b(?:sendto|sendmsg|connect)\s*\(|NSWorkspace\.shared\.open\s*\("#
        for file in keyboardSources + nativeBoundaries {
            let source = try code(file)
            // Only the single approved elapsed query is exempt from the key-reader guard.
            let noElapsedQuery = file == keyboardSource ? source.replacingOccurrences(of: elapsedQuery, with: "") : source
            func reject(_ pattern: String, _ sink: String, in code: String) {
                if let range = code.range(of: pattern, options: .regularExpression) {
                    XCTFail("\(file) has \(sink): \(code[range])")
                }
            }
            reject(keyReaders, "a key-event reader", in: noElapsedQuery)
            if keyboardSources.contains(file) { reject(#"\bNSEvent\b"#, "a raw event API", in: source) }
            reject(logging, "a native log sink", in: source)
            reject(storage, "a native persistence sink", in: source)
            // Only WebHost's one local startup request is allowed; the headless
            // request recorder and scheme tests separately check where it goes.
            let noStartupRequest = file == "Pet3DWebHost.swift"
                ? source.replacingOccurrences(of: "webView.load(URLRequest(url: url))", with: "") : source
            reject(network, "a native network sink", in: noStartupRequest)
        }
        let host = try code("Pet3DWebHost.swift")
        XCTAssertEqual(host.components(separatedBy: "websiteDataStore").count, 2)
        XCTAssertTrue(host.contains("configuration.websiteDataStore = .nonPersistent()"))
        XCTAssertTrue(host.contains("configuration.preferences.isFraudulentWebsiteWarningEnabled = false"))
        XCTAssertEqual(host.components(separatedBy: "webView.load(").count, 2, "Only the local startup load is allowed")
        XCTAssertTrue(host.contains("guard let url = Pet3DScheme.startURL"))
        XCTAssertTrue(host.contains("webView.load(URLRequest(url: url))"))
    }

    func testProductionInteractionAndWebHostPoliciesWithoutWindowsOrWebKit() throws {
        try Self.runProductionInteractionChecks()
    }

    static func runProductionInteractionChecks(selectedSpecies: Pet3DSpecies? = nil) throws {
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Pets/Pet3D")
        let panel = try String(contentsOf: sources.appendingPathComponent("Pet3DPanel.swift"), encoding: .utf8)
        let surface = try String(contentsOf: sources.appendingPathComponent("Pet3DSurface.swift"), encoding: .utf8)
        let host = try String(contentsOf: sources.appendingPathComponent("Pet3DWebHost.swift"), encoding: .utf8)
        let model = try String(contentsOf: sources.appendingPathComponent("Pet3DReactionModel.swift"), encoding: .utf8)
        let director = try String(contentsOf: sources.appendingPathComponent("Pet3DReactionDirector.swift"), encoding: .utf8)
        let coordinator = try String(contentsOf: sources.appendingPathComponent("Pet3DCoordinator.swift"), encoding: .utf8)
        let fixtureSource = try String(contentsOf: package.appendingPathComponent(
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
        let panelTypes = try section(panel, from: "    struct Press:", to: "    override var canBecomeKey:")
        let pressMarker = "    // Production press state is inserted here.\n"
        XCTAssertTrue(fixtureSource.contains(pressMarker))
        let fixtures = fixtureSource.replacingOccurrences(of: pressMarker, with: String(panelTypes))
        let panelEvents = try section(panel, from: "    override func sendEvent(", to: "\n}\n\n/// Polls")
        let activity = try section(surface, from: "    func setActive(_ value:", to: "    func setReducedMotion(")
        let receive = try section(surface, from: "    func webHost(_ host: Pet3DWebHost, didReceive message:", to: "    func webHost(_ host: Pet3DWebHost, didFail")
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
        XCTAssertTrue(hostSend.contains("Date().timeIntervalSince1970"), "The harness must inject the actual dispatch clock")
        let commands = try section(model, from: "enum Pet3DPose:", to: "// MARK: - Verified watcher facts")
        let reactionsModel = try XCTUnwrap(model.range(of: "// MARK: - Cue arbitration"))
        let reactionInputs = try section(director, from: "protocol Pet3DReactionHost", to: "    /// The live app objects")
        let reactionDirector = try XCTUnwrap(director.range(of: "@MainActor\nfinal class Pet3DReactionDirector"))
        let cancellable = try section(coordinator, from: "@MainActor\nprotocol Pet3DCancellable", to: "/// Everything the coordinator")
        let reactionHost = try XCTUnwrap(coordinator.range(of: "extension Pet3DCoordinator: Pet3DReactionHost"))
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
        \(model[reactionsModel.lowerBound...])
        \(cancellable)
        @MainActor
        \(reactionInputs)
        }
        \(director[reactionDirector.lowerBound...])
        \(coordinator[reactionHost.lowerBound...])
        \(panel[router.lowerBound...])
        extension Pet3DPanel {
        \(panelEvents
            .replacingOccurrences(of: "override func", with: "func")
            .replacingOccurrences(of: "NSEvent.mouseLocation", with: "eventMouse")
            .replacingOccurrences(of: "super.sendEvent(event)", with: "recordUnhandledEvent(event)"))
        }
        extension HeadlessPet3DSurface {
        \(activity)
        \(receive)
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
        \(hostSend.replacingOccurrences(of: "Date().timeIntervalSince1970", with: "bridgeWallClock()"))
        }
        """.write(to: probeSource, atomically: true, encoding: .utf8)
        let binary = root.appendingPathComponent("pet3d-interaction-checks")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = [
            "swiftc", "-Onone", sources.appendingPathComponent("Pet3DModel.swift").path,
            sources.appendingPathComponent("Pet3DResources.swift").path,
            sources.appendingPathComponent("Pet3DKeyboardActivity.swift").path, probeSource.path,
            "-o", binary.path,
        ]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, "Actual production interaction logic must compile")
        guard compiler.terminationStatus == 0 else { return }

        func run(_ arguments: [String]) throws -> Int32 {
            let checks = Process()
            checks.executableURL = binary
            checks.arguments = arguments
            try checks.run()
            checks.waitUntilExit()
            return checks.terminationStatus
        }
        if let selectedSpecies {
            let status = try run([selectedSpecies.rawValue, package.appendingPathComponent(
                "Tests/Pet3DRendererTests/native-interaction-fixture.mjs"
            ).path])
            if status == 77 { throw XCTSkip("Node is not available for the native-to-renderer fixture") }
            XCTAssertEqual(status, 0, "Headless native-to-renderer checks failed; see assertion output")
        } else {
            XCTAssertEqual(try run([]), 0, "Headless 3D interaction checks failed; see assertion output")
        }
    }
}
