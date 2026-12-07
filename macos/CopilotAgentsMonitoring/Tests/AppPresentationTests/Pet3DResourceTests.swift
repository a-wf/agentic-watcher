import Foundation
import XCTest
@testable import CopilotAgentsMonitoring

final class Pet3DResourceTests: XCTestCase {
    private let bundleName = "CopilotAgentsMonitoring_CopilotAgentsMonitoring.bundle"

    func testSwiftPMCopiesPageScriptsAndVendorLicenseInLoadableBundle() throws {
        let directory = try builtResources()
        let payload = try Pet3DResourceLoader.load(directory: directory).get()
        let assets: Set<String> = [
            "index.html", "pet3d.css", "pet3d.js", "pet3d-rigs.js", "vendor/three.module.js", "vendor/three.core.js",
        ]
        XCTAssertEqual(Set(payload.files.keys), assets)
        let files = try XCTUnwrap(FileManager.default.enumerator(atPath: directory.path))
        XCTAssertEqual(Set(files.compactMap { $0 as? String }), assets.union(["vendor", "vendor/LICENSE"]))
        XCTAssertFalse(try Data(contentsOf: directory.appendingPathComponent("vendor/LICENSE")).isEmpty)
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
