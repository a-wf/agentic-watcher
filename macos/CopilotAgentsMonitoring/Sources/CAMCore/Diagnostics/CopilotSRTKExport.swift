import Foundation

// Optional copilot-s (copilot-cli-toolkit) per-launch RTK publications.
//
// `copilot-s --rtk` keeps RTK's statistics in a private, per-launch database
// that the global RTK card (default RTK history) never sees. The toolkit
// publishes a small numeric file per RTK launch AUTOMATICALLY to
// `~/.copilot/copilot-s-rtk-export/v1/runs/<run-id>.json`: refreshed about
// every 30 s by the launch's own publisher while it runs, replaced by the
// stored final figures when the launch finalizes, and backfilled for
// recently finalized launches. This file is the contract for one such
// publication. It is deliberately separate from `RTKGainSummary` (whose
// global decoder only accepts non-negative values) and from every Copilot
// accounting type: nothing here is added to, subtracted from or distributed
// over Copilot sessions, tokens or costs, and nothing is persisted.

/// Fixed contract constants and read bounds (no instances).
public enum CopilotSRTKExport {
    public static let schema = "copilot-s.rtk-launch"
    public static let schemaVersion: Int64 = 1
    /// Producer limit per publication file; larger files are refused (never
    /// truncated).
    public static let maxFileBytes = 16 * 1024
    /// At most this many publications (the newest by modification time) are
    /// considered per refresh; the producer keeps at most 256. Others are
    /// counted, never silently dropped.
    public static let maxFiles = 256
    /// Directory entries listed per refresh (temp/lock names included).
    public static let maxListedEntries = 1024
    /// Exact public location below the account home (display text).
    public static let displayPath = "~/.copilot/copilot-s-rtk-export/v1/runs/"
    /// The producer's refresh cadence for a running launch (display only).
    public static let producerIntervalSeconds = 30
}

/// One decoded per-launch publication (schema `copilot-s.rtk-launch`,
/// version 1). Memory only.
public struct CopilotSRTKPublication: Sendable, Equatable, Identifiable {
    public var id: String { run.runID }
    /// Provenance labels as written by the producer (bounded, sanitized).
    public let producerName: String
    public let producerVersion: String
    /// When the producer last wrote this file successfully (not an RTK
    /// measurement time, not the Watcher's read time). A running launch's
    /// publisher refreshes it about every 30 s; a failed refresh leaves it
    /// unchanged, so it ages.
    public let publishedAt: Date
    public let run: CopilotSRTKRun
    /// When the Watcher read this file's content (cached reads keep the
    /// original time).
    public let readAt: Date

    public init(producerName: String, producerVersion: String, publishedAt: Date, run: CopilotSRTKRun, readAt: Date) {
        self.producerName = producerName
        self.producerVersion = producerVersion
        self.publishedAt = publishedAt
        self.run = run
        self.readAt = readAt
    }
}

/// One copilot-s launch made with `--rtk` (one stable, unique run ID per
/// launch; parallel or resumed launches of one session are separate runs).
public struct CopilotSRTKRun: Sendable, Equatable, Identifiable {
    /// Run-record state when the file was published. `activeUnfinalized`
    /// means the launcher had not finalized the record yet; it is NOT
    /// evidence that a process is running (a killed launcher leaves it
    /// unfinalized too — its publication then simply stops being refreshed).
    public enum RecordState: String, Sendable, CaseIterable {
        case activeUnfinalized = "active-unfinalized"
        case finalized
    }

    public enum LaunchKind: String, Sendable, CaseIterable {
        case new
        case resume
    }

    public var id: String { runID }
    public let runID: String
    public let recordState: RecordState
    /// `nil` when the producer could not state it.
    public let launchKind: LaunchKind?
    public let createdAt: Date?
    /// Set for finalized runs only.
    public let finalizedAt: Date?
    public let session: CopilotSRTKSessionLink
    public let rtk: CopilotSRTKMeasurement

    public init(
        runID: String, recordState: RecordState, launchKind: LaunchKind?, createdAt: Date?,
        finalizedAt: Date?, session: CopilotSRTKSessionLink, rtk: CopilotSRTKMeasurement
    ) {
        self.runID = runID
        self.recordState = recordState
        self.launchKind = launchKind
        self.createdAt = createdAt
        self.finalizedAt = finalizedAt
        self.session = session
        self.rtk = rtk
    }
}

