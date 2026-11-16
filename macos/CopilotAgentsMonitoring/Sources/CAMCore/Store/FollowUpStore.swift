import Foundation

/// Follow-up (resumed background sub-agent) persistence, schema v5.
/// Content-free:
///
/// - `subagent_followups`: per (session directory key, one-way agent-ID
///   digest) the linked invocation digest (one-way digest of the spawning
///   `task` tool-call ID), a link-conflict flag, the latest accepted resume,
///   activity and close times, and whether the latest accepted signal is
///   evidence (`pending`). Written in the same transaction as the source
///   cursor that read the signals.
/// - `followup_bootstrap`: one-off progress markers created by the v3/v4 →
///   v5 upgrade, one per session-event cursor that existed then (root-
///   relative cursor key, read offset and cursor generation at upgrade).
///   Each marker lets the collector re-read a bounded window before that
///   offset for follow-up signals only, then the marker is deleted in the
///   same transaction. Usage and lifecycle counts are never replayed.
///
/// Never stored: raw agent IDs, tool-call IDs, prompts, descriptions,
/// notification text or any other payload.
extension AggregateStore {
    static let followUpTableNames = ["subagent_followups", "followup_bootstrap"]

    func createFollowUpTables() throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS subagent_followups(
            session_key TEXT NOT NULL, agent_digest TEXT NOT NULL,
            call_digest TEXT, link_conflict INTEGER NOT NULL DEFAULT 0,
            resume_at REAL, activity_at REAL, close_at REAL,
            pending INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL,
            PRIMARY KEY(session_key, agent_digest));
        CREATE TABLE IF NOT EXISTS followup_bootstrap(
            rel_path TEXT PRIMARY KEY, boundary INTEGER NOT NULL, generation INTEGER NOT NULL);
        """)
    }

    /// Upgrade only (inside the migration transaction): one marker per
    /// existing session-event cursor. Fresh stores have no cursors.
    func seedFollowUpBootstrap() throws {
        try db.prepare("""
        INSERT OR IGNORE INTO followup_bootstrap(rel_path, boundary, generation)
        SELECT rel_path, offset, generation FROM cursors WHERE source_kind = ?
        """).run([.text(SourceKind.sessionEvents.rawValue)])
    }

    /// Writes the changed follow-up states of `delta` (call inside the
    /// commit transaction).
    func applyFollowUps(_ delta: IngestDelta, now: Date) throws {
        guard !delta.followUpsChanged.isEmpty else { return }
        let upsert = try db.prepare("""
        INSERT OR REPLACE INTO subagent_followups(session_key, agent_digest, call_digest, link_conflict,
            resume_at, activity_at, close_at, pending, updated_at)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
        """)
        for key in delta.followUpsChanged {
            guard let state = delta.followUps[key] else { continue }
            try upsert.run([
                .text(key.sessionKey), .text(key.agentDigest), .optional(state.callDigest),
                .bool(state.linkConflict), .optional(state.resumeAt), .optional(state.activityAt),
                .optional(state.closeAt), .bool(state.pending), .double(now.timeIntervalSince1970)
            ])
        }
    }

    /// Stored states of one session, keyed for seeding an `IngestDelta`.
    func followUps(sessionKey: String) throws -> [FollowUpKey: SubagentFollowUpState] {
        var out: [FollowUpKey: SubagentFollowUpState] = [:]
        try db.prepare("""
        SELECT agent_digest, call_digest, link_conflict, resume_at, activity_at, close_at, pending
        FROM subagent_followups WHERE session_key = ?
        """).query([.text(sessionKey)]) { row in
            out[FollowUpKey(sessionKey: sessionKey, agentDigest: row.text(0))] = Self.followUpState(row, from: 1)
        }
        return out
    }

    /// All stored states, grouped by session key (snapshot building).
    func allFollowUps() throws -> [String: [SubagentFollowUpState]] {
        var out: [String: [SubagentFollowUpState]] = [:]
        try db.prepare("""
        SELECT session_key, call_digest, link_conflict, resume_at, activity_at, close_at, pending
        FROM subagent_followups
        """).query { row in
            out[row.text(0), default: []].append(Self.followUpState(row, from: 1))
        }
        return out
    }

    private static func followUpState(_ row: SQLiteRow, from column: Int32) -> SubagentFollowUpState {
        var state = SubagentFollowUpState()
        state.callDigest = row.optionalText(column)
        state.linkConflict = row.int(column + 1) != 0
        state.resumeAt = row.date(column + 2)
        state.activityAt = row.date(column + 3)
        state.closeAt = row.date(column + 4)
        state.pending = row.int(column + 5) != 0
        return state
    }

    // MARK: - Upgrade bootstrap

    /// Pending markers: root-relative session-event cursor key → (offset,
    /// cursor generation) at upgrade.
    func followUpBootstraps() throws -> [String: (boundary: Int64, generation: Int)] {
        var out: [String: (boundary: Int64, generation: Int)] = [:]
        try db.prepare("SELECT rel_path, boundary, generation FROM followup_bootstrap").query { row in
            out[row.text(0)] = (row.int(1), Int(row.int(2)))
        }
        return out
    }

    /// Applies bootstrap follow-up signals and deletes the marker atomically.
    func commitFollowUpBootstrap(delta: IngestDelta, relativePath: String, at now: Date) throws {
        try db.transaction {
            try applyFollowUps(delta, now: now)
            try db.prepare("DELETE FROM followup_bootstrap WHERE rel_path = ?").run([.text(relativePath)])
        }
    }

    // MARK: - Retention

    /// Inside `prune`'s transaction, before sessions are pruned: rows of
    /// stale sessions and rows not updated within retention.
    func pruneFollowUpTables(cutoffSeconds: Double, staleSessionsSQL: String) throws {
        try db.prepare("DELETE FROM subagent_followups WHERE session_key IN (\(staleSessionsSQL))")
            .run([.double(cutoffSeconds)])
        try db.prepare("DELETE FROM subagent_followups WHERE updated_at < ?").run([.double(cutoffSeconds)])
    }

    /// Inside `prune`'s transaction, after cursors were pruned: markers whose
    /// cursor no longer exists (the file would be read from offset 0).
    func pruneFollowUpBootstrap() throws {
        try db.prepare("""
        DELETE FROM followup_bootstrap WHERE rel_path NOT IN
            (SELECT rel_path FROM cursors WHERE source_kind = ?)
        """).run([.text(SourceKind.sessionEvents.rawValue)])
    }
}
