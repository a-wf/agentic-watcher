import Foundation
import XCTest
@testable import CAMCore

func pricingCatalog(input: Double = 2, output: Double = 8) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "openai": ["id": "openai", "models": [
            "gpt-5.1": ["id": "gpt-5.1", "last_updated": "2026-10-25",
                        "cost": ["input": input, "output": output, "cache_read": 0.5]]
        ]]
    ], options: [.sortedKeys])
}

func pricingSnapshot(revision: Int = 1, input: Double = 2,
                     fetchedAt: Date = ModelPricingCache.earliestFetch.addingTimeInterval(86_400)) throws -> ModelPricingSnapshot {
    let parsed = try ModelsDevCatalog.parse(pricingCatalog(input: input))
    return ModelPricingSnapshot(revision: revision, source: .modelsDev, fetchedAt: fetchedAt,
                                coverage: parsed.coverage, entries: parsed.entries)
}

/// Every URL is intercepted, including an unexpected one; never falls through
/// to the network. Held responses are released explicitly by the test.
final class PricingHTTPStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: ((PricingHTTPStub) -> Void)?
    private static var requests: [URLRequest] = []

    static func install(_ handler: @escaping (PricingHTTPStub) -> Void) {
        lock.lock()
        self.handler = handler
        requests = []
        lock.unlock()
    }

    static var capturedRequests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PricingHTTPStub.self]
        return config
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let handler = Self.handler
        Self.lock.unlock()
        if let handler { handler(self) }
        else { fail(URLError(.unsupportedURL)) }
    }

    override func stopLoading() {}

    func respond(_ data: Data, status: Int = 200, headers: [String: String] = [:], url: URL? = nil) {
        let response = HTTPURLResponse(url: url ?? request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    func fail(_ error: Error) { client?.urlProtocol(self, didFailWithError: error) }
}

final class PricingStubBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PricingHTTPStub?
    func set(_ value: PricingHTTPStub) { lock.lock(); self.value = value; lock.unlock() }
    func get() throws -> PricingHTTPStub {
        lock.lock()
        defer { lock.unlock() }
        return try XCTUnwrap(value)
    }
}
