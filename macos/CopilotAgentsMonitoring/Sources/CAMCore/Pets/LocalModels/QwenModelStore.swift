import CryptoKit
import Darwin
import Foundation

/// What is on disk for the integrated Qwen model (cheap checks only).
public enum QwenModelState: Equatable, Sendable {
    case notInstalled
    /// Exact-size private GGUF file plus a matching install record written
    /// after its pinned SHA-256 was verified.
    case installed
    /// A file is present but its install record is missing or no longer
    /// matches it. Only an explicit "Verify" (full SHA-256) or removal
    /// resolves this; it is never loaded meanwhile.
    case needsVerification
    /// No private storage folder (nothing can be downloaded).
    case unavailable
}

/// Private storage for the optional integrated pet-expression model:
/// `~/Library/Application Support/CopilotAgentsMonitoring/LocalModels/`
/// (`0700`) with the GGUF file (`0600`) and a small install record (`0600`).
///
/// - `download` runs only on an explicit user action. It requires free
///   space for the file plus `reserveBytes`, streams into a new private
///   `.staging-<UUID>.partial` file in the same folder (`O_EXCL`,
///   `O_NOFOLLOW`), checks the exact size and pinned SHA-256 computed while
///   streaming, `fsync`s, checks the regular-file/no-link/GGUF header, and
///   publishes with an exclusive rename; the record follows. Any failure
///   or cancellation removes the staging file; nothing partial is ever
///   published. Staging remnants from an interrupted run are removed on the
///   next check without following links.
/// - Loading the app only stats the file and compares it with the record
///   (no hashing). `verify` re-hashes the whole file on explicit request.
/// - One operation at a time; nothing about sessions is ever stored here.
public actor QwenModelStore {
    public static let folderName = "LocalModels"
    static let stagingPrefix = ".staging-"
    static let stagingSuffix = ".partial"
    static let recordFormat = "agentic-watcher.qwen-model"
    static let recordVersion = 1
    static let maxRecordBytes = 4_096
    /// Free space kept after the download completes.
    public static let defaultReserveBytes: Int64 = 2 << 30

    fileprivate struct Record: Codable, Equatable {
        var format: String
        var version: Int
        var sha256: String
        var size: Int64
        var device: Int64
        var inode: UInt64
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
    }

    public let directory: URL?
    public let artifact: QwenModelArtifact
    private let transport: QwenModelTransport
    private let reserveBytes: Int64
    private var busy = false

    public init(
        location: StoreLocation = .applicationSupport, artifact: QwenModelArtifact = .pinned,
        transport: QwenModelTransport = .pinnedOrigin, reserveBytes: Int64 = QwenModelStore.defaultReserveBytes
    ) {
        switch location {
        case .inMemory:
            directory = nil
        case .directory(let url):
            directory = url.appendingPathComponent(Self.folderName, isDirectory: true)
        case .applicationSupport:
            directory = (try? FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
            )).map {
                $0.appendingPathComponent(AggregateStore.directoryName, isDirectory: true)
                    .appendingPathComponent(Self.folderName, isDirectory: true)
            }
        }
        self.artifact = artifact
        self.transport = transport
        self.reserveBytes = max(reserveBytes, 0)
    }

    nonisolated var recordName: String { artifact.fileName + ".install.json" }

    // MARK: - State

    /// Cheap check; also removes staging remnants when idle.
    public func state() -> QwenModelState {
        guard let directory else { return .unavailable }
        if !busy { Self.removeRemnants(in: directory) }
        return Self.inspect(directory: directory, artifact: artifact, recordName: recordName)
    }

    /// The model path, only while the file is `installed` (checked now).
    /// Used right before a load; the folder is private to this user.
    public nonisolated func loadablePath() -> String? {
        guard let directory,
              Self.inspect(directory: directory, artifact: artifact, recordName: recordName) == .installed else { return nil }
        return directory.appendingPathComponent(artifact.fileName, isDirectory: false).path
    }

    static func inspect(directory: URL, artifact: QwenModelArtifact, recordName: String) -> QwenModelState {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return errno == ENOENT ? .notInstalled : .unavailable }
        defer { close(root) }
        guard privateOwner(root, type: S_IFDIR) else { return .unavailable }
        let file = openat(root, artifact.fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { return errno == ENOENT ? .notInstalled : .needsVerification }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              privateOwner(file, type: S_IFREG), info.st_size == artifact.byteCount,
              hasGGUFHeader(file) else { return .needsVerification }
        guard let record = readRecord(root, name: recordName), record == Record(info: info, sha256: artifact.sha256) else {
            return .needsVerification
        }
        return .installed
    }

    // MARK: - Download

    /// Downloads, verifies and atomically installs the model. Replaces a
    /// file that is present but not verified (explicit "Download Again").
    public func download(progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard let directory else { throw QwenModelError.unavailable }
        guard !busy else { throw QwenModelError.busy }
        busy = true
        defer { busy = false }
        do { try PetLibraryStore.prepare(directory) } catch { throw QwenModelError.storageFailed }
        Self.removeRemnants(in: directory)
        if Self.inspect(directory: directory, artifact: artifact, recordName: recordName) == .installed { return }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw QwenModelError.storageFailed }
        defer { close(root) }
        guard Self.privateOwner(root, type: S_IFDIR) else { throw QwenModelError.storageFailed }
        try Self.removeInstalled(root, fileName: artifact.fileName, recordName: recordName)
        guard let free = QwenModelDownloader.freeBytes(root), free >= artifact.byteCount + reserveBytes else {
            throw QwenModelError.insufficientSpace
        }
        try Task.checkCancellation()

        let staging = Self.stagingPrefix + UUID().uuidString.lowercased() + Self.stagingSuffix
        let fd = openat(root, staging, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw QwenModelError.storageFailed }
        var isOpen = true
        func discard() {
            if isOpen { close(fd); isOpen = false }
            _ = unlinkat(root, staging, 0)
            Self.syncDirectory(root)
        }
        do {
            let digest = try await transport.fetch(fd, artifact, reserveBytes, progress)
            try Task.checkCancellation()
            guard digest.lowercased() == artifact.sha256 else { throw QwenModelError.digestMismatch }
            guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw QwenModelError.storageFailed }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
                throw QwenModelError.storageFailed
            }
            guard info.st_size == artifact.byteCount else { throw QwenModelError.sizeMismatch }
            guard Self.hasGGUFHeader(fd) else { throw QwenModelError.notGGUF }
            let closed = close(fd)
            isOpen = false
            guard closed == 0 else { throw QwenModelError.storageFailed }
            try Task.checkCancellation()
            guard renameatx_np(root, staging, root, artifact.fileName, UInt32(RENAME_EXCL)) == 0 else {
                throw QwenModelError.storageFailed
            }
        } catch {
            discard()
            if error is CancellationError { throw QwenModelError.cancelled }
            throw (error as? QwenModelError) ?? .storageFailed
        }
        Self.syncDirectory(root)
        do {
            try writeRecord(root)
        } catch {
            // Never leave a published file without its verified record.
            try? Self.removeInstalled(root, fileName: artifact.fileName, recordName: recordName)
            throw QwenModelError.storageFailed
        }
    }

    // MARK: - Verify / remove

    /// Recomputes the full SHA-256 of an existing file (explicit action).
    /// On a match the record is (re)written and the state is `installed`;
    /// otherwise the file stays unloadable (`needsVerification`).
    public func verify(progress: @escaping @Sendable (Int64) -> Void) async throws -> Bool {
        guard let directory else { throw QwenModelError.unavailable }
        guard !busy else { throw QwenModelError.busy }
        busy = true
        defer { busy = false }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw QwenModelError.notInstalled }
        defer { close(root) }
        let fd = openat(root, artifact.fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw QwenModelError.notInstalled }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              Self.privateOwner(fd, type: S_IFREG), info.st_size == artifact.byteCount,
              Self.hasGGUFHeader(fd) else { return false }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var offset: off_t = 0
        var lastReported: Int64 = 0
        while Int64(offset) < artifact.byteCount {
            if Task.isCancelled { throw QwenModelError.cancelled }
            let count = buffer.withUnsafeMutableBytes { raw in pread(fd, raw.baseAddress!, raw.count, offset) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
            offset += off_t(count)
            if Int64(offset) - lastReported >= 32 << 20 {
                lastReported = Int64(offset)
                progress(lastReported)
            }
            await Task.yield()
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        var after = stat()
        guard digest == artifact.sha256, fstat(fd, &after) == 0, Record(info: after, sha256: digest) == Record(info: info, sha256: digest) else {
            return false
        }
        do { try writeRecord(root) } catch { throw QwenModelError.storageFailed }
        return true
    }

    /// Removes the model, its record and any staging remnants (no links
    /// are followed). Callers stop and unload the engine first.
    public func remove() throws {
        guard let directory else { throw QwenModelError.unavailable }
        guard !busy else { throw QwenModelError.busy }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else {
            if errno == ENOENT { return }
            throw QwenModelError.storageFailed
        }
        defer { close(root) }
        try Self.removeInstalled(root, fileName: artifact.fileName, recordName: recordName)
        Self.removeRemnants(in: directory)
    }

    // MARK: - Files

    private func writeRecord(_ root: Int32) throws {
        let fd = openat(root, artifact.fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw QwenModelError.storageFailed }
        var info = stat()
        let ok = fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1
            && info.st_size == artifact.byteCount
        close(fd)
        guard ok else { throw QwenModelError.storageFailed }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Record(info: info, sha256: artifact.sha256))
        guard data.count <= Self.maxRecordBytes else { throw QwenModelError.storageFailed }
        let temporary = ".\(recordName).\(UUID().uuidString.lowercased()).tmp"
        let out = openat(root, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw QwenModelError.storageFailed }
        var written = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let count = write(out, raw.baseAddress! + offset, raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += count
            }
            return true
        }
        written = written && (fcntl(out, F_FULLFSYNC) == 0 || fsync(out) == 0)
        if close(out) != 0 { written = false }
        if written, renameat(root, temporary, root, recordName) != 0 { written = false }
        guard written else {
            _ = unlinkat(root, temporary, 0)
            throw QwenModelError.storageFailed
        }
        Self.syncDirectory(root)
    }

    private static func readRecord(_ root: Int32, name: String) -> Record? {
        let fd = openat(root, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= Int64(maxRecordBytes),
              let data = LlamaRuntimeValidator.readPrefix(fd, maxBytes: maxRecordBytes),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.format == recordFormat, record.version == recordVersion else { return nil }
        return record
    }

    /// Unlinks the model and record (not following links). Missing is fine.
    private static func removeInstalled(_ root: Int32, fileName: String, recordName: String) throws {
        for name in [fileName, recordName] where unlinkat(root, name, 0) != 0 && errno != ENOENT {
            throw QwenModelError.storageFailed
        }
        syncDirectory(root)
    }

    /// Staging files and temporary records are never referenced by an
    /// install; regular files only, links are not followed.
    static func removeRemnants(in directory: URL) {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return }
        defer { close(root) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where (name.hasPrefix(stagingPrefix) && name.hasSuffix(stagingSuffix))
            || (name.hasPrefix(".") && name.hasSuffix(".tmp") && name.contains(".install.json.")) {
            var info = stat()
            if fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFREG {
                _ = unlinkat(root, name, 0)
            }
        }
    }

    static func privateOwner(_ fd: Int32, type: mode_t) -> Bool {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == type else { return false }
        return info.st_uid == geteuid() && (info.st_mode & 0o022) == 0
    }

    /// GGUF v2/v3 little-endian header with plausible tensor and metadata
    /// counts (the full file is still parsed and validated by the runtime).
    static func hasGGUFHeader(_ fd: Int32) -> Bool {
        var header = [UInt8](repeating: 0, count: 24)
        let count = header.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, 24, 0) }
        guard count == 24, Array(header[0..<4]) == [0x47, 0x47, 0x55, 0x46] else { return false }
        func u64(_ offset: Int) -> UInt64 {
            (0..<8).reduce(UInt64(0)) { $0 | UInt64(header[offset + $1]) << (8 * UInt64($1)) }
        }
        let version = UInt32(header[4]) | UInt32(header[5]) << 8 | UInt32(header[6]) << 16 | UInt32(header[7]) << 24
        return (version == 2 || version == 3) && (1...65_536).contains(u64(8)) && (1...65_536).contains(u64(16))
    }

    static func syncDirectory(_ fd: Int32) {
        _ = fsync(fd)
    }
}

fileprivate extension QwenModelStore.Record {
    init(info: stat, sha256: String) {
        self.init(
            format: QwenModelStore.recordFormat, version: QwenModelStore.recordVersion, sha256: sha256,
            size: Int64(info.st_size), device: Int64(info.st_dev), inode: UInt64(info.st_ino),
            modifiedSeconds: Int64(info.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec)
        )
    }
}
