import Foundation

/// Rows read back for main-session lifecycle evidence (schema v7).
struct StoredLifecycle: Equatable {
    var evidence: MainLifecycleEvidence
    /// Pre-v7 bytes of the session log have not (yet) been reconstructed.
    var incomplete: Bool
    /// A backfill marker for the session is still pending.
    var backfillPending: Bool
}

/// One v7 upgrade backfill checkpoint: the prefix `[0, boundary)` of a
/// session log that the existing lane had already read before lifecycle
/// evidence existed, plus the source identity/digests it had then.
struct LifecycleBackfillMarker: Equatable {
    let relativePath: String
    let sessionKey: String
    let boundary: Int64
    let generation: Int
    let identity: FileIdentity
    let headLength: Int
    let headDigest: String
    let tailOffset: Int64
    let tailLength: Int
    let tailDigest: String
    var progress: Int64
    var inOversizeRecord: Bool
}

/// Main-session lifecycle persistence, schema v7. Content-free:
///
/// - `session_lifecycle`: per session directory key the latest valid root
///   opening (`session.start` / `session.resume`) and root shutdown
///   timestamps, an observed-shutdown flag, an uncertain-shutdown flag
///   (undated/invalid root shutdown, or a skipped oversize record that may
///   have been one) and `incomplete` (pre-v7 bytes not reconstructed).
///   Merges are `MAX`/`OR`: idempotent and order-independent.
/// - `lifecycle_backfill`: one checkpoint per session-event cursor that
///   existed at the v3–v6 → v7 upgrade (root-relative cursor key, session
///   key, cursor offset/generation/identity and head/tail digests at
///   upgrade, read progress, oversize-skip state). Progress and evidence
///   commit in one transaction; the marker is deleted with the
///   `incomplete` flag cleared when the prefix is fully read.
///
/// **Completeness invariant:** `incomplete = 0` is written only when every
/// byte before the session's cursor is known to be lifecycle-processed —
/// by a backfill sweep that reached its boundary, or by a normal-lane slice
/// starting at offset 0 of the current generation
/// (`markLifecycleReadFromStart`). Every other write keeps or sets
/// `incomplete = 1` while a checkpoint exists or after one is abandoned:
/// evidence inserts derive the flag from a pending checkpoint and never
/// lower it, abandonment (directly or by retention) upserts
/// `incomplete = 1`, and retention never deletes the row of a session with
/// a pending checkpoint.
///
/// Never stored: raw records, `data` payloads, agent IDs, prompts, titles
/// or any other text. Separate from `sessions`, so record counts, shutdown
/// counts, usage and summaries are never changed by lifecycle evidence.
extension AggregateStore {
    static let lifecycleTableNames = ["session_lifecycle", "lifecycle_backfill"]

