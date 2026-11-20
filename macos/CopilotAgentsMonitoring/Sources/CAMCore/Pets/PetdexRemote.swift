import Foundation

/// Why a Petdex lookup or download failed. Fixed, path-free messages.
public enum PetdexError: Error, Sendable, Equatable {
    case invalidPageURL
    case network(code: Int)
    case timedOut
    case redirected
    case httpStatus(Int)
    case tooLarge
    case invalidManifest(String)
    case petNotFound
    case ambiguousPet
    case noArchive
    case untrustedArchiveURL
    case cancelled

    public var message: String {
        switch self {
        case .invalidPageURL:
            return "Enter a Petdex pet page address of the form https://petdex.dev/pets/<name>."
        case .network(let code): return "Network error (\(code)). Check the connection and try again."
        case .timedOut: return "The request timed out."
        case .redirected: return "Petdex redirected to an unexpected address; it was not followed."
        case .httpStatus(let status): return "Petdex returned HTTP \(status)."
        case .tooLarge: return "The response exceeded the size limit."
        case .invalidManifest(let what): return "The Petdex manifest was not in the expected format (\(what))."
        case .petNotFound: return "No pet with that name is in the Petdex manifest."
        case .ambiguousPet: return "The Petdex manifest lists that name more than once."
        case .noArchive: return "This pet has no ZIP download in the Petdex manifest."
        case .untrustedArchiveURL: return "The pet's ZIP address is not an approved Petdex asset address."
        case .cancelled: return "Cancelled."
        }
    }
}

/// Exact Petdex addresses. Page URLs are parsed offline; only the fixed
/// manifest and an approved archive URL are ever requested.
public enum PetdexURLPolicy {
    public static let pageHost = "petdex.dev"
    public static let assetHost = "assets.petdex.dev"
    /// The fixed public manifest endpoint (`/api/manifest/full` is never used).
    public static let manifestURL = URL(string: "https://petdex.dev/api/manifest")!
    /// The only redirect target accepted for `manifestURL` (verified 307).
    public static let manifestRedirectURL = URL(string: "https://assets.petdex.dev/manifests/petdex-v1.json")!
    /// The compact manifest's only accepted `assetBase`.
    public static let assetBase = "https://assets.petdex.dev"
    static let archivePrefix = "https://assets.petdex.dev/pets/"
    static let maxSlugBytes = 128
    static let maxURLBytes = 2_048

    /// Slug from exactly `https://petdex.dev/pets/<slug>` (optional single
    /// trailing slash): no other host/subdomain, port, credentials, query,
    /// fragment, percent-escapes or path. Nothing is requested.
    public static func slug(fromPageURL input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= maxURLBytes,
              text.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }),
              !text.contains("%"), !text.contains("\\"), !text.contains("@"),
              text.lowercased().hasPrefix("https://"),
              let components = URLComponents(string: text),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == pageHost,
              components.port == nil, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        var path = components.percentEncodedPath
        guard path.hasPrefix("/pets/") else { return nil }
        path.removeFirst("/pets/".count)
        if path.hasSuffix("/") { path.removeLast() }
        return isValidSlug(path) ? path : nil
    }

    /// `^[a-z0-9]+(-[a-z0-9]+)*$`, at most 128 bytes.
    public static func isValidSlug(_ slug: String) -> Bool {
        guard !slug.isEmpty, slug.utf8.count <= maxSlugBytes,
              !slug.hasPrefix("-"), !slug.hasSuffix("-"), !slug.contains("--") else { return false }
        return slug.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }

    public static func pageURL(slug: String) -> URL? {
        guard isValidSlug(slug) else { return nil }
        return URL(string: "https://\(pageHost)/pets/\(slug)")
    }

    /// Archive URL from a manifest value: absolute, or (compact manifest) a
    /// key relative to `assetBase`. Must be exactly
    /// `https://assets.petdex.dev/pets/<folder>/<name>.zip` with a
    /// conservative character set; nothing else is accepted.
    public static func archiveURL(_ raw: String, relativeToAssetBase: Bool) -> URL? {
        let absolute: String
        if raw.hasPrefix("https://") {
            absolute = raw
        } else if relativeToAssetBase, !raw.hasPrefix("/") {
            absolute = assetBase + "/" + raw
        } else {
            return nil
        }
        guard absolute.utf8.count <= maxURLBytes, absolute.hasPrefix(archivePrefix) else { return nil }
        let parts = absolute.dropFirst(archivePrefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let folder = String(parts[0]), name = String(parts[1])
        func safe(_ part: String, max: Int) -> Bool {
            !part.isEmpty && part.utf8.count <= max && !part.hasPrefix(".")
                && part.utf8.allSatisfy { byte in
                    (0x61...0x7A).contains(byte) || (0x41...0x5A).contains(byte) || (0x30...0x39).contains(byte)
                        || byte == 0x2D || byte == 0x5F || byte == 0x2E
                }
        }
        guard safe(folder, max: 160), safe(name, max: 96), name.lowercased().hasSuffix(".zip"), name.count > 4,
              let url = URL(string: absolute), url.scheme == "https", url.host == assetHost, url.port == nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path == "/pets/\(folder)/\(name)" else { return nil }
        return url
    }
}

