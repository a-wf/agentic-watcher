import CryptoKit
import Darwin
import Foundation

/// Why a model download, check or removal failed. Fixed, URL-free text:
/// signed redirect addresses are never shown, logged or stored.
public enum QwenModelError: Error, Equatable, Sendable {
    case unavailable
    case busy
    case insufficientSpace
    case network(code: Int)
    case timedOut
    case untrustedRedirect
    case httpStatus(Int)
    case unexpectedResponse
    case sizeMismatch
    case digestMismatch
    case notGGUF
    case storageFailed
    case cancelled
    case notInstalled

    public var message: String {
        switch self {
        case .unavailable: return "The private model folder is unavailable on this Mac."
        case .busy: return "Another model operation is still running."
        case .insufficientSpace: return "Not enough free disk space. The download needs about 1.1 GB plus a safety margin of free space."
        case .network(let code): return "Network error (\(code)). Nothing was installed."
        case .timedOut: return "The download timed out. Nothing was installed."
        case .untrustedRedirect: return "The download was redirected to an unapproved address and was stopped. Nothing was installed."
        case .httpStatus(let status): return "The model host returned HTTP \(status). Nothing was installed."
        case .unexpectedResponse: return "The model host sent an unexpected response. Nothing was installed."
        case .sizeMismatch: return "The downloaded file had the wrong size and was discarded."
        case .digestMismatch: return "The downloaded file did not match the pinned checksum and was discarded."
        case .notGGUF: return "The file is not a compatible GGUF model and was discarded."
        case .storageFailed: return "The model file could not be stored privately. Nothing was installed."
        case .cancelled: return "Cancelled. Nothing was installed."
        case .notInstalled: return "The model is not installed."
        }
    }
}

/// The expected model file (the pinned Qwen file in production; tests may
/// use small synthetic artifacts).
public struct QwenModelArtifact: Sendable, Equatable {
    public let fileName: String
    public let byteCount: Int64
    public let sha256: String

    public init(fileName: String, byteCount: Int64, sha256: String) {
        self.fileName = fileName
        self.byteCount = byteCount
        self.sha256 = sha256.lowercased()
    }

    public static let pinned = QwenModelArtifact(
        fileName: QwenModelPin.fileName, byteCount: QwenModelPin.byteCount, sha256: QwenModelPin.sha256
    )
}

/// Streams one model file into an already-open private staging descriptor.
/// Returns the lowercase hex SHA-256 of exactly the bytes written.
public struct QwenModelTransport: Sendable {
    public var fetch: @Sendable (
        _ fd: Int32, _ artifact: QwenModelArtifact, _ minimumFreeBytes: Int64,
        _ progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> String

    public init(fetch: @escaping @Sendable (Int32, QwenModelArtifact, Int64, @escaping @Sendable (Int64) -> Void) async throws -> String) {
        self.fetch = fetch
    }

    /// One GET of `QwenModelPin.originURL` (see `QwenModelDownloader`).
    public static let pinnedOrigin = QwenModelTransport { fd, artifact, minimumFreeBytes, progress in
        try await QwenModelDownloader().download(
            into: fd, artifact: artifact, minimumFreeBytes: minimumFreeBytes, progress: progress
        )
    }
}

/// The only network path for model weights. One GET of
/// `QwenModelPin.originURL`, started only by an explicit user action:
///
/// - Isolated ephemeral session: no cookies, cache, credential storage,
///   proxies or authentication (only default TLS server-trust handling); no
///   query, body or custom identifying header is sent.
/// - Redirects are checked before anything is sent to the new address: at
///   most `QwenModelPin.maxRedirects`, each only to the exact verified CDN
///   host and path (any signed query is passed through untouched and never
///   logged, shown or stored). Anything else fails closed.
/// - The final response must be HTTP 200 from the origin or that CDN path,
///   without content encoding, and (if announced) exactly the expected
///   length. The body is streamed to the staging descriptor with an
///   incremental SHA-256, never beyond the expected byte count, with free
///   space re-checked as it grows; 60 s idle and 60 min total timeouts.
public struct QwenModelDownloader: Sendable {
    public static let idleTimeout: TimeInterval = 60
    public static let totalTimeout: TimeInterval = 60 * 60

    private let makeConfiguration: @Sendable () -> URLSessionConfiguration

    public init() {
        makeConfiguration = { .ephemeral }
    }

    /// Test seam: base configuration (e.g. `protocolClasses` stubs); the
    /// isolation settings are applied on top.
    init(configuration: @escaping @Sendable () -> URLSessionConfiguration) {
        makeConfiguration = configuration
    }

