import CryptoKit
import Darwin
import Foundation

// Optional native observer feed: small, private, bounded metadata files
// written by the opt-in Copilot CLI observer extension
// (`integrations/copilot-extension/agentic-watcher-observer/`, never
// installed or activated by the app) and read by the collector on its
// normal passes. The app never writes, creates, deletes, launches,
// connects to or networks with anything for it; the feed is plain files.
//
// Location: `NativeFeed/` inside the app's data directory
// (`~/Library/Application Support/CopilotAgentsMonitoring/NativeFeed/`, or
// beside a test store), opened without following a symlink at that name.
// The directory must be a real directory owned by this user with mode
// exactly `0700`; otherwise nothing in it is read.
// Files: only `feed-<32 lowercase hex>.json`, regular, single link, owned by
// this user, mode exactly `0600`, at most `maxFileBytes`; at most
// `maxFiles` newest are read per pass. Same-UID processes can write such
// files too: this is a privacy/robustness boundary, not authentication.
//
// Schema (version 1; every key required, no other key, no duplicate keys;
// only fixed enums, booleans, integer epoch milliseconds and 32-hex digests):
//   { "format": "agentic-watcher-native-feed", "version": 1,
//     "writer": hex, "generation": int>=1, "seq": int>=1,
//     "heartbeatAt": ms, "connected": bool, "overflow": bool,
//     "home": hex, "session": hex,
//     "root": { "opening": ms|null, "work": ms|null, "idle": ms|null,
//               "sessionIdle": ms|null, "shutdown": ms|null, "idleAborted": bool },
//     "children": [ { "agent": hex, "role": "review"|"plan_test"|"other",
//                     "work": ms|null, "end": ms|null } ]   (at most 32),
//     "input": { "pending": 0...16, "since": ms|null } }
// - `writer` is random per observer process; `generation` counts its
//   joins; `seq` increases with every write. A lower (generation, seq) than
//   already read for that writer is a rollback and is refused; different
//   bytes at the same (generation, seq) are a rewrite and are refused too
//   (the same bytes again are an unchanged feed).
// - `home` = digest of the identity (device:inode) of the Copilot
//   `session-state` directory the CLI uses; it must equal the approved
//   root's identity. `session` = digest of that identity and the session ID;
//   it must equal a session directory currently listed under the approved
//   root (exact; nothing is guessed from names, paths or times, and no new
//   root is ever discovered from a feed). `agent` uses the collector's
//   existing per-session agent digest, so native and log actors join exactly.
// - Fresh only: `connected` true and `heartbeatAt` within `freshness` of the
//   pass (and at most `maxFutureSkew` ahead). Stale, disconnected, rejected,
//   overflowed or unmatched feeds contribute nothing (the session falls
//   back to log evidence; never idle, answered or finished).
// - `input.pending` counts open explicit `ask_user` questions (exact
//   same-actor toolCallId join; closed only by the same actor's exact
//   request completion/response or ask call end, abandoned only by that
//   sub-agent's end or a session start/resume/shutdown — never by idle);
//   `since` must be set when > 0. `overflow` is true while an evicted
//   working actor or an unrecorded question makes the document incomplete.
// Optional usage preview: a separate file per writer,
// `usage-<same 32 hex>.json` (same directory, ownership, mode, single-link
// and no-follow rules; at most `maxUsageFileBytes`), opened by exact name
// only for a writer whose activity document above was accepted, fresh and
// matched this pass. Apps that predate it never read it, so a newer
// observer keeps their activity unchanged. Schema (version 1; every key
// required, no other key, no duplicate keys):
//   { "format": "agentic-watcher-native-usage", "version": 1,
//     "writer": hex, "generation": int>=1, "seq": int>=1, "heartbeatAt": ms,
//     "home": hex, "session": hex,
//     "usage": { "since": ms, "calls": 0...1_000_000, "dropped": bool,
//                "input": n|null, "output": n|null, "cacheRead": n|null,
//                "cacheWrite": n|null, "reasoning": n|null,   (n: 0...10^12)
//                "context": null | { "current": 0...10^9, "limit": 1...10^9, "at": ms } } }
// - `writer` (and the file name), `generation`, `home` and `session` must
//   equal the accepted activity document's, and `seq` must not be ahead of
//   it (the writer publishes activity first, so a usage file newer than the
//   activity read this pass is not yet authorized by it); `heartbeatAt` must
//   be fresh on its own; (generation, seq) has its own anti-rollback record
//   per writer, updated only after every other check passed.
// - It is a partial preview only (`NativeUsagePreview`): cumulative
//   `assistant.usage` token counts the writer saw since it connected
//   (`usage.since`) and the latest root `session.usage_info` context
//   window. Anything missing, malformed, oversize, stale, rolled back,
//   mismatched, out of bounds or inconsistent (cache read + write above
//   input, reasoning above output, any count with `calls` 0) only drops the
//   preview (an invalid `context` only drops the context); it never affects
//   activity, status counts or the pet. Never stored, never added to
//   usage-record totals or billing, and never summed across writers (a new
//   observer starts a new preview).