/// The producer's session link for one launch, evaluated from that run's
/// own explicit evidence: either a confirmed link with the proof it rests
/// on, or unknown. Unknown is never resolved here by directory, time, cwd or
/// "latest" heuristics, and a link covers this launch only — not the whole
/// session, its other launches or sub-agents.
public enum CopilotSRTKSessionLink: Sendable, Equatable {
    /// The only proofs accepted for a link (directory discovery is not one).
    public enum Proof: String, Sendable, CaseIterable {
        /// The launcher recorded a resume of exactly this session; the run's
        /// own hook and OTEL evidence names no other session.
        case launcherSelectedResume = "launcher-selected-resume"
        /// A new launch whose own OTEL file names exactly this one
        /// conversation; the run's hook evidence names no other session.
        case singleConversationIDInOwnOTelFile = "single-conversation-id-in-own-otel-file"
    }

    public enum Corroboration: String, Sendable, CaseIterable {
        case rtkHook = "rtk-hook"
        case otelConversation = "otel-conversation"
    }

    case confirmed(sessionID: String, proof: Proof, corroboratedBy: [Corroboration])
    case unknown

    public var confirmedSessionID: String? {
        if case .confirmed(let sessionID, _, _) = self { return sessionID }
        return nil
    }
}

/// RTK figures of one launch (RTK's own estimates; not billed tokens).
public struct CopilotSRTKMeasurement: Sendable, Equatable {
    public enum Availability: String, Sendable, CaseIterable {
        case available
        /// RTK recorded no command for this launch (its private database did
        /// not exist when measured). Shown as such, not as figures.
        case noneRecorded = "none-recorded"
        /// No usable figures (failed, invalid or not measurable). Never zero.
        case unavailable
    }

    public enum Kind: String, Sendable, CaseIterable {
        /// Read by the launcher during finalization.
        case storedAtFinalization = "stored-at-finalization"
        /// Measured by the launch's own publisher while it was not yet
        /// finalized.
        case measuredWhileActive = "measured-while-active"
    }

    public let availability: Availability
    public let kind: Kind
    /// When RTK was measured (distinct from `publishedAt` and from the
    /// Watcher's read/check times). `nil` when unknown.
    public let measuredAt: Date?
    /// Present exactly when `availability == .available`.
    public let stats: CopilotSRTKStats?

    public init(availability: Availability, kind: Kind, measuredAt: Date?, stats: CopilotSRTKStats?) {
        self.availability = availability
        self.kind = kind
        self.measuredAt = measuredAt
        self.stats = stats
    }
}

/// `rtk gain --format json` summary of one launch's private database.
public struct CopilotSRTKStats: Sendable, Equatable {
    public let commandsTracked: Int64
    public let estimatedInputTokens: Int64
    public let estimatedOutputTokens: Int64
    /// Signed: negative when RTK made output larger (toolkit contract).
    public let estimatedSavedTokens: Int64
    public let totalTimeMs: Int64
    public let averageTimeMs: Int64
    public let oversizedExcluded: Int64
    /// Finite, may be negative; `nil` = not reported (never 0 %).
    public let averageSavingsPercent: Double?

    public init(
        commandsTracked: Int64, estimatedInputTokens: Int64, estimatedOutputTokens: Int64,
        estimatedSavedTokens: Int64, totalTimeMs: Int64, averageTimeMs: Int64,
        oversizedExcluded: Int64, averageSavingsPercent: Double?
    ) {
        self.commandsTracked = commandsTracked
        self.estimatedInputTokens = estimatedInputTokens
        self.estimatedOutputTokens = estimatedOutputTokens
        self.estimatedSavedTokens = estimatedSavedTokens
        self.totalTimeMs = totalTimeMs
        self.averageTimeMs = averageTimeMs
        self.oversizedExcluded = oversizedExcluded
        self.averageSavingsPercent = averageSavingsPercent
    }
}

/// Why a publication file was refused. Messages are fixed text; field names
/// are fixed schema keys, never file content.
public enum CopilotSRTKExportDecodeError: Error, Sendable, Equatable {
    case empty
    case tooLarge
    case notJSON
    case notObject
    case unsupportedSchema
    case unsupportedVersion
    /// The run ID inside differs from the file name.
    case runIDMismatch
    case invalidField(String)

