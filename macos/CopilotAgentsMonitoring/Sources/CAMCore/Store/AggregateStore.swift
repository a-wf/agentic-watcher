import Darwin
import Foundation

/// Where aggregate history and cursors live.
public enum StoreLocation: Sendable, Equatable {
    /// `~/Library/Application Support/CopilotAgentsMonitoring/history.sqlite`
    /// (directory `0700`, file `0600`).
    case applicationSupport
    /// Explicit directory (tests use a disposable temporary directory).
    case directory(URL)
    /// Nothing written to disk; history ends with the process.
    case inMemory
}

struct CursorKey: Hashable {
    let kind: SourceKind
    let relativePath: String
}

/// Rows read back for snapshot building. Content-free by construction.
struct StoredSession {
    let key: String
    let firstEventAt: Date?
    let lastEventAt: Date?
    let records: Int64
    let latestSelectedModel: String?
    let shutdownRecords: Int64
    let lastShutdownAt: Date?
    let summaryAt: Date?
    let summaryRecords: Int64
}

struct StoredInvocation {
    let key: InvocationKey
    let agentName: String?
    let displayName: String?
    let model: String?
    let startRecordModel: String?
    let startSelectionOrigin: ModelSelectionOrigin?
    /// A start record was captured for this row (fields may still be absent);
    /// false for rows whose start was never read by a provenance-aware build.
    let startMetadataObserved: Bool
    let starts: Int64
    let completions: Int64
    let failures: Int64
    let startedAt: Date?
    let endedAt: Date?
    let selfReportedTotalTokens: Int64?
    let durationMs: Int64?
}

struct StoredUsage {
    let hourBucket: Int64?
    let sessionKey: String
    let model: String
    let basis: UsageBasis
    let totals: UsageTotals
}

/// Persistent aggregate history and source cursors.
///
/// Persists **only**: normalized per-session aggregates (timestamps, record
/// counts, observed model IDs, agent names), per-invocation lifecycle counts
/// keyed by a one-way digest of the source tool-call ID, hourly per-call
/// token sums by basis, latest session-summary token counts, and cursors
/// (identity, offset, head digest, diagnostic counters). The usage-record
/// lane adds quarter-hour token/tool sums, latest quota snapshots, its own
/// cursors and hashed (8-byte) usage-identity receipts; v6 adds per-row
/// Copilot billed sums (nano-AIU, billed call/token counts), a per-receipt
/// billing-resolved flag and billing backfill progress markers; v7 adds
/// main-session lifecycle timestamps/flags and upgrade backfill checkpoints
/// (`LifecycleStore.swift`). Follow-up state
/// (schema v5, `FollowUpStore.swift`) adds per-agent digests, invocation
/// links, evidence/close times and upgrade markers. It never stores raw
/// events, payloads, descriptions, titles, assignments, paths outside the
/// root-relative cursor key, or raw source identifiers other than session
/// directory names / explicit OTel session keys.
final class AggregateStore {
    /// v4 adds the usage-record lane tables (see `TokenUsageStore.swift`);
    /// v5 adds the follow-up sub-agent tables (see `FollowUpStore.swift`);
    /// v6 adds Copilot billing columns (`record_usage.billed_*`,
    /// `usage_receipts.billing`) and the `billing_backfill` markers;
    /// v7 adds main-session lifecycle evidence (`session_lifecycle`) and the
    /// `lifecycle_backfill` checkpoints (see `LifecycleStore.swift`).
    ///
    /// Start-record model selection metadata is deliberately **not** a
    /// version bump: released v7 builds reset any unknown version (`dropAll`),
    /// so a bump would wipe history on downgrade. It is added as nullable
    /// `invocations` columns (`addInvocationMetadataColumns`) that every v7
    /// statement ignores: v7 creates `invocations` with `IF NOT EXISTS`,
    /// writes it only through an explicit-column UPSERT whose conflict branch
    /// assigns its own columns, reads it with an explicit column list, and
    /// deletes whole rows (prune by session, Reset history). A v7-written row
    /// therefore keeps the defaults (metadata not observed) or the values a
    /// newer build already stored for that same key.
    static let schemaVersion = "7"
    /// Older layouts upgraded in place (non-destructively) by `migrate()`.
    /// Any other stored version is an unknown layout and is reset.
    static let upgradableVersions: Set<String> = ["3", "4", "5", "6"]
    static let directoryName = "CopilotAgentsMonitoring"
    static let fileName = "history.sqlite"

