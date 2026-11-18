import Darwin
import Foundation

/// Validated identity of the executable an RTK refresh is bound to. Approval
/// is given for exactly this value; any difference at refresh time (another
/// symlink target, replaced/rewritten/re-permissioned file) fails closed.
public struct RTKExecutableIdentity: Sendable, Equatable {
    /// Absolute path as configured or selected (may be a symlink).
    public let requestedPath: String
    /// `realpath(3)` of `requestedPath`: the file actually executed.
    public let resolvedPath: String
    public let device: Int64
    public let inode: UInt64
    public let size: Int64
    public let modifiedNanos: Int64
    /// Inode status-change time; also changes on chmod/chown/rename.
    public let changeNanos: Int64
    public let ownerUID: UInt32
    public let mode: UInt16

    public init(
        requestedPath: String, resolvedPath: String, device: Int64, inode: UInt64, size: Int64,
        modifiedNanos: Int64, changeNanos: Int64, ownerUID: UInt32, mode: UInt16
    ) {
        self.requestedPath = requestedPath
        self.resolvedPath = resolvedPath
        self.device = device
        self.inode = inode
        self.size = size
        self.modifiedNanos = modifiedNanos
        self.changeNanos = changeNanos
        self.ownerUID = ownerUID
        self.mode = mode
    }

    /// The path is a symlink (or contains one) resolving elsewhere.
    public var isLinked: Bool { requestedPath != resolvedPath }
}

/// Fixed, content-free reasons an executable path was refused.
public enum RTKExecutableRejection: String, Error, Sendable, CaseIterable, Equatable {
    case notAbsolute
    case invalidPath
    case notFound
    case permissionDenied
    case notRegularFile
    case notExecutable
    /// Not owned by the current user or root.
    case unsafeOwner
    /// The file is group- or world-writable.
    case writableByOthers
    /// setuid/setgid bit set.
    case privilegedMode
    /// The file's directory is not owned by the current user or root, or is
    /// group- or world-writable.
    case unsafeDirectory
    /// The file changed between resolution and inspection.
    case changedDuringValidation

    public var displayText: String {
        switch self {
        case .notAbsolute: return "not an absolute path"
        case .invalidPath: return "unsupported path"
        case .notFound: return "not found"
        case .permissionDenied: return "permission denied"
        case .notRegularFile: return "not a regular file"
        case .notExecutable: return "not executable"
        case .unsafeOwner: return "not owned by you or root"
        case .writableByOthers: return "writable by other users"
        case .privilegedMode: return "setuid/setgid executable refused"
        case .unsafeDirectory: return "its folder is writable by or owned by another user"
        case .changedDuringValidation: return "changed during validation"
        }
    }
}

/// Result of checking a configured/selected path or the default candidates.
/// Produced by `stat`-family calls only: nothing is ever launched here.
public enum RTKExecutableLookup: Sendable, Equatable {
    case found(RTKExecutableIdentity, userSelected: Bool)
    case rejected(path: String, reason: RTKExecutableRejection, userSelected: Bool)
    /// No default candidate exists.
    case notFound(candidates: [String])

    public var identity: RTKExecutableIdentity? {
        if case .found(let identity, _) = self { return identity }
        return nil
    }

    public var isUserSelected: Bool {
        switch self {
        case .found(_, let selected), .rejected(_, _, let selected): return selected
        case .notFound: return false
        }
    }
}