    public var message: String {
        switch self {
        case .empty: return "A publication file is empty."
        case .tooLarge: return "A publication file exceeds \(CopilotSRTKExport.maxFileBytes / 1024) KiB."
        case .notJSON, .notObject: return "A publication file is not a JSON object."
        case .unsupportedSchema: return "A file is not a copilot-s RTK launch publication."
        case .unsupportedVersion: return "Unsupported copilot-s RTK publication version (only version 1 is read)."
        case .runIDMismatch: return "A publication's run ID does not match its file name."
        case .invalidField(let key): return "A publication has an invalid \"\(key)\" (unsupported format)."
        }
    }
}

/// Strict, bounded decoder for publication version 1. Required keys must be
/// present and valid (missing is invalid, never zero); unknown keys are
/// ignored and never copied. Only bounded scalars leave this function.
public enum CopilotSRTKExportDecoder {
    static let runIDPattern = #"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"#
    /// The producer's session-ID limit (`SESSION_ID_RE`).
    static let maxSessionIDBytes = 200
    static let maxLabelBytes = 64

    /// `expectedRunID`: the file-name stem the publication was read from;
    /// a different run ID inside refuses the file.
    public static func decode(
        _ data: Data, expectedRunID: String? = nil, readAt: Date = Date()
    ) throws -> CopilotSRTKPublication {
        guard data.count <= CopilotSRTKExport.maxFileBytes else { throw CopilotSRTKExportDecodeError.tooLarge }
        guard data.contains(where: { !isJSONWhitespace($0) }) else { throw CopilotSRTKExportDecodeError.empty }
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw CopilotSRTKExportDecodeError.notJSON
        }
        guard let object = root as? [String: Any] else { throw CopilotSRTKExportDecodeError.notObject }
        guard (object["schema"] as? String) == CopilotSRTKExport.schema else {
            throw CopilotSRTKExportDecodeError.unsupportedSchema
        }
        guard let version = JSONFields.count(strictNumber(object["schema_version"])),
              version == CopilotSRTKExport.schemaVersion else {
            throw CopilotSRTKExportDecodeError.unsupportedVersion
        }
        guard let producer = object["producer"] as? [String: Any],
              let name = label(producer["name"]) else { throw CopilotSRTKExportDecodeError.invalidField("producer.name") }
        guard let helperVersion = label(producer["helper_version"]) else {
            throw CopilotSRTKExportDecodeError.invalidField("producer.helper_version")
        }
        guard let publishedAt = JSONFields.isoDate(object["published_at"]) else {
            throw CopilotSRTKExportDecodeError.invalidField("published_at")
        }
        let run = try decodeRun(object["run"] as Any)
        if let expectedRunID, run.runID != expectedRunID { throw CopilotSRTKExportDecodeError.runIDMismatch }
        return CopilotSRTKPublication(
            producerName: name, producerVersion: helperVersion, publishedAt: publishedAt, run: run, readAt: readAt
        )
    }

    private static func decodeRun(_ value: Any) throws -> CopilotSRTKRun {
        guard let run = value as? [String: Any] else { throw CopilotSRTKExportDecodeError.invalidField("run") }
        guard let runID = run["run_id"] as? String,
              runID.range(of: runIDPattern, options: .regularExpression) != nil else {
            throw CopilotSRTKExportDecodeError.invalidField("run_id")
        }
        guard (run["mode"] as? String) == "rtk" else { throw CopilotSRTKExportDecodeError.invalidField("mode") }
        guard let state = (run["record_state"] as? String).flatMap(CopilotSRTKRun.RecordState.init(rawValue:)) else {
            throw CopilotSRTKExportDecodeError.invalidField("record_state")
        }
        let launchKind: CopilotSRTKRun.LaunchKind?
        let rawKind = run["launch_kind"]
        if isNull(rawKind) {
            launchKind = nil
        } else if let raw = rawKind as? String, let kind = CopilotSRTKRun.LaunchKind(rawValue: raw) {
            launchKind = kind
        } else {
            throw CopilotSRTKExportDecodeError.invalidField("launch_kind")
        }
        let createdAt = try optionalDate(run["created_at"], key: "created_at")
        let finalizedAt = try optionalDate(run["finalized_at"], key: "finalized_at")
        if state == .activeUnfinalized, finalizedAt != nil {
            throw CopilotSRTKExportDecodeError.invalidField("finalized_at")
        }
        let session = try decodeSession(run["session"])
        let rtk = try decodeMeasurement(run["rtk"], state: state)
        return CopilotSRTKRun(runID: runID, recordState: state, launchKind: launchKind, createdAt: createdAt,
                              finalizedAt: finalizedAt, session: session, rtk: rtk)
    }

    private static func decodeSession(_ value: Any?) throws -> CopilotSRTKSessionLink {
        guard let session = value as? [String: Any] else { throw CopilotSRTKExportDecodeError.invalidField("session") }
        guard let rawCorroboration = session["corroborated_by"] as? [Any],
              rawCorroboration.count <= CopilotSRTKSessionLink.Corroboration.allCases.count else {
            throw CopilotSRTKExportDecodeError.invalidField("session.corroborated_by")
        }
        var corroboration: [CopilotSRTKSessionLink.Corroboration] = []
        for item in rawCorroboration {
            guard let parsed = (item as? String).flatMap(CopilotSRTKSessionLink.Corroboration.init(rawValue:)),
                  !corroboration.contains(parsed) else {
                throw CopilotSRTKExportDecodeError.invalidField("session.corroborated_by")
            }
            corroboration.append(parsed)
        }
        switch session["link"] as? String {
        case "confirmed":
            guard let sessionID = session["id"] as? String, sessionID.utf8.count <= maxSessionIDBytes,
                  SecureFS.isSafeEntryName(sessionID) else {
                throw CopilotSRTKExportDecodeError.invalidField("session.id")
            }
            guard let proof = (session["proof"] as? String).flatMap(CopilotSRTKSessionLink.Proof.init(rawValue:)),
                  !(proof == .singleConversationIDInOwnOTelFile && corroboration.contains(.otelConversation)) else {
                // Includes any proof outside the accepted set (e.g. a
                // directory-discovery basis): the whole export is refused.
                throw CopilotSRTKExportDecodeError.invalidField("session.proof")
            }
            return .confirmed(sessionID: sessionID, proof: proof, corroboratedBy: corroboration)
        case "unknown":
            // An unknown link carries no ID, proof or evidence at all.
            guard isNull(session["id"]), isNull(session["proof"]), corroboration.isEmpty else {
                throw CopilotSRTKExportDecodeError.invalidField("session")
            }
            return .unknown
        default:
            throw CopilotSRTKExportDecodeError.invalidField("session.link")
        }
    }

    private static func decodeMeasurement(_ value: Any?, state: CopilotSRTKRun.RecordState) throws -> CopilotSRTKMeasurement {
        guard let rtk = value as? [String: Any] else { throw CopilotSRTKExportDecodeError.invalidField("rtk") }
        guard let availability = (rtk["availability"] as? String).flatMap(CopilotSRTKMeasurement.Availability.init(rawValue:)) else {
            throw CopilotSRTKExportDecodeError.invalidField("rtk.availability")
        }
        guard let kind = (rtk["measurement"] as? String).flatMap(CopilotSRTKMeasurement.Kind.init(rawValue:)),
              kind == (state == .finalized ? .storedAtFinalization : .measuredWhileActive) else {
            throw CopilotSRTKExportDecodeError.invalidField("rtk.measurement")
        }
        let measuredAt = try optionalDate(rtk["measured_at"], key: "rtk.measured_at")
        guard availability == .available else {
            guard rtk["stats"] == nil || isNull(rtk["stats"]) else {
                throw CopilotSRTKExportDecodeError.invalidField("rtk.stats")
            }
            return CopilotSRTKMeasurement(availability: availability, kind: kind, measuredAt: measuredAt, stats: nil)
        }
        guard let stats = rtk["stats"] as? [String: Any] else { throw CopilotSRTKExportDecodeError.invalidField("rtk.stats") }
        func count(_ key: String) throws -> Int64 {
            guard let value = JSONFields.count(strictNumber(stats[key])) else {
                throw CopilotSRTKExportDecodeError.invalidField("rtk.stats.\(key)")
            }
            return value
        }
        guard let saved = signedCount(stats["total_saved"]) else {
            throw CopilotSRTKExportDecodeError.invalidField("rtk.stats.total_saved")
        }
        let percent: Double?
        guard let rawPercent = stats["avg_savings_pct"] else {
            throw CopilotSRTKExportDecodeError.invalidField("rtk.stats.avg_savings_pct")
        }
        if rawPercent is NSNull {
            percent = nil
        } else if let parsed = finite(rawPercent) {
            percent = parsed
        } else {
            throw CopilotSRTKExportDecodeError.invalidField("rtk.stats.avg_savings_pct")
        }
        let commands = try count("total_commands")
        let input = try count("total_input")
        let output = try count("total_output")
        let totalTime = try count("total_time_ms")
        let averageTime = try count("avg_time_ms")
        let oversized = try count("oversized_excluded")
        let parsed = CopilotSRTKStats(
            commandsTracked: commands,
            estimatedInputTokens: input,
            estimatedOutputTokens: output,
            estimatedSavedTokens: saved,
            totalTimeMs: totalTime,
            averageTimeMs: averageTime,
            oversizedExcluded: oversized,
            averageSavingsPercent: percent
        )
        return CopilotSRTKMeasurement(availability: .available, kind: kind, measuredAt: measuredAt, stats: parsed)
    }

    // MARK: Scalars

    /// A present JSON `null` (absent keys are not null).
    private static func isNull(_ value: Any?) -> Bool {
        guard let value else { return false }
        return value is NSNull
    }

    /// `null` or a valid timestamp; anything else is invalid (never guessed).
    private static func optionalDate(_ value: Any?, key: String) throws -> Date? {
        if isNull(value) { return nil }
        guard let date = JSONFields.isoDate(value) else { throw CopilotSRTKExportDecodeError.invalidField(key) }
        return date
    }

    /// Bounded, display-safe producer label (printable ASCII only).
    private static func label(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty, string.utf8.count <= maxLabelBytes,
              string.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return nil }
        return string
    }

    /// JSON numbers only (no decimal strings).
    private static func strictNumber(_ value: Any?) -> Any? {
        value is String ? nil : value
    }

    /// Signed JSON integer with |value| ≤ 2^53 (booleans, strings, fractions
    /// and larger magnitudes are invalid).
    static func signedCount(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let limit = JSONFields.maxCount
        if number is NSDecimalNumber {
            let text = number.stringValue
            let digits = text.hasPrefix("-") ? String(text.dropFirst()) : text
            guard !digits.isEmpty, digits.utf8.count <= 19, digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let parsed = Int64(text), parsed >= -limit, parsed <= limit else { return nil }
            return parsed
        }
        switch String(cString: number.objCType) {
        case "c", "s", "i", "l", "q":
            let integer = number.int64Value
            return (-limit...limit).contains(integer) ? integer : nil
        case "C", "S", "I", "L", "Q":
            let unsigned = number.uint64Value
            return unsigned <= UInt64(limit) ? Int64(unsigned) : nil
        default:
            let double = number.doubleValue
            guard double.isFinite, abs(double) < Double(limit), double.rounded() == double else { return nil }
            return Int64(double)
        }
    }

    /// Finite JSON number (not a boolean or string); sign not restricted.
    static func finite(_ value: Any) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}

