import CryptoKit
import Foundation

/// Candidate adapter for `~/.copilot/session-state/<session>/events.jsonl`.
///
/// **Schema status: unverified.** The envelope (`type`, `timestamp`, `data`)
/// and the field names below are candidate mappings from the pinned Copilot
/// SDK streaming-events documentation (collector-contract S3). They have not
/// been confirmed against on-disk files; a live spot-check found no sub-agent
/// lifecycle records in the examined prefix of one file. Different files may
/// use different shapes. Unrecognized shapes are counted, never guessed.
///
/// Only the listed fields are copied out of each transient JSON object.
/// Identifiers are hashed before leaving this adapter. Free text (agent
/// description, candidate task title/assignment, main-session first-message
/// excerpt) goes only to the in-memory `TransientDetailCache`, never into
/// `IngestDelta`.
///
/// **Follow-up (resumed background) sub-agents — fields verified against
/// live `events.jsonl` lines** (see `applyFollowUpSignals`):
/// - Sub-agent-originated events carry a top-level `agentId` (sibling of
///   `type`/`data`/`timestamp`/`id`), e.g. `subagent.started`,
///   `subagent.completed`, `tool.execution_start`, `assistant.turn_start`,
///   `session.usage_record`. `subagent.started.data.toolCallId` is the
///   spawning `task` tool call (the invocation key).
/// - Resume: a `tool.execution_start` with `data.toolName == "write_agent"`
///   and `data.arguments.agent_id`. `read_agent` does not resume.
/// - End of a resumed turn: `system.notification` with `data.kind.type` of
///   `agent_idle` or `agent_completed` and `data.kind.agentId`. Only
///   `kind.type` and `kind.agentId` are read; the notification's prompt and
///   description are never read or stored.
/// - Sub-agent events also carry `data.parentToolCallId` (tool start, turn
///   start) or `data.usage.parentToolCallId` (usage record) equal to the
///   spawning `toolCallId`; it links the agent to its invocation without the
///   historical `subagent.started` record.
/// Agent IDs are hashed (`agentDigest`) before leaving this adapter.
enum SessionEventAdapter {
    enum EventType {
        static let sessionStart = "session.start"
        /// Verified (metadata-only live check): root records with an ISO
        /// `timestamp`, no top-level `agentId`. Lifecycle evidence only.
        static let sessionResume = "session.resume"
        static let modelChange = "session.model_change"
        static let subagentStarted = "subagent.started"
        static let subagentCompleted = "subagent.completed"
        static let subagentFailed = "subagent.failed"
        static let toolExecutionStart = "tool.execution_start"
        static let assistantUsage = "assistant.usage"
        static let sessionShutdown = "session.shutdown"
        /// Candidate (unverified) user prompt record; only `data.content` is
        /// examined, and only for the main-session first-message excerpt.
        static let userMessage = "user.message"
        /// Verified: follow-up evidence/close sources only (see type doc).
        static let assistantTurnStart = "assistant.turn_start"
        static let usageRecord = "session.usage_record"
        static let systemNotification = "system.notification"
    }

    /// Verified follow-up field values.
    enum FollowUpField {
        static let resumeToolName = "write_agent"
        static let closingNotificationKinds: Set<String> = ["agent_idle", "agent_completed"]
    }

    /// Bound on model-metric entries read from one summary record.
    static let maxSummaryModels = 64
    /// Short candidate task title bound.
    static let maxTitleBytes = 512

