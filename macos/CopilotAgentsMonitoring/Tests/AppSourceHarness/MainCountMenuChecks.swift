import Foundation
@testable import CAMCore

@main
enum MainCountMenuChecks {
    static func main() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func session(_ key: String, records: Int64 = 2, shutdowns: Int64 = 1,
                     lifecycle: MainSessionLifecycle = .notRecorded) -> SessionSnapshot {
            SessionSnapshot(
                key: key, observedTitle: nil,
                firstEventAt: now, lastEventAt: now.addingTimeInterval(60), records: records,
                latestSelectedModel: nil, models: [], shutdownRecords: shutdowns, lastShutdownAt: now,
                invocations: [], perCallUsage: [], summaryUsage: [], subagentSelfReportedTotal: TokenStat(),
                readState: .caughtUp, mainLifecycle: lifecycle
            )
        }
        let reopened = MainSessionLifecycle(
            latestOpeningAt: now.addingTimeInterval(60), latestShutdownAt: now,
            shutdownObserved: true, reconstruction: .complete
        )
        var pending = reopened
        pending.reconstruction = .pending
        let sessions = [
            session("synthetic-reopened-a", lifecycle: reopened),
            session("synthetic-reopened-b", lifecycle: reopened),
            session("synthetic-closed"),
            session("synthetic-pending", lifecycle: pending),
            session("synthetic-empty", records: 0, shutdowns: 0)
        ]
        func snapshot(_ values: [SessionSnapshot], degraded: Bool = false) -> MonitorSnapshot {
            var coverage = SourceCoverage(kind: .sessionEvents, rootStatus: .available)
            coverage.enumerationTruncated = degraded
            coverage.finalize()
            return MonitorSnapshot(
                generatedAt: now, passDuration: 0, lastNewDataAt: nil, sessions: values,
                unmatchedMeasuredUsage: [], todayPerCall: [], todaySubagentSelfReported: TokenStat(),
                daily: [], coverage: [coverage], store: .inMemory, backfillInProgress: false, settings: .default
            )
        }
        let starting = MainCountMenuProbe(snapshot: nil)
        assert(starting.menuBarText == "AW")
        assert(starting.menuBarAccessibilityLabel == "Agentic Watcher, starting")
        let menu = MainCountMenuProbe(snapshot: snapshot(sessions))
        assert(menu.menuBarText == "2 sessions", "Two reopened main sessions count; closed/pending/empty do not")
        assert(menu.menuBarAccessibilityLabel.contains("2 main sessions"))
        assert(menu.menuBarAccessibilityLabel.contains("(2 reopened)"))
        assert(menu.menuBarAccessibilityLabel.contains("not working/running"))
        assert(menu.menuBarAccessibilityLabel.contains("coverage complete"))
        assert(sessions[0].mainStatus.shortName == "No shutdown since resume")
        assert(sessions[2].mainStatus.shortName == "Shutdown*")
        let partial = MainCountMenuProbe(snapshot: snapshot(sessions, degraded: true))
        assert(partial.menuBarText == "2 sessions ·")
        assert(partial.menuBarAccessibilityLabel.contains("coverage partial"))
        let one = MainCountMenuProbe(snapshot: snapshot([session("synthetic-no-shutdown", shutdowns: 0)]))
        assert(one.menuBarText == "1 session")
        assert(one.menuBarAccessibilityLabel.contains("1 main session"))
        assert(one.menuBarAccessibilityLabel.contains("(0 reopened)"))
        let zero = MainCountMenuProbe(snapshot: snapshot([sessions[2]]))
        assert(zero.menuBarText == "0 sessions")
        print("PASS main-count-menu")
    }
}