// MARK: - Accepted snapshot and session projection

/// One successful refresh of the publication folder. Memory only.
public struct CopilotSRTKExportSnapshot: Sendable, Equatable {
    /// Accepted publications (at most `CopilotSRTKExport.maxFiles`), newest
    /// `publishedAt` first; run IDs unique (one file per run).
    public let publications: [CopilotSRTKPublication]
    /// When the Watcher completed this refresh (listing + checks). Not a
    /// file read time and not an RTK measurement time.
    public let checkedAt: Date
    /// `false` when the publication folder does not exist (yet).
    public let folderPresent: Bool
    /// Publication files refused this refresh (unsafe, oversized, invalid,
    /// changed while read); they mark no session.
    public let refusedFiles: Int
    /// Valid-looking publication files beyond the newest `maxFiles` (plus at
    /// least one when the folder listing itself hit `maxListedEntries`);
    /// not read this refresh.
    public let omittedFiles: Int

    public init(
        publications: [CopilotSRTKPublication], checkedAt: Date, folderPresent: Bool,
        refusedFiles: Int = 0, omittedFiles: Int = 0
    ) {
        self.publications = publications
        self.checkedAt = checkedAt
        self.folderPresent = folderPresent
        self.refusedFiles = refusedFiles
        self.omittedFiles = omittedFiles
    }