    static func apply(
        _ object: [String: Any],
        sessionKey: String,
        delta: inout IngestDelta,
        details: inout TransientDetailCache,
        counters: inout SourceCounters,
        now: Date = Date()
    ) {
        guard let type = object["type"] as? String else {
            counters.unrecognized += 1
            return
        }
        counters.recognized += 1
        let timestamp = JSONFields.isoDate(object["timestamp"])
        let data = JSONFields.dictionary(object["data"]) ?? [:]
        // Independent of (and never changing) the counters and lifecycle
        // aggregates below.
        applyFollowUpSignals(
            type: type, object: object, data: data, timestamp: timestamp,
            sessionKey: sessionKey, now: now, delta: &delta
        )
        // Lifecycle-only evidence (schema v7); never changes the counters or
        // accounting below.
        var lifecycle = MainLifecycleEvidence()
        if observeMainLifecycle(object, now: now, evidence: &lifecycle) {
            delta.addLifecycle(lifecycle, sessionKey: sessionKey)
        }

        var session = delta.sessions[sessionKey] ?? SessionDelta()
        session.observe(at: timestamp)
        defer { delta.sessions[sessionKey] = session }

        switch type {
        case EventType.sessionStart:
            if let model = JSONFields.label(data["selectedModel"]) {
                session.latestSelectedModel = model
                session.observeModel(model, evidence: .sessionSelection, at: timestamp)
            }

        case EventType.modelChange:
            if let model = JSONFields.label(data["newModel"]) {
                session.latestSelectedModel = model
                session.observeModel(model, evidence: .sessionSelection, at: timestamp)
            }

        case EventType.subagentStarted:
            guard let key = invocationKey(sessionKey: sessionKey, data: data) else {
                counters.missingIdentifier += 1
                return
            }
            counters.lifecycle += 1
            let spawnObserved = details.recordInvocationStart(key, description: BoundedText(data["agentDescription"]))
            var invocation = delta.invocations[key] ?? InvocationDelta()
            invocation.starts += 1
            invocation.agentName = invocation.agentName ?? JSONFields.label(data["agentName"])
            invocation.displayName = invocation.displayName ?? JSONFields.label(data["agentDisplayName"])
            invocation.startedModel = invocation.startedModel ?? JSONFields.label(data["model"])
            if !invocation.startMetadataObserved {
                invocation.startMetadataObserved = true
                invocation.startRecordModel = JSONFields.label(data["model"])
                if let source = data["modelSelectionSource"] {
                    // Store only recognized values or an unknown sentinel,
                    // never arbitrary source text from the event.
                    invocation.startSelectionOrigin = (source as? String)
                        .flatMap(ModelSelectionOrigin.init(rawValue:)) ?? .unknown
                }
            }
            if let timestamp, invocation.startedAt.map({ timestamp < $0 }) ?? true { invocation.startedAt = timestamp }
            invocation.spawnObserved = invocation.spawnObserved || spawnObserved
            delta.invocations[key] = invocation

        case EventType.subagentCompleted, EventType.subagentFailed:
            guard let key = invocationKey(sessionKey: sessionKey, data: data) else {
                counters.missingIdentifier += 1
                return
            }
            counters.lifecycle += 1
            var invocation = delta.invocations[key] ?? InvocationDelta()
            if type == EventType.subagentCompleted { invocation.completions += 1 } else { invocation.failures += 1 }
            invocation.agentName = invocation.agentName ?? JSONFields.label(data["agentName"])
            invocation.displayName = invocation.displayName ?? JSONFields.label(data["agentDisplayName"])
            if let timestamp, invocation.endedAt.map({ timestamp > $0 }) ?? true { invocation.endedAt = timestamp }
            // Self-reports: the latest observed value replaces earlier ones;
            // repeated terminal records are never summed.
            if let model = JSONFields.label(data["model"]) {
                invocation.model = model
                session.observeModel(model, evidence: .subagentTerminal, at: timestamp)
            }
            if let total = JSONFields.count(data["totalTokens"]) { invocation.selfReportedTotalTokens = total }
            if let duration = JSONFields.count(data["durationMs"]) { invocation.durationMs = duration }
            delta.invocations[key] = invocation

        case EventType.toolExecutionStart:
            guard let key = invocationKey(sessionKey: sessionKey, data: data) else {
                counters.missingIdentifier += 1
                return
            }
            let arguments = argumentsObject(data["arguments"])
            // Candidate keys only (unverified): a short `description` and a
            // full `prompt`. Shown only if joined to a sub-agent start by an
            // equal toolCallId (rule J2); kept in memory only.
            details.recordToolStart(
                key,
                title: BoundedText(arguments?["description"], maxBytes: maxTitleBytes),
                assignment: BoundedText(arguments?["prompt"])
            )

        case EventType.assistantUsage:
            var totals = UsageTotals()
            totals.facts = 1
            totals.input.add(JSONFields.count(data["inputTokens"]))
            totals.output.add(JSONFields.count(data["outputTokens"]))
            totals.cacheRead.add(JSONFields.count(data["cacheReadTokens"]))
            totals.cacheWrite.add(JSONFields.count(data["cacheWriteTokens"]))
            totals.reasoning.add(JSONFields.count(data["reasoningTokens"]))
            let model = JSONFields.label(data["model"])
            if let model { session.observeModel(model, evidence: .assistantUsage, at: timestamp) }
            counters.usageFacts += 1
            delta.addUsage(totals, key: UsageKey(
                hourBucket: UsageKey.bucket(for: timestamp),
                sessionKey: sessionKey,
                model: model ?? "",
                basis: .eventAssistantUsage
            ))

        case EventType.sessionShutdown:
            session.observeShutdown(at: timestamp)
            guard let metrics = JSONFields.dictionary(data["modelMetrics"]) else { return }
            var summary = SessionSummaryDelta(observedAt: timestamp)
            // Excess models are skipped (in unspecified order) and counted so
            // coverage reports the summary as incomplete.
            if metrics.count > maxSummaryModels { counters.cappedRecords += 1 }
            for (name, value) in metrics.prefix(maxSummaryModels) {
                guard let model = JSONFields.label(name), let entry = JSONFields.dictionary(value) else { continue }
                let usage = JSONFields.dictionary(entry["usage"]) ?? entry
                var totals = UsageTotals()
                totals.facts = 1
                totals.input.add(JSONFields.count(usage["inputTokens"]))
                totals.output.add(JSONFields.count(usage["outputTokens"]))
                totals.cacheRead.add(JSONFields.count(usage["cacheReadTokens"]))
                totals.cacheWrite.add(JSONFields.count(usage["cacheWriteTokens"]))
                totals.reasoning.add(JSONFields.count(usage["reasoningTokens"]))
                summary.models[model] = totals
                session.observeModel(model, evidence: .sessionSummary, at: timestamp)
            }
            summary.summaryRecords = (delta.sessionSummaries[sessionKey]?.summaryRecords ?? 0) + 1
            counters.usageFacts += 1
            // Later summary in file order replaces earlier ones (never summed).
            delta.sessionSummaries[sessionKey] = summary

        case EventType.userMessage:
            // Candidate mapping (unverified; documented by the copilot-s
            // toolkit, not confirmed against local files): `data.content`.
            // Only while this session still awaits its first eligible
            // message in a log read from offset 0 this run; the derived
            // ≤ 50-scalar excerpt goes to the memory-only detail cache and
            // never into `IngestDelta`. Counters and accounting unchanged.
            guard details.wantsMainExcerpt(sessionKey: sessionKey),
                  let content = data["content"] as? String,
                  let excerpt = MainTaskExcerpt.derive(from: content)
            else { return }
            details.recordMainExcerpt(sessionKey: sessionKey, excerpt: excerpt)

        default:
            break
        }
    }

