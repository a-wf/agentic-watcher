import Foundation
@testable import CAMCore

enum RTKProbeDefaults {
    static let suite = "CAMRTKAppTests.\(UUID().uuidString)"
    static let value = UserDefaults(suiteName: suite)!
}

enum SettingsPersistence {
    static var writes: [MonitorSettings] = []
    static func load() -> MonitorSettings { .default }
    static func save(_ value: MonitorSettings) { writes.append(value) }
}

@MainActor
enum RTKProbeApplication {
    static var terminations = 0
    static func terminate(_ sender: Any?) { terminations += 1 }
}

@MainActor
enum RTKProbeValidator {
    static var results: [String: Result<RTKExecutableIdentity, RTKExecutableRejection>] = [:]
    static var paths: [String] = []
    static func validate(path: String) -> Result<RTKExecutableIdentity, RTKExecutableRejection> {
        paths.append(path)
        return results[path] ?? .failure(.notFound)
    }
    static func locate(candidates: [String]) -> RTKExecutableLookup {
        RTKExecutableValidator.locate(candidates: candidates) { validate(path: $0) }
    }
}

// Intentionally permits late success after cancellation. That is a hostile
// callback fixture for AppModel's generation guard, not a production runner.
@MainActor
final class RTKProbeService {
    let defaultCandidates = ["/synthetic-only/rtk"]
    let homeDirectory: String? = "/synthetic-home"
    var requests: [RTKExecutableIdentity] = []
    private var pending: [Int: CheckedContinuation<Result<RTKGainSnapshot, RTKDiagnosticsError>, Never>] = [:]
    func refresh(approved: RTKExecutableIdentity) async -> Result<RTKGainSnapshot, RTKDiagnosticsError> {
        await withCheckedContinuation { continuation in
            let index = requests.count
            requests.append(approved)
            pending[index] = continuation
        }
    }
    func complete(_ index: Int, _ result: Result<RTKGainSnapshot, RTKDiagnosticsError>) {
        pending.removeValue(forKey: index)?.resume(returning: result)
    }
}

@MainActor
final class RTKProbeCollector {
    typealias WatchMode = CollectorService.WatchMode
    typealias Update = CollectorService.Update
    typealias ScanCompletion = CollectorService.ScanCompletion
    let onUpdate: @Sendable (Update) -> Void
    var starts = 0
    var stops = 0
    var scans = 0
    var resets = 0
    var accountingRequests = 0
    init(settings: MonitorSettings, onUpdate: @escaping @Sendable (Update) -> Void) {
        self.onUpdate = onUpdate
    }
    func start() { starts += 1 }
    func stop() { stops += 1 }
    func requestScan(completion: @escaping @Sendable (ScanCompletion) -> Void) {
        scans += 1
        completion(.completed(scannedAt: Date()))
    }
    func update(settings: MonitorSettings) {}
    func resetHistory() { resets += 1 }
    func requestAccountingFrame(
        periods: Set<TokenPeriod>, selected: TokenPeriod?, calendar: Calendar,
        pricing: ModelPricingSnapshot, completion: @escaping @Sendable (AccountingFrame?) -> Void
    ) { accountingRequests += 1 }
}

@main
enum RTKAppChecks {
    @MainActor
    static func main() async throws {
        defer { RTKProbeDefaults.value.removePersistentDomain(forName: RTKProbeDefaults.suite) }
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            if !condition { failures += 1; print("FAIL RTK app: \(message)") }
        }
        func settle() async { try? await Task.sleep(nanoseconds: 10_000_000) }
        func until(_ condition: () -> Bool, _ label: String) async {
            let deadline = Date().addingTimeInterval(2)
            while !condition(), Date() < deadline { await settle() }
            check(condition(), "timed out: \(label)")
        }
        let path = "/synthetic-only/rtk"
        func identity(_ inode: UInt64 = 10, path: String = "/synthetic-only/rtk",
                      resolved: String? = nil) -> RTKExecutableIdentity {
            RTKExecutableIdentity(
                requestedPath: path, resolvedPath: resolved ?? path, device: 1, inode: inode, size: 20,
                modifiedNanos: 30, changeNanos: 40, ownerUID: 501, mode: 0o100700
            )
        }
        let approved = identity()
        RTKProbeValidator.results[path] = .success(approved)
        let now = Date()
        let summary = RTKGainSummary(
            commandsTracked: 7, estimatedInputTokens: 4001, estimatedOutputTokens: 1000,
            estimatedSavedTokens: 3001, averageSavingsPercent: nil, oversizedExcluded: nil
        )
        let success = RTKGainSnapshot(summary: summary, readAt: now, executable: approved)
        let obsolete = RTKGainSnapshot(summary: summary, readAt: now.addingTimeInterval(-100), executable: approved)
        let app = AppModel()
        defer { app.checkedCleanUp() }
        let transport = app.checkedRTKService()
        let collector = app.checkedCollector()
        check(!app.rtkDiagnosticsEnabled && app.rtkSnapshot == nil && app.rtkApproved == nil,
              "fresh startup must be disabled and contain no remembered data/approval")
        check(transport.requests.isEmpty && RTKProbeValidator.paths.isEmpty,
              "disabled startup must not locate or execute")
        app.refreshRTK()
        app.approveRTKAndRefresh()
        app.findRTKExecutable()
        app.selectRTKExecutable(path: path)
        await settle()
        check(transport.requests.isEmpty && app.rtkExecutable == nil, "all RTK actions are inert while disabled")