/// Anonymous status of the optional native feed (counts only).
public struct PetNativeFeedStatus: Sendable, Equatable {
    public enum Directory: String, Sendable, Equatable {
        /// No feed directory (the observer was never used) or no data directory.
        case absent
        /// Refused: not a real directory, not owned by this user, or group/other permissions.
        case untrusted
        /// It could not be read.
        case unreadable
        case available
        /// Not read: the user turned the native observer off in the app
        /// (session logs only).
        case off
    }

    public var directory: Directory
    /// Sessions under the approved root with a fresh, valid feed.
    public var liveSessions: Int
    /// Valid feeds that are stale or disconnected.
    public var staleFeeds: Int
    /// Valid fresh feeds for another Copilot home or an unlisted session.
    public var unmatchedFeeds: Int
    /// Files refused (malformed, oversize, untrusted, rolled back, overflowed, too many).
    public var rejectedFiles: Int

    public init(
        directory: Directory, liveSessions: Int = 0, staleFeeds: Int = 0, unmatchedFeeds: Int = 0,
        rejectedFiles: Int = 0
    ) {
        self.directory = directory
        self.liveSessions = liveSessions
        self.staleFeeds = staleFeeds
        self.unmatchedFeeds = unmatchedFeeds
        self.rejectedFiles = rejectedFiles
    }

    public static let absent = PetNativeFeedStatus(directory: .absent)

    /// One fixed sentence for the Pets page (no identifiers).
    public var summaryText: String {
        switch directory {
        case .absent:
            return "Native observer: not connected (session logs only)."
        case .untrusted:
            return "Native observer: feed folder refused (not private to you); session logs only."
        case .unreadable:
            return "Native observer: feed folder unreadable; session logs only."
        case .off:
            return "Native observer: off in Agentic Watcher (session logs only)."
        case .available:
            var parts: [String] = []
            if liveSessions > 0 { parts.append(liveSessions == 1 ? "live for 1 session" : "live for \(liveSessions) sessions") }
            if staleFeeds > 0 { parts.append("\(staleFeeds) stale or disconnected") }
            if unmatchedFeeds > 0 { parts.append("\(unmatchedFeeds) not matching a watched session") }
            if rejectedFiles > 0 { parts.append("\(rejectedFiles) refused") }
            if parts.isEmpty { return "Native observer: no live feed (session logs only)." }
            return "Native observer: " + parts.joined(separator: ", ") + "."
        }
    }
}

/// The native observer's *effective* status for the Pets page, from the
/// user's choice in the app and the evidence of the latest pass only. The
/// app never approves or starts the observer (a packaged app may place its
/// files, see `CopilotObserverDeploymentStatus`, and only on explicit,
/// confirmed request turn on Copilot's experimental features and
/// extensions, see `CopilotObserverSettings`; neither is ever a
/// connection), so "on" in the app means only "use it when it is
/// connected". "Connected" needs a
/// fresh, exactly matched feed this pass; other recent sessions without one
/// are counted as using session logs (never assumed connected).
public enum PetObserverStatus: Sendable, Equatable {
    /// Turned off in the app: the feed is not read.
    case off
    /// No feed folder: no observer has run on this Mac (or it was removed).
    case setupNeeded
    /// The folder exists but no observer is writing now.
    case waiting
    /// Fresh feeds for `live` watched sessions; `logOnly` other recent open
    /// sessions have none (they use session logs).
    case connected(live: Int, logOnly: Int)
    /// Only stale or disconnected feeds: session logs are used.
    case disconnected(stale: Int)
    /// Fresh feeds, but none for a session this app watches.
    case unmatched(feeds: Int)
    /// The folder was refused (not private to you) or could not be read.
    case refused
    case unreadable

    /// - Parameters:
    ///   - desired: the app's "use the native observer" choice (default on).
    ///   - frame: the latest pass (nil: none yet).
    public static func resolve(desired: Bool, frame: PetActivityFrame?, now: Date) -> PetObserverStatus {
        guard desired else { return .off }
        guard let frame else { return .waiting }
        let status = frame.native
        switch status.directory {
        case .off: return .off
        case .absent: return .setupNeeded
        case .untrusted: return .refused
        case .unreadable: return .unreadable
        case .available: break
        }
        if status.liveSessions > 0 {
            let logOnly = frame.sessions.filter { marks in
                guard !marks.nativeLive else { return false }
                let state = marks.activity(now: now).state
                return state != .closed && state != .expired
            }.count
            return .connected(live: status.liveSessions, logOnly: logOnly)
        }
        if status.unmatchedFeeds > 0 { return .unmatched(feeds: status.unmatchedFeeds) }
        if status.staleFeeds > 0 { return .disconnected(stale: status.staleFeeds) }
        return .waiting
    }

