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
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared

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
                Text(L("Expressive touches")).font(.system(size: 11))
                Picker(L("Expressive touches"), selection: Binding(
                    get: { expressions.provider },
                    set: { value in
                        confirming = nil
                        expressions.setProvider(value)
                    }
                )) {
                    ForEach(choices, id: \.self) { choice in
                        Text(verbatim: L(choice.label)).tag(choice)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(L("Expressive touches engine"))
            }
            .help(L("When the watcher sees new work or a finished sub-agent, a model on this Mac may add a brief nod or small symbol. The pet's status is unchanged."))
            if expressions.provider != .off {
                note(L("Only event categories such as “work started” (and a sub-agent's anonymous type: review, plan/test or other) are used; no session text, names, IDs or paths. Not a chat, and the pet never shows model text. The model may pick a small accent and, on the desktop pet, one of the poses allowed for that category, shown after any activity reaction. Status, cues and activity never depend on a model; if it is unavailable, nothing changes. Choices are not quality-tested."))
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
        note(L("Kept from an earlier version: asks a local Ollama server at 127.0.0.1 (model qwen2.5:1.5b) that you run yourself; the app never installs or starts it. Pick another option to leave this setting; it cannot be chosen again."))
    }

    @ViewBuilder
    private var appleSection: some View {
        if let message = localModels.apple.message {
            warning(LD(message) + L(" Nothing is requested meanwhile, and no other engine is used instead."))
        } else {
            note(L("Uses Apple's on-device model only (no cloud processing). One short request at most every 10 seconds, only while the pet is visible."))
        }
    }

    // MARK: Integrated Qwen

    @ViewBuilder
    private var qwenSection: some View {
        switch localModels.runtime {
        case .unchecked:
            note(L("Checking the integrated runtime…"))
        case .ready:
            qwenModelSection
        default:
            warning(LD(localModels.runtime.message ?? "The integrated model runtime is unavailable.")
                    + L(" The integrated model cannot be used with this copy of the app."))
            if localModels.qwenPhase == .installed || localModels.qwenPhase == .needsVerification
                || localModels.qwenPhase == .verificationFailed {
                removeControls
            }
        }
        if let message = localModels.qwenMessage {
            warning(LD(message))
        }
        note(L("Model: {0}, {1} (Qwen). Runtime: llama.cpp {2}, {3}. Notices are in the app's THIRD_PARTY_NOTICES.md.", QwenModelPin.displayName, QwenModelPin.license, LlamaRuntimePin.tag, LlamaRuntimePin.license))
    }

    @ViewBuilder
    private var qwenModelSection: some View {
        switch localModels.qwenPhase {
        case .checking:
            note(L("Checking the model…"))
        case .unavailable:
            warning(LD(QwenModelError.unavailable.message))
        case .notInstalled:
            note(L("The model is not downloaded. Nothing is downloaded, loaded or run until you ask."))
            if confirming == .download { downloadConsent } else {
                button("Download Model…") { confirming = .download }
            }
        case .downloading(let received):
            ProgressView(value: Double(received), total: Double(QwenModelPin.byteCount)) {
                Text(verbatim: L("Downloading {0} of {1}…", bytes(received), bytes(QwenModelPin.byteCount)))
                    .font(.system(size: 10.5))
            }
            button("Cancel Download") { localModels.cancelOperation() }
        case .verifying(let checked):
            ProgressView(value: Double(checked), total: Double(QwenModelPin.byteCount)) {
                Text(L("Verifying checksum… New model accents are unavailable.")).font(.system(size: 10.5))
            }
            button("Cancel") { localModels.cancelOperation() }
        case .removing:
            note(L("Stopping the model and removing it…"))
        case .installed:
            installedSection
        case .needsVerification:
            warning(L("The model file changed or its install record is missing, so it is not used. Verify it (re-checks the pinned checksum), download it again, or remove it."))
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
            if localModels.qwenLoadFailed {
                note(L("Downloaded and verified. Turned on, but unavailable after a load failure."))
            } else {
                note(localModels.qwenLoaded
                     ? L("Downloaded and verified. On and loaded; unloads after 2 minutes without use.")
                     : L("Downloaded and verified. On, not loaded; it can load for an eligible event while the pet is visible."))
            }
            HStack(spacing: 12) {
                button("Turn Off") { localModels.setQwenActivated(false) }
                if localModels.qwenLoaded {
                    button("Unload Now") { localModels.unloadQwen() }
                }
                button("Verify") { localModels.verify() }
            }
        } else {
            note(L("Downloaded and verified, but off. It is not loaded or run until you turn it on."))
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
                L("Stop the model and delete it (about 1.1 GB) from this Mac? You can download it again later."),
                confirm: "Remove", role: .destructive
            ) { localModels.remove() }
        } else {
            button("Remove Model…") { confirming = .removal }
        }
    }

    private var downloadConsent: some View {
        consent(
            L("""
            Download {0} from Hugging Face ({1}, pinned revision)?
            • {2} ({3} bytes), checked against a fixed SHA-256 before it is installed; anything else is discarded.
            • License: {4} (Qwen team, Alibaba Cloud); not affiliated with this app.
            • Connects only to huggingface.co and its content server {5}; like any download, they see this Mac's network address. No session data is sent.
            • Stored privately in Application Support (needs the file size plus 2 GB free). You can cancel at any time.
            • Downloading does not load or run the model; you turn it on separately.
            """, QwenModelPin.displayName, QwenModelPin.repository, bytes(QwenModelPin.byteCount),
              QwenModelPin.byteCount.formatted(), QwenModelPin.license, QwenModelPin.cdnHost),
            confirm: "Download", role: nil
        ) { localModels.download() }
    }

    private var activationConsent: some View {
        consent(
            L("""
            Turn on the integrated model?
            • It is loaded into memory (about 1.1 GB, memory-mapped) the first time a new event arrives while the pet is visible, then runs on up to {0} CPU cores for a few seconds per event, at most once every 10 seconds.
            • It is freed after 2 minutes without use or under memory pressure, and it is skipped in Low Power Mode or when the Mac is running hot.
            • It sees only event categories and may only choose one of a few small accents.
            """, QwenExpressionEngine.threadCount),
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
                Button(L("Cancel")) { confirming = nil }
                Button(L(confirm), role: role) {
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

    /// `title` is the fixed English text (compared below); shown translated.
    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(L(title), action: action)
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
