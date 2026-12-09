import AppKit
import Foundation
import QuartzCore
import WebKit
import XCTest
@testable import CopilotAgentsMonitoring

final class Pet3DResourceTests: XCTestCase {
    private let bundleName = "CopilotAgentsMonitoring_CopilotAgentsMonitoring.bundle"

    func testSwiftPMCopiesPageScriptsAndVendorLicenseInLoadableBundle() throws {
        let directory = try builtResources()
        let payload = try Pet3DResourceLoader.load(directory: directory).get()
        let assets: Set<String> = [
            "index.html", "pet3d.css", "pet3d.js", "pet3d-rigs.js", "vendor/three.module.js", "vendor/three.core.js",
            "pet-boot.js", "pet25d.js", "pet25d-page.js",
            "pet25d-cat-rigs.js", "pet25d-cat-walk.js", "pet25d-cat-trans.js", "pet25d-cat-totype.js",
        ]
        XCTAssertEqual(Set(payload.files.keys), assets)
        let files = try XCTUnwrap(FileManager.default.enumerator(atPath: directory.path))
        XCTAssertEqual(Set(files.compactMap { $0 as? String }), assets.union(["vendor", "vendor/LICENSE"]))
        XCTAssertFalse(try Data(contentsOf: directory.appendingPathComponent("vendor/LICENSE")).isEmpty)
    }

    func testPaintedModulesLoadWithinResourceBudget() throws {
        let payload = try Pet3DResourceLoader.load(directory: builtResources()).get()
        let budgets: [(files: [String], kibibytes: Int)] = [
            (["pet-boot.js", "pet25d.js", "pet25d-page.js"], 256),
            (["pet25d-cat-walk.js", "pet25d-cat-trans.js", "pet25d-cat-totype.js"], 512),
            (["pet25d-cat-rigs.js"], 1536),
        ]
        for (files, kibibytes) in budgets {
            for path in files {
                let entry = try XCTUnwrap(Pet3DResourceManifest.file(forURLPath: "/\(path)"))
                let data = try XCTUnwrap(payload.data(for: entry))
                XCTAssertFalse(data.isEmpty, path)
                XCTAssertLessThanOrEqual(data.count, entry.maxBytes, path)
                XCTAssertLessThanOrEqual(entry.maxBytes, kibibytes * 1024, path)
            }
        }
        XCTAssertLessThanOrEqual(payload.files.values.reduce(0) { $0 + $1.count }, 8 * 1024 * 1024)
    }

