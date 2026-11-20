import Foundation
import XCTest
@testable import CAMCore

final class PetdexRemoteTests: XCTestCase {
    private let slug = "synthetic-pet"
    private let zipURL = URL(string: "https://assets.petdex.dev/pets/synthetic/synthetic.zip")!

    private func compact(rows: [[Any]]? = nil) throws -> Data {
        try PetTestFixtures.json([
            "v": 2, "generatedAt": "synthetic-date", "total": 2,
            "assetBase": "https://assets.petdex.dev", "fields": PetdexManifest.compactFields,
            "pets": rows ?? [
                [slug, "Synthetic Pet", "synthetic", "Synthetic submitter", "unused.webp", "unused.json",
                 "pets/synthetic/synthetic.zip", 1],
                ["other-pet", "Other", NSNull(), NSNull(), NSNull(), NSNull(), "https://evil.invalid/not-fetched.zip", 99]
            ]
        ])
    }

    private func client() -> PetdexClient { PetdexClient(configuration: { PricingHTTPStub.configuration() }) }

    private func assertAsyncError(
        _ expected: PetdexError, file: StaticString = #filePath, line: UInt = #line,
        _ work: () async throws -> Void
    ) async {
        do { try await work(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? PetdexError, expected, file: file, line: line) }
    }

    func testExactPageAndArchiveURLAllowlistRejectsLookalikesAndEscapesOffline() {
        XCTAssertEqual(PetdexURLPolicy.slug(fromPageURL: " \nhttps://petdex.dev/pets/synthetic-pet/\n"), slug)
        for url in [
            "http://petdex.dev/pets/a", "https://www.petdex.dev/pets/a", "https://petdex.dev.evil.invalid/pets/a",
            "https://petdex.dev:443/pets/a", "https://user@petdex.dev/pets/a", "https://petdex.dev/pets/%61",
            "https://petdex.dev/pets/a?x=1", "https://petdex.dev/pets/a#x", "https://petdex.dev/pets/a//",
            "https://petdex.dev/pets/a/b", "https://petdex.dev/pets/A", "https://petdex.dev/pets/a--b",
            "https://petdex.dev/pets/../a", "https://petdex.dev\\pets\\a", "https://petdex.dev/pets/a b"
        ] { XCTAssertNil(PetdexURLPolicy.slug(fromPageURL: url), url) }
        XCTAssertEqual(PetdexURLPolicy.archiveURL("pets/synthetic/synthetic.zip", relativeToAssetBase: true), zipURL)
        XCTAssertEqual(PetdexURLPolicy.archiveURL(zipURL.absoluteString, relativeToAssetBase: false), zipURL)
        for raw in [
            "https://evil.invalid/pets/a/a.zip", "http://assets.petdex.dev/pets/a/a.zip",
            "https://assets.petdex.dev:443/pets/a/a.zip", "https://user@assets.petdex.dev/pets/a/a.zip",
            "https://assets.petdex.dev/pets/a/a.zip?download=1", "https://assets.petdex.dev/pets/a/a.zip#x",
            "https://assets.petdex.dev/pets/a/%61.zip", "pets/../a.zip", "/pets/a/a.zip",
            "pets/a/a/b.zip", "pets/a/a.webp", "pets/a/.hidden.zip", "pets/a/../../a.zip"
        ] { XCTAssertNil(PetdexURLPolicy.archiveURL(raw, relativeToAssetBase: true), raw) }
        XCTAssertFalse(PetdexURLPolicy.isValidSlug(String(repeating: "a", count: 129)))
    }

