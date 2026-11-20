import Foundation

/// Exact release identity, separate from Apple's numeric bundle version/build.
/// Accepts the packager's SemVer spelling (no "v" prefix or build metadata).
public struct ReleaseVersion: Sendable, Equatable, Comparable {
    public let label: String
    private let core: [Int]
    private let prerelease: [String]

    public var isPrerelease: Bool { !prerelease.isEmpty }

    public init?(_ label: String) {
        guard !label.isEmpty, label.utf8.count <= 128,
              label.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 46
              }) else { return nil }
        let parts = label.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numbers = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3 else { return nil }
        var core: [Int] = []
        for number in numbers {
            guard Self.isNumeric(String(number)), number.count == 1 || number.first != "0",
                  let value = Int(number) else { return nil }
            core.append(value)
        }
        var prerelease: [String] = []
        if parts.count == 2 {
            prerelease = parts[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard prerelease.allSatisfy({
                !$0.isEmpty && (!Self.isNumeric($0) || $0.count == 1 || $0.first != "0")
            }) else { return nil }
        }
        self.label = label
        self.core = core
        self.prerelease = prerelease
    }

    private static func isNumeric(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.core != rhs.core { return lhs.core.lexicographicallyPrecedes(rhs.core) }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) where left != right {
            let leftNumeric = isNumeric(left), rightNumeric = isNumeric(right)
            if leftNumeric && rightNumeric {
                return left.count == right.count ? left < right : left.count < right.count
            }
            if leftNumeric != rightNumeric { return leftNumeric }
            return left < right
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

public struct InstalledRelease: Sendable {
    public static let plistKey = "AgenticWatcherReleaseVersion"
    public let version: ReleaseVersion?
    public let bundleDescription: String

    public init(releaseLabel: String?, shortVersion: String?, build: String?) {
        version = releaseLabel.flatMap(ReleaseVersion.init)
        // Bundle strings are display-only, never evidence of an exact release.
        func numeric(_ value: String?) -> String? {
            guard let value, !value.isEmpty, value.utf8.count <= 64,
                  value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return nil }
            return value
        }
        switch (numeric(shortVersion), numeric(build)) {
        case let (version?, build?): bundleDescription = "Bundle \(version) (build \(build))"
        case let (version?, nil): bundleDescription = "Bundle \(version)"
        case let (nil, build?): bundleDescription = "Build \(build)"
        default: bundleDescription = "Bundle version unavailable"
        }
    }
}

public struct AvailableRelease: Sendable, Equatable {
    public let version: ReleaseVersion
    public let isPrerelease: Bool

    /// Never uses a URL supplied by the API.
    public var pageURL: URL {
        ReleaseUpdates.releasesURL.appendingPathComponent("tag").appendingPathComponent("v" + version.label)
    }

    public func comparison(to installed: ReleaseVersion?) -> ReleaseComparison {
        guard let installed else { return .installedUnknown }
        if installed < version { return .newerAvailable }
        if version < installed { return .runningNewer }
        return .current
    }
}

public enum ReleaseComparison: Sendable {
    case newerAvailable, current, runningNewer, installedUnknown
}

public enum ReleaseUpdateError: Error, Sendable {
    case unsupportedPlatform, invalidResponse, tooLarge, httpStatus(Int), noCompatibleRelease, network

    public var message: String {
        switch self {
        case .unsupportedPlatform: return "Release ZIPs support macOS 13+ on Apple Silicon (native arm64 builds) only."
        case .invalidResponse: return "GitHub returned an unexpected response or redirect."
        case .tooLarge: return "GitHub's response exceeded the size limit."
        case .httpStatus(let status): return "GitHub returned HTTP \(status). The API may be unavailable or rate limited."
        case .noCompatibleRelease: return "No compatible macos-arm64 ZIP was found in the first 30 releases."
        case .network: return "Could not check GitHub. Check your connection and retry; the request may have timed out."
        }
    }
}

/// Stateless, manual-only lookup. No persistence, app data, credentials, or asset downloads.
public enum ReleaseUpdates {
    public static let releasesURL = URL(string: "https://github.com/a-wf/agentic-watcher/releases")!
    public static let endpoint = URL(string: "https://api.github.com/repos/a-wf/agentic-watcher/releases?per_page=30&page=1")!
    public static let maxBodyBytes = 2 << 20
    public static var supportsPlatform: Bool {
        #if os(macOS) && arch(arm64)
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0)
        )
        #else
        return false
        #endif
    }

    public static func check() async throws -> AvailableRelease {
        guard supportsPlatform else { throw ReleaseUpdateError.unsupportedPlatform }
        return try await download(configuration: .ephemeral)
    }

    /// Test seam: URLProtocol stubs can be supplied; all privacy bounds still apply.
    static func download(configuration: URLSessionConfiguration) async throws -> AvailableRelease {
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: ReleaseRequestDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == endpoint else {
                throw ReleaseUpdateError.invalidResponse
            }
            guard http.statusCode == 200 else { throw ReleaseUpdateError.httpStatus(http.statusCode) }
            guard http.expectedContentLength <= Int64(maxBodyBytes) else { throw ReleaseUpdateError.tooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maxBodyBytes else { throw ReleaseUpdateError.tooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return try select(from: data)
        } catch let error as ReleaseUpdateError {
            throw error
        } catch {
            throw ReleaseUpdateError.network
        }
    }

    /// Pure selection seam: bounded first page, non-drafts, exact app/arm64 ZIP
    /// metadata. SemVer ordering, not GitHub's publication order, picks the result.
    static func select(from data: Data) throws -> AvailableRelease {
        guard data.count <= maxBodyBytes else { throw ReleaseUpdateError.tooLarge }
        struct Asset: Decodable {
            let name: String
            let state: String
            let size: Int64
            let content_type: String
        }
        struct Release: Decodable {
            let tag_name: String
            let draft: Bool
            let prerelease: Bool
            let assets: [Asset]
        }
        guard let releases = try? JSONDecoder().decode([Release].self, from: data),
              releases.count <= 30, releases.allSatisfy({ $0.assets.count <= 100 }) else {
            throw ReleaseUpdateError.invalidResponse
        }
        let candidates = releases.compactMap { release -> AvailableRelease? in
            guard !release.draft, release.tag_name.hasPrefix("v"),
                  let version = ReleaseVersion(String(release.tag_name.dropFirst())) else { return nil }
            let expected = "Agentic-Watcher-v\(version.label)-macos-arm64.zip"
            guard release.assets.contains(where: {
                $0.name == expected && $0.state == "uploaded" && $0.size > 0 && $0.size <= 1 << 30 &&
                ["application/zip", "application/x-zip-compressed", "application/octet-stream"].contains($0.content_type)
            }) else { return nil }
            return AvailableRelease(version: version, isPrerelease: release.prerelease || version.isPrerelease)
        }
        guard let newest = candidates.max(by: { $0.version < $1.version }) else {
            throw ReleaseUpdateError.noCompatibleRelease
        }
        return newest
    }
}

private final class ReleaseRequestDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil) // All redirects refused, including same-origin ones.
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
}
