import Darwin
import Foundation

/// Why the bundled llama.cpp runtime cannot be used. Fixed, path-free text.
public enum LlamaRuntimeProblem: Error, Equatable, Sendable {
    /// No framework in this build (a build made without the pinned runtime).
    case notIncluded
    /// A folder on the exact path is missing, a symbolic link, not owned by
    /// this user/root, or writable by others.
    case unsafeLayout
    /// The binary is not a single-link regular file of a sane size owned by
    /// this user/root and not writable by others.
    case unsafeFile
    case invalidBinary(String)
    case wrongArchitecture
    case wrongInstallName
    case wrongMinimumOS
    /// A dependency outside `/System/Library/Frameworks/` or `/usr/lib/`.
    case unexpectedDependency
    case invalidInfoPlist

    public var message: String {
        switch self {
        case .notIncluded: return "This build does not include the integrated model runtime."
        case .unsafeLayout: return "The integrated model runtime folder is not in the expected private layout."
        case .unsafeFile: return "The integrated model runtime file is not a private regular file."
        case .invalidBinary(let what): return "The integrated model runtime is not valid (\(what))."
        case .wrongArchitecture: return "The integrated model runtime is not a native Apple silicon (arm64-only) library."
        case .wrongInstallName: return "The integrated model runtime has an unexpected library identity."
        case .wrongMinimumOS: return "The integrated model runtime targets an unexpected macOS version."
        case .unexpectedDependency: return "The integrated model runtime depends on a non-system library."
        case .invalidInfoPlist: return "The integrated model runtime's bundle information is not the expected llama.cpp framework."
        }
    }
}

/// Offline, read-only validation of the private llama.cpp framework at
/// `Contents/Frameworks/llama.framework/Versions/A/llama` inside the app.
///
/// Opens every component without following symbolic links, checks owner
/// and permissions, then reads at most 64 KiB of the Mach-O header: thin
/// arm64 `MH_DYLIB`, exactly one `LC_ID_DYLIB` equal to the pinned install
/// name, exactly one macOS `LC_BUILD_VERSION` with the pinned minimum
/// (13.3), a code signature load command, and only absolute system
/// dependencies. The framework `Info.plist` must name `org.ggml.llama`.
/// Nothing is loaded or executed here; signature validity is checked by
/// the app (`LlamaRuntime`) before the one exact-path `dlopen`.
public enum LlamaRuntimeValidator {
    public static let maxBinaryBytes: Int64 = 256 << 20
    static let maxHeaderBytes = 64 << 10
    static let maxInfoPlistBytes = 64 << 10

    /// Exact binary path below `contents` (no validation).
    public static func binaryURL(contentsDirectory contents: URL) -> URL {
        LlamaRuntimePin.directoryComponents.reduce(contents) { $0.appendingPathComponent($1, isDirectory: true) }
            .appendingPathComponent(LlamaRuntimePin.binaryName, isDirectory: false)
    }