    // MARK: - Follow-up signals

    /// Follow-up signals only (linkage, resume/activity evidence, closes),
    /// for the upgrade bootstrap: no counters, sessions, lifecycle counts,
    /// usage or detail text.
    static func applyFollowUpOnly(_ object: [String: Any], sessionKey: String, now: Date, delta: inout IngestDelta) {
        guard let type = object["type"] as? String else { return }
        applyFollowUpSignals(
            type: type, object: object, data: JSONFields.dictionary(object["data"]) ?? [:],
            timestamp: JSONFields.isoDate(object["timestamp"]), sessionKey: sessionKey, now: now, delta: &delta
        )
    }

    /// Folds one record's follow-up signals into `delta.followUps` (event
    /// order). Evidence without a usable timestamp, or dated more than
    /// `maxFutureSkew` after `now`, is rejected; such a close only clears
    /// pending evidence (conservative).
    private static func applyFollowUpSignals(
        type: String,
        object: [String: Any],
        data: [String: Any],
        timestamp: Date?,
        sessionKey: String,
        now: Date,
        delta: inout IngestDelta
    ) {
        let plausible = timestamp.flatMap { $0 <= now.addingTimeInterval(maxFutureSkew) ? $0 : nil }
        let agentId = JSONFields.identifier(object["agentId"])
        func key(_ id: String) -> FollowUpKey {
            FollowUpKey(sessionKey: sessionKey, agentDigest: agentDigest(sessionKey: sessionKey, agentId: id))
        }
        func link(_ id: String, toolCallId: Any?) {
            guard let call = JSONFields.identifier(toolCallId) else { return }
            let callDigest = digest(sessionKey: sessionKey, toolCallId: call)
            delta.updateFollowUp(key(id)) { $0.link(callDigest: callDigest) }
        }
        func evidence(_ id: String, _ kind: SubagentFollowUpEvidence) {
            guard let plausible else { return }
            delta.updateFollowUp(key(id)) { $0.observeEvidence(kind, at: plausible) }
        }
        func close(_ id: String) {
            delta.updateFollowUp(key(id)) { $0.observeClose(at: plausible) }
        }

        switch type {
        case EventType.subagentStarted:
            if let agentId { link(agentId, toolCallId: data["toolCallId"]) }
        case EventType.subagentCompleted, EventType.subagentFailed:
            guard let agentId else { return }
            link(agentId, toolCallId: data["toolCallId"])
            close(agentId)
        case EventType.toolExecutionStart:
            if JSONFields.label(data["toolName"]) == FollowUpField.resumeToolName,
               let target = JSONFields.identifier(argumentsObject(data["arguments"])?["agent_id"]) {
                evidence(target, .resume)
            }
            if let agentId {
                link(agentId, toolCallId: data["parentToolCallId"])
                evidence(agentId, .activity)
            }
        case EventType.assistantTurnStart:
            guard let agentId else { return }
            link(agentId, toolCallId: data["parentToolCallId"])
            evidence(agentId, .activity)
        case EventType.usageRecord:
            guard let agentId else { return }
            link(agentId, toolCallId: JSONFields.dictionary(data["usage"])?["parentToolCallId"])
            evidence(agentId, .activity)
        case EventType.systemNotification:
            // Only `kind.type` and `kind.agentId`; never prompt/description.
            guard let kind = JSONFields.dictionary(data["kind"]),
                  let kindType = kind["type"] as? String,
                  FollowUpField.closingNotificationKinds.contains(kindType),
                  let target = JSONFields.identifier(kind["agentId"]) else { return }
            close(target)
        default:
            break
        }
    }

