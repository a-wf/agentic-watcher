import Foundation

// Pinned third-party artifacts for the optional integrated pet-expression
// engine. Nothing here is fetched automatically:
//
// - The llama.cpp runtime (`LlamaRuntimePin`) is embedded only by a
//   developer build that deliberately fetched and verified the pinned
//   release archive (`ThirdParty/llama-runtime.pin`,
//   `scripts/fetch-llama-runtime.sh`, `scripts/embed-llama-runtime.sh`).
//   The app never downloads, updates or searches for a runtime; it only
//   validates and loads the exact private framework inside its own bundle.
// - The Qwen weights (`QwenModelPin`) are downloaded only after the user's
//   explicit, informed consent on the Pet page (`QwenModelStore`). They are
//   never bundled with the app or stored in the repository.

/// The pinned llama.cpp prebuilt Apple framework (MIT). Keep in sync with
/// `ThirdParty/llama-runtime.pin`.
public enum LlamaRuntimePin {
    public static let tag = "b12589"
    public static let archiveURL = URL(string: "https://github.com/ggml-org/llama.cpp/releases/download/b12589/llama-b12589-xcframework.zip")!
    public static let archiveSHA256 = "598ce106b5cd47af88f7acb3575fea066e4c6516f798db03abcdb11af5a88526"
    public static let archiveBytes: Int64 = 71_198_619
    public static let license = "MIT"
    /// The framework's own deployment minimum (upstream `MACOS_MIN_OS_VERSION`).
    /// The app itself stays at macOS 13.0; only this optional engine is gated.
    public static let minimumMacOS = OperatingSystemVersion(majorVersion: 13, minorVersion: 3, patchVersion: 0)
    /// `LC_BUILD_VERSION.minos` encoding of `minimumMacOS` (xxxx.yy.zz).
    public static let minimumMacOSEncoded: UInt32 = (13 << 16) | (3 << 8)
    /// Upstream's macOS install name (`build-xcframework.sh`).
    public static let installName = "@rpath/llama.framework/Versions/Current/llama"
    public static let bundleIdentifier = "org.ggml.llama"
    /// Path of the binary inside the app's `Contents` directory. Loaded by
    /// this exact path only (never through the `Versions/Current` symlink).
    public static let directoryComponents = ["Frameworks", "llama.framework", "Versions", "A"]
    public static let binaryName = "llama"
    public static let infoPlistComponents = ["Resources", "Info.plist"]
    /// SHA-256 of upstream `include/llama.h` at the tag. The C bridge's ABI
    /// subset (`Sources/CLlamaBridge/llama_b12589_abi.h`) was transcribed
    /// from exactly this header; packaging refuses any other header.
    public static let headerSHA256 = "81de282d3c3a6e74f876c5954749efc9aabd3dd3fd3014479d5194cb4381298b"
}

/// The pinned Qwen2.5-1.5B-Instruct GGUF (Q4_K_M) weights (Apache-2.0).
public enum QwenModelPin {
    public static let displayName = "Qwen2.5-1.5B-Instruct (Q4_K_M)"
    public static let license = "Apache-2.0"
    public static let repository = "Qwen/Qwen2.5-1.5B-Instruct-GGUF"
    public static let revision = "91cad51170dc346986eccefdc2dd33a9da36ead9"
    public static let fileName = "qwen2.5-1.5b-instruct-q4_k_m.gguf"
    /// The only URL ever requested first.
    public static let originURL = URL(string: "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/91cad51170dc346986eccefdc2dd33a9da36ead9/qwen2.5-1.5b-instruct-q4_k_m.gguf")!
    public static let byteCount: Int64 = 1_117_320_736
    public static let sha256 = "6a1a2eb6d15622bf3c96857206351ba97e1af16c30d7a74ee38970e434e9407e"

    /// The verified content-addressed CDN location the origin redirects to.
    /// Only this exact host and path are followed (with any signed query,
    /// which is never logged, shown or stored); unknown mirrors fail closed.
    public static let cdnHost = "us.aws.cdn.hf.co"
    public static let cdnPath = "/xet-bridge-us/66e98ae0be5913b903da60c1/6ca5463cf24c16cd56d7ad7461524d813b07b3f29889b2fbdbb8286a7e97a14a"
    public static let maxRedirects = 2
    static let maxURLBytes = 8_192

    /// Exactly `originURL` (no other form of it).
    public static func isOrigin(_ url: URL?) -> Bool {
        url?.absoluteString == originURL.absoluteString
    }

    /// `https://us.aws.cdn.hf.co/<exact path>` with an optional query; no
    /// port, credentials, fragment or other host/path.
    public static func isApprovedRedirect(_ url: URL?) -> Bool {
        guard let url, url.absoluteString.utf8.count <= maxURLBytes,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host == cdnHost,
              components.port == nil, components.user == nil, components.password == nil,
              components.fragment == nil, components.percentEncodedPath == cdnPath else { return false }
        return true
    }
}
