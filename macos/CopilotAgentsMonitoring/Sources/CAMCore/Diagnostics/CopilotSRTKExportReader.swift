import CoreServices
import Darwin
import Foundation

/// Why a refresh of the optional copilot-s RTK publication folder produced
/// no new snapshot. Fixed text only: no file content, path components or
/// system errors. (A missing folder is not an error: it yields an empty
/// snapshot, and per-file problems are counted in the snapshot.)
public enum CopilotSRTKExportReadError: Error, Sendable, Equatable {
    case homeUnavailable
    /// Internal: a folder on the way does not exist (reported to callers as
    /// an empty snapshot, never as this error).
    case missing
    /// A folder is a symlink, not a directory, unreadable or changed during
    /// validation.
    case refused(SourceRejection)
    /// `~/.copilot` or a publication folder (checked on its open descriptor)
    /// is not owned by you.
    case parentNotOwnedByUser
    /// `~/.copilot` or a publication folder is group/world-writable.
    case parentWritableByOthers
    case listFailed
    case cancelled

    public var message: String {
        switch self {
        case .homeUnavailable: return "Your home folder could not be determined, so publications were not read."
        case .missing: return "No publication folder yet."
        case .refused(let reason): return "The publication folder was refused (\(reason.displayText))."
        case .parentNotOwnedByUser: return "A folder containing the publications (~/.copilot or below) is not owned by you; nothing was read."
        case .parentWritableByOthers: return "A folder containing the publications (~/.copilot or below) is writable by other users; nothing was read."
        case .listFailed: return "The publication folder could not be listed."
        case .cancelled: return "Reading the publications was cancelled."
        }
    }
}

/// Bounded, passive reader of `~/.copilot/copilot-s-rtk-export/v1/runs/`.
///
/// - Opens only that folder through `SourceRoots.openCopilotSRTKPublications()`
///   (descriptor-relative, no symlinks, every folder below home owned by you
///   and not group/world-writable), lists at most
///   `CopilotSRTKExport.maxListedEntries` names and considers only
///   `<run-id>.json` names (temp files and anything else are ignored).
/// - Each candidate must be a regular single-link file, not
///   group/world-writable, 1 byte to `maxFileBytes`; only the newest
///   `maxFiles` by modification time are considered (the rest are counted).
///   A file is (re)read only when its identity, size, modification or
///   status-change time changed since the last refresh; it is opened
///   no-follow with its identity and owner re-checked on the descriptor,
///   read completely (never truncated), re-checked unchanged afterwards and
///   decoded with `CopilotSRTKExportDecoder` (run ID must match the name).
///   Refused files are counted and mark no session.
/// - Runs nothing (no RTK, toolkit helper or other process), writes nothing,
///   never opens run records, private RTK databases or raw folders.
/// - Not thread-safe: confined to `CopilotSRTKExportMonitor`'s serial queue
///   (or a single test thread). The decode cache is memory only.
public final class CopilotSRTKExportReader: @unchecked Sendable {
    private struct CacheKey: Equatable {
        let identity: FileIdentity
        let size: Int64
        let modified: Date
        let changeTimeNanos: Int64

        init(_ info: FileStat) {
            identity = info.identity
            size = info.size
            modified = info.modified
            changeTimeNanos = info.changeTimeNanos
        }
    }

    private struct Cached {
        let key: CacheKey
        let publication: CopilotSRTKPublication
    }

    private let roots: SourceRoots
    private let currentUID: uid_t
    private let now: @Sendable () -> Date
    private var cache: [String: Cached] = [:]

    public convenience init() {
        self.init(roots: SourceRoots.currentUser(), currentUID: getuid(), now: { Date() })
    }

