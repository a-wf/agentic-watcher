import Foundation
@testable import CAMCore

/// Compiled beside the actual Format.swift and linked against the test-built
/// CAMCore. Only value fixtures: no AppModel, source roots, defaults, or UI.
@main
enum PresentationHelpersChecks {
    static func main() {
        let group = CommandLine.arguments.dropFirst().first ?? ""
        switch group {
        case "counts": counts()
        case "freshness": freshness()
        case "coverage-scope": coverageScope()
        case "coverage-warnings": coverageWarnings()
        case "history-states": historyStates()
        case "history-partial-overflow": historyPartialAndOverflow()
        case "tokens-format": TokenPresentationChecks.format()
        case "tokens-billing": TokenPresentationChecks.billing()
        case "tokens-billing-cost-contract": TokenPresentationChecks.billingCostContract()
        case "tokens-toolkit-coverage": TokenDetailChecks.toolkitCoverage()
        case "tokens-heatmap-cost": TokenPresentationChecks.heatmapCost()
        case "tokens-preferences": TokenPresentationChecks.preferences()
        case "tokens-detail-targets": TokenDetailChecks.targets()
        case "tokens-detail-snapshots": TokenDetailChecks.snapshots()
        case "tokens-detail-session-bound": TokenDetailChecks.sessionBound()
        case "tokens-detail-date-labels": TokenDetailChecks.dateLabels()
        case "tokens-detail-chart-midpoints": TokenDetailChecks.chartMidpoints()
        default: fatalError("Unknown presentation check group")
        }
        print("PASS \(group)")
    }

    private static func counts() {
        for (count, noun) in [(0, "sessions"), (1, "session"), (7, "sessions")] {
            assert(Format.counted(count, "session") == "\(count) \(noun)")
            assert(Format.counted(Int64(count), "main session") == "\(count) main \(noun)")
        }
        assert(Format.counted(UInt(0), "entry", plural: "entries") == "0 entries")
        assert(Format.counted(UInt(1), "entry", plural: "entries") == "1 entry")
        assert(Format.counted(UInt(2), "entry", plural: "entries") == "2 entries")
    }

