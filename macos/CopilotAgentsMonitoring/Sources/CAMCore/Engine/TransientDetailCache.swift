import Foundation

/// Insertion-ordered map that evicts its oldest entries beyond `capacity`.
/// Used for every in-memory join/detail table so memory stays bounded.
///
/// Each insertion is tagged with a sequence number so that a key removed and
/// later re-inserted is evicted by its new position, never by a stale one.
/// The order log is compacted so it stays within a small multiple of
/// `capacity` even under repeated insert/remove cycles.
struct BoundedFIFOMap<Key: Hashable, Value> {
    let capacity: Int
    private var storage: [Key: (seq: UInt64, value: Value)] = [:]
    private var order: [(key: Key, seq: UInt64)] = []
    private var head = 0
    private var nextSeq: UInt64 = 0
    private(set) var evictions = 0

    init(capacity: Int) {
        self.capacity = max(capacity, 1)
    }

    var count: Int { storage.count }

    /// Current keys, in unspecified order.
    var keys: [Key] { Array(storage.keys) }

    subscript(key: Key) -> Value? { storage[key]?.value }

    func contains(_ key: Key) -> Bool { storage[key] != nil }

    /// Updating an existing key keeps its original FIFO position.
    mutating func update(_ key: Key, default defaultValue: @autoclosure () -> Value, _ body: (inout Value) -> Void) {
        if storage[key] == nil {
            nextSeq &+= 1
            storage[key] = (nextSeq, defaultValue())
            order.append((key, nextSeq))
            evictIfNeeded()
        }
        if var entry = storage[key] {
            body(&entry.value)
            storage[key] = entry
        }
    }

    mutating func set(_ key: Key, _ value: Value) {
        update(key, default: value) { $0 = value }
    }

    @discardableResult
    mutating func remove(_ key: Key) -> Value? {
        let removed = storage.removeValue(forKey: key)?.value
        compactIfNeeded()
        return removed
    }

    mutating func removeAll() {
        storage.removeAll()
        order.removeAll()
        head = 0
        evictions = 0
    }

    private mutating func evictIfNeeded() {
        while storage.count > capacity, head < order.count {
            let oldest = order[head]
            head += 1
            if let current = storage[oldest.key], current.seq == oldest.seq {
                storage.removeValue(forKey: oldest.key)
                evictions += 1
            }
        }
        compactIfNeeded()
    }

    private mutating func compactIfNeeded() {
        guard order.count - head > 2 * capacity || head > capacity else { return }
        order = order[head...].filter { storage[$0.key]?.seq == $0.seq }
        head = 0
    }
}

/// Bounded text copied out of a transient source object.
public struct BoundedText: Sendable, Equatable {
    public let text: String
    public let truncated: Bool
    public let originalBytes: Int

    init?(_ value: Any?, maxBytes: Int = MonitorSettings.maxDetailTextBytes) {
        guard let raw = value as? String else { return nil }
        let cleaned = TextSanitizer.multiline(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let bounded = TextSanitizer.truncate(cleaned, maxBytes: maxBytes)
        text = bounded.text
        truncated = bounded.truncated
        originalBytes = raw.utf8.count
    }
}

/// Availability of one detail field for display. Text is never persisted.
public enum DetailText: Sendable, Equatable {
    /// Observed in a record read during this app run (memory only).
    case observed(BoundedText)
    /// Not present in the records read (the start record was read this run
    /// without the candidate field, or no start record was read at all).
    case notCaptured
    /// The invocation was first read before this app run. Detail text is never
    /// persisted, so it is not available.
    case notRetained
    /// Read during this app run, but discarded when an in-memory bound was
    /// reached (detail entries, or pending tool-start text).
    case droppedAtMemoryLimit
    /// Not available, and the in-memory record of which invocations started
    /// this run has itself overflowed, so it cannot be told whether the text
    /// was read before this run or dropped at the memory bound.
    case notRetainedOrDropped
}

/// Memory-only store for agent descriptions, candidate task titles /
/// assignments and the main-session first-message excerpt. Every table is
/// bounded; nothing is written to disk.
///
/// - Tool-start text (candidate title/assignment) waits in a small, separate
///   pending map and is moved to an invocation entry only when a
///   `subagent.started` with the same key arrives (rule J2). Text from
///   ordinary tools therefore never displaces sub-agent details.
/// - Invocation entries hold text only for sub-agents started this run.
/// - A larger key-only map remembers which invocations started this run and
///   whether their spawning tool start was observed, so eviction of text
///   is reported as "dropped" rather than "read before this run".
struct TransientDetailCache {
    struct Entry {
        var agentDescription: BoundedText?
        var taskTitle: BoundedText?
        var assignment: BoundedText?
        /// The spawning tool start carried text that was evicted from the
        /// pending map before this start arrived.
        var toolTextDropped = false
    }

    struct PendingText {
        var title: BoundedText?
        var assignment: BoundedText?
    }

    /// Text for invocations started this run.
    private var entries = BoundedFIFOMap<InvocationKey, Entry>(capacity: MonitorSettings.maxTransientDetailEntries)
    /// Tool-start text awaiting a matching sub-agent start.
    private var pendingText = BoundedFIFOMap<InvocationKey, PendingText>(capacity: MonitorSettings.maxPendingToolTexts)
    /// Tool starts seen this run; value = whether the record carried text.
    private var toolStarts = BoundedFIFOMap<InvocationKey, Bool>(capacity: MonitorSettings.maxRecentToolStarts)
    /// Invocations whose start was read this run; value = spawning tool start
    /// observed this run (rule J2 evidence; never persisted).
    private var started = BoundedFIFOMap<InvocationKey, Bool>(capacity: MonitorSettings.maxStartedInvocationKeys)