/// The matching manifest entry. Attribution fields are copied verbatim
/// (bounded, sanitized) and labelled by their manifest field names;
/// nothing here is a license.
public struct PetdexListing: Sendable, Equatable {
    public enum ManifestFormat: String, Sendable, Codable {
        case legacy
        case compact
    }

    public let slug: String
    /// Manifest `displayName`.
    public let displayName: String
    /// Manifest `kind`.
    public let kind: String?
    /// Manifest `submittedBy` (the submitter credit name; may differ from
    /// the attribution shown on the Petdex page).
    public let submittedBy: String?
    public let archiveURL: URL
    /// Manifest `spriteVersionNumber`, when present.
    public let declaredVersion: PetAtlasVersion?
    /// Manifest `generatedAt`, verbatim (bounded).
    public let manifestGeneratedAt: String?
    public let manifestFormat: ManifestFormat

    public init(
        slug: String, displayName: String, kind: String?, submittedBy: String?, archiveURL: URL,
        declaredVersion: PetAtlasVersion?, manifestGeneratedAt: String?, manifestFormat: ManifestFormat
    ) {
        self.slug = slug
        self.displayName = displayName
        self.kind = kind
        self.submittedBy = submittedBy
        self.archiveURL = archiveURL
        self.declaredVersion = declaredVersion
        self.manifestGeneratedAt = manifestGeneratedAt
        self.manifestFormat = manifestFormat
    }
}

/// Decodes the public manifest: the legacy object form
/// (`{generatedAt,total,pets:[{slug,displayName,kind,submittedBy,
/// spritesheetUrl,petJsonUrl,zipUrl,spriteVersionNumber}]}`) or the compact
/// form (`{v:2,generatedAt,total,assetBase,fields,pets:[[…8 values]]}`)
/// whose exact schema is Petdex's `src/lib/public-manifest.ts`. Only the
/// entry matching the slug is validated field by field.
public enum PetdexManifest {
    public static let maxPets = 50_000
    static let compactFields = ["slug", "displayName", "kind", "submittedBy", "spritesheet", "petJson", "zip", "spriteVersionNumber"]

