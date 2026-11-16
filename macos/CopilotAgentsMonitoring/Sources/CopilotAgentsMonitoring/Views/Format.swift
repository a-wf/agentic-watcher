import CAMCore
import Foundation

enum Format {
    static func counted<N: BinaryInteger>(_ count: N, _ singular: String, plural: String? = nil) -> String {
        "\(count) \(count == 1 ? singular : (plural ?? singular + "s"))"
    }

    static func basisName(_ basis: UsageBasis) -> String {
        basis == .otelChatSpan ? "Measured" : basis.shortName
    }

    static func freshness(
        generatedAt: Date?, refreshing: Bool, status: String?,
        completedAt: Date?, backfilling: Bool, now: Date
    ) -> String {
        if refreshing { return "Refreshing…" }
        if let status, status != "Refreshed" { return status }
        let justCompleted = status == "Refreshed" && completedAt.map {
            let age = now.timeIntervalSince($0)
            return age >= 0 && age < 5
        } == true
        if backfilling { return justCompleted ? "Refreshed · Updating history…" : "Updating history…" }
        if justCompleted { return "Refreshed" }
        return generatedAt.map { "Updated \(relative($0, now: now))" } ?? "Starting…"
    }

    /// Compact token count: 950, 12.3K, 4.56M, 1.2B.
    static func tokens(_ value: Int64) -> String {
        let v = Double(value)
        switch abs(v) {
        case ..<1_000: return "\(value)"
        case ..<1_000_000: return trim(v / 1_000) + "K"
        case ..<1_000_000_000: return trim(v / 1_000_000) + "M"
        default: return trim(v / 1_000_000_000) + "B"
        }
    }

    private static func trim(_ v: Double) -> String {
        v >= 100 ? String(format: "%.0f", v) : v >= 10 ? String(format: "%.1f", v) : String(format: "%.2f", v)
    }

    /// Unknown is rendered as an em dash, never as 0. A trailing `*` marks a
    /// sum where only some contributing facts reported the field.
    static func stat(_ stat: TokenStat, facts: Int64) -> String {
        guard !stat.isUnknown else { return "—" }
        return tokens(stat.sum) + (stat.known < facts ? "*" : "")
    }

    static func statAccessibility(_ stat: TokenStat, facts: Int64) -> String {
        guard !stat.isUnknown else { return "unknown" }
        if stat.known < facts { return "\(stat.sum), reported by \(stat.known) of \(facts)" }
        return "\(stat.sum)"
    }

    static func relative(_ date: Date?, now: Date) -> String {
        guard let date else { return "time unknown" }
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<5: return "just now"
        case ..<60: return "\(Int(seconds))s ago"
        case ..<3_600: return "\(Int(seconds / 60))m ago"
        case ..<86_400: return "\(Int(seconds / 3_600))h ago"
        default: return "\(Int(seconds / 86_400))d ago"
        }
    }

    static func duration(milliseconds: Int64) -> String {
        let total = Int(milliseconds / 1_000)
        if total < 60 { return "\(total)s" }
        if total < 3_600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3_600)h \((total % 3_600) / 60)m"
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func shortKey(_ key: String) -> String {
        key.count > 12 ? String(key.prefix(8)) + "…" : key
    }

    static func dayLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEEEE")
        return formatter.string(from: date)
    }

    static func dateTime(_ date: Date?) -> String {
        guard let date else { return "unknown" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// Presentation only: keep the core reasons and coverage level unchanged.
struct CoveragePresentation {
    let neutralHistory: String?
    let warningReasons: [String]

    init(source: SourceCoverage) {
        let excluded = source.filesExcludedByWindow
        neutralHistory = excluded > 0
            ? "\(Format.counted(excluded, "file")) not read by design. Adjust Settings → Backfill window to include older history."
            : nil
        // Match only the exact reason emitted by SourceCoverage.finalize,
        // and only when its structured counter and root state establish it.
        let scopeReason = "\(excluded) file(s) older than the backfill window not read"
        let c = source.counters
        let refused = source.rejected.values.reduce(0, +)
        // Exact generated-copy wrappers only; unknown diagnostic reasons pass
        // through unchanged. These do not alter the core reasons contract.
        let displayReasons: [(String, String)] = [
            ("\(refused) entr(y/ies) refused", "\(Format.counted(refused, "entry", plural: "entries")) refused"),
            ("\(source.filesWithPendingTail) file(s) end in an unterminated record", "\(Format.counted(source.filesWithPendingTail, "file")) with an unterminated record"),
            ("\(c.oversize) record(s) over the size bound skipped", "\(Format.counted(c.oversize, "record")) over the size bound skipped"),
            ("\(c.malformed + c.nonObject) malformed record(s)", Format.counted(c.malformed + c.nonObject, "malformed record")),
            ("\(c.unrecognized) record(s) with unrecognized shape", "\(Format.counted(c.unrecognized, "record")) with unrecognized shape"),
            ("\(c.missingIdentifier) record(s) missing an identifier", "\(Format.counted(c.missingIdentifier, "record")) missing an identifier"),
            ("\(c.cappedRecords) per-record bound occurrence(s) (spans, attributes, or models); excess skipped", "\(Format.counted(c.cappedRecords, "per-record bound occurrence")) (spans, attributes, or models); excess skipped"),
            ("\(source.generationResets) file replacement/truncation(s) re-read; totals may overlap", "\(Format.counted(source.generationResets, "file replacement/truncation")) re-read; totals may overlap")
        ]
        warningReasons = source.reasons.filter {
            !(source.rootStatus == .available && excluded > 0 && $0 == scopeReason)
        }.map { reason in
            displayReasons.first { $0.0 == reason }?.1 ?? reason
        }
    }
}

/// Foundation-only seam for the chart's text and non-color state markers.
struct HistoryDayPresentation {
    let totals: UsageTotals

    var hasFacts: Bool { totals.facts > 0 }
    var partial: Bool {
        hasFacts && (totals.input.known < totals.facts || totals.output.known < totals.facts)
    }
    var knownValue: Int64 {
        max(0, TokenStat.saturatingAdd(totals.input.sum, totals.output.sum))
    }
    var marker: String {
        if !hasFacts { return "—" }
        if totals.input.isUnknown && totals.output.isUnknown { return "?" }
        if knownValue == 0 { return partial ? "0*" : "0" }
        return partial ? "*" : ""
    }
    var summary: String {
        guard hasFacts else { return "No usage recorded" }
        return "\(Format.stat(totals.input, facts: totals.facts)) input / \(Format.stat(totals.output, facts: totals.facts)) output · \(Format.counted(totals.facts, "call"))"
    }
    var caveat: String? {
        partial ? "Input/output partially reported or unknown; — means unknown, not zero. * marks a field reported by only some calls." : nil
    }
    var accessibility: String {
        guard hasFacts else { return "No usage recorded" }
        return "input \(Format.statAccessibility(totals.input, facts: totals.facts)), output \(Format.statAccessibility(totals.output, facts: totals.facts)), \(Format.counted(totals.facts, "call"))"
            + (partial ? ", input/output partially reported or unknown" : "")
    }
}
