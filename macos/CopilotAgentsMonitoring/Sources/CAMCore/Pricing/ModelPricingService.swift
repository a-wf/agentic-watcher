import Foundation

/// Why a manual price refresh failed. The active snapshot and the cache
/// file are unchanged in every case.
public enum ModelPricingRefreshError: Error, Sendable, Equatable {
    case network(code: Int)
    case timedOut
    /// The endpoint redirected elsewhere (not followed).
    case redirected
    case httpStatus(Int)
    /// Body larger than `ModelsDevCatalog.maxBodyBytes` (decompressed).
    case tooLarge
    /// Not the expected catalog shape, or a bound was exceeded.
    case invalidCatalog
    /// Valid catalog, but no first-party record passed the filters.
    case noUsablePrices
    /// The new rates could not be saved; they were not activated.
    case cacheWriteFailed
    case cancelled

    public var message: String {
        switch self {
        case .network(let code): return "Network error (\(code)). Check the connection and retry."
        case .timedOut: return "The request timed out. Retry later."
        case .redirected: return "The catalog redirected to another address; it was not followed."
        case .httpStatus(let status): return "The catalog returned HTTP \(status)."
        case .tooLarge: return "The catalog response exceeded the size limit."
        case .invalidCatalog: return "The catalog response was not in the expected format."
        case .noUsablePrices: return "The catalog contained no usable first-party prices."
        case .cacheWriteFailed: return "The new prices could not be saved, so they were not applied."
        case .cancelled: return "Refresh cancelled."
        }
    }
}

/// State of the on-disk cache when the service started.
public enum ModelPricingCacheState: Sendable, Equatable {
    /// No cache file: bundled rates.
    case none
    /// A valid cached catalog was loaded (offline).
    case loaded
    /// A cache file exists but failed validation: bundled rates are used and
    /// the file is replaced by the next successful refresh.
    case invalid
    /// Nothing is persisted (in-memory store or no Application Support).
    case notPersisted
}

/// Owns the active fallback-pricing snapshot and the **only** network
/// access in the app: one HTTPS GET of `ModelsDevCatalog.endpoint`, made
/// only when the user presses Refresh (never at startup, on a timer, or when
/// a tab opens; no retries).
///
/// - Request: ephemeral session; no cookies, cache, credentials or
///   authentication (challenges other than server trust are cancelled); no
///   body, query or custom headers beyond `Accept`. No session or model
///   IDs, prompts or usage data are submitted. URLSession's standard
///   headers (e.g. `User-Agent` with app/CFNetwork/Darwin versions,
///   `Accept-Language` with the system locale) and the connection itself
///   still expose app, system and network information to the server, as
///   for any HTTPS request. Redirects to any other URL are refused. 15 s
///   request (idle) and 30 s total timeouts. The decompressed body is streamed into
///   a buffer bounded by `ModelsDevCatalog.maxBodyBytes`.
/// - Response: HTTP 200 only, then `ModelsDevCatalog.parse` (bounded counts
///   and IDs, strict rate validation); zero usable records is a failure.
/// - Activation: the new snapshot is written to `ModelPricingCache`
///   atomically **before** it becomes active; any failure or cancellation
///   leaves both the cache file and the active snapshot unchanged.
/// - Single flight: concurrent `refresh()` calls share one request.
/// - Startup: `init` loads the cache synchronously from disk only (bounded,
///   validated); `initialSnapshot` is bundled when there is none.
public actor ModelPricingService {
    public nonisolated let initialSnapshot: ModelPricingSnapshot
    public nonisolated let initialCacheState: ModelPricingCacheState

    private let cache: ModelPricingCache?
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration
    private let now: @Sendable () -> Date
    private var current: ModelPricingSnapshot
    private var inFlight: Task<Result<ModelPricingSnapshot, ModelPricingRefreshError>, Never>?

    public init(storeLocation: StoreLocation = .applicationSupport) {
        self.init(storeLocation: storeLocation, sessionConfiguration: { .ephemeral }, now: { Date() })
    }

    /// Test seam: `sessionConfiguration` supplies the base configuration
    /// (e.g. with `protocolClasses` stubs); the privacy, cache and timeout
    /// settings above are always applied on top. `now` stamps downloads and
    /// bounds cached dates. `.inMemory` persists nothing.
    init(
        storeLocation: StoreLocation,
        sessionConfiguration: @escaping @Sendable () -> URLSessionConfiguration,
        now: @escaping @Sendable () -> Date
    ) {
        let cache = ModelPricingCache(location: storeLocation)
        self.cache = cache
        self.makeConfiguration = sessionConfiguration
        self.now = now
        var snapshot = ModelPricingSnapshot.bundled
        var state = ModelPricingCacheState.notPersisted
        if let cache {
            switch cache.load(now: now()) {
            case .missing: state = .none
            case .invalid: state = .invalid
            case .snapshot(let cached):
                snapshot = cached.withRevision(1)
                state = .loaded
            }
        }
        initialSnapshot = snapshot
        initialCacheState = state
        current = snapshot
    }

    /// The active snapshot.
    public var snapshot: ModelPricingSnapshot { current }

    /// Downloads, validates, saves and activates the catalog. Callers that
    /// arrive while a refresh runs share its result. Cancelling the calling
    /// task cancels the request.
    public func refresh() async -> Result<ModelPricingSnapshot, ModelPricingRefreshError> {
        if let inFlight { return await inFlight.value }
        let task = Task { await self.performRefresh() }
        inFlight = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if inFlight == task { inFlight = nil }
        return result
    }

    /// Cancels a running refresh (app shutdown).
    public func cancel() {
        inFlight?.cancel()
    }

    private func performRefresh() async -> Result<ModelPricingSnapshot, ModelPricingRefreshError> {
        let parsed: ModelsDevCatalog.Parsed
        do {
            parsed = try await Self.download(configuration: Self.hardened(makeConfiguration()))
        } catch let error as ModelPricingRefreshError {
            return .failure(Task.isCancelled ? .cancelled : error)
        } catch {
            return .failure(Task.isCancelled ? .cancelled : .invalidCatalog)
        }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let snapshot = ModelPricingSnapshot(
            revision: current.revision &+ 1, source: .modelsDev, fetchedAt: now(),
            coverage: parsed.coverage, entries: parsed.entries
        )
        if let cache {
            do {
                try cache.save(snapshot)
            } catch {
                return .failure(.cacheWriteFailed)
            }
        }
        current = snapshot
        return .success(snapshot)
    }

    // MARK: - Request (nonisolated: runs off the actor)

    static func hardened(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        return configuration
    }

    static func download(configuration: URLSessionConfiguration) async throws -> ModelsDevCatalog.Parsed {
        let body = try await BoundedDownload(
            endpoint: ModelsDevCatalog.endpoint, maxBytes: ModelsDevCatalog.maxBodyBytes
        ).run(configuration: configuration)
        try Task.checkCancellation()
        do {
            return try ModelsDevCatalog.parse(body)
        } catch ModelsDevCatalog.ParseError.noUsableRecords {
            throw ModelPricingRefreshError.noUsablePrices
        } catch ModelsDevCatalog.ParseError.tooLarge {
            throw ModelPricingRefreshError.tooLarge
        } catch {
            throw ModelPricingRefreshError.invalidCatalog
        }
    }
}