    /// Short state name.
    public var title: String {
        switch self {
        case .off: return "Off"
        case .setupNeeded: return "Setup needed"
        case .waiting: return "Waiting for a connection"
        case .connected: return "Connected"
        case .disconnected: return "Disconnected (session logs)"
        case .unmatched: return "Connected elsewhere (session logs)"
        case .refused: return "Feed folder refused (session logs)"
        case .unreadable: return "Feed folder unreadable (session logs)"
        }
    }

    /// One plain sentence (counts only, no identifiers).
    public var detail: String {
        switch self {
        case .off:
            return "Agentic Watcher does not read the observer feed; the pet uses session logs only."
        case .setupNeeded:
            return "No observer feed folder was found: the observer has not run on this Mac yet (or its folder was removed). The pet uses session logs until it is set up and loaded by a new local Copilot session."
        case .waiting:
            return "The feed folder exists, but no observer is writing now (no local Copilot session with it loaded is running, or extensions are off or it has not been approved there). The pet uses session logs."
        case .connected(let live, let logOnly):
            let sessions = live == 1 ? "1 session" : "\(live) sessions"
            let others = logOnly == 0 ? ""
                : (logOnly == 1 ? " 1 other recent session has no live feed and uses session logs."
                   : " \(logOnly) other recent sessions have no live feed and use session logs.")
            return "Live feed for \(sessions) this pass.\(others) Sessions started before the observer loaded are not observed."
        case .disconnected(let stale):
            return stale == 1
                ? "1 observer feed is stale or disconnected, so the pet uses session logs (never idle or finished because of it)."
                : "\(stale) observer feeds are stale or disconnected, so the pet uses session logs (never idle or finished because of them)."
        case .unmatched(let feeds):
            return feeds == 1
                ? "1 live feed belongs to a Copilot home or session this app does not watch; the pet uses session logs."
                : "\(feeds) live feeds belong to a Copilot home or sessions this app does not watch; the pet uses session logs."
        case .refused:
            return "The NativeFeed folder is not private to you, so nothing in it is read; the pet uses session logs."
        case .unreadable:
            return "The NativeFeed folder could not be read; the pet uses session logs."
        }
    }

    /// Setup steps help (not connected, not off).
    public var needsSetupHelp: Bool {
        switch self {
        case .setupNeeded, .waiting, .disconnected, .unmatched: return true
        default: return false
        }
    }
}

/// Validated native marks for one matched session.
public struct PetNativeSessionMarks: Sendable, Equatable {
    public var rootOpening: Date?
    public var rootWork: Date?
    /// Root foreground idle (`assistant.idle`).
    public var rootIdle: Date?
    /// Whole-session quiescence (`session.idle`).
    public var sessionIdle: Date?
    public var rootShutdown: Date?
    /// The latest idle (root or session) was aborted.
    public var idleAborted: Bool
    public var inputPending: Int
    public var inputSince: Date?
    /// Sub-agent actors by exact per-session agent digest.
    var children: [String: PetChildActorMarks]

    public init(
        rootOpening: Date? = nil, rootWork: Date? = nil, rootIdle: Date? = nil, sessionIdle: Date? = nil,
        rootShutdown: Date? = nil, idleAborted: Bool = false, inputPending: Int = 0, inputSince: Date? = nil
    ) {
        self.rootOpening = rootOpening
        self.rootWork = rootWork
        self.rootIdle = rootIdle
        self.sessionIdle = sessionIdle
        self.rootShutdown = rootShutdown
        self.idleAborted = idleAborted
        self.inputPending = inputPending
        self.inputSince = inputSince
        self.children = [:]
    }

    /// Two fresh feeds for the same session (e.g. a reload overlap): latest
    /// time per signal; open questions add up.
    mutating func merge(_ other: PetNativeSessionMarks) {
        let ownIdle = PetSessionActivityMarks.later(rootIdle, sessionIdle)
        let otherIdle = PetSessionActivityMarks.later(other.rootIdle, other.sessionIdle)
        if let otherIdle, otherIdle > (ownIdle ?? .distantPast) { idleAborted = other.idleAborted }
        rootOpening = PetSessionActivityMarks.later(rootOpening, other.rootOpening)
        rootWork = PetSessionActivityMarks.later(rootWork, other.rootWork)
        rootIdle = PetSessionActivityMarks.later(rootIdle, other.rootIdle)
        sessionIdle = PetSessionActivityMarks.later(sessionIdle, other.sessionIdle)
        rootShutdown = PetSessionActivityMarks.later(rootShutdown, other.rootShutdown)
        if other.inputPending > 0 {
            if inputPending > 0, let own = inputSince, let theirs = other.inputSince {
                inputSince = min(own, theirs)
            } else if inputPending == 0 {
                inputSince = other.inputSince
            }
            inputPending = min(inputPending + other.inputPending, PetNativeFeed.maxPendingInput)
        }
        for (key, actor) in other.children {
            if var existing = children[key] {
                existing.merge(actor)
                children[key] = existing
            } else {
                children[key] = actor
            }
        }
    }

