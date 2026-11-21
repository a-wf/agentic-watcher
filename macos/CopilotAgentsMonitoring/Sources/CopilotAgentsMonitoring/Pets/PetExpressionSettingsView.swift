import CAMCore
import SwiftUI

/// Pet page section for the optional expression engine: Off, Apple
/// Intelligence (on-device only) or the integrated Qwen model (explicit
/// download consent, explicit activation). Existing users of the legacy
/// Ollama setting see it labelled until they pick another option.
/// Inline confirmations (no sheets or alerts, which would close the popup).
struct PetExpressionSettingsView: View {
    @ObservedObject var expressions: PetExpressionController
    @ObservedObject var localModels: PetLocalModelCenter
    @State private var confirming: Confirmation?

    private enum Confirmation: Equatable {
        case download
        case activation
        case removal
    }

    private var choices: [PetExpressionProvider] {
        var list: [PetExpressionProvider] = [.off, .appleIntelligence, .integratedQwen]
        if expressions.provider == .legacyOllama { list.append(.legacyOllama) }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Expressive touches").font(.system(size: 11))
                Picker("Expressive touches", selection: Binding(
                    get: { expressions.provider },
                    set: { value in
                        confirming = nil
                        expressions.setProvider(value)
                    }
                )) {
                    ForEach(choices, id: \.self) { choice in
                        Text(verbatim: choice.label).tag(choice)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Expressive touches engine")
            }
            .help("When the watcher sees new work or a finished sub-agent, a model on this Mac may add a brief nod or small symbol. The pet's status is unchanged.")
            if expressions.provider != .off {
                note("Only event categories such as “work started” (and a sub-agent's anonymous type: review, plan/test or other) are used; no session text, names, IDs or paths. Not a chat, and the pet never shows model text. The model may pick a small accent and, on the desktop pet, one of the poses allowed for that category, shown after any activity reaction. Status, cues and activity never depend on a model; if it is unavailable, nothing changes. Choices are not quality-tested.")
            }
            switch expressions.provider {
            case .off: EmptyView()
            case .legacyOllama: legacySection
            case .appleIntelligence: appleSection
            case .integratedQwen: qwenSection
            }
        }
        .onAppear { localModels.refresh() }
    }

    // MARK: Legacy / Apple

    private var legacySection: some View {
        note("Kept from an earlier version: asks a local Ollama server at 127.0.0.1 (model qwen2.5:1.5b) that you run yourself; the app never installs or starts it. Pick another option to leave this setting; it cannot be chosen again.")
    }

    @ViewBuilder
    private var appleSection: some View {
        if let message = localModels.apple.message {
            warning(message + " Nothing is requested meanwhile, and no other engine is used instead.")
        } else {
            note("Uses Apple's on-device model only (no cloud processing). One short request at most every 10 seconds, only while the pet is visible.")
        }
    }

    // MARK: Integrated Qwen

    @ViewBuilder
    private var qwenSection: some View {
        switch localModels.runtime {
        case .unchecked:
            note("Checking the integrated runtime…")
        case .ready:
            qwenModelSection
        default:
            warning((localModels.runtime.message ?? "The integrated model runtime is unavailable.") + " The integrated model cannot be used with this copy of the app.")
            if localModels.qwenPhase == .installed || localModels.qwenPhase == .needsVerification
                || localModels.qwenPhase == .verificationFailed {
                removeControls
            }
        }
        if let message = localModels.qwenMessage {
            warning(message)
        }
        note("Model: \(QwenModelPin.displayName), \(QwenModelPin.license) (Qwen). Runtime: llama.cpp \(LlamaRuntimePin.tag), \(LlamaRuntimePin.license). Notices are in the app's THIRD_PARTY_NOTICES.md.")
    }