    public static func listing(for slug: String, in data: Data) throws -> PetdexListing {
        guard PetdexURLPolicy.isValidSlug(slug) else { throw PetdexError.invalidPageURL }
        guard data.count <= PetdexClient.maxManifestBytes else { throw PetdexError.tooLarge }
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw PetdexError.invalidManifest("not a JSON object")
        }
        guard let pets = top["pets"] as? [Any] else { throw PetdexError.invalidManifest("no pets list") }
        guard pets.count <= maxPets else { throw PetdexError.invalidManifest("too many pets") }
        let generatedAt = (top["generatedAt"] as? String).map { PetText.clean($0, maxBytes: 64) }
        if top["v"] != nil {
            return try compactListing(slug: slug, top: top, pets: pets, generatedAt: generatedAt)
        }
        let matches = pets.compactMap { $0 as? [String: Any] }.filter { ($0["slug"] as? String) == slug }
        guard !matches.isEmpty else { throw PetdexError.petNotFound }
        guard matches.count == 1 else { throw PetdexError.ambiguousPet }
        let entry = matches[0]
        return PetdexListing(
            slug: slug,
            displayName: try requiredText(entry["displayName"], field: "displayName"),
            kind: try optionalText(entry["kind"], field: "kind", maxBytes: 64),
            submittedBy: try optionalText(entry["submittedBy"], field: "submittedBy", maxBytes: 160),
            archiveURL: try archive(entry["zipUrl"], relative: false),
            declaredVersion: try version(entry["spriteVersionNumber"]),
            manifestGeneratedAt: generatedAt, manifestFormat: .legacy
        )
    }

    private static func compactListing(slug: String, top: [String: Any], pets: [Any], generatedAt: String?) throws -> PetdexListing {
        guard let v = top["v"] as? NSNumber, CFGetTypeID(v) != CFBooleanGetTypeID(), v.intValue == 2, v.doubleValue == 2,
              top["assetBase"] as? String == PetdexURLPolicy.assetBase,
              top["fields"] as? [String] == compactFields else {
            throw PetdexError.invalidManifest("unexpected compact header")
        }
        let matches = pets.compactMap { $0 as? [Any] }.filter { $0.count == compactFields.count && ($0[0] as? String) == slug }
        guard !matches.isEmpty else { throw PetdexError.petNotFound }
        guard matches.count == 1 else { throw PetdexError.ambiguousPet }
        let row = matches[0]
        return PetdexListing(
            slug: slug,
            displayName: try requiredText(row[1], field: "displayName"),
            kind: try optionalText(row[2], field: "kind", maxBytes: 64),
            submittedBy: try optionalText(row[3], field: "submittedBy", maxBytes: 160),
            archiveURL: try archive(row[6], relative: true),
            declaredVersion: try version(row[7]),
            manifestGeneratedAt: generatedAt, manifestFormat: .compact
        )
    }

    /// Display name: cleaned (`PetText.clean`, which also rejects text with no
    /// visible characters) to the same byte limit as a stored name.
    private static func requiredText(_ value: Any?, field: String) throws -> String {
        guard let raw = value as? String else { throw PetdexError.invalidManifest("\(field) missing") }
        let text = PetText.clean(raw, maxBytes: PetPackageValidator.maxDisplayNameBytes)
        guard !text.isEmpty else { throw PetdexError.invalidManifest("\(field) has no visible characters") }
        return text
    }

    private static func optionalText(_ value: Any?, field: String, maxBytes: Int) throws -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let raw = value as? String else { throw PetdexError.invalidManifest("\(field) not a string") }
        let text = PetText.clean(raw, maxBytes: maxBytes)
        return text.isEmpty ? nil : text
    }

    private static func archive(_ value: Any?, relative: Bool) throws -> URL {
        guard let value, !(value is NSNull) else { throw PetdexError.noArchive }
        guard let raw = value as? String else { throw PetdexError.invalidManifest("zip not a string") }
        guard let url = PetdexURLPolicy.archiveURL(raw, relativeToAssetBase: relative) else {
            throw PetdexError.untrustedArchiveURL
        }
        return url
    }

    private static func version(_ value: Any?) throws -> PetAtlasVersion? {
        guard let value, !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let version = PetAtlasVersion(rawValue: number.intValue), number.doubleValue == Double(number.intValue) else {
            throw PetdexError.invalidManifest("spriteVersionNumber")
        }
        return version
    }
}

/// Explicit, user-initiated Petdex requests only (never automatic).
///
/// Ephemeral session: no cookies, cache, credentials or authentication
/// (only default TLS server-trust handling), no body or query; HTTP 200
/// only; bodies streamed against hard byte limits (never relying on
/// `Content-Length` alone); 15 s idle and fixed total timeouts. Redirects
/// are validated before being followed: the manifest request may follow
/// exactly one redirect to `PetdexURLPolicy.manifestRedirectURL`; the
/// archive request follows none.
public struct PetdexClient: Sendable {
    public static let maxManifestBytes = 8 << 20
    public static let maxArchiveBytes = PetArchiveLimits.standard.maxArchiveBytes
    public static let manifestTimeout: TimeInterval = 60
    public static let archiveTimeout: TimeInterval = 120

    private let makeConfiguration: @Sendable () -> URLSessionConfiguration

