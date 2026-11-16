import Foundation
@testable import CAMCore

@MainActor
final class PricingRecordingService {
    struct Request {
        let period: TokenPeriod
        let pricing: ModelPricingSnapshot
        let completion: @Sendable (TokenUsageSnapshot?) -> Void
    }
    var requests: [Request] = []
    var resets = 0
    func requestTokenUsage(period: TokenPeriod, pricing: ModelPricingSnapshot,
                           completion: @escaping @Sendable (TokenUsageSnapshot?) -> Void) {
        requests.append(Request(period: period, pricing: pricing, completion: completion))
    }
    func resetHistory() { resets += 1 }
}

private final class AppPricingHTTPStub: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    private static var calls = 0
    private static var shouldHold = false
    static var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    static func hold() { lock.lock(); shouldHold = true; lock.unlock() }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.calls += 1
        let hold = Self.shouldHold
        Self.lock.unlock()
        guard !hold else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: 503,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
enum ModelPricingAppChecks {
    @MainActor
    static func main() async throws {
        let now = Date()
        let config: @Sendable () -> URLSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [AppPricingHTTPStub.self]
            return configuration
        }
        let pricingService = ModelPricingService(storeLocation: .inMemory, sessionConfiguration: config, now: { now })
        let transport = PricingRecordingService()
        let app = PricingAppProbe(transport, pricingService: pricingService)
        let refreshed = ModelPricingSnapshot(revision: 1, source: .modelsDev, fetchedAt: now,
                                             coverage: ModelsDevCatalog.Coverage(), entries: [:])
        func usage(_ request: PricingRecordingService.Request, pricing: ModelPricingSnapshot? = nil,
                   tokens: Int64 = 10) -> TokenUsageSnapshot {
            var counts = TokenCounts()
            counts.calls = 1
            counts.input = TokenStat(sum: tokens, known: 1)
            counts.output = TokenStat(sum: 0, known: 1)
            return TokenUsageBuilder(calendar: app.headerCalendar, now: now,
                                     period: request.period, pricing: pricing ?? request.pricing).build(
                rows: [StoredRecordUsage(quarter: QuarterBucket.of(now), sessionKey: "fixture",
                                         provider: "", model: "", counts: counts, latestAt: now)],
                tools: [], quotas: [], earliestQuarter: QuarterBucket.of(now),
                hasAnyData: true, lane: TokenLaneStatus(), retentionDays: 180, title: { _ in nil }
            )
        }
        func settle() async { try? await Task.sleep(nanoseconds: 20_000_000) }
        func until(_ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(3)
            while !condition(), Date() < deadline { await settle() }
            assert(condition(), "Timed out waiting for fixture callback")
        }
        assert(AppPricingHTTPStub.count == 0)
        app.checkedHeaderRequest()
        app.requestTokenUsage()
        assert(transport.requests.count == 2)
        let oldHeader = transport.requests[0]
        let oldTokens = transport.requests[1]
        oldHeader.completion(usage(oldHeader))
        oldTokens.completion(usage(oldTokens))
        await settle()
        assert(app.headerSummary?.tokens == 10)
        assert(app.tokenUsage?.pricingRevision == 0)

        app.checkedActivate(refreshed)
        assert(app.headerSummary == nil)
        assert(transport.requests.count == 4, "Visible tab and header re-query immediately")
        let newHeader = transport.requests[2]
        let newTokens = transport.requests[3]
        assert(newHeader.pricing.revision == 1 && newTokens.pricing.revision == 1)
        oldHeader.completion(usage(oldHeader, tokens: 999))
        oldTokens.completion(usage(oldTokens, tokens: 999))
        await settle()
        assert(app.headerSummary == nil, "Old-generation header response must not reappear")
        assert(app.tokenUsage?.totals.input.sum != 999, "Superseded token ticket must not apply")
        // Even a current ticket is unusable if its pricing revision is old.
        newHeader.completion(usage(newHeader, pricing: .bundled, tokens: 888))
        newTokens.completion(usage(newTokens, pricing: .bundled, tokens: 888))
        await settle()
        assert(app.headerSummary == nil && !app.headerSummaryUnavailable)
        assert(app.tokenUsage?.pricingRevision == 0 && app.tokenUsage?.totals.input.sum == 10,
               "Wrong-priced response must leave the prior display untouched, not apply its 888 tokens")
        app.requestTokenUsage()
        let accepted = transport.requests.last!
        accepted.completion(usage(accepted, tokens: 20))
        await settle()
        assert(app.tokenUsage?.pricingRevision == 1 && app.headerSummary?.tokens == 20,
               "Current Tokens response also supplies the matching header")

        app.panelTab = .agents
        let beforeHidden = transport.requests.count
        let next = ModelPricingSnapshot(revision: 2, source: .modelsDev, fetchedAt: now,
                                        coverage: nil, entries: [:])
        app.checkedActivate(next)
        assert(app.tokenUsage == nil && app.headerSummary == nil)
        assert(transport.requests.count == beforeHidden + 1, "Hidden tab still refreshes header only")
        let hidden = transport.requests.last!
        assert(hidden.pricing.revision == 2)
        hidden.completion(usage(hidden, tokens: 30))
        await settle()
        assert(app.headerSummary?.tokens == 30)
        app.checkedActivate(refreshed)
        assert(app.pricing.revision == 2 && transport.requests.count == beforeHidden + 1,
               "Older activation must do nothing")

        app.panelTab = .tokens
        app.requestTokenUsage()
        let preReset = transport.requests.last!
        app.resetHistory()
        assert(transport.resets == 1 && app.headerSummary == nil && app.tokenUsage == nil)
        assert(app.pricing.revision == 2, "History reset must not replace active prices")
        preReset.completion(usage(preReset, tokens: 777))
        hidden.completion(usage(hidden, tokens: 777))
        await settle()
        assert(app.headerSummary == nil && app.tokenUsage == nil, "Pre-reset callbacks must be discarded")
        for request in transport.requests.suffix(2) { request.completion(usage(request, tokens: 40)) }
        await settle()
        assert(app.headerSummary?.tokens == 40 && app.tokenUsage?.totals.input.sum == 40)

        // Exercise the real async manual-refresh and shutdown suppression.
        app.refreshModelPricing()
        app.refreshModelPricing()
        assert(app.isRefreshingPricing)
        await until { !app.isRefreshingPricing }
        assert(AppPricingHTTPStub.count == 1, "Repeated click must not issue another request")
        assert(app.pricingRefreshError == ModelPricingRefreshError.httpStatus(503).message)
        assert(app.pricing.revision == 2 && app.headerSummary?.tokens == 40)
        AppPricingHTTPStub.hold()
        app.refreshModelPricing()
        assert(app.pricingRefreshError == nil)
        await until { AppPricingHTTPStub.count == 2 }
        app.checkedCancel()
        assert(!app.isRefreshingPricing)
        await settle()
        assert(app.pricingRefreshError == nil && app.pricing.revision == 2,
               "Late cancellation completion must publish neither error nor prices")
        print("PASS pricing-app: visible/hidden requery, revision gates, reset, manual failure, shutdown")
    }
}