    func createLifecycleTables() throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS session_lifecycle(
            session_key TEXT PRIMARY KEY,
            latest_opening_at REAL, latest_shutdown_at REAL,
            shutdown_observed INTEGER NOT NULL DEFAULT 0,
            shutdown_uncertain INTEGER NOT NULL DEFAULT 0,
            incomplete INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS lifecycle_backfill(
            rel_path TEXT PRIMARY KEY, session_key TEXT NOT NULL,
            boundary INTEGER NOT NULL, generation INTEGER NOT NULL,
            device INTEGER NOT NULL, inode INTEGER NOT NULL,
            head_length INTEGER NOT NULL DEFAULT 0, head_digest TEXT NOT NULL DEFAULT '',
            tail_offset INTEGER NOT NULL DEFAULT 0, tail_length INTEGER NOT NULL DEFAULT 0,
            tail_digest TEXT NOT NULL DEFAULT '',
            progress INTEGER NOT NULL DEFAULT 0, in_oversize INTEGER NOT NULL DEFAULT 0);
        """)
    }

    /// Upgrade only (inside the migration transaction). An older layout
    /// cannot legitimately hold lifecycle rows (e.g. left over from a
    /// downgrade), so they are cleared first; then one checkpoint per
    /// session-event cursor that already consumed bytes, and the session
    /// marked incomplete until its prefix is reconstructed.
    func seedLifecycleBackfill(now: Date) throws {
        try db.execute("DELETE FROM session_lifecycle; DELETE FROM lifecycle_backfill;")
        try db.prepare("""
        INSERT OR IGNORE INTO lifecycle_backfill(rel_path, session_key, boundary, generation, device, inode,
            head_length, head_digest, tail_offset, tail_length, tail_digest, progress, in_oversize)
        SELECT rel_path, substr(rel_path, 1, instr(rel_path, '/') - 1), offset, generation, device, inode,
               head_length, head_digest, record_boundary - tail_length, tail_length, tail_digest, 0, 0
        FROM cursors WHERE source_kind = ? AND offset > 0 AND instr(rel_path, '/') > 1
        """).run([.text(SourceKind.sessionEvents.rawValue)])
        try db.prepare("""
        INSERT INTO session_lifecycle(session_key, incomplete, updated_at)
        SELECT session_key, 1, ? FROM lifecycle_backfill WHERE true
        ON CONFLICT(session_key) DO UPDATE SET incomplete = 1
        """).run([.double(now.timeIntervalSince1970)])
    }

    /// Merges lifecycle evidence (call inside a transaction). Never lowers
    /// `incomplete`: a new row is incomplete exactly when a checkpoint for
    /// the session is still pending; an existing row keeps its flag (or is
    /// raised if a checkpoint is pending).
    func applyLifecycle(_ lifecycle: [String: MainLifecycleEvidence], now: Date) throws {
        guard !lifecycle.isEmpty else { return }
        let upsert = try db.prepare("""
        INSERT INTO session_lifecycle(session_key, latest_opening_at, latest_shutdown_at,
                                      shutdown_observed, shutdown_uncertain, incomplete, updated_at)
        VALUES(?1, ?2, ?3, ?4, ?5, EXISTS(SELECT 1 FROM lifecycle_backfill WHERE session_key = ?1), ?6)
        ON CONFLICT(session_key) DO UPDATE SET
            incomplete = MAX(incomplete, excluded.incomplete),
            latest_opening_at = COALESCE(MAX(latest_opening_at, excluded.latest_opening_at), latest_opening_at, excluded.latest_opening_at),
            latest_shutdown_at = COALESCE(MAX(latest_shutdown_at, excluded.latest_shutdown_at), latest_shutdown_at, excluded.latest_shutdown_at),
            shutdown_observed = MAX(shutdown_observed, excluded.shutdown_observed),
            shutdown_uncertain = MAX(shutdown_uncertain, excluded.shutdown_uncertain),
            updated_at = excluded.updated_at
        """)
        for (key, evidence) in lifecycle where !evidence.isEmpty {
            try upsert.run([
                .text(key), .optional(evidence.latestOpeningAt), .optional(evidence.latestShutdownAt),
                .bool(evidence.shutdownObserved), .bool(evidence.shutdownUncertain), .double(now.timeIntervalSince1970)
            ])
        }
    }

    /// The normal lane committed a slice that starts at offset 0 of the
    /// current generation, so every byte it will hold before its cursor is
    /// lifecycle-processed: the session is complete and any upgrade
    /// checkpoint for the file is obsolete (call inside a transaction).
    /// Existing evidence is kept (it is still evidence of records read).
    func markLifecycleReadFromStart(sessionKey: String, relativePath: String, now: Date) throws {
        try db.prepare("""
        INSERT INTO session_lifecycle(session_key, incomplete, updated_at) VALUES(?, 0, ?)
        ON CONFLICT(session_key) DO UPDATE SET incomplete = 0, updated_at = excluded.updated_at
        """).run([.text(sessionKey), .double(now.timeIntervalSince1970)])
        try db.prepare("DELETE FROM lifecycle_backfill WHERE rel_path = ?").run([.text(relativePath)])
    }

    // MARK: - Upgrade backfill

    func lifecycleBackfills() throws -> [String: LifecycleBackfillMarker] {
        var out: [String: LifecycleBackfillMarker] = [:]
        try db.prepare("""
        SELECT rel_path, session_key, boundary, generation, device, inode, head_length, head_digest,
               tail_offset, tail_length, tail_digest, progress, in_oversize
        FROM lifecycle_backfill
        """).query { row in
            out[row.text(0)] = LifecycleBackfillMarker(
                relativePath: row.text(0),
                sessionKey: row.text(1),
                boundary: row.int(2),
                generation: Int(row.int(3)),
                identity: FileIdentity(device: row.int(4), inode: UInt64(bitPattern: row.int(5))),
                headLength: Int(row.int(6)),
                headDigest: row.text(7),
                tailOffset: row.int(8),
                tailLength: Int(row.int(9)),
                tailDigest: row.text(10),
                progress: row.int(11),
                inOversizeRecord: row.int(12) != 0
            )
        }
        return out
    }

    /// Applies one backfill slice atomically: evidence, then either the new
    /// progress or (finished) marker deletion plus `incomplete = 0`. The
    /// marker must still be at the expected generation/progress/skip state
    /// (compare-and-set); otherwise the whole slice rolls back.
    func commitLifecycleBackfill(
        evidence: MainLifecycleEvidence,
        marker: LifecycleBackfillMarker,
        progress: Int64,
        inOversizeRecord: Bool,
        finished: Bool,
        at now: Date
    ) throws {
        try db.transaction {
            var current: (generation: Int64, progress: Int64, inOversize: Int64)?
            try db.prepare("SELECT generation, progress, in_oversize FROM lifecycle_backfill WHERE rel_path = ?")
                .query([.text(marker.relativePath)]) { row in
                    current = (generation: row.int(0), progress: row.int(1), inOversize: row.int(2))
                }
            guard let current, current.generation == Int64(marker.generation), current.progress == marker.progress,
                  (current.inOversize != 0) == marker.inOversizeRecord else {
                throw SQLiteError(code: -1, message: "lifecycle checkpoint changed")
            }
            // Never let backfill evidence create a row that claims to be
            // complete before the prefix is done.
            try db.prepare("INSERT OR IGNORE INTO session_lifecycle(session_key, incomplete, updated_at) VALUES(?, 1, ?)")
                .run([.text(marker.sessionKey), .double(now.timeIntervalSince1970)])
            try applyLifecycle([marker.sessionKey: evidence], now: now)
            if finished {
                try db.prepare("DELETE FROM lifecycle_backfill WHERE rel_path = ?").run([.text(marker.relativePath)])
                try db.prepare("UPDATE session_lifecycle SET incomplete = 0, updated_at = ? WHERE session_key = ?")
                    .run([.double(now.timeIntervalSince1970), .text(marker.sessionKey)])
            } else {
                try db.prepare("UPDATE lifecycle_backfill SET progress = ?, in_oversize = ? WHERE rel_path = ?")
                    .run([.int(progress), .bool(inOversizeRecord), .text(marker.relativePath)])
            }
        }
    }

    /// Abandons a checkpoint that can no longer be completed (source gone,
    /// replaced, truncated or rewritten, or its cursor dropped). The session
    /// is (re)marked `incomplete` in the same transaction — even if its row
    /// was missing — so it is never reopened by lifecycle evidence until a
    /// later read of its log from offset 0 clears it. Evidence is kept.
    func abandonLifecycleBackfill(relativePath: String, at now: Date = Date()) throws {
        try db.transaction {
            try markIncompleteAndDropCheckpoints(
                whereSQL: "rel_path = ?", values: [.text(relativePath)], now: now
            )
        }
    }

    /// Upserts `incomplete = 1` for the sessions of the selected checkpoints,
    /// then deletes those checkpoints (call inside a transaction).
    private func markIncompleteAndDropCheckpoints(whereSQL: String, values: [SQLiteValue], now: Date) throws {
        try db.prepare("""
        INSERT INTO session_lifecycle(session_key, incomplete, updated_at)
        SELECT session_key, 1, ? FROM lifecycle_backfill WHERE \(whereSQL)
        ON CONFLICT(session_key) DO UPDATE SET incomplete = 1
        """).run([SQLiteValue.double(now.timeIntervalSince1970)] + values)
        try db.prepare("DELETE FROM lifecycle_backfill WHERE \(whereSQL)").run(values)
    }

    /// Defensive: the normal lane already re-read the file from offset 0 in
    /// a newer generation (normally done by `markLifecycleReadFromStart`).
    func completeLifecycleBackfillSuperseded(marker: LifecycleBackfillMarker, at now: Date) throws {
        try db.transaction {
            try markLifecycleReadFromStart(sessionKey: marker.sessionKey, relativePath: marker.relativePath, now: now)
        }
    }

    // MARK: - Reads

    func sessionLifecycles() throws -> [String: StoredLifecycle] {
        var out: [String: StoredLifecycle] = [:]
        try db.prepare("""
        SELECT l.session_key, l.latest_opening_at, l.latest_shutdown_at, l.shutdown_observed, l.shutdown_uncertain,
               l.incomplete, EXISTS(SELECT 1 FROM lifecycle_backfill b WHERE b.session_key = l.session_key)
        FROM session_lifecycle l
        """).query { row in
            var evidence = MainLifecycleEvidence()
            evidence.latestOpeningAt = row.date(1)
            evidence.latestShutdownAt = row.date(2)
            evidence.shutdownObserved = row.int(3) != 0
            evidence.shutdownUncertain = row.int(4) != 0
            out[row.text(0)] = StoredLifecycle(
                evidence: evidence, incomplete: row.int(5) != 0, backfillPending: row.int(6) != 0
            )
        }
        return out
    }

    // MARK: - Retention

    /// Inside `prune`'s transaction, before sessions are pruned: rows of
    /// stale sessions, and orphan rows (no session row) not updated within
    /// retention — in both cases never the row of a session with a pending
    /// checkpoint (it carries the `incomplete` flag and partial evidence).
    func pruneLifecycleTables(cutoffSeconds: Double, staleSessionsSQL: String) throws {
        try db.prepare("""
        DELETE FROM session_lifecycle WHERE session_key IN (\(staleSessionsSQL))
            AND session_key NOT IN (SELECT session_key FROM lifecycle_backfill)
        """).run([.double(cutoffSeconds)])
        try db.prepare("""
        DELETE FROM session_lifecycle WHERE updated_at < ?
            AND session_key NOT IN (SELECT session_key FROM sessions)
            AND session_key NOT IN (SELECT session_key FROM lifecycle_backfill)
        """).run([.double(cutoffSeconds)])
    }

    /// Inside `prune`'s transaction, after cursors were pruned: checkpoints
    /// whose cursor no longer exists are abandoned like
    /// `abandonLifecycleBackfill` (the session is marked incomplete until its
    /// log is read from offset 0 again).
    func pruneLifecycleBackfill(now: Date) throws {
        try markIncompleteAndDropCheckpoints(
            whereSQL: "rel_path NOT IN (SELECT rel_path FROM cursors WHERE source_kind = ?)",
            values: [.text(SourceKind.sessionEvents.rawValue)],
            now: now
        )
    }
}
