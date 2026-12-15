import Foundation

/// Result of one bounded collection pass.
public struct PassResult: Sendable {
    public let snapshot: MonitorSnapshot
    /// Backfill budget ran out; another pass should follow soon.
    public let moreWorkPending: Bool
    /// New aggregate data was committed during this pass.
    public let committedNewData: Bool
}

/// Single-writer collector: discovery → bounded incremental read → candidate
/// adapters → atomic aggregate+cursor commit → snapshot.
///
/// Not thread-safe. Confine every call to one serial queue (see
/// `CollectorService`). Source roots are opened read-only through no-follow
/// descriptor chains on every pass; nothing is ever written to them.
public final class Collector {
    private let roots: SourceRoots
    private let storeLocation: StoreLocation
    private var store: AggregateStore
    private var storeStatus: StoreStatus
    /// Status of the store as opened; restored after a transient failure.
    private var baseStoreStatus: StoreStatus
    private var settings: MonitorSettings

    private var details = TransientDetailCache()
    /// Pet activity marks (type/agentId-presence/timestamp only), memory
    /// only, merged after each slice's store commit (see `PetActivity.swift`).
    private var petActivity = PetActivityProjection()
    /// Anonymous sub-agent completion reactions and their per-agent dedup
    /// digests, memory only, applied after each slice's store commit (see
    /// `PetReactions.swift`).
    private var petReactions = PetReactionLog()
    /// Anonymous live categories for the optional expression accents,
    /// memory only, from committed live slices (see `PetLiveEvents.swift`).
    private var petLiveEvents = PetLiveEventLog()
    /// Session logs verified read to their end in this process (memory
    /// only): only a slice continuing one of these exactly is live.
    private var petLiveBoundaries = BoundedFIFOMap<CursorKey, PetLiveBoundary>(capacity: PetLiveBoundary.capacity)
    /// Optional native observer feed directory (`PetNativeFeed.swift`):
    /// read-only, never created or written here; nil for an in-memory store.
    private let nativeFeedDirectory: URL?
    /// Fresh, exactly matched native marks of the latest pass (memory only).
    private var petNative: [String: PetNativeSessionMarks] = [:]
    /// Latest heartbeat and partial usage preview of those feeds (memory
    /// only; never stored, never part of usage totals or billing).
    private var petNativeHeartbeats: [String: Date] = [:]
    private var petNativeOldestHeartbeats: [String: Date] = [:]
    private var petNativeUsage: [String: NativeUsagePreview] = [:]
    private var petNativeUsageHeartbeats: [String: Date] = [:]
    private var petNativeStatus = PetNativeFeedStatus.absent
    /// Highest (generation, seq) read per feed writer (memory only).
    private var petNativeProgress = PetNativeFeedProgress()
    /// The user's app choice to use the native observer (on by default).
    /// Off: the feed is not read at all and nothing native is used.
    private var nativeFeedEnabled = true
    private var sessionTitles: [String: WorkspaceTitle] = [:]
    private var lastTitleKey: String?
    /// Saved names from `~/.copilot-sessions`, exact eligible session keys
    /// only. Memory only.
    private var savedNames: [String: BoundedText] = [:]
    private var savedNamesStatus: SavedNamesStatus = .notChecked
    /// File state and eligible-key set of the last successful parse; an
    /// identical pair skips re-reading the file.
    private var savedNamesSignature: (stat: FileStat, eligible: Set<String>)?
    private var spanDedup = BoundedFIFOMap<String, Bool>(capacity: MonitorSettings.maxSpanDedupEntries)
    private var lastPruneAt: Date?
    private var lastNewDataAt: Date?
    private let calendar = Calendar.current
    /// Usage-record lane state as of the latest pass (memory only).
    private var usageLaneStatus = TokenLaneStatus()
    /// Hard bound on stored usage-identity receipts. When reached the lane
    /// pauses (cursor not advanced) instead of accepting possible
    /// duplicates. Internal so tests can lower it.
    var usageReceiptCapacity = AggregateStore.maxUsageReceipts
    /// Receipt count and capacity at which a slice was rolled back for
    /// exceeding the bound. While both are unchanged (no prune freed space,
    /// the bound was not raised) the lane stays paused and does not re-read
    /// and roll back the same slice every pass. Memory only.
    private var usageLanePause: (receipts: Int, capacity: Int)?
    /// While paused: per-file position (beyond the lane cursor) up to which
    /// quota snapshots were already applied. Memory only; cleared on resume.
    private var pausedQuotaScan: [String: QuotaScanPosition] = [:]
    /// Follow-up evidence older than this no longer marks a completed
    /// sub-agent as active. Internal so tests can shorten it.
    var followUpTimeout = SubagentFollowUpState.defaultTimeout
    /// Bytes re-read before the upgrade boundary of one file by the v5
    /// follow-up bootstrap (signals only; never counts or usage).
    static let followUpBootstrapWindowBytes: Int64 = 256 << 10

    private struct QuotaScanPosition {
        let identity: FileIdentity
        let offset: Int64
        let inOversizeRecord: Bool
    }

    /// Production entry point: fixed to the current user's approved roots.
    public convenience init(settings: MonitorSettings, storeLocation: StoreLocation = .applicationSupport) {
        self.init(roots: .currentUser(), settings: settings, storeLocation: storeLocation)
    }

    /// Internal seam: tests supply a disposable directory standing in for home.
    init(roots: SourceRoots, settings: MonitorSettings, storeLocation: StoreLocation) {
        self.roots = roots
        self.settings = settings
        self.storeLocation = storeLocation
        nativeFeedDirectory = PetNativeFeed.directory(for: storeLocation)
        (store, storeStatus) = Self.openStore(storeLocation)
        baseStoreStatus = storeStatus
    }

    private static func openStore(_ location: StoreLocation) -> (AggregateStore, StoreStatus) {
        do {
            let store = try AggregateStore(location: location)
            return (store, store.isPersistent ? .persistent : .inMemory)
        } catch {
            // In-memory open cannot reasonably fail; if it does, crash loudly
            // rather than silently dropping data.
            // swiftlint:disable:next force_try
            let fallback = try! AggregateStore(location: .inMemory)
            return (fallback, .inMemoryFallback("History storage unavailable; using memory only"))
        }
    }

