import CAMCore
import Foundation

enum Format {
    /// "1 file" / "3 files". In another interface language the noun comes
    /// from the table key "#" + singular (Chinese has no plural forms and
    /// carries its own measure word, e.g. "3 个文件"); without one, English.
    static func counted<N: BinaryInteger>(_ count: N, _ singular: String, plural: String? = nil) -> String {
        if !Localization.isEnglish {
            let key = "#" + singular
            let noun = L(key)
            if noun != key { return "\(count) \(noun)" }
        }
        return "\(count) \(count == 1 ? singular : (plural ?? singular + "s"))"
    }

    static func basisName(_ basis: UsageBasis) -> String {
        basis == .otelChatSpan ? L("Measured") : LD(basis.shortName)
    }

    static func freshness(
        generatedAt: Date?, refreshing: Bool, status: String?,
        completedAt: Date?, backfilling: Bool, now: Date
    ) -> String {
        if refreshing { return L("Scan pending…") }
        // `status` is the model's fixed English text (compared as such);
        // only its display is translated.
        if let status, status != "Refreshed" { return LD(status) }
        let justCompleted = status == "Refreshed" && completedAt.map {
            let age = now.timeIntervalSince($0)
            return age >= 0 && age < 5
        } == true
        if backfilling { return justCompleted ? L("Pass done · More history pending") : L("Updating history…") }
        if justCompleted { return L("Scan pass done") }
        return generatedAt.map { L("Updated {0}", relative($0, now: now)) } ?? L("Starting…")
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
        guard !stat.isUnknown else { return L("unknown") }
        if stat.known < facts { return L("{0}, reported by {1} of {2}", stat.sum, stat.known, facts) }
        return "\(stat.sum)"
    }

    static func relative(_ date: Date?, now: Date) -> String {
        guard let date else { return L("time unknown") }
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<5: return L("just now")
        case ..<60: return L("{0}s ago", Int(seconds))
        case ..<3_600: return L("{0}m ago", Int(seconds / 60))
        case ..<86_400: return L("{0}h ago", Int(seconds / 3_600))
        default: return L("{0}d ago", Int(seconds / 86_400))
        }
    }

    static func duration(milliseconds: Int64) -> String {
        let total = Int(milliseconds / 1_000)
        if total < 60 { return L("{0}s", total) }
        if total < 3_600 { return L("{0}m {1}s", total / 60, total % 60) }
        return L("{0}h {1}m", total / 3_600, (total % 3_600) / 60)
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func shortKey(_ key: String) -> String {
        key.count > 12 ? String(key.prefix(8)) + "…" : key
    }

    static func dayLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        if !Localization.isEnglish { formatter.locale = Localization.formatLocale }
        formatter.setLocalizedDateFormatFromTemplate("EEEEE")
        return formatter.string(from: date)
    }

    /// A date without time ("Dec 3, 2026"; the interface language's format).
    static func date(_ date: Date, style: Date.FormatStyle.DateStyle = .abbreviated) -> String {
        guard !Localization.isEnglish else { return date.formatted(date: style, time: .omitted) }
        return date.formatted(Date.FormatStyle(date: style, time: .omitted).locale(Localization.formatLocale))
    }

    static func dateTime(_ date: Date?) -> String {
        guard let date else { return L("unknown") }
        guard !Localization.isEnglish else { return date.formatted(date: .abbreviated, time: .shortened) }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(Localization.formatLocale))
    }
}

/// Presentation only: keep the core reasons and coverage level unchanged.
struct CoveragePresentation {
    let neutralHistory: String?
    let warningReasons: [String]

    init(source: SourceCoverage) {
        let excluded = source.filesExcludedByWindow
        neutralHistory = excluded > 0
            ? L("{0} not read by design. Adjust Settings → Backfill window to include older history.", Format.counted(excluded, "file"))
            : nil
        // Match only the exact reason emitted by SourceCoverage.finalize,
        // and only when its structured counter and root state establish it.
        let scopeReason = "\(excluded) file(s) older than the backfill window not read"
        let c = source.counters
        let refused = source.rejected.values.reduce(0, +)
        // Exact generated-copy wrappers only; unknown diagnostic reasons pass
        // through unchanged. These do not alter the core reasons contract.
        let displayReasons: [(String, String)] = [
            ("\(refused) entr(y/ies) refused", L("{0} refused", Format.counted(refused, "entry", plural: "entries"))),
            ("\(source.filesWithPendingTail) file(s) end in an unterminated record", L("{0} with an unterminated record", Format.counted(source.filesWithPendingTail, "file"))),
            ("\(c.oversize) record(s) over the size bound skipped", L("{0} over the size bound skipped", Format.counted(c.oversize, "record"))),
            ("\(c.malformed + c.nonObject) malformed record(s)", Format.counted(c.malformed + c.nonObject, "malformed record")),
            ("\(c.unrecognized) record(s) with unrecognized shape", L("{0} with unrecognized shape", Format.counted(c.unrecognized, "record"))),
            ("\(c.missingIdentifier) record(s) missing an identifier", L("{0} missing an identifier", Format.counted(c.missingIdentifier, "record"))),
            ("\(c.cappedRecords) per-record bound occurrence(s) (spans, attributes, or models); excess skipped", L("{0} (spans, attributes, or models); excess skipped", Format.counted(c.cappedRecords, "per-record bound occurrence"))),
            ("\(source.generationResets) file replacement/truncation(s) re-read; totals may overlap", L("{0} re-read; totals may overlap", Format.counted(source.generationResets, "file replacement/truncation")))
        ]
        warningReasons = source.reasons.filter {
            !(source.rootStatus == .available && excluded > 0 && $0 == scopeReason)
        }.map { reason in
            // Other core reasons: fixed English text, translated for display.
            displayReasons.first { $0.0 == reason }?.1 ?? LD(reason)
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
        guard hasFacts else { return L("No usage recorded") }
        return L("{0} input / {1} output · {2}", Format.stat(totals.input, facts: totals.facts),
                 Format.stat(totals.output, facts: totals.facts), Format.counted(totals.facts, "call"))
    }
    var caveat: String? {
        partial ? L("Input/output partially reported or unknown; — means unknown, not zero. * marks a field reported by only some calls.") : nil
    }
    var accessibility: String {
        guard hasFacts else { return L("No usage recorded") }
        return L("input {0}, output {1}, {2}", Format.statAccessibility(totals.input, facts: totals.facts),
                 Format.statAccessibility(totals.output, facts: totals.facts), Format.counted(totals.facts, "call"))
            + (partial ? L(", input/output partially reported or unknown") : "")
    }
}