    /// Most recent content read among the accepted publications.
    public var lastFileReadAt: Date? { publications.map(\.readAt).max() }
}

/// How current one publication is for badges (computed at display time).
public enum CopilotSRTKFreshness: Sendable, Equatable {
    /// Active: published within `activeMaxAge`; finalized: finalized within
    /// `finalizedMaxAge`. Both tolerate `futureTolerance` of clock skew.
    case current
    /// Active publication not refreshed for longer than `activeMaxAge` (the
    /// launch may have ended without finalizing, or its publisher stopped).
    case activeExpired
    /// Finalized longer ago than `finalizedMaxAge`, or no finalization time.
    case finalizedOld
    /// Dated further ahead than `futureTolerance`.
    case future
}

/// Pure projection used for the session badge. It returns links only when
/// publications prove them; in every other case (feature off, nothing read,
/// the latest refresh failed, a publication expired, too old or dated in the
/// future, the link is unknown) it returns nothing, so session and sub-agent
/// rows show no RTK mention at all. Sub-agents are never projected: the
/// publications carry no sub-agent → launch proof.
public enum CopilotSRTKSessionBadges {
    /// An active (not finalized) publication stops counting when it was not
    /// refreshed successfully for this long (the producer refreshes about
    /// every 30 s). A current one still does not prove a process is alive.
    public static let activeMaxAge: TimeInterval = 2 * 60
    /// A finalized launch counts for this long after its finalization time.
    public static let finalizedMaxAge: TimeInterval = 24 * 60 * 60
    /// Tolerated clock skew for times dated slightly in the future.
    public static let futureTolerance: TimeInterval = 5 * 60

