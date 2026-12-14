import CryptoKit
import Darwin
import Foundation

// Bundled, local-only resources of the experimental 3D pet (procedural 3D
// and painted 2.5D renderers) and the pure request → response mapping of its
// `pet3d://app/` scheme. Nothing here touches the network; the app never
// downloads 3D code or assets.

/// One allowlisted resource, served only at its exact path.
struct Pet3DResourceFile: Equatable, Sendable {
    let path: String
    let mimeType: String
    let maxBytes: Int
    /// Pinned SHA-256 (lowercase hex) for vendored third-party files.
    let sha256: String?
}

/// The complete allowlist. Paths are relative to the `Pet3D` resource
/// directory; anything not listed is never read or served.
enum Pet3DResourceManifest {
    static let directoryName = "Pet3D"
    /// SwiftPM's resource bundle for the app target (`<package>_<target>`).
    static let resourceBundleName = "CopilotAgentsMonitoring_CopilotAgentsMonitoring.bundle"
    static let indexPath = "index.html"

    /// three.js r187 (npm three@0.187.0), byte-identical to the registry
    /// tarball; keep in sync with ThirdParty/three.pin.
    static let files: [Pet3DResourceFile] = [
        Pet3DResourceFile(path: indexPath, mimeType: "text/html; charset=utf-8", maxBytes: 64 * 1024, sha256: nil),
        Pet3DResourceFile(path: "pet3d.css", mimeType: "text/css; charset=utf-8", maxBytes: 64 * 1024, sha256: nil),
        Pet3DResourceFile(path: "pet3d.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 256 * 1024, sha256: nil),
        Pet3DResourceFile(path: "pet3d-rigs.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 64 * 1024, sha256: nil),
        Pet3DResourceFile(path: "pet-boot.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 256 * 1024, sha256: nil),
        Pet3DResourceFile(path: "pet25d.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 256 * 1024, sha256: nil),
        Pet3DResourceFile(path: "pet25d-page.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 256 * 1024, sha256: nil),
        // Painted 2.5D cat (scripts/import-pet25d-assets.mjs).
        Pet3DResourceFile(
            path: "pet25d-cat-rigs.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 1536 * 1024, sha256: nil
        ),
        Pet3DResourceFile(
            path: "pet25d-cat-walk.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 512 * 1024, sha256: nil
        ),
        Pet3DResourceFile(
            path: "pet25d-cat-trans.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 512 * 1024, sha256: nil
        ),
        Pet3DResourceFile(
            path: "pet25d-cat-totype.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 512 * 1024, sha256: nil
        ),
        // Rebound v5 raster-cutout dog (pet2-5/build_dog_atlas_runtime.py,
        // then scripts/import-pet25d-assets.mjs). Turn is nested in walk.
        Pet3DResourceFile(
            path: "pet25d-dog-rigs.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 2 * 1024 * 1024, sha256: nil
        ),
        Pet3DResourceFile(
            path: "pet25d-dog-walk.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 1536 * 1024, sha256: nil
        ),
        Pet3DResourceFile(
            path: "pet25d-dog-trans.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 3 * 1024 * 1024, sha256: nil
        ),
        Pet3DResourceFile(
            path: "pet25d-dog-totype.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 1536 * 1024, sha256: nil
        ),
        Pet3DResourceFile(
            path: "vendor/three.module.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 2 * 1024 * 1024,
            sha256: "104f56145899722094556490d787aae0617cc2fc3382f31df02d724ea1aee341"
        ),
        Pet3DResourceFile(
            path: "vendor/three.core.js", mimeType: "text/javascript; charset=utf-8", maxBytes: 4 * 1024 * 1024,
            sha256: "613e370f76638fdef83926642bf256dc9615684922de1ce1f63a8583e5d78578"
        ),
    ]

    // Includes the v5 dog's lossless layers/flipbooks; individual files remain
    // bounded above and third-party pins are unchanged.
    static let totalMaxBytes = 12 * 1024 * 1024

    /// The allowlisted file for a raw, still percent-encoded URL path ("/x"
    /// form, e.g. `URLComponents.percentEncodedPath`; never the decoded
    /// `URL.path`). "" and "/" mean the index. Exact byte match only, no
    /// decoding or normalisation: "%69ndex.html", a trailing "/", "..",
    /// "//" and the like never match.
    static func file(forURLPath urlPath: String) -> Pet3DResourceFile? {
        let relative: String
        if urlPath.isEmpty || urlPath == "/" {
            relative = indexPath
        } else if urlPath.hasPrefix("/") {
            relative = String(urlPath.dropFirst())
        } else {
            return nil
        }
        return files.first { $0.path == relative }
    }
}

/// Verified resource bytes, held in memory for the scheme handler (no disk
/// access while the page loads).
struct Pet3DResourcePayload: Sendable, Equatable {
    let files: [String: Data]

    func data(for file: Pet3DResourceFile) -> Data? { files[file.path] }
}

/// Finds the `Pet3D` directory without ever trapping (SwiftPM's generated
/// `Bundle.module` accessor calls `fatalError` when the bundle is missing,
/// so it is deliberately not used).
enum Pet3DResourceLocator {
    /// Where the resource bundle can be, in order:
    /// 1. `Contents/Resources/` of the packaged app (scripts/install-app.sh
    ///    copies every SwiftPM `*.bundle` there);
    /// 2. next to the executable (`swift run` / `swift build` output).
    static func candidateBundleURLs(resourceURL: URL?, bundleURL: URL, executableURL: URL?) -> [URL] {
        var urls: [URL] = []
        if let resourceURL { urls.append(resourceURL.appendingPathComponent(Pet3DResourceManifest.resourceBundleName)) }
        urls.append(bundleURL.appendingPathComponent(Pet3DResourceManifest.resourceBundleName))
        if let executableURL {
            urls.append(executableURL.deletingLastPathComponent()
                .appendingPathComponent(Pet3DResourceManifest.resourceBundleName))
        }
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// Both flat (SwiftPM command-line build) and `Contents/Resources`
    /// bundle layouts.
    static func candidateDirectories(bundleURL: URL) -> [URL] {
        [
            bundleURL.appendingPathComponent(Pet3DResourceManifest.directoryName, isDirectory: true),
            bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
                .appendingPathComponent(Pet3DResourceManifest.directoryName, isDirectory: true),
        ]
    }

    static func locate(in bundle: Bundle = .main) -> URL? {
        let bundles = candidateBundleURLs(
            resourceURL: bundle.resourceURL, bundleURL: bundle.bundleURL, executableURL: bundle.executableURL
        )
        for bundleURL in bundles {
            for directory in candidateDirectories(bundleURL: bundleURL) where Pet3DResourceLoader.isRealDirectory(directory) {
                return directory
            }
        }
        return nil
    }
}

/// Reads and verifies every allowlisted file (plain files only, no symlinks,
/// bounded sizes, pinned hashes). Synchronous; callers run it off the main thread.
enum Pet3DResourceLoader {
    static func loadFromMainBundle() -> Result<Pet3DResourcePayload, Pet3DFailure> {
        guard let directory = Pet3DResourceLocator.locate() else { return .failure(.resourcesMissing) }
        return load(directory: directory)
    }

    static func load(directory: URL) -> Result<Pet3DResourcePayload, Pet3DFailure> {
        guard isRealDirectory(directory) else { return .failure(.resourcesMissing) }
        var files: [String: Data] = [:]
        var total = 0
        for file in Pet3DResourceManifest.files {
            let url = directory.appendingPathComponent(file.path, isDirectory: false)
            switch read(url, maxBytes: file.maxBytes) {
            case .missing: return .failure(.resourcesMissing)
            case .invalid: return .failure(.resourcesInvalid)
            case .data(let data):
                if let pinned = file.sha256, sha256Hex(data) != pinned { return .failure(.resourcesInvalid) }
                total += data.count
                guard total <= Pet3DResourceManifest.totalMaxBytes else { return .failure(.resourcesInvalid) }
                files[file.path] = data
            }
        }
        return .success(Pet3DResourcePayload(files: files))
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func isRealDirectory(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    private enum ReadResult {
        case missing
        case invalid
        case data(Data)
    }

    /// One bounded read of a regular, non-symlinked file (O_NOFOLLOW;
    /// intermediate `vendor` directory checked with lstat too).
    private static func read(_ url: URL, maxBytes: Int) -> ReadResult {
        let parent = url.deletingLastPathComponent()
        guard isRealDirectory(parent) else { return .missing }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= off_t(maxBytes)
        else { return .invalid }
        let expected = Int(info.st_size)
        var data = Data(count: expected)
        var offset = 0
        let ok: Bool = data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return expected == 0 }
            while offset < expected {
                let count = Darwin.read(fd, base.advanced(by: offset), expected - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard ok, offset == expected else { return .invalid }
        // A file that grew after fstat is refused rather than truncated.
        var extra: UInt8 = 0
        guard Darwin.read(fd, &extra, 1) == 0 else { return .invalid }
        return .data(data)
    }
}

// MARK: - pet3d:// scheme mapping

/// Pure request → response mapping of the in-process `pet3d://app/` scheme
/// (no socket, no server). Exact origin, GET only, allowlisted paths only,
/// with the restrictive CSP on the document.
enum Pet3DScheme {
    static let scheme = "pet3d"
    static let host = "app"
    static let startURL = URL(string: "pet3d://app/index.html")

    static let contentSecurityPolicy = [
        "default-src 'none'",
        "script-src 'self'",
        "style-src 'self'",
        "img-src 'none'",
        "connect-src 'none'",
        "font-src 'none'",
        "media-src 'none'",
        "object-src 'none'",
        "frame-src 'none'",
        "child-src 'none'",
        "worker-src 'none'",
        "manifest-src 'none'",
        "frame-ancestors 'none'",
        "base-uri 'none'",
        "form-action 'none'",
    ].joined(separator: "; ")

    enum Rejection: Error, Equatable {
        case noURL
        case method
        case foreignOrigin
        case notAllowlisted
        case notLoaded
    }

    /// True for exactly `pet3d://app` (raw, not percent-encoded host) with
    /// no port, credentials, query or fragment.
    static func isAppOrigin(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return isAppOrigin(components)
    }

    private static func isAppOrigin(_ components: URLComponents) -> Bool {
        components.scheme == scheme && components.percentEncodedHost == host && components.port == nil
            && components.percentEncodedUser == nil && components.percentEncodedPassword == nil
            && components.percentEncodedQuery == nil && components.percentEncodedFragment == nil
    }

    /// The allowlisted file for `url`: exact app origin and the exact raw
    /// (percent-encoded, undecoded) path. `URL.path` is never used, because
    /// it decodes escapes and drops a trailing slash.
    static func allowlistedFile(for url: URL) -> Pet3DResourceFile? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false), isAppOrigin(components)
        else { return nil }
        return Pet3DResourceManifest.file(forURLPath: components.percentEncodedPath)
    }

    /// The document itself (main-frame navigation target).
    static func isStartURL(_ url: URL) -> Bool {
        allowlistedFile(for: url)?.path == Pet3DResourceManifest.indexPath
    }

    static func response(
        for request: URLRequest, payload: Pet3DResourcePayload
    ) -> Result<(HTTPURLResponse, Data), Rejection> {
        guard let url = request.url else { return .failure(.noURL) }
        guard (request.httpMethod ?? "GET") == "GET" else { return .failure(.method) }
        guard isAppOrigin(url) else { return .failure(.foreignOrigin) }
        guard let file = allowlistedFile(for: url) else { return .failure(.notAllowlisted) }
        guard let data = payload.data(for: file) else { return .failure(.notLoaded) }
        var headers = [
            "Content-Type": file.mimeType,
            "Content-Length": String(data.count),
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
        ]
        if file.mimeType.hasPrefix("text/html") { headers["Content-Security-Policy"] = contentSecurityPolicy }
        // Module scripts are fetched in CORS mode from this same origin.
        if file.mimeType.hasPrefix("text/javascript") { headers["Access-Control-Allow-Origin"] = "\(scheme)://\(host)" }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
        else { return .failure(.notLoaded) }
        return .success((response, data))
    }
}