    /// The framework bundle folder below `contents` (no validation).
    public static func frameworkURL(contentsDirectory contents: URL) -> URL {
        LlamaRuntimePin.directoryComponents.prefix(2)
            .reduce(contents) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    /// nil when the framework passes every offline check.
    public static func validate(contentsDirectory contents: URL) -> LlamaRuntimeProblem? {
        let root = open(contents.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { return .notIncluded }
        var opened = [root]
        defer { opened.forEach { close($0) } }
        var current = root
        for (index, name) in LlamaRuntimePin.directoryComponents.enumerated() {
            let fd = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                // A missing Frameworks folder or framework is "not included";
                // anything else on the exact path is an unexpected layout.
                return errno == ENOENT && index < 2 ? .notIncluded : .unsafeLayout
            }
            opened.append(fd)
            guard safeOwnership(fd, directory: true) else { return .unsafeLayout }
            current = fd
        }
        let binary = openat(current, LlamaRuntimePin.binaryName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard binary >= 0 else { return errno == ENOENT ? .unsafeLayout : .unsafeFile }
        opened.append(binary)
        var info = stat()
        guard fstat(binary, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              safeOwnership(binary, directory: false),
              info.st_size >= 4_096, info.st_size <= maxBinaryBytes else { return .unsafeFile }
        guard let header = readPrefix(binary, maxBytes: maxHeaderBytes) else { return .invalidBinary("unreadable") }
        if let problem = inspect(machO: header) { return problem }

        var directory = current
        for (index, name) in LlamaRuntimePin.infoPlistComponents.enumerated() {
            let last = index == LlamaRuntimePin.infoPlistComponents.count - 1
            let fd = openat(directory, name, (last ? O_NONBLOCK : O_DIRECTORY) | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return .invalidInfoPlist }
            opened.append(fd)
            guard safeOwnership(fd, directory: !last) else { return .invalidInfoPlist }
            directory = fd
        }
        var plistInfo = stat()
        guard fstat(directory, &plistInfo) == 0, (plistInfo.st_mode & S_IFMT) == S_IFREG,
              plistInfo.st_size <= Int64(maxInfoPlistBytes),
              let plistData = readPrefix(directory, maxBytes: maxInfoPlistBytes),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == LlamaRuntimePin.bundleIdentifier,
              plist["CFBundleExecutable"] as? String == LlamaRuntimePin.binaryName,
              plist["CFBundlePackageType"] as? String == "FMWK" else { return .invalidInfoPlist }
        return nil
    }

    /// Owned by this user or root and not writable by group/others.
    static func safeOwnership(_ fd: Int32, directory: Bool) -> Bool {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return false }
        let type = info.st_mode & S_IFMT
        guard directory ? type == S_IFDIR : type == S_IFREG else { return false }
        return (info.st_uid == geteuid() || info.st_uid == 0) && (info.st_mode & 0o022) == 0
    }

    static func readPrefix(_ fd: Int32, maxBytes: Int) -> Data? {
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        var total = 0
        while total < maxBytes {
            let count = buffer.withUnsafeMutableBytes { raw in
                pread(fd, raw.baseAddress! + total, maxBytes - total, off_t(total))
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            total += count
        }
        return Data(buffer.prefix(total))
    }

    // MARK: - Mach-O

    static let magic64: UInt32 = 0xFEED_FACF
    static let fatMagics: Set<UInt32> = [0xCAFE_BABE, 0xBEBA_FECA, 0xCAFE_BABF, 0xBFBA_FECA]
    static let cpuTypeARM64: UInt32 = 0x0100_000C
    static let fileTypeDylib: UInt32 = 6
    static let loadIDDylib: UInt32 = 0xD
    static let dependencyCommands: Set<UInt32> = [0xC, 0x8000_0018, 0x8000_001F, 0x20, 0x8000_0023]
    static let buildVersion: UInt32 = 0x32
    static let legacyMinimum: UInt32 = 0x24
    static let codeSignature: UInt32 = 0x1D
    static let platformMacOS: UInt32 = 1

    /// Checks a thin Mach-O header (first bytes of the file).
    public static func inspect(machO data: Data) -> LlamaRuntimeProblem? {
        let bytes = [UInt8](data)
        func u32(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= bytes.count else { return nil }
            return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }
        guard let magic = u32(0) else { return .invalidBinary("truncated header") }
        if fatMagics.contains(magic) { return .wrongArchitecture }
        guard magic == magic64 else { return .invalidBinary("not a 64-bit Mach-O") }
        guard u32(4) == cpuTypeARM64 else { return .wrongArchitecture }
        guard u32(12) == fileTypeDylib else { return .invalidBinary("not a dynamic library") }
        guard let count = u32(16), let size = u32(20), count <= 1_024,
              Int(size) <= maxHeaderBytes - 32, 32 + Int(size) <= bytes.count else {
            return .invalidBinary("load commands out of bounds")
        }
        let end = 32 + Int(size)

        func dylibName(at offset: Int, size: Int) -> String? {
            guard let nameOffset = u32(offset + 8), Int(nameOffset) >= 24, Int(nameOffset) < size else { return nil }
            let start = offset + Int(nameOffset)
            let limit = offset + size
            guard let terminator = bytes[start..<limit].firstIndex(of: 0), terminator > start else { return nil }
            return String(bytes: bytes[start..<terminator], encoding: .utf8)
        }

        var offset = 32
        var identities: [String] = []
        var minimums: [UInt32] = []
        var signed = false
        for _ in 0..<count {
            guard let command = u32(offset), let commandSize = u32(offset + 4).map(Int.init),
                  commandSize >= 8, commandSize % 8 == 0, offset + commandSize <= end else {
                return .invalidBinary("malformed load command")
            }
            switch command {
            case loadIDDylib:
                guard let name = dylibName(at: offset, size: commandSize) else { return .wrongInstallName }
                identities.append(name)
            case _ where dependencyCommands.contains(command):
                guard let name = dylibName(at: offset, size: commandSize), isSystemDependency(name) else {
                    return .unexpectedDependency
                }
            case buildVersion:
                guard commandSize >= 24, u32(offset + 8) == platformMacOS, let minimum = u32(offset + 12) else {
                    return .wrongMinimumOS
                }
                minimums.append(minimum)
            case legacyMinimum:
                return .wrongMinimumOS
            case codeSignature:
                signed = true
            default:
                break
            }
            offset += commandSize
        }
        guard identities == [LlamaRuntimePin.installName] else { return .wrongInstallName }
        guard minimums == [LlamaRuntimePin.minimumMacOSEncoded] else { return .wrongMinimumOS }
        guard signed else { return .invalidBinary("not code signed") }
        return nil
    }

    /// Absolute Apple system location without relative components.
    static func isSystemDependency(_ name: String) -> Bool {
        guard name.hasPrefix("/System/Library/Frameworks/") || name.hasPrefix("/usr/lib/") else { return false }
        return !name.split(separator: "/").contains { $0 == ".." || $0 == "." }
    }
}
