import CAMCore
import SwiftUI

/// Pets page "Native observer": the app's choice to use the optional
/// Copilot CLI observer feed (on by default) and its *effective* status from
/// the latest pass (`PetObserverStatus`: off, setup needed, waiting,
/// connected for N sessions, disconnected or refused — each falling back to
/// session logs), plus manual setup steps. The app never copies the
/// extension, changes Copilot CLI settings, enables experimental features,
/// accepts trust or launch prompts, or starts anything: "on" only means the
/// feed is read when an observer the user set up writes it.
struct PetObserverSection: View {
    @ObservedObject var model: AppModel
    @State private var showsSteps = false

    static let guideURL = URL(string: "https://github.com/a-wf/agentic-watcher/tree/main/integrations/copilot-extension")

    var body: some View {
        let status = PetObserverStatus.resolve(
            desired: model.petUsesNativeObserver, frame: model.snapshot?.petActivity, now: Date()
        )
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Use the Copilot CLI native observer when connected", isOn: $model.petUsesNativeObserver)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .help("Reads the private feed of the optional observer extension (idle, open questions). The app never installs, enables or approves it in the Copilot CLI.")
                .accessibilityHint("On by default. Reads the optional observer's private feed when it is connected; otherwise the pet uses session logs. Agentic Watcher never installs or enables the extension.")
            Text(verbatim: "Observer: \(status.title)")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text(verbatim: status.detail)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if status.needsSetupHelp {
                DisclosureGroup(isExpanded: $showsSteps) {
                    VStack(alignment: .leading, spacing: 3) {
                        step("1. Copy the folder integrations/copilot-extension/agentic-watcher-observer/ (three .mjs files) from the Agentic Watcher repository into a Copilot CLI extension folder: ~/.copilot/extensions/agentic-watcher-observer/ for all your projects, or a project's .github/extensions/agentic-watcher-observer/.")
                        step("2. Extensions are experimental in the Copilot CLI: enable them as your CLI version requires (for example start it with --experimental, which may save that setting), then accept its folder-trust and extension-launch prompts yourself. /extensions in the CLI lists and manages them.")
                        step("3. Start a new Copilot CLI session (or /clear). Sessions that were running before the observer loaded are not observed; they keep using session logs.")
                        step("Agentic Watcher never copies these files, changes Copilot CLI settings or approves prompts for you. The observer only writes anonymous, bounded metadata to a private folder of this app; it never answers questions or approves permissions.")
                        if let url = Self.guideURL {
                            Link("Open the setup guide (GitHub)", destination: url)
                                .font(.system(size: 10.5))
                                .accessibilityHint("Opens the observer's README in your browser.")
                        }
                    }
                    .padding(.top, 2)
                } label: {
                    Text("How to set up the observer")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                }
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