    /// Main-session first-message excerpt per session key. An entry exists
    /// only when that session's event log was read from offset 0 during this
    /// app run (so "first" is known); `.awaiting` until the first eligible
    /// candidate `user.message` is read, then fixed for the rest of the run.
    enum MainExcerptState: Equatable {
        case awaiting
        case observed(BoundedText)
    }
    private var mainExcerpts = BoundedFIFOMap<String, MainExcerptState>(capacity: MonitorSettings.maxSessionDirectories)

    /// Called when a session log read starts at offset 0 (first read this
    /// run, or a new generation after replacement/truncation). Any previous
    /// excerpt belongs to replaced content and is discarded.
    mutating func beginMainExcerptFromLogStart(sessionKey: String) {
        mainExcerpts.remove(sessionKey)
        mainExcerpts.set(sessionKey, .awaiting)
    }

    /// Whether the next eligible `user.message` of this session is its first.
    func wantsMainExcerpt(sessionKey: String) -> Bool {
        mainExcerpts[sessionKey] == .awaiting
    }

    /// First eligible message wins; later or replayed messages never replace it.
    mutating func recordMainExcerpt(sessionKey: String, excerpt: BoundedText) {
        guard wantsMainExcerpt(sessionKey: sessionKey) else { return }
        mainExcerpts.set(sessionKey, .observed(excerpt))
    }

    /// - Parameter recordsRead: stored record count for the session (may
    ///   include records read before this app run).
    func mainExcerpt(for sessionKey: String, recordsRead: Int64) -> DetailText {
        switch mainExcerpts[sessionKey] {
        case .observed(let text)?: return .observed(text)
        case .awaiting?: return .notCaptured
        case nil:
            if recordsRead == 0 { return .notCaptured }
            return mainExcerpts.evictions > 0 ? .notRetainedOrDropped : .notRetained
        }
    }

    /// Drops excerpt state for sessions no longer discovered.
    mutating func retainMainExcerpts(for sessionKeys: Set<String>) {
        for key in mainExcerpts.keys where !sessionKeys.contains(key) {
            mainExcerpts.remove(key)
        }
    }

    mutating func removeAllMainExcerpts() {
        mainExcerpts.removeAll()
    }

    mutating func recordToolStart(_ key: InvocationKey, title: BoundedText?, assignment: BoundedText?) {
        let hasText = title != nil || assignment != nil
        toolStarts.set(key, hasText)
        if started.contains(key) {
            // Unusual order: the sub-agent start was read first.
            started.set(key, true)
            guard hasText else { return }
            if entries.contains(key) {
                entries.update(key, default: Entry()) { entry in
                    if entry.taskTitle == nil { entry.taskTitle = title }
                    if entry.assignment == nil { entry.assignment = assignment }
                }
            }
            return
        }
        guard hasText else { return }
        pendingText.set(key, PendingText(title: title, assignment: assignment))
    }

    /// Returns whether the spawning tool start was observed this run.
    mutating func recordInvocationStart(_ key: InvocationKey, description: BoundedText?) -> Bool {
        let toolStartHadText = toolStarts[key]
        let pending = pendingText.remove(key)
        // Pending text exists only because a tool start with this key was read
        // this run, so it is spawn evidence even if the key has already aged
        // out of the (separately bounded) tool-start map.
        let spawnObserved = toolStartHadText != nil || pending != nil || (started[key] ?? false)
        started.set(key, spawnObserved)
        entries.update(key, default: Entry()) { entry in
            if let description { entry.agentDescription = description }
            if let pending {
                if let title = pending.title { entry.taskTitle = title }
                if let assignment = pending.assignment { entry.assignment = assignment }
            } else if toolStartHadText == true, entry.taskTitle == nil, entry.assignment == nil {
                entry.toolTextDropped = true
            }
        }
        return spawnObserved
    }

    /// Whether the spawning tool start was read during this app run.
    /// `false` also when the started-key map has evicted this key.
    func spawnObserved(for key: InvocationKey) -> Bool {
        started[key] ?? false
    }

    /// - Parameter startEverObserved: whether stored history has a start
    ///   record for this invocation (possibly read before this app run).
    func details(for key: InvocationKey, startEverObserved: Bool) -> (description: DetailText, title: DetailText, assignment: DetailText) {
        if let entry = entries[key] {
            func wrap(_ text: BoundedText?, dropped: Bool = false) -> DetailText {
                if let text { return .observed(text) }
                return dropped ? .droppedAtMemoryLimit : .notCaptured
            }
            return (
                wrap(entry.agentDescription),
                wrap(entry.taskTitle, dropped: entry.toolTextDropped),
                wrap(entry.assignment, dropped: entry.toolTextDropped)
            )
        }
        let state: DetailText
        if started.contains(key) {
            state = .droppedAtMemoryLimit
        } else if !startEverObserved {
            state = .notCaptured
        } else if started.evictions > 0 {
            state = .notRetainedOrDropped
        } else {
            state = .notRetained
        }
        return (state, state, state)
    }

    mutating func removeAll() {
        entries.removeAll()
        pendingText.removeAll()
        toolStarts.removeAll()
        started.removeAll()
        mainExcerpts.removeAll()
    }
}
