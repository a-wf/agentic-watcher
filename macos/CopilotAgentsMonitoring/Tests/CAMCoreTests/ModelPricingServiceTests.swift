import Foundation
import XCTest
@testable import CAMCore

final class ModelPricingServiceTests: XCTestCase {
    override func tearDown() {
        PricingHTTPStub.install { $0.fail(URLError(.unsupportedURL)) }
        super.tearDown()
    }

    private func service(_ home: SyntheticHome, inMemory: Bool = false) -> ModelPricingService {
        let now = home.now
        return ModelPricingService(
            storeLocation: inMemory ? .inMemory : .directory(home.storeURL),
            sessionConfiguration: { PricingHTTPStub.configuration() }, now: { now }
        )
    }

    func testStartupLoadsOnlyLocalValidatedCacheAndNeverRequestsNetwork() throws {
        let home = try SyntheticHome(createRoots: false)
        PricingHTTPStub.install { _ in XCTFail("Startup must not download") }
        let missing = service(home)
        XCTAssertEqual(missing.initialCacheState, .none)
        XCTAssertEqual(missing.initialSnapshot.source, .bundled)
        XCTAssertEqual(missing.initialSnapshot.revision, 0)
        let cache = ModelPricingCache(directory: home.storeURL)
        try cache.save(pricingSnapshot(revision: 99, fetchedAt: home.now))
        let loaded = service(home)
        XCTAssertEqual(loaded.initialCacheState, .loaded)
        XCTAssertEqual(loaded.initialSnapshot.revision, 1)
        XCTAssertEqual(loaded.initialSnapshot.price(provider: "OpenAI", model: "gpt-5.1")?.input, 2)
        try Data("corrupt".utf8).write(to: cache.fileURL)
        let invalid = service(home)
        XCTAssertEqual(invalid.initialCacheState, .invalid)
        XCTAssertEqual(invalid.initialSnapshot.source, .bundled)
        XCTAssertEqual(try Data(contentsOf: cache.fileURL), Data("corrupt".utf8))
        XCTAssertEqual(service(home, inMemory: true).initialCacheState, .notPersisted)
        XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 0)
    }

    func testRequestIsPublicGetAndConfigurationHardeningOverridesUnsafeBase() async throws {
        let home = try SyntheticHome(createRoots: false)
        let body = try pricingCatalog()
        PricingHTTPStub.install { $0.respond(body) }
        let service = service(home)
        let snapshot = try await service.refresh().get()
        XCTAssertEqual(snapshot.revision, 1)
        XCTAssertEqual(snapshot.fetchedAt, home.now)
        XCTAssertEqual(snapshot.source, .modelsDev)
        let request = try XCTUnwrap(PricingHTTPStub.capturedRequests.first)
        XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1)
        XCTAssertEqual(request.url?.absoluteString, "https://models.dev/api.json")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.httpBodyStream)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.timeoutInterval, 15)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        let base = URLSessionConfiguration.ephemeral
        base.urlCache = URLCache(memoryCapacity: 1024, diskCapacity: 0)
        base.urlCredentialStorage = .shared
        base.httpShouldSetCookies = true
        base.timeoutIntervalForRequest = 500
        base.timeoutIntervalForResource = 500
        let hardened = ModelPricingService.hardened(base)
        XCTAssertNil(hardened.httpCookieStorage)
        XCTAssertNil(hardened.urlCredentialStorage)
        XCTAssertNil(hardened.urlCache)
        XCTAssertFalse(hardened.httpShouldSetCookies)
        XCTAssertEqual(hardened.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(hardened.timeoutIntervalForRequest, 15)
        XCTAssertEqual(hardened.timeoutIntervalForResource, 30)
        XCTAssertFalse(hardened.waitsForConnectivity)
        XCTAssertEqual(hardened.httpMaximumConnectionsPerHost, 1)
        // The published success is already durable when the caller receives it.
        let restarted = self.service(home)
        XCTAssertEqual(restarted.initialCacheState, .loaded)
        XCTAssertEqual(restarted.initialSnapshot.entries, snapshot.entries)
        let next = try await service.refresh().get()
        XCTAssertEqual(next.revision, 2)
        XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 2)
    }

    func testConcurrentRefreshesShareOneDownloadAndOneRevision() async throws {
        let home = try SyntheticHome(createRoots: false)
        let box = PricingStubBox()
        let started = expectation(description: "One held download")
        started.assertForOverFulfill = true
        PricingHTTPStub.install { stub in box.set(stub); started.fulfill() }
        let service = service(home)
        let first = Task { await service.refresh() }
        await fulfillment(of: [started], timeout: 3)
        let second = Task { await service.refresh() }
        let third = Task { await service.refresh() }
        // Let the actor enqueue both joiners while the URLProtocol is held.
        try await Task.sleep(nanoseconds: 50_000_000)
        try box.get().respond(pricingCatalog())
        let values = [try await first.value.get(), try await second.value.get(), try await third.value.get()]
        XCTAssertEqual(values.map(\.revision), [1, 1, 1])
        XCTAssertTrue(values.allSatisfy { $0.entries == values[0].entries })
        XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1)
    }

    func testHTTPMalformedEmptyNetworkTimeoutAndResponseURLFailuresPreserveLastGood() async throws {
        let home = try SyntheticHome(createRoots: false)
        let goodBody = try pricingCatalog()
        PricingHTTPStub.install { $0.respond(goodBody) }
        let service = service(home)
        let good = try await service.refresh().get()
        let cache = ModelPricingCache(directory: home.storeURL)
        let bytes = try Data(contentsOf: cache.fileURL)
        let cases: [(String, ModelPricingRefreshError, (PricingHTTPStub) -> Void)] = [
            ("status", .httpStatus(503), { $0.respond(goodBody, status: 503) }),
            ("not modified", .httpStatus(304), { $0.respond(Data(), status: 304) }),
            ("malformed", .invalidCatalog, { $0.respond(Data("{bad".utf8)) }),
            ("empty", .noUsablePrices, { $0.respond(Data("{}".utf8)) }),
            ("network", .network(code: URLError.notConnectedToInternet.rawValue), { $0.fail(URLError(.notConnectedToInternet)) }),
            ("timeout", .timedOut, { $0.fail(URLError(.timedOut)) }),
            ("oversize header", .tooLarge, { $0.respond(Data(), headers: ["Content-Length": "\(ModelsDevCatalog.maxBodyBytes + 1)"]) }),
            // URLProtocol cannot faithfully simulate URLSession's real redirect
            // delegate callback. This covers the separate final-URL guard only.
            ("wrong response URL", .redirected, { $0.respond(goodBody, url: URL(string: "https://example.invalid/catalog")!) })
        ]
        for (name, expected, reply) in cases {
            PricingHTTPStub.install(reply)
            let result = await service.refresh()
            guard case .failure(let error) = result else { XCTFail("Unexpected success: \(name)"); continue }
            XCTAssertEqual(error, expected, name)
            let active = await service.snapshot
            XCTAssertEqual(active.revision, good.revision, name)
            XCTAssertEqual(active.entries, good.entries, name)
            XCTAssertEqual(try Data(contentsOf: cache.fileURL), bytes, name)
            XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1, "No automatic retry: \(name)")
        }
    }

    func testStreamedBodyBoundRejectsWithoutContentLength() async throws {
        let home = try SyntheticHome(createRoots: false)
        PricingHTTPStub.install { stub in
            let response = HTTPURLResponse(url: ModelsDevCatalog.endpoint, statusCode: 200,
                                           httpVersion: "HTTP/1.1", headerFields: nil)!
            stub.client?.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunk = Data(repeating: 0x20, count: 1 << 20)
            for _ in 0..<(ModelsDevCatalog.maxBodyBytes / chunk.count) {
                stub.client?.urlProtocol(stub, didLoad: chunk)
            }
            stub.client?.urlProtocol(stub, didLoad: Data([0x20]))
            stub.client?.urlProtocolDidFinishLoading(stub)
        }
        let service = service(home, inMemory: true)
        let result = await service.refresh()
        guard case .failure(let error) = result else { return XCTFail("Accepted over-limit streamed response") }
        XCTAssertEqual(error, .tooLarge)
        let active = await service.snapshot
        XCTAssertEqual(active.source, .bundled)
        XCTAssertEqual(active.revision, 0)
    }

    func testCancellationPreservesLastGoodAndNextRefreshCanSucceed() async throws {
        for cancelCaller in [false, true] {
            let home = try SyntheticHome(createRoots: false)
            let body = try pricingCatalog()
            PricingHTTPStub.install { $0.respond(body) }
            let service = service(home)
            let first = try await service.refresh().get()
            let cache = ModelPricingCache(directory: home.storeURL)
            let bytes = try Data(contentsOf: cache.fileURL)
            let started = expectation(description: "Download held for cancellation")
            PricingHTTPStub.install { _ in started.fulfill() }
            let refresh = Task { await service.refresh() }
            await fulfillment(of: [started], timeout: 3)
            if cancelCaller { refresh.cancel() } else { await service.cancel() }
            let result = await refresh.value
            guard case .failure(let error) = result else { XCTFail("Cancellation activated prices"); continue }
            XCTAssertEqual(error, .cancelled)
            let active = await service.snapshot
            XCTAssertEqual(active.revision, first.revision)
            XCTAssertEqual(try Data(contentsOf: cache.fileURL), bytes)
            PricingHTTPStub.install { $0.respond(body) }
            let retried = try await service.refresh().get()
            XCTAssertEqual(retried.revision, first.revision + 1)
        }
    }

    func testFailedAtomicSaveNeverPublishesAndRemovesTemporaryFile() async throws {
        let home = try SyntheticHome(createRoots: false)
        let cache = ModelPricingCache(directory: home.storeURL)
        try cache.save(pricingSnapshot(fetchedAt: home.now))
        let service = service(home)
        let before = try Data(contentsOf: cache.fileURL)
        // Deterministically make rename fail, without permissions assumptions.
        let preserved = home.path("last-good.json")
        try FileManager.default.moveItem(at: cache.fileURL, to: preserved)
        try FileManager.default.createDirectory(at: cache.fileURL, withIntermediateDirectories: false)
        let body = try pricingCatalog(input: 99)
        PricingHTTPStub.install { $0.respond(body) }
        let result = await service.refresh()
        guard case .failure(let error) = result else { return XCTFail("Unsaved prices activated") }
        XCTAssertEqual(error, .cacheWriteFailed)
        let active = await service.snapshot
        XCTAssertEqual(active.revision, 1)
        XCTAssertEqual(active.entries, service.initialSnapshot.entries)
        XCTAssertEqual(try Data(contentsOf: preserved), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.storeURL.path), [ModelPricingCache.fileName])
        try FileManager.default.removeItem(at: cache.fileURL)
        try FileManager.default.moveItem(at: preserved, to: cache.fileURL)
        let recovered = try await service.refresh().get()
        XCTAssertEqual(recovered.revision, 2)
        XCTAssertEqual(recovered.price(provider: "OpenAI", model: "gpt-5.1")?.input, 99)
    }
}