        var counts = TokenCounts()
        counts.calls = 1
        counts.input = TokenStat(sum: 100, known: 1)
        counts.output = TokenStat(sum: 20, known: 1)
        counts.billedCalls = 1
        counts.billedNanoAiu = 123_456_789_000
        let frame = TokenUsageBuilder.accountingFrame(
            periods: [.day, .month, .total], selected: .day, calendar: Calendar.current,
            now: now, pricing: .bundled,
            rows: [StoredRecordUsage(quarter: QuarterBucket.of(now), sessionKey: "synthetic-session",
                                    provider: "synthetic", model: "synthetic", counts: counts, latestAt: now)],
            tools: [], quotas: [], earliestQuarter: QuarterBucket.of(now), hasAnyData: true,
            lane: TokenLaneStatus(), retentionDays: 180, title: { _ in nil }
        )
        app.checkedFrame(frame)
        failures += await checkCopilotSRTKExport(app, now: now)
        let baselineHeader = app.headerSummary
        func unchangedAccounting(_ label: String) {
            check(app.accounting?.today.totals == frame.today.totals, "\(label): canonical totals changed")
            check(app.accounting?.today.cost == frame.today.cost, "\(label): bill changed")
            check(app.accounting?.history.map(\.counts) == frame.history.map(\.counts), "\(label): history changed")
            check(app.accounting?.todaySessions["synthetic-session"]?.counts ==
                  frame.todaySessions["synthetic-session"]?.counts, "\(label): session totals changed")
            check(app.pricing.revision == frame.pricingRevision, "\(label): pricing revision changed")
        }

