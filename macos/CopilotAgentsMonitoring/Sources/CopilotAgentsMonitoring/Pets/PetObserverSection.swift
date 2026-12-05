import CAMCore
import SwiftUI

/// Pets page "Native observer": the app's choice to use the optional
/// Copilot CLI observer feed (on by default) and its *effective* status from
/// the latest pass (`PetObserverStatus`: off, setup needed, waiting,
/// connected for N sessions, disconnected or refused — each falling back to
/// session logs), plus setup steps. Separately, the extension's *placement*
/// (`CopilotObserverDeploymentStatus`): a packaged app places a fixed loader
/// entry in the Copilot CLI's user extension folder once and records which
/// app bundle it loads in new sessions (so app updates never change that
/// folder), with explicit update/remove/restore actions, a consent-gated
/// "Adopt This Copy…" that switches a manual copy's entry, kept-item review
/// in Finder, the "Automatic observer updates" switch (off requests a
/// pause for the managed loader) and a Watcher-only folder choice. Placed
/// files are never reported as connected. The shared setup
/// checklist (`ObserverSupportSetupView`, also in the Getting Started & Help
/// window) adds the read-only `settings.json` readiness and the explicit,
/// consent-gated "Enable Observer Support…" action; nothing else here changes
/// Copilot settings. The app never runs the extension or accepts trust or
/// launch prompts.
struct PetObserverSection: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var deployment = CopilotObserverDeploymentController.shared
    @State private var showsSteps = false
    @State private var showsFolderHelp = false

    static let guideURL = URL(string: "https://github.com/a-wf/agentic-watcher/tree/main/integrations/copilot-extension")

    var body: some View {
        let status = PetObserverStatus.resolve(
            desired: model.petUsesNativeObserver, frame: model.snapshot?.petActivity, now: Date()
        )
        VStack(alignment: .leading, spacing: 4) {
            Toggle(L("Use the Copilot CLI native observer when connected"), isOn: $model.petUsesNativeObserver)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .help(L("Reads the private feed of the observer extension (idle, open questions). Agentic Watcher may place the extension's files and, only when you confirm Enable Observer Support…, turn on Copilot's experimental features and extensions; it never approves or runs the extension."))
                .accessibilityHint(L("On by default. Reads the observer's private feed when it is connected; otherwise the pet uses session logs. Agentic Watcher never approves or runs the extension."))
            Text(verbatim: L("Observer: {0}", LD(status.title)))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text(verbatim: observerDetail(status))
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            deploymentSection
            ObserverSupportSetupView(liveStatus: status, showsPlacement: false)
                .padding(.top, 2)
            if status.needsSetupHelp {
                DisclosureGroup(isExpanded: $showsSteps) {
                    VStack(alignment: .leading, spacing: 3) {
                        step(L("1. The packaged Agentic Watcher places the observer in your Copilot CLI user extension folder (see Extension above). If it cannot, or you prefer one project, copy integrations/copilot-extension/agentic-watcher-observer/ (three .mjs files) from the Agentic Watcher repository into ~/.copilot/extensions/agentic-watcher-observer/ or a project's .github/extensions/agentic-watcher-observer/."))
                        step(L("2. Copilot loads extensions only when experimental features and extensions are on for that Copilot folder (some organizations disable extensions; nothing here bypasses that). Use Enable Observer Support… above (asks first; quit Copilot Desktop and every Copilot CLI session before confirming), or turn them on in Copilot yourself. The Copilot CLI is optional: if you use it, /extensions lists and manages extensions there."))
                        step(L("3. Reopen Copilot Desktop (or start the Copilot CLI), approve the extension if Copilot asks, and start a new local session (or /clear in the CLI). Sessions that were running before the observer loaded are not observed; they keep using session logs."))
                        step(L("Agentic Watcher places these files and, only when you confirm it, changes those two settings. It never runs the extension, restarts or launches Copilot, or approves prompts for you. The observer only writes private, bounded, hashed metadata to a folder of this app; it never answers questions or approves permissions."))
                        if let url = Self.guideURL {
                            Link(L("Open the setup guide (GitHub)"), destination: url)
                                .font(.system(size: 10.5))
                                .accessibilityHint(L("Opens the observer's README in your browser."))
                        }
                    }
                    .padding(.top, 2)
                } label: {
                    Text(L("How to set up the observer"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func observerDetail(_ status: PetObserverStatus) -> String {
        guard status == .waiting else { return LD(status.detail) }
        if model.snapshot == nil { return L("Waiting for the first scan to check the observer feed.") }
        return L("No live observer feed confirmed. The pet uses session logs when available.")
    }

    /// The extension's placement: state, folder, explicit actions, opt-out.
    /// Reported on its own; never combined with the Observer connection.
    @ViewBuilder
    private var deploymentSection: some View {
        let placement = deployment.status
        let working = deployment.isWorking
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: L("Extension: {0}", placement.title))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text(verbatim: placement.detail)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let source = placement.sourceLine {
                Text(verbatim: source)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let kept = placement.keptLine {
                Text(verbatim: kept)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let adoption = placement.adoptionLine {
                Text(verbatim: adoption)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let selection = placement.selectionLine {
                Text(verbatim: selection)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let notice = placement.noticeText {
                Label {
                    Text(verbatim: notice)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: placement.notice == .adoptionOutdated ? "exclamationmark.circle" : "arrow.clockwise.circle")
                        .foregroundStyle(placement.notice == .adoptionOutdated ? Theme.warning : Theme.success)
                        .accessibilityHidden(true)
                }
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textSecondary)
            }
            HStack(spacing: 10) {
                if placement.canInstall {
                    Button(L("Install")) { deployment.perform(.install) }
                        .help(L("Places the bundled observer files once in the folder shown. Nothing is run or approved."))
                }
                if placement.canUpdate {
                    Button(L("Update")) { deployment.perform(.update) }
                        .help(L("Replaces the unchanged copy Agentic Watcher manages with this app's fixed entry (in an adopted folder, only its extension.mjs); the replaced copy is kept whole in Agentic Watcher's data folder. The Copilot CLI may ask you to approve the extension again."))
                }
                if placement.canAdopt {
                    Button(L("Adopt This Copy…")) { deployment.adoptCopy() }
                        .help(L("Asks first. Replaces only this copy's extension.mjs with the fixed entry (the old file is kept in Agentic Watcher's data folder); your other files stay as they are."))
                }
                if placement.canRemove {
                    Button(L("Remove")) { deployment.perform(.remove) }
                        .help(L("Moves only what Agentic Watcher manages out of the Copilot CLI folder into Agentic Watcher's data folder, where it is kept whole: the copy it placed or, in an adopted folder, only its extension.mjs. It is not put back automatically."))
                }
                if placement.canRetry {
                    Button(L("Try Again")) { deployment.perform(.automatic) }
                }
                if placement.keptCopies > 0 {
                    Button(L("Show Kept Copies")) { deployment.showKeptCopies() }
                        .help(L("Opens the folder of kept copies in Finder so you can review them and delete the ones you no longer need. Agentic Watcher never deletes them or moves them to the Trash."))
                }
                if working {
                    ProgressView().controlSize(.small)
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .disabled(working)
            HStack(spacing: 10) {
                Button(L("Choose Copilot Folder…")) { deployment.chooseCopilotFolder() }
                    .help(L("Only for placing the observer and checking its settings, for example when COPILOT_HOME is set only in your shell. Stored in Agentic Watcher; choosing it changes no Copilot setting."))
                if placement.chosenHome != nil {
                    Button(L("Use Default Folder")) { deployment.perform(.chooseHome(nil)) }
                        .help(L("Forgets the chosen folder: COPILOT_HOME if this app can see it, otherwise ~/.copilot."))
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .disabled(working || placement.state == .notBundled)
            Toggle(L("Automatic observer updates"), isOn: Binding(
                get: { deployment.status.automaticSetup },
                set: { deployment.perform(.setAutomaticSetup($0)) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .disabled(working || placement.state == .notBundled)
            .help(L("On by default. Manages placement and which bundled observer new Copilot sessions can load. Off requests a pause for the managed loader; it does not remove files."))
            .accessibilityHint(L("Turning this off requests a pause, not a confirmed stop."))
            if !placement.automaticSetup {
                Label {
                    step(L("Turning off automatic updates does not confirm that feed writes stopped. Standalone or user-managed observers can still run. To stop Watcher reading the feed, turn off Use the Copilot CLI native observer when connected above."))
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(Theme.warning)
                        .accessibilityHidden(true)
                }
            }
            DisclosureGroup(isExpanded: $showsFolderHelp) {
                step(L("Agentic Watcher uses the folder chosen here, otherwise COPILOT_HOME when this app can see it, otherwise ~/.copilot. A COPILOT_HOME set only in your shell profile is invisible to an app opened from Finder, and Agentic Watcher never reads shell files: choose that folder here instead."))
                step(L("The chosen folder is used only to place the extension and for its settings.json (read, and changed only when you confirm Enable Observer Support…). Session monitoring still reads ~/.copilot only, so sessions of another Copilot folder show as connected elsewhere and keep using what Agentic Watcher can see."))
                step(L("Placing files never changes Copilot settings, experimental mode, folder trust, extension-launch approval or organization policies. Only Enable Observer Support…, after you confirm it, turns on experimental features and extensions; Copilot and you stay in control of loading and approving the extension."))
            } label: {
                Text(L("About the Copilot folder"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func step(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}
