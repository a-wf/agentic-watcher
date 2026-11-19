import Foundation
@testable import CAMCore

// Hostile external boundary: stop deliberately permits callbacks. The actual
// AppModel startup, preference observer and generation guards are not patched.
@MainActor
final class RTKProbeExportMonitor {
    typealias Outcome = Result<CopilotSRTKExportSnapshot, CopilotSRTKExportReadError>
    static var instances: [RTKProbeExportMonitor] = []
    let onResult: @Sendable (Outcome) -> Void
    var starts = 0
    var stops = 0
    init(onResult: @escaping @Sendable (Outcome) -> Void) {
        self.onResult = onResult
        Self.instances.append(self)
    }
    func start() { starts += 1 }
    func stop() { stops += 1 }
    func emit(_ result: Outcome) { onResult(result) }
}

@MainActor
func checkCopilotSRTKExport(_ app: AppModel, now: Date) async -> Int {
    var failures = 0
    func check(_ condition: Bool, _ message: String) {
        if !condition { failures += 1; print("FAIL copilot-s automatic: \(message)") }
    }
    func settle() async { try? await Task.sleep(nanoseconds: 20_000_000) }
    func until(_ condition: () -> Bool, _ label: String) async {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline { await settle() }
        check(condition(), "timed out: \(label)")
    }
    let global = app.checkedRTKService()
    let collector = app.checkedCollector()
    let baseline = app.accounting
    let baselineHeader = app.headerSummary
    let settingWrites = SettingsPersistence.writes.count
    func unchanged(_ label: String) {
        check(app.accounting?.today.totals == baseline?.today.totals, "\(label): canonical tokens changed")
        check(app.accounting?.today.cost == baseline?.today.cost, "\(label): canonical bill changed")
        check(app.accounting?.history.map(\.counts) == baseline?.history.map(\.counts), "\(label): history changed")
        check(app.headerSummary == baselineHeader, "\(label): header changed")
        check(global.requests.isEmpty && app.rtkSnapshot == nil && !app.rtkDiagnosticsEnabled,
              "\(label): global RTK affected")
    }
    let sid = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    func publication(_ index: Int, known: Bool = true, age: TimeInterval = 0) -> CopilotSRTKPublication {
        let run = CopilotSRTKRun(
            runID: String(format: "00000000-0000-4000-8000-%012d", index),
            recordState: .activeUnfinalized, launchKind: .resume, createdAt: now, finalizedAt: nil,
            session: known ? .confirmed(sessionID: sid, proof: .launcherSelectedResume, corroboratedBy: []) : .unknown,
            rtk: CopilotSRTKMeasurement(
                availability: .available, kind: .measuredWhileActive, measuredAt: now.addingTimeInterval(-age),
                stats: CopilotSRTKStats(commandsTracked: 2, estimatedInputTokens: 1000, estimatedOutputTokens: 1200,
                                       estimatedSavedTokens: -200, totalTimeMs: 400, averageTimeMs: 200,
                                       oversizedExcluded: 0, averageSavingsPercent: nil)))
        return CopilotSRTKPublication(producerName: "copilot-session-report.py", producerVersion: "1.0.0",
                                     publishedAt: now.addingTimeInterval(-age), run: run, readAt: now)
    }
    func snapshot(_ publications: [CopilotSRTKPublication], present: Bool = true) -> CopilotSRTKExportSnapshot {
        CopilotSRTKExportSnapshot(publications: publications, checkedAt: now, folderPresent: present)
    }
    let first = snapshot([publication(1), publication(2), publication(3, known: false)])
    let replacement = snapshot([publication(2)])
    check(!app.copilotSRTKExportEnabled && RTKProbeExportMonitor.instances.isEmpty &&
          app.checkedExportMonitor() == nil && app.copilotSRTKExport == nil,
          "off-default startup must create no monitor")
    check(app.copilotSRTKSessionLinks(now: now).isEmpty, "off suppresses all badges")
    app.copilotSRTKExportEnabled = true
    let monitor = app.checkedExportMonitor()!
    check(monitor.starts == 1, "enable must start automatically, no manual read")
    app.copilotSRTKExportEnabled = true
    check(app.checkedExportMonitor() === monitor && monitor.starts == 1, "same-value toggle must not restart")
    monitor.emit(.success(first))
    await until({ app.copilotSRTKExport == first }, "automatic success")
    let links = app.copilotSRTKSessionLinks(now: now)
    check(links[sid]?.runs.count == 2 && links.count == 1, "only exact confirmed session; unknown marks nothing")
    check(links[sid.uppercased()] == nil && links["child-of-" + sid] == nil, "no normalized IDs or child inheritance")
    check(CopilotSRTKExportPresentation.badgeText(links[sid]!) == "RTK launches linked ×2", "multi-launch count")
    unchanged("success")

    // Execute unrelated app paths; none creates a second monitor or touches
    // canonical accounting/global RTK. Reads are the monitor's job.
    for tab in PanelTab.allCases {
        app.panelTab = tab
        for view in TokensView.allCases { app.tokensView = view }
    }
    for _ in 0..<3 { app.checkedTick(); app.refresh() }
    app.updateSettings { $0.pollIntervalSeconds = 13 }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("CAMExportChecks-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let collected = Collector(roots: SourceRoots(homeDirectory: scratch.path), settings: .default,
                              storeLocation: .inMemory).runPass(now: now).snapshot
    collector.onUpdate(CollectorService.Update(snapshot: collected, watchMode: .pollingOnly))
    await settle()
    check(app.checkedExportMonitor() === monitor && monitor.starts == 1 &&
          collector.scans > 0 && collector.accountingRequests > 0 && app.snapshot != nil,
          "normal app paths execute but do not restart the publication monitor")
    unchanged("unrelated app paths")

    monitor.emit(.success(replacement))
    await until({ app.copilotSRTKExport == replacement }, "automatic replacement")
    check(app.copilotSRTKSessionLinks(now: now)[sid]?.runs.count == 1, "snapshot replaces, never merges/sums")
    monitor.emit(.failure(.listFailed))
    await until({ app.copilotSRTKExportError == .listFailed }, "failed refresh")
    check(app.copilotSRTKExport == replacement && app.copilotSRTKExportFailedAt != nil &&
          app.copilotSRTKSessionLinks(now: now).isEmpty, "failure retains stale values but NO badge")
    check(CopilotSRTKExportPresentation.statusLine(
        snapshot: replacement, error: app.copilotSRTKExportError, failedAt: "FAILED"
    )?.contains("stale") == true, "retained values explicitly stale")
    monitor.emit(.failure(.cancelled))
    await settle()
    check(app.copilotSRTKExportError == .listFailed, "cancel is not a successful refresh")
    let empty = snapshot([], present: false)
    monitor.emit(.success(empty))
    await until({ app.copilotSRTKExport == empty }, "folder removed")
    check(app.copilotSRTKExportError == nil && app.copilotSRTKSessionLinks(now: now).isEmpty,
          "missing folder replaces with empty successful snapshot")

    for age in [121.0, -301] {
        let dated = snapshot([publication(1, age: age)])
        monitor.emit(.success(dated))
        await until({ app.copilotSRTKExport == dated }, "expired/future publication")
        check(app.copilotSRTKSessionLinks(now: now).isEmpty, "a recent check cannot revive an old/future publication")
    }
    app.copilotSRTKExportEnabled = false
    check(monitor.stops == 1 && app.checkedExportMonitor() == nil &&
          app.copilotSRTKExport == nil && app.copilotSRTKExportError == nil,
          "disable stops the monitor and erases memory")
    app.copilotSRTKExportEnabled = true
    let current = app.checkedExportMonitor()!
    check(current !== monitor && current.starts == 1, "enable creates a new generation")
    monitor.emit(.success(first))
    monitor.emit(.failure(.listFailed))
    await settle()
    check(app.copilotSRTKExport == nil && app.copilotSRTKExportError == nil,
          "disabled generation's late success AND failure must be ignored")
    current.emit(.success(replacement))
    await until({ app.copilotSRTKExport == replacement }, "current generation")
    unchanged("late completion")

    let restart = AppModel()
    defer { restart.checkedCleanUp() }
    let restarted = restart.checkedExportMonitor()!
    check(restart.copilotSRTKExportEnabled && restarted.starts == 1 &&
          restart.copilotSRTKExport == nil, "persisted-on startup starts monitoring automatically without restoring data")
    restarted.emit(.success(first))
    await until({ restart.copilotSRTKExport == first }, "startup publication")
    let terminations = RTKProbeApplication.terminations
    restart.quit()
    restarted.emit(.success(replacement))
    await settle()
    check(restarted.stops == 1 && RTKProbeApplication.terminations == terminations + 1 &&
          restart.copilotSRTKExport == first, "quit stops monitor and rejects late replacement")
    RTKProbeApplication.terminations = terminations
    app.copilotSRTKExportEnabled = false
    check(SettingsPersistence.writes.count == settingWrites + 1, "only explicit numeric-settings edit persists numeric settings")
    unchanged("all publication operations")
    let metric = CopilotSRTKExportPresentation.metrics(first.publications[0].run.rtk.stats!)
    check(metric.map(\.value) == ["2", "-200", "1,000 → 1,200", "not reported"], "signed and null figures")
    check(CopilotSRTKExportPresentation.percent(-20.25) == "-20.2%", "negative reported percent")
    check(CopilotSRTKExportPresentation.omittedLine(totalRuns: 8) == nil &&
          CopilotSRTKExportPresentation.omittedLine(totalRuns: 9) == "1 older launch not listed here." &&
          CopilotSRTKExportPresentation.omittedLine(totalRuns: 32) == "24 older launches not listed here.", "exact list cap")
    check(CopilotSRTKExportPresentation.footerLine(checkedAt: "CHECK", lastReadAt: "READ").contains("CHECK") &&
          CopilotSRTKExportPresentation.footerLine(checkedAt: "CHECK", lastReadAt: "READ").contains("READ"),
          "check and read times separate")
    check(CopilotSRTKExportPresentation.stateText(first.publications[0], freshness: .activeExpired,
                                                publishedAt: "PUBLISH").contains("marks no session"), "expired state")
    check(CopilotSRTKExportPresentation.badgeHelp(links[sid]!, checkedAt: "CHECK").contains(
        "does not prove a process is still running"), "not-finalized is not running")
    check(CopilotSRTKExportPresentation.countLine(first, now: now).contains("2 marking a session"), "unknown not counted")
    check(CopilotSRTKExportPresentation.toolkitURL == "https://github.com/a-wf/copilot-workbench", "public producer docs")
    print("PASS copilot-s automatic: off/startup/enable, replacement/stale/missing, exact badges, disable/quit late guards, accounting")
    return failures
}
