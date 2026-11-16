import Darwin
import Foundation

/// Fixed, path-free reasons a source entry was refused.
public enum SourceRejection: String, Error, Sendable, CaseIterable, Hashable, Codable {
    case symbolicLink
    case notDirectory
    case notRegularFile
    case hardLinked
    case invalidName
    case identityChanged
    case permissionDenied
    case notFound
    case readFailed

    public var displayText: String {
        switch self {
        case .symbolicLink: return "symbolic link refused"
        case .notDirectory: return "not a directory"
        case .notRegularFile: return "not a regular file"
        case .hardLinked: return "hard-linked file refused"
        case .invalidName: return "unsupported name"
        case .identityChanged: return "changed during validation"
        case .permissionDenied: return "permission denied"
        case .notFound: return "not found"
        case .readFailed: return "read failed"
        }
    }
}

/// Owns one open descriptor and closes it on release.
final class FileDescriptor {
    let raw: Int32
    init(_ raw: Int32) { self.raw = raw }
    deinit { close(raw) }
}

struct FileIdentity: Equatable, Hashable, Sendable {
    let device: Int64
    let inode: UInt64
}

struct FileStat: Sendable, Equatable {
    let identity: FileIdentity
    let size: Int64
    let modified: Date
    /// Inode status-change time (`st_ctimespec`) in nanoseconds. Unlike the
    /// modification time it cannot be set by user code, and every content
    /// write updates it, so it gates the "unchanged file" fast path.
    let changeTimeNanos: Int64
    let linkCount: Int
    let mode: mode_t

    init(_ info: stat) {
        identity = FileIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
        size = Int64(info.st_size)
        modified = Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        changeTimeNanos = Int64(info.st_ctimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_ctimespec.tv_nsec)
        linkCount = Int(info.st_nlink)
        mode = info.st_mode
    }

    var isSymlink: Bool { (mode & S_IFMT) == S_IFLNK }
    var isDirectory: Bool { (mode & S_IFMT) == S_IFDIR }
    var isRegular: Bool { (mode & S_IFMT) == S_IFREG }
}

/// Descriptor-relative, no-follow file access.
///
/// Every source path is reached by an `openat` chain from an already-validated
/// parent descriptor with `O_NOFOLLOW`, so a component swapped for a symlink
/// after enumeration cannot redirect a read outside the approved roots. Names
/// come from `readdir` of the parent (never contain `/`) and are additionally
/// restricted to a conservative character set. Nothing here writes, creates,
/// or changes the mode of any source entry.
enum SecureFS {
    static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    /// Non-blocking so a FIFO swapped in after validation cannot hang the open.
    static let fileFlags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK

    /// Opens an absolute directory path, following symlinks in its ancestors.
    /// Used only for the account home directory.
    static func openAnchorDirectory(_ path: String) -> Result<FileDescriptor, SourceRejection> {
        guard path.hasPrefix("/") else { return .failure(.notFound) }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return .failure(rejection(forErrno: errno)) }
        return .success(FileDescriptor(fd))
    }

    /// `fstatat(..., AT_SYMLINK_NOFOLLOW)` for one entry beneath `parent`.
    /// `fixedName` is set only for the built-in root components (`.copilot`,
    /// `session-state`, `otel`), which the name policy would otherwise refuse.
    static func statEntry(in parent: FileDescriptor, name: String, fixedName: Bool = false) -> Result<FileStat, SourceRejection> {
        guard fixedName || isSafeEntryName(name) else { return .failure(.invalidName) }
        var info = stat()
        guard fstatat(parent.raw, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return .failure(rejection(forErrno: errno))
        }
        return .success(FileStat(info))
    }

    /// Opens a child directory without following a symlink at that name.
    static func openDirectory(in parent: FileDescriptor, name: String, fixedName: Bool = false) -> Result<FileDescriptor, SourceRejection> {
        let before: FileStat
        switch statEntry(in: parent, name: name, fixedName: fixedName) {
        case .failure(let reason): return .failure(reason)
        case .success(let info): before = info
        }
        if before.isSymlink { return .failure(.symbolicLink) }
        guard before.isDirectory else { return .failure(.notDirectory) }

        let fd = openat(parent.raw, name, directoryFlags)
        guard fd >= 0 else { return .failure(rejection(forErrno: errno)) }
        let handle = FileDescriptor(fd)
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failure(.readFailed) }
        let opened = FileStat(info)
        guard opened.isDirectory, opened.identity == before.identity else { return .failure(.identityChanged) }
        return .success(handle)
    }

    /// Opens a regular, single-link file read-only without following symlinks
    /// and re-verifies its identity on the descriptor. `fixedName` is set only
    /// for the built-in saved-names file (`.copilot-sessions`), which the
    /// name policy would otherwise refuse for its leading dot.
    static func openRegularFile(
        in parent: FileDescriptor,
        name: String,
        expected: FileIdentity? = nil,
        fixedName: Bool = false
    ) -> Result<(FileDescriptor, FileStat), SourceRejection> {
        let before: FileStat
        switch statEntry(in: parent, name: name, fixedName: fixedName) {
        case .failure(let reason): return .failure(reason)
        case .success(let info): before = info
        }
        if let rejection = validateRegular(before) { return .failure(rejection) }
        if let expected, expected != before.identity { return .failure(.identityChanged) }

        let fd = openat(parent.raw, name, fileFlags)
        guard fd >= 0 else { return .failure(rejection(forErrno: errno)) }
        let handle = FileDescriptor(fd)
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failure(.readFailed) }
        let opened = FileStat(info)
        guard opened.isRegular, opened.identity == before.identity else { return .failure(.identityChanged) }
        // A link added after the fstatat would let the same content be
        // reachable from outside the approved root.
        guard opened.linkCount == 1 else { return .failure(.hardLinked) }
        return .success((handle, opened))
    }

    static func validateRegular(_ info: FileStat) -> SourceRejection? {
        if info.isSymlink { return .symbolicLink }
        guard info.isRegular else { return .notRegularFile }
        guard info.linkCount == 1 else { return .hardLinked }
        return nil
    }

    /// Immediate entry names of `directory`, at most `limit`.
    static func listNames(in directory: FileDescriptor, limit: Int) -> (names: [String], truncated: Bool, failed: Bool) {
        let duplicate = dup(directory.raw)
        guard duplicate >= 0 else { return ([], false, true) }
        guard let stream = fdopendir(duplicate) else {
            close(duplicate)
            return ([], false, true)
        }
        defer { closedir(stream) }
        rewinddir(stream)

        var names: [String] = []
        var truncated = false
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                return (names, truncated, errno != 0)
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(length), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            if names.count >= limit {
                truncated = true
                break
            }
            names.append(name)
        }
        return (names, truncated, false)
    }

    /// Conservative name policy: 1–255 bytes, no leading dot, and only
    /// ASCII letters, digits, and `. _ - + : @`. Anything else is refused.
    static func isSafeEntryName(_ name: String) -> Bool {
        let bytes = name.utf8
        guard !bytes.isEmpty, bytes.count <= 255, bytes.first != UInt8(ascii: ".") else { return false }
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"),
                 UInt8(ascii: "+"), UInt8(ascii: ":"), UInt8(ascii: "@"):
                continue
            default:
                return false
            }
        }
        return true
    }

    static func rejection(forErrno code: Int32) -> SourceRejection {
        switch code {
        case ELOOP: return .symbolicLink
        case ENOTDIR: return .notDirectory
        case ENOENT: return .notFound
        case EACCES, EPERM: return .permissionDenied
        default: return .readFailed
        }
    }
}