    public init() {
        makeConfiguration = { .ephemeral }
    }

    /// Test seam: the base configuration (e.g. with `protocolClasses`
    /// stubs); privacy, cache and timeout settings are applied on top.
    init(configuration: @escaping @Sendable () -> URLSessionConfiguration) {
        makeConfiguration = configuration
    }

    /// One manifest GET; returns the entry for `slug`.
    public func lookUp(slug: String) async throws -> PetdexListing {
        guard PetdexURLPolicy.isValidSlug(slug) else { throw PetdexError.invalidPageURL }
        let body = try await PetdexFetch(
            url: PetdexURLPolicy.manifestURL,
            redirectTarget: PetdexURLPolicy.manifestRedirectURL,
            maxBytes: Self.maxManifestBytes,
            accept: "application/json"
        ).run(configuration: hardened(makeConfiguration(), resourceTimeout: Self.manifestTimeout))
        try Task.checkCancellation()
        return try PetdexManifest.listing(for: slug, in: body)
    }

    /// One archive GET of the listing's validated URL (no redirects).
    public func downloadArchive(_ listing: PetdexListing) async throws -> Data {
        guard PetdexURLPolicy.archiveURL(listing.archiveURL.absoluteString, relativeToAssetBase: false) == listing.archiveURL else {
            throw PetdexError.untrustedArchiveURL
        }
        return try await PetdexFetch(
            url: listing.archiveURL, redirectTarget: nil, maxBytes: Self.maxArchiveBytes, accept: "application/zip"
        ).run(configuration: hardened(makeConfiguration(), resourceTimeout: Self.archiveTimeout))
    }

    private func hardened(_ configuration: URLSessionConfiguration, resourceTimeout: TimeInterval) -> URLSessionConfiguration {
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.httpAdditionalHeaders = nil
        return configuration
    }
}

/// One bounded GET. Delegate callbacks run on one serial queue.
private final class PetdexFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let redirectTarget: URL?
    private let maxBytes: Int
    private let accept: String
    private var continuation: CheckedContinuation<Data, Error>?
    private var body = Data()
    private var failure: PetdexError?
    private var redirects = 0

    init(url: URL, redirectTarget: URL?, maxBytes: Int, accept: String) {
        self.url = url
        self.redirectTarget = redirectTarget
        self.maxBytes = maxBytes
        self.accept = accept
    }

    func run(configuration: URLSessionConfiguration) async throws -> Data {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                queue.addOperation {
                    // A cancellation before this point already cancelled the
                    // task; resuming it then completes with "cancelled".
                    self.continuation = continuation
                    task.resume()
                }
            }
        } onCancel: {
            queue.addOperation {
                if self.failure == nil { self.failure = .cancelled }
            }
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirects += 1
        // Checked before anything is sent to the new location.
        guard redirects == 1, let redirectTarget, response.url?.absoluteString == url.absoluteString,
              [301, 302, 303, 307, 308].contains(response.statusCode),
              request.url?.absoluteString == redirectTarget.absoluteString else {
            if failure == nil { failure = .redirected }
            completionHandler(nil)
            task.cancel()
            return
        }
        var next = URLRequest(url: redirectTarget, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        next.httpMethod = "GET"
        next.httpShouldHandleCookies = false
        next.setValue(accept, forHTTPHeaderField: "Accept")
        completionHandler(next)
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
            if failure == nil { failure = .invalidManifest("not an HTTP response") }
            completionHandler(.cancel)
            return
        }
        let expectedFinal = redirects == 0 ? url : redirectTarget
        guard let finalURL = http.url, finalURL.absoluteString == expectedFinal?.absoluteString else {
            if failure == nil { failure = .redirected }
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 else {
            if failure == nil { failure = .httpStatus(http.statusCode) }
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            if failure == nil { failure = .tooLarge }
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard body.count + data.count <= maxBytes else {
            failure = .tooLarge
            body = Data()
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        let result = body
        body = Data()
        if let failure {
            continuation.resume(throwing: failure)
        } else if let error {
            continuation.resume(throwing: Self.map(error))
        } else {
            continuation.resume(returning: result)
        }
    }

    private static func map(_ error: Error) -> PetdexError {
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