    func testBootPageKeepsOfflineContentSecurityPolicy() throws {
        let payload = try Pet3DResourceLoader.load(directory: builtResources()).get()
        let url = try XCTUnwrap(Pet3DScheme.startURL)
        let (response, body) = try Pet3DScheme.response(for: URLRequest(url: url), payload: payload).get()
        let html = try XCTUnwrap(String(data: body, encoding: .utf8))
        XCTAssertTrue(html.contains(#"<script type="module" src="pet-boot.js"></script>"#))
        XCTAssertFalse(html.contains(#"src="pet3d.js""#), "The boot module chooses the renderer")

        let meta = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'none'; connect-src 'none'; "
            + "font-src 'none'; media-src 'none'; object-src 'none'; frame-src 'none'; child-src 'none'; "
            + "worker-src 'none'; manifest-src 'none'; base-uri 'none'; form-action 'none'"
        XCTAssertTrue(html.contains("<meta http-equiv=\"Content-Security-Policy\" content=\"\(meta)\">"))
        XCTAssertEqual(
            response.value(forHTTPHeaderField: "Content-Security-Policy"),
            meta.replacingOccurrences(of: "; base-uri", with: "; frame-ancestors 'none'; base-uri")
        )
    }

    func testMissingTamperedOversizedAndLinkedResourcesAreRefused() throws {
        let fm = FileManager.default
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? fm.removeItem(at: root) }
        let copy = root.appendingPathComponent("Pet3D", isDirectory: true)
        XCTAssertEqual(Pet3DResourceLoader.load(directory: copy), .failure(.resourcesMissing))
        try fm.copyItem(at: builtResources(), to: copy)

        let rigs = copy.appendingPathComponent("pet3d-rigs.js")
        let rigsBytes = try Data(contentsOf: rigs)
        try fm.removeItem(at: rigs)
        XCTAssertEqual(Pet3DResourceLoader.load(directory: copy), .failure(.resourcesMissing))
        try rigsBytes.write(to: rigs)

        let module = copy.appendingPathComponent("vendor/three.module.js")
        let original = try Data(contentsOf: module)
        try fm.removeItem(at: module)
        XCTAssertEqual(Pet3DResourceLoader.load(directory: copy), .failure(.resourcesMissing))
        var changed = original
        changed[changed.startIndex] ^= 1 // Same size; only its pinned digest detects the change.
        try changed.write(to: module)
        XCTAssertEqual(Pet3DResourceLoader.load(directory: copy), .failure(.resourcesInvalid))

        try fm.removeItem(at: module)
        let outside = root.appendingPathComponent("outside.js")
        try original.write(to: outside)
        try fm.createSymbolicLink(at: module, withDestinationURL: outside)
        XCTAssertEqual(Pet3DResourceLoader.load(directory: copy), .failure(.resourcesInvalid))
        try fm.removeItem(at: module)
        try original.write(to: module)
        try Data(count: 65 * 1024).write(to: copy.appendingPathComponent("index.html"))
        XCTAssertEqual(Pet3DResourceLoader.load(directory: copy), .failure(.resourcesInvalid))
    }

    func testSchemeServesOnlyExactLocalAllowlistWithOfflinePolicy() throws {
        let document = Data("synthetic page".utf8)
        let script = Data("synthetic module".utf8)
        let rigs = Data("synthetic rigs module".utf8)
        let payload = Pet3DResourcePayload(files: [
            "index.html": document, "pet3d.js": script, "pet3d-rigs.js": rigs, "dog.js": script,
        ])
        func request(_ url: String, method: String = "GET") throws -> URLRequest {
            var request = URLRequest(url: try XCTUnwrap(URL(string: url)))
            request.httpMethod = method
            return request
        }
        let (documentResponse, documentBody) = try Pet3DScheme.response(
            for: request("pet3d://app/index.html"), payload: payload
        ).get()
        XCTAssertEqual(documentResponse.statusCode, 200)
        XCTAssertEqual(documentBody, document)
        let policy = try XCTUnwrap(documentResponse.value(forHTTPHeaderField: "Content-Security-Policy"))
        XCTAssertTrue(policy.contains("default-src 'none'"))
        XCTAssertTrue(policy.contains("connect-src 'none'"))
        XCTAssertTrue(policy.contains("script-src 'self'"))
        let (scriptResponse, scriptBody) = try Pet3DScheme.response(
            for: request("pet3d://app/pet3d.js"), payload: payload
        ).get()
        XCTAssertEqual(scriptBody, script)
        XCTAssertEqual(scriptResponse.mimeType, "text/javascript")
        XCTAssertEqual(scriptResponse.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "pet3d://app")
        let (rigsResponse, rigsBody) = try Pet3DScheme.response(
            for: request("pet3d://app/pet3d-rigs.js"), payload: payload
        ).get()
        XCTAssertEqual(rigsBody, rigs)
        XCTAssertEqual(rigsResponse.mimeType, "text/javascript")
        XCTAssertEqual(rigsResponse.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "pet3d://app")

        let cases: [(String, String, Pet3DScheme.Rejection)] = [
            ("https://app/index.html", "GET", .foreignOrigin),
            ("pet3d://foreign/index.html", "GET", .foreignOrigin),
            ("pet3d://user@app/index.html", "GET", .foreignOrigin),
            ("pet3d://app:80/index.html", "GET", .foreignOrigin),
            ("pet3d://app/index.html?x", "GET", .foreignOrigin),
            ("pet3d://app/index.html#x", "GET", .foreignOrigin),
            ("pet3d://app/index.html", "POST", .method),
            ("pet3d://app/vendor/LICENSE", "GET", .notAllowlisted),
            ("pet3d://app/./pet3d.js", "GET", .notAllowlisted),
            ("pet3d://app/%69ndex.html", "GET", .notAllowlisted),
            ("pet3d://app/pet3d.js/", "GET", .notAllowlisted),
            ("pet3d://app/pet3d.css", "GET", .notLoaded),
            ("pet3d://app/index.html?species=dog", "GET", .foreignOrigin),
            ("pet3d://app/dog.js", "GET", .notAllowlisted),
            ("pet3d://app/pet3d%2Drigs.js", "GET", .notAllowlisted),
        ]
        for (url, method, expected) in cases {
            switch Pet3DScheme.response(for: try request(url, method: method), payload: payload) {
            case .failure(let reason): XCTAssertEqual(reason, expected, "\(method) \(url)")
            case .success: XCTFail("Expected \(expected), but served \(method) \(url)")
            }
        }
        XCTAssertFalse(Pet3DScheme.isStartURL(try XCTUnwrap(URL(string: "pet3d://app/%69ndex.html"))))
    }

    @MainActor
    func testWebKitBootsPaintedCatAndPublishesHitGeometry() async throws {
        try await withWebKitPet(species: .cat, canvasCount: 3) { host, probe in
            try await self.verifySnapshot(host, hit: XCTUnwrap(probe.hit), label: "cat idle", checkOverlap: true)
            try await self.verifyPublishedPaintedStates(host, probe: probe)
            try await self.verifyPaintedGeometry(host)
        }
    }

    @MainActor
    func testWebKitBootsProceduralDogAndPublishesHitGeometry() async throws {
        try await withWebKitPet(species: .dog, canvasCount: 1) { host, probe in
            try await self.verifySnapshot(host, hit: XCTUnwrap(probe.hit), label: "dog", checkOverlap: false)
        }
    }

    @MainActor
    func testWebKitAmbientStrollRespectsHoldAndReduceMotion() async throws {
        try await withWebKitPet(species: .cat, canvasCount: 3) { host, _ in
            try await self.checkPaintedPet(host, body: """
                const api = window.pet3dNative;
                const errors = [];
                const w = pet.size()[0];
                const step = () => window.stepPet3DTestFrames(1);
                function observe(count) {
                    const x = pet.x;
                    let drift = 0, requestedWalk = false, movedOnFoot = false;
                    for (let i = 0; i < count; ++i) {
                        const prev = pet.x;
                        step();
                        drift = Math.max(drift, Math.abs(pet.x - x) * w);
                        requestedWalk ||= pet.target().mode === 'walk';
                        movedOnFoot ||= pet.walkBlend > 0 && !pet.trans && pet.x !== prev;
                    }
                    return { drift, requestedWalk, movedOnFoot };
                }
                function until(check) {
                    for (let i = 0; i < 350; ++i) {
                        const prev = pet.x;
                        step();
                        if (check(prev)) return true;
                    }
                    return false;
                }
                const strolling = prev => pet.mode === 'walk' && !pet.trans && Math.abs(pet.x - prev) * w > 0.25;
                const standingUp = () => pet.mode === 'idle' && pet.trans && pet.target().mode === 'walk';
                api.setHeld(true);
                const heldIdle = observe(325); // Longer than the full sit interval.
                if (heldIdle.requestedWalk || heldIdle.drift > 0.5) errors.push('Held cat started a stroll from idle');
                api.setHeld(false);
                if (!until(strolling)) return [...errors, 'Free ambient cat did not translate while walking'];
                api.setHeld(true);
                const heldWalking = observe(25);
                if (heldWalking.drift > 0.5) errors.push('Holding during a stroll moved ' + heldWalking.drift.toFixed(2) + 'px');
                api.setHeld(false);
                if (!until(strolling)) return [...errors, 'Cat did not resume walking after release'];

                api.setReducedMotion(true);
                const reducedWalking = observe(325);
                if (reducedWalking.requestedWalk || reducedWalking.drift > 0.5 || pet.mode !== 'idle') {
                    errors.push('Reduce Motion did not end the stroll or prevent another: ' + JSON.stringify(reducedWalking));
                }
                api.setReducedMotion(false);
                if (!until(standingUp)) return [...errors, 'No stand transition before toggling Reduce Motion'];
                api.setReducedMotion(true);
                const reducedTransition = observe(325);
                if (reducedTransition.movedOnFoot || pet.mode !== 'idle' || pet.trans) {
                    errors.push('Stand transition started a stroll after Reduce Motion was enabled');
                }
                api.setReducedMotion(false);
                if (!until(standingUp)) return [...errors, 'No stand transition before toggling Hold'];

                // The stand clip changes the rig's local anchor. Compare the
                // actual painted pixels in a strip at the feet, not pet.x or
                // the position of the changing coarse hit-circle grid.
                const [, h] = pet.size();
                const band = document.createElement('canvas');
                band.width = w;
                band.height = 46;
                const top = Math.round(pet.groundY()) - 42;
                const pixels = band.getContext('2d', { willReadFrequently: true });
                const [gl, under, over] = pet.canvases;
                function lowerBodyCentre() {
                    pixels.clearRect(0, 0, w, band.height);
                    for (const layer of [under, gl, over]) pixels.drawImage(layer, 0, -top, w, h);
                    const rgba = pixels.getImageData(0, 0, w, band.height).data;
                    let total = 0, count = 0;
                    for (let i = 0; i < rgba.length / 4; ++i) {
                        // Ignore the translucent contact shadow, but see both
                        // bodies at the midpoint of the cross-dissolve.
                        if (rgba[4 * i + 3] >= 128) {
                            total += i % w + 0.5;
                            ++count;
                        }
                    }
                    return total / count;
                }
                const seatedCentre = lowerBodyCentre();
                api.setHeld(true);
                let visibleDrift = 0;
                for (let i = 0; i < 75 && pet.trans; ++i) {
                    step();
                    visibleDrift = Math.max(visibleDrift, Math.abs(lowerBodyCentre() - seatedCentre));
                }
                if (pet.trans) errors.push('Held stand did not settle');
                // A render can finish the transition while still showing the
                // final clip frame. Only compare identical poses after the
                // first steady-state render; also check for walking at entry.
                const transitionEndX = pet.x;
                step();
                visibleDrift = Math.max(visibleDrift, Math.abs(lowerBodyCentre() - seatedCentre));
                if (!(visibleDrift <= 14)) {
                    errors.push('Held stand lower-body pixels drifted ' + visibleDrift.toFixed(2) + 'px');
                }
                if (Math.abs(pet.x - transitionEndX) * w > 0.5 || pet.walkBlend > 0) {
                    errors.push('Cat started walking on the first frame after the held stand');
                }
                const settledX = pet.x, settledCircles = pet.hitCircles().join(',');
                if (!settledCircles) errors.push('Settled held cat has no hit circles');
                for (let i = 0; i < 50; ++i) {
                    step();
                    if (Math.abs(pet.x - settledX) * w > 0.5 || pet.walkBlend > 0 ||
                        pet.hitCircles().join(',') !== settledCircles) {
                        errors.push('Cat or hit circles moved after the held stand settled');
                        break;
                    }
                }
                return errors;
                """)
        }
    }

    @MainActor
    func testSpeciesSwitchReplacesRealPanelClampsAnchorAndDropsOldHits() async throws {
        try requireWebKitSmoke()
        // Use the outermost right edge so the enlarged panel still targets the
        // same display even when a developer has more than one display.
        let visible = try XCTUnwrap(NSScreen.screens.max(by: { $0.frame.maxX < $1.frame.maxX })?.visibleFrame)
        let payload = try Pet3DResourceLoader.load(directory: builtResources()).get()
        var windows: [Pet3DLiveTestWindow] = []
        let coordinator = Pet3DCoordinator(environment: Pet3DEnvironment(
            loadResources: { .success(payload) },
            makeSurface: { request, delegate in
                Pet3DWindowSurface.make(request: request, delegate: delegate).flatMap { surface in
                    guard let window = Pet3DLiveTestWindow(surface, generation: request.generation) else {
                        surface.close()
                        XCTFail("Could not observe the production window or web host")
                        return .failure(.renderingUnavailable)
                    }
                    // Do not run frames: this test controls the first hit routed by each real surface.
                    self.installDeterministicFrames(on: window.host)
                    windows.append(window)
                    return .success(surface)
                }
            },
            reduceMotion: { false }, workspaceCenter: NotificationCenter(),
            schedule: { _, action in Pet3DManualTimeout(action) }
        ))
        defer { coordinator.shutdown() }

        func shownWindow(_ expectedCount: Int) async throws -> Pet3DLiveTestWindow {
            for _ in 0..<500 where coordinator.state != .shown && coordinator.state.failure == nil {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(coordinator.state, .shown)
            XCTAssertEqual(windows.count, expectedCount)
            let window = try XCTUnwrap(windows.last)
            // XCTest windows can be reported occluded. Use the normal delegate
            // input to make the real router active without moving the pointer.
            coordinator.surfaceVisibilityChanged(generation: window.generation, visible: true)
            return window
        }
        let small = CGSize(width: 240, height: 200), wide = CGSize(width: 420, height: 220)
        let anchor = CGPoint(x: visible.maxX - small.width - 8, y: visible.minY + 12)
        let clamped = CGPoint(x: visible.maxX - wide.width, y: anchor.y)
        coordinator.selectSpecies(.dog)
        coordinator.show()
        let firstDog = try await shownWindow(1)
        XCTAssertEqual(firstDog.panel.frame.size, small)
        firstDog.panel.setFrameOrigin(anchor)
        XCTAssertEqual(firstDog.panel.frame.origin, anchor)
        firstDog.injectFreshHit()
        XCTAssertTrue(firstDog.acceptsCentrePress(), "The old surface must have a routable hit before switching")

        coordinator.selectSpecies(.cat)
        XCTAssertNil(firstDog.surface.currentOrigin)
        XCTAssertTrue(firstDog.panel.ignoresMouseEvents)
        let cat = try await shownWindow(2)
        XCTAssertEqual(coordinator.lastOrigin, anchor)
        XCTAssertEqual(cat.panel.frame, CGRect(origin: clamped, size: wide))
        XCTAssertTrue(visible.contains(cat.panel.frame))
        firstDog.injectFreshHit() // Late message from the retired generation.
        XCTAssertFalse(firstDog.acceptsCentrePress())
        XCTAssertFalse(cat.acceptsCentrePress(), "No hit until the replacement supplies its own geometry")
        cat.injectFreshHit()
        XCTAssertTrue(cat.acceptsCentrePress())

        coordinator.selectSpecies(.dog)
        XCTAssertNil(cat.surface.currentOrigin)
        XCTAssertTrue(cat.panel.ignoresMouseEvents)
        let dog = try await shownWindow(3)
        XCTAssertEqual(coordinator.lastOrigin, clamped)
        XCTAssertEqual(dog.panel.frame, CGRect(origin: clamped, size: small), "Shrinking preserves both anchor coordinates")
        XCTAssertTrue(visible.contains(dog.panel.frame))
        cat.injectFreshHit()
        XCTAssertFalse(cat.acceptsCentrePress())
        XCTAssertFalse(dog.acceptsCentrePress())
        dog.injectFreshHit()
        XCTAssertTrue(dog.acceptsCentrePress())
    }

    @MainActor
    private func requireWebKitSmoke() throws {
        // Run with PET3D_WEBKIT_SMOKE=1 in a logged-in macOS desktop session.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PET3D_WEBKIT_SMOKE"] == "1",
                          "Set PET3D_WEBKIT_SMOKE=1 to run the local WKWebView smoke test")
        _ = NSApplication.shared
    }

    @MainActor
    private func withWebKitPet(
        species: Pet3DSpecies, canvasCount: Int, check: (Pet3DWebHost, Pet3DWebKitProbe) async throws -> Void
    ) async throws {
        try requireWebKitSmoke()
        let payload = try Pet3DResourceLoader.load(directory: builtResources()).get()
        let size = Pet3DPlacement.panelSize(for: species)
        let host = try XCTUnwrap(Pet3DWebHost(frame: NSRect(origin: .zero, size: size), payload: payload, species: species))
        // A view not visible on screen won't get display ticks in XCTest. Drive one
        // frame without changing the real WebGL renderer, CSP, scheme, or message bridge.
        installDeterministicFrames(on: host)
        let probe = Pet3DWebKitProbe()
        host.delegate = probe
        defer { host.teardown() }
        host.load()
        guard await XCTWaiter.fulfillment(of: [probe.readyEvent], timeout: 10) == .completed else {
            return XCTFail("\(species) WKWebView did not post ready")
        }
        if let failure = probe.failure { return XCTFail("\(species) WKWebView: \(failure)") }
        let ready = try XCTUnwrap(probe.ready)
        XCTAssertTrue(host.isReady)
        XCTAssertTrue(ready.alpha)
        XCTAssertEqual(ready.viewSize, size)
        let actualCanvases = try await host.webView.evaluateJavaScript("window.stepPet3DTestFrames(4)")
        XCTAssertEqual(actualCanvases as? Int, canvasCount, "Confirm pet-boot.js selected the right renderer")
        guard await XCTWaiter.fulfillment(of: [probe.hitEvent], timeout: 3) == .completed else {
            return XCTFail("\(species) WKWebView did not post nonempty hit geometry after a frame")
        }
        if let failure = probe.failure { return XCTFail("\(species) WKWebView: \(failure)") }
        let hit = try XCTUnwrap(probe.hit)
        XCTAssertEqual(hit.viewSize, ready.viewSize)
        XCTAssertLessThanOrEqual(hit.circles.count, ready.colliders)
        print("WKWebView \(species): ready \(ready.viewSize), alpha=\(ready.alpha), "
              + "colliders=\(ready.colliders), hit seq=\(hit.sequence) circles=\(hit.circles.count), "
              + "canvases=\(actualCanvases as? Int ?? -1)")
        try await check(host, probe)
    }

    @MainActor
    private func installDeterministicFrames(on host: Pet3DWebHost) {
        host.webView.configuration.userContentController.addUserScript(WKUserScript(
            source: """
            (() => {
                Object.defineProperty(document, 'hidden', { value: false });
                Math.random = () => 0.5;
                const pending = new Map();
                let nextID = 0, time = 0;
                window.requestAnimationFrame = callback => {
                    const id = ++nextID;
                    pending.set(id, callback);
                    return id;
                };
                window.cancelAnimationFrame = id => pending.delete(id);
                window.stepPet3DTestFrames = count => {
                    for (let i = 0; i < count; ++i) {
                        time += 40;
                        for (const [id, callback] of Array.from(pending)) {
                            if (pending.delete(id)) callback(time);
                        }
                    }
                    return document.querySelectorAll('canvas').length;
                };
            })();
            """,
            injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
    }

    @MainActor
    private func verifySnapshot(
        _ host: Pet3DWebHost, hit: Pet3DHitGeometry, label: String, checkOverlap: Bool
    ) async throws {
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        let snapshot = try await host.webView.takeSnapshot(configuration: configuration)
        var rect = CGRect.zero
        let image = try XCTUnwrap(snapshot.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        let width = Int(hit.viewSize.width), height = Int(hit.viewSize.height)
        let pixels = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        pixels.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let data = try XCTUnwrap(pixels.data).assumingMemoryBound(to: UInt8.self)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { data[y * pixels.bytesPerRow + x * 4 + 3] }
        let opaque = (0..<height).reduce(0) { count, y in
            count + (0..<width).count(where: { alpha($0, y) >= 224 })
        }
        XCTAssertGreaterThan(opaque, width * height / 100, "\(label): a blank snapshot must fail")
        XCTAssertLessThan(opaque, width * height / 2, "\(label): most of the panel should be clear")
        for x in [2, width - 3] {
            for y in [2, height - 3] { XCTAssertLessThan(alpha(x, y), 8, "\(label): transparent corner at \(x), \(y)") }
        }
        if checkOverlap {
            let inside = hit.circles.filter { $0.x >= 0 && $0.x < Double(width) && $0.y >= 0 && $0.y < Double(height) }
            XCTAssertEqual(inside.count, hit.circles.count, "\(label): every painted collider centre is inside the panel")
            let overlapping = inside.count(where: { alpha(Int($0.x), Int($0.y)) >= 224 })
            XCTAssertGreaterThan(overlapping * 2, hit.circles.count,
                                 "\(label): collider centres on opaque cat: \(overlapping)/\(hit.circles.count)")
            print("WKWebView \(label) snapshot: \(opaque) opaque pixels, hit seq=\(hit.sequence), "
                  + "\(overlapping)/\(hit.circles.count) centres on cat")
        } else {
            print("WKWebView \(label) snapshot: \(opaque) opaque pixels")
        }
    }

    @MainActor
    private func verifyPublishedPaintedStates(_ host: Pet3DWebHost, probe: Pet3DWebKitProbe) async throws {
        let states: [(label: String, mode: String, x: Double, direction: Int, frame: Int)] = [
            ("walk before move", "walk", 0.45, -1, 0),
            ("translated walk", "walk", 0.55, -1, 0),
            ("mirrored walk", "walk", 0.55, 1, 0),
            ("different walk frame", "walk", 0.55, 1, 6),
            ("idle mesh", "idle", 0.55, 1, 0),
        ]
        for state in states {
            let previous = try XCTUnwrap(probe.hit)
            let published = probe.expectNextHit(description: state.label)
            // Pin the pose only during one real frame. The 40ms test tick
            // crosses the actual page cadence; production draws and posts.
            let result = try await host.webView.callAsyncJavaScript("""
                const { Pet } = await import(new URL('./pet25d.js', location.href).href);
                const render = Pet.prototype.render;
                let pet, restore;
                Pet.prototype.render = function (...args) {
                    pet = this;
                    const { mode, x, dir, walkPhase, targetX, flip } = pet;
                    restore = () => Object.assign(pet, { mode, x, dir, walkPhase, targetX, flip });
                    pet.enterMode(testMode);
                    pet.x = testX;
                    pet.dir = testDirection;
                    pet.walkPhase = testMode === 'walk' ? (testFrame + 0.5) / pet.rig().frames.length : 0;
                    return render.apply(pet, args);
                };
                try {
                    window.stepPet3DTestFrames(1);
                    const drawn = pet?.drawn[0];
                    if (!drawn || Boolean(drawn.rig.sprite) !== (testMode === 'walk') ||
                        (testMode === 'walk' && drawn.index !== testFrame)) {
                        throw new Error('Did not draw requested painted test pose');
                    }
                    return pet.hitCircles();
                } finally {
                    Pet.prototype.render = render;
                    restore?.();
                }
                """, arguments: [
                    "testMode": state.mode, "testX": state.x, "testDirection": state.direction, "testFrame": state.frame,
                ], in: nil, contentWorld: .page)
            let pageCircles = try XCTUnwrap(result as? [Double], state.label)
            guard await XCTWaiter.fulfillment(of: [published], timeout: 3) == .completed else {
                return XCTFail("\(state.label): no native hit after driving a frame past the hit cadence")
            }
            if let failure = probe.failure { return XCTFail("\(state.label): \(failure)") }
            let native = try XCTUnwrap(probe.hit, state.label)
            XCTAssertGreaterThan(native.sequence, previous.sequence, "\(state.label): stale sequence")
            XCTAssertEqual(native.viewSize, previous.viewSize, state.label)
            XCTAssertNotEqual(native.circles, previous.circles, "\(state.label): native received the previous state's circles")
            let nativeCircles = native.circles.flatMap { [$0.x, $0.y, $0.r] }
            XCTAssertEqual(nativeCircles.count, pageCircles.count, state.label)
            XCTAssertTrue(zip(nativeCircles, pageCircles).allSatisfy { abs($0.0 - $0.1) <= 0.05 },
                          "\(state.label): native circles do not match this frame's page circles")
            try await verifySnapshot(host, hit: native, label: state.label, checkOverlap: true)
        }
    }

    @MainActor
    private func verifyPaintedGeometry(_ host: Pet3DWebHost) async throws {
        try await checkPaintedPet(host, body: """
            const [w, h] = pet.size();
            const failures = [];
            function capture(label) {
                pet.render();
                const circles = pet.hitCircles();
                if (circles.length === 0 || circles.some((n, i) =>
                    i % 3 === 0 ? !(n >= 0 && n <= w) :
                    i % 3 === 1 ? !(n >= 0 && n <= h) : !(n > 0))) {
                    failures.push(label + ': empty or out-of-bounds circles');
                }
                return circles;
            }
            pet.enterMode('walk');
            pet.x = 0.45;
            pet.walkPhase = 0;
            const original = capture('walk');
            pet.x += 0.10;
            const moved = capture('translated walk');
            const near = (a, b) => Math.abs(a - b) <= 0.21;
            if (moved.length !== original.length || !moved.every((v, i) =>
                near(v, original[i] + (i % 3 === 0 ? 0.10 * w : 0)))) {
                failures.push('walk circles did not translate by 10% of panel width');
            }
            pet.dir *= -1;
            const mirrored = capture('mirrored walk');
            if (mirrored.length !== moved.length || !mirrored.every((v, i) =>
                near(v, i % 3 === 0 ? 2 * pet.x * w - moved[i] : moved[i]))) {
                failures.push('walk circles did not mirror around the cat anchor');
            }
            const n = pet.rig().frames.length;
            const changed = Array.from({ length: n - 1 }, (_, i) => {
                pet.walkPhase = (i + 1.5) / n;
                return capture('walk frame ' + (i + 1)).join(',') !== mirrored.join(',');
            });
            if (!changed.some(Boolean)) failures.push('all walk frames reused the same circles');
            pet.enterMode('type');
            if (capture('typing rig').join(',') === mirrored.join(',')) failures.push('typing rig reused walk circles');
            return failures;
            """)
    }

    @MainActor
    private func checkPaintedPet(_ host: Pet3DWebHost, body: String, line: UInt = #line) async throws {
        // Capture the actual module instance without adding a debug API to production.
        let source = """
            const { Pet } = await import(new URL('./pet25d.js', location.href).href);
            const render = Pet.prototype.render;
            let pet;
            Pet.prototype.render = function () { pet = this; return render.call(this); };
            try { window.stepPet3DTestFrames(1); } finally { Pet.prototype.render = render; }
            if (!pet) return ['No production Pet rendered'];
            """ + "\n" + body
        let failures = try await host.webView.callAsyncJavaScript(source, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(try XCTUnwrap(failures as? [String]), [], line: line)
    }

    private func builtResources() throws -> URL {
        let tests = Bundle(for: Pet3DResourceTests.self)
        if let directory = Pet3DResourceLocator.locate(in: tests) { return directory }
        // With SwiftPM's native backend the resource bundle may be a sibling of the test bundle.
        let sibling = tests.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleName)
        return try XCTUnwrap(
            Pet3DResourceLocator.candidateDirectories(bundleURL: sibling).first(where: Pet3DResourceLoader.isRealDirectory),
            "SwiftPM didn't copy the 3D resources into the test bundle or products directory"
        )
    }
}

@MainActor
private final class Pet3DWebKitProbe: Pet3DWebHostDelegate {
    let readyEvent = XCTestExpectation(description: "parsed ready")
    let hitEvent = XCTestExpectation(description: "parsed nonempty hit")
    private(set) var ready: Pet3DReadyInfo?
    private(set) var hit: Pet3DHitGeometry?
    private(set) var failure: String?
    private var nextHitEvent: XCTestExpectation?

    func expectNextHit(description: String) -> XCTestExpectation {
        let event = XCTestExpectation(description: "parsed hit for \(description)")
        nextHitEvent = event
        return event
    }

    func webHost(_ host: Pet3DWebHost, didReceive message: Pet3DMessage) {
        guard failure == nil else { return }
        switch message {
        case .ready(let info) where ready == nil:
            ready = info
            readyEvent.fulfill()
        case .hit(let geometry) where !geometry.circles.isEmpty:
            if hit == nil { hitEvent.fulfill() }
            hit = geometry
            finishNextHit()
        case .ready, .hit: break
        case .pageError: fail("page reported a script, load, or CSP error")
        case .contextLost: fail("page lost its WebGL context")
        }
    }

    func webHost(_ host: Pet3DWebHost, didFail failure: Pet3DFailure) {
        fail("host failed with \(failure)")
    }

    func webHostDidRejectMessage(_ host: Pet3DWebHost) {
        fail("host rejected a malformed message")
    }

    private func fail(_ reason: String) {
        guard failure == nil else { return }
        failure = reason
        if ready == nil { readyEvent.fulfill() }
        if hit == nil { hitEvent.fulfill() }
        finishNextHit()
    }

    private func finishNextHit() {
        let event = nextHitEvent
        nextHitEvent = nil
        event?.fulfill()
    }
}

/// Observe the actual window without exposing the surface's internals on the app API.
@MainActor
private struct Pet3DLiveTestWindow {
    let surface: Pet3DWindowSurface
    let panel: Pet3DPanel
    let host: Pet3DWebHost
    let generation: Int

    init?(_ value: Pet3DSurface, generation: Int) {
        guard let surface = value as? Pet3DWindowSurface else { return nil }
        let fields = Mirror(reflecting: surface).children
        guard let panel = fields.first(where: { $0.label == "panel" })?.value as? Pet3DPanel,
              let host = fields.first(where: { $0.label == "host" })?.value as? Pet3DWebHost else { return nil }
        self.surface = surface
        self.panel = panel
        self.host = host
        self.generation = generation
    }

    func injectFreshHit() {
        let size = panel.frame.size
        surface.webHost(host, didReceive: .hit(Pet3DHitGeometry(
            sequence: 1, viewSize: size,
            circles: [Pet3DHitCircle(x: size.width / 2, y: size.height / 2, r: 10)],
            receivedAt: CACurrentMediaTime()
        )))
    }

    func acceptsCentrePress() -> Bool {
        surface.panelShouldAcceptPress(at: CGPoint(x: panel.frame.midX, y: panel.frame.midY))
    }
}
