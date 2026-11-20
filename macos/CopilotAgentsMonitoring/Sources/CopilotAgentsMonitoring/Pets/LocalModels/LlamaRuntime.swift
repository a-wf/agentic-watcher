import CAMCore
import CLlamaBridge
import Foundation
import Security

/// Whether the privately bundled llama.cpp runtime can be used.
enum LlamaRuntimeAvailability: Equatable, Sendable {
    case unchecked
    /// The pinned framework requires macOS 13.3 or later (the app itself
    /// still launches on macOS 13.0; only this engine is unavailable).
    case unsupportedOS
    case unsupportedHardware
    case unavailable(String)
    /// Validated (and, after the first load, opened).
    case ready

    var message: String? {
        switch self {
        case .unchecked, .ready: return nil
        case .unsupportedOS: return "The integrated model needs macOS 13.3 or later."
        case .unsupportedHardware: return "The integrated model needs a Mac with Apple silicon."
        case .unavailable(let message): return message
        }
    }
}

/// Validation and the one exact-path load of the private runtime at
/// `Contents/Frameworks/llama.framework/Versions/A/llama`. Never searches
/// for, downloads or updates a runtime; any failure leaves the integrated
/// engine unavailable with a fixed message.
enum LlamaRuntime {
    private static let lock = NSLock()
    private static var openResult: LlamaRuntimeAvailability?

    /// Offline checks only (nothing is loaded or executed): OS and
    /// architecture gate, exact private layout and Mach-O identity
    /// (`LlamaRuntimeValidator`), and a valid code signature.
    static func check() -> LlamaRuntimeAvailability {
        #if arch(arm64)
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(LlamaRuntimePin.minimumMacOS) else { return .unsupportedOS }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard aw_llama_runtime_path(&buffer, buffer.count) == AW_LLAMA_OK else {
            return .unavailable(LlamaRuntimeProblem.notIncluded.message)
        }
        let binary = URL(fileURLWithPath: String(cString: buffer), isDirectory: false)
        // `<Contents>/Frameworks/llama.framework/Versions/A/llama` → `<Contents>`.
        var contents = binary
        for _ in 0..<(LlamaRuntimePin.directoryComponents.count + 1) { contents.deleteLastPathComponent() }
        guard LlamaRuntimeValidator.binaryURL(contentsDirectory: contents).path == binary.path else {
            return .unavailable(LlamaRuntimeProblem.unsafeLayout.message)
        }
        if let problem = LlamaRuntimeValidator.validate(contentsDirectory: contents) {
            return .unavailable(problem.message)
        }
        guard signatureIsValid(LlamaRuntimeValidator.frameworkURL(contentsDirectory: contents)) else {
            return .unavailable("The integrated model runtime's code signature is not valid.")
        }
        return .ready
        #else
        return .unsupportedHardware
        #endif
    }

    /// Checks, then opens the runtime once per process (later calls return
    /// the first result). Call off the main thread.
    static func open() -> LlamaRuntimeAvailability {
        lock.lock()
        defer { lock.unlock() }
        if let openResult { return openResult }
        let checked = check()
        guard checked == .ready else {
            openResult = checked
            return checked
        }
        let status = aw_llama_runtime_open()
        let result: LlamaRuntimeAvailability
        if status == AW_LLAMA_OK {
            result = .ready
        } else if status == AW_LLAMA_ERR_ENVIRONMENT {
            result = .unavailable("The integrated model runtime is not loaded while dynamic-loader overrides (DYLD_*) are set.")
        } else if status == AW_LLAMA_ERR_SYMBOL || status == AW_LLAMA_ERR_IMAGE {
            result = .unavailable("The integrated model runtime is incompatible with this app version.")
        } else {
            result = .unavailable("The integrated model runtime could not be loaded.")
        }
        openResult = result
        return result
    }

    /// Strict validation of the framework's own signature (the packaged
    /// app is ad-hoc signed; this detects modification after signing).
    static func signatureIsValid(_ framework: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(framework as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSStrictValidate) | UInt32(kSecCSCheckAllArchitectures))
        return SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
    }
}