    /// Test seam: a disposable directory standing in for the home folder,
    /// an injected owner ID and clock.
    convenience init(homeDirectory: String?, currentUID: uid_t = getuid(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(roots: SourceRoots(homeDirectory: homeDirectory), currentUID: currentUID, now: now)
    }

    private init(roots: SourceRoots, currentUID: uid_t, now: @escaping @Sendable () -> Date) {
        self.roots = roots
        self.currentUID = currentUID
        self.now = now
    }

    /// FSEvents change-signal paths (may not exist yet).
    var watchPaths: [String] { roots.copilotSRTKWatchPaths() }

    /// One bounded refresh. `shouldContinue` is polled between files; a
    /// `false` ends the refresh with `.cancelled`.
    public func read(shouldContinue: () -> Bool = { true }) -> Result<CopilotSRTKExportSnapshot, CopilotSRTKExportReadError> {
        guard shouldContinue() else { return .failure(.cancelled) }
        let folder: FileDescriptor
        switch roots.openCopilotSRTKPublications(currentUID: currentUID) {
        case .success(let fd): folder = fd
        case .failure(.missing):
            cache.removeAll()
            return .success(CopilotSRTKExportSnapshot(publications: [], checkedAt: now(), folderPresent: false))
        case .failure(let error): return .failure(error)
        }
        let listing = SecureFS.listNames(in: folder, limit: CopilotSRTKExport.maxListedEntries)
        guard !listing.failed else { return .failure(.listFailed) }
        var refused = 0
        var omitted = listing.truncated ? 1 : 0
        var candidates: [(name: String, runID: String, info: FileStat)] = []
        for name in listing.names {
            guard let runID = Self.runID(fromFileName: name) else { continue }
            guard case .success(let info) = SecureFS.statEntry(in: folder, name: name),
                  SecureFS.validateRegular(info) == nil,
                  info.mode & (S_IWGRP | S_IWOTH) == 0,
                  info.size > 0, info.size <= Int64(CopilotSRTKExport.maxFileBytes) else {
                refused += 1
                continue
            }
            candidates.append((name, runID, info))
        }
        candidates.sort { lhs, rhs in
            lhs.info.modified != rhs.info.modified ? lhs.info.modified > rhs.info.modified : lhs.name < rhs.name
        }
        if candidates.count > CopilotSRTKExport.maxFiles {
            omitted += candidates.count - CopilotSRTKExport.maxFiles
            candidates.removeLast(candidates.count - CopilotSRTKExport.maxFiles)
        }

        var nextCache: [String: Cached] = [:]
        var publications: [CopilotSRTKPublication] = []
        for candidate in candidates {
            guard shouldContinue() else { return .failure(.cancelled) }
            let key = CacheKey(candidate.info)
            if let cached = cache[candidate.name], cached.key == key {
                nextCache[candidate.name] = cached
                publications.append(cached.publication)
                continue
            }
            guard let publication = readOne(in: folder, candidate.name, runID: candidate.runID, expected: candidate.info) else {
                refused += 1
                continue
            }
            nextCache[candidate.name] = Cached(key: key, publication: publication)
            publications.append(publication)
        }
        cache = nextCache
        publications.sort { lhs, rhs in
            lhs.publishedAt != rhs.publishedAt ? lhs.publishedAt > rhs.publishedAt : lhs.run.runID < rhs.run.runID
        }
        return .success(CopilotSRTKExportSnapshot(
            publications: publications, checkedAt: now(), folderPresent: true,
            refusedFiles: refused, omittedFiles: omitted
        ))
    }

    /// `<run-id>.json` → run ID (lowercase RFC 4122 v4, as the producer
    /// writes it); anything else → nil.
    static func runID(fromFileName name: String) -> String? {
        guard name.hasSuffix(".json") else { return nil }
        let stem = String(name.dropLast(5))
        guard stem.range(of: CopilotSRTKExportDecoder.runIDPattern, options: .regularExpression) != nil else { return nil }
        return stem
    }

    private func readOne(in folder: FileDescriptor, _ name: String, runID: String, expected: FileStat) -> CopilotSRTKPublication? {
        guard case .success(let opened) = SecureFS.openRegularFile(in: folder, name: name, expected: expected.identity) else {
            return nil
        }
        let (file, before) = opened
        var info = stat()
        guard fstat(file.raw, &info) == 0, info.st_uid == currentUID, info.st_mode & (S_IWGRP | S_IWOTH) == 0,
              before.size > 0, before.size <= Int64(CopilotSRTKExport.maxFileBytes) else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(before.size))
        let count = buffer.withUnsafeMutableBytes { pread(file.raw, $0.baseAddress, $0.count, 0) }
        var afterInfo = stat()
        guard count == buffer.count, fstat(file.raw, &afterInfo) == 0 else { return nil }
        let after = FileStat(afterInfo)
        // The producer replaces files atomically; an in-place change during
        // the read yields nothing this time (it is retried next refresh).
        guard after == before, after.isRegular, after.linkCount == 1 else { return nil }
        return try? CopilotSRTKExportDecoder.decode(Data(buffer), expectedRunID: runID, readAt: now())
    }
}