    private static let followUpMarkers: [[UInt8]] = [Array("agentId".utf8), Array("write_agent".utf8)]

    // MARK: - Main-session lifecycle (schema v7)

    /// Shared lifecycle reducer for normal ingestion and the v7 upgrade
    /// backfill. Reads only `type`, the presence of a top-level `agentId`
    /// key and `timestamp`; never `data`.
    ///
    /// - Main records only: root `session.start` / `session.resume`
    ///   (openings) and `session.shutdown`, with **no** top-level `agentId`
    ///   key. A present `agentId` of any value (including JSON `null` or a
    ///   malformed value) rejects the record.
    /// - A timestamp is valid when it parses and is at most `maxFutureSkew`
    ///   after `now`. Invalid/undated openings are ignored; an invalid or
    ///   undated shutdown is recorded as observed **and** uncertain.
    /// - Returns: whether the record contributed evidence.
    @discardableResult
    static func observeMainLifecycle(_ object: [String: Any], now: Date, evidence: inout MainLifecycleEvidence) -> Bool {
        guard let type = object["type"] as? String,
              type == EventType.sessionStart || type == EventType.sessionResume || type == EventType.sessionShutdown,
              object["agentId"] == nil else { return false }
        let timestamp = JSONFields.isoDate(object["timestamp"])
            .flatMap { $0 <= now.addingTimeInterval(maxFutureSkew) ? $0 : nil }
        if type == EventType.sessionShutdown {
            evidence.observeShutdown(at: timestamp)
            return true
        }
        guard let timestamp else { return false }
        evidence.observeOpening(at: timestamp)
        return true
    }