    func testCompactAndLegacyManifestOnlySelectRequestedPetAndKeepAttributionSeparate() throws {
        let listing = try PetdexManifest.listing(for: slug, in: compact())
        XCTAssertEqual(listing.archiveURL, zipURL)
        XCTAssertEqual(listing.declaredVersion, .v1)
        XCTAssertEqual(listing.manifestFormat, .compact)
        XCTAssertEqual(listing.submittedBy, "Synthetic submitter")
        let legacy = try PetTestFixtures.json([
            "generatedAt": "legacy-date", "pets": [
                ["slug": slug, "displayName": "Legacy", "zipUrl": zipURL.absoluteString,
                 "spriteVersionNumber": 2, "submittedBy": "Unverified submitter"],
                ["slug": "other-pet", "zipUrl": "https://evil.invalid/ignored.zip"]
            ]
        ])
        let result = try PetdexManifest.listing(for: slug, in: legacy)
        XCTAssertEqual(result.manifestFormat, .legacy)
        XCTAssertEqual(result.declaredVersion, .v2)
        let attribution = PetdexAttribution(listing: result, downloadedAt: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertTrue(attribution.isValid())
        XCTAssertEqual(attribution.manifestURL, PetdexURLPolicy.manifestURL.absoluteString)
        XCTAssertEqual(attribution.pageURL, "https://petdex.dev/pets/synthetic-pet")
        XCTAssertEqual(attribution.submittedBy, result.submittedBy)
    }

    func testMalformedDuplicateMissingUntrustedAndBoundedManifestEntries() throws {
        let row: [Any] = [slug, "Synthetic", NSNull(), NSNull(), NSNull(), NSNull(), "pets/synthetic/synthetic.zip", 1]
        petAssertError(PetdexError.ambiguousPet) { try PetdexManifest.listing(for: slug, in: compact(rows: [row, row])) }
        petAssertError(PetdexError.petNotFound) { try PetdexManifest.listing(for: "absent", in: compact()) }
        for (value, expected) in [(NSNull() as Any, PetdexError.noArchive),
                                  ("https://evil.invalid/a.zip", .untrustedArchiveURL)] {
            var modified = row; modified[6] = value
            petAssertError(expected) { try PetdexManifest.listing(for: slug, in: compact(rows: [modified])) }
        }
        for version in [true as Any, 1.5, 0, 3, "1"] {
            var modified = row; modified[7] = version
            petAssertError(PetdexError.invalidManifest("spriteVersionNumber")) {
                try PetdexManifest.listing(for: slug, in: compact(rows: [modified]))
            }
        }
        let valid = try compact(rows: [row])
        for (field, value) in [("v", true as Any), ("assetBase", "https://evil.invalid"),
                               ("fields", Array(PetdexManifest.compactFields.reversed()))] {
            var top = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
            top[field] = value
            petAssertError(PetdexError.invalidManifest("unexpected compact header")) {
                try PetdexManifest.listing(for: slug, in: PetTestFixtures.json(top))
            }
        }
        for data in [Data("[]".utf8), Data("{bad".utf8)] {
            petAssertError(PetdexError.invalidManifest("not a JSON object")) { try PetdexManifest.listing(for: slug, in: data) }
        }
        petAssertError(PetdexError.invalidManifest("too many pets")) {
            try PetdexManifest.listing(for: slug, in: PetTestFixtures.json(["pets": Array(repeating: 0, count: 50_001)]))
        }
    }

    func testOneManifestGETNoImplicitDownloadThenOnlySelectedZIPAndHardenedConfiguration() async throws {
        let body = try compact()
        let zip = PetTestZip([.init("synthetic.txt", Data([1, 2, 3]))]).data
        PricingHTTPStub.install { stub in
            if stub.request.url == PetdexURLPolicy.manifestURL { stub.respond(body) }
            else if stub.request.url == self.zipURL { stub.respond(zip) }
            else { stub.fail(URLError(.unsupportedURL)) }
        }
        let config = PricingHTTPStub.configuration()
        config.urlCache = URLCache(memoryCapacity: 1_024, diskCapacity: 0)
        config.httpAdditionalHeaders = ["Authorization": "synthetic-not-a-credential", "Cookie": "synthetic"]
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.timeoutIntervalForRequest = 500
        config.timeoutIntervalForResource = 500
        config.waitsForConnectivity = true
        let service = PetdexClient(configuration: { config })
        let listing = try await service.lookUp(slug: slug)
        XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1, "Lookup must not fetch the page, sheet, pet.json, or ZIP")
        let archive = try await service.downloadArchive(listing)
        XCTAssertEqual(archive, zip)
        XCTAssertEqual(PricingHTTPStub.capturedRequests.map(\.url), [PetdexURLPolicy.manifestURL, zipURL])
        for request in PricingHTTPStub.capturedRequests {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.httpBodyStream)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.url?.query)
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.timeoutInterval, 15)
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        }
        XCTAssertEqual(PricingHTTPStub.capturedRequests.map { $0.value(forHTTPHeaderField: "Accept") },
                       ["application/json", "application/zip"])
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.httpAdditionalHeaders)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
        XCTAssertFalse(config.waitsForConnectivity)
        XCTAssertEqual(config.timeoutIntervalForRequest, 15)
        XCTAssertEqual(config.timeoutIntervalForResource, 120)
        XCTAssertEqual(config.httpMaximumConnectionsPerHost, 1)
    }

    func testRealURLProtocol307CallbackFollowsOnlyVerifiedManifestTargetOnce() async throws {
        let body = try compact()
        PricingHTTPStub.install { stub in
            if stub.request.url == PetdexURLPolicy.manifestURL {
                let response = HTTPURLResponse(url: stub.request.url!, statusCode: 307, httpVersion: "HTTP/1.1",
                                               headerFields: ["Location": PetdexURLPolicy.manifestRedirectURL.absoluteString])!
                stub.client?.urlProtocol(stub, wasRedirectedTo: URLRequest(url: PetdexURLPolicy.manifestRedirectURL),
                                         redirectResponse: response)
            } else { stub.respond(body) }
        }
        let listing = try await client().lookUp(slug: slug)
        XCTAssertEqual(listing.archiveURL, zipURL)
        XCTAssertEqual(PricingHTTPStub.capturedRequests.map(\.url),
                       [PetdexURLPolicy.manifestURL, PetdexURLPolicy.manifestRedirectURL])
    }

    func testForeignMalformedRepeatedManifestAndAllArchiveRedirectsAreBlocked() async throws {
        for target in [URL(string: "https://evil.invalid/manifest")!,
                       URL(string: PetdexURLPolicy.manifestRedirectURL.absoluteString + "?query=1")!,
                       URL(string: "https://assets.petdex.dev:443/manifests/petdex-v1.json")!] {
            PricingHTTPStub.install { stub in
                let response = HTTPURLResponse(url: stub.request.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: nil)!
                stub.client?.urlProtocol(stub, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            }
            await assertAsyncError(.redirected) { _ = try await self.client().lookUp(slug: self.slug) }
            XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1, "Foreign redirect target must not be requested")
        }
        PricingHTTPStub.install { stub in
            let response = HTTPURLResponse(url: stub.request.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: nil)!
            stub.client?.urlProtocol(stub, wasRedirectedTo: URLRequest(url: PetdexURLPolicy.manifestRedirectURL), redirectResponse: response)
        }
        await assertAsyncError(.redirected) { _ = try await self.client().lookUp(slug: self.slug) }
        XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 2)
        let listing = try PetdexManifest.listing(for: slug, in: compact())
        await assertAsyncError(.redirected) { _ = try await self.client().downloadArchive(listing) }
        XCTAssertEqual(PricingHTTPStub.capturedRequests.last?.url, zipURL)
    }

    func testNetworkTimeoutCancellationHTTPAndInvalidFinalResponsesDoNotRetry() async throws {
        let cases: [(PetdexError, (PricingHTTPStub) -> Void)] = [
            (.network(code: URLError.notConnectedToInternet.rawValue), { $0.fail(URLError(.notConnectedToInternet)) }),
            (.timedOut, { $0.fail(URLError(.timedOut)) }),
            (.cancelled, { $0.fail(URLError(.cancelled)) }),
            (.redirected, { $0.fail(URLError(.redirectToNonExistentLocation)) }),
            (.httpStatus(503), { $0.respond(Data(), status: 503) }),
            (.httpStatus(307), { $0.respond(Data(), status: 307) }), // Missing Location: no redirect delegate callback.
            (.redirected, { $0.respond(Data(), url: URL(string: "https://evil.invalid/manifest")!) }),
            (.invalidManifest("not an HTTP response"), { stub in
                let response = URLResponse(url: stub.request.url!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)
                stub.client?.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
                stub.client?.urlProtocolDidFinishLoading(stub)
            })
        ]
        for (expected, handler) in cases {
            PricingHTTPStub.install(handler)
            await assertAsyncError(expected) { _ = try await self.client().lookUp(slug: self.slug) }
            XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1)
        }
        PricingHTTPStub.install { _ in XCTFail("Invalid slug must be rejected offline") }
        await assertAsyncError(.invalidPageURL) { _ = try await self.client().lookUp(slug: "invalid/slug") }
        XCTAssertTrue(PricingHTTPStub.capturedRequests.isEmpty)
    }

    func testDeclaredAndStreamedLimitsWithoutTrustingContentLength() async throws {
        let listing = try PetdexManifest.listing(for: slug, in: compact())
        for archive in [false, true] {
            let bound = archive ? PetdexClient.maxArchiveBytes : PetdexClient.maxManifestBytes
            PricingHTTPStub.install { $0.respond(Data(), headers: ["Content-Length": "\(bound + 1)"]) }
            await assertAsyncError(.tooLarge) {
                if archive { _ = try await self.client().downloadArchive(listing) }
                else { _ = try await self.client().lookUp(slug: self.slug) }
            }
            PricingHTTPStub.install { stub in
                let response = HTTPURLResponse(url: stub.request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Length": "1"])!
                stub.client?.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
                let chunk = Data(repeating: 0x20, count: 256 << 10)
                for _ in 0..<(bound / chunk.count) { stub.client?.urlProtocol(stub, didLoad: chunk) }
                stub.client?.urlProtocol(stub, didLoad: Data([0x20]))
                stub.client?.urlProtocolDidFinishLoading(stub)
            }
            await assertAsyncError(.tooLarge) {
                if archive { _ = try await self.client().downloadArchive(listing) }
                else { _ = try await self.client().lookUp(slug: self.slug) }
            }
        }
        var exact = try compact()
        exact.append(Data(repeating: 0x20, count: PetdexClient.maxManifestBytes - exact.count))
        PricingHTTPStub.install { $0.respond(exact) }
        let accepted = try await client().lookUp(slug: slug)
        XCTAssertEqual(accepted.slug, slug)
    }

    func testCompactAndLegacyDisplayNamesRejectInvisibleOnlyOrInvisibleTruncatedPrefix() throws {
        for name in ["", " \n\t ", "\u{200B}", "\u{2060}\u{FEFF}\u{00AD}", "\u{3164}", "\u{2800}",
                     "\u{FE0F}", String(repeating: "\u{2060}", count: 40) + "Visible beyond the name bound"] {
            let compactData = try compact(rows: [
                [slug, name, NSNull(), NSNull(), NSNull(), NSNull(), "pets/synthetic/synthetic.zip", 1]
            ])
            let legacyData = try PetTestFixtures.json(["pets": [
                ["slug": slug, "displayName": name, "zipUrl": zipURL.absoluteString, "spriteVersionNumber": 1]
            ]])
            for data in [compactData, legacyData] {
                petAssertError(PetdexError.invalidManifest("displayName has no visible characters")) {
                    try PetdexManifest.listing(for: slug, in: data)
                }
            }
        }
        for (name, expected) in [("Synthetic 👩‍💻", "Synthetic 👩‍💻"),
                                  (String(repeating: "é", count: 65), String(repeating: "é", count: 60))] {
            let data = try compact(rows: [
                [slug, name, "\u{200B}", "\u{2060}", NSNull(), NSNull(), "pets/synthetic/synthetic.zip", 1]
            ])
            let listing = try PetdexManifest.listing(for: slug, in: data)
            XCTAssertEqual(listing.displayName, expected)
            XCTAssertLessThanOrEqual(listing.displayName.utf8.count, 120)
            XCTAssertNil(listing.kind)
            XCTAssertNil(listing.submittedBy)
            XCTAssertTrue(PetdexAttribution(listing: listing, downloadedAt: Date()).isValid())
        }
    }
}