/// Path validation for the RTK executable. Uses `realpath`/`lstat`/`access`
/// only; never searches `PATH`, asks a login shell (`which`), or runs the
/// binary (no `--version`/`--help`).
///
/// Accepted: an absolute path whose fully resolved target is a regular,
/// executable file owned by the current user or root, not group/world
/// writable, without setuid/setgid, in a directory owned by the current
/// user or root that is not group/world writable. Ancestors above that
/// directory are not inspected. No code-signature, architecture or hash
/// check is made (RTK builds may be unsigned or x86_64 under Rosetta): the
/// identity binding detects changes, not provenance.
public enum RTKExecutableValidator {
    public static func validate(path: String, currentUID: uid_t = getuid()) -> Result<RTKExecutableIdentity, RTKExecutableRejection> {
        guard path.hasPrefix("/") else { return .failure(.notAbsolute) }
        guard !path.utf8.contains(0), path.utf8.count < Int(PATH_MAX) else { return .failure(.invalidPath) }
        guard let resolvedPointer = realpath(path, nil) else { return .failure(rejection(errno)) }
        let resolved = String(cString: resolvedPointer)
        free(resolvedPointer)
        guard resolved.hasPrefix("/") else { return .failure(.invalidPath) }

        var info = stat()
        guard lstat(resolved, &info) == 0 else { return .failure(rejection(errno)) }
        // realpath already followed every link; a link here was swapped in.
        if (info.st_mode & S_IFMT) == S_IFLNK { return .failure(.changedDuringValidation) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .failure(.notRegularFile) }
        guard info.st_uid == currentUID || info.st_uid == 0 else { return .failure(.unsafeOwner) }
        guard info.st_mode & (S_IWGRP | S_IWOTH) == 0 else { return .failure(.writableByOthers) }
        guard info.st_mode & (S_ISUID | S_ISGID) == 0 else { return .failure(.privilegedMode) }
        guard access(resolved, X_OK) == 0 else { return .failure(.notExecutable) }

        let directory = (resolved as NSString).deletingLastPathComponent
        var directoryInfo = stat()
        guard lstat(directory, &directoryInfo) == 0 else { return .failure(rejection(errno)) }
        guard (directoryInfo.st_mode & S_IFMT) == S_IFDIR,
              directoryInfo.st_uid == currentUID || directoryInfo.st_uid == 0,
              directoryInfo.st_mode & (S_IWGRP | S_IWOTH) == 0 else { return .failure(.unsafeDirectory) }

        return .success(RTKExecutableIdentity(
            requestedPath: path,
            resolvedPath: resolved,
            device: Int64(info.st_dev),
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modifiedNanos: nanos(info.st_mtimespec),
            changeNanos: nanos(info.st_ctimespec),
            ownerUID: UInt32(info.st_uid),
            mode: UInt16(info.st_mode)
        ))
    }

    /// Fixed install locations checked by "Find RTK" (Homebrew on Apple
    /// silicon and Intel, then Cargo and `~/.local/bin` under the account
    /// home from the user database). Never `PATH` or a shell lookup.
    public static func defaultCandidates(homeDirectory: String?) -> [String] {
        var candidates = ["/opt/homebrew/bin/rtk", "/usr/local/bin/rtk"]
        if let home = homeDirectory, home.hasPrefix("/") {
            let base = home.hasSuffix("/") ? String(home.dropLast()) : home
            candidates.append(base + "/.cargo/bin/rtk")
            candidates.append(base + "/.local/bin/rtk")
        }
        return candidates
    }

    /// The first existing candidate decides: valid → `.found`; refused →
    /// `.rejected` with its reason (a later candidate is never silently
    /// preferred over an unsafe earlier one; the user can choose a path
    /// explicitly). Candidates that do not exist are skipped; none →
    /// `.notFound`.
    public static func locate(
        candidates: [String],
        validate: (String) -> Result<RTKExecutableIdentity, RTKExecutableRejection> = { RTKExecutableValidator.validate(path: $0) }
    ) -> RTKExecutableLookup {
        for candidate in candidates {
            switch validate(candidate) {
            case .success(let identity):
                return .found(identity, userSelected: false)
            case .failure(.notFound):
                continue
            case .failure(let reason):
                return .rejected(path: candidate, reason: reason, userSelected: false)
            }
        }
        return .notFound(candidates: candidates)
    }

    private static func rejection(_ code: Int32) -> RTKExecutableRejection {
        switch code {
        case ENOENT, ENOTDIR: return .notFound
        case EACCES, EPERM: return .permissionDenied
        default: return .invalidPath
        }
    }

    private static func nanos(_ spec: timespec) -> Int64 {
        Int64(spec.tv_sec).multipliedReportingOverflow(by: 1_000_000_000).partialValue &+ Int64(spec.tv_nsec)
    }
}
