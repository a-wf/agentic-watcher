import AppKit
import CAMCore
import SwiftUI

/// Optional global RTK diagnostics (Tokens › Home, only while enabled in
/// Settings). Renders `AppModel`'s in-memory RTK state; RTK runs only from
/// this card's explicit "Run RTK once" (after the consent text) and
/// "Refresh RTK" buttons. Finding or choosing an executable only inspects
/// the file. Values are global RTK estimates, kept apart from every Copilot
/// figure on the tab.
struct RTKDiagnosticsCard: View {
    @ObservedObject var model: AppModel
    @State private var isExpanded = false

    private typealias RTKText = RTKDiagnosticsPresentation

    var body: some View {
        Card {
            DisclosureGroup(isExpanded: $isExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    headerAction
                    Text(verbatim: RTKText.scopeText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let status = statusLine {
                        Label(status, systemImage: model.rtkRefreshError == nil ? "info.circle" : "exclamationmark.triangle")
                            .font(.system(size: 10.5, design: .rounded))
                            .foregroundStyle(model.rtkRefreshError == nil ? Theme.textSecondary : Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let snapshot = model.rtkSnapshot {
                        metrics(snapshot)
                    }
                    Text(verbatim: RTKText.perSessionNote)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textTertiary)
                    executableSection
                }
                .padding(.top, 4)
            } label: {
                SectionTitle(text: RTKText.title)
            }
        }
    }

    // MARK: Header

    @ViewBuilder
    private var headerAction: some View {
        if model.isRefreshingRTK {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Button("Cancel") { model.cancelRTKRefresh() }
                    .accessibilityLabel("Cancel RTK refresh")
            }
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .buttonStyle(.borderless)
            .fixedSize()
        } else if model.rtkApproved != nil, !model.rtkNeedsApproval, let identity = model.rtkExecutable?.identity {
            Button {
                model.refreshRTK()
            } label: {
                Label(RTKText.refreshTitle, systemImage: "terminal")
            }
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .buttonStyle(.borderless)
            .fixedSize()
            .help("Runs \(RTKText.commandLine(identity)) once. RTK may create, modify or migrate its own database.")
            .accessibilityHint("Runs the approved RTK executable once to read its global summary")
        }
    }

    private var statusLine: String? {
        RTKText.statusLine(
            hasSnapshot: model.rtkSnapshot != nil,
            error: model.rtkRefreshError,
            failedAt: model.rtkFailedAt?.formatted(date: .omitted, time: .shortened),
            isRefreshing: model.isRefreshingRTK
        )
    }

    // MARK: Values

    private func metrics(_ snapshot: RTKGainSnapshot) -> some View {
        let stale = model.rtkRefreshError != nil
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(RTKText.metrics(snapshot.summary), id: \.label) { metric in
                HStack {
                    Text(verbatim: metric.label)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Text(verbatim: metric.value)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Theme.textPrimary)
                }
                .accessibilityElement(children: .combine)
            }
            Text(verbatim: RTKText.readLine(snapshot, readAt: snapshot.readAt.formatted(date: .abbreviated, time: .shortened)))
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text(verbatim: RTKText.estimateNote)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .opacity(stale ? 0.6 : 1)
    }

    // MARK: Executable and consent

    @ViewBuilder
    private var executableSection: some View {
        Text(verbatim: RTKText.executableLine(model.rtkExecutable))
            .font(.system(size: 10.5, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        if model.rtkNeedsApproval, let identity = model.rtkExecutable?.identity {
            VStack(alignment: .leading, spacing: 4) {
                Text("Run this executable?")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                consentText(identity)
                Button {
                    model.approveRTKAndRefresh()
                } label: {
                    Label(RTKText.approveTitle, systemImage: "terminal")
                }
                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                .buttonStyle(.borderless)
                .disabled(model.isRefreshingRTK)
                .accessibilityHint("Approves this exact file for this app session and runs it once")
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surfaceRaised))
        } else if let identity = model.rtkExecutable?.identity {
            DisclosureGroup {
                consentText(identity).padding(.top, 4)
            } label: {
                Text("Command and limits")
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        HStack(spacing: 10) {
            Button("Find RTK") { model.findRTKExecutable() }
                .help("Checks fixed install locations without running anything: \(RTKText.locationsHelp(model.rtkDefaultCandidates, homeDirectory: model.rtkHomeDirectory)).")
            Button("Choose…") { chooseExecutable() }
                .help("Choose the RTK executable file. Nothing runs until you approve it.")
        }
        .font(.system(size: 10.5, weight: .medium, design: .rounded))
        .buttonStyle(.borderless)
        .disabled(model.isRefreshingRTK)
    }

    private func consentText(_ identity: RTKExecutableIdentity) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(RTKText.consentLines(identity).enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    /// Explicit user selection; validation only (`stat`), nothing runs.
    private func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = "Choose the RTK executable. It runs only after you review and approve it."
        panel.prompt = "Use"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url, url.isFileURL else { return }
        model.selectRTKExecutable(path: url.path)
    }
}
