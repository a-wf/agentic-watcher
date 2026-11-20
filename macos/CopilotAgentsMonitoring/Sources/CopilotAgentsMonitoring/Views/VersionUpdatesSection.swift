import CAMCore
import SwiftUI

/// State and network trigger live only in Settings, never in the collector/AppModel.
@MainActor
struct VersionUpdatesSection: View {
    private enum CheckState {
        case idle, loading, checked(AvailableRelease), failed(String)
    }

    @State private var state: CheckState = .idle
    private let installed = InstalledRelease(
        releaseLabel: Bundle.main.object(forInfoDictionaryKey: InstalledRelease.plistKey) as? String,
        shortVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Version & Updates")
            if let version = installed.version {
                Text(verbatim: "Installed: v\(version.label)\(version.isPrerelease ? " · Prerelease" : "")")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
            } else {
                Text("Installed release unknown · local or legacy build")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
            }
            Text(verbatim: installed.bundleDescription)
                .foregroundStyle(Theme.textSecondary)

            if ReleaseUpdates.supportsPlatform {
                Button(action: check) {
                    if case .loading = state {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.small)
                            Text("Checking…")
                        }
                    } else {
                        Label(buttonTitle, systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(isLoading)
            } else {
                Text(verbatim: ReleaseUpdateError.unsupportedPlatform.message)
                    .foregroundStyle(Theme.warning)
            }

            switch state {
            case .idle, .loading:
                EmptyView()
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.warning)
            case .checked(let release):
                Text(verbatim: resultText(release))
                    .foregroundStyle(Theme.textSecondary)
                Link(downloadTitle(release), destination: release.pageURL)
            }
            Link("All releases / manual reinstall on GitHub ↗", destination: ReleaseUpdates.releasesURL)
            Text("Optional check, only when pressed: first 30 GitHub releases, including prereleases; macOS 13+ / Apple Silicon ZIPs only. No automatic checks, downloads or installs. No user data is sent; GitHub sees standard request headers and connection information.")
                .foregroundStyle(Theme.textTertiary)
            Text("To update or reinstall manually: quit Agentic Watcher, extract the ZIP, then replace the app in Applications. Preferences and stored data stay. Releases are ad-hoc signed, not notarized; use Privacy & Security → Open Anyway only if you trust the source. Never disable Gatekeeper.")
                .foregroundStyle(Theme.textTertiary)
        }
        .font(.system(size: 10.5, design: .rounded))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var isLoading: Bool {
        if case .loading = state { return true }
        return false
    }

    private var buttonTitle: String {
        if case .failed = state { return "Retry Check for Updates" }
        return "Check for Updates"
    }

    private func check() {
        guard !isLoading else { return }
        state = .loading
        Task { @MainActor in
            do {
                state = .checked(try await ReleaseUpdates.check())
            } catch let error as ReleaseUpdateError {
                state = .failed(error.message)
            } catch {
                state = .failed(ReleaseUpdateError.network.message)
            }
        }
    }

    private func resultText(_ release: AvailableRelease) -> String {
        let label = "v\(release.version.label)\(release.isPrerelease ? " · Prerelease" : "")"
        switch release.comparison(to: installed.version) {
        case .newerAvailable: return "Newer release available: \(label)"
        case .current: return "You're current: \(label) is the newest compatible release in this listing."
        case .runningNewer: return "You're running a newer release than \(label), the newest compatible release in this listing."
        case .installedUnknown: return "Available: \(label). Installed release unknown; exact comparison isn't possible."
        }
    }

    private func downloadTitle(_ release: AvailableRelease) -> String {
        switch release.comparison(to: installed.version) {
        case .newerAvailable: return "Download update on GitHub ↗"
        case .current: return "Reinstall this release on GitHub ↗"
        case .runningNewer: return "View older release on GitHub ↗"
        case .installedUnknown: return "Download / reinstall on GitHub ↗"
        }
    }
}