    /// Paths handed to FSEvents purely as change signals: the approved
    /// roots and, only while it exists as a real directory, the dedicated
    /// native feed directory (never the app's data directory itself, which
    /// the store writes to).
    public func watchPaths() -> [String] {
        var paths = SourceKind.allCases.compactMap { kind -> String? in
            guard case .success = roots.open(kind) else { return nil }
            return roots.watchPath(for: kind)
        }
        if let feed = nativeFeedDirectory?.path {
            var info = stat()
            if lstat(feed, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR { paths.append(feed) }
        }
        return paths
    }

    public func update(settings: MonitorSettings) {
        self.settings = settings
    }

    /// Turns reading of the optional native observer feed on or off (the
    /// app's preference; never installs, starts or contacts anything). Off
    /// drops the current native marks at once; the next pass reports
    /// `.off`.
    public func setNativeFeedEnabled(_ enabled: Bool) {
        guard enabled != nativeFeedEnabled else { return }
        nativeFeedEnabled = enabled
        clearNativeFeed()
        petNativeProgress.removeAll()
        if !enabled { petNativeStatus.directory = .off }
    }

    /// Deletes stored aggregates and cursors plus all transient detail text.
    ///
    /// On failure nothing is deleted (the delete is one rolled-back
    /// transaction), in-memory state is left as is, and the snapshot reports
    /// `.resetFailed` so the UI never implies a successful reset.
    /// - Returns: whether the stored history was deleted.
    @discardableResult
    public func resetHistory() -> Bool {
        do {
            try store.resetAll()
        } catch {
            storeStatus = .resetFailed("Reset failed; stored history was not deleted")
            return false
        }
        storeStatus = baseStoreStatus
        details.removeAll()
        petActivity.removeAll()
        petReactions.removeAll()
        petLiveEvents.removeAll()
        petLiveBoundaries.removeAll()
        clearNativeFeed()
        petNativeProgress.removeAll()
        sessionTitles.removeAll()
        lastTitleKey = nil
        clearSavedNames(status: .notChecked)
        spanDedup.removeAll()
        lastNewDataAt = nil
        usageLaneStatus = TokenLaneStatus()
        usageLanePause = nil
        pausedQuotaScan.removeAll()
        return true
    }

    // MARK: - Pass

    public func runPass(now: Date = Date()) -> PassResult {
        let started = Date()
        // The pass budget is shared fairly: each root may use an equal share
        // of what remains, so a large backfill in one root cannot starve the
        // other. Leftover from the first root carries over to the second.
        var remainingBudget = Int64(settings.maxBytesPerPass)
        var cursors: [CursorKey: SourceCursor]
        do {
            cursors = try store.loadCursors()
        } catch {
            // Never fall back to "no cursors": that would re-read every file
            // from offset 0 and double count. Pause ingestion instead.
            sessionTitles.removeAll()
            lastTitleKey = nil
            // Names are erased here, so a `.loaded(names: N…)` status would
            // overstate coverage; other (no-names) reasons remain accurate.
            if case .loaded = savedNamesStatus {
                clearSavedNames(status: .notChecked)
            } else {
                clearSavedNames(status: savedNamesStatus)
            }
            storeStatus = .writeFailed("History read failed; ingestion paused")
            clearNativeFeed()
            let snapshot = buildSnapshot(
                now: now, coverage: [], readStates: [:], backfillInProgress: false,
                passDuration: Date().timeIntervalSince(started)
            )
            return PassResult(snapshot: snapshot, moreWorkPending: false, committedNewData: false)
        }
        var coverages: [SourceCoverage] = []
        var readStates: [String: SessionReadState] = [:]
        // Kinds whose listing was complete this pass; only these may have
        // unseen cursors pruned.
        var completelyListed = Set<SourceKind>()
        var sessionListingIncomplete = false
        var seen: [CursorKey] = []
        var committed = false
        var moreWork = false
        let windowStart = now.addingTimeInterval(-TimeInterval(settings.backfillWindowDays) * 86_400)
        // Handed to the usage-record lane after the existing lane has run.
        var laneRoot: FileDescriptor?
        var laneFiles: [DiscoveredFile] = []
        // Upgrade markers (normally empty); see `runFollowUpBootstrap`.
        let bootstraps = (try? store.followUpBootstraps()) ?? [:]
        // Approved session root identity and its listed sessions, for exact
        // native feed matching (nil: root unavailable this pass).
        var sessionRootIdentity: FileIdentity?
        var listedSessionKeys = Set<String>()

        for (index, kind) in SourceKind.allCases.enumerated() {
            let kindsLeft = Int64(SourceKind.allCases.count - index)
            let share = remainingBudget / kindsLeft
            var budget = share
            // Charge what this root actually read (may exceed the share by at
            // most one record per file; see BoundedLineReader).
            defer { remainingBudget -= share - budget }
            let root: FileDescriptor
            switch roots.open(kind) {
            case .failure(let status):
                if kind == .sessionEvents {
                    sessionTitles.removeAll()
                    lastTitleKey = nil
                    details.removeAllMainExcerpts()
                    refreshSavedNames(eligible: [])
                    // No continuity proof while the root is unavailable.
                    petLiveBoundaries.removeAll()
                    sessionRootIdentity = nil
                }
                var coverage = SourceCoverage(kind: kind, rootStatus: status)
                coverage.finalize()
                coverages.append(coverage)
                continue
            case .success(let fd):
                root = fd
            }

            let discovery = SourceDiscovery.discover(kind: kind, root: root)
            if kind == .sessionEvents {
                laneRoot = root
                laneFiles = discovery.files
                var rootInfo = stat()
                if fstat(root.raw, &rootInfo) == 0 { sessionRootIdentity = FileStat(rootInfo).identity }
                listedSessionKeys = Set(discovery.files.compactMap(\.sessionKey))
                // Independent of event offsets and ingestion budget, including
                // the unchanged/EOF fast path after an app restart.
                let eligible = discovery.files.filter {
                    $0.stat.modified >= windowStart
                        || cursors[CursorKey(kind: kind, relativePath: $0.relativePath)] != nil
                }.compactMap(\.sessionKey)
                refreshSessionTitles(keys: eligible, root: root)
                refreshSavedNames(eligible: Set(eligible))
                // Excerpt state is dropped for sessions that disappeared, but
                // only when the listing is complete (an unlisted session may
                // still exist; its excerpt could not be rebuilt this run).
                if !discovery.enumerationTruncated, !discovery.enumerationFailed {
                    details.retainMainExcerpts(for: Set(discovery.files.compactMap(\.sessionKey)))
                }
            }
            if discovery.enumerationTruncated || discovery.enumerationFailed {
                if kind == .sessionEvents { sessionListingIncomplete = true }
            } else {
                completelyListed.insert(kind)
                if kind == .sessionEvents {
                    // A log absent from a complete listing loses its live
                    // proof (memory only; cursors are untouched). Incomplete
                    // listings change nothing.
                    let listed = Set(discovery.files.map { CursorKey(kind: kind, relativePath: $0.relativePath) })
                    for stale in petLiveBoundaries.keys where !listed.contains(stale) {
                        petLiveBoundaries.remove(stale)
                    }
                }
            }
            var coverage = SourceCoverage(kind: kind, rootStatus: .available)
            coverage.filesDiscovered = discovery.files.count
            coverage.rejected = discovery.rejected
            coverage.enumerationTruncated = discovery.enumerationTruncated
            coverage.enumerationFailed = discovery.enumerationFailed
            coverage.directoriesWithoutEventsFile = discovery.directoriesWithoutEventsFile
            coverage.ignoredEntries = discovery.ignoredEntries

            // Newest first so recent sessions appear before old backfill.
            let ordered = discovery.files.sorted { $0.stat.modified > $1.stat.modified }
            for file in ordered {
                let key = CursorKey(kind: kind, relativePath: file.relativePath)
                let existing = cursors[key]
                if existing == nil && file.stat.modified < windowStart {
                    coverage.filesExcludedByWindow += 1
                    continue
                }
                seen.append(key)
                coverage.totalBytes += file.stat.size

                if kind == .sessionEvents, let marker = bootstraps[file.relativePath] {
                    budget -= runFollowUpBootstrap(
                        file: file, cursor: existing, marker: marker, root: root, budget: budget, now: now
                    )
                }
                let outcome = ingest(file: file, key: key, cursor: existing, root: root, budget: budget, now: now)
                budget -= outcome.bytesRead
                if outcome.committedData { committed = true }
                if let cursor = outcome.cursor { cursors[key] = cursor }
                if let reason = outcome.rejection {
                    coverage.rejected[reason, default: 0] += 1
                }

                let state = outcome.readState
                if let sessionKey = file.sessionKey { readStates[sessionKey] = state }
                if let cursor = outcome.cursor {
                    coverage.filesTracked += 1
                    coverage.committedBytes += cursor.offset
                    coverage.counters = coverage.counters + cursor.counters
                    coverage.generationResets += cursor.generationResets
                }
                switch state {
                case .backfilling(let remaining):
                    coverage.pendingBackfillBytes += remaining
                    moreWork = true
                case .pendingTail: coverage.filesWithPendingTail += 1
                case .skippingOversizeRecord: coverage.filesSkippingOversize += 1
                case .caughtUp, .unreadable, .sourceNotPresent, .notListedThisPass: break
                }
            }
            coverage.finalize()
            coverages.append(coverage)
        }

        try? store.markSeen(seen, at: now)
        // The usage-record lane only uses budget the existing lane left over
        // this pass, so the overall per-pass byte bound is unchanged.
        let lane = runUsageLane(
            root: laneRoot, files: laneFiles,
            listingComplete: completelyListed.contains(.sessionEvents),
            budget: max(0, remainingBudget), now: now
        )
        if lane.committed { committed = true }
        // v6 billing backfill: only bytes the lane left over, so the
        // per-pass byte bound still holds.
        let billing = runBillingBackfill(
            root: laneRoot, files: laneFiles,
            listingComplete: completelyListed.contains(.sessionEvents),
            budget: lane.budgetLeft, now: now
        )
        if billing.committed { committed = true }
        let billingMoreWork = billing.pendingFiles > 0 && billing.progressed
        // v7 lifecycle backfill last: only bytes every existing lane and the
        // billing backfill left over, so their scheduling is unchanged and
        // the per-pass byte bound still holds.
        let lifecycle = runLifecycleBackfill(
            root: laneRoot, files: laneFiles,
            listingComplete: completelyListed.contains(.sessionEvents),
            cursors: cursors, budget: billing.budgetLeft, now: now
        )
        if lifecycle.committed { committed = true }
        if committed { lastNewDataAt = now }
        pruneIfDue(now: now, cursorKinds: completelyListed)
        refreshNativeFeed(rootIdentity: sessionRootIdentity, sessionKeys: listedSessionKeys, now: now)

        let snapshot = buildSnapshot(
            now: now,
            coverage: coverages,
            readStates: readStates,
            backfillInProgress: moreWork,
            unlistedSessionState: sessionListingIncomplete ? .notListedThisPass : .sourceNotPresent,
            passDuration: Date().timeIntervalSince(started)
        )
        return PassResult(
            snapshot: snapshot,
            moreWorkPending: moreWork || lane.moreWork || billingMoreWork || lifecycle.moreWork,
            committedNewData: committed
        )
    }

    // MARK: - Usage-record lane

    /// Second incremental reader over session event logs, with its own
    /// cursors, extracting only usage records and quota snapshots (see
    /// `UsageRecordLane.swift`). Files modified within the retention window,
    /// or already tracked by a lane cursor, are read from offset 0 the first
    /// time (replay of history the existing lane has already passed), then
    /// incrementally. Newest files first.
    private func runUsageLane(
        root: FileDescriptor?, files: [DiscoveredFile], listingComplete: Bool, budget initialBudget: Int64, now: Date
    ) -> (moreWork: Bool, committed: Bool, budgetLeft: Int64) {
        var status = TokenLaneStatus()
        status.receiptCapacity = usageReceiptCapacity
        guard let root else {
            status.state = .rootUnavailable
            status.receipts = (try? store.usageReceiptCount()) ?? 0
            usageLaneStatus = status
            return (false, false, 0)
        }
        let cursors: [String: UsageLaneCursor]
        do {
            cursors = try store.loadUsageLaneCursors()
            status.receipts = try store.usageReceiptCount()
        } catch {
            status.state = .writeFailed
            usageLaneStatus = status
            return (false, false, 0)
        }
        let cutoff = now.addingTimeInterval(-TimeInterval(settings.retentionDays) * 86_400)
        var paused = status.receipts >= usageReceiptCapacity
        if let pause = usageLanePause, pause.receipts == status.receipts, pause.capacity == usageReceiptCapacity {
            paused = true
        }
        var writeFailed = false
        var budget = initialBudget
        var seen: [String] = []
        var moreWork = false
        var committed = false

        for file in files.sorted(by: { $0.stat.modified > $1.stat.modified }) {
            guard let sessionKey = file.sessionKey else { continue }
            let key = file.relativePath
            let existing = cursors[key]
            if existing == nil && file.stat.modified < cutoff { continue }
            seen.append(key)
            status.filesDiscovered += 1
            if paused {
                if let existing { status.counters = status.counters + existing.counters }
                if existing != nil { status.filesTracked += 1 }
                let offset = existing.map { $0.cursor.identity == file.stat.identity ? $0.cursor.sizeAtCommit : 0 } ?? 0
                status.pendingBytes += max(0, file.stat.size - offset)
                // Usage records wait (cursor not advanced), but quota
                // snapshots keep updating: they are "newer wins" upserts,
                // idempotent when the lane later re-reads these bytes.
                let scan = scanQuotasWhilePaused(
                    file: file, key: key, existing: existing, root: root, budget: budget, cutoff: cutoff, now: now
                )
                budget -= scan.bytesRead
                if scan.committed { committed = true }
                continue
            }
            let outcome = ingestUsageLane(
                file: file, sessionKey: sessionKey, key: key, existing: existing,
                root: root, budget: budget, cutoff: cutoff, now: now
            )
            budget -= outcome.bytesRead
            if outcome.capacityExceeded {
                paused = true
                usageLanePause = ((try? store.usageReceiptCount()) ?? status.receipts, usageReceiptCapacity)
            }
            if outcome.writeFailed { writeFailed = true }
            if outcome.committedData { committed = true }
            if let lane = outcome.lane {
                status.filesTracked += 1
                status.counters = status.counters + lane.counters
            }
            if outcome.pendingBytes > 0 {
                status.pendingBytes += outcome.pendingBytes
                if !outcome.capacityExceeded && !outcome.writeFailed { moreWork = true }
            }
        }
        try? store.markUsageLaneSeen(seen, at: now)
        status.listingIncomplete = !listingComplete
        status.receipts = (try? store.usageReceiptCount()) ?? status.receipts
        if paused {
            status.state = .pausedAtDedupeBound
            usageLanePause = (status.receipts, usageReceiptCapacity)
        } else {
            usageLanePause = nil
            pausedQuotaScan.removeAll()
            status.state = writeFailed ? .writeFailed : (status.pendingBytes > 0 ? .replaying : .caughtUp)
        }
        usageLaneStatus = status
        return (moreWork && !paused, committed, max(0, budget))
    }

    private struct LaneOutcome {
        var bytesRead: Int64 = 0
        var lane: UsageLaneCursor?
        /// Unread bytes (backfill/replay remaining), not an unterminated tail.
        var pendingBytes: Int64 = 0
        var committedData = false
        var capacityExceeded = false
        var writeFailed = false
    }

    /// Mirrors `ingest(file:…)` (fast path, replacement detection, bounded
    /// read, atomic commit) for the usage-record lane.
    private func ingestUsageLane(
        file: DiscoveredFile,
        sessionKey: String,
        key: String,
        existing: UsageLaneCursor?,
        root: FileDescriptor,
        budget: Int64,
        cutoff: Date,
        now: Date
    ) -> LaneOutcome {
        var outcome = LaneOutcome(lane: existing)
        if let existing, existing.cursor.identity == file.stat.identity,
           existing.cursor.sizeAtCommit == file.stat.size,
           existing.cursor.changeTimeNanos != 0, existing.cursor.changeTimeNanos == file.stat.changeTimeNanos {
            return outcome
        }
        if budget <= 0 {
            let offset = existing.map { $0.cursor.identity == file.stat.identity ? $0.cursor.sizeAtCommit : 0 } ?? 0
            outcome.pendingBytes = max(file.stat.size - offset, 1)
            return outcome
        }

        let fd: FileDescriptor
        let info: FileStat
        switch SourceDiscovery.openForRead(file, root: root) {
        case .failure:
            return outcome
        case .success(let opened):
            (fd, info) = opened
        }

        var lane = existing ?? UsageLaneCursor(
            cursor: Self.freshCursor(identity: info.identity, previous: nil), counters: UsageLaneCounters()
        )
        if let existing {
            let previous = existing.cursor
            var replaced = previous.identity != info.identity || info.size < previous.offset
            if !replaced, previous.headLength > 0 {
                let digest = info.size >= Int64(previous.headLength)
                    ? HeadDigest.compute(fd: fd.raw, length: previous.headLength)
                    : nil
                replaced = digest != previous.headDigest
            }
            if !replaced, previous.tailLength > 0 {
                let digest = HeadDigest.compute(
                    fd: fd.raw,
                    offset: previous.recordBoundary - Int64(previous.tailLength),
                    length: previous.tailLength
                )
                replaced = digest != previous.tailDigest
            }
            // A re-read from offset 0 is safe: identity receipts drop every
            // usage record that was already counted.
            if replaced {
                lane = UsageLaneCursor(
                    cursor: Self.freshCursor(identity: info.identity, previous: previous), counters: UsageLaneCounters()
                )
            }
        }

        var delta = UsageLaneDelta()
        var counters = UsageLaneCounters()
        var cursor = lane.cursor
        let start = cursor.offset
        let read = BoundedLineReader.read(
            fd: fd.raw,
            from: start,
            fileSize: info.size,
            inOversizeRecord: cursor.inOversizeRecord,
            maxRecordBytes: settings.maxRecordBytes,
            byteBudget: budget
        ) { line in
            guard SessionEventAdapter.mayBeUsageLaneRecord(line) else { return }
            autoreleasepool {
                switch JSONFields.parse(line) {
                case .malformed, .nonObject: counters.malformed += 1
                case .object(let object):
                    SessionEventAdapter.applyUsageLane(
                        object, sessionKey: sessionKey, retentionCutoff: cutoff, now: now,
                        delta: &delta, counters: &counters
                    )
                }
            }
        }
        counters.records = read.completeRecords + read.blankRecords + read.oversizeRecords
        counters.oversize = read.oversizeRecords
        outcome.bytesRead = read.bytesRead

        cursor.offset = read.committedOffset
        cursor.inOversizeRecord = read.inOversizeRecord
        cursor.sizeAtCommit = start + read.bytesRead
        if let boundary = read.recordBoundary { cursor.recordBoundary = boundary }
        let desiredHead = Int(min(cursor.recordBoundary, Int64(HeadDigest.maxLength)))
        if desiredHead > cursor.headLength, let digest = HeadDigest.compute(fd: fd.raw, length: desiredHead) {
            cursor.headLength = desiredHead
            cursor.headDigest = digest
        }
        let tailLength = Int(min(cursor.recordBoundary, Int64(HeadDigest.maxLength)))
        if let digest = HeadDigest.compute(fd: fd.raw, offset: cursor.recordBoundary - Int64(tailLength), length: tailLength) {
            cursor.tailLength = tailLength
            cursor.tailDigest = digest
        } else {
            cursor.tailLength = 0
            cursor.tailDigest = ""
        }
        cursor.changeTimeNanos = info.changeTimeNanos
        lane.cursor = cursor
        lane.counters = lane.counters + counters

        do {
            let (next, result) = try store.commitUsageLane(
                delta: delta, sessionKey: sessionKey, lane: lane, key: key,
                receiptCapacity: usageReceiptCapacity, at: now
            )
            outcome.lane = next
            outcome.committedData = result.accepted > 0 || result.quotasUpdated > 0
        } catch is UsageReceiptCapacityExceeded {
            outcome.capacityExceeded = true
            outcome.pendingBytes = max(info.size - start, 1)
            // Keep the slice's quota snapshots (idempotent, independent of
            // the cursor) and remember how far they were applied.
            if delta.quotas.isEmpty {
                pausedQuotaScan[key] = QuotaScanPosition(
                    identity: info.identity, offset: read.committedOffset, inOversizeRecord: read.inOversizeRecord
                )
            } else if let updated = try? store.applyQuotaSnapshots(Array(delta.quotas.values)) {
                outcome.committedData = updated > 0
                pausedQuotaScan[key] = QuotaScanPosition(
                    identity: info.identity, offset: read.committedOffset, inOversizeRecord: read.inOversizeRecord
                )
            }
            return outcome
        } catch {
            outcome.writeFailed = true
            outcome.pendingBytes = max(info.size - start, 1)
            return outcome
        }
        if !read.readFailed, cursor.sizeAtCommit < info.size {
            outcome.pendingBytes = info.size - cursor.sizeAtCommit
        }
        return outcome
    }

    /// While the lane is paused at the receipt bound: reads bytes past the
    /// lane cursor (and past what was already scanned this pause) for quota
    /// snapshots only, within the remaining budget. Usage records in those
    /// bytes are ignored here and ingested after the lane resumes.
    private func scanQuotasWhilePaused(
        file: DiscoveredFile,
        key: String,
        existing: UsageLaneCursor?,
        root: FileDescriptor,
        budget: Int64,
        cutoff: Date,
        now: Date
    ) -> (bytesRead: Int64, committed: Bool) {
        var position = QuotaScanPosition(identity: file.stat.identity, offset: 0, inOversizeRecord: false)
        if let cursor = existing?.cursor, cursor.identity == file.stat.identity, cursor.offset <= file.stat.size {
            position = QuotaScanPosition(identity: cursor.identity, offset: cursor.offset, inOversizeRecord: cursor.inOversizeRecord)
        }
        if let scanned = pausedQuotaScan[key], scanned.identity == file.stat.identity,
           scanned.offset >= position.offset, scanned.offset <= file.stat.size {
            position = scanned
        }
        guard budget > 0, file.stat.size > position.offset else { return (0, false) }
        guard case .success(let (fd, info)) = SourceDiscovery.openForRead(file, root: root),
              info.size >= position.offset else { return (0, false) }

        var delta = UsageLaneDelta()
        var counters = UsageLaneCounters()
        let read = BoundedLineReader.read(
            fd: fd.raw,
            from: position.offset,
            fileSize: info.size,
            inOversizeRecord: position.inOversizeRecord,
            maxRecordBytes: settings.maxRecordBytes,
            byteBudget: budget
        ) { line in
            guard SessionEventAdapter.mayBeUsageLaneRecord(line) else { return }
            autoreleasepool {
                guard case .object(let object) = JSONFields.parse(line),
                      object["type"] as? String == SessionEventAdapter.UsageLaneEventType.modelCallSuccess else { return }
                SessionEventAdapter.applyUsageLane(
                    object, sessionKey: file.sessionKey ?? "", retentionCutoff: cutoff, now: now,
                    delta: &delta, counters: &counters
                )
            }
        }
        var committed = false
        if !delta.quotas.isEmpty {
            guard let updated = try? store.applyQuotaSnapshots(Array(delta.quotas.values)) else {
                return (read.bytesRead, false)
            }
            committed = updated > 0
        }
        pausedQuotaScan[key] = QuotaScanPosition(
            identity: info.identity, offset: read.committedOffset, inOversizeRecord: read.inOversizeRecord
        )
        return (read.bytesRead, committed)
    }

    // MARK: - Billing backfill (v6 upgrade)

    /// Upper bound on backfill rounds per pass (each round gives every
    /// ready marker one slice); the byte budget normally ends a pass first.
    static let maxBillingRoundsPerPass = 32

    /// Re-reads session logs that the usage lane had already passed before
    /// the v6 upgrade, **only** to resolve the Copilot billing of receipts
    /// counted back then (`usage_receipts.billing IS NULL`). Never inserts
    /// receipts and never adds calls, tokens, tools or quotas, so the
    /// receipt bound and its pause do not apply (it also runs while the
    /// lane is paused).
    ///
    /// Each marker sweeps `[0, boundary)` of its log in bounded slices using
    /// only the bytes the lanes left over this pass; each slice commits its
    /// resolutions with the marker's progress in one transaction
    /// (`AggregateStore.commitBillingSlice`, which also defines how a
    /// receipt duplicated in several logs is attributed to the session that
    /// counted it). A sweep that leaves ambiguous candidates stalls until a
    /// bucket it deferred is resolved by another log, then sweeps again; the
    /// marker is deleted only when a sweep ends with nothing deferred.
    /// Passes run rounds over the ready markers (newest logs first) until
    /// the budget is spent or nothing can progress. When every ready marker
    /// is stalled, the listing is complete and no other log could still
    /// resolve something, one marker's next sweep gets the deadlock
    /// fallback.
    ///
    /// Markers are dropped without reading when the log is gone from a
    /// complete listing, has no lane cursor, was last modified before the
    /// retention cutoff (nothing in it is retained), or was rewritten to an
    /// empty file. A log replaced or rewritten since (newer lane generation)
    /// is re-armed to sweep its new content, so duplicates the lane re-read
    /// are resolved here too. A log the lane has not re-validated yet (other
    /// identity, shorter than the boundary) waits; it blocks the fallback
    /// and counts as pending only while the lane is not paused at the
    /// receipt bound (a paused lane does not re-validate files).
    ///
    /// Status ("Updating billing…"): listed markers that can still progress
    /// (ready and not stalled, or awaiting a running lane), plus stalled
    /// ones only while some marker can progress; markers that are all
    /// stalled with the fallback blocked are not reported as updating.
    private func runBillingBackfill(
        root: FileDescriptor?, files: [DiscoveredFile], listingComplete: Bool, budget initialBudget: Int64, now: Date
    ) -> BillingBackfillProgress {
        var progress = BillingBackfillProgress()
        progress.budgetLeft = max(0, initialBudget)
        defer {
            usageLaneStatus.billingBackfillFiles = progress.pendingFiles
            usageLaneStatus.billingBackfillPendingBytes = progress.pendingBytes
        }
        let listed = Dictionary(files.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        guard let root, let initial = try? store.billingBackfills(), !initial.isEmpty,
              let laneCursors = try? store.loadUsageLaneCursors() else { return progress }
        let cutoff = now.addingTimeInterval(-TimeInterval(settings.retentionDays) * 86_400)
        let lanePaused = usageLaneStatus.state == .pausedAtDedupeBound
        func drop(_ path: String) {
            if (try? store.dropBillingBackfill(relativePath: path)) != nil { progress.progressed = true }
        }

        var ready: [(path: String, file: DiscoveredFile, sessionKey: String)] = []
        var laneBehind: [String] = []
        var unlistedWaiting = false
        for (path, marker) in initial {
            guard let file = listed[path], let sessionKey = file.sessionKey else {
                if listingComplete { drop(path) } else { unlistedWaiting = true }
                continue
            }
            guard let lane = laneCursors[path], file.stat.modified >= cutoff else {
                drop(path)
                continue
            }
            guard lane.cursor.identity == file.stat.identity else {
                laneBehind.append(path)
                continue
            }
            if lane.cursor.generation != marker.generation {
                // Rewritten to nothing: no record left to resolve from.
                guard file.stat.size > 0 else {
                    drop(path)
                    continue
                }
                guard (try? store.rearmBillingBackfill(
                    relativePath: path, boundary: file.stat.size, generation: lane.cursor.generation
                )) != nil else {
                    laneBehind.append(path)
                    continue
                }
                progress.progressed = true
            } else if marker.boundary > file.stat.size {
                laneBehind.append(path)
                continue
            }
            ready.append((path, file, sessionKey))
        }
        ready.sort { $0.file.stat.modified > $1.file.stat.modified }
        let fallbackBlocked = unlistedWaiting || (!laneBehind.isEmpty && !lanePaused)

        var budget = initialBudget
        for _ in 0..<Self.maxBillingRoundsPerPass where budget > 0 {
            guard let markers = try? store.billingBackfills() else { break }
            var worked = false
            var remaining = 0
            var stalled = 0
            for entry in ready {
                guard let marker = markers[entry.path] else { continue }
                remaining += 1
                if billingMarkerStalled(entry.path, marker) {
                    stalled += 1
                    continue
                }
                guard budget > 0 else { break }
                let slice = billingSlice(
                    file: entry.file, path: entry.path, sessionKey: entry.sessionKey, marker: marker,
                    root: root, budget: budget, cutoff: cutoff, now: now
                )
                budget -= slice.bytesRead
                if slice.committed {
                    worked = true
                    progress.progressed = true
                }
                if slice.claimed > 0 { progress.committed = true }
            }
            if worked { continue }
            if remaining > 0, stalled == remaining, listingComplete, !fallbackBlocked,
               let first = ready.first(where: { markers[$0.path] != nil }),
               (try? store.armBillingFallback(relativePath: first.path)) != nil {
                progress.progressed = true
                continue
            }
            break
        }
        progress.budgetLeft = max(0, budget)

        guard let remaining = try? store.billingBackfills() else { return progress }
        var active = 0
        var activeBytes: Int64 = 0
        var waitingOnOthers = 0
        var waitingBytes: Int64 = 0
        for entry in ready {
            guard let marker = remaining[entry.path] else { continue }
            let bytes = max(0, marker.boundary - marker.progress)
            if billingMarkerStalled(entry.path, marker) {
                waitingOnOthers += 1
                waitingBytes += bytes
            } else {
                active += 1
                activeBytes += bytes
            }
        }
        if !lanePaused {
            for path in laneBehind {
                guard let marker = remaining[path] else { continue }
                active += 1
                activeBytes += max(0, marker.boundary - marker.progress)
            }
        }
        if active > 0 {
            progress.pendingFiles = active + waitingOnOthers
            progress.pendingBytes = activeBytes + waitingBytes
        }
        return progress
    }

    /// Stalled and not yet woken by a resolution in a bucket it deferred.
    private func billingMarkerStalled(_ path: String, _ marker: BillingBackfillMarker) -> Bool {
        guard let stall = marker.stallEpoch else { return false }
        return !((try? store.billingMarkerWoken(relativePath: path, stallEpoch: stall)) ?? false)
    }

    /// Reads one bounded slice of a marker's current sweep and commits it.
    private func billingSlice(
        file: DiscoveredFile, path: String, sessionKey: String, marker: BillingBackfillMarker,
        root: FileDescriptor, budget: Int64, cutoff: Date, now: Date
    ) -> (bytesRead: Int64, committed: Bool, claimed: Int) {
        guard case .success(let (fd, info)) = SourceDiscovery.openForRead(file, root: root),
              info.identity == file.stat.identity, info.size >= marker.boundary else { return (0, false, 0) }
        var delta = UsageLaneDelta()
        var counters = UsageLaneCounters()
        let read = BoundedLineReader.read(
            fd: fd.raw,
            from: marker.progress,
            fileSize: marker.boundary,
            inOversizeRecord: marker.inOversizeRecord,
            maxRecordBytes: settings.maxRecordBytes,
            byteBudget: budget
        ) { line in
            guard SessionEventAdapter.mayBeUsageLaneRecord(line) else { return }
            autoreleasepool {
                guard case .object(let object) = JSONFields.parse(line),
                      object["type"] as? String == SessionEventAdapter.UsageLaneEventType.usageRecord else { return }
                SessionEventAdapter.applyUsageLane(
                    object, sessionKey: sessionKey, retentionCutoff: cutoff, now: now,
                    delta: &delta, counters: &counters
                )
            }
        }
        guard !read.readFailed else { return (read.bytesRead, false, 0) }
        let endOfSweep = read.reachedEndOfFile || read.committedOffset >= marker.boundary
        guard endOfSweep || read.committedOffset > marker.progress || read.inOversizeRecord != marker.inOversizeRecord,
              let result = try? store.commitBillingSlice(
                  facts: delta.facts, sessionKey: sessionKey, relativePath: path,
                  progress: read.committedOffset, inOversizeRecord: read.inOversizeRecord, endOfSweep: endOfSweep
              ) else { return (read.bytesRead, false, 0) }
        return (read.bytesRead, true, result.claimed)
    }

    // MARK: - Tokens tab query

    /// Builds the Tokens-tab view for `period` from usage-record aggregates
    /// only. Must be called on the collector's serial queue (see
    /// `CollectorService.requestTokenUsage`). Titles are memory-only.
    /// `pricing` prices only calls without a Copilot billed amount; stored
    /// aggregates are read, never changed or replayed.
    public func tokenUsage(
        period: TokenPeriod, now: Date = Date(), calendar: Calendar = .autoupdatingCurrent,
        pricing: ModelPricingSnapshot = .bundled
    ) -> TokenUsageSnapshot {
        let builder = TokenUsageBuilder(calendar: calendar, now: now, period: period, pricing: pricing)
        let earliest = (try? store.earliestRecordQuarter()) ?? nil
        let rows = (try? store.recordUsage(sinceQuarter: builder.rowsSinceQuarter)) ?? []
        let tools = (try? store.recordTools(sinceQuarter: builder.toolsSinceQuarter)) ?? []
        let quotas = (try? store.latestQuotas()) ?? []
        return builder.build(
            rows: rows,
            tools: tools,
            quotas: quotas,
            earliestQuarter: earliest,
            hasAnyData: earliest != nil,
            lane: usageLaneStatus,
            retentionDays: settings.retentionDays,
            title: tokenSessionTitle
        )
    }

    /// Builds the shared accounting frame (Agents Today/history/per-session
    /// Today, header and Tokens-tab projections) from **one** read of
    /// usage-record rows covering the union of the requested windows (all
    /// retained rows only when Total is requested). Must be called on the
    /// collector's serial queue (see `CollectorService.requestAccountingFrame`).
    ///
    /// - Returns: `nil` when stored aggregates could not be read (shown as
    ///   unavailable, never as an empty successful result).
    public func accountingFrame(
        periods: Set<TokenPeriod>, selected: TokenPeriod?, now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent, pricing: ModelPricingSnapshot = .bundled
    ) -> AccountingFrame? {
        let wanted = periods.union(selected.map { [$0] } ?? [])
        let window = TokenUsageBuilder.frameWindow(periods: wanted, calendar: calendar, now: now)
        do {
            let earliest = try store.earliestRecordQuarter()
            let rows = try store.recordUsage(sinceQuarter: window.rowsSinceQuarter)
            let tools = try store.recordTools(sinceQuarter: window.toolsSinceQuarter)
            let quotas = try store.latestQuotas()
            return TokenUsageBuilder.accountingFrame(
                periods: wanted, selected: selected, calendar: calendar, now: now, pricing: pricing,
                rows: rows, tools: tools, quotas: quotas, earliestQuarter: earliest, hasAnyData: earliest != nil,
                lane: usageLaneStatus, retentionDays: settings.retentionDays, title: tokenSessionTitle
            )
        } catch {
            return nil
        }
    }

    /// Memory-only display title for a usage-record session row.
    private func tokenSessionTitle(_ key: String) -> (text: String, source: SessionTitleSource)? {
        if let metadata = metadataTitle(for: key) { return (metadata.title.text, metadata.source) }
        if case .observed(let excerpt) = details.mainExcerpt(for: key, recordsRead: 1) {
            return (excerpt.text, .firstMessage)
        }
        return nil
    }

    // MARK: - One file

    private func refreshSessionTitles(keys: [String], root: FileDescriptor) {
        let eligible = Set(keys)
        // Also discard entries missed by an incomplete listing: prefer an ID
        // fallback to retaining an unverified name indefinitely.
        sessionTitles = sessionTitles.filter { eligible.contains($0.key) }
        let ordered = eligible.sorted()
        guard !ordered.isEmpty else {
            lastTitleKey = nil
            return
        }
        let start = lastTitleKey.flatMap { previous in ordered.firstIndex { $0 > previous } } ?? 0
        for offset in 0..<min(ordered.count, SessionTitleReader.maxFilesPerPass) {
            let key = ordered[(start + offset) % ordered.count]
            // Assigning nil removes a previously observed name on deletion,
            // unreadability, unsupported YAML or an empty name.
            sessionTitles[key] = SessionTitleReader.read(sessionKey: key, root: root)
            lastTitleKey = key
        }
    }

    /// Re-reads `~/.copilot-sessions` at scan cadence when its file state or
    /// the eligible key set changed. Deletion, refusal, oversize and any
    /// failed read replace the map with an empty one (no stale names).
    private func refreshSavedNames(eligible: Set<String>) {
        switch roots.openSavedSessionNames() {
        case .failure(let status):
            clearSavedNames(status: status)
        case .success(let (file, info)):
            if let signature = savedNamesSignature, signature.stat == info, signature.eligible == eligible {
                return
            }
            let result = SavedSessionNamesReader.read(file: file, stat: info, wanted: eligible)
            savedNames = result.names
            savedNamesStatus = result.status
            if case .loaded = result.status {
                savedNamesSignature = (info, eligible)
            } else {
                savedNamesSignature = nil
            }
        }
    }

    private func clearSavedNames(status: SavedNamesStatus) {
        savedNames.removeAll()
        savedNamesSignature = nil
        savedNamesStatus = status
    }

    /// Display title by precedence: saved name, then workspace `name`, then
    /// workspace `summary`. The first-message excerpt fallback is applied by
    /// `SessionSnapshot.resolvedTitle`.
    private func metadataTitle(for key: String) -> (title: BoundedText, source: SessionTitleSource)? {
        if let saved = savedNames[key] { return (saved, .savedName) }
        if let workspace = sessionTitles[key] { return (workspace.title, workspace.source) }
        return nil
    }

    private struct FileOutcome {
        var bytesRead: Int64 = 0
        var cursor: SourceCursor?
        var readState: SessionReadState = .caughtUp
        var rejection: SourceRejection?
        var committedData = false
    }

    private func ingest(
        file: DiscoveredFile,
        key: CursorKey,
        cursor existing: SourceCursor?,
        root: FileDescriptor,
        budget: Int64,
        now: Date
    ) -> FileOutcome {
        var outcome = FileOutcome(cursor: existing)

        // Fast path: same identity, size, and inode status-change time as last
        // examined — nothing to do, no open, no read. Any content write
        // updates the change time, so a same-size in-place rewrite takes the
        // slow path and is checked against the head/tail digests below.
        if let existing, existing.identity == file.stat.identity, existing.sizeAtCommit == file.stat.size,
           existing.changeTimeNanos != 0, existing.changeTimeNanos == file.stat.changeTimeNanos {
            outcome.readState = Self.readState(for: existing, size: file.stat.size)
            // Unchanged since a commit that examined every byte: appends
            // after this point are new (e.g. the first pass after launch).
            if file.kind == .sessionEvents, !existing.inOversizeRecord, !petLiveBoundaries.contains(key) {
                petLiveBoundaries.set(key, PetLiveBoundary(
                    identity: existing.identity, generation: existing.generation, offset: existing.offset,
                    historicalEnd: existing.sizeAtCommit
                ))
            }
            return outcome
        }
        if budget <= 0 {
            let offset = existing.map { $0.identity == file.stat.identity ? $0.offset : 0 } ?? 0
            outcome.readState = .backfilling(remainingBytes: max(file.stat.size - offset, 1))
            return outcome
        }

        let fd: FileDescriptor
        let info: FileStat
        switch SourceDiscovery.openForRead(file, root: root) {
        case .failure(let reason):
            outcome.rejection = reason
            outcome.readState = .unreadable(reason)
            return outcome
        case .success(let opened):
            (fd, info) = opened
        }

        var cursor = existing ?? Self.freshCursor(identity: info.identity, previous: nil)
        if let existing {
            var replaced = existing.identity != info.identity || info.size < existing.offset
            if !replaced, existing.headLength > 0 {
                let digest = info.size >= Int64(existing.headLength)
                    ? HeadDigest.compute(fd: fd.raw, length: existing.headLength)
                    : nil
                replaced = digest != existing.headDigest
            }
            // Already-parsed bytes just before the last record boundary must
            // be unchanged too. Together with the head digest this detects
            // in-place rewrites at either end; a change confined to the middle
            // of a file larger than both windows is not detectable this way.
            // Unterminated trailing bytes are never fingerprinted, so a
            // writer completing or replacing a partial record cannot cause a
            // spurious reset (and re-read double counting).
            if !replaced, existing.tailLength > 0 {
                let digest = HeadDigest.compute(
                    fd: fd.raw,
                    offset: existing.recordBoundary - Int64(existing.tailLength),
                    length: existing.tailLength
                )
                replaced = digest != existing.tailDigest
            }
            if replaced { cursor = Self.freshCursor(identity: info.identity, previous: existing) }
        }

        // Reading from the start of the log (first read, or a new generation)
        // is the only point at which the first user message is known.
        if cursor.offset == 0, file.kind == .sessionEvents, let sessionKey = file.sessionKey {
            details.beginMainExcerptFromLogStart(sessionKey: sessionKey)
        }

        var delta = IngestDelta()
        var counters = SourceCounters()
        // Pet activity for this slice; applied only if the commit succeeds.
        var activity = PetActivityObserver()
        var reactionSignals = PetReactionObserver()
        var liveActivity = PetLiveActivityObserver()
        let sessionKey = file.sessionKey
        if file.kind == .sessionEvents, let sessionKey {
            // Follow-up signals fold onto the stored state in event order.
            // Without it the slice is not read (a fresh state would lose
            // stored evidence/closes); the cursor stays and it is retried.
            guard let stored = try? store.followUps(sessionKey: sessionKey) else {
                storeStatus = .writeFailed("History read failed; retrying")
                outcome.readState = .unreadable(.readFailed)
                return outcome
            }
            delta.followUps = stored
        }
        let start = cursor.offset
        // Live only when continuing, from exactly its offset, a read of the
        // same identity and generation verified caught up in this process.
        let candidateBoundary = file.kind == .sessionEvents && start > 0 && !cursor.inOversizeRecord
            ? petLiveBoundaries[key] : nil
        let liveBoundary = candidateBoundary.flatMap {
            $0.identity == cursor.identity && $0.generation == cursor.generation && $0.offset == start ? $0 : nil
        }
        let liveSlice = liveBoundary != nil
        // The first line of a live slice starting inside an already-present
        // tail is history (a blank first line makes the next record history
        // too: conservative). Counted for every line, before parsing.
        var historicalLines = liveBoundary?.firstRecordIsHistorical == true ? 1 : 0
        // OTel span de-duplication is staged and only adopted after the
        // commit succeeds, so a rolled-back slice can be retried without its
        // spans being mistaken for duplicates.
        var stagedDedup = spanDedup
        // Lifecycle only: a skipped oversize record that may have been a main
        // shutdown blocks reopening (see `oversizeMayBeMainShutdown`).
        var oversizeMayBeShutdown = false
        let read = BoundedLineReader.read(
            fd: fd.raw,
            from: start,
            fileSize: info.size,
            inOversizeRecord: cursor.inOversizeRecord,
            maxRecordBytes: settings.maxRecordBytes,
            byteBudget: budget,
            onOversizeRecord: { prefix in
                if historicalLines > 0 { historicalLines -= 1 }
                if file.kind == .sessionEvents, SessionEventAdapter.oversizeMayBeMainShutdown(prefix) {
                    oversizeMayBeShutdown = true
                }
            }
        ) { line in
            let historicalLine = historicalLines > 0
            if historicalLine { historicalLines -= 1 }
            autoreleasepool {
                switch JSONFields.parse(line) {
                case .malformed: counters.malformed += 1
                case .nonObject: counters.nonObject += 1
                case .object(let object):
                    switch file.kind {
                    case .sessionEvents:
                        if let sessionKey {
                            SessionEventAdapter.apply(
                                object, sessionKey: sessionKey, delta: &delta, details: &details,
                                counters: &counters, now: now
                            )
                            activity.observe(object, now: now, sessionKey: sessionKey)
                            reactionSignals.observe(
                                object, sessionKey: sessionKey, now: now, historical: historicalLine
                            )
                            if liveSlice, !historicalLine { liveActivity.observe(object, now: now) }
                        }
                    case .otel:
                        OTelSpanAdapter.apply(object, delta: &delta, dedup: &stagedDedup, counters: &counters)
                    }
                }
            }
        }
        counters.records = read.completeRecords + read.blankRecords + read.oversizeRecords
        counters.blank = read.blankRecords
        counters.oversize = read.oversizeRecords
        outcome.bytesRead = read.bytesRead
        if oversizeMayBeShutdown, let sessionKey {
            var uncertain = MainLifecycleEvidence()
            uncertain.observeUncertainShutdown()
            delta.addLifecycle(uncertain, sessionKey: sessionKey)
        }

        cursor.offset = read.committedOffset
        cursor.inOversizeRecord = read.inOversizeRecord
        // Position examined up to (includes an unparsed tail). The fast path
        // compares the next size against this, so an unchanged file with a
        // pending tail is not re-read every pass.
        cursor.sizeAtCommit = start + read.bytesRead
        cursor.counters = cursor.counters + counters
        if let boundary = read.recordBoundary { cursor.recordBoundary = boundary }
        let desiredHead = Int(min(cursor.recordBoundary, Int64(HeadDigest.maxLength)))
        if desiredHead > cursor.headLength, let digest = HeadDigest.compute(fd: fd.raw, length: desiredHead) {
            cursor.headLength = desiredHead
            cursor.headDigest = digest
        }
        let tailLength = Int(min(cursor.recordBoundary, Int64(HeadDigest.maxLength)))
        if let digest = HeadDigest.compute(fd: fd.raw, offset: cursor.recordBoundary - Int64(tailLength), length: tailLength) {
            cursor.tailLength = tailLength
            cursor.tailDigest = digest
        } else {
            cursor.tailLength = 0
            cursor.tailDigest = ""
        }
        cursor.changeTimeNanos = info.changeTimeNanos

        do {
            // A slice from offset 0 of this generation lifecycle-checks the
            // whole log as it is read (no pre-v7 gap for this generation).
            let fromStart = start == 0 && file.kind == .sessionEvents ? sessionKey : nil
            try store.commit(
                delta: delta, cursor: cursor, key: key, at: now, lifecycleReadFromStartSessionKey: fromStart
            )
            spanDedup = stagedDedup
            if file.kind == .sessionEvents, let sessionKey {
                petActivity.commit(activity, sessionKey: sessionKey, now: now)
                let followUps = delta.followUps
                // The exact number created, not a count from the capped
                // display history (a burst of completions is never lost here).
                let newCompletions = petReactions.apply(reactionSignals, live: liveSlice, now: now) { agent in
                    guard let state = followUps[FollowUpKey(sessionKey: sessionKey, agentDigest: agent)] else { return false }
                    return state.callDigest != nil && !state.linkConflict
                }
                if liveSlice {
                    petLiveEvents.apply(liveActivity, sessionKey: sessionKey, now: now)
                } else {
                    petLiveEvents.noteObservedWork(
                        sessionKey: sessionKey, work: activity.marks.rootWork,
                        childWork: activity.marks.childWork, now: now
                    )
                }
                petLiveEvents.appendCompletions(newCompletions, now: now)
                // An overflowed live slice keeps its fail-closed handling
                // (nothing reacts, dedup unchanged) but is reported, with
                // no invented count (only live slices could have reacted).
                if liveSlice, reactionSignals.overflowed {
                    petLiveEvents.noteOverflow(.completionsUnchecked, now: now)
                }
                if liveSlice, liveActivity.overflowed {
                    petLiveEvents.noteOverflow(.startsUnchecked, now: now)
                }
                if !read.readFailed, !cursor.inOversizeRecord, cursor.sizeAtCommit >= info.size {
                    // A live slice keeps the earlier historical end (its own
                    // bytes are new); any other slice makes everything it
                    // examined history, including an unterminated tail.
                    let historicalEnd = liveBoundary.map { min($0.historicalEnd, cursor.sizeAtCommit) }
                        ?? cursor.sizeAtCommit
                    petLiveBoundaries.set(key, PetLiveBoundary(
                        identity: cursor.identity, generation: cursor.generation, offset: cursor.offset,
                        historicalEnd: historicalEnd
                    ))
                } else {
                    petLiveBoundaries.remove(key)
                }
            }
            outcome.cursor = cursor
            outcome.committedData = !delta.isEmpty
            if case .writeFailed = storeStatus {
                storeStatus = baseStoreStatus
            }
        } catch {
            // Nothing committed: the previous cursor stays authoritative and
            // the same bytes are re-read next pass.
            storeStatus = .writeFailed("History write failed; retrying")
            outcome.readState = .unreadable(.readFailed)
            return outcome
        }
        if read.readFailed {
            outcome.rejection = .readFailed
            outcome.readState = .unreadable(.readFailed)
        } else {
            outcome.readState = Self.readState(for: cursor, size: info.size)
        }
        return outcome
    }

    /// v5 upgrade bootstrap for one session log (marker created by the
    /// migration): re-reads at most `followUpBootstrapWindowBytes` before the
    /// offset the cursor had at upgrade, applying **follow-up signals only**
    /// (agent links, resume/activity evidence, closes) in file order, then
    /// deletes the marker in the same transaction. Lifecycle counts, usage,
    /// counters and detail text are never replayed. The marker is dropped
    /// without reading when nothing in it could still be active (file not
    /// modified within `followUpTimeout`) or when the file was replaced since
    /// (it is then re-read from offset 0 anyway). Retried on later passes if
    /// the budget is exhausted or the read/commit fails.
    /// - Returns: bytes read (charged to the pass budget).
    private func runFollowUpBootstrap(
        file: DiscoveredFile,
        cursor: SourceCursor?,
        marker: (boundary: Int64, generation: Int),
        root: FileDescriptor,
        budget: Int64,
        now: Date
    ) -> Int64 {
        guard budget > 0, let sessionKey = file.sessionKey else { return 0 }
        let recent = file.stat.modified >= now.addingTimeInterval(-followUpTimeout)
        guard recent, let cursor, cursor.generation == marker.generation, cursor.identity == file.stat.identity,
              marker.boundary > 0, marker.boundary <= file.stat.size else {
            try? store.commitFollowUpBootstrap(delta: IngestDelta(), relativePath: file.relativePath, at: now)
            return 0
        }
        guard case .success(let (fd, info)) = SourceDiscovery.openForRead(file, root: root),
              info.identity == cursor.identity, info.size >= marker.boundary,
              let stored = try? store.followUps(sessionKey: sessionKey) else { return 0 }
        var delta = IngestDelta()
        delta.followUps = stored
        let start = max(0, marker.boundary - Self.followUpBootstrapWindowBytes)
        // Starting mid-file: skip the (possibly partial) first record.
        let read = BoundedLineReader.read(
            fd: fd.raw,
            from: start,
            fileSize: marker.boundary,
            inOversizeRecord: start > 0,
            maxRecordBytes: settings.maxRecordBytes,
            byteBudget: marker.boundary - start
        ) { line in
            guard SessionEventAdapter.mayCarryFollowUpSignal(line) else { return }
            autoreleasepool {
                guard case .object(let object) = JSONFields.parse(line) else { return }
                SessionEventAdapter.applyFollowUpOnly(object, sessionKey: sessionKey, now: now, delta: &delta)
            }
        }
        guard !read.readFailed else { return read.bytesRead }
        try? store.commitFollowUpBootstrap(delta: delta, relativePath: file.relativePath, at: now)
        return read.bytesRead
    }

    // MARK: - Lifecycle backfill (v7 upgrade)

    /// Reconstructs main-session lifecycle evidence (root start/resume/
    /// shutdown timestamps and flags only) for the bytes the existing lane
    /// had already read before the v7 upgrade: each checkpoint sweeps the
    /// **full prefix** `[0, boundary)` of its log from offset 0 (never a
    /// fixed tail window) in bounded slices, using only bytes the existing
    /// lane, the usage-record lane and the billing backfill left over this
    /// pass (it runs last, so their scheduling is unchanged). Each slice commits its evidence with the
    /// checkpoint progress in one transaction, so a restart resumes where
    /// the last slice committed; evidence merges are idempotent, so a
    /// replayed slice is harmless. Record counts, usage, counters, cursors
    /// and detail text are never touched.
    ///
    /// A checkpoint is completed (session marked complete) only when its
    /// sweep reaches the boundary, or when the existing lane already
    /// re-read the log from offset 0 in a newer generation. It is abandoned
    /// (session stays incomplete, existing evidence kept) when the log is
    /// gone from a complete listing, has no cursor any more, or was
    /// replaced, truncated or rewritten within the prefix (identity, size,
    /// head or tail digest at upgrade); a later read from offset 0 by the
    /// existing lane completes such a session. Pending, unreadable or
    /// failed checkpoints never complete. More work is reported only when a
    /// slice progressed or the budget ran out with ready checkpoints, so a
    /// stuck checkpoint never causes an immediate re-run loop. The pass
    /// reports new data only when a slice added lifecycle evidence;
    /// progress, completion and abandonment are bookkeeping.
    private func runLifecycleBackfill(
        root: FileDescriptor?, files: [DiscoveredFile], listingComplete: Bool,
        cursors: [CursorKey: SourceCursor], budget initialBudget: Int64, now: Date
    ) -> (bytesRead: Int64, committed: Bool, moreWork: Bool) {
        guard let root, let markers = try? store.lifecycleBackfills(), !markers.isEmpty else { return (0, false, false) }
        let listed = Dictionary(files.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        // `committed` = lifecycle evidence was added (new data for the
        // snapshot). Progress, completion and abandonment are bookkeeping,
        // like billing progress and follow-up bootstrap marker drops.
        var committed = false
        func abandon(_ marker: LifecycleBackfillMarker) {
            try? store.abandonLifecycleBackfill(relativePath: marker.relativePath, at: now)
        }

        var ready: [(marker: LifecycleBackfillMarker, file: DiscoveredFile)] = []
        for marker in markers.values {
            guard let file = listed[marker.relativePath] else {
                // An incomplete listing may simply have missed the log.
                if listingComplete { abandon(marker) }
                continue
            }
            guard let cursor = cursors[CursorKey(kind: .sessionEvents, relativePath: marker.relativePath)] else {
                abandon(marker)
                continue
            }
            if cursor.generation != marker.generation {
                // Normally already done by the from-start commit itself.
                try? store.completeLifecycleBackfillSuperseded(marker: marker, at: now)
                continue
            }
            guard file.stat.identity == marker.identity, file.stat.size >= marker.boundary else {
                abandon(marker)
                continue
            }
            ready.append((marker, file))
        }
        ready.sort { lhs, rhs in
            lhs.file.stat.modified != rhs.file.stat.modified
                ? lhs.file.stat.modified > rhs.file.stat.modified
                : lhs.marker.relativePath < rhs.marker.relativePath
        }

        var budget = initialBudget
        var bytesRead: Int64 = 0
        var moreWork = false
        for entry in ready {
            guard budget > 0 else {
                moreWork = true
                break
            }
            let slice = lifecycleSlice(marker: entry.marker, file: entry.file, root: root, budget: budget, now: now)
            budget -= slice.bytesRead
            bytesRead += slice.bytesRead
            if slice.addedEvidence { committed = true }
            if slice.progressed && slice.pending { moreWork = true }
        }
        return (bytesRead, committed, moreWork)
    }

    /// One bounded slice of a lifecycle checkpoint. `progressed` = a slice
    /// committed; `addedEvidence` = it carried lifecycle evidence; `pending`
    /// = the checkpoint still exists afterwards.
    private func lifecycleSlice(
        marker: LifecycleBackfillMarker, file: DiscoveredFile, root: FileDescriptor, budget: Int64, now: Date
    ) -> (bytesRead: Int64, progressed: Bool, addedEvidence: Bool, pending: Bool) {
        guard case .success(let (fd, info)) = SourceDiscovery.openForRead(file, root: root) else {
            return (0, false, false, true)
        }
        guard info.identity == marker.identity, info.size >= marker.boundary,
              lifecycleSourceUnchanged(fd: fd.raw, marker: marker) else {
            let abandoned = (try? store.abandonLifecycleBackfill(relativePath: marker.relativePath, at: now)) != nil
            return (0, false, false, !abandoned)
        }
        var evidence = MainLifecycleEvidence()
        var oversizeMayBeShutdown = false
        let read = BoundedLineReader.read(
            fd: fd.raw,
            from: marker.progress,
            fileSize: marker.boundary,
            inOversizeRecord: marker.inOversizeRecord,
            maxRecordBytes: settings.maxRecordBytes,
            byteBudget: budget,
            onOversizeRecord: { prefix in
                if SessionEventAdapter.oversizeMayBeMainShutdown(prefix) { oversizeMayBeShutdown = true }
            }
        ) { line in
            guard SessionEventAdapter.mayCarryMainLifecycle(line) else { return }
            autoreleasepool {
                guard case .object(let object) = JSONFields.parse(line) else { return }
                SessionEventAdapter.observeMainLifecycle(object, now: now, evidence: &evidence)
            }
        }
        guard !read.readFailed else { return (read.bytesRead, false, false, true) }
        let finished = read.reachedEndOfFile || read.committedOffset >= marker.boundary
        // A record cut by the boundary (only possible when the upgrade
        // cursor stopped inside a record) was never inspected.
        if finished, read.pendingTailBytes > 0 { oversizeMayBeShutdown = true }
        if oversizeMayBeShutdown { evidence.observeUncertainShutdown() }
        guard finished || read.committedOffset > marker.progress || read.inOversizeRecord != marker.inOversizeRecord else {
            return (read.bytesRead, false, false, true)
        }
        do {
            try store.commitLifecycleBackfill(
                evidence: evidence, marker: marker, progress: read.committedOffset,
                inOversizeRecord: read.inOversizeRecord, finished: finished, at: now
            )
        } catch {
            return (read.bytesRead, false, false, true)
        }
        return (read.bytesRead, true, !evidence.isEmpty, !finished)
    }

    /// Head and tail digests the cursor had at upgrade still match, so the
    /// prefix is the content the existing lane read.
    private func lifecycleSourceUnchanged(fd: Int32, marker: LifecycleBackfillMarker) -> Bool {
        if marker.headLength > 0, HeadDigest.compute(fd: fd, length: marker.headLength) != marker.headDigest {
            return false
        }
        if marker.tailLength > 0,
           HeadDigest.compute(fd: fd, offset: marker.tailOffset, length: marker.tailLength) != marker.tailDigest {
            return false
        }
        return true
    }

    private static func freshCursor(identity: FileIdentity, previous: SourceCursor?) -> SourceCursor {
        SourceCursor(
            generation: (previous?.generation ?? 0) + 1,
            identity: identity,
            offset: 0,
            sizeAtCommit: 0,
            headLength: 0,
            headDigest: "",
            inOversizeRecord: false,
            counters: SourceCounters(),
            generationResets: (previous?.generationResets ?? 0) + (previous == nil ? 0 : 1)
        )
    }

    private static func readState(for cursor: SourceCursor, size: Int64) -> SessionReadState {
        if cursor.sizeAtCommit < size { return .backfilling(remainingBytes: size - cursor.sizeAtCommit) }
        if cursor.inOversizeRecord { return .skippingOversizeRecord }
        if cursor.offset < size { return .pendingTail(bytes: size - cursor.offset) }
        return .caughtUp
    }

    // MARK: - Native observer feed

    /// Reads the optional native feed at the end of a pass (after every
    /// slice committed; memory only, nothing is stored). Without the
    /// approved session root this pass nothing can be matched, so nothing
    /// native is used.
    private func refreshNativeFeed(rootIdentity: FileIdentity?, sessionKeys: Set<String>, now: Date) {
        guard nativeFeedEnabled else {
            clearNativeFeed()
            petNativeStatus.directory = .off
            return
        }
        guard let directory = nativeFeedDirectory, let rootIdentity else {
            clearNativeFeed()
            return
        }
        let read = PetNativeFeed.read(
            directory: directory, rootIdentity: rootIdentity, sessionKeys: sessionKeys, now: now,
            progress: &petNativeProgress
        )
        petNative = read.sessions
        petNativeHeartbeats = read.heartbeats
        petNativeOldestHeartbeats = read.oldestHeartbeats
        petNativeUsage = read.usage
        petNativeUsageHeartbeats = read.usageHeartbeats
        petNativeStatus = read.status
    }

    private func clearNativeFeed() {
        petNative.removeAll()
        petNativeHeartbeats.removeAll()
        petNativeOldestHeartbeats.removeAll()
        petNativeUsage.removeAll()
        petNativeUsageHeartbeats.removeAll()
        petNativeStatus = .absent
    }

    private func pruneIfDue(now: Date, cursorKinds: Set<SourceKind>) {
        if let lastPruneAt, now.timeIntervalSince(lastPruneAt) < 3_600 { return }
        lastPruneAt = now
        try? store.prune(retentionDays: settings.retentionDays, now: now, cursorKinds: cursorKinds)
    }

    // MARK: - Snapshot

    private func buildSnapshot(
        now: Date,
        coverage: [SourceCoverage],
        readStates: [String: SessionReadState],
        backfillInProgress: Bool,
        unlistedSessionState: SessionReadState = .sourceNotPresent,
        passDuration: TimeInterval
    ) -> MonitorSnapshot {
        let storedSessions = (try? store.sessions()) ?? []
        let models = (try? store.sessionModels()) ?? [:]
        let invocations = (try? store.invocations()) ?? []
        let usage = (try? store.usage()) ?? []
        let summaries = (try? store.sessionSummaries()) ?? [:]
        let followUps = (try? store.allFollowUps()) ?? [:]
        // Unreadable lifecycle evidence: no session can be reopened.
        let lifecycles = (try? store.sessionLifecycles()) ?? [:]

        let startOfToday = calendar.startOfDay(for: now)
        let todayBucket = UsageKey.bucket(for: startOfToday)
        let today = (try? store.usage(sinceBucket: todayBucket)) ?? []
        let historyStart = calendar.date(byAdding: .day, value: -13, to: startOfToday) ?? startOfToday
        let hourly = (try? store.usage(sinceBucket: UsageKey.bucket(for: historyStart), byHour: true)) ?? []

        let invocationsBySession = Dictionary(grouping: invocations, by: { $0.key.sessionKey })
        var usageBySession: [String: [StoredUsage]] = [:]
        for row in usage { usageBySession[row.sessionKey, default: []].append(row) }

        var sessionKeys = Set(storedSessions.map(\.key))
        var sessions: [SessionSnapshot] = []
        var todaySubagent = TokenStat()

        for stored in storedSessions {
            let built = buildSession(
                stored: stored,
                models: models[stored.key] ?? [],
                invocations: invocationsBySession[stored.key] ?? [],
                usage: usageBySession[stored.key] ?? [],
                summary: summaries[stored.key] ?? [],
                followUps: followUps[stored.key] ?? [],
                lifecycle: lifecycles[stored.key],
                readState: readStates[stored.key] ?? unlistedSessionState,
                now: now
            )
            for invocation in built.invocations {
                if let total = invocation.selfReportedTotalTokens, let ended = invocation.endedAt, ended >= startOfToday {
                    todaySubagent.add(total)
                }
            }
            sessions.append(built)
        }
        // In-window sessions discovered but not yet holding any records.
        for (key, state) in readStates where !sessionKeys.contains(key) {
            sessionKeys.insert(key)
            let title = metadataTitle(for: key)
            sessions.append(SessionSnapshot(
                key: key, observedTitle: title?.title, titleSource: title?.source,
                mainTaskExcerpt: details.mainExcerpt(for: key, recordsRead: 0),
                firstEventAt: nil, lastEventAt: nil, records: 0, latestSelectedModel: nil,
                models: [], shutdownRecords: 0, lastShutdownAt: nil, invocations: [],
                perCallUsage: [], summaryUsage: [], subagentSelfReportedTotal: TokenStat(), readState: state
            ))
        }
        sessions.sort { lhs, rhs in
            switch (lhs.lastEventAt, rhs.lastEventAt) {
            case let (l?, r?): return l != r ? l > r : lhs.key < rhs.key
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return lhs.key < rhs.key
            }
        }

        let unmatched = usage
            .filter { $0.basis == .otelChatSpan && !sessionKeys.contains($0.sessionKey) }
            .map { UsageLine(basis: $0.basis, sessionKey: $0.sessionKey.isEmpty ? nil : $0.sessionKey, model: $0.model.isEmpty ? nil : $0.model, totals: $0.totals) }
            .sorted { ($0.totals.facts, $0.id) > ($1.totals.facts, $1.id) }

        let seeds = sessions.map {
            PetActivityProjection.Seed(sessionKey: $0.key, lifecycle: $0.mainLifecycle)
        }
        // Separate observer overlay for exactly matched, fresh feeds only
        // (memory only; recorded lifecycle and usage are untouched).
        let observed = petActivity.nativeSessionMarks(now: now, seeds: seeds, native: petNative)
        if !observed.isEmpty {
            for index in sessions.indices {
                let key = sessions[index].key
                guard let marks = observed[key], let heartbeat = petNativeHeartbeats[key] else { continue }
                sessions[index].observer = SessionObserverOverlay(
                    heartbeatAt: heartbeat, marks: marks, usage: petNativeUsage[key],
                    oldestHeartbeatAt: petNativeOldestHeartbeats[key],
                    usageHeartbeatAt: petNativeUsageHeartbeats[key]
                )
            }
        }

        var snapshot = MonitorSnapshot(
            generatedAt: now,
            passDuration: passDuration,
            lastNewDataAt: lastNewDataAt,
            sessions: sessions,
            unmatchedMeasuredUsage: unmatched,
            todayPerCall: Self.mergeByBasisAndModel(today),
            todaySubagentSelfReported: todaySubagent,
            daily: dailyHistory(hourly: hourly, from: historyStart, days: 14),
            coverage: coverage,
            savedNames: savedNamesStatus,
            store: storeStatus,
            backfillInProgress: backfillInProgress,
            settings: settings
        )
        let ingestionPaused: Bool
        if case .writeFailed = storeStatus { ingestionPaused = true } else { ingestionPaused = false }
        snapshot.petActivity = petActivity.frame(
            now: now,
            seeds: seeds,
            ingestionPaused: ingestionPaused,
            native: petNative, nativeStatus: petNativeStatus
        )

        petReactions.prune(now: now)
        snapshot.petActivity.reactions = petReactions.recent(now: now)
        petLiveEvents.prune(now: now)
        snapshot.petActivity.liveEvents = petLiveEvents.recent(now: now)
        snapshot.petActivity.notices = petLiveEvents.recentNotices(now: now)
        return snapshot
    }

    private func buildSession(
        stored: StoredSession,
        models: [(model: String, evidence: ModelEvidence, lastAt: Date?)],
        invocations: [StoredInvocation],
        usage: [StoredUsage],
        summary: [(model: String, totals: UsageTotals)],
        followUps: [SubagentFollowUpState],
        lifecycle: StoredLifecycle?,
        readState: SessionReadState,
        now: Date
    ) -> SessionSnapshot {
        var subagentTotal = TokenStat()
        let invocationSnapshots: [InvocationSnapshot] = invocations.enumerated().map { index, row in
            let state = InvocationState.derive(starts: row.starts, completions: row.completions, failures: row.failures)
            var afterShutdown = false
            if state == .open, let startedAt = row.startedAt, let shutdown = stored.lastShutdownAt {
                afterShutdown = shutdown >= startedAt
            }
            subagentTotal.add(row.selfReportedTotalTokens)
            let detail = details.details(for: row.key, startEverObserved: row.starts > 0)
            // Recomputed every pass (including idle polling) against `now`.
            let followUp = followUps.isEmpty ? nil : SubagentFollowUpState.overlay(
                for: row.key.callDigest, states: followUps, invocationOpen: state == .open,
                endedAt: row.endedAt, shutdownRecords: stored.shutdownRecords,
                lastShutdownAt: stored.lastShutdownAt, now: now, timeout: followUpTimeout
            )
            return InvocationSnapshot(
                id: row.key.sessionKey + "/" + row.key.callDigest,
                ordinal: index + 1,
                agentName: row.agentName,
                agentDisplayName: row.displayName,
                model: row.model,
                state: state,
                shutdownRecordedAfterStart: afterShutdown,
                repeatedLifecycleRecords: row.starts > 1 || row.completions > 1 || row.failures > 1,
                startedAt: row.startedAt,
                endedAt: row.endedAt,
                selfReportedDurationMs: row.durationMs,
                selfReportedTotalTokens: row.selfReportedTotalTokens,
                spawningToolStartObserved: details.spawnObserved(for: row.key),
                agentDescription: detail.description,
                taskTitle: detail.title,
                assignment: detail.assignment,
                followUp: followUp,
                startRecordModel: row.startRecordModel,
                startSelectionOrigin: row.startSelectionOrigin,
                startMetadataObserved: row.startMetadataObserved
            )
        }
        let modelObservations = models
            .map { ModelObservation(model: $0.model, evidence: $0.evidence, lastObservedAt: $0.lastAt) }
            .sorted { ($0.lastObservedAt ?? .distantPast) > ($1.lastObservedAt ?? .distantPast) }
        let title = metadataTitle(for: stored.key)
        return SessionSnapshot(
            key: stored.key,
            observedTitle: title?.title,
            titleSource: title?.source,
            mainTaskExcerpt: details.mainExcerpt(for: stored.key, recordsRead: stored.records),
            firstEventAt: stored.firstEventAt,
            lastEventAt: stored.lastEventAt,
            records: stored.records,
            latestSelectedModel: stored.latestSelectedModel,
            models: modelObservations,
            shutdownRecords: stored.shutdownRecords,
            lastShutdownAt: stored.lastShutdownAt,
            invocations: invocationSnapshots,
            perCallUsage: Self.mergeByBasisAndModel(usage),
            summaryUsage: summary.map { UsageLine(basis: .eventSessionSummary, sessionKey: nil, model: $0.model, totals: $0.totals) },
            subagentSelfReportedTotal: subagentTotal,
            readState: readState,
            mainLifecycle: Self.mainLifecycle(lifecycle)
        )
    }

    private static func mainLifecycle(_ stored: StoredLifecycle?) -> MainSessionLifecycle {
        guard let stored else { return .notRecorded }
        // A pending checkpoint always wins: its prefix is not reconstructed,
        // whatever the flag says.
        let reconstruction: MainSessionLifecycle.Reconstruction =
            stored.backfillPending ? .pending : (stored.incomplete ? .unavailable : .complete)
        return MainSessionLifecycle(
            latestOpeningAt: stored.evidence.latestOpeningAt,
            latestShutdownAt: stored.evidence.latestShutdownAt,
            shutdownObserved: stored.evidence.shutdownObserved,
            shutdownTimestampUncertain: stored.evidence.shutdownUncertain,
            reconstruction: reconstruction
        )
    }

    /// Merges rows that share basis and model. Never merges across bases.
    private static func mergeByBasisAndModel(_ rows: [StoredUsage]) -> [UsageLine] {
        var merged: [String: (UsageBasis, String, UsageTotals)] = [:]
        for row in rows {
            let id = row.basis.rawValue + "|" + row.model
            var entry = merged[id] ?? (row.basis, row.model, UsageTotals())
            entry.2.merge(row.totals)
            merged[id] = entry
        }
        return merged.values
            .map { UsageLine(basis: $0.0, sessionKey: nil, model: $0.1.isEmpty ? nil : $0.1, totals: $0.2) }
            .sorted { lhs, rhs in
                if lhs.basis != rhs.basis {
                    return UsageBasis.allCases.firstIndex(of: lhs.basis)! < UsageBasis.allCases.firstIndex(of: rhs.basis)!
                }
                return lhs.totals.facts > rhs.totals.facts
            }
    }

    private func dailyHistory(hourly: [StoredUsage], from start: Date, days: Int) -> [DailyUsage] {
        var measured: [Date: UsageTotals] = [:]
        var events: [Date: UsageTotals] = [:]
        for row in hourly {
            guard let bucket = row.hourBucket, bucket >= 0 else { continue }
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(bucket) * 3_600))
            switch row.basis {
            case .otelChatSpan: measured[day, default: UsageTotals()].merge(row.totals)
            case .eventAssistantUsage: events[day, default: UsageTotals()].merge(row.totals)
            case .eventSessionSummary, .eventSubagentTotal, .eventUsageRecord: break
            }
        }
        return (0..<days).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: start) else { return nil }
            return DailyUsage(day: day, measured: measured[day] ?? UsageTotals(), eventCalls: events[day] ?? UsageTotals())
        }
    }
}