    let isPersistent: Bool
    let db: SQLiteDatabase
    /// Cached `COUNT(*)` of `usage_receipts`; `nil` = recount on next use.
    /// Invalidated by prune/reset and after a failed lane commit.
    var cachedReceiptCount: Int?

    init(location: StoreLocation) throws {
        switch location {
        case .inMemory:
            db = try SQLiteDatabase(path: nil)
            isPersistent = false
        case .applicationSupport:
            let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let directory = base.appendingPathComponent(Self.directoryName, isDirectory: true)
            db = try Self.openFile(in: directory)
            isPersistent = true
        case .directory(let directory):
            db = try Self.openFile(in: directory)
            isPersistent = true
        }
        try migrate()
    }

    private static func openFile(in directory: URL) throws -> SQLiteDatabase {
        try prepareDirectory(directory)
        let path = directory.appendingPathComponent(fileName).path
        var info = stat()
        if lstat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFREG {
            throw SQLiteError(code: -1, message: "store path is not a regular file")
        }
        let database = try SQLiteDatabase(path: path)
        chmod(path, 0o600)
        return database
    }

    /// Creates the app-owned directory with `0700`, refusing a symlink.
    /// Also used for the model-pricing cache (`ModelPricingCache`).
    static func prepareDirectory(_ directory: URL) throws {
        let path = directory.path
        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw SQLiteError(code: -1, message: "store directory is not a directory")
            }
        } else {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        chmod(path, 0o700)
    }

    // MARK: - Schema

    private func migrate() throws {
        try db.execute("PRAGMA foreign_keys = OFF; PRAGMA journal_mode = DELETE; PRAGMA synchronous = NORMAL;")
        try db.execute("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        var version: String?
        try db.prepare("SELECT value FROM meta WHERE key = 'schema_version'").query { version = $0.text(0) }
        if let version, version != Self.schemaVersion, !Self.upgradableVersions.contains(version) {
            // Unknown layout (e.g. a newer build): aggregates are derived data,
            // so start over rather than misreading them.
            try dropAll()
        }
        // One transaction: a known older layout (v3–v6) keeps every
        // existing aggregate and cursor (all older statements are `IF NOT
        // EXISTS` no-ops, v6 columns and the v7-compatible start-metadata
        // columns are added with `ADD COLUMN`) and gains
        // the newer tables/columns, the upgrade markers and the version bump
        // atomically; a crash leaves the older store intact for the next
        // attempt.
        let upgradingFrom = version.flatMap { $0 != Self.schemaVersion && Self.upgradableVersions.contains($0) ? $0 : nil }
        try db.transaction {
            try createCoreTables()
            try addInvocationMetadataColumns()
            try createTokenTables()
            try createFollowUpTables()
            try createLifecycleTables()
            // Cursors of an upgraded store already passed historical
            // follow-up signals (before v5), Copilot billed amounts (before
            // v6) and main-session lifecycle records (before v7); markers
            // allow bounded, signal-/billing-/lifecycle-only re-reads that
            // never count records or usage again.
            if let from = upgradingFrom {
                if from == "3" || from == "4" { try seedFollowUpBootstrap() }
                if from != "6" { try seedBillingBackfill() }
                try seedLifecycleBackfill(now: Date())
            }
            try db.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', '\(Self.schemaVersion)')")
        }
    }

    /// Add nullable provenance without rewriting existing invocation rows.
    /// The flag distinguishes a captured start with missing fields from an
    /// older row for which this metadata was never read. Runs on every open
    /// (idempotent): a store created or reset by a v7 build is still version
    /// "7" and may lack the columns. Rows inserted by a v7 build get the
    /// defaults (not observed → unknown); its updates never touch them.
    private func addInvocationMetadataColumns() throws {
        for (column, definition) in [
            ("start_metadata_observed", "INTEGER NOT NULL DEFAULT 0"),
            ("start_record_model", "TEXT"),
            ("start_selection_origin", "TEXT")
        ] {
            var exists = false
            try db.prepare("SELECT 1 FROM pragma_table_info('invocations') WHERE name = ?")
                .query([.text(column)]) { _ in exists = true }
            if !exists { try db.execute("ALTER TABLE invocations ADD COLUMN \(column) \(definition)") }
        }
    }

    private func createCoreTables() throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS cursors(
            source_kind TEXT NOT NULL, rel_path TEXT NOT NULL,
            generation INTEGER NOT NULL, device INTEGER NOT NULL, inode INTEGER NOT NULL,
            offset INTEGER NOT NULL, size_at_commit INTEGER NOT NULL,
            head_length INTEGER NOT NULL, head_digest TEXT NOT NULL, in_oversize INTEGER NOT NULL,
            generation_resets INTEGER NOT NULL DEFAULT 0,
            change_time_ns INTEGER NOT NULL DEFAULT 0,
            record_boundary INTEGER NOT NULL DEFAULT 0,
            tail_length INTEGER NOT NULL DEFAULT 0, tail_digest TEXT NOT NULL DEFAULT '',
            c_records INTEGER NOT NULL DEFAULT 0, c_recognized INTEGER NOT NULL DEFAULT 0,
            c_blank INTEGER NOT NULL DEFAULT 0, c_malformed INTEGER NOT NULL DEFAULT 0,
            c_non_object INTEGER NOT NULL DEFAULT 0, c_oversize INTEGER NOT NULL DEFAULT 0,
            c_unrecognized INTEGER NOT NULL DEFAULT 0, c_lifecycle INTEGER NOT NULL DEFAULT 0,
            c_usage INTEGER NOT NULL DEFAULT 0, c_missing_id INTEGER NOT NULL DEFAULT 0,
            c_non_chat_usage INTEGER NOT NULL DEFAULT 0, c_duplicates INTEGER NOT NULL DEFAULT 0,
            c_ignored_telemetry INTEGER NOT NULL DEFAULT 0, c_capped INTEGER NOT NULL DEFAULT 0,
            committed_at REAL NOT NULL, last_seen_at REAL NOT NULL,
            PRIMARY KEY(source_kind, rel_path));
        CREATE TABLE IF NOT EXISTS sessions(
            session_key TEXT PRIMARY KEY,
            first_event_at REAL, last_event_at REAL,
            records INTEGER NOT NULL DEFAULT 0,
            latest_model TEXT,
            shutdown_records INTEGER NOT NULL DEFAULT 0, last_shutdown_at REAL,
            summary_at REAL, summary_records INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS session_models(
            session_key TEXT NOT NULL, model TEXT NOT NULL, evidence TEXT NOT NULL, last_at REAL,
            PRIMARY KEY(session_key, model, evidence));
        CREATE TABLE IF NOT EXISTS invocations(
            session_key TEXT NOT NULL, call_digest TEXT NOT NULL,
            agent_name TEXT, display_name TEXT, model TEXT,
            starts INTEGER NOT NULL DEFAULT 0, completions INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0,
            started_at REAL, ended_at REAL,
            self_total_tokens INTEGER, duration_ms INTEGER,
            updated_at REAL NOT NULL,
            PRIMARY KEY(session_key, call_digest));
        CREATE TABLE IF NOT EXISTS usage_hourly(
            hour_bucket INTEGER NOT NULL, session_key TEXT NOT NULL, model TEXT NOT NULL, basis TEXT NOT NULL,
            facts INTEGER NOT NULL DEFAULT 0,
            input_sum INTEGER NOT NULL DEFAULT 0, input_n INTEGER NOT NULL DEFAULT 0,
            output_sum INTEGER NOT NULL DEFAULT 0, output_n INTEGER NOT NULL DEFAULT 0,
            cache_read_sum INTEGER NOT NULL DEFAULT 0, cache_read_n INTEGER NOT NULL DEFAULT 0,
            cache_write_sum INTEGER NOT NULL DEFAULT 0, cache_write_n INTEGER NOT NULL DEFAULT 0,
            reasoning_sum INTEGER NOT NULL DEFAULT 0, reasoning_n INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(hour_bucket, session_key, model, basis));
        CREATE INDEX IF NOT EXISTS usage_by_session ON usage_hourly(session_key);
        CREATE TABLE IF NOT EXISTS session_summaries(
            session_key TEXT NOT NULL, model TEXT NOT NULL,
            input INTEGER, output INTEGER, cache_read INTEGER, cache_write INTEGER, reasoning INTEGER,
            PRIMARY KEY(session_key, model));
        """)
    }

    private func dropAll() throws {
        try db.execute("""
        DROP TABLE IF EXISTS cursors; DROP TABLE IF EXISTS sessions; DROP TABLE IF EXISTS session_models;
        DROP TABLE IF EXISTS invocations; DROP TABLE IF EXISTS usage_hourly; DROP TABLE IF EXISTS session_summaries;
        \(Self.tokenTableNames.map { "DROP TABLE IF EXISTS \($0);" }.joined(separator: " "))
        \(Self.followUpTableNames.map { "DROP TABLE IF EXISTS \($0);" }.joined(separator: " "))
        \(Self.lifecycleTableNames.map { "DROP TABLE IF EXISTS \($0);" }.joined(separator: " "))
        DELETE FROM meta;
        """)
        cachedReceiptCount = nil
    }

    /// Deletes all aggregate history and cursors (next pass re-backfills
    /// within the window). Source files are untouched.
    func resetAll() throws {
        try db.transaction {
            try db.execute("""
            DELETE FROM cursors; DELETE FROM sessions; DELETE FROM session_models;
            DELETE FROM invocations; DELETE FROM usage_hourly; DELETE FROM session_summaries;
            \(Self.tokenTableNames.map { "DELETE FROM \($0);" }.joined(separator: " "))
            \(Self.followUpTableNames.map { "DELETE FROM \($0);" }.joined(separator: " "))
            \(Self.lifecycleTableNames.map { "DELETE FROM \($0);" }.joined(separator: " "))
            """)
        }
        cachedReceiptCount = nil
        try? db.execute("VACUUM")
    }

    // MARK: - Cursors

    func loadCursors() throws -> [CursorKey: SourceCursor] {
        var out: [CursorKey: SourceCursor] = [:]
        let sql = """
        SELECT source_kind, rel_path, generation, device, inode, offset, size_at_commit, head_length, head_digest,
               in_oversize, generation_resets, c_records, c_recognized, c_blank, c_malformed, c_non_object,
               c_oversize, c_unrecognized, c_lifecycle, c_usage, c_missing_id, c_non_chat_usage, c_duplicates,
               c_ignored_telemetry, change_time_ns, tail_length, tail_digest, c_capped, record_boundary
        FROM cursors
        """
        try db.prepare(sql).query { row in
            guard let kind = SourceKind(rawValue: row.text(0)) else { return }
            var counters = SourceCounters()
            counters.records = Int(row.int(11))
            counters.recognized = Int(row.int(12))
            counters.blank = Int(row.int(13))
            counters.malformed = Int(row.int(14))
            counters.nonObject = Int(row.int(15))
            counters.oversize = Int(row.int(16))
            counters.unrecognized = Int(row.int(17))
            counters.lifecycle = Int(row.int(18))
            counters.usageFacts = Int(row.int(19))
            counters.missingIdentifier = Int(row.int(20))
            counters.nonChatUsageIgnored = Int(row.int(21))
            counters.duplicates = Int(row.int(22))
            counters.ignoredTelemetry = Int(row.int(23))
            counters.cappedRecords = Int(row.int(27))
            var cursor = SourceCursor(
                generation: Int(row.int(2)),
                identity: FileIdentity(device: row.int(3), inode: UInt64(bitPattern: row.int(4))),
                offset: row.int(5),
                sizeAtCommit: row.int(6),
                headLength: Int(row.int(7)),
                headDigest: row.text(8),
                inOversizeRecord: row.int(9) != 0,
                counters: counters,
                generationResets: Int(row.int(10))
            )
            cursor.changeTimeNanos = row.int(24)
            cursor.tailLength = Int(row.int(25))
            cursor.tailDigest = row.text(26)
            cursor.recordBoundary = row.int(28)
            out[CursorKey(kind: kind, relativePath: row.text(1))] = cursor
        }
        return out
    }

    func markSeen(_ keys: [CursorKey], at date: Date) throws {
        guard !keys.isEmpty else { return }
        try db.transaction {
            let statement = try db.prepare("UPDATE cursors SET last_seen_at = ? WHERE source_kind = ? AND rel_path = ?")
            for key in keys {
                try statement.run([.double(date.timeIntervalSince1970), .text(key.kind.rawValue), .text(key.relativePath)])
            }
        }
    }

    // MARK: - Atomic commit

    /// Applies `delta` and advances `cursor` in one transaction, so a crash
    /// either keeps both or neither (replay from the previous cursor).
    /// - Parameter lifecycleReadFromStartSessionKey: set when a session-event
    ///   slice starts at offset 0 of its generation; marks that session's
    ///   lifecycle reconstruction complete and drops any obsolete upgrade
    ///   checkpoint in the same transaction.
    func commit(
        delta: IngestDelta, cursor: SourceCursor, key: CursorKey, at now: Date,
        lifecycleReadFromStartSessionKey: String? = nil
    ) throws {
        try db.transaction {
            if let sessionKey = lifecycleReadFromStartSessionKey {
                try markLifecycleReadFromStart(sessionKey: sessionKey, relativePath: key.relativePath, now: now)
            }
            try applyLifecycle(delta.lifecycle, now: now)
            try applySessions(delta, now: now)
            try applyInvocations(delta, now: now)
            try applyUsage(delta)
            try applySummaries(delta)
            try applyFollowUps(delta, now: now)
            try writeCursor(cursor, key: key, now: now)
        }
    }

    private func applySessions(_ delta: IngestDelta, now: Date) throws {
        guard !delta.sessions.isEmpty else { return }
        let upsert = try db.prepare("""
        INSERT INTO sessions(session_key, first_event_at, last_event_at, records, latest_model,
                             shutdown_records, last_shutdown_at, updated_at)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(session_key) DO UPDATE SET
            first_event_at = COALESCE(MIN(first_event_at, excluded.first_event_at), first_event_at, excluded.first_event_at),
            last_event_at = COALESCE(MAX(last_event_at, excluded.last_event_at), last_event_at, excluded.last_event_at),
            records = records + excluded.records,
            latest_model = COALESCE(excluded.latest_model, latest_model),
            shutdown_records = shutdown_records + excluded.shutdown_records,
            last_shutdown_at = COALESCE(MAX(last_shutdown_at, excluded.last_shutdown_at), last_shutdown_at, excluded.last_shutdown_at),
            updated_at = excluded.updated_at
        """)
        let model = try db.prepare("""
        INSERT INTO session_models(session_key, model, evidence, last_at) VALUES(?, ?, ?, ?)
        ON CONFLICT(session_key, model, evidence) DO UPDATE SET
            last_at = COALESCE(MAX(last_at, excluded.last_at), last_at, excluded.last_at)
        """)
        for (key, session) in delta.sessions {
            try upsert.run([
                .text(key), .optional(session.firstEventAt), .optional(session.lastEventAt),
                .int(Int64(session.records)), .optional(session.latestSelectedModel),
                .int(Int64(session.shutdownRecords)), .optional(session.lastShutdownAt),
                .double(now.timeIntervalSince1970)
            ])
            for (evidence, date) in session.models {
                try model.run([.text(key), .text(evidence.model), .text(evidence.evidence.rawValue), .optional(date)])
            }
        }
    }

    private func applyInvocations(_ delta: IngestDelta, now: Date) throws {
        guard !delta.invocations.isEmpty else { return }
        let upsert = try db.prepare("""
        INSERT INTO invocations(session_key, call_digest, agent_name, display_name, model, starts, completions, failures,
                                started_at, ended_at, self_total_tokens, duration_ms, updated_at,
                                start_metadata_observed, start_record_model, start_selection_origin)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(session_key, call_digest) DO UPDATE SET
            agent_name = COALESCE(agent_name, excluded.agent_name),
            display_name = COALESCE(display_name, excluded.display_name),
            model = COALESCE(?, model, excluded.model),
            starts = starts + excluded.starts,
            completions = completions + excluded.completions,
            failures = failures + excluded.failures,
            started_at = COALESCE(MIN(started_at, excluded.started_at), started_at, excluded.started_at),
            ended_at = COALESCE(MAX(ended_at, excluded.ended_at), ended_at, excluded.ended_at),
            self_total_tokens = COALESCE(excluded.self_total_tokens, self_total_tokens),
            duration_ms = COALESCE(excluded.duration_ms, duration_ms),
            start_record_model = CASE WHEN start_metadata_observed = 0 AND excluded.start_metadata_observed = 1
                                      THEN excluded.start_record_model ELSE start_record_model END,
            start_selection_origin = CASE WHEN start_metadata_observed = 0 AND excluded.start_metadata_observed = 1
                                          THEN excluded.start_selection_origin ELSE start_selection_origin END,
            start_metadata_observed = MAX(start_metadata_observed, excluded.start_metadata_observed),
            updated_at = excluded.updated_at
        """)
        // `InvocationDelta.spawnObserved` is per-run evidence and is
        // deliberately not persisted (see TransientDetailCache).
        // INSERT prefers a valid terminal model to the start fallback.
        // On conflict, only a valid terminal model can replace a known model;
        // starts merely fill NULL, even when late/replayed. A model-less
        // terminal therefore neither clears nor promotes a start fallback.
        for (key, invocation) in delta.invocations {
            try upsert.run([
                .text(key.sessionKey), .text(key.callDigest),
                .optional(invocation.agentName), .optional(invocation.displayName),
                .optional(invocation.model ?? invocation.startedModel),
                .int(Int64(invocation.starts)), .int(Int64(invocation.completions)), .int(Int64(invocation.failures)),
                .optional(invocation.startedAt), .optional(invocation.endedAt),
                .optional(invocation.selfReportedTotalTokens), .optional(invocation.durationMs),
                .double(now.timeIntervalSince1970),
                .int(invocation.startMetadataObserved ? 1 : 0),
                .optional(invocation.startRecordModel), .optional(invocation.startSelectionOrigin?.rawValue),
                .optional(invocation.model)
            ])
        }
    }

    private func applyUsage(_ delta: IngestDelta) throws {
        guard !delta.usage.isEmpty else { return }
        // Sums saturate at Int64.max rather than overflow (see saturatingAdd).
        let upsert = try db.prepare("""
        INSERT INTO usage_hourly(hour_bucket, session_key, model, basis, facts,
            input_sum, input_n, output_sum, output_n, cache_read_sum, cache_read_n,
            cache_write_sum, cache_write_n, reasoning_sum, reasoning_n)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(hour_bucket, session_key, model, basis) DO UPDATE SET
            facts = \(Self.saturatingAdd("facts")),
            input_sum = \(Self.saturatingAdd("input_sum")),
            input_n = \(Self.saturatingAdd("input_n")),
            output_sum = \(Self.saturatingAdd("output_sum")),
            output_n = \(Self.saturatingAdd("output_n")),
            cache_read_sum = \(Self.saturatingAdd("cache_read_sum")),
            cache_read_n = \(Self.saturatingAdd("cache_read_n")),
            cache_write_sum = \(Self.saturatingAdd("cache_write_sum")),
            cache_write_n = \(Self.saturatingAdd("cache_write_n")),
            reasoning_sum = \(Self.saturatingAdd("reasoning_sum")),
            reasoning_n = \(Self.saturatingAdd("reasoning_n"))
        """)
        for (key, totals) in delta.usage {
            try upsert.run([
                .int(key.hourBucket), .text(key.sessionKey), .text(key.model), .text(key.basis.rawValue),
                .int(totals.facts),
                .int(totals.input.sum), .int(totals.input.known),
                .int(totals.output.sum), .int(totals.output.known),
                .int(totals.cacheRead.sum), .int(totals.cacheRead.known),
                .int(totals.cacheWrite.sum), .int(totals.cacheWrite.known),
                .int(totals.reasoning.sum), .int(totals.reasoning.known)
            ])
        }
    }

    private func applySummaries(_ delta: IngestDelta) throws {
        guard !delta.sessionSummaries.isEmpty else { return }
        let clear = try db.prepare("DELETE FROM session_summaries WHERE session_key = ?")
        let insert = try db.prepare("""
        INSERT INTO session_summaries(session_key, model, input, output, cache_read, cache_write, reasoning)
        VALUES(?, ?, ?, ?, ?, ?, ?)
        """)
        let meta = try db.prepare("""
        UPDATE sessions SET summary_at = COALESCE(?, summary_at), summary_records = summary_records + ? WHERE session_key = ?
        """)
        for (sessionKey, summary) in delta.sessionSummaries {
            try clear.run([.text(sessionKey)])
            for (model, totals) in summary.models {
                func value(_ stat: TokenStat) -> SQLiteValue { stat.isUnknown ? .null : .int(stat.sum) }
                try insert.run([
                    .text(sessionKey), .text(model),
                    value(totals.input), value(totals.output), value(totals.cacheRead),
                    value(totals.cacheWrite), value(totals.reasoning)
                ])
            }
            try meta.run([.optional(summary.observedAt), .int(Int64(summary.summaryRecords)), .text(sessionKey)])
        }
    }

    private func writeCursor(_ cursor: SourceCursor, key: CursorKey, now: Date) throws {
        let c = cursor.counters
        try db.prepare("""
        INSERT OR REPLACE INTO cursors(source_kind, rel_path, generation, device, inode, offset, size_at_commit,
            head_length, head_digest, in_oversize, generation_resets,
            c_records, c_recognized, c_blank, c_malformed, c_non_object, c_oversize, c_unrecognized,
            c_lifecycle, c_usage, c_missing_id, c_non_chat_usage, c_duplicates, c_ignored_telemetry,
            change_time_ns, tail_length, tail_digest, c_capped, record_boundary, committed_at, last_seen_at)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """).run([
            .text(key.kind.rawValue), .text(key.relativePath), .int(Int64(cursor.generation)),
            .int(cursor.identity.device), .int(Int64(bitPattern: cursor.identity.inode)),
            .int(cursor.offset), .int(cursor.sizeAtCommit), .int(Int64(cursor.headLength)), .text(cursor.headDigest),
            .bool(cursor.inOversizeRecord), .int(Int64(cursor.generationResets)),
            .int(Int64(c.records)), .int(Int64(c.recognized)), .int(Int64(c.blank)), .int(Int64(c.malformed)),
            .int(Int64(c.nonObject)), .int(Int64(c.oversize)), .int(Int64(c.unrecognized)),
            .int(Int64(c.lifecycle)), .int(Int64(c.usageFacts)), .int(Int64(c.missingIdentifier)),
            .int(Int64(c.nonChatUsageIgnored)), .int(Int64(c.duplicates)), .int(Int64(c.ignoredTelemetry)),
            .int(cursor.changeTimeNanos), .int(Int64(cursor.tailLength)), .text(cursor.tailDigest),
            .int(Int64(c.cappedRecords)), .int(cursor.recordBoundary),
            .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970)
        ])
    }

    // MARK: - Retention

    /// Removes aggregate history older than `retentionDays` and cursors for
    /// files not seen for that long.
    /// - Parameter cursorKinds: kinds whose stale cursors may be dropped. The
    ///   collector passes only kinds whose directory listing was complete in
    ///   the current pass, so a file merely missed because of the listing
    ///   limit (or an unavailable root) keeps its cursor and is never re-read
    ///   from offset 0.
    func prune(retentionDays: Int, now: Date, cursorKinds: Set<SourceKind> = Set(SourceKind.allCases)) throws {
        let cutoff = now.addingTimeInterval(-TimeInterval(retentionDays) * 86_400)
        let cutoffSeconds = cutoff.timeIntervalSince1970
        let cutoffBucket = UsageKey.bucket(for: cutoff)
        try db.transaction {
            let stale = "SELECT session_key FROM sessions WHERE COALESCE(last_event_at, updated_at) < ?"
            try db.prepare("DELETE FROM usage_hourly WHERE hour_bucket >= 0 AND hour_bucket < ?").run([.int(cutoffBucket)])
            try db.prepare("DELETE FROM usage_hourly WHERE session_key IN (\(stale))").run([.double(cutoffSeconds)])
            try db.prepare("DELETE FROM invocations WHERE session_key IN (\(stale))").run([.double(cutoffSeconds)])
            try db.prepare("DELETE FROM session_models WHERE session_key IN (\(stale))").run([.double(cutoffSeconds)])
            try db.prepare("DELETE FROM session_summaries WHERE session_key IN (\(stale))").run([.double(cutoffSeconds)])
            try pruneFollowUpTables(cutoffSeconds: cutoffSeconds, staleSessionsSQL: stale)
            try pruneLifecycleTables(cutoffSeconds: cutoffSeconds, staleSessionsSQL: stale)
            try db.prepare("DELETE FROM sessions WHERE COALESCE(last_event_at, updated_at) < ?").run([.double(cutoffSeconds)])
            let cursorStatement = try db.prepare("DELETE FROM cursors WHERE last_seen_at < ? AND source_kind = ?")
            for kind in cursorKinds {
                try cursorStatement.run([.double(cutoffSeconds), .text(kind.rawValue)])
            }
            try pruneFollowUpBootstrap()
            try pruneLifecycleBackfill(now: now)
            try pruneTokenTables(cutoff: cutoff, pruneLaneCursors: cursorKinds.contains(.sessionEvents))
        }
        cachedReceiptCount = nil
    }

    // MARK: - Reads

    func sessions() throws -> [StoredSession] {
        var out: [StoredSession] = []
        try db.prepare("""
        SELECT session_key, first_event_at, last_event_at, records, latest_model,
               shutdown_records, last_shutdown_at, summary_at, summary_records
        FROM sessions
        """).query { row in
            out.append(StoredSession(
                key: row.text(0), firstEventAt: row.date(1), lastEventAt: row.date(2), records: row.int(3),
                latestSelectedModel: row.optionalText(4), shutdownRecords: row.int(5), lastShutdownAt: row.date(6),
                summaryAt: row.date(7), summaryRecords: row.int(8)
            ))
        }
        return out
    }

    func sessionModels() throws -> [String: [(model: String, evidence: ModelEvidence, lastAt: Date?)]] {
        var out: [String: [(model: String, evidence: ModelEvidence, lastAt: Date?)]] = [:]
        try db.prepare("SELECT session_key, model, evidence, last_at FROM session_models").query { row in
            guard let evidence = ModelEvidence(rawValue: row.text(2)) else { return }
            out[row.text(0), default: []].append((row.text(1), evidence, row.date(3)))
        }
        return out
    }

    func invocations() throws -> [StoredInvocation] {
        var out: [StoredInvocation] = []
        try db.prepare("""
        SELECT session_key, call_digest, agent_name, display_name, model, starts, completions, failures,
               started_at, ended_at, self_total_tokens, duration_ms, start_record_model, start_selection_origin,
               start_metadata_observed
        FROM invocations ORDER BY session_key, COALESCE(started_at, ended_at), rowid
        """).query { row in
            out.append(StoredInvocation(
                key: InvocationKey(sessionKey: row.text(0), callDigest: row.text(1)),
                agentName: row.optionalText(2), displayName: row.optionalText(3), model: row.optionalText(4),
                startRecordModel: row.optionalText(12),
                startSelectionOrigin: row.optionalText(13).map { ModelSelectionOrigin(rawValue: $0) ?? .unknown },
                startMetadataObserved: row.int(14) != 0,
                starts: row.int(5), completions: row.int(6), failures: row.int(7),
                startedAt: row.date(8), endedAt: row.date(9),
                selfReportedTotalTokens: row.optionalInt(10), durationMs: row.optionalInt(11)
            ))
        }
        return out
    }

    /// SQL for `column + excluded.column`, saturating at Int64.max.
    ///
    /// SQLite evaluates an overflowing integer `+` as REAL; comparing in
    /// integer space first keeps every stored value an exact INTEGER.
    static func saturatingAdd(_ column: String) -> String {
        "CASE WHEN excluded.\(column) > 9223372036854775807 - \(column) " +
        "THEN 9223372036854775807 ELSE \(column) + excluded.\(column) END"
    }

    /// Per-call usage grouped by session/model/basis over all retained time,
    /// or by hour bucket when `byHour` is set.
    ///
    /// Grouping is done in Swift with saturating Int64 arithmetic: SQLite
    /// `SUM()` raises on overflow and `TOTAL()` is a lossy float, either of
    /// which would misreport a saturated aggregate.
    func usage(sinceBucket: Int64? = nil, byHour: Bool = false) throws -> [StoredUsage] {
        let filter = sinceBucket != nil ? "WHERE hour_bucket >= ?" : ""
        let sql = """
        SELECT hour_bucket, session_key, model, basis, facts,
               input_sum, input_n, output_sum, output_n, cache_read_sum, cache_read_n,
               cache_write_sum, cache_write_n, reasoning_sum, reasoning_n
        FROM usage_hourly \(filter)
        """
        struct GroupKey: Hashable {
            let hour: Int64?
            let session: String
            let model: String
            let basis: UsageBasis
        }
        var groups: [GroupKey: UsageTotals] = [:]
        var order: [GroupKey] = []
        let values: [SQLiteValue] = sinceBucket.map { [.int($0)] } ?? []
        try db.prepare(sql).query(values) { row in
            guard let basis = UsageBasis(rawValue: row.text(3)) else { return }
            var totals = UsageTotals()
            totals.facts = row.int(4)
            totals.input = TokenStat(sum: row.int(5), known: row.int(6))
            totals.output = TokenStat(sum: row.int(7), known: row.int(8))
            totals.cacheRead = TokenStat(sum: row.int(9), known: row.int(10))
            totals.cacheWrite = TokenStat(sum: row.int(11), known: row.int(12))
            totals.reasoning = TokenStat(sum: row.int(13), known: row.int(14))
            let key = GroupKey(hour: byHour ? row.int(0) : nil, session: row.text(1), model: row.text(2), basis: basis)
            if groups[key] == nil { order.append(key) }
            groups[key, default: UsageTotals()].merge(totals)
        }
        return order.map { key in
            StoredUsage(hourBucket: key.hour, sessionKey: key.session, model: key.model, basis: key.basis, totals: groups[key]!)
        }
    }

    func sessionSummaries() throws -> [String: [(model: String, totals: UsageTotals)]] {
        var out: [String: [(model: String, totals: UsageTotals)]] = [:]
        try db.prepare("""
        SELECT session_key, model, input, output, cache_read, cache_write, reasoning FROM session_summaries
        """).query { row in
            var totals = UsageTotals()
            totals.facts = 1
            totals.input.add(row.optionalInt(2))
            totals.output.add(row.optionalInt(3))
            totals.cacheRead.add(row.optionalInt(4))
            totals.cacheWrite.add(row.optionalInt(5))
            totals.reasoning.add(row.optionalInt(6))
            out[row.text(0), default: []].append((row.text(1), totals))
        }
        return out
    }
}
