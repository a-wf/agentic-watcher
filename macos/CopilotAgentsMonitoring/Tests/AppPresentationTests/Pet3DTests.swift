import AppKit
import CAMCore
import CoreGraphics
import Foundation
import SwiftUI
import XCTest
@testable import CopilotAgentsMonitoring

// Headless: no AppDelegate, WKWebView, NSPanel, real system notifications, or transport.
final class Pet3DTests: XCTestCase {
    @MainActor
    func testSpeciesLabelsResolveInEnglishAndSimplifiedChinese() {
        let labels: [(Pet3DSpecies, String, String)] = [
            (.cat, "Cat", "猫"), (.dog, "Dog", "狗"), (.dragon, "Dragon", "龙"),
            (.wolf, "Wolf", "狼"), (.tiger, "Tiger", "老虎"), (.spider, "Spider", "蜘蛛"),
            (.owl, "Owl", "猫头鹰"),
        ]
        XCTAssertEqual(Set(labels.map(\.0)), Set(Pet3DSpecies.allCases))
        let previous = Localization.language
        defer { Localization.language = previous }
        Localization.language = .english
        for (species, english, _) in labels {
            XCTAssertEqual(L(species.label), english)
        }
        Localization.language = .simplifiedChinese
        for (species, _, chinese) in labels {
            XCTAssertEqual(L(species.label), chinese)
        }
    }