/// Isolated scheduler for the optional copilot-s RTK card: one serial
/// utility queue of its own (never the collector's), reads only while
/// started, at most one refresh at a time and at most one queued behind it
/// (requests coalesce). Triggers: `start()` (app start with the card
/// enabled, or enabling it), FSEvents change signals on the publication
/// folders (they may not exist yet; event paths are ignored, coalesced for
/// `eventCoalescingDelay`), and a `pollInterval` fallback timer, so a folder
/// created later is picked up. `stop()` (disable/quit) is final: in-flight
/// reads stop between files and no further result is delivered; callers
/// also discard late results by their own generation. Nothing is executed
/// or written, and nothing reaches the collector, accounting or billing.
public final class CopilotSRTKExportMonitor: @unchecked Sendable {
    public typealias Outcome = Result<CopilotSRTKExportSnapshot, CopilotSRTKExportReadError>

    public static let defaultPollInterval: TimeInterval = 15
    static let eventCoalescingDelay: TimeInterval = 1

    private let queue = DispatchQueue(label: "copilot-agents-monitoring.copilot-s-rtk", qos: .utility)
    private let reader: CopilotSRTKExportReader
    private let pollInterval: TimeInterval
    private let onResult: @Sendable (Outcome) -> Void
    private let stopLock = NSLock()
    private var stopped = false  // guarded by stopLock

    // Queue-confined.
    private var started = false
    private var readQueued = false
    private var timer: DispatchSourceTimer?
    private var stream: FSEventStreamRef?

    public convenience init(onResult: @escaping @Sendable (Outcome) -> Void) {
        self.init(reader: CopilotSRTKExportReader(), pollInterval: Self.defaultPollInterval, onResult: onResult)
    }

    /// Internal seam: injected reader (disposable home) and poll interval.
    init(reader: CopilotSRTKExportReader, pollInterval: TimeInterval, onResult: @escaping @Sendable (Outcome) -> Void) {
        self.reader = reader
        self.pollInterval = max(1, pollInterval)
        self.onResult = onResult
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        timer?.cancel()
    }

    private var isLive: Bool {
        stopLock.lock()
        defer { stopLock.unlock() }
        return !stopped
    }

    public func start() {
        queue.async { [self] in
            guard !started, isLive else { return }
            started = true
            startStream()
            scheduleTimer()
            enqueueRead()
        }
    }

    /// Final. Safe from any thread; returns without waiting for a read.
    public func stop() {
        stopLock.lock()
        stopped = true
        stopLock.unlock()
        queue.async { [self] in
            stopStream()
            timer?.cancel()
            timer = nil
            started = false
        }
    }

    public func requestRefresh() {
        queue.async { [self] in enqueueRead() }
    }

    // MARK: Queue-confined

    private func enqueueRead(after delay: TimeInterval = 0) {
        guard started, isLive, !readQueued else { return }
        readQueued = true
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            readQueued = false
            guard started, isLive else { return }
            let result = reader.read(shouldContinue: { [weak self] in self?.isLive ?? false })
            guard started, isLive else { return }
            if case .failure(.cancelled) = result { return }
            onResult(result)
        }
    }

    private func scheduleTimer() {
        timer?.cancel()
        let interval = DispatchTimeInterval.milliseconds(Int(pollInterval * 1000))
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        source.setEventHandler { [weak self] in self?.enqueueRead() }
        source.resume()
        timer = source
    }

    fileprivate func handleFileSystemEvent() {
        // On `queue`. Event paths are ignored: only a signal to refresh.
        enqueueRead(after: Self.eventCoalescingDelay)
    }

    private func startStream() {
        let paths = reader.watchPaths
        guard stream == nil, !paths.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<CopilotSRTKExportMonitor>.fromOpaque(info).takeUnretainedValue().handleFileSystemEvent()
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags
        ) else { return }  // polling fallback only
        FSEventStreamSetDispatchQueue(created, queue)
        if FSEventStreamStart(created) {
            stream = created
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
