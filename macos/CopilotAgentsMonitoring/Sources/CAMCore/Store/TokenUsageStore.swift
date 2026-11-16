import Foundation

/// Same-session usage bucket key of a billing claim.
struct BillingGroup: Hashable {
    let quarter: Int64
    let provider: String
    let model: String
}

/// Deferred ambiguous candidates of one bucket: previous sweep (`-1` =
/// no previous sweep) and current sweep, plus the billing epoch of the
/// latest resolution in this (quarter, provider, model) by any log (wakes a
/// marker that stalled on this bucket).
struct BillingScanCounts: Equatable {
    var prev: Int64 = -1
    var pending: Int64 = 0
    var changed: Int64 = 0
}

/// Per-commit working state of `resolveLegacyBilling`.
struct BillingContext {
    var rooms: [BillingGroup: Int64] = [:]
    var contested: [BillingGroup: Bool] = [:]
    var scan: [BillingGroup: BillingScanCounts] = [:]
    var claims: [BillingGroup: TokenCounts] = [:]
    var claimed = 0
    var deferred = 0
    var fallbackArmed = false
}

/// Row of `record_usage` read back for the Tokens tab (content-free).
struct StoredRecordUsage {
    let quarter: Int64
    let sessionKey: String
    let provider: String
    let model: String
    var counts: TokenCounts
    let latestAt: Date?
}

/// Usage-record lane persistence (schema v4, billing columns v6).
/// Aggregates only:
///
/// - `record_usage`: per (UTC quarter hour, session directory key, provider
///   label, model ID) call count, token sums + known counts, duration sums,
///   latest timestamp, and (v6) Copilot billing: `billed_n` calls that
///   carried a billed amount, `billed_nano_sum` of those amounts in nano-AIU
///   and `billed_tokens_sum` of those calls' displayed tokens
///   (`billed_n ≤ calls`).
/// - `record_tools`: per (UTC quarter hour, sanitized tool name) call count.
///   At most `maxDistinctTools` names; later new names fold into `other`.
/// - `quota_latest`: latest snapshot per quota category.
/// - `usage_receipts`: 8-byte namespaced SHA-256 prefix of the usage identity
///   (never the raw ID) plus its quarter, for de-duplication; pruned with
///   retention and hard-bounded by the collector's receipt capacity. (v6)
///   `billing`: `NULL` = counted before v6, billed amount not yet resolved;
///   `0` = resolved, no Copilot billed amount (BYOK, missing, non-final);
///   `1` = billed amount added to its `record_usage` row. A receipt's billed
///   amount is therefore applied at most once, however often it is re-read.
/// - `usage_cursors`: the lane's own read positions (root-relative key).
/// - `billing_backfill` (v6): one progress marker per lane cursor that
///   existed at the v4/v5 → v6 upgrade (root-relative key, cursor offset
///   and generation at upgrade, sweep progress/number/claim count, stall
///   epoch, fallback flag). See `commitBillingSlice`.
/// - `billing_scan` (v6, transient): per marker × (quarter, provider,
///   model) the number of ambiguous candidates deferred in the previous and
///   current sweep and the epoch of the bucket's latest resolution. Counts
///   only; deleted with the marker. The global `meta.billing_epoch` counts
///   commits that resolved a billed amount.
///
/// The legacy `cost` field of usage records (a premium-request multiplier)
/// is never stored.
extension AggregateStore {
    static let tokenTableNames = ["record_usage", "record_tools", "quota_latest", "usage_receipts", "usage_cursors",
                                  "billing_backfill", "billing_scan"]
    /// Hard bound on distinct stored tool names (including `other`).
    static let maxDistinctTools = 256
    static let otherToolName = "other"
    /// Default hard bound on stored usage-identity receipts. At ~20–30 bytes
    /// per row (INTEGER PRIMARY KEY + quarter index) this caps the table at
    /// roughly 30 MB.
    static let maxUsageReceipts = 1_000_000

