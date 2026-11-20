import Darwin
import Foundation
import XCTest
@testable import CAMCore

// Uses the existing catch-all URLProtocol stub: every URL stays in process.
// Delegate/policy checks here are not evidence for CFNetwork redirects,
// proxy bypass, authentication, TLS, CDN availability or real pinned bytes.
final class QwenModelDownloaderC1Tests: XCTestCase {
    private var downloader: QwenModelDownloader {
        .init(configuration: { PricingHTTPStub.configuration() })
    }

    func testPinnedOriginIsExactAndRedirectAllowsOnlyExactHTTPSCDNPathWithOptionalSignedQuery() {
        XCTAssertEqual(QwenModelPin.originURL.absoluteString,
                       "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/91cad51170dc346986eccefdc2dd33a9da36ead9/qwen2.5-1.5b-instruct-q4_k_m.gguf")
        XCTAssertEqual(QwenModelPin.byteCount, 1_117_320_736)
        XCTAssertEqual(QwenModelPin.sha256, "6a1a2eb6d15622bf3c96857206351ba97e1af16c30d7a74ee38970e434e9407e")
        XCTAssertTrue(QwenModelPin.isOrigin(QwenModelPin.originURL))
        for suffix in ["?download=true", "#fragment", "/"] {
            XCTAssertFalse(QwenModelPin.isOrigin(URL(string: QwenModelPin.originURL.absoluteString + suffix)))
        }
        let base = "https://\(QwenModelPin.cdnHost)\(QwenModelPin.cdnPath)"
        XCTAssertTrue(QwenModelPin.isApprovedRedirect(URL(string: base)))
        XCTAssertTrue(QwenModelPin.isApprovedRedirect(URL(string: base + "?X-Amz-Signature=synthetic%2Fsignature&Expires=123")))
        let rejected = [
            "http://\(QwenModelPin.cdnHost)\(QwenModelPin.cdnPath)",
            "https://user:password@\(QwenModelPin.cdnHost)\(QwenModelPin.cdnPath)",
            "https://@\(QwenModelPin.cdnHost)\(QwenModelPin.cdnPath)",
            "https://\(QwenModelPin.cdnHost):443\(QwenModelPin.cdnPath)",
            base + "#fragment", base + "/", base + ".gguf",
            "https://\(QwenModelPin.cdnHost).evil.invalid\(QwenModelPin.cdnPath)",
            "https://\(QwenModelPin.cdnHost)/../\(QwenModelPin.cdnPath.dropFirst())",
            "https://\(QwenModelPin.cdnHost)" + QwenModelPin.cdnPath.replacingOccurrences(of: "/xet", with: "/%78et"),
            base + "?x=" + String(repeating: "a", count: QwenModelPin.maxURLBytes),
            "/relative", "not a URL", "https://"
        ]
        for text in rejected { XCTAssertFalse(QwenModelPin.isApprovedRedirect(URL(string: text)), text) }
        XCTAssertFalse(QwenModelPin.isApprovedRedirect(nil))
        XCTAssertFalse(QwenModelPin.isApprovedRedirect(QwenModelPin.originURL))
    }