    /// Merges into a session's marks (latest time per signal).
    func apply(to marks: inout PetSessionActivityMarks) {
        let logIdle = PetSessionActivityMarks.later(marks.rootTurnEnd, marks.sessionIdle)
        let nativeIdle = PetSessionActivityMarks.later(rootIdle, sessionIdle)
        if let nativeIdle, nativeIdle >= (logIdle ?? .distantPast) { marks.idleAborted = idleAborted }
        marks.rootOpening = PetSessionActivityMarks.later(marks.rootOpening, rootOpening)
        marks.rootWork = PetSessionActivityMarks.later(marks.rootWork, rootWork)
        marks.rootTurnEnd = PetSessionActivityMarks.later(marks.rootTurnEnd, rootIdle)
        marks.sessionIdle = PetSessionActivityMarks.later(marks.sessionIdle, sessionIdle)
        marks.rootShutdown = PetSessionActivityMarks.later(marks.rootShutdown, rootShutdown)
        for (key, actor) in children { marks.mergeChild(key, actor) }
        marks.inputRequested = inputPending > 0 ? inputSince : nil
        marks.nativeLive = true
        marks.nativeObservedRoot = marks.nativeObservedRoot
            || [rootOpening, rootWork, rootIdle, sessionIdle].contains { $0 != nil }
    }
}

/// Why a feed file contributed nothing (anonymous).
enum PetNativeFeedRejection: Error, Equatable {
    case untrusted
    case oversize
    case malformed
    case regressed
    case overflow
    case tooMany
}

/// Collector memory: the highest (generation, seq) read per writer.
struct PetNativeFeedProgress {
    static let capacity = 64

    private struct Entry {
        var generation: Int64
        var seq: Int64
        /// Digest of the exact bytes read at this position.
        var content: String
        var seenAt: Date
    }

    private var writers: [String: Entry] = [:]
    /// The same record for the writers' separate usage documents (its own
    /// positions; never mixed with activity documents).
    private var usageWriters: [String: Entry] = [:]

    var count: Int { writers.count }
    var usageCount: Int { usageWriters.count }

    /// Accepts the document's position unless it is lower than one already
    /// read for its writer (a rollback), or the same position with other
    /// bytes (a rewrite). A refused document leaves the record unchanged.
    mutating func accept(writer: String, generation: Int64, seq: Int64, content: String, now: Date) -> Bool {
        Self.accept(&writers, writer: writer, generation: generation, seq: seq, content: content, now: now)
    }

    /// `accept` for a writer's usage document (separate record).
    mutating func acceptUsage(writer: String, generation: Int64, seq: Int64, content: String, now: Date) -> Bool {
        Self.accept(&usageWriters, writer: writer, generation: generation, seq: seq, content: content, now: now)
    }

    private static func accept(
        _ writers: inout [String: Entry], writer: String, generation: Int64, seq: Int64, content: String, now: Date
    ) -> Bool {
        if let entry = writers[writer] {
            if generation < entry.generation || (generation == entry.generation && seq < entry.seq) { return false }
            if generation == entry.generation, seq == entry.seq, content != entry.content { return false }
        }
        writers[writer] = Entry(generation: generation, seq: seq, content: content, seenAt: now)
        if writers.count > capacity {
            let keep = writers.sorted { lhs, rhs in
                lhs.value.seenAt != rhs.value.seenAt ? lhs.value.seenAt > rhs.value.seenAt : lhs.key < rhs.key
            }.prefix(capacity)
            writers = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        return true
    }

    mutating func removeAll() {
        writers.removeAll()
        usageWriters.removeAll()
    }
}

/// One parsed, validated document (before freshness and matching).
struct PetNativeFeedDocument: Equatable {
    /// Digest of the exact bytes (rewrite detection only).
    let content: String
    let writer: String
    let generation: Int64
    let seq: Int64
    let heartbeatAt: Date
    let connected: Bool
    let home: String
    let session: String
    let marks: PetNativeSessionMarks
}

/// One parsed, validated usage preview document (before joining).
struct PetNativeUsageDocument: Equatable {
    /// Digest of the exact bytes (rewrite detection only).
    let content: String
    let writer: String
    let generation: Int64
    let seq: Int64
    let heartbeatAt: Date
    let home: String
    let session: String
    let usage: NativeUsagePreview
}

public enum PetNativeFeed {
    static let format = "agentic-watcher-native-feed"
    static let version = 1
    static let usageFormat = "agentic-watcher-native-usage"
    static let usageVersion = 1
    static let maxUsageFileBytes = 4 * 1_024
    static let maxUsageCalls: Int64 = 1_000_000
    static let maxUsageTokens: Int64 = 1_000_000_000_000
    static let maxContextTokens: Int64 = 1_000_000_000
    /// The writer counts usage dated at most this long before it connected.
    static let usageConnectSkew: TimeInterval = 5
    static let directoryName = "NativeFeed"
    static let maxFileBytes = 16 * 1_024
    static let maxFiles = 32
    static let maxListedEntries = 256
    static let maxChildren = PetSessionActivityMarks.maxChildActors
    static let maxPendingInput = 16
    /// The observer writes at least every 10 s while connected.
    public static let freshness: TimeInterval = 30
    /// Marks older than this are refused as malformed (bounded history).
    static let maxMarkAge: TimeInterval = 30 * 86_400
    static let digestDomain = "agentic-watcher-native-v1"

