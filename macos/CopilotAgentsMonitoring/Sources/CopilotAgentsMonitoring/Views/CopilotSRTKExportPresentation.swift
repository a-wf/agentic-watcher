import CAMCore
import Foundation

/// Pure, SwiftUI-free text for the optional "copilot-s — RTK per launch"
/// card and its session badge (compiled by an app-source harness like
/// `RTKDiagnosticsPresentation`). Dates are passed in pre-formatted so
/// output is deterministic.
///
/// Wording rules: per-launch figures of `copilot-s --rtk` launches that the
/// toolkit publishes automatically (private per-launch RTK databases), never
/// the global RTK history, never summed across launches/sessions/resumes, no
/// cost or billing claims; check, read, publish and measurement times are
/// distinct; "not finalized" is a record state, not "running", and a linked
/// launch is not proof any process is alive; a session link covers one
/// launch only (never the whole session or its sub-agents); unknown links
/// and missing figures are said as such in this card only — session and
/// sub-agent rows show nothing unless a current link is proven.
enum CopilotSRTKExportPresentation {
    struct Metric: Equatable {
        let label: String
        let value: String
    }

    static let title = "copilot-s — RTK per launch"
    /// Public toolkit repository (the publication producer).
    static let toolkitURL = "https://github.com/a-wf/copilot-workbench"
    /// The card lists at most this many launches (newest first); the rest
    /// are counted, never silently dropped or summed.
    static let maxListedRuns = 8

    static let scopeText = "RTK figures of copilot-s --rtk launches, published automatically by the toolkit, each from that launch's private RTK database. Separate from the global RTK card (RTK's default history) and from every Copilot figure: never summed across launches, sessions or resumes, and no cost or billing claim."

    static let updateText = "Updates automatically: a running copilot-s --rtk launch republishes its figures about every \(CopilotSRTKExport.producerIntervalSeconds) s, and finalized launches publish their stored figures. This card re-checks \(CopilotSRTKExport.displayPath) when it changes (at least every \(Int(CopilotSRTKExportMonitor.defaultPollInterval)) s). Reading never runs RTK or the toolkit."

    static let howItWorks = "Only launches started through an updated copilot-s publish while they run: a launch already running from an older copilot-s needs to be reopened or resumed through the updated launcher. Recently finalized launches are backfilled automatically when copilot-s starts a launch. Read-only here: owned by you, no symlinks, at most \(CopilotSRTKExport.maxFileBytes / 1024) KiB per file and \(CopilotSRTKExport.maxFiles) files; kept in memory only."

    static let attributionNote = "A session link means that one launch ran in RTK mode in that session, proven by its own evidence; it does not mean the whole session, its other launches or its sub-agents used RTK, and it does not prove any process is still running. Sub-agents are never marked, and launches without a proven link mark no session."

    static let estimateNote = "Token figures are RTK's own estimates from output size, not tokenizer counts, billed tokens or cost savings. Saved tokens and the average may be negative when RTK made output larger."

    // MARK: Status

    static func statusLine(
        snapshot: CopilotSRTKExportSnapshot?, error: CopilotSRTKExportReadError?, failedAt: String?
    ) -> String? {
        if let error {
            let when = failedAt.map { " (\($0))" } ?? ""
            return snapshot != nil
                ? "Last check failed\(when): \(error.message) The launches below are from an earlier check (stale) and mark no session."
                : "Check failed\(when): \(error.message)"
        }
        guard let snapshot else { return "Checking for publications…" }
        if !snapshot.folderPresent {
            return "No publications yet. They appear automatically once a copilot-s --rtk launch runs or finalizes."
        }
        return snapshot.publications.isEmpty ? "No launch publications in the folder." : nil
    }

    /// Footer: the Watcher's check time and latest file read time, kept
    /// distinct from each launch's publish and RTK measurement times.
    static func footerLine(checkedAt: String, lastReadAt: String?) -> String {
        var line = "Checked \(checkedAt)"
        if let lastReadAt { line += " · newest file read \(lastReadAt)" }
        line += ". A check or read is not an RTK measurement: each launch shows when it was published and measured."
        return line
    }

    static func countLine(_ snapshot: CopilotSRTKExportSnapshot, now: Date) -> String {
        let publications = snapshot.publications
        let current = publications.filter { CopilotSRTKSessionBadges.freshness($0, now: now) == .current }.count
        let linked = publications.filter {
            $0.run.session.confirmedSessionID != nil && CopilotSRTKSessionBadges.freshness($0, now: now) == .current
        }.count
        var parts = ["\(publications.count) launch\(publications.count == 1 ? "" : "es") published"]
        parts.append("\(current) current")
        parts.append("\(linked) marking a session")
        if snapshot.refusedFiles > 0 { parts.append("\(snapshot.refusedFiles) refused") }
        if snapshot.omittedFiles > 0 { parts.append("\(snapshot.omittedFiles) not read (limit)") }
        return parts.joined(separator: " · ")
    }