        app.rtkDiagnosticsEnabled = true
        check(app.rtkNeedsApproval && app.rtkExecutable?.identity == approved, "enabling only locates; consent required")
        app.refreshRTK()
        app.findRTKExecutable()
        app.selectRTKExecutable(path: path)
        for tab in PanelTab.allCases {
            app.panelTab = tab
            for view in TokensView.allCases { app.tokensView = view }
            for period in TokenPeriod.allCases { app.tokenPeriod = period }
        }
        app.toggleHeaderTokenPeriod()
        app.openTokensTabForHeaderPeriod()
        for _ in 0..<4 { app.checkedTick(); app.refresh() }
        app.updateSettings { $0.pollIntervalSeconds = 13 }
        // A collector update is generated only from this disposable source root.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("RTKAppFixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let snapshot = Collector(roots: SourceRoots(homeDirectory: scratch.path), settings: .default,
                                 storeLocation: .inMemory).runPass(now: now).snapshot
        collector.onUpdate(CollectorService.Update(snapshot: snapshot, watchMode: .pollingOnly))
        await settle()
        check(transport.requests.isEmpty, "enable, find, choose, tabs, periods, ticks, settings, scans and updates must not run RTK")
        check(collector.scans > 0 && collector.accountingRequests > 0 && app.snapshot != nil,
              "the normal scan/accounting/update paths must actually have run in the fixture")
        app.headerTokenPeriod = baselineHeader!.period
        unchangedAccounting("before approval")
        check(app.headerSummary == baselineHeader, "header totals and billed amount must remain canonical")
        print("PASS RTK app: disabled default; enable/startup/navigation/scan/tick paths execute nothing")

        app.approveRTKAndRefresh()
        await until({ transport.requests.count == 1 }, "explicit approval")
        check(app.isRefreshingRTK && app.rtkApproved == approved, "explicit approval must start exactly one run")
        app.approveRTKAndRefresh()
        app.refreshRTK()
        app.findRTKExecutable()
        app.selectRTKExecutable(path: "/synthetic-only/other")
        await settle()
        check(transport.requests.count == 1 && app.rtkExecutable?.identity == approved, "single flight blocks duplicate and path changes")
        transport.complete(0, .success(success))
        await until({ !app.isRefreshingRTK }, "first success")
        check(app.rtkSnapshot == success && app.rtkRefreshError == nil && app.rtkFailedAt == nil, "success must publish the snapshot")
        unchangedAccounting("after RTK success")
        check(app.headerSummary == baselineHeader, "RTK estimates must never offset the Copilot header")

        app.refreshRTK()
        await until({ transport.requests.count == 2 }, "explicit refresh")
        transport.complete(1, .failure(.timedOut))
        await until({ !app.isRefreshingRTK }, "failed refresh")
        check(app.rtkSnapshot == success && app.rtkRefreshError == .timedOut && app.rtkFailedAt != nil,
              "failure retains last successful snapshot with stale/error metadata")
        check(RTKDiagnosticsPresentation.statusLine(hasSnapshot: true, error: app.rtkRefreshError,
              failedAt: "FAILED_TIME", isRefreshing: false)?.contains("stale") == true, "retained data must be labelled stale")
        unchangedAccounting("after failed refresh")
        print("PASS RTK app: explicit consent, one flight, success, stale-on-failure, canonical accounting isolation")

        app.refreshRTK()
        await until({ transport.requests.count == 3 }, "cancel request")
        app.cancelRTKRefresh()
        let cancelledAt = app.rtkFailedAt
        transport.complete(2, .success(obsolete))
        await settle()
        check(!app.isRefreshingRTK && app.rtkSnapshot == success && app.rtkRefreshError == .cancelled &&
              app.rtkFailedAt == cancelledAt, "a late success after Cancel must not overwrite state")

        app.refreshRTK()
        await until({ transport.requests.count == 4 }, "disable request")
        app.rtkDiagnosticsEnabled = false
        check(!app.isRefreshingRTK && app.rtkSnapshot == nil && app.rtkExecutable == nil &&
              app.rtkApproved == nil && app.rtkRefreshError == nil && app.rtkFailedAt == nil,
              "disable must cancel and erase all RTK runtime state")
        app.rtkDiagnosticsEnabled = true
        app.refreshRTK()
        await settle()
        check(transport.requests.count == 4 && app.rtkNeedsApproval, "reenable requires fresh consent and executes nothing")
        app.approveRTKAndRefresh()
        await until({ transport.requests.count == 5 }, "new generation")
        transport.complete(3, .success(obsolete))
        await settle()
        check(app.rtkSnapshot == nil && app.isRefreshingRTK && app.rtkRefreshError == nil,
              "old disabled generation cannot replace the new in-flight state")
        transport.complete(4, .success(success))
        await until({ !app.isRefreshingRTK }, "new generation success")
        check(app.rtkSnapshot == success, "current generation must still complete")

        let changed = identity(999)
        RTKProbeValidator.results[path] = .success(changed)
        app.refreshRTK()
        await until({ transport.requests.count == 6 }, "identity failure")
        transport.complete(5, .failure(.executableChanged))
        await until({ !app.isRefreshingRTK }, "identity failure delivered")
        check(app.rtkSnapshot == success && app.rtkApproved == nil && app.rtkNeedsApproval &&
              app.rtkExecutable?.identity == changed, "changed executable must revoke approval, re-inspect and retain stale data")
        app.refreshRTK()
        await settle()
        check(transport.requests.count == 6, "changed identity cannot run without approval")
        app.approveRTKAndRefresh()
        await until({ transport.requests.count == 7 }, "reapproval")
        check(transport.requests.last == changed, "reapproval binds new identity only")
        let changedSuccess = RTKGainSnapshot(summary: summary, readAt: now.addingTimeInterval(1), executable: changed)
        transport.complete(6, .success(changedSuccess))
        await until({ !app.isRefreshingRTK }, "reapproved success")
        check(app.rtkRefreshError == nil && app.rtkFailedAt == nil, "successful recovery must clear the stale failure")

        let other = identity(1000, path: "/synthetic-only/other")
        RTKProbeValidator.results[other.requestedPath] = .success(other)
        app.selectRTKExecutable(path: other.requestedPath)
        check(app.rtkApproved == nil && app.rtkNeedsApproval, "choosing a different path clears approval without executing")
        app.approveRTKAndRefresh()
        await until({ transport.requests.count == 8 }, "quit request")
        app.quit()
        check(RTKProbeApplication.terminations == 1 && collector.stops == 1 && !app.isRefreshingRTK,
              "quit must stop the run and collector before terminating")
        transport.complete(7, .success(obsolete))
        await settle()
        check(app.rtkSnapshot == changedSuccess, "late completion after quit must publish nothing")
        unchangedAccounting("after lifecycle transitions")
        print("PASS RTK app: cancel/disable/reenable/quit generation guards, trust mutation, fresh approval and recovery")

        let restarted = AppModel()
        defer { restarted.checkedCleanUp() }
        check(restarted.rtkDiagnosticsEnabled && restarted.rtkExecutable?.identity == changed &&
              restarted.rtkApproved == nil && restarted.rtkSnapshot == nil &&
              restarted.checkedRTKService().requests.isEmpty, "enabled restart only locates; approval and snapshot are never restored")
        restarted.refreshRTK()
        await settle()
        check(restarted.checkedRTKService().requests.isEmpty, "enabled restart cannot use a prior app session's approval")
        restarted.rtkDiagnosticsEnabled = false
        let disabledRestart = AppModel()
        defer { disabledRestart.checkedCleanUp() }
        check(!disabledRestart.rtkDiagnosticsEnabled && disabledRestart.rtkExecutable == nil &&
              disabledRestart.checkedRTKService().requests.isEmpty, "disabled choice must persist without any startup execution")
        print("PASS RTK app: restart preserves only opt-in boolean, never approval/data")

        let metrics = RTKDiagnosticsPresentation.metrics(summary)
        check(metrics.map(\.value) == ["7", "4,001", "1,000", "3,001", "not reported"],
              "display reported estimates once, do not divide again or invent null percentage")
        let withExcluded = RTKGainSummary(
            commandsTracked: 0, estimatedInputTokens: 0, estimatedOutputTokens: 0, estimatedSavedTokens: 0,
            averageSavingsPercent: 0, oversizedExcluded: 0
        )
        check(RTKDiagnosticsPresentation.metrics(withExcluded).last?.value == "0",
              "reported zero oversized count must be shown, absent count omitted")
        check(metrics.count == 5 && RTKDiagnosticsPresentation.metrics(withExcluded).count == 6, "optional metric presence")
        check(RTKDiagnosticsPresentation.percent(12.345) == "12.3%" &&
              RTKDiagnosticsPresentation.percent(100) == "100.0%", "percentage formatting")
        let linked = identity(path: "/synthetic-only/link", resolved: "/synthetic-only/a b'c")
        check(RTKDiagnosticsPresentation.commandLine(linked) ==
              "'/synthetic-only/a b'\\''c' gain --all --format json", "display exact resolved command with safe display quoting")
        let warnings = RTKDiagnosticsPresentation.consentLines(linked).joined(separator: "\n")
        check(warnings.contains("create, modify or migrate") && warnings.contains("Not read-only") &&
              warnings.contains("offline") && warnings.contains("5 s") && warnings.contains("no RTK_*") &&
              warnings.contains("link") && warnings.contains("this app session"), "consent must expose side effects, bounds, link and identity scope")
        check(RTKDiagnosticsPresentation.executableLine(.found(linked, userSelected: true)).contains("→ /synthetic-only/a b'c"),
              "selected symlink must show resolved target")
        check(RTKDiagnosticsPresentation.executableLine(.rejected(path: path, reason: .writableByOthers, userSelected: true))
              .contains("Nothing will run"), "refused executable wording")
        check(RTKDiagnosticsPresentation.readLine(success, readAt: "READ_TIME").contains("not a report period") &&
              RTKDiagnosticsPresentation.readLine(success, readAt: "READ_TIME").contains("READ_TIME"), "read timestamp is not an activity period")
        check(RTKDiagnosticsPresentation.statusLine(hasSnapshot: false, error: nil, failedAt: nil, isRefreshing: false)?
              .contains("Not read yet") == true, "absent values must not look like zero")
        check(RTKDiagnosticsPresentation.statusLine(hasSnapshot: false, error: .launchFailed, failedAt: nil, isRefreshing: false)?
              .contains("No RTK data") == true, "first failure must not invent data")
        check(RTKDiagnosticsPresentation.statusLine(hasSnapshot: true, error: nil, failedAt: nil, isRefreshing: false) == nil,
              "successful idle state has no stale status")
        check(RTKDiagnosticsPresentation.statusLine(hasSnapshot: true, error: .cancelled, failedAt: nil, isRefreshing: true) ==
              "Running RTK…", "in-flight status takes precedence")
        check(RTKDiagnosticsPresentation.locationsHelp(
            ["/home/synthetic/.cargo/bin/rtk", "/home/synthetic-neighbor/rtk"], homeDirectory: "/home/synthetic"
        ) == "~/.cargo/bin/rtk, /home/synthetic-neighbor/rtk", "only actual home descendants abbreviate")
        check(RTKDiagnosticsPresentation.scopeText.contains("all projects and sessions") &&
              RTKDiagnosticsPresentation.scopeText.contains("not the selected Tokens period") &&
              RTKDiagnosticsPresentation.scopeText.contains("Never added") &&
              RTKDiagnosticsPresentation.estimateNote.contains("bytes ÷ 4") &&
              RTKDiagnosticsPresentation.estimateNote.contains("not tokenizer counts") &&
              RTKDiagnosticsPresentation.perSessionNote.contains("not available"),
              "global retained estimates must not masquerade as billed or per-session metrics")
        print("PASS RTK presentation: units, null/zero, optional metrics, stale/empty/progress, path/command, consent and scope")
        if failures > 0 { exit(1) }
    }
}
