import CAMCore
import SwiftUI

/// The observer setup checklist shared by the Pets page and the Getting
/// Started & Help window. Each step is reported on its own evidence and none
/// implies the next: installed files (placement) ≠ settings on
/// (`settings.json` readiness) ≠ loaded by Copilot (after a restart, native
/// approval and a new local session) ≠ live (only a fresh feed proves it).
///
/// Reads the shared `CopilotObserverDeploymentController` only (no second
/// model or collector). `liveStatus` is the Pets page's own feed evidence;
/// the Help window passes nil and points to the Pets page instead of showing
/// a stale or invented live state.
struct ObserverSupportSetupView: View {
    /// The Observer line's evidence (nil: not available here).
    let liveStatus: PetObserverStatus?
    /// Show the placement summary (the Pets page shows it in full above).
    var showsPlacement = true
    @ObservedObject private var deployment = CopilotObserverDeploymentController.shared
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared

    var body: some View {
        let placement = deployment.status
        let working = deployment.isWorking
        VStack(alignment: .leading, spacing: 6) {
            if showsPlacement {
                step(
                    number: 1, title: L("Observer files"), state: placement.title,
                    detail: placement.targetDisplay.map { L("Placed automatically by the packaged app in {0}. Install, Update and Remove are on the Pets page.", $0) }
                        ?? L("Placed automatically by the packaged app; see the Pets page for details and actions.")
                )
            }
            settingsStep(number: showsPlacement ? 2 : 1, working: working)
            step(
                number: showsPlacement ? 3 : 2, title: L("Load in Copilot"), state: nil,
                detail: L("Quit and reopen Copilot Desktop (or start the Copilot CLI) with the same Copilot folder, approve the extension if Copilot asks, then start a new local session. Sessions that were already running are not observed. Agentic Watcher never restarts, launches or approves anything.")
            )
            step(
                number: showsPlacement ? 4 : 3, title: L("Live feed"), state: liveStatus.map { LD($0.title) },
                detail: liveStatus.map {
                    $0 == .waiting
                        ? L("No live observer feed confirmed. The pet uses session logs when available.")
                        : LD($0.detail)
                }
                    ?? L("Only a live feed proves a connection. The Observer line on the Pets page shows it (menu bar icon → pet button).")
            )
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func settingsStep(number: Int, working: Bool) -> some View {
        let report = deployment.settingsReport
        VStack(alignment: .leading, spacing: 3) {
            step(
                number: number, title: L("Copilot settings"), state: report?.title ?? L("Checking…"),
                detail: report?.detail ?? L("Reading settings.json (read-only)…")
            )
            if let note = report?.disabledExtensionsNote {
                line(note)
            }
            if let action = deployment.settingsAction {
                Label {
                    Text(verbatim: action.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: action.isSuccess ? "checkmark.circle" : "exclamationmark.circle")
                        .foregroundStyle(action.isSuccess ? Theme.success : Theme.warning)
                        .accessibilityHidden(true)
                }
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textSecondary)
                .padding(.leading, 18)
            }
            HStack(spacing: 10) {
                if report?.canEnable == true {
                    Button(L("Enable Observer Support…")) { deployment.enableObserverSupport() }
                        .help(L("Asks first. Requests a change to the experimental features and extensions settings in the file shown. Quit Copilot Desktop and every Copilot CLI session before confirming."))
                }
                Button(L("Check Again")) { deployment.recheckSettings() }
                    .help(L("Reads settings.json again. Nothing is written."))
                if working {
                    ProgressView().controlSize(.small)
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .disabled(working)
            .padding(.leading, 18)
        }
    }

    private func step(number: Int, title: String, state: String?, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: "\(number).")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 12, alignment: .trailing)
                Text(verbatim: state.map { L("{0}: {1}", title, $0) } ?? title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            line(detail)
        }
        .accessibilityElement(children: .combine)
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.leading, 18)
    }
}