    public func download(
        into fd: Int32, artifact: QwenModelArtifact, minimumFreeBytes: Int64,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> String {
        try await QwenModelFetch(
            fd: fd, artifact: artifact, minimumFreeBytes: minimumFreeBytes, progress: progress
        ).run(configuration: Self.isolated(makeConfiguration()))
    }

    static func isolated(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        configuration.timeoutIntervalForRequest = idleTimeout
        configuration.timeoutIntervalForResource = totalTimeout
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.httpAdditionalHeaders = nil
        return configuration
    }

    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: idleTimeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    /// Free bytes on the descriptor's volume (nil if unknown).
    static func freeBytes(_ fd: Int32) -> Int64? {
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else { return nil }
        let (product, overflow) = Int64(info.f_bavail).multipliedReportingOverflow(by: Int64(info.f_bsize))
        return overflow ? Int64.max : product
    }
}

/// One bounded streamed GET. Delegate callbacks run on one serial queue.
///
/// Start, cancellation and completion are ordered by `lock`, not by queue
/// scheduling:
/// - The continuation is registered and the task resumed in one critical
///   section. A cancellation recorded before that resumes the caller with
///   `.cancelled` right there; the task is then never resumed (no request
///   is sent) and only the session is torn down.
/// - A cancellation after registration marks the failure and cancels the
///   resumed task; its `didCompleteWithError` then delivers the result.
/// - The continuation is taken (and cleared) under the lock by exactly one
///   party, so the caller is resumed exactly once even if cancellation and
///   completion race; a completion for a never-started task finds nothing
///   to resume and is ignored.
private final class QwenModelFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let progressStep: Int64 = 4 << 20
    private static let spaceCheckStep: Int64 = 64 << 20

    private let fd: Int32
    private let artifact: QwenModelArtifact
    private let minimumFreeBytes: Int64
    private let progress: @Sendable (Int64) -> Void

    // Guarded by `lock` (touched by the caller, its cancellation handler
    // and the delegate queue).
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var cancelRequested = false
    private var failure: QwenModelError?

    // Delegate queue only.
    private var hasher = SHA256()
    private var received: Int64 = 0
    private var lastReported: Int64 = 0
    private var lastSpaceCheck: Int64 = 0
    private var redirects = 0

    init(fd: Int32, artifact: QwenModelArtifact, minimumFreeBytes: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.fd = fd
        self.artifact = artifact
        self.minimumFreeBytes = minimumFreeBytes
        self.progress = progress
    }

    func run(configuration: URLSessionConfiguration) async throws -> String {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: QwenModelDownloader.request(QwenModelPin.originURL))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                lock.lock()
                if cancelRequested {
                    // Cancelled before start: never resume the task.
                    lock.unlock()
                    continuation.resume(throwing: QwenModelError.cancelled)
                    return
                }
                self.continuation = continuation
                // Resumed inside the critical section, so a later cancel
                // always follows the resume and ends in didCompleteWithError.
                // (`resume` only schedules work; delegate callbacks run on
                // the delegate queue, so this never waits on them.)
                task.resume()
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            cancelRequested = true
            if failure == nil { failure = .cancelled }
            lock.unlock()
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirects += 1
        // Checked before anything is sent to the new location.
        guard currentFailure == nil, redirects <= QwenModelPin.maxRedirects,
              [301, 302, 303, 307, 308].contains(response.statusCode),
              QwenModelPin.isOrigin(response.url) || QwenModelPin.isApprovedRedirect(response.url),
              let next = request.url, QwenModelPin.isApprovedRedirect(next) else {
            fail(.untrustedRedirect)
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(QwenModelDownloader.request(next))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(
            challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                ? .performDefaultHandling : .cancelAuthenticationChallenge,
            nil
        )
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            fail(.unexpectedResponse)
            completionHandler(.cancel)
            return
        }
        let approved = redirects == 0 ? QwenModelPin.isOrigin(http.url) : QwenModelPin.isApprovedRedirect(http.url)
        guard approved else {
            fail(.untrustedRedirect)
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 else {
            fail(.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity" else {
            fail(.unexpectedResponse)
            completionHandler(.cancel)
            return
        }
        guard http.expectedContentLength == -1 || http.expectedContentLength == artifact.byteCount else {
            fail(.sizeMismatch)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard currentFailure == nil else { return }
        let count = Int64(data.count)
        guard received + count <= artifact.byteCount else {
            fail(.sizeMismatch)
            dataTask.cancel()
            return
        }
        guard Self.writeAll(fd, data) else {
            fail(errno == ENOSPC || errno == EDQUOT ? .insufficientSpace : .storageFailed)
            dataTask.cancel()
            return
        }
        hasher.update(data: data)
        received += count
        if received - lastSpaceCheck >= Self.spaceCheckStep {
            lastSpaceCheck = received
            if let free = QwenModelDownloader.freeBytes(fd), free - (artifact.byteCount - received) < minimumFreeBytes {
                fail(.insufficientSpace)
                dataTask.cancel()
                return
            }
        }
        if received - lastReported >= Self.progressStep || received == artifact.byteCount {
            lastReported = received
            progress(received)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let failure = self.failure
        lock.unlock()
        // nil only for a task cancelled before it was started (the caller was
        // already resumed with `.cancelled` at registration) or a repeat call.
        guard let continuation else { return }
        if let failure {
            continuation.resume(throwing: failure)
        } else if let error {
            continuation.resume(throwing: Self.map(error))
        } else if received != artifact.byteCount {
            continuation.resume(throwing: QwenModelError.sizeMismatch)
        } else {
            continuation.resume(returning: hasher.finalize().map { String(format: "%02x", $0) }.joined())
        }
    }

    private func fail(_ error: QwenModelError) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
    }

    private var currentFailure: QwenModelError? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    private static func map(_ error: Error) -> QwenModelError {
        guard let urlError = error as? URLError else { return .network(code: (error as NSError).code) }
        switch urlError.code {
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        case .dataLengthExceedsMaximum: return .sizeMismatch
        case .httpTooManyRedirects, .redirectToNonExistentLocation: return .untrustedRedirect
        default: return .network(code: urlError.code.rawValue)
        }
    }
}