    @ViewBuilder
    private var qwenModelSection: some View {
        switch localModels.qwenPhase {
        case .checking:
            note("Checking the model…")
        case .unavailable:
            warning(QwenModelError.unavailable.message)
        case .notInstalled:
            note("The model is not downloaded. Nothing is downloaded, loaded or run until you ask.")
            if confirming == .download { downloadConsent } else {
                button("Download Model…") { confirming = .download }
            }
        case .downloading(let received):
            ProgressView(value: Double(received), total: Double(QwenModelPin.byteCount)) {
                Text(verbatim: "Downloading \(bytes(received)) of \(bytes(QwenModelPin.byteCount))…")
                    .font(.system(size: 10.5))
            }
            button("Cancel Download") { localModels.cancelOperation() }
        case .verifying(let checked):
            ProgressView(value: Double(checked), total: Double(QwenModelPin.byteCount)) {
                Text(verbatim: "Verifying the checksum…").font(.system(size: 10.5))
            }
            button("Cancel") { localModels.cancelOperation() }
        case .removing:
            note("Stopping the model and removing it…")
        case .installed:
            installedSection
        case .needsVerification:
            warning("The model file changed or its install record is missing, so it is not used. Verify it (re-checks the pinned checksum), download it again, or remove it.")
            if confirming == .download { downloadConsent } else {
                HStack(spacing: 12) {
                    button("Verify") { localModels.verify() }
                    button("Download Again…") { confirming = .download }
                }
            }
            removeControls
        case .verificationFailed:
            if confirming == .download { downloadConsent } else {
                button("Download Again…") { confirming = .download }
            }
            removeControls
        }
    }

    @ViewBuilder
    private var installedSection: some View {
        if localModels.qwenActivated {
            note(localModels.qwenLoaded
                 ? "On. The model is loaded and is freed after 2 minutes without use."
                 : "On. The model loads the next time a new event arrives while the pet is visible.")
            HStack(spacing: 12) {
                button("Turn Off") { localModels.setQwenActivated(false) }
                if localModels.qwenLoaded {
                    button("Unload Now") { localModels.unloadQwen() }
                }
                button("Verify") { localModels.verify() }
            }
        } else {
            note("Downloaded and verified, but off. It is not loaded or run until you turn it on.")
            if confirming == .activation { activationConsent } else {
                HStack(spacing: 12) {
                    button("Turn On…") { confirming = .activation }
                    button("Verify") { localModels.verify() }
                }
            }
        }
        removeControls
    }

    @ViewBuilder
    private var removeControls: some View {
        if confirming == .removal {
            consent(
                "Stop the model and delete it (about 1.1 GB) from this Mac? You can download it again later.",
                confirm: "Remove", role: .destructive
            ) { localModels.remove() }
        } else {
            button("Remove Model…") { confirming = .removal }
        }
    }

    private var downloadConsent: some View {
        consent(
            """
            Download \(QwenModelPin.displayName) from Hugging Face (\(QwenModelPin.repository), pinned revision)?
            • \(bytes(QwenModelPin.byteCount)) (\(QwenModelPin.byteCount.formatted()) bytes), checked against a fixed SHA-256 before it is installed; anything else is discarded.
            • License: \(QwenModelPin.license) (Qwen team, Alibaba Cloud); not affiliated with this app.
            • Connects only to huggingface.co and its content server \(QwenModelPin.cdnHost); like any download, they see this Mac's network address. No session data is sent.
            • Stored privately in Application Support (needs the file size plus 2 GB free). You can cancel at any time.
            • Downloading does not load or run the model; you turn it on separately.
            """,
            confirm: "Download", role: nil
        ) { localModels.download() }
    }

    private var activationConsent: some View {
        consent(
            """
            Turn on the integrated model?
            • It is loaded into memory (about 1.1 GB, memory-mapped) the first time a new event arrives while the pet is visible, then runs on up to \(QwenExpressionEngine.threadCount) CPU cores for a few seconds per event, at most once every 10 seconds.
            • It is freed after 2 minutes without use or under memory pressure, and it is skipped in Low Power Mode or when the Mac is running hot.
            • It sees only event categories and may only choose one of a few small accents.
            """,
            confirm: "Turn On", role: nil
        ) { localModels.setQwenActivated(true) }
    }

    // MARK: Helpers

    private func consent(_ text: String, confirm: String, role: ButtonRole?, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: text)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Cancel") { confirming = nil }
                Button(confirm, role: role) {
                    confirming = nil
                    action()
                }
            }
            .font(.system(size: 11))
            .buttonStyle(.borderless)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).stroke(Theme.stroke))
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .disabled(localModels.qwenPhase.isBusy && title != "Cancel" && title != "Cancel Download")
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Label {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .font(.system(size: 10.5))
        .foregroundStyle(Theme.warning)
    }
}