    /// `nil` when every launch is listed.
    static func omittedLine(totalRuns: Int) -> String? {
        let omitted = totalRuns - maxListedRuns
        guard omitted > 0 else { return nil }
        return "\(omitted) older launch\(omitted == 1 ? "" : "es") not listed here."
    }

    // MARK: One launch

    static func runTitle(_ run: CopilotSRTKRun) -> String {
        "Run \(String(run.runID.prefix(8)))"
    }

    /// Record state plus freshness; never "running".
    static func stateText(_ publication: CopilotSRTKPublication, freshness: CopilotSRTKFreshness, publishedAt: String) -> String {
        switch (publication.run.recordState, freshness) {
        case (_, .future):
            return "dated in the future (marks no session)"
        case (.activeUnfinalized, .current):
            return "not finalized · published \(publishedAt)"
        case (.activeUnfinalized, _):
            return "not finalized · no update since \(publishedAt) (marks no session)"
        case (.finalized, .current):
            return "finalized"
        case (.finalized, _):
            return "finalized · outside the \(Int(CopilotSRTKSessionBadges.finalizedMaxAge / 3600)) h badge window (marks no session)"
        }
    }

    /// Measurement kind and time (or why there is none).
    static func measurementText(_ run: CopilotSRTKRun, measuredAt: String?) -> String {
        let source: String
        switch run.rtk.kind {
        case .storedAtFinalization: source = "stored at finalization"
        case .measuredWhileActive: source = "measured while not finalized"
        }
        let when = measuredAt.map { " \($0)" } ?? ""
        switch run.rtk.availability {
        case .available: return "RTK figures \(source)\(when)"
        case .noneRecorded: return "No RTK command recorded (\(source)\(when))"
        case .unavailable: return "RTK figures unavailable (\(source)); nothing is shown as zero"
        }
    }

    static func sessionText(_ run: CopilotSRTKRun, sessionLabel: String?) -> String {
        switch run.session {
        case .confirmed(let sessionID, let proof, let corroboration):
            var text = "Session \(sessionLabel ?? sessionID) · proof: \(proofText(proof))"
            if !corroboration.isEmpty {
                text += " (corroborated by \(corroboration.map(corroborationText).joined(separator: ", ")))"
            }
            return text
        case .unknown:
            return "Session link unknown (no explicit proof in this launch's own evidence); not attributed to any session"
        }
    }

    static func proofText(_ proof: CopilotSRTKSessionLink.Proof) -> String {
        switch proof {
        case .launcherSelectedResume: return "resume of this session recorded by the launcher"
        case .singleConversationIDInOwnOTelFile: return "single conversation in the launch's own telemetry file"
        }
    }

    static func corroborationText(_ value: CopilotSRTKSessionLink.Corroboration) -> String {
        switch value {
        case .rtkHook: return "RTK hook"
        case .otelConversation: return "telemetry conversation"
        }
    }

    static func metrics(_ stats: CopilotSRTKStats) -> [Metric] {
        [
            Metric(label: "Commands tracked", value: TokenFormat.grouped(stats.commandsTracked)),
            Metric(label: "Est. tokens saved", value: TokenFormat.grouped(stats.estimatedSavedTokens)),
            Metric(label: "Est. input → output tokens",
                   value: "\(TokenFormat.grouped(stats.estimatedInputTokens)) → \(TokenFormat.grouped(stats.estimatedOutputTokens))"),
            Metric(label: "Average savings (RTK-reported)", value: percent(stats.averageSavingsPercent))
        ]
    }

    /// One decimal, sign kept; `nil` is "not reported", never 0 %.
    static func percent(_ value: Double?) -> String {
        guard let value else { return "not reported" }
        return String(format: "%.1f%%", value)
    }

    // MARK: Session badge (only for current, proven links)

    static func badgeText(_ links: CopilotSRTKSessionLinks) -> String {
        links.runs.count == 1 ? "RTK launch linked" : "RTK launches linked ×\(links.runs.count)"
    }

    static func badgeHelp(_ links: CopilotSRTKSessionLinks, checkedAt: String) -> String {
        let count = links.runs.count
        var text = "copilot-s publications (checked \(checkedAt)) prove that \(count) copilot-s --rtk launch\(count == 1 ? "" : "es") ran in this session."
        let notFinalized = links.notFinalized
        if notFinalized > 0 {
            text += " \(notFinalized) of them \(notFinalized == 1 ? "was" : "were") not finalized when last published (within the last \(Int(CopilotSRTKSessionBadges.activeMaxAge / 60)) min); that does not prove a process is still running."
        }
        text += " This does not mean the whole session, its other launches or its sub-agents used RTK. Updates automatically; per-launch figures are in Tokens › Home."
        return text
    }
}