    @MainActor
    func testProductionPickerBindingCarriesOwlThroughSurfaceRequestIntoRendererAndRoutesMeshHits() async throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = package.appendingPathComponent("Sources/CopilotAgentsMonitoring/Pets/Pet3D")
        func compact(_ file: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
                .filter { !$0.isWhitespace }
        }
        XCTAssertTrue(try compact("Pet3DSection.swift").contains(#"""
            Picker(L("3Dpetspecies"),selection:Binding(get:{coordinator.species},set:{coordinator.selectSpecies($0)})){
            ForEach(Pet3DSpecies.allCases,id:\.self){speciesinText(verbatim:L(species.label)).tag(species)}}
            """#.filter { !$0.isWhitespace }),
            "The real picker uses the coordinator binding and tags every typed species")
        XCTAssertTrue(try compact("Pet3DCoordinator.swift").contains("Pet3DWindowSurface.make(request:request,delegate:delegate)"))
        XCTAssertTrue(try compact("Pet3DSurface.swift").contains("payload:request.payload,species:request.species"),
                      "The real surface must pass the same request's species to WebHost")

        let h = Pet3DLifecycleHarness()
        let coordinator = h.makeCoordinator()
        defer { coordinator.shutdown(); Task { await h.loader.finishPending() } }
        // Exercise the same binding callbacks on the real coordinator, but
        // no SwiftUI hierarchy is mounted and no native windows are made.
        let selection = Binding(get: { coordinator.species }, set: { coordinator.selectSpecies($0) })
        XCTAssertEqual(selection.wrappedValue, .cat)
        coordinator.show()
        try await waitUntil { await h.loader.started == 1 }
        try await h.loader.complete(1, .success(.init(files: [:])))
        try await waitUntil { h.surfaces.count == 1 }
        let cat = try XCTUnwrap(h.surfaces.first)
        coordinator.surfaceDidBecomeReady(generation: cat.request.generation)

        selection.wrappedValue = .owl
        XCTAssertEqual(selection.wrappedValue, .owl)
        try await waitUntil { await h.loader.started == 2 }
        try await h.loader.complete(2, .success(.init(files: [:])))
        try await waitUntil { h.surfaces.count == 2 }
        let owl = try XCTUnwrap(h.surfaces.last)
        XCTAssertEqual(owl.request.species, .owl)
        XCTAssertEqual(cat.closes, 1)

        try Pet3DInteractionChecksTests.runProductionInteractionChecks(selectedSpecies: owl.request.species)
    }

    @MainActor
    func testKeyboardStatusAndHelpDiscloseOptOutTailAndPageTimingInBothLanguages() throws {
        // The SwiftUI view is not mounted: resolve the actual localized .help key
        // rather than testing a duplicate English lookup that the UI may not use.
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Pets/Pet3D/Pet3DSection.swift"
        ), encoding: .utf8)
        let toggle = try XCTUnwrap(source.range(of: "private struct Pet3DKeyboardActivityToggle"))
        let helpStart = try XCTUnwrap(source.range(of: #".help(L(""#, range: toggle.upperBound..<source.endIndex))
        let helpEnd = try XCTUnwrap(source.range(of: #""))"#, range: helpStart.upperBound..<source.endIndex))
        let helpKey = String(source[helpStart.upperBound..<helpEnd.lowerBound])
        let previous = Localization.language
        defer { Localization.language = previous }

        func require(_ text: String, concepts: [String], in field: String) {
            for concept in concepts {
                XCTAssertTrue(text.localizedCaseInsensitiveContains(concept), "\(field) should disclose \(concept): \(text)")
            }
        }

        Localization.language = .english
        require(L(Pet3DKeyboardStatus.listening.message),
                concepts: ["this session", "keys and text are never read, kept or sent",
                           "turn this off", "already on its way", "up to 0.8 seconds"],
                in: "English On status")
        require(L(helpKey),
                concepts: ["this session only", "which keys and any text are never read, kept or sent",
                           "own page only its remaining life and expiry time", "roughly when a key press was noticed",
                           "kept in memory", "never saved or sent anywhere else"],
                in: "English tooltip")

        Localization.language = .simplifiedChinese
        require(L(Pet3DKeyboardStatus.listening.message),
                concepts: ["本次会话", "绝不会读取、保存或发送按键和文字",
                           "关闭此选项后", "已在传递中", "最多 0.8 秒"],
                in: "Simplified Chinese On status")
        require(L(helpKey),
                concepts: ["仅在本次会话", "绝不会读取、保存或发送具体按键或任何文字",
                           "只会把其剩余时长和到期时间", "大致看出何时察觉到按键",
                           "自己的页面", "仅保存在内存中", "绝不会保存或发送到其他任何地方"],
                in: "Simplified Chinese tooltip")
    }

    @MainActor
    func testHideDuringLoadDiscardsLateCompletionAndOldCallbacks() async throws {
        let h = Pet3DLifecycleHarness()
        let cat = h.makeCoordinator()
        defer { cat.shutdown(); Task { await h.loader.finishPending() } }

        XCTAssertEqual(cat.state, .hidden)
        XCTAssertFalse(cat.state.isRequested)
        XCTAssertTrue(h.timeouts.isEmpty)
        let startupLoads = await h.loader.started
        XCTAssertEqual(startupLoads, 0)

        cat.setShown(true)
        try await waitUntil { await h.loader.started == 1 }
        let abandonedGeneration = cat.generation
        let abandonedTimeout = try XCTUnwrap(h.timeouts.first)
        cat.setShown(true)
        XCTAssertEqual(h.timeouts.count, 1, "Repeated Show must not start another load")
        cat.setShown(false)
        XCTAssertEqual(cat.state, .hidden)
        XCTAssertTrue(abandonedTimeout.cancelled)
        XCTAssertTrue(h.surfaces.isEmpty)

        cat.setShown(true)
        try await waitUntil { await h.loader.started == 2 }
        let current = cat.generation
        try await h.loader.complete(1, .success(.init(files: ["index.html": Data([1])])))
        let expected = Pet3DResourcePayload(files: ["index.html": Data([2])])
        try await h.loader.complete(2, .success(expected))
        try await waitUntil { h.surfaces.count == 1 }
        let surface = try XCTUnwrap(h.surfaces.first)
        XCTAssertEqual(surface.request.payload, expected, "Only the new attempt may create a surface")
        XCTAssertEqual(surface.starts, 1)

        abandonedTimeout.fire()
        cat.surfaceDidBecomeReady(generation: abandonedGeneration)
        cat.surfaceDidFail(generation: abandonedGeneration, failure: .contentProcessEnded)
        XCTAssertEqual(cat.state, .loading, "The new surface still has to pass its own readiness check")
        XCTAssertFalse(cat.isActive)

        cat.surfaceDidBecomeReady(generation: current)
        XCTAssertEqual(cat.state, .shown)
        XCTAssertEqual(surface.activity.last, true)
        cat.setShown(false)
        cat.surfaceDidBecomeReady(generation: current)
        XCTAssertEqual(cat.state, .hidden)
        XCTAssertEqual(surface.activity.last, false)
        XCTAssertEqual(surface.closes, 1)

        let newSession = h.makeCoordinator()
        defer { newSession.shutdown() }
        XCTAssertEqual(newSession.state, .hidden)
        XCTAssertNil(newSession.lastOrigin)
    }

    @MainActor
    func testTimeoutClosesSurfaceAndExplicitRetryRestoresOnlySessionPlacement() async throws {
        let h = Pet3DLifecycleHarness()
        let cat = h.makeCoordinator()
        defer { cat.shutdown(); Task { await h.loader.finishPending() } }
        let payload = Pet3DResourcePayload(files: [:])

        cat.show()
        try await waitUntil { await h.loader.started == 1 }
        try await h.loader.complete(1, .success(payload))
        try await waitUntil { h.surfaces.count == 1 }
        let first = try XCTUnwrap(h.surfaces.first)
        let remembered = CGPoint(x: -365, y: 48)
        first.currentOrigin = remembered
        XCTAssertNil(first.request.origin)
        try XCTUnwrap(h.timeouts.first).fire()
        XCTAssertEqual(cat.state, .failed(.loadTimedOut))
        XCTAssertEqual(first.closes, 1)
        cat.surfaceDidBecomeReady(generation: first.request.generation)
        XCTAssertEqual(cat.state, .failed(.loadTimedOut))
        XCTAssertEqual(h.timeouts.count, 1, "Failure must not retry automatically")

        cat.retry()
        cat.retry()
        XCTAssertEqual(h.timeouts.count, 2, "One attempt per retry from a failure")
        try await waitUntil { await h.loader.started == 2 }
        try await h.loader.complete(2, .success(payload))
        try await waitUntil { h.surfaces.count == 2 }
        let second = try XCTUnwrap(h.surfaces.last)
        XCTAssertEqual(second.request.origin, remembered)
        cat.surfaceDidBecomeReady(generation: second.request.generation)
        XCTAssertEqual(second.activity.last, true)
        XCTAssertTrue(try XCTUnwrap(h.timeouts.last).cancelled)

        h.workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertEqual(second.activity.last, false)
        cat.surfaceVisibilityChanged(generation: second.request.generation, visible: false)
        h.workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertEqual(second.activity.last, false, "An occluded surface remains inactive on wake")
        cat.surfaceVisibilityChanged(generation: second.request.generation, visible: true)
        XCTAssertEqual(second.activity.last, true)

        cat.surfaceDidFail(generation: second.request.generation, failure: .contentProcessEnded)
        XCTAssertEqual(cat.state, .failed(.contentProcessEnded))
        XCTAssertEqual(second.activity.last, false)
        XCTAssertEqual(second.closes, 1)
        cat.shutdown()
        cat.setShown(true)
        XCTAssertEqual(cat.state, .hidden)
        XCTAssertEqual(h.timeouts.count, 2, "Shut down is final")
    }

    @MainActor
    func testHiddenAndFailedSelectionsDeferLoadingAndResetNextSession() async throws {
        let h = Pet3DLifecycleHarness()
        let pet = h.makeCoordinator()
        defer { pet.shutdown(); Task { await h.loader.finishPending() } }

        XCTAssertEqual(pet.species, .cat)
        let hiddenGeneration = pet.generation
        pet.selectSpecies(.dog)
        XCTAssertEqual(pet.species, .dog)
        XCTAssertEqual(pet.state, .hidden)
        XCTAssertEqual(pet.generation, hiddenGeneration)
        XCTAssertTrue(h.timeouts.isEmpty)

        pet.show()
        try await waitUntil { await h.loader.started == 1 }
        try await h.loader.complete(1, .success(.init(files: [:])))
        try await waitUntil { h.surfaces.count == 1 }
        let dog = try XCTUnwrap(h.surfaces.first)
        XCTAssertEqual(dog.request.species, .dog)
        pet.surfaceDidFail(generation: dog.request.generation, failure: .pageError)
        let failedGeneration = pet.generation

        pet.selectSpecies(.dragon)
        pet.selectSpecies(.dragon)
        XCTAssertEqual(pet.species, .dragon)
        XCTAssertEqual(pet.state, .failed(.pageError))
        XCTAssertEqual(pet.generation, failedGeneration)
        XCTAssertEqual(h.timeouts.count, 1, "Selection alone must not retry")
        XCTAssertEqual(h.surfaces.count, 1)

        pet.retry()
        try await waitUntil { await h.loader.started == 2 }
        try await h.loader.complete(2, .success(.init(files: [:])))
        try await waitUntil { h.surfaces.count == 2 }
        XCTAssertEqual(h.surfaces.last?.request.species, .dragon)

        let newSession = h.makeCoordinator()
        defer { newSession.shutdown() }
        XCTAssertEqual(newSession.species, .cat)
        XCTAssertEqual(newSession.state, .hidden)
    }

    @MainActor
    func testRapidLoadingSelectionsIgnoreSupersededResourcesAndPageCallbacks() async throws {
        let h = Pet3DLifecycleHarness()
        let pet = h.makeCoordinator()
        defer { pet.shutdown(); Task { await h.loader.finishPending() } }

        pet.show()
        try await waitUntil { await h.loader.started == 1 }
        let catGeneration = pet.generation
        pet.selectSpecies(.wolf)
        try await waitUntil { await h.loader.started == 2 }
        try await h.loader.complete(2, .success(.init(files: [:])))
        try await waitUntil { h.surfaces.count == 1 }
        let wolf = try XCTUnwrap(h.surfaces.first)
        XCTAssertEqual(wolf.request.species, .wolf)
        XCTAssertEqual(pet.state, .loading, "The page has not signalled readiness yet")

        let origin = CGPoint(x: -380, y: 46)
        wolf.currentOrigin = origin
        pet.selectSpecies(.spider)
        let spiderGeneration = pet.generation
        pet.selectSpecies(.spider)
        XCTAssertEqual(pet.generation, spiderGeneration, "Same species must not replace a loading page")
        XCTAssertEqual(h.timeouts.count, 3)
        XCTAssertEqual(wolf.closes, 1)
        XCTAssertEqual(wolf.activity.last, false)

        try await waitUntil { await h.loader.started == 3 }
        try await h.loader.complete(1, .success(.init(files: ["index.html": Data([1])])))
        let payload = Pet3DResourcePayload(files: ["index.html": Data([3])])
        try await h.loader.complete(3, .success(payload))
        try await waitUntil { h.surfaces.count == 2 }
        let spider = try XCTUnwrap(h.surfaces.last)
        XCTAssertEqual(spider.request.generation, spiderGeneration)
        XCTAssertEqual(spider.request.species, .spider)
        XCTAssertEqual(spider.request.payload, payload)
        XCTAssertEqual(spider.request.origin, origin)

        for (generation, timeout) in zip([catGeneration, wolf.request.generation], h.timeouts.prefix(2)) {
            XCTAssertTrue(timeout.cancelled)
            timeout.fire()
            pet.surfaceDidBecomeReady(generation: generation)
            pet.surfaceDidFail(generation: generation, failure: .contentProcessEnded)
        }
        XCTAssertEqual(pet.state, .loading)
        XCTAssertEqual(spider.starts, 1)
        XCTAssertEqual(spider.closes, 0)
        pet.surfaceDidBecomeReady(generation: spiderGeneration)
        pet.surfaceVisibilityChanged(generation: wolf.request.generation, visible: false)
        XCTAssertEqual(pet.state, .shown)
        XCTAssertTrue(pet.isActive, "An abandoned page cannot occlude the replacement")
    }

    @MainActor
    func testShownSpeciesReplacementReusesValidOriginAndSameChoiceDoesNotReload() async throws {
        let h = Pet3DLifecycleHarness()
        let pet = h.makeCoordinator()
        defer { pet.shutdown(); Task { await h.loader.finishPending() } }
        let payload = Pet3DResourcePayload(files: [:])

        pet.show()
        try await waitUntil { await h.loader.started == 1 }
        try await h.loader.complete(1, .success(payload))
        try await waitUntil { h.surfaces.count == 1 }
        let cat = try XCTUnwrap(h.surfaces.first)
        XCTAssertEqual(cat.request.species, .cat)
        pet.surfaceDidBecomeReady(generation: cat.request.generation)

        let origin = CGPoint(x: -650, y: -34)
        cat.currentOrigin = origin
        pet.selectSpecies(.cat)
        XCTAssertEqual(pet.state, .shown)
        XCTAssertEqual(pet.generation, cat.request.generation)
        XCTAssertEqual(h.timeouts.count, 1)
        XCTAssertEqual(cat.closes, 0)

        pet.selectSpecies(.tiger)
        XCTAssertEqual(pet.state, .loading)
        XCTAssertEqual(cat.closes, 1)
        XCTAssertEqual(cat.activity.last, false)
        try await waitUntil { await h.loader.started == 2 }
        try await h.loader.complete(2, .success(payload))
        try await waitUntil { h.surfaces.count == 2 }
        let tiger = try XCTUnwrap(h.surfaces.last)
        XCTAssertEqual(tiger.request.species, .tiger)
        XCTAssertEqual(tiger.request.origin, origin)
        pet.surfaceDidBecomeReady(generation: tiger.request.generation)

        tiger.currentOrigin = CGPoint(x: CGFloat.nan, y: 20)
        pet.selectSpecies(.dog)
        try await waitUntil { await h.loader.started == 3 }
        try await h.loader.complete(3, .success(payload))
        try await waitUntil { h.surfaces.count == 3 }
        let dog = try XCTUnwrap(h.surfaces.last)
        XCTAssertEqual(dog.request.species, .dog)
        XCTAssertEqual(dog.request.origin, origin, "A nonfinite origin must not displace the last valid origin")
        XCTAssertEqual(tiger.closes, 1)
        pet.surfaceDidBecomeReady(generation: dog.request.generation)
        XCTAssertEqual(pet.state, .shown)
        XCTAssertEqual(dog.activity.last, true)
    }

    func testHitGeometryRoutesOnlyFreshSizeMatchedSilhouette() throws {
        let fields: [String: Any] = ["type": "hit", "seq": 1, "w": 240, "h": 200, "c": [34, 41, 8]]
        guard case .hit(let geometry) = try Pet3DMessageParser.parse(fields, now: 10).get() else {
            return XCTFail("Expected projected hit geometry")
        }
        for (key, value, reason) in [
            ("seq", true as Any, "seq"),
            ("w", Double.nan as Any, "viewport"),
            ("c", [34, 41] as Any, "circles"),
            ("c", Array(repeating: 1, count: 3 * 65) as Any, "circles"),
            ("c", [34, 41, -1] as Any, "circle"),
        ] {
            var malformed = fields
            malformed[key] = value
            XCTAssertEqual(Pet3DMessageParser.parse(malformed, now: 10), .failure(.malformed(reason)))
        }
        let panel = CGRect(x: -500, y: 30, width: 240, height: 200)
        let point = Pet3DHitTester.cssPoint(screenPoint: CGPoint(x: -466, y: 189), panelFrame: panel)
        XCTAssertEqual(point, CGPoint(x: 34, y: 41), "CSS and screen origins are on opposite vertical edges")
        func decision(_ p: CGPoint, at time: TimeInterval = 10.10, size: CGSize = CGSize(width: 240, height: 200))
            -> Pet3DHitDecision {
            Pet3DHitTester.decide(point: p, viewSize: size, geometry: geometry, now: time)
        }
        XCTAssertEqual(decision(point), .hit)
        XCTAssertEqual(decision(CGPoint(x: 4, y: 4)), .miss)
        XCTAssertEqual(decision(CGPoint(x: 240, y: 41)), .outsideView)
        XCTAssertEqual(decision(point, at: 10.26), .stale)
        XCTAssertEqual(decision(point, size: CGSize(width: 220, height: 200)), .sizeMismatch)
        XCTAssertEqual(Pet3DHitTester.decide(point: point, viewSize: panel.size, geometry: nil, now: 10), .noGeometry)
    }

    func testPanelSizeUsesWiderViewportForPaintedSpeciesOnly() {
        let legacySize = CGSize(width: 240, height: 200)
        XCTAssertEqual(Pet3DPlacement.panelSize, legacySize)
        for species in Pet3DSpecies.allCases {
            let expected = species.rendersPainted ? CGSize(width: 420, height: 220) : legacySize
            XCTAssertEqual(Pet3DPlacement.panelSize(for: species), expected, species.rawValue)
        }
    }

    func testPlacementUsesVisibleFrameAndFallsBackWhenDisplayIsMissing() {
        let primary = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let left = CGRect(x: -900, y: -120, width: 900, height: 700)
        let leftUsable = CGRect(x: -870, y: -90, width: 870, height: 640)
        let displays = [(frame: primary, visibleFrame: primary), (frame: left, visibleFrame: leftUsable)]
        let size = Pet3DPlacement.panelSize
        let onLeft = CGRect(origin: CGPoint(x: -420, y: 80), size: size)
        XCTAssertEqual(Pet3DPlacement.visibleFrame(for: onLeft, displays: displays), leftUsable)
        XCTAssertEqual(Pet3DPlacement.defaultOrigin(visibleFrame: leftUsable), CGPoint(x: -846, y: -66))
        let offScreen = CGRect(origin: CGPoint(x: -1600, y: 1100), size: size)
        XCTAssertEqual(Pet3DPlacement.visibleFrame(for: offScreen, displays: displays), primary)
        XCTAssertNil(Pet3DPlacement.visibleFrame(for: onLeft, displays: []))
        XCTAssertEqual(
            Pet3DPlacement.clampedOrigin(offScreen.origin, size: size, visibleFrame: primary),
            CGPoint(x: 0, y: 600)
        )
    }

    func testTransparencyProbeRejectsOneOpaqueCornerOrUnsampleableImage() throws {
        let width = 32, height = 24
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 12, y: 9, width: 8, height: 6)) // Visible cat, no covered corners.
        func sample() throws -> [UInt8] {
            try XCTUnwrap(Pet3DTransparencyProbe.alphas(of: XCTUnwrap(context.makeImage())))
        }
        let transparent = try sample()
        XCTAssertEqual(transparent, [0, 0, 0, 0])
        XCTAssertEqual(Pet3DTransparencyProbe.verdict(alphas: transparent), .transparent)

        context.fill(CGRect(x: 3, y: 3, width: 4, height: 4))
        let oneOpaqueCorner = try sample()
        XCTAssertEqual(oneOpaqueCorner.sorted(), [0, 0, 0, 255])
        XCTAssertEqual(Pet3DTransparencyProbe.verdict(alphas: oneOpaqueCorner), .opaque)

        let small = try XCTUnwrap(context.makeImage()?.cropping(to: CGRect(x: 0, y: 0, width: 4, height: 4)))
        let unsampleable = Pet3DTransparencyProbe.alphas(of: small)
        XCTAssertNil(unsampleable)
        XCTAssertEqual(Pet3DTransparencyProbe.verdict(alphas: unsampleable ?? []), .unknown)
    }

    @MainActor
    private func waitUntil(
        file: StaticString = #filePath, line: UInt = #line, _ condition: @MainActor () async -> Bool
    ) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Headless 3D lifecycle did not settle", file: file, line: line)
        throw WaitError.unsettled
    }

    private enum WaitError: Error { case unsettled }
}

private actor Pet3DTestResourceGate {
    typealias Outcome = Result<Pet3DResourcePayload, Pet3DFailure>
    private var waiters: [Int: CheckedContinuation<Outcome, Never>] = [:]
    private var closed = false
    private(set) var started = 0

    func load() async -> Outcome {
        guard !closed else { return .failure(.resourcesMissing) }
        started += 1
        return await withCheckedContinuation { waiters[started] = $0 }
    }

    func complete(_ attempt: Int, _ outcome: Outcome) throws {
        try XCTUnwrap(waiters.removeValue(forKey: attempt), "Attempt \(attempt) is not waiting").resume(returning: outcome)
    }

    func finishPending() {
        closed = true
        waiters.values.forEach { $0.resume(returning: .failure(.resourcesMissing)) }
        waiters.removeAll()
    }
}

@MainActor
final class Pet3DManualTimeout: Pet3DCancellable {
    private let action: @MainActor () -> Void
    private(set) var cancelled = false

    init(_ action: @escaping @MainActor () -> Void) { self.action = action }
    func cancel() { cancelled = true }
    func fire() { action() } // Intentionally permits delivery after cancellation.
}

@MainActor
private final class Pet3DTestSurface: Pet3DSurface {
    let request: Pet3DSurfaceRequest
    let isVisibleOnScreen = true
    var currentOrigin: CGPoint?
    private(set) var starts = 0
    private(set) var closes = 0
    private(set) var activity: [Bool] = []

    init(_ request: Pet3DSurfaceRequest) { self.request = request }
    func start() { starts += 1 }
    func close() { closes += 1 }
    func setActive(_ active: Bool) { activity.append(active) }
    func setReducedMotion(_ reduced: Bool) {}
}

@MainActor
private final class Pet3DLifecycleHarness {
    let loader = Pet3DTestResourceGate()
    let workspace = NotificationCenter()
    private(set) var surfaces: [Pet3DTestSurface] = []
    private(set) var timeouts: [Pet3DManualTimeout] = []

    func makeCoordinator() -> Pet3DCoordinator {
        Pet3DCoordinator(environment: Pet3DEnvironment(
            loadResources: { [loader] in await loader.load() },
            makeSurface: { [unowned self] request, _ in
                let surface = Pet3DTestSurface(request)
                surfaces.append(surface)
                return .success(surface)
            },
            reduceMotion: { false },
            workspaceCenter: workspace,
            schedule: { [unowned self] _, action in
                let timeout = Pet3DManualTimeout(action)
                timeouts.append(timeout)
                return timeout
            }
        ))
    }
}