    private static func freshness() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let generated = now.addingTimeInterval(-90)
        func text(
            age: TimeInterval? = nil, status: String? = "Refreshed",
            refreshing: Bool = false, backfilling: Bool = false,
            hasSnapshot: Bool = true
        ) -> String {
            Format.freshness(
                generatedAt: hasSnapshot ? generated : nil, refreshing: refreshing,
                status: status, completedAt: age.map { now.addingTimeInterval(-$0) },
                backfilling: backfilling, now: now
            )
        }
        for age in [0.0, 4.999] {
            assert(text(age: age) == "Scan pass done")
            assert(text(age: age, backfilling: true) == "Pass done · More history pending")
        }
        for age in [5.0, 60.0, -1.0] {
            assert(text(age: age) == "Updated 1m ago",
                   "Completion must expire at five seconds; future timestamps are not fresh")
            assert(text(age: age, backfilling: true) == "Updating history…")
        }
        assert(text() == "Updated 1m ago", "A status without a completion timestamp is not transient")
        assert(text(age: 0, status: nil) == "Updated 1m ago")
        assert(text(age: 0, status: "Refresh requested…", backfilling: true) == "Refresh requested…")
        assert(text(age: 0, status: "Refresh failed", backfilling: true) == "Refresh failed")
        assert(text(age: 0, status: "Refresh failed", refreshing: true) == "Scan pending…")
        assert(text(age: 0, refreshing: true, backfilling: true) == "Scan pending…")
        assert(text(status: nil, hasSnapshot: false) == "Starting…")
        assert(text(age: 5, hasSnapshot: false) == "Starting…")
        assert(text(status: nil, backfilling: true, hasSnapshot: false) == "Updating history…")
        Localization.language = .simplifiedChinese
        assert(text(age: 0, refreshing: true) == "正在等待扫描完成…")
        assert(text(age: 0, backfilling: true) == "本轮完成 · 仍有历史待处理")
        assert(text(age: 0) == "本轮扫描完成")
    }

    private static func coverageScope() {
        for count in [0, 1, 3] {
            var source = SourceCoverage(kind: .otel, rootStatus: .available)
            source.filesExcludedByWindow = count
            source.finalize()
            let reasons = source.reasons
            let presentation = CoveragePresentation(source: source)
            if count == 0 {
                assert(presentation.neutralHistory == nil)
                assert(source.level == .complete)
            } else {
                let noun = count == 1 ? "file" : "files"
                assert(presentation.neutralHistory ==
                       "\(count) \(noun) not read by design. Adjust Settings → Backfill window to include older history.")
                assert(source.level == .partial, "Display-only neutral copy must not change coverage")
            }
            assert(presentation.warningReasons.isEmpty)
            assert(source.reasons == reasons, "Core reasons must remain unchanged")
        }

        // A look-alike reason is not safely suppressible without both the
        // structured count and the available-root state.
        var noCounter = SourceCoverage(kind: .otel, rootStatus: .available)
        noCounter.reasons = ["1 file(s) older than the backfill window not read"]
        assert(CoveragePresentation(source: noCounter).warningReasons == noCounter.reasons)
        assert(CoveragePresentation(source: noCounter).neutralHistory == nil)
        var missingRoot = SourceCoverage(kind: .otel, rootStatus: .missing)
        missingRoot.filesExcludedByWindow = 1
        missingRoot.finalize()
        missingRoot.reasons.append("1 file(s) older than the backfill window not read")
        assert(CoveragePresentation(source: missingRoot).warningReasons == missingRoot.reasons)
        assert(missingRoot.level == .unavailable)
    }

    private static func coverageWarnings() {
        var source = SourceCoverage(kind: .sessionEvents, rootStatus: .available)
        source.filesExcludedByWindow = 2
        source.enumerationFailed = true
        source.enumerationTruncated = true
        source.rejected = [.symbolicLink: 1]
        source.pendingBackfillBytes = 10
        source.filesWithPendingTail = 1
        source.counters.oversize = 1
        source.counters.malformed = 1
        source.counters.nonObject = 1
        source.counters.unrecognized = 2
        source.counters.missingIdentifier = 1
        source.counters.cappedRecords = 1
        source.generationResets = 1
        source.finalize()
        let unknownReasons = [
            "Synthetic warning: older than the backfill window not read",
            "99 file(s) older than the backfill window not read"
        ]
        source.reasons += unknownReasons
        let originalReasons = source.reasons
        let presentation = CoveragePresentation(source: source)
        assert(presentation.neutralHistory != nil)
        assert(presentation.warningReasons == [
            "Directory listing failed",
            "Entry limit reached; some files not listed",
            "1 entry refused",
            "Backfill in progress",
            "1 file with an unterminated record",
            "1 record over the size bound skipped",
            "2 malformed records",
            "2 records with unrecognized shape",
            "1 record missing an identifier",
            "1 per-record bound occurrence (spans, attributes, or models); excess skipped",
            "1 file replacement/truncation re-read; totals may overlap"
        ] + unknownReasons, "Only the exact structured history exclusion is neutral; real/unknown warnings survive")
        assert(source.reasons == originalReasons && source.level == .partial)
    }

    private static func totals(
        facts: Int64 = 1, input: TokenStat = TokenStat(), output: TokenStat = TokenStat()
    ) -> UsageTotals {
        var result = UsageTotals()
        result.facts = facts
        result.input = input
        result.output = output
        return result
    }

    private static func historyStates() {
        let noData = HistoryDayPresentation(totals: UsageTotals())
        assert(!noData.hasFacts && !noData.partial && noData.knownValue == 0)
        assert(noData.marker == "—" && noData.summary == "No usage recorded")
        assert(noData.accessibility == "No usage recorded" && noData.caveat == nil)

        let unknown = HistoryDayPresentation(totals: totals())
        assert(unknown.hasFacts && unknown.partial && unknown.knownValue == 0)
        assert(unknown.marker == "?")
        assert(unknown.summary == "— input / — output · 1 call")
        assert(unknown.accessibility ==
               "input unknown, output unknown, 1 call, input/output partially reported or unknown")
        assert(unknown.caveat?.contains("— means unknown, not zero") == true)

        let zero = HistoryDayPresentation(totals: totals(
            input: TokenStat(sum: 0, known: 1), output: TokenStat(sum: 0, known: 1)
        ))
        assert(zero.hasFacts && !zero.partial && zero.knownValue == 0)
        assert(zero.marker == "0" && zero.caveat == nil)
        assert(zero.summary == "0 input / 0 output · 1 call")
        assert(zero.accessibility == "input 0, output 0, 1 call")

        let complete = HistoryDayPresentation(totals: totals(
            facts: 2, input: TokenStat(sum: 12, known: 2), output: TokenStat(sum: 8, known: 2)
        ))
        assert(complete.knownValue == 20 && !complete.partial && complete.marker.isEmpty)
        assert(complete.summary == "12 input / 8 output · 2 calls")
        assert(complete.accessibility == "input 12, output 8, 2 calls")
        assert(complete.caveat == nil)

        // Date text is delegated to Foundation; no fixed locale/time zone
        // assumption, and the absence of a timestamp remains explicit.
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        assert(Format.dateTime(date) == date.formatted(date: .abbreviated, time: .shortened))
        assert(Format.dateTime(nil) == "unknown")
    }

    private static func historyPartialAndOverflow() {
        let inputOnly = HistoryDayPresentation(totals: totals(input: TokenStat(sum: 12, known: 1)))
        assert(inputOnly.partial && inputOnly.marker == "*" && inputOnly.knownValue == 12)
        assert(inputOnly.summary == "12 input / — output · 1 call",
               "A missing output field must not become zero")
        assert(inputOnly.accessibility ==
               "input 12, output unknown, 1 call, input/output partially reported or unknown")
        let outputOnly = HistoryDayPresentation(totals: totals(output: TokenStat(sum: 8, known: 1)))
        assert(outputOnly.summary == "— input / 8 output · 1 call")
        assert(outputOnly.knownValue == 8 && outputOnly.marker == "*")
        let partialZero = HistoryDayPresentation(totals: totals(input: TokenStat(sum: 0, known: 1)))
        assert(partialZero.summary == "0 input / — output · 1 call")
        assert(partialZero.marker == "0*" && partialZero.partial)

        let someCalls = HistoryDayPresentation(totals: totals(
            facts: 2, input: TokenStat(sum: 12, known: 1), output: TokenStat(sum: 8, known: 2)
        ))
        assert(someCalls.summary == "12* input / 8 output · 2 calls")
        assert(someCalls.accessibility ==
               "input 12, reported by 1 of 2, output 8, 2 calls, input/output partially reported or unknown")
        assert(someCalls.caveat?.contains("* marks a field reported by only some calls") == true)
        assert(someCalls.knownValue == 20 && someCalls.marker == "*")

        let overflow = HistoryDayPresentation(totals: totals(
            input: TokenStat(sum: .max - 10, known: 1), output: TokenStat(sum: 100, known: 1)
        ))
        assert(overflow.knownValue == .max && !overflow.partial && overflow.marker.isEmpty)
        let values = [Int64(0), inputOnly.knownValue, overflow.knownValue]
        let peak = max(values.max() ?? 0, 1)
        for value in values {
            let height = max(2, 48 * Double(value) / Double(peak))
            assert(height.isFinite && height >= 2 && height <= 48,
                   "Saturated chart inputs must retain finite, nonnegative geometry")
        }
    }
}