    /// The feed directory for a store location (nil: in-memory store or no
    /// Application Support).
    static func directory(for location: StoreLocation) -> URL? {
        switch location {
        case .inMemory:
            return nil
        case .directory(let url):
            return url.appendingPathComponent(directoryName, isDirectory: true)
        case .applicationSupport:
            guard let base = try? FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
            ) else { return nil }
            return base.appendingPathComponent(AggregateStore.directoryName, isDirectory: true)
                .appendingPathComponent(directoryName, isDirectory: true)
        }
    }

    // MARK: Digests (the observer computes the same with Node's crypto)

    /// Canonical identity text of the approved `session-state` root.
    static func homeIdentity(_ identity: FileIdentity) -> String {
        "\(UInt32(truncatingIfNeeded: identity.device)):\(identity.inode)"
    }

    static func homeDigest(_ identity: FileIdentity) -> String {
        digest([digestDomain, "home", homeIdentity(identity)])
    }

    static func sessionDigest(_ identity: FileIdentity, sessionKey: String) -> String {
        digest([digestDomain, "session", homeIdentity(identity), sessionKey])
    }

    /// First 16 bytes of SHA-256 over the NUL-joined UTF-8 parts, lowercase hex.
    static func digest(_ parts: [String]) -> String {
        var input = Data()
        for (index, part) in parts.enumerated() {
            if index > 0 { input.append(0) }
            input.append(contentsOf: part.utf8)
        }
        return SHA256.hash(data: input).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Reading

    struct Result {
        var status: PetNativeFeedStatus
        /// Fresh, matched marks by session key.
        var sessions: [String: PetNativeSessionMarks]
        /// Latest heartbeat of the fresh, matched feeds by session key.
        var heartbeats: [String: Date] = [:]
        /// Oldest heartbeat among the feeds contributing to that session's
        /// marks (the merged marks are current only while every one of them
        /// is fresh).
        var oldestHeartbeats: [String: Date] = [:]
        /// Partial usage preview by session key: of the matched feeds that
        /// carry one, the most recently connected writer's (never summed
        /// across writers).
        var usage: [String: NativeUsagePreview] = [:]
        /// The heartbeat of the usage document each preview came from (its
        /// own freshness).
        var usageHeartbeats: [String: Date] = [:]
    }

    /// Reads and validates the feed directory. `rootIdentity` is the
    /// approved `session-state` root as opened this pass; `sessionKeys` the
    /// sessions currently listed under it.
    static func read(
        directory: URL, rootIdentity: FileIdentity, sessionKeys: Set<String>, now: Date,
        progress: inout PetNativeFeedProgress
    ) -> Result {
        var result = Result(status: PetNativeFeedStatus(directory: .absent), sessions: [:])
        let parent = directory.deletingLastPathComponent().path
        let parentFD: FileDescriptor
        switch SecureFS.openAnchorDirectory(parent) {
        case .success(let fd): parentFD = fd
        case .failure: return result
        }
        let dir: FileDescriptor
        switch SecureFS.openDirectory(in: parentFD, name: directoryName, fixedName: true) {
        case .success(let fd): dir = fd
        case .failure(.notFound): return result
        case .failure(.symbolicLink), .failure(.notDirectory):
            result.status.directory = .untrusted
            return result
        case .failure:
            result.status.directory = .unreadable
            return result
        }
        var info = stat()
        guard fstat(dir.raw, &info) == 0 else {
            result.status.directory = .unreadable
            return result
        }
        guard info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
            result.status.directory = .untrusted
            return result
        }
        let listing = SecureFS.listNames(in: dir, limit: maxListedEntries)
        guard !listing.failed else {
            result.status.directory = .unreadable
            return result
        }
        result.status.directory = .available
        var candidates: [(name: String, modified: Date)] = []
        for name in listing.names where isFeedFileName(name) {
            guard case .success(let entry) = SecureFS.statEntry(in: dir, name: name) else {
                result.status.rejectedFiles += 1
                continue
            }
            candidates.append((name, entry.modified))
        }
        candidates.sort { $0.modified != $1.modified ? $0.modified > $1.modified : $0.name < $1.name }
        if candidates.count > maxFiles {
            result.status.rejectedFiles += candidates.count - maxFiles
            candidates = Array(candidates.prefix(maxFiles))
        }
        let home = homeDigest(rootIdentity)
        var sessionsByDigest: [String: String] = [:]
        for key in sessionKeys { sessionsByDigest[sessionDigest(rootIdentity, sessionKey: key)] = key }
        var usageSources: [String: (since: Date, heartbeat: Date, writer: String)] = [:]
        for candidate in candidates {
            let document: PetNativeFeedDocument
            switch load(name: candidate.name, in: dir, now: now) {
            case .failure:
                result.status.rejectedFiles += 1
                continue
            case .success(let parsed):
                document = parsed
            }
            guard progress.accept(
                writer: document.writer, generation: document.generation, seq: document.seq,
                content: document.content, now: now
            ) else {
                result.status.rejectedFiles += 1
                continue
            }
            let age = now.timeIntervalSince(document.heartbeatAt)
            guard document.connected, age <= freshness,
                  document.heartbeatAt <= now.addingTimeInterval(PetActivityObserver.maxFutureSkew) else {
                result.status.staleFeeds += 1
                continue
            }
            guard document.home == home, let key = sessionsByDigest[document.session] else {
                result.status.unmatchedFeeds += 1
                continue
            }
            if var existing = result.sessions[key] {
                existing.merge(document.marks)
                result.sessions[key] = existing
            } else {
                result.sessions[key] = document.marks
            }
            result.heartbeats[key] = PetSessionActivityMarks.later(result.heartbeats[key], document.heartbeatAt)
            result.oldestHeartbeats[key] = min(result.oldestHeartbeats[key] ?? document.heartbeatAt, document.heartbeatAt)
            // Optional usage preview: only after the activity document was
            // fully accepted; its own failures change nothing above.
            if let sample = usagePreview(for: document, in: dir, now: now, progress: &progress) {
                let usage = sample.preview
                let candidate = (since: usage.since, heartbeat: sample.heartbeatAt, writer: document.writer)
                if let current = usageSources[key],
                   (current.since, current.heartbeat, current.writer) >= (candidate.since, candidate.heartbeat, candidate.writer) {
                    continue
                }
                usageSources[key] = candidate
                result.usage[key] = usage
                result.usageHeartbeats[key] = sample.heartbeatAt
            }
        }
        result.status.liveSessions = result.sessions.count
        return result
    }

