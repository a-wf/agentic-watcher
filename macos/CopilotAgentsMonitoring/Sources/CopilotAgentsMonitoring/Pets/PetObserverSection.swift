import CAMCore
import SwiftUI

/// Pets page "Native observer": the app's choice to use the optional
/// Copilot CLI observer feed (on by default) and its *effective* status from
/// the latest pass (`PetObserverStatus`: off, setup needed, waiting,
/// connected for N sessions, disconnected or refused — each falling back to
/// session logs), plus setup steps. Separately, the extension's *placement*
/// (`CopilotObserverDeploymentStatus`): a packaged app copies the bundled
/// observer into the Copilot CLI's user extension folder once, with explicit
/// update/remove/restore actions, an opt-out and a Watcher-only folder
/// choice. Placed files are never reported as connected. The app never runs
/// the extension, changes Copilot CLI settings, enables experimental
/// features, or accepts trust or launch prompts.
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
                .help(L("Reads the private feed of the observer extension (idle, open questions). Agentic Watcher may place the extension's files, but never enables, approves or runs it in the Copilot CLI."))
                .accessibilityHint(L("On by default. Reads the observer's private feed when it is connected; otherwise the pet uses session logs. Agentic Watcher never enables or runs the extension."))
            Text(verbatim: L("Observer: {0}", LD(status.title)))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text(verbatim: LD(status.detail))
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            deploymentSection
            if status.needsSetupHelp {
                DisclosureGroup(isExpanded: $showsSteps) {
                    VStack(alignment: .leading, spacing: 3) {
                        step(L("1. The packaged Agentic Watcher places the observer in your Copilot CLI user extension folder (see Extension above). If it cannot, or you prefer one project, copy integrations/copilot-extension/agentic-watcher-observer/ (three .mjs files) from the Agentic Watcher repository into ~/.copilot/extensions/agentic-watcher-observer/ or a project's .github/extensions/agentic-watcher-observer/."))
                        step(L("2. Extensions are experimental in the Copilot CLI: enable them as your CLI version requires (for example start it with --experimental, which may save that setting), then accept its folder-trust and extension-launch prompts yourself. /extensions in the CLI lists and manages them."))
                        step(L("3. Start a new Copilot CLI session (or /clear). Sessions that were running before the observer loaded are not observed; they keep using session logs."))
                        step(L("Agentic Watcher only places these files: it never runs the extension, changes Copilot CLI settings, enables experimental mode or approves prompts for you. The observer only writes anonymous, bounded metadata to a private folder of this app; it never answers questions or approves permissions."))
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
            HStack(spacing: 10) {
                if placement.canInstall {
                    Button(L("Install")) { deployment.perform(.install) }
                        .help(L("Places the bundled observer files once in the folder shown. Nothing is run or approved."))
                }
                if placement.canUpdate {
                    Button(L("Update")) { deployment.perform(.update) }
                        .help(L("Replaces the unchanged copy Agentic Watcher installed with this app's newer revision; the old copy is kept whole in Agentic Watcher's data folder. The Copilot CLI may ask you to approve the extension again."))
                }
                if placement.canRemove {
                    Button(L("Remove")) { deployment.perform(.remove) }
                        .help(L("Moves only the unchanged copy Agentic Watcher installed out of the Copilot CLI folder into Agentic Watcher's data folder, where it is kept whole. It is not put back automatically."))
                }
                if placement.canRetry {
                    Button(L("Try Again")) { deployment.perform(.automatic) }
                }
                if placement.keptCopies > 0 {
                    Button(L("Show Kept Copies")) { deployment.showKeptCopies() }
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
                    .help(L("Only for placing the observer, for example when COPILOT_HOME is set only in your shell. Stored in Agentic Watcher; no Copilot CLI setting changes."))
                if placement.chosenHome != nil {
                    Button(L("Use Default Folder")) { deployment.perform(.chooseHome(nil)) }
                        .help(L("Forgets the chosen folder: COPILOT_HOME if this app can see it, otherwise ~/.copilot."))
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .disabled(working || placement.state == .notBundled)
            Toggle(L("Set up the observer extension automatically"), isOn: Binding(
                get: { deployment.status.automaticSetup },
                set: { deployment.perform(.setAutomaticSetup($0)) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .disabled(working || placement.state == .notBundled)
            .help(L("On by default. At launch, places the bundled observer only if nothing is in its folder yet. Off stops further automatic setup; it does not remove an installed copy."))
            .accessibilityHint(L("Turning this off stops automatic placement of the observer files. Use Remove to delete an installed copy."))
            DisclosureGroup(isExpanded: $showsFolderHelp) {
                step(L("Agentic Watcher uses the folder chosen here, otherwise COPILOT_HOME when this app can see it, otherwise ~/.copilot. A COPILOT_HOME set only in your shell profile is invisible to an app opened from Finder, and Agentic Watcher never reads shell files: choose that folder here instead."))
                step(L("The chosen folder is used only to place the extension. Session monitoring still reads ~/.copilot only, so sessions of another Copilot folder show as connected elsewhere and keep using what Agentic Watcher can see."))
                step(L("Placing files never changes Copilot CLI settings, experimental mode, folder trust, extension-launch approval or organization policies; the Copilot CLI and you stay in control of loading it."))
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
