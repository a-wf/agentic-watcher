import Darwin
import Foundation

/// Bytes read from an accepted live source.
public struct BoundedRead: Sendable {
    public let data: Data
    /// True when the source held more than `maxInputBytes`.
    public let truncated: Bool
}

/// Validates and reads exactly one explicitly selected live source.
///
/// Accepts only a regular, non-symlink, single-link (`st_nlink == 1`) file
/// named `events.jsonl` whose
/// canonical location is strictly beneath the canonical
/// `~/.copilot/session-state/` directory of the current user. Every other root
/// (including `~/.copilot/otel/`) is refused. The file is opened read-only with
/// `O_NOFOLLOW`, and its device/inode is re-checked on the open descriptor
/// before any byte is read. No directory is enumerated.
///
/// Rejection reasons are fixed, path-free values. The selected path is never
/// logged, displayed, or persisted by this type.
public enum LiveSourceGuard {
    public static let requiredFileName = "events.jsonl"
    /// Relative to the current user's home directory.
    public static let approvedRootRelativePath = ".copilot/session-state"

    /// Validate `selectedPath` and read at most `limits.maxInputBytes`.
    public static func readBounded(selectedPath: String, limits: IngestLimits = .m1) -> Result<BoundedRead, SourceRejection> {
        readBounded(selectedPath: selectedPath, limits: limits, approvedRoot: canonicalApprovedRoot)
    }

    /// Internal seam so tests can supply a disposable root via `@testable
    /// import`. Production callers can only reach the public overload above,
    /// which is fixed to `~/.copilot/session-state`.
    static func readBounded(
        selectedPath: String,
        limits: IngestLimits,
        approvedRoot: () -> String?
    ) -> Result<BoundedRead, SourceRejection> {
        guard selectedPath.hasPrefix("/") else { return .failure(.notAbsolutePath) }
        guard (selectedPath as NSString).lastPathComponent == requiredFileName else {
            return .failure(.notEventsFile)
        }

        // 1. The selected entry itself must be a regular file, not a symlink.
        let selectedInfo: stat
        switch lstatInfo(selectedPath) {
        case .failure(let reason): return .failure(reason)
        case .success(let info): selectedInfo = info
        }
        if isSymlink(selectedInfo) { return .failure(.symbolicLink) }
        guard isRegular(selectedInfo) else { return .failure(.notRegularFile) }
        if isHardLinked(selectedInfo) { return .failure(.hardLinked) }

        // 2. Canonical containment beneath the canonical approved root.
        guard let rootCanonical = approvedRoot().flatMap(canonicalDirectory) else {
            return .failure(.approvedRootUnavailable)
        }
        guard let fileCanonical = canonicalPath(selectedPath) else {
            return .failure(.cannotResolve)
        }
        guard
            fileCanonical.hasPrefix(rootCanonical + "/"),
            (fileCanonical as NSString).lastPathComponent == requiredFileName
        else {
            return .failure(.outsideApprovedRoot)
        }

        // 3. The canonical entry must also be a regular non-symlink file and
        //    the same object as the selection.
        let canonicalInfo: stat
        switch lstatInfo(fileCanonical) {
        case .failure(let reason): return .failure(reason)
        case .success(let info): canonicalInfo = info
        }
        guard !isSymlink(canonicalInfo), isRegular(canonicalInfo), sameObject(selectedInfo, canonicalInfo) else {
            return .failure(.identityChanged)
        }

        // 4. Open without following links; non-blocking so a swapped-in FIFO
        //    cannot hang the open. Re-verify identity on the descriptor.
        let fd = open(fileCanonical, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            switch errno {
            case ELOOP: return .failure(.symbolicLink)
            case EACCES, EPERM: return .failure(.permissionDenied)
            case ENOENT: return .failure(.notFound)
            default: return .failure(.readFailed)
            }
        }
        defer { close(fd) }

        var openInfo = stat()
        guard fstat(fd, &openInfo) == 0 else { return .failure(.readFailed) }
        guard isRegular(openInfo), sameObject(openInfo, canonicalInfo) else {
            return .failure(.identityChanged)
        }
        // Re-check on the descriptor: a link added after the lstat would let the
        // same content be reachable from outside the approved root.
        if isHardLinked(openInfo) { return .failure(.hardLinked) }

        return readAtMost(fd: fd, limit: limits.maxInputBytes)
    }

    /// Canonical `~/.copilot/session-state`, or nil when it is missing or not a directory.
    static func canonicalApprovedRoot() -> String? {
        guard let home = homeDirectory() else { return nil }
        return canonicalDirectory((home as NSString).appendingPathComponent(approvedRootRelativePath))
    }

    /// Canonical form of `path` when it resolves to a directory other than `/`.
    static func canonicalDirectory(_ path: String) -> String? {
        guard path.hasPrefix("/"), let canonical = canonicalPath(path) else { return nil }
        var info = stat()
        guard stat(canonical, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        // Never accept the filesystem root as an approved root.
        guard canonical != "/" else { return nil }
        return canonical
    }

    /// Starting directory for the file picker. Navigation convenience only;
    /// `readBounded` enforces containment regardless of what is selected.
    public static func approvedRootDirectoryForPicker() -> URL? {
        guard let home = homeDirectory() else { return nil }
        let root = (home as NSString).appendingPathComponent(approvedRootRelativePath)
        return URL(fileURLWithPath: root, isDirectory: true)
    }

    /// The account home directory from the user database, not `$HOME`, so an
    /// environment override cannot widen the approved root.
    static func homeDirectory() -> String? {
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { return nil }
        let home = String(cString: dir)
        return home.hasPrefix("/") ? home : nil
    }

    static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: - Helpers

    private static func lstatInfo(_ path: String) -> Result<stat, SourceRejection> {
        var info = stat()
        if lstat(path, &info) != 0 {
            switch errno {
            case ENOENT, ENOTDIR: return .failure(.notFound)
            case EACCES, EPERM: return .failure(.permissionDenied)
            default: return .failure(.cannotResolve)
            }
        }
        return .success(info)
    }

    private static func isSymlink(_ info: stat) -> Bool { (info.st_mode & S_IFMT) == S_IFLNK }
    private static func isRegular(_ info: stat) -> Bool { (info.st_mode & S_IFMT) == S_IFREG }
    /// More than one directory entry names this file, so its content may also be
    /// reachable from a location outside the approved root.
    private static func isHardLinked(_ info: stat) -> Bool { info.st_nlink != 1 }
    private static func sameObject(_ a: stat, _ b: stat) -> Bool { a.st_dev == b.st_dev && a.st_ino == b.st_ino }

    /// Reads at most `limit` bytes plus one probe byte to detect an over-limit source.
    private static func readAtMost(fd: Int32, limit: Int) -> Result<BoundedRead, SourceRejection> {
        let capacity = limit + 1
        var buffer = [UInt8](repeating: 0, count: capacity)
        var total = 0
        while total < capacity {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                read(fd, raw.baseAddress! + total, capacity - total)
            }
            if n > 0 {
                total += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN, total > 0 {
                break
            } else {
                return .failure(errno == EACCES || errno == EPERM ? .permissionDenied : .readFailed)
            }
        }
        let truncated = total > limit
        let kept = min(total, limit)
        return .success(BoundedRead(data: Data(buffer[0..<kept]), truncated: truncated))
    }
}