/// One bounded GET with a session-scoped delegate (redirect, auth, status
/// and size checks). Not reusable.
private final class BoundedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let endpoint: URL
    private let maxBytes: Int
    private let lock = NSLock()
    // Guarded by `lock`.
    private var body = Data()
    private var failure: ModelPricingRefreshError?
    private var continuation: CheckedContinuation<Data, Error>?
    private var task: URLSessionTask?
    private var cancelled = false

    init(endpoint: URL, maxBytes: Int) {
        self.endpoint = endpoint
        self.maxBytes = maxBytes
    }

    func run(configuration: URLSessionConfiguration) async throws -> Data {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        // Breaks the session → delegate retain cycle once finished.
        defer { session.invalidateAndCancel() }
        var request = URLRequest(
            url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15
        )
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let finalRequest = request
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: ModelPricingRefreshError.cancelled)
                    return
                }
                self.continuation = continuation
                let task = session.dataTask(with: finalRequest)
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            cancelled = true
            if failure == nil { failure = .cancelled }
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }

    /// Records the first failure (reported on completion instead of the
    /// resulting cancellation error).
    private func record(_ error: ModelPricingRefreshError) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if request.url == endpoint {
            completionHandler(request)
        } else {
            record(.redirected)
            completionHandler(nil)
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Default TLS server-trust evaluation only; never send credentials.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            record(.invalidCatalog)
            completionHandler(.cancel)
            return
        }
        if let url = http.url, url != endpoint {
            record(.redirected)
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 else {
            record(.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            record(.tooLarge)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard failure == nil else {
            lock.unlock()
            return
        }
        if body.count + data.count > maxBytes {
            failure = .tooLarge
            body = Data()
            lock.unlock()
            dataTask.cancel()
            return
        }
        body.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        let failure = self.failure
        let body = self.body
        self.body = Data()
        lock.unlock()
        if let failure {
            continuation.resume(throwing: failure)
        } else if let error {
            continuation.resume(throwing: Self.map(error))
        } else {
            continuation.resume(returning: body)
        }
    }

    private static func map(_ error: Error) -> ModelPricingRefreshError {
        guard let urlError = error as? URLError else { return .network(code: (error as NSError).code) }
        switch urlError.code {
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        case .dataLengthExceedsMaximum: return .tooLarge
        case .httpTooManyRedirects, .redirectToNonExistentLocation: return .redirected
        default: return .network(code: urlError.code.rawValue)
        }
    }
}
