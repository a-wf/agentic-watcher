import AppKit
import M1PrototypeCore
import SwiftUI

/// Main-actor UI state. Holds only the latest display-safe snapshot.
///
/// The selected live location is kept in memory solely to support manual
/// reload; it is never displayed, logged, or persisted, and it is discarded on
/// Clear, on switching to FIXTURE, and on quit.
@MainActor
final class MonitorModel: ObservableObject {
    @Published private(set) var snapshot: MonitorSnapshot?
    @Published private(set) var isLoading = false

    private var activeMode: SourceMode?
    private var liveSelection: String?
    /// Incremented per load; results from superseded loads are discarded so an
    /// older, slower load can never overwrite a newer one.
    private var generation = 0

    var canReload: Bool {
        switch activeMode {
        case .fixture: return true
        case .live: return liveSelection != nil
        case nil: return false
        }
    }

    var menuBarTitle: String {
        guard let snapshot else { return "CAM · no data" }
        if case .rejected = snapshot.sourceStatus {
            return "CAM \(snapshot.mode.rawValue) · unavailable"
        }
        var parts = ["CAM \(snapshot.mode.rawValue)", "\(snapshot.count(of: .open)) open"]
        if snapshot.unmatchedCount > 0 { parts.append("\(snapshot.unmatchedCount) unmatched") }
        if snapshot.coverage == .partial { parts.append("partial") }
        return parts.joined(separator: " · ")
    }

    func loadFixture() {
        activeMode = .fixture
        liveSelection = nil
        run { SnapshotLoader.loadFixture() }
    }

    /// Ask the user to explicitly select one `events.jsonl`. Starts in the
    /// approved root; the guard enforces containment regardless of navigation.
    func selectLiveFile() {
        let panel = NSOpenPanel()
        panel.title = "Select one events.jsonl"
        panel.message = "Choose one events.jsonl beneath ~/.copilot/session-state. Other locations are refused."
        panel.prompt = "Load"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.showsHiddenFiles = true
        panel.directoryURL = LiveSourceGuard.approvedRootDirectoryForPicker()

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url, url.isFileURL else { return }

        let path = url.path
        activeMode = .live
        liveSelection = path
        run { SnapshotLoader.loadLive(selectedPath: path) }
    }

    /// Manual reload of the current source. There is no automatic polling.
    func reload() {
        switch activeMode {
        case .fixture:
            run { SnapshotLoader.loadFixture() }
        case .live:
            guard let path = liveSelection else { return }
            run { SnapshotLoader.loadLive(selectedPath: path) }
        case nil:
            return
        }
    }

    func clear() {
        generation += 1
        activeMode = nil
        liveSelection = nil
        snapshot = nil
        isLoading = false
    }

    func quit() {
        clear()
        NSApp.terminate(nil)
    }

    private func run(_ work: @escaping @Sendable () -> MonitorSnapshot) {
        generation += 1
        let token = generation
        isLoading = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = work()
            await self?.apply(result, token: token)
        }
    }

    private func apply(_ result: MonitorSnapshot, token: Int) {
        guard token == generation else { return }
        snapshot = result
        isLoading = false
    }
}
