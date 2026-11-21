import Foundation

// Local-only client for the optional pet expressions (`PetExpression.swift`).
//
// Exactly one fixed endpoint on the loopback interface (Ollama's
// non-streaming `/api/generate`), one fixed model name, a fixed prompt of at
// most 1 KiB, no tools, no system/config discovery, no process launch, no
// download and no cloud fallback. Ephemeral session: no cookies, cache,
// credentials or proxies; redirects and authentication challenges are
// refused. The reply is read as a byte stream and abandoned beyond
// `maxResponseBytes`; the whole exchange is bounded by `deadline`. Any
// failure (no server, model missing, timeout, oversize or invalid output)
// yields nil: the pet simply shows no accent. Nothing is retried, logged or
// stored.
//
// Prerequisite (user action, never performed by the app): a local Ollama
// server listening on 127.0.0.1:11434 with the model pulled, e.g.
// `ollama pull qwen2.5:1.5b`. The model is an untested starting candidate;
// its choices have not been benchmarked.

/// Sends one request and returns at most `maxBytes` of the reply body.
/// Injectable for tests; must honour task cancellation.
public struct PetExpressionTransport: Sendable {
    public var send: @Sendable (URLRequest, _ maxBytes: Int) async throws -> Data

    public init(send: @escaping @Sendable (URLRequest, _ maxBytes: Int) async throws -> Data) {
        self.send = send
    }

    /// The production loopback transport (one shared ephemeral session).
    public static let localOnly: PetExpressionTransport = {
        let session = LocalOnlyExpressionSession()
        return PetExpressionTransport { request, maxBytes in
            try await session.send(request, maxBytes: maxBytes)
        }
    }()
}

public struct OllamaExpressionClient: Sendable {
    public static let endpoint = URL(string: "http://127.0.0.1:11434/api/generate")!
    public static let model = "qwen2.5:1.5b"
    /// Whole exchange, including connection and model load.
    public static let deadline: TimeInterval = 3
    public static let maxResponseBytes = 4_096
    /// Generated-token budget (`num_predict`).
    public static let maxGeneratedTokens = 32
    /// How long Ollama keeps the model loaded after a request.
    public static let keepAlive = "60s"

    private let transport: PetExpressionTransport
    private let deadline: TimeInterval

    public init(transport: PetExpressionTransport = .localOnly, deadline: TimeInterval = OllamaExpressionClient.deadline) {
        self.transport = transport
        self.deadline = min(max(deadline, 0), OllamaExpressionClient.deadline)
    }

    /// The validated expression for `event`, or nil (never throws). Runs off
    /// the caller's actor; cancelling the calling task cancels the request.
    /// Legacy form (strict single-key answer).
    public func expression(for event: PetExpressionEvent, prompt: String) async -> PetExpression? {
        guard let body = await body(prompt: prompt) else { return nil }
        return PetExpressionResponse.expression(from: body, event: event)
    }

    /// The validated choice (accent and optional animation from the query's
    /// closed lists; the earlier single-key answer is also accepted), or nil.
    public func choice(for query: PetExpressionQuery, prompt: String) async -> PetExpressionChoice? {
        guard let body = await body(prompt: prompt) else { return nil }
        return PetExpressionResponse.choice(from: body, query: query)
    }

    /// One bounded exchange; nil on any failure or cancellation.
    private func body(prompt: String) async -> Data? {
        guard let request = Self.request(prompt: prompt) else { return nil }
        let transport = self.transport
        let deadline = self.deadline
        let body: Data? = await withTaskGroup(of: Data?.self) { group in
            group.addTask { try? await transport.send(request, Self.maxResponseBytes) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let body, !Task.isCancelled else { return nil }
        return body
    }

    /// The fixed request; nil if the prompt exceeds the bound.
    public static func request(prompt: String) -> URLRequest? {
        guard prompt.utf8.count <= PetExpressionPrompt.maxBytes else { return nil }
        let payload: [String: Any] = [
            "model": model,
            "prompt": prompt,
            "stream": false,
            "format": "json",
            "keep_alive": keepAlive,
            "options": [
                "num_predict": maxGeneratedTokens,
                "num_ctx": 1_024,
                "temperature": 0.7
            ]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return nil }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: deadline)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
    }

    /// Exactly the fixed loopback endpoint.
    static func isLocalEndpoint(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "http" && url.host == "127.0.0.1" && url.port == 11_434 && url.path == "/api/generate"
    }
}

/// Ephemeral loopback session that refuses redirects and challenges.
final class LocalOnlyExpressionSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private var session: URLSession!

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // No proxies of any kind (CFNetwork proxy dictionary keys).
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        configuration.timeoutIntervalForRequest = OllamaExpressionClient.deadline
        configuration.timeoutIntervalForResource = OllamaExpressionClient.deadline
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func send(_ request: URLRequest, maxBytes: Int) async throws -> Data {
        guard OllamaExpressionClient.isLocalEndpoint(request.url) else { throw URLError(.unsupportedURL) }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              OllamaExpressionClient.isLocalEndpoint(http.url) else { throw URLError(.badServerResponse) }
        if http.expectedContentLength > Int64(maxBytes) { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        data.reserveCapacity(min(maxBytes, 4_096))
        for try await byte in bytes {
            guard data.count < maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