    private static let lifecycleMarkers: [[UInt8]] = [
        Array(EventType.sessionStart.utf8), Array(EventType.sessionResume.utf8), Array(EventType.sessionShutdown.utf8),
        // Any JSON `\uXXXX` escape: the only escape that can produce the
        // letters or `.` of a lifecycle type (`\/`, `\n`, … cannot, and
        // invalid escapes are rejected by the parser on both paths).
        Array("\\u".utf8),
        // A NUL byte: `JSONSerialization` also decodes UTF-16/UTF-32 input,
        // whose ASCII characters always carry zero bytes (NUL is never valid
        // raw inside UTF-8 JSON, so it costs nothing for normal lines).
        [0x00]
    ]

    /// Sound byte pre-filter for the lifecycle backfill: it rejects a line
    /// only when `JSONFields.parse` cannot yield a lifecycle `type` from it,
    /// so the backfill sees exactly the lifecycle records normal ingestion
    /// parses from the same bytes. A parsed `type` equal to a lifecycle type
    /// must appear in the line as its literal UTF-8 bytes, or use a
    /// `\uXXXX` escape, or the line is UTF-16/UTF-32 encoded (contains NUL).
    /// A match only means the record is parsed and its `type` checked.
    static func mayCarryMainLifecycle(_ line: Data) -> Bool {
        line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return lifecycleMarkers.contains { marker in
                marker.withUnsafeBytes { needle in memmem(base, raw.count, needle.baseAddress, needle.count) != nil }
            }
        }
    }

    /// Conservative classification of a record skipped as oversize, from
    /// the first bytes of the record only (`BoundedLineReader` hands them to
    /// `onOversizeRecord`; nothing is stored). Returns `false` only when the
    /// record provably starts with a top-level `"type"` key (the first key
    /// of the object) whose plain value is not `session.shutdown`; such a
    /// record cannot be a main shutdown (an oversize opening is simply
    /// ignored, which can never reopen a session). Anything else — another
    /// first key, an escaped or truncated value, `session.shutdown` (agent
    /// and timestamp unknown) — returns `true` and blocks reopening.
    static func oversizeMayBeMainShutdown(_ prefix: Data) -> Bool {
        let bytes = [UInt8](prefix)
        var index = 0
        func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }
        func expect(_ literal: [UInt8]) -> Bool {
            guard index + literal.count <= bytes.count, Array(bytes[index..<(index + literal.count)]) == literal else {
                return false
            }
            index += literal.count
            return true
        }
        skipWhitespace()
        guard expect([0x7B]) else { return true }                  // {
        skipWhitespace()
        guard expect(Array("\"type\"".utf8)) else { return true }
        skipWhitespace()
        guard expect([0x3A]) else { return true }                  // :
        skipWhitespace()
        guard expect([0x22]) else { return true }                  // "
        var value: [UInt8] = []
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x5C { return true }                        // escape: not inspected
            if byte == 0x22 {
                return value == Array(EventType.sessionShutdown.utf8)
            }
            value.append(byte)
            index += 1
        }
        return true                                                // value truncated
    }

    /// Cheap byte pre-filter for the upgrade bootstrap: every follow-up
    /// signal carries `agentId` (top level or `data.kind`) or names
    /// `write_agent`. A match only means the record is parsed.
    static func mayCarryFollowUpSignal(_ line: Data) -> Bool {
        line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return followUpMarkers.contains { marker in
                marker.withUnsafeBytes { needle in memmem(base, raw.count, needle.baseAddress, needle.count) != nil }
            }
        }
    }

    /// One-way, domain-separated digest of a sub-agent ID (same scheme as
    /// `digest(sessionKey:toolCallId:)`); the raw ID is never persisted.
    static func agentDigest(sessionKey: String, agentId: String) -> String {
        digest(sessionKey: sessionKey, toolCallId: "agent\u{0}" + agentId)
    }

    /// `arguments` may be an object or (unverified) a JSON-encoded string.
    /// Internal: the pet reaction observer reads `write_agent` resumes the
    /// same way (`PetReactions.swift`).
    static func argumentsObject(_ value: Any?) -> [String: Any]? {
        if let object = JSONFields.dictionary(value) { return object }
        if let string = value as? String, let data = string.data(using: .utf8),
           case .object(let object) = JSONFields.parse(data) {
            return object
        }
        return nil
    }

    private static func invocationKey(sessionKey: String, data: [String: Any]) -> InvocationKey? {
        guard let id = JSONFields.identifier(data["toolCallId"]) else { return nil }
        return InvocationKey(sessionKey: sessionKey, callDigest: digest(sessionKey: sessionKey, toolCallId: id))
    }

    /// One-way digest so the persisted join key never contains the raw ID.
    static func digest(sessionKey: String, toolCallId: String) -> String {
        var input = Data(sessionKey.utf8)
        input.append(0)
        input.append(contentsOf: toolCallId.utf8)
        return SHA256.hash(data: input).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Usage-record lane (Tokens tab)

/// Candidate adapter for the usage-record lane. Field names come from a
/// key-only live check (types not verified): numbers and decimal strings are
/// accepted for counts; anything else is unknown, never zero.
///
/// - `session.usage_record`: `data.usage.{model, provider.label, inputTokens,
///   outputTokens, cacheReadTokens, cacheWriteTokens, reasoningTokens,
///   duration, toolCounts, apiCallId, accounting.usageId}` plus Copilot's
///   billed amount `copilotUsage.totalNanoAiu` (with `isByok` /
///   `aiCreditsStatus`; see `copilotBilledNanoAiu`). `cost` (a legacy
///   premium-request multiplier, not dollars) is deliberately ignored.
///   `inputTokens` includes cache-read and cache-write tokens, so reported
///   input + output equals Copilot's billed token total (uncached input +
///   cached input + cache write + output). Usage is attributed to the session
///   directory that owns the file (`accounting.sourceSessionId` is
///   unverified and may name another session, e.g. a sub-agent's parent;
///   cross-file duplicates are removed by identity receipts instead).
/// - `model.model_call_success`: `data.quotaSnapshots.{premium_interactions,
///   chat, completions}.{entitlementRequests, isUnlimitedEntitlement,
///   remainingPercentage, resetDate}`.
extension SessionEventAdapter {
    enum UsageLaneEventType {
        static let usageRecord = "session.usage_record"
        static let modelCallSuccess = "model.model_call_success"
    }

    static let quotaCategories = ["premium_interactions", "chat", "completions"]
    static let maxToolEntriesPerRecord = 64
    static let maxToolNameBytes = 64
    static let maxProviderBytes = 64
    /// Timestamps later than `now` plus this tolerance are implausible
    /// (clock skew or a unit error) and are treated like undated records.
    static let maxFutureSkew: TimeInterval = 86_400

    private static let usageLaneMarkers: [[UInt8]] = [
        Array("session.usage_record".utf8),
        Array("model.model_call_success".utf8)
    ]

    /// Cheap byte pre-filter run before JSON parsing: a record whose bytes do
    /// not contain either event type string cannot be a lane record. (A
    /// match only means the record is parsed and its `type` checked.)
    static func mayBeUsageLaneRecord(_ line: Data) -> Bool {
        line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            for marker in usageLaneMarkers {
                let found = marker.withUnsafeBytes { needle in
                    memmem(base, raw.count, needle.baseAddress, needle.count) != nil
                }
                if found { return true }
            }
            return false
        }
    }

    static func applyUsageLane(
        _ object: [String: Any],
        sessionKey: String,
        retentionCutoff: Date,
        now: Date = Date(),
        delta: inout UsageLaneDelta,
        counters: inout UsageLaneCounters
    ) {
        guard let type = object["type"] as? String else { return }
        let data = JSONFields.dictionary(object["data"]) ?? [:]
        switch type {
        case UsageLaneEventType.usageRecord:
            counters.usageRecords += 1
            // Missing or more than a day in the future: no usable day.
            guard let timestamp = JSONFields.isoDate(object["timestamp"]),
                  timestamp <= now.addingTimeInterval(maxFutureSkew) else {
                counters.undated += 1
                return
            }
            guard timestamp >= retentionCutoff else {
                counters.expired += 1
                return
            }
            guard let usage = JSONFields.dictionary(data["usage"]) else {
                counters.incomplete += 1
                return
            }
            let input = JSONFields.count(usage["inputTokens"])
            let output = JSONFields.count(usage["outputTokens"])
            guard input != nil || output != nil else {
                counters.incomplete += 1
                return
            }
            let cacheRead = JSONFields.count(usage["cacheReadTokens"])
            let cacheWrite = JSONFields.count(usage["cacheWriteTokens"])
            let reasoning = JSONFields.count(usage["reasoningTokens"])
            let duration = JSONFields.count(usage["duration"])
            let model = JSONFields.label(usage["model"]) ?? ""
            let provider = JSONFields.dictionary(usage["provider"]).flatMap {
                JSONFields.label($0["label"], maxBytes: maxProviderBytes)
            } ?? ""

            let digest: Int64
            let accounting = JSONFields.dictionary(usage["accounting"])
            if let usageId = JSONFields.identifier(accounting?["usageId"]) {
                digest = usageIdentityDigest(namespace: "usageId", value: usageId)
            } else if let apiCallId = JSONFields.identifier(usage["apiCallId"]) {
                digest = usageIdentityDigest(namespace: "apiCallId", value: apiCallId)
            } else {
                // No explicit identity: a content-derived identity, scoped to
                // the session, still prevents re-reads of the same record
                // from being counted twice. Provider (label and id) is part
                // of the identity so calls to different providers that are
                // otherwise identical stay distinct. Each part is
                // length-prefixed, so no value can forge a delimiter.
                let rawTime = (object["timestamp"] as? String) ?? ""
                let providerObject = JSONFields.dictionary(usage["provider"])
                let providerId = JSONFields.identifier(providerObject?["id"]) ?? ""
                let parts: [String] = [
                    sessionKey, rawTime, provider, providerId, model,
                    input.map(String.init) ?? "-", output.map(String.init) ?? "-",
                    cacheRead.map(String.init) ?? "-", cacheWrite.map(String.init) ?? "-",
                    duration.map(String.init) ?? "-"
                ]
                let encoded = parts.map { "\($0.utf8.count):\($0)" }.joined()
                digest = usageIdentityDigest(namespace: "content.v2", value: encoded)
                counters.fallbackIdentity += 1
            }

            var tools: [(name: String, count: Int64)] = []
            if let toolCounts = JSONFields.dictionary(usage["toolCounts"]) {
                for (name, value) in toolCounts.prefix(maxToolEntriesPerRecord) {
                    guard let tool = JSONFields.label(name, maxBytes: maxToolNameBytes),
                          let count = JSONFields.count(value), count > 0 else { continue }
                    tools.append((tool, count))
                }
            }

            delta.facts.append(UsageRecordFact(
                digest: digest,
                quarter: QuarterBucket.of(timestamp),
                observedAt: timestamp,
                provider: provider,
                model: model,
                input: input,
                output: output,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                reasoning: reasoning,
                durationMs: duration,
                tools: tools,
                billedNanoAiu: copilotBilledNanoAiu(usage)
            ))

        case UsageLaneEventType.modelCallSuccess:
            guard let snapshots = JSONFields.dictionary(data["quotaSnapshots"]) else { return }
            // A future-dated snapshot would block newer real ones (latest
            // wins), so it is skipped like an undated one.
            guard let timestamp = JSONFields.isoDate(object["timestamp"]),
                  timestamp <= now.addingTimeInterval(maxFutureSkew) else { return }
            guard timestamp >= retentionCutoff else {
                counters.expired += 1
                return
            }
            var observed = false
            for category in quotaCategories {
                guard let entry = JSONFields.dictionary(snapshots[category]) else { continue }
                let quota = QuotaFact(
                    category: category,
                    entitlementRequests: JSONFields.count(entry["entitlementRequests"]),
                    isUnlimited: flag(entry["isUnlimitedEntitlement"]),
                    remainingPercentage: percentage(entry["remainingPercentage"]),
                    resetDate: resetDate(entry["resetDate"]),
                    observedAt: timestamp
                )
                guard quota.entitlementRequests != nil || quota.isUnlimited != nil
                        || quota.remainingPercentage != nil || quota.resetDate != nil else { continue }
                delta.observe(quota)
                observed = true
            }
            if observed { counters.quotaSnapshots += 1 }

        default:
            break
        }
    }

    /// Copilot's billed amount of one usage record in nano-AIU, or `nil`
    /// when it must not be treated as a Copilot bill:
    ///
    /// - `copilotUsage.totalNanoAiu` missing, negative, fractional, a JSON
    ///   boolean, or above 2⁵³ (`JSONFields.count` rules; decimal strings
    ///   are accepted like token counts);
    /// - `isByok == true`: bring-your-own-key calls are paid to the key's
    ///   provider, not billed by Copilot, so they keep the table estimate;
    /// - `aiCreditsStatus` present but not `complete` (case-insensitive),
    ///   including an explicit JSON `null` (status unknown): the amount may
    ///   not be final, so it is not presented as a bill.
    ///
    /// `tokenDetails[]` and the legacy `cost` multiplier are not read.
    static func copilotBilledNanoAiu(_ usage: [String: Any]) -> Int64? {
        if flag(usage["isByok"]) == true { return nil }
        if let status = usage["aiCreditsStatus"] {
            guard let text = status as? String, text.lowercased() == "complete" else { return nil }
        }
        guard let copilot = JSONFields.dictionary(usage["copilotUsage"]) else { return nil }
        return JSONFields.count(copilot["totalNanoAiu"])
    }

    /// Namespaced one-way identity: first 8 bytes of SHA-256 as an Int64.
    /// The raw identifier never leaves this function.
    static func usageIdentityDigest(namespace: String, value: String) -> Int64 {
        var input = Data("cam.usage-identity.v1".utf8)
        input.append(0)
        input.append(contentsOf: namespace.utf8)
        input.append(0)
        input.append(contentsOf: value.utf8)
        var bits: UInt64 = 0
        for byte in SHA256.hash(data: input).prefix(8) { bits = (bits << 8) | UInt64(byte) }
        return Int64(bitPattern: bits)
    }

    /// JSON boolean, or the strings "true"/"false". Numbers are not flags.
    static func flag(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        if let string = value as? String {
            switch string.lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        }
        return nil
    }

    /// Finite percentage in 0…100 (number or plain decimal string). Values
    /// outside the range are unknown (the unit is not verified).
    static func percentage(_ value: Any?) -> Double? {
        var parsed: Double?
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            parsed = number.doubleValue
        } else if let string = value as? String, string.utf8.count <= 32,
                  string.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E }) {
            parsed = Double(string)
        }
        guard let parsed, parsed.isFinite, parsed >= 0, parsed <= 100 else { return nil }
        return parsed
    }

    private static let dateOnlyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    /// ISO 8601 date-time with offset, or a plain `yyyy-MM-dd` (UTC).
    static func resetDate(_ value: Any?) -> Date? {
        if let date = JSONFields.isoDate(value) { return date }
        guard let string = value as? String, string.utf8.count == 10 else { return nil }
        return dateOnlyFormatter.date(from: string)
    }
}