    static func isFeedFileName(_ name: String) -> Bool {
        guard name.hasPrefix("feed-"), name.hasSuffix(".json"), name.utf8.count == 5 + 32 + 5 else { return false }
        return isDigest(String(name.dropFirst(5).dropLast(5)))
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy {
            ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9")) || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f"))
        }
    }

    private static func load(name: String, in dir: FileDescriptor, now: Date) -> Swift.Result<PetNativeFeedDocument, PetNativeFeedRejection> {
        switch readPrivateFile(name: name, in: dir, maxBytes: maxFileBytes) {
        case .failure(let rejection): return .failure(rejection)
        case .success(let data): return parse(data, now: now)
        }
    }

    /// Reads one feed-directory file by exact name: regular, single link,
    /// no symlink, owned by this user, mode exactly `0600`, at most
    /// `maxBytes`.
    private static func readPrivateFile(
        name: String, in dir: FileDescriptor, maxBytes: Int
    ) -> Swift.Result<Data, PetNativeFeedRejection> {
        let fd: FileDescriptor
        switch SecureFS.openRegularFile(in: dir, name: name) {
        case .success(let opened): fd = opened.0
        case .failure: return .failure(.untrusted)
        }
        var info = stat()
        guard fstat(fd.raw, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o777 == 0o600 else {
            return .failure(.untrusted)
        }
        guard info.st_size >= 0, info.st_size <= Int64(maxBytes) else { return .failure(.oversize) }
        var data = Data()
        let chunk = 4_096
        var buffer = [UInt8](repeating: 0, count: chunk)
        while data.count <= maxBytes {
            let count = Darwin.read(fd.raw, &buffer, chunk)
            if count < 0 { return .failure(.malformed) }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= maxBytes else { return .failure(.oversize) }
        return .success(data)
    }

    /// The usage preview of one accepted, fresh, matched activity document:
    /// its writer's `usage-<writer>.json`, joined exactly (writer,
    /// generation, home, session), not ahead of that activity document
    /// (`seq`), fresh on its own and not rolled back. Every check runs
    /// before the anti-rollback record is updated, so a refused file
    /// (stale, future, mismatched, ahead) never blocks later valid ones.
    /// nil for anything else; never counted in the feed status.
    private static func usagePreview(
        for document: PetNativeFeedDocument, in dir: FileDescriptor, now: Date,
        progress: inout PetNativeFeedProgress
    ) -> (preview: NativeUsagePreview, heartbeatAt: Date)? {
        guard case .success(let data) = readPrivateFile(
            name: "usage-\(document.writer).json", in: dir, maxBytes: maxUsageFileBytes
        ), case .success(let usage) = parseUsageDocument(data, now: now),
              usage.writer == document.writer, usage.generation == document.generation,
              usage.home == document.home, usage.session == document.session,
              usage.seq <= document.seq
        else { return nil }
        let age = now.timeIntervalSince(usage.heartbeatAt)
        guard age <= freshness, usage.heartbeatAt <= now.addingTimeInterval(PetActivityObserver.maxFutureSkew),
              progress.acceptUsage(
                  writer: usage.writer, generation: usage.generation, seq: usage.seq,
                  content: usage.content, now: now
              )
        else { return nil }
        return (usage.usage, usage.heartbeatAt)
    }

    /// Strict schema validation (see the file comment); internal for tests.
    static func parse(_ data: Data, now: Date) -> Swift.Result<PetNativeFeedDocument, PetNativeFeedRejection> {
        guard data.count <= maxFileBytes else { return .failure(.oversize) }
        guard !StrictJSON.hasDuplicateKeys(data),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["format", "version", "writer", "generation", "seq", "heartbeatAt", "connected",
                                   "overflow", "home", "session", "root", "children", "input"],
              object["format"] as? String == format,
              integer(object["version"]) == Int64(version),
              let writer = object["writer"] as? String, isDigest(writer),
              let generation = integer(object["generation"]), generation >= 1,
              let seq = integer(object["seq"]), seq >= 1,
              let heartbeat = integer(object["heartbeatAt"]),
              let connected = boolean(object["connected"]),
              let overflow = boolean(object["overflow"]),
              let home = object["home"] as? String, isDigest(home),
              let session = object["session"] as? String, isDigest(session),
              let root = object["root"] as? [String: Any],
              Set(root.keys) == ["opening", "work", "idle", "sessionIdle", "shutdown", "idleAborted"],
              let idleAborted = boolean(root["idleAborted"]),
              let children = object["children"] as? [Any], children.count <= maxChildren,
              let input = object["input"] as? [String: Any], Set(input.keys) == ["pending", "since"],
              let pending = integer(input["pending"]), (0...Int64(maxPendingInput)).contains(pending)
        else { return .failure(.malformed) }
        guard !overflow else { return .failure(.overflow) }
        func mark(_ value: Any?) -> Date?? {
            if value is NSNull { return .some(nil) }
            guard let ms = integer(value) else { return nil }
            let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1_000)
            guard date <= now.addingTimeInterval(PetActivityObserver.maxFutureSkew),
                  now.timeIntervalSince(date) <= maxMarkAge else { return nil }
            return .some(date)
        }
        guard let opening = mark(root["opening"]), let work = mark(root["work"]), let idle = mark(root["idle"]),
              let sessionIdle = mark(root["sessionIdle"]), let shutdown = mark(root["shutdown"]),
              let since = mark(input["since"]),
              (pending == 0) == (since == nil)
        else { return .failure(.malformed) }
        var marks = PetNativeSessionMarks(
            rootOpening: opening, rootWork: work, rootIdle: idle, sessionIdle: sessionIdle,
            rootShutdown: shutdown, idleAborted: idleAborted, inputPending: Int(pending), inputSince: since
        )
        for item in children {
            guard let child = item as? [String: Any], Set(child.keys) == ["agent", "role", "work", "end"],
                  let agent = child["agent"] as? String, isDigest(agent), marks.children[agent] == nil,
                  let rawRole = child["role"] as? String, let role = PetAgentRole(rawValue: rawRole),
                  let childWork = mark(child["work"]), let childEnd = mark(child["end"])
            else { return .failure(.malformed) }
            marks.children[agent] = PetChildActorMarks(role: role, work: childWork, end: childEnd)
        }
        let content = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return .success(PetNativeFeedDocument(
            content: content, writer: writer, generation: generation, seq: seq,
            heartbeatAt: Date(timeIntervalSince1970: TimeInterval(heartbeat) / 1_000),
            connected: connected, home: home, session: session, marks: marks
        ))
    }

    /// Strict validation of a usage preview document (see the file
    /// comment); internal for tests. Joining and freshness are checked by
    /// `usagePreview(for:in:now:progress:)`.
    static func parseUsageDocument(_ data: Data, now: Date) -> Swift.Result<PetNativeUsageDocument, PetNativeFeedRejection> {
        guard data.count <= maxUsageFileBytes else { return .failure(.oversize) }
        guard !StrictJSON.hasDuplicateKeys(data),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["format", "version", "writer", "generation", "seq", "heartbeatAt", "home",
                                   "session", "usage"],
              object["format"] as? String == usageFormat,
              integer(object["version"]) == Int64(usageVersion),
              let writer = object["writer"] as? String, isDigest(writer),
              let generation = integer(object["generation"]), generation >= 1,
              let seq = integer(object["seq"]), seq >= 1,
              let heartbeat = integer(object["heartbeatAt"]),
              let home = object["home"] as? String, isDigest(home),
              let session = object["session"] as? String, isDigest(session)
        else { return .failure(.malformed) }
        let heartbeatAt = Date(timeIntervalSince1970: TimeInterval(heartbeat) / 1_000)
        guard let usage = parseUsage(object["usage"], heartbeatAt: heartbeatAt, now: now) else {
            return .failure(.malformed)
        }
        let content = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return .success(PetNativeUsageDocument(
            content: content, writer: writer, generation: generation, seq: seq, heartbeatAt: heartbeatAt,
            home: home, session: session, usage: usage
        ))
    }

    /// The `usage` object of a usage document: nil when malformed, out of
    /// bounds or inconsistent.
    static func parseUsage(_ value: Any?, heartbeatAt: Date, now: Date) -> NativeUsagePreview? {
        guard let object = value as? [String: Any],
              Set(object.keys) == ["since", "calls", "dropped", "input", "output", "cacheRead", "cacheWrite",
                                   "reasoning", "context"],
              let sinceMs = integer(object["since"]),
              let calls = integer(object["calls"]), (0...maxUsageCalls).contains(calls),
              let dropped = boolean(object["dropped"])
        else { return nil }
        let since = Date(timeIntervalSince1970: TimeInterval(sinceMs) / 1_000)
        guard since <= heartbeatAt, since <= now.addingTimeInterval(PetActivityObserver.maxFutureSkew),
              now.timeIntervalSince(since) <= maxMarkAge else { return nil }
        /// `.some(nil)`: JSON null (unknown); nil: invalid.
        func tokens(_ value: Any?) -> Int64?? {
            if value is NSNull { return .some(nil) }
            guard let count = integer(value), (0...maxUsageTokens).contains(count) else { return nil }
            return .some(count)
        }
        guard let input = tokens(object["input"]), let output = tokens(object["output"]),
              let cacheRead = tokens(object["cacheRead"]), let cacheWrite = tokens(object["cacheWrite"]),
              let reasoning = tokens(object["reasoning"])
        else { return nil }
        let fields = [input, output, cacheRead, cacheWrite, reasoning]
        // No calls: nothing is known (never a zero).
        if calls == 0, fields.contains(where: { $0 != nil }) { return nil }
        // Breakdowns never exceed their whole (input includes cache;
        // reasoning is part of output).
        if let input, (cacheRead ?? 0) + (cacheWrite ?? 0) > input { return nil }
        if let output, let reasoning, reasoning > output { return nil }
        return NativeUsagePreview(
            since: since, calls: calls, dropped: dropped, input: input, output: output,
            cacheRead: cacheRead, cacheWrite: cacheWrite, reasoning: reasoning,
            context: parseContext(object["context"], since: since, now: now)
        )
    }

    /// The preview's context window: nil when null, malformed, out of
    /// bounds or out of time range (unknown; the counts stay usable).
    private static func parseContext(_ value: Any?, since: Date, now: Date) -> NativeUsagePreview.ContextWindow? {
        guard let window = value as? [String: Any], Set(window.keys) == ["current", "limit", "at"],
              let current = integer(window["current"]), (0...maxContextTokens).contains(current),
              let limit = integer(window["limit"]), (1...maxContextTokens).contains(limit),
              let atMs = integer(window["at"])
        else { return nil }
        let at = Date(timeIntervalSince1970: TimeInterval(atMs) / 1_000)
        guard at >= since.addingTimeInterval(-usageConnectSkew),
              at <= now.addingTimeInterval(PetActivityObserver.maxFutureSkew),
              now.timeIntervalSince(at) <= maxMarkAge else { return nil }
        return NativeUsagePreview.ContextWindow(currentTokens: current, tokenLimit: limit, reportedAt: at)
    }

    /// A JSON integer (not a boolean, not fractional) within ±2^53.
    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) <= 9_007_199_254_740_992 else { return nil }
        return Int64(double)
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}