    func createTokenTables() throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS record_usage(
            quarter INTEGER NOT NULL, session_key TEXT NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL,
            calls INTEGER NOT NULL DEFAULT 0,
            input_sum INTEGER NOT NULL DEFAULT 0, input_n INTEGER NOT NULL DEFAULT 0,
            output_sum INTEGER NOT NULL DEFAULT 0, output_n INTEGER NOT NULL DEFAULT 0,
            cache_read_sum INTEGER NOT NULL DEFAULT 0, cache_read_n INTEGER NOT NULL DEFAULT 0,
            cache_write_sum INTEGER NOT NULL DEFAULT 0, cache_write_n INTEGER NOT NULL DEFAULT 0,
            reasoning_sum INTEGER NOT NULL DEFAULT 0, reasoning_n INTEGER NOT NULL DEFAULT 0,
            duration_sum INTEGER NOT NULL DEFAULT 0, duration_n INTEGER NOT NULL DEFAULT 0,
            timed_output_sum INTEGER NOT NULL DEFAULT 0, timed_duration_sum INTEGER NOT NULL DEFAULT 0,
            latest_at REAL,
            billed_nano_sum INTEGER NOT NULL DEFAULT 0, billed_n INTEGER NOT NULL DEFAULT 0,
            billed_tokens_sum INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(quarter, session_key, provider, model));
        CREATE INDEX IF NOT EXISTS record_usage_by_session ON record_usage(session_key);
        CREATE TABLE IF NOT EXISTS record_tools(
            quarter INTEGER NOT NULL, tool TEXT NOT NULL, calls INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(quarter, tool));
        CREATE INDEX IF NOT EXISTS record_tools_by_tool ON record_tools(tool);
        CREATE TABLE IF NOT EXISTS quota_latest(
            category TEXT PRIMARY KEY,
            entitlement INTEGER, unlimited INTEGER, remaining_pct REAL, reset_at REAL,
            observed_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS usage_receipts(
            digest INTEGER PRIMARY KEY, quarter INTEGER NOT NULL, billing INTEGER);
        CREATE INDEX IF NOT EXISTS usage_receipts_by_quarter ON usage_receipts(quarter);
        CREATE TABLE IF NOT EXISTS usage_cursors(
            rel_path TEXT PRIMARY KEY,
            generation INTEGER NOT NULL, device INTEGER NOT NULL, inode INTEGER NOT NULL,
            offset INTEGER NOT NULL, size_at_commit INTEGER NOT NULL,
            head_length INTEGER NOT NULL, head_digest TEXT NOT NULL, in_oversize INTEGER NOT NULL,
            generation_resets INTEGER NOT NULL DEFAULT 0, change_time_ns INTEGER NOT NULL DEFAULT 0,
            record_boundary INTEGER NOT NULL DEFAULT 0,
            tail_length INTEGER NOT NULL DEFAULT 0, tail_digest TEXT NOT NULL DEFAULT '',
            c_records INTEGER NOT NULL DEFAULT 0, c_malformed INTEGER NOT NULL DEFAULT 0,
            c_oversize INTEGER NOT NULL DEFAULT 0, c_usage INTEGER NOT NULL DEFAULT 0,
            c_accepted INTEGER NOT NULL DEFAULT 0, c_duplicates INTEGER NOT NULL DEFAULT 0,
            c_undated INTEGER NOT NULL DEFAULT 0, c_expired INTEGER NOT NULL DEFAULT 0,
            c_incomplete INTEGER NOT NULL DEFAULT 0, c_fallback INTEGER NOT NULL DEFAULT 0,
            c_quota INTEGER NOT NULL DEFAULT 0,
            committed_at REAL NOT NULL, last_seen_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS billing_backfill(
            rel_path TEXT PRIMARY KEY, boundary INTEGER NOT NULL, generation INTEGER NOT NULL,
            progress INTEGER NOT NULL DEFAULT 0, in_oversize INTEGER NOT NULL DEFAULT 0,
            sweep INTEGER NOT NULL DEFAULT 0, claims INTEGER NOT NULL DEFAULT 0,
            stall_epoch INTEGER, fallback INTEGER NOT NULL DEFAULT 0,
            sweep_epoch INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS billing_scan(
            rel_path TEXT NOT NULL, quarter INTEGER NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL,
            prev INTEGER NOT NULL DEFAULT -1, pending INTEGER NOT NULL DEFAULT 0,
            changed INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(rel_path, quarter, provider, model));
        """)
        try addBillingColumns()
    }

    /// v6 columns on tables created by v4/v5 (`CREATE TABLE IF NOT EXISTS`
    /// leaves those untouched). `ADD COLUMN` keeps every row; existing rows
    /// read as "no billed calls" and existing receipts as "unresolved".
    private func addBillingColumns() throws {
        try addColumnIfMissing("record_usage", "billed_nano_sum", "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing("record_usage", "billed_n", "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing("record_usage", "billed_tokens_sum", "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing("usage_receipts", "billing", "INTEGER")
        try addColumnIfMissing("billing_backfill", "sweep", "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing("billing_backfill", "claims", "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing("billing_backfill", "stall_epoch", "INTEGER")
        try addColumnIfMissing("billing_backfill", "fallback", "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing("billing_backfill", "sweep_epoch", "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing("billing_scan", "changed", "INTEGER NOT NULL DEFAULT 0")
    }

    private func addColumnIfMissing(_ table: String, _ column: String, _ definition: String) throws {
        var exists = false
        try db.prepare("SELECT 1 FROM pragma_table_info(?) WHERE name = ?").query([.text(table), .text(column)]) { _ in
            exists = true
        }
        if !exists { try db.execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)") }
    }

    /// Upgrade from v4/v5 only (inside the migration transaction): one
    /// billing backfill marker per lane cursor that already read records.
    /// Fresh stores (and v3, which had no lane) get none.
    func seedBillingBackfill() throws {
        try db.execute("""
        INSERT OR IGNORE INTO billing_backfill(rel_path, boundary, generation)
        SELECT rel_path, offset, generation FROM usage_cursors WHERE offset > 0
        """)
    }

    /// Called inside `prune`'s transaction. Rows are removed by their own
    /// time bucket, so every new-basis table is cut at the same instant.
    func pruneTokenTables(cutoff: Date, pruneLaneCursors: Bool) throws {
        let quarter = QuarterBucket.of(cutoff)
        try db.prepare("DELETE FROM record_usage WHERE quarter < ?").run([.int(quarter)])
        try db.prepare("DELETE FROM record_tools WHERE quarter < ?").run([.int(quarter)])
        try db.prepare("DELETE FROM usage_receipts WHERE quarter < ?").run([.int(quarter)])
        try db.prepare("DELETE FROM quota_latest WHERE observed_at < ?").run([.double(cutoff.timeIntervalSince1970)])
        if pruneLaneCursors {
            try db.prepare("DELETE FROM usage_cursors WHERE last_seen_at < ?").run([.double(cutoff.timeIntervalSince1970)])
        }
        // A marker without its lane cursor can never be validated again (a
        // reappearing file is read from offset 0 by the lane, whose
        // duplicates do not resolve pre-v6 billing; those calls stay
        // estimated).
        try db.execute("DELETE FROM billing_backfill WHERE rel_path NOT IN (SELECT rel_path FROM usage_cursors)")
        try db.prepare("DELETE FROM billing_scan WHERE quarter < ?").run([.int(quarter)])
        try db.execute("DELETE FROM billing_scan WHERE rel_path NOT IN (SELECT rel_path FROM billing_backfill)")
    }

    // MARK: - Receipts

    func usageReceiptCount() throws -> Int {
        if let cachedReceiptCount { return cachedReceiptCount }
        var count = 0
        try db.prepare("SELECT COUNT(*) FROM usage_receipts").query { count = Int($0.int(0)) }
        cachedReceiptCount = count
        return count
    }

    // MARK: - Lane cursors

    func loadUsageLaneCursors() throws -> [String: UsageLaneCursor] {
        var out: [String: UsageLaneCursor] = [:]
        try db.prepare("""
        SELECT rel_path, generation, device, inode, offset, size_at_commit, head_length, head_digest, in_oversize,
               generation_resets, change_time_ns, record_boundary, tail_length, tail_digest,
               c_records, c_malformed, c_oversize, c_usage, c_accepted, c_duplicates, c_undated, c_expired,
               c_incomplete, c_fallback, c_quota
        FROM usage_cursors
        """).query { row in
            var cursor = SourceCursor(
                generation: Int(row.int(1)),
                identity: FileIdentity(device: row.int(2), inode: UInt64(bitPattern: row.int(3))),
                offset: row.int(4),
                sizeAtCommit: row.int(5),
                headLength: Int(row.int(6)),
                headDigest: row.text(7),
                inOversizeRecord: row.int(8) != 0,
                counters: SourceCounters(),
                generationResets: Int(row.int(9))
            )
            cursor.changeTimeNanos = row.int(10)
            cursor.recordBoundary = row.int(11)
            cursor.tailLength = Int(row.int(12))
            cursor.tailDigest = row.text(13)
            var counters = UsageLaneCounters()
            counters.records = Int(row.int(14))
            counters.malformed = Int(row.int(15))
            counters.oversize = Int(row.int(16))
            counters.usageRecords = Int(row.int(17))
            counters.accepted = Int(row.int(18))
            counters.duplicates = Int(row.int(19))
            counters.undated = Int(row.int(20))
            counters.expired = Int(row.int(21))
            counters.incomplete = Int(row.int(22))
            counters.fallbackIdentity = Int(row.int(23))
            counters.quotaSnapshots = Int(row.int(24))
            out[row.text(0)] = UsageLaneCursor(cursor: cursor, counters: counters)
        }
        return out
    }

    func markUsageLaneSeen(_ keys: [String], at date: Date) throws {
        guard !keys.isEmpty else { return }
        try db.transaction {
            let statement = try db.prepare("UPDATE usage_cursors SET last_seen_at = ? WHERE rel_path = ?")
            for key in keys {
                try statement.run([.double(date.timeIntervalSince1970), .text(key)])
            }
        }
    }

    private func writeUsageLaneCursor(_ lane: UsageLaneCursor, key: String, now: Date) throws {
        let cursor = lane.cursor
        let c = lane.counters
        try db.prepare("""
        INSERT OR REPLACE INTO usage_cursors(rel_path, generation, device, inode, offset, size_at_commit,
            head_length, head_digest, in_oversize, generation_resets, change_time_ns, record_boundary,
            tail_length, tail_digest, c_records, c_malformed, c_oversize, c_usage, c_accepted, c_duplicates,
            c_undated, c_expired, c_incomplete, c_fallback, c_quota, committed_at, last_seen_at)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """).run([
            .text(key), .int(Int64(cursor.generation)),
            .int(cursor.identity.device), .int(Int64(bitPattern: cursor.identity.inode)),
            .int(cursor.offset), .int(cursor.sizeAtCommit), .int(Int64(cursor.headLength)), .text(cursor.headDigest),
            .bool(cursor.inOversizeRecord), .int(Int64(cursor.generationResets)), .int(cursor.changeTimeNanos),
            .int(cursor.recordBoundary), .int(Int64(cursor.tailLength)), .text(cursor.tailDigest),
            .int(Int64(c.records)), .int(Int64(c.malformed)), .int(Int64(c.oversize)), .int(Int64(c.usageRecords)),
            .int(Int64(c.accepted)), .int(Int64(c.duplicates)), .int(Int64(c.undated)), .int(Int64(c.expired)),
            .int(Int64(c.incomplete)), .int(Int64(c.fallbackIdentity)), .int(Int64(c.quotaSnapshots)),
            .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970)
        ])
    }

    // MARK: - Atomic lane commit

    /// Applies one lane slice and advances the lane cursor in one
    /// transaction. Each fact first inserts its identity receipt; only facts
    /// whose receipt is new are aggregated, so a re-read (rewrite, replay) or
    /// a record duplicated across files is never counted twice.
    ///
    /// - Throws: `UsageReceiptCapacityExceeded` (after rolling back) when the
    ///   new receipts would exceed `receiptCapacity`; the cursor does not
    ///   advance, so ingestion pauses instead of accepting duplicates.
    func commitUsageLane(
        delta: UsageLaneDelta,
        sessionKey: String,
        lane: UsageLaneCursor,
        key: String,
        receiptCapacity: Int,
        at now: Date
    ) throws -> (UsageLaneCursor, UsageLaneCommitResult) {
        let existingReceipts = try usageReceiptCount()
        do {
            let result: (UsageLaneCursor, UsageLaneCommitResult) = try db.transaction {
                struct UsageGroup: Hashable {
                    let quarter: Int64
                    let provider: String
                    let model: String
                }
                struct ToolGroup: Hashable {
                    let quarter: Int64
                    let tool: String
                }
                var usage: [UsageGroup: (counts: TokenCounts, latest: Date)] = [:]
                var tools: [ToolGroup: Int64] = [:]
                var accepted = 0
                var duplicates = 0
                let receipt = try db.prepare("INSERT OR IGNORE INTO usage_receipts(digest, quarter, billing) VALUES(?, ?, ?)")
                for fact in delta.facts {
                    try receipt.run([.int(fact.digest), .int(fact.quarter), .bool(fact.billedNanoAiu != nil)])
                    guard db.changes > 0 else {
                        duplicates += 1
                        continue
                    }
                    accepted += 1
                    let group = UsageGroup(quarter: fact.quarter, provider: fact.provider, model: fact.model)
                    var entry = usage[group] ?? (TokenCounts(), fact.observedAt)
                    entry.counts.add(fact)
                    if fact.observedAt > entry.latest { entry.latest = fact.observedAt }
                    usage[group] = entry
                    for tool in fact.tools {
                        let toolGroup = ToolGroup(quarter: fact.quarter, tool: tool.name)
                        tools[toolGroup] = TokenStat.saturatingAdd(tools[toolGroup] ?? 0, tool.count)
                    }
                }
                if existingReceipts + accepted > receiptCapacity {
                    throw UsageReceiptCapacityExceeded()
                }
                try upsertRecordUsage(usage.map { ($0.key.quarter, $0.key.provider, $0.key.model, $0.value.counts, $0.value.latest) },
                                      sessionKey: sessionKey)
                try upsertTools(tools.map { ($0.key.quarter, $0.key.tool, $0.value) })
                // Duplicates never resolve pre-v6 receipts' billing here: only
                // the billing backfill can tell which session owns them.
                let quotasUpdated = try upsertQuotas(Array(delta.quotas.values))
                var next = lane
                next.counters.accepted += accepted
                next.counters.duplicates += duplicates
                try writeUsageLaneCursor(next, key: key, now: now)
                return (next, UsageLaneCommitResult(accepted: accepted, duplicates: duplicates, quotasUpdated: quotasUpdated))
            }
            cachedReceiptCount = existingReceipts + result.1.accepted
            return result
        } catch {
            cachedReceiptCount = nil
            throw error
        }
    }

    private func upsertRecordUsage(
        _ rows: [(quarter: Int64, provider: String, model: String, counts: TokenCounts, latest: Date)],
        sessionKey: String
    ) throws {
        guard !rows.isEmpty else { return }
        let columns = ["calls", "input_sum", "input_n", "output_sum", "output_n", "cache_read_sum", "cache_read_n",
                       "cache_write_sum", "cache_write_n", "reasoning_sum", "reasoning_n", "duration_sum", "duration_n",
                       "timed_output_sum", "timed_duration_sum", "billed_nano_sum", "billed_n", "billed_tokens_sum"]
        let updates = columns.map { "\($0) = \(Self.saturatingAdd($0))" }.joined(separator: ",\n            ")
        let upsert = try db.prepare("""
        INSERT INTO record_usage(quarter, session_key, provider, model, \(columns.joined(separator: ", ")), latest_at)
        VALUES(?, ?, ?, ?, \(Array(repeating: "?", count: columns.count).joined(separator: ", ")), ?)
        ON CONFLICT(quarter, session_key, provider, model) DO UPDATE SET
            \(updates),
            latest_at = COALESCE(MAX(latest_at, excluded.latest_at), latest_at, excluded.latest_at)
        """)
        for row in rows {
            let c = row.counts
            try upsert.run([
                .int(row.quarter), .text(sessionKey), .text(row.provider), .text(row.model),
                .int(c.calls),
                .int(c.input.sum), .int(c.input.known), .int(c.output.sum), .int(c.output.known),
                .int(c.cacheRead.sum), .int(c.cacheRead.known), .int(c.cacheWrite.sum), .int(c.cacheWrite.known),
                .int(c.reasoning.sum), .int(c.reasoning.known), .int(c.durationMs.sum), .int(c.durationMs.known),
                .int(c.timedOutput), .int(c.timedDurationMs),
                .int(c.billedNanoAiu), .int(c.billedCalls), .int(c.billedTokens),
                .double(row.latest.timeIntervalSince1970)
            ])
        }
    }

    // MARK: - Billing (v6)

    /// **Test-only seam** (no production caller): resolves the billing of
    /// receipts counted before v6 (`billing IS NULL`) from facts of
    /// `sessionKey`'s log with the ownership rules of `commitBillingSlice`
    /// but no marker or sweep history. Atomic: runs in its own transaction,
    /// or in the caller's when one is open. Never touches calls, tokens,
    /// tools, quotas or which receipts exist; a receipt is resolved at most
    /// once.
    /// - Returns: receipts whose billed amount was applied.
    func claimLegacyBilling(_ facts: [UsageRecordFact], sessionKey: String) throws -> Int {
        func body() throws -> Int {
            var context = BillingContext()
            try resolveLegacyBilling(facts, sessionKey: sessionKey, context: &context)
            try applyBillingClaims(context.claims, sessionKey: sessionKey)
            if context.claimed > 0 { try markBillingChanged(context.claims.keys, epoch: try bumpBillingEpoch()) }
            return context.claimed
        }
        return db.isInTransaction ? try body() : try db.transaction(body)
    }

    /// Commits one slice of a billing backfill sweep over `relativePath`
    /// (the log of `sessionKey`) in one transaction: receipt flags, billed
    /// sums, deferred-candidate counts and the marker's progress (or its
    /// deletion / next sweep). A crash keeps all or nothing, and receipt
    /// flags make a replayed slice a no-op.
    ///
    /// Ownership. A pre-v6 receipt was counted under the session of the log
    /// that first read it, which is not recorded; a record duplicated in
    /// another session's log must not take that session's bill. For a fact
    /// with a billed amount whose receipt is unresolved, let R be this
    /// session's row with the same (quarter, provider, model) and room(R) =
    /// `calls − billed_n` (its unbilled calls). The fact is a candidate only
    /// when room(R) > 0, and it is claimed into R when
    /// 1. no other session has a same-key row with room > 0 (R is the only
    ///    possible owner), or
    /// 2. R's ambiguous candidates deferred by the previous sweep fit into
    ///    room(R) (`prev ≤ room`): every remaining candidate is then one of
    ///    R's own receipts (R's own unresolved receipts all appear in this
    ///    log and only this log can fill R); each claim lowers both, or
    /// 3. the deadlock fallback is armed for this sweep (see below).
    /// Otherwise it is deferred and counted. Facts without a billed amount
    /// just resolve their receipt as "no billed amount" (no room needed).
    ///
    /// At the end of a sweep (`endOfSweep`): without deferred candidates
    /// the marker is deleted; otherwise the next sweep starts at offset 0
    /// with `prev` = this sweep's deferred counts. A sweep that changed
    /// nothing stalls at the billing epoch its first slice saw
    /// (`sweep_epoch`), so a resolution made by another log while the sweep
    /// was running is never missed; the collector skips the marker until a
    /// bucket it deferred is resolved again (`billing_scan.changed` above
    /// the stall epoch). When every listed marker is stalled (e.g. two logs
    /// each holding a copy of the other's record in the same bucket), one
    /// marker's next sweep runs with the fallback: ambiguous candidates are
    /// claimed greedily up to each bucket's unbilled calls. Totals stay
    /// exact in that case but attribution may be swapped.
    ///
    /// Known approximation: `room` also counts a row's calls that never had
    /// a billed amount (BYOK, missing), which can let rule 2 accept a
    /// foreign duplicate into that row (attribution only).
    func commitBillingSlice(
        facts: [UsageRecordFact], sessionKey: String, relativePath: String,
        progress: Int64, inOversizeRecord: Bool, endOfSweep: Bool
    ) throws -> BillingSliceResult {
        try db.transaction {
            let marker = try billingMarker(relativePath)
            let epochAtStart = try billingEpoch()
            // The first slice of a sweep fixes the epoch the sweep observed.
            let sweepEpoch = marker.map { $0.progress == 0 && !$0.inOversizeRecord ? epochAtStart : $0.sweepEpoch }
                ?? epochAtStart
            var context = BillingContext()
            context.scan = try billingScan(relativePath)
            context.fallbackArmed = marker?.fallback ?? false
            try resolveLegacyBilling(facts, sessionKey: sessionKey, context: &context)
            try applyBillingClaims(context.claims, sessionKey: sessionKey)
            let epoch = context.claimed > 0 ? try bumpBillingEpoch() : epochAtStart
            var result = BillingSliceResult(claimed: context.claimed, deferred: context.deferred)
            if let marker {
                let claims = TokenStat.saturatingAdd(marker.claims, Int64(context.claimed))
                if !endOfSweep {
                    try writeBillingScan(context.scan, relativePath: relativePath)
                    try db.prepare("""
                    UPDATE billing_backfill SET progress = ?, in_oversize = ?, claims = ?, sweep_epoch = ?,
                        stall_epoch = NULL WHERE rel_path = ?
                    """).run([.int(progress), .bool(inOversizeRecord), .int(claims), .int(sweepEpoch),
                              .text(relativePath)])
                } else if context.scan.values.allSatisfy({ $0.pending == 0 }) {
                    try dropBillingBackfill(relativePath: relativePath)
                    result.markerDone = true
                } else {
                    let unchanged = claims == 0 && context.scan.values.allSatisfy { $0.pending == $0.prev }
                    var next: [BillingGroup: BillingScanCounts] = [:]
                    for (group, counts) in context.scan where counts.pending > 0 {
                        next[group] = BillingScanCounts(prev: counts.pending, pending: 0, changed: counts.changed)
                    }
                    try db.prepare("DELETE FROM billing_scan WHERE rel_path = ?").run([.text(relativePath)])
                    try writeBillingScan(next, relativePath: relativePath)
                    try db.prepare("""
                    UPDATE billing_backfill SET progress = 0, in_oversize = 0, sweep = sweep + 1, claims = 0,
                        stall_epoch = ?, fallback = 0, sweep_epoch = ? WHERE rel_path = ?
                    """).run([unchanged ? .int(sweepEpoch) : .null, .int(sweepEpoch), .text(relativePath)])
                    result.stalled = unchanged
                }
            }
            // After this marker's own scan rows were written: wake every
            // marker that deferred candidates in a bucket resolved here.
            if context.claimed > 0 { try markBillingChanged(context.claims.keys, epoch: epoch) }
            return result
        }
    }

    /// **Test-only seam** (no production caller): one backfill slice via
    /// `commitBillingSlice` (atomic; `done` = end of the current sweep).
    /// - Returns: receipts whose billed amount was applied.
    func commitBillingBackfill(
        facts: [UsageRecordFact], sessionKey: String, relativePath: String,
        progress: Int64, inOversizeRecord: Bool, done: Bool
    ) throws -> Int {
        try commitBillingSlice(
            facts: facts, sessionKey: sessionKey, relativePath: relativePath,
            progress: progress, inOversizeRecord: inOversizeRecord, endOfSweep: done
        ).claimed
    }

    private func resolveLegacyBilling(
        _ facts: [UsageRecordFact], sessionKey: String, context: inout BillingContext
    ) throws {
        guard !facts.isEmpty else { return }
        let resolve = try db.prepare("UPDATE usage_receipts SET billing = ? WHERE digest = ? AND billing IS NULL")
        let unresolved = try db.prepare("SELECT 1 FROM usage_receipts WHERE digest = ? AND billing IS NULL")
        let room = try db.prepare("""
        SELECT calls - billed_n FROM record_usage
        WHERE quarter = ? AND session_key = ? AND provider = ? AND model = ?
        """)
        let contested = try db.prepare("""
        SELECT 1 FROM record_usage
        WHERE quarter = ? AND provider = ? AND model = ? AND session_key <> ? AND calls > billed_n LIMIT 1
        """)
        for fact in facts {
            guard let billed = fact.billedNanoAiu else {
                try resolve.run([.int(0), .int(fact.digest)])
                continue
            }
            var isUnresolved = false
            try unresolved.query([.int(fact.digest)]) { _ in isUnresolved = true }
            guard isUnresolved else { continue }
            let group = BillingGroup(quarter: fact.quarter, provider: fact.provider, model: fact.model)
            if context.rooms[group] == nil {
                var available: Int64 = 0
                try room.query([.int(fact.quarter), .text(sessionKey), .text(fact.provider), .text(fact.model)]) {
                    available = $0.int(0)
                }
                context.rooms[group] = available
            }
            guard let available = context.rooms[group], available > 0 else { continue }
            if context.contested[group] == nil {
                var other = false
                try contested.query([.int(fact.quarter), .text(fact.provider), .text(fact.model), .text(sessionKey)]) { _ in
                    other = true
                }
                context.contested[group] = other
            }
            var counts = context.scan[group] ?? BillingScanCounts()
            let sole = context.contested[group] == false
            let fits = counts.prev >= 0 && counts.prev <= available
            let fallback = !sole && !fits && context.fallbackArmed
            guard sole || fits || fallback else {
                counts.pending += 1
                context.scan[group] = counts
                context.deferred += 1
                continue
            }
            try resolve.run([.int(1), .int(fact.digest)])
            guard db.changes > 0 else { continue }
            // Every candidate of a later sweep was deferred by the previous
            // one, so a claim lowers both sides of `prev ≤ room`.
            if counts.prev > 0 { counts.prev -= 1 }
            if counts.prev >= 0 || counts.pending > 0 { context.scan[group] = counts }
            context.rooms[group] = available - 1
            context.claims[group, default: TokenCounts()].addBilled(nanoAiu: billed, tokens: fact.displayedTokens)
            context.claimed += 1
        }
    }

    private func applyBillingClaims(_ claims: [BillingGroup: TokenCounts], sessionKey: String) throws {
        guard !claims.isEmpty else { return }
        let add = try db.prepare("""
        UPDATE record_usage SET
            billed_nano_sum = CASE WHEN ?1 > 9223372036854775807 - billed_nano_sum
                                   THEN 9223372036854775807 ELSE billed_nano_sum + ?1 END,
            billed_n = MIN(calls, billed_n + ?2),
            billed_tokens_sum = CASE WHEN ?3 > 9223372036854775807 - billed_tokens_sum
                                     THEN 9223372036854775807 ELSE billed_tokens_sum + ?3 END
        WHERE quarter = ?4 AND session_key = ?5 AND provider = ?6 AND model = ?7
        """)
        for (group, counts) in claims {
            try add.run([
                .int(counts.billedNanoAiu), .int(counts.billedCalls), .int(counts.billedTokens),
                .int(group.quarter), .text(sessionKey), .text(group.provider), .text(group.model)
            ])
        }
    }

    // MARK: Backfill markers

    /// Pending billing backfill markers by root-relative lane cursor key.
    func billingBackfills() throws -> [String: BillingBackfillMarker] {
        var out: [String: BillingBackfillMarker] = [:]
        try db.prepare("""
        SELECT rel_path, boundary, generation, progress, in_oversize, sweep, claims, stall_epoch, fallback, sweep_epoch
        FROM billing_backfill
        """).query { row in
            out[row.text(0)] = Self.billingMarker(row)
        }
        return out
    }

    private func billingMarker(_ relativePath: String) throws -> BillingBackfillMarker? {
        var out: BillingBackfillMarker?
        try db.prepare("""
        SELECT rel_path, boundary, generation, progress, in_oversize, sweep, claims, stall_epoch, fallback, sweep_epoch
        FROM billing_backfill WHERE rel_path = ?
        """).query([.text(relativePath)]) { out = Self.billingMarker($0) }
        return out
    }

    private static func billingMarker(_ row: SQLiteRow) -> BillingBackfillMarker {
        BillingBackfillMarker(
            boundary: row.int(1), generation: Int(row.int(2)), progress: row.int(3),
            inOversizeRecord: row.int(4) != 0, sweep: Int(row.int(5)), claims: row.int(6),
            stallEpoch: row.optionalInt(7), fallback: row.int(8) != 0, sweepEpoch: row.int(9)
        )
    }

    /// Drops a marker (and its deferred counts): done, file gone from a
    /// complete listing, or entirely outside retention.
    func dropBillingBackfill(relativePath: String) throws {
        try db.prepare("DELETE FROM billing_backfill WHERE rel_path = ?").run([.text(relativePath)])
        try db.prepare("DELETE FROM billing_scan WHERE rel_path = ?").run([.text(relativePath)])
    }

    /// Restarts a marker over a replaced/rewritten log (new lane
    /// generation): the new content is swept from offset 0 up to `boundary`.
    func rearmBillingBackfill(relativePath: String, boundary: Int64, generation: Int) throws {
        try db.transaction {
            try db.prepare("""
            UPDATE billing_backfill SET boundary = ?, generation = ?, progress = 0, in_oversize = 0, sweep = 0,
                claims = 0, stall_epoch = NULL, fallback = 0, sweep_epoch = 0 WHERE rel_path = ?
            """).run([.int(boundary), .int(Int64(generation)), .text(relativePath)])
            try db.prepare("DELETE FROM billing_scan WHERE rel_path = ?").run([.text(relativePath)])
        }
    }

    /// Deadlock fallback: the marker's next sweep claims ambiguous
    /// candidates greedily up to each bucket's unbilled calls.
    func armBillingFallback(relativePath: String) throws {
        try db.prepare("UPDATE billing_backfill SET fallback = 1, stall_epoch = NULL WHERE rel_path = ?")
            .run([.text(relativePath)])
    }

    /// Number of commits that resolved a billed amount (stall detection).
    func billingEpoch() throws -> Int64 {
        var out: Int64 = 0
        try db.prepare("SELECT value FROM meta WHERE key = 'billing_epoch'").query { out = Int64($0.text(0)) ?? 0 }
        return out
    }

    @discardableResult
    private func bumpBillingEpoch() throws -> Int64 {
        let next = TokenStat.saturatingAdd(try billingEpoch(), 1)
        try db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES('billing_epoch', ?)").run([.text(String(next))])
        return next
    }

    /// Records that billed amounts were resolved in these buckets (any log).
    private func markBillingChanged<S: Sequence>(_ groups: S, epoch: Int64) throws where S.Element == BillingGroup {
        let update = try db.prepare("""
        UPDATE billing_scan SET changed = ? WHERE quarter = ? AND provider = ? AND model = ? AND changed < ?
        """)
        for group in groups {
            try update.run([.int(epoch), .int(group.quarter), .text(group.provider), .text(group.model), .int(epoch)])
        }
    }

    /// A stalled marker may run again: a bucket it deferred was resolved
    /// after the epoch its stalled sweep observed.
    func billingMarkerWoken(relativePath: String, stallEpoch: Int64) throws -> Bool {
        var woken = false
        try db.prepare("SELECT 1 FROM billing_scan WHERE rel_path = ? AND changed > ? LIMIT 1")
            .query([.text(relativePath), .int(stallEpoch)]) { _ in woken = true }
        return woken
    }

    private func billingScan(_ relativePath: String) throws -> [BillingGroup: BillingScanCounts] {
        var out: [BillingGroup: BillingScanCounts] = [:]
        try db.prepare("SELECT quarter, provider, model, prev, pending, changed FROM billing_scan WHERE rel_path = ?")
            .query([.text(relativePath)]) { row in
                out[BillingGroup(quarter: row.int(0), provider: row.text(1), model: row.text(2))] =
                    BillingScanCounts(prev: row.int(3), pending: row.int(4), changed: row.int(5))
            }
        return out
    }

    private func writeBillingScan(_ scan: [BillingGroup: BillingScanCounts], relativePath: String) throws {
        guard !scan.isEmpty else { return }
        let upsert = try db.prepare("""
        INSERT OR REPLACE INTO billing_scan(rel_path, quarter, provider, model, prev, pending, changed)
        VALUES(?, ?, ?, ?, ?, ?, ?)
        """)
        for (group, counts) in scan {
            try upsert.run([.text(relativePath), .int(group.quarter), .text(group.provider), .text(group.model),
                            .int(counts.prev), .int(counts.pending), .int(counts.changed)])
        }
    }

    /// Tool names beyond the distinct-name bound fold into `other`.
    private func upsertTools(_ rows: [(quarter: Int64, tool: String, calls: Int64)]) throws {
        guard !rows.isEmpty else { return }
        var distinct = 0
        try db.prepare("SELECT COUNT(DISTINCT tool) FROM record_tools").query { distinct = Int($0.int(0)) }
        let exists = try db.prepare("SELECT 1 FROM record_tools WHERE tool = ? LIMIT 1")
        var known: [String: String] = [:]
        func resolve(_ name: String) throws -> String {
            if let mapped = known[name] { return mapped }
            var found = false
            try exists.query([.text(name)]) { _ in found = true }
            let mapped: String
            if found || name == Self.otherToolName {
                mapped = name
            } else if distinct < Self.maxDistinctTools - 1 {
                mapped = name
                distinct += 1
            } else {
                mapped = Self.otherToolName
            }
            known[name] = mapped
            return mapped
        }
        let upsert = try db.prepare("""
        INSERT INTO record_tools(quarter, tool, calls) VALUES(?, ?, ?)
        ON CONFLICT(quarter, tool) DO UPDATE SET calls = \(Self.saturatingAdd("calls"))
        """)
        for row in rows {
            try upsert.run([.int(row.quarter), .text(try resolve(row.tool)), .int(row.calls)])
        }
    }

    /// Quota-only commit used while the lane is paused at the receipt bound.
    /// Independent of cursors: "newer wins" upserts are idempotent, so
    /// re-applying the same snapshots after the lane resumes is a no-op.
    func applyQuotaSnapshots(_ quotas: [QuotaFact]) throws -> Int {
        guard !quotas.isEmpty else { return 0 }
        return try db.transaction { try upsertQuotas(quotas) }
    }

    /// Replaces a category only with a strictly newer observation.
    private func upsertQuotas(_ quotas: [QuotaFact]) throws -> Int {
        guard !quotas.isEmpty else { return 0 }
        let upsert = try db.prepare("""
        INSERT INTO quota_latest(category, entitlement, unlimited, remaining_pct, reset_at, observed_at)
        VALUES(?, ?, ?, ?, ?, ?)
        ON CONFLICT(category) DO UPDATE SET
            entitlement = excluded.entitlement, unlimited = excluded.unlimited,
            remaining_pct = excluded.remaining_pct, reset_at = excluded.reset_at,
            observed_at = excluded.observed_at
        WHERE excluded.observed_at > quota_latest.observed_at
        """)
        var updated = 0
        for quota in quotas {
            try upsert.run([
                .text(quota.category), .optional(quota.entitlementRequests),
                quota.isUnlimited.map { .bool($0) } ?? .null,
                quota.remainingPercentage.map { .double($0) } ?? .null,
                .optional(quota.resetDate), .double(quota.observedAt.timeIntervalSince1970)
            ])
            updated += db.changes
        }
        return updated
    }

    // MARK: - Reads

    /// Usage-record rows at quarter-hour granularity, optionally from a
    /// bucket on. Callers group with saturating Swift arithmetic.
    func recordUsage(sinceQuarter: Int64? = nil) throws -> [StoredRecordUsage] {
        let filter = sinceQuarter != nil ? "WHERE quarter >= ?" : ""
        var out: [StoredRecordUsage] = []
        try db.prepare("""
        SELECT quarter, session_key, provider, model, calls,
               input_sum, input_n, output_sum, output_n, cache_read_sum, cache_read_n,
               cache_write_sum, cache_write_n, reasoning_sum, reasoning_n, duration_sum, duration_n,
               timed_output_sum, timed_duration_sum, latest_at, billed_nano_sum, billed_n, billed_tokens_sum
        FROM record_usage \(filter)
        """).query(sinceQuarter.map { [.int($0)] } ?? []) { row in
            var counts = TokenCounts()
            counts.calls = row.int(4)
            counts.input = TokenStat(sum: row.int(5), known: row.int(6))
            counts.output = TokenStat(sum: row.int(7), known: row.int(8))
            counts.cacheRead = TokenStat(sum: row.int(9), known: row.int(10))
            counts.cacheWrite = TokenStat(sum: row.int(11), known: row.int(12))
            counts.reasoning = TokenStat(sum: row.int(13), known: row.int(14))
            counts.durationMs = TokenStat(sum: row.int(15), known: row.int(16))
            counts.timedOutput = row.int(17)
            counts.timedDurationMs = row.int(18)
            counts.billedNanoAiu = max(0, row.int(20))
            counts.billedCalls = min(max(0, row.int(21)), counts.calls)
            counts.billedTokens = max(0, row.int(22))
            out.append(StoredRecordUsage(
                quarter: row.int(0), sessionKey: row.text(1), provider: row.text(2), model: row.text(3),
                counts: counts, latestAt: row.date(19)
            ))
        }
        return out
    }

    func recordTools(sinceQuarter: Int64? = nil) throws -> [(quarter: Int64, tool: String, calls: Int64)] {
        let filter = sinceQuarter != nil ? "WHERE quarter >= ?" : ""
        var out: [(quarter: Int64, tool: String, calls: Int64)] = []
        try db.prepare("SELECT quarter, tool, calls FROM record_tools \(filter)")
            .query(sinceQuarter.map { [.int($0)] } ?? []) { row in
                out.append((row.int(0), row.text(1), row.int(2)))
            }
        return out
    }

    func earliestRecordQuarter() throws -> Int64? {
        var out: Int64?
        try db.prepare("SELECT MIN(quarter) FROM record_usage").query { out = $0.optionalInt(0) }
        return out
    }

    func latestQuotas() throws -> [QuotaCategorySnapshot] {
        var out: [QuotaCategorySnapshot] = []
        try db.prepare("""
        SELECT category, entitlement, unlimited, remaining_pct, reset_at, observed_at FROM quota_latest
        """).query { row in
            out.append(QuotaCategorySnapshot(
                category: row.text(0),
                entitlementRequests: row.optionalInt(1),
                isUnlimited: row.optionalInt(2).map { $0 != 0 },
                remainingPercentage: row.isNull(3) ? nil : row.double(3),
                resetDate: row.date(4),
                observedAt: Date(timeIntervalSince1970: row.double(5))
            ))
        }
        return out
    }
}