    func testSessionAndRequestAreIsolatedAndDoNotAttachConsentOrUserData() {
        let configuration = PricingHTTPStub.configuration()
        configuration.httpAdditionalHeaders = ["Authorization": "synthetic", "Cookie": "synthetic"]
        configuration.connectionProxyDictionary = ["HTTPEnable": 1, "ProxyAutoDiscoveryEnable": 1]
        let isolated = QwenModelDownloader.isolated(configuration)
        XCTAssertNil(isolated.urlCache)
        XCTAssertNil(isolated.httpCookieStorage)
        XCTAssertNil(isolated.urlCredentialStorage)
        XCTAssertNil(isolated.httpAdditionalHeaders)
        XCTAssertFalse(isolated.httpShouldSetCookies)
        XCTAssertEqual(isolated.httpCookieAcceptPolicy, .never)
        XCTAssertFalse(isolated.waitsForConnectivity)
        XCTAssertEqual(isolated.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertEqual(isolated.timeoutIntervalForRequest, 60)
        XCTAssertEqual(isolated.timeoutIntervalForResource, 3_600)
        XCTAssertEqual(isolated.httpMaximumConnectionsPerHost, 1)
        for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"] {
            XCTAssertEqual(isolated.connectionProxyDictionary?[key] as? Int, 0, key)
        }
        let request = QwenModelDownloader.request(QwenModelPin.originURL)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.httpBodyStream)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.allHTTPHeaderFields, ["Accept": "application/octet-stream", "Accept-Encoding": "identity"])
        XCTAssertEqual(isolated.protocolClasses?.count, 1, "In-process interception survives isolation")
    }

    func testRealDownloaderStreamsTinyChunksHashesExactBytesAndStorePublishesAfterExplicitRequest() async throws {
        let fixture = TinyQwenFixture()
        PricingHTTPStub.install { stub in
            let response = HTTPURLResponse(url: stub.request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": "\(fixture.data.count)", "Content-Encoding": "identity"])!
            stub.client?.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            for offset in stride(from: 0, to: fixture.data.count, by: 7) {
                stub.client?.urlProtocol(stub, didLoad: fixture.data.subdata(in: offset..<min(offset + 7, fixture.data.count)))
            }
            stub.client?.urlProtocolDidFinishLoading(stub)
        }
        let home = try SyntheticHome(createRoots: false)
        let downloader = self.downloader
        let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact,
                                   transport: .init { fd, artifact, reserve, progress in
            try await downloader.download(into: fd, artifact: artifact, minimumFreeBytes: reserve, progress: progress)
        }, reserveBytes: 0)
        let absent = await store.state()
        XCTAssertEqual(absent, .notInstalled)
        XCTAssertTrue(PricingHTTPStub.capturedRequests.isEmpty)
        try await store.download(progress: { _ in })
        let state = await store.state()
        XCTAssertEqual(state, .installed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(store.loadablePath()))), fixture.data)
        XCTAssertEqual(PricingHTTPStub.capturedRequests.map(\.url), [QwenModelPin.originURL])
    }

    func testRealDownloaderRejectsHTTPEncodingLengthUnapprovedAndNonHTTPResponsesWithoutRetry() async throws {
        let fixture = TinyQwenFixture()
        let cases: [(QwenModelError, (PricingHTTPStub) -> Void)] = [
            (.httpStatus(503), { $0.respond(Data(), status: 503) }),
            (.httpStatus(307), { $0.respond(Data(), status: 307) }),
            (.unexpectedResponse, { $0.respond(fixture.data, headers: ["Content-Encoding": "gzip"]) }),
            (.sizeMismatch, { $0.respond(fixture.data, headers: ["Content-Length": "1"]) }),
            (.untrustedRedirect, { $0.respond(fixture.data, url: URL(string: "https://evil.invalid/model")!) }),
            (.unexpectedResponse, { stub in
                stub.client?.urlProtocol(stub, didReceive: URLResponse(url: stub.request.url!, mimeType: nil,
                                                                      expectedContentLength: 64, textEncodingName: nil),
                                         cacheStoragePolicy: .notAllowed)
                stub.client?.urlProtocolDidFinishLoading(stub)
            }),
            (.timedOut, { $0.fail(URLError(.timedOut)) }),
            (.network(code: URLError.notConnectedToInternet.rawValue), { $0.fail(URLError(.notConnectedToInternet)) })
        ]
        for (error, response) in cases {
            PricingHTTPStub.install(response)
            try await withStagingFile { fd, _ in
                await expectQwenError(error) {
                    _ = try await self.downloader.download(into: fd, artifact: fixture.artifact, minimumFreeBytes: 0, progress: { _ in })
                }
            }
            XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1, "\(error) must not retry")
        }
    }

    func testRealDownloaderTruncationAndOverflowCannotPublishAndDigestMismatchIsCaughtByStore() async throws {
        let fixture = TinyQwenFixture()
        var wrongDigest = fixture.data
        wrongDigest[wrongDigest.count - 1] ^= 1
        for (body, error) in [(Data(fixture.data.dropLast()), QwenModelError.sizeMismatch),
                              (fixture.data + Data([0]), .sizeMismatch), (wrongDigest, .digestMismatch)] {
            PricingHTTPStub.install { $0.respond(body) }
            let home = try SyntheticHome(createRoots: false)
            let downloader = self.downloader
            let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact,
                                       transport: .init { fd, artifact, reserve, progress in
                try await downloader.download(into: fd, artifact: artifact, minimumFreeBytes: reserve, progress: progress)
            }, reserveBytes: 0)
            await expectQwenError(error) { try await store.download(progress: { _ in }) }
            XCTAssertNil(store.loadablePath())
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: home.path("LocalModels").path).isEmpty)
        }
        PricingHTTPStub.install { $0.respond(fixture.data + Data([0])) }
        try await withStagingFile { fd, url in
            await expectQwenError(.sizeMismatch) {
                _ = try await self.downloader.download(into: fd, artifact: fixture.artifact, minimumFreeBytes: 0, progress: { _ in })
            }
            XCTAssertLessThanOrEqual(try Data(contentsOf: url).count, fixture.data.count,
                                     "Even without the store, the stream must never write beyond its bound")
        }
    }

    func testInProcessRedirectCallbacksAllowPinnedCDNAndRejectCredentialsForeignTargetsAndThirdHop() async throws {
        let fixture = TinyQwenFixture()
        let cdn = URL(string: "https://\(QwenModelPin.cdnHost)\(QwenModelPin.cdnPath)?signature=synthetic")!
        PricingHTTPStub.install { stub in
            if stub.request.url == QwenModelPin.originURL { self.redirect(stub, to: cdn) }
            else { stub.respond(fixture.data) }
        }
        try await withStagingFile { fd, _ in
            let digest = try await self.downloader.download(into: fd, artifact: fixture.artifact, minimumFreeBytes: 0, progress: { _ in })
            XCTAssertEqual(digest, fixture.artifact.sha256)
        }
        XCTAssertEqual(PricingHTTPStub.capturedRequests.map(\.url), [QwenModelPin.originURL, cdn])
        for target in [URL(string: "https://evil.invalid/model")!,
                       URL(string: "https://user:password@\(QwenModelPin.cdnHost)\(QwenModelPin.cdnPath)")!] {
            PricingHTTPStub.install { self.redirect($0, to: target) }
            try await withStagingFile { fd, _ in
                await expectQwenError(.untrustedRedirect) {
                    _ = try await self.downloader.download(into: fd, artifact: fixture.artifact, minimumFreeBytes: 0, progress: { _ in })
                }
            }
            XCTAssertEqual(PricingHTTPStub.capturedRequests.map(\.url), [QwenModelPin.originURL])
        }
        PricingHTTPStub.install { self.redirect($0, to: cdn) }
        try await withStagingFile { fd, _ in
            await expectQwenError(.untrustedRedirect) {
                _ = try await self.downloader.download(into: fd, artifact: fixture.artifact, minimumFreeBytes: 0, progress: { _ in })
            }
        }
        XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 3, "The third redirect is refused before a fourth request")
    }

    func testPreCancelledDownloaderNeverStartsURLProtocolOrWritesBytes() async throws {
        let fixture = TinyQwenFixture()
        PricingHTTPStub.install { stub in
            XCTFail("A pre-cancelled download must not start a request")
            stub.fail(URLError(.cancelled))
        }
        try await withStagingFile { fd, url in
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                XCTAssertTrue(Task.isCancelled, "Cancellation precedes downloader registration")
                return try await self.downloader.download(
                    into: fd, artifact: fixture.artifact, minimumFreeBytes: 0, progress: { _ in }
                )
            }
            await expectQwenError(.cancelled) { _ = try await task.value }
            XCTAssertTrue(try Data(contentsOf: url).isEmpty)
            XCTAssertTrue(PricingHTTPStub.capturedRequests.isEmpty,
                          "Cancellation before start must return without dispatching even an in-process request")
        }
    }

    func testRealDownloaderCancellationReturnsCancelledWithoutRetryOrPublishing() async throws {
        let fixture = TinyQwenFixture()
        let started = expectation(description: "in-process request held")
        PricingHTTPStub.install { _ in started.fulfill() }
        try await withStagingFile { fd, url in
            let task = Task {
                try await self.downloader.download(into: fd, artifact: fixture.artifact, minimumFreeBytes: 0, progress: { _ in })
            }
            await fulfillment(of: [started], timeout: 2)
            task.cancel()
            await expectQwenError(.cancelled) { _ = try await task.value }
            XCTAssertTrue(try Data(contentsOf: url).isEmpty)
        }
        XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1)
    }

    private func redirect(_ stub: PricingHTTPStub, to target: URL) {
        let response = HTTPURLResponse(url: stub.request.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: nil)!
        stub.client?.urlProtocol(stub, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
    }

    private func withStagingFile(_ body: (Int32, URL) async throws -> Void) async throws {
        let home = try SyntheticHome(createRoots: false)
        let url = home.path("synthetic.partial")
        let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        try await body(fd, url)
    }
}