    /// Inclusive bounds: exactly at a limit still counts as current.
    public static func freshness(_ publication: CopilotSRTKPublication, now: Date) -> CopilotSRTKFreshness {
        guard now.timeIntervalSince(publication.publishedAt) >= -futureTolerance else { return .future }
        switch publication.run.recordState {
        case .activeUnfinalized:
            return now.timeIntervalSince(publication.publishedAt) <= activeMaxAge ? .current : .activeExpired
        case .finalized:
            guard let finalizedAt = publication.run.finalizedAt else { return .finalizedOld }
            let age = now.timeIntervalSince(finalizedAt)
            if age < -futureTolerance { return .future }
            return age <= finalizedMaxAge ? .current : .finalizedOld
        }
    }

    public static func links(
        snapshot: CopilotSRTKExportSnapshot?, latestRefreshSucceeded: Bool, now: Date
    ) -> [String: CopilotSRTKSessionLinks] {
        guard let snapshot, latestRefreshSucceeded else { return [:] }
        var grouped: [String: [CopilotSRTKPublication]] = [:]
        var order: [String] = []
        var seen = Set<String>()
        for publication in snapshot.publications {
            guard seen.insert(publication.run.runID).inserted,
                  let sessionID = publication.run.session.confirmedSessionID,
                  freshness(publication, now: now) == .current else { continue }
            if grouped[sessionID] == nil { order.append(sessionID) }
            grouped[sessionID, default: []].append(publication)
        }
        var result: [String: CopilotSRTKSessionLinks] = [:]
        for sessionID in order {
            let publications = grouped[sessionID] ?? []
            result[sessionID] = CopilotSRTKSessionLinks(
                sessionID: sessionID, publications: publications, checkedAt: snapshot.checkedAt
            )
        }
        return result
    }
}

/// Current, confirmed RTK launches for one session (exact session-ID match
/// only). It proves that these launches ran in RTK mode in that session —
/// not that the session as a whole, its other launches or any sub-agent
/// did, and not that any process is still running.
public struct CopilotSRTKSessionLinks: Sendable, Equatable {
    public let sessionID: String
    /// Confirmed, current publications, newest first; each run ID once.
    public let publications: [CopilotSRTKPublication]
    public let checkedAt: Date

    public init(sessionID: String, publications: [CopilotSRTKPublication], checkedAt: Date) {
        self.sessionID = sessionID
        self.publications = publications
        self.checkedAt = checkedAt
    }

    public var runs: [CopilotSRTKRun] { publications.map(\.run) }
    /// Launches whose record was not finalized when last published.
    public var notFinalized: Int { runs.filter { $0.recordState == .activeUnfinalized }.count }
    public var latestPublishedAt: Date? { publications.map(\.publishedAt).max() }
}
