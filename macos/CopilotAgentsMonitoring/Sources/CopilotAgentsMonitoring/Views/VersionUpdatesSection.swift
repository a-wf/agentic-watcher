import CAMCore
import SwiftUI

/// State and network trigger live only in Settings, never in the collector/AppModel.
@MainActor
struct VersionUpdatesSection: View {
    private enum CheckState {
        case idle, loading, checked(AvailableRelease), failed(String)
    }

    @State private var state: CheckState = .idle
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    private let installed = InstalledRelease(
        releaseLabel: Bundle.main.object(forInfoDictionaryKey: InstalledRelease.plistKey) as? String,
        shortVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: L("Version & Updates"))
            if let version = installed.version {
                Text(verbatim: L("Installed: v{0}", version.label) + (version.isPrerelease ? L(" · Prerelease") : ""))
                    .font(.system(size: 11, weight: .medium, design: .rounded))
            } else {
                Text(L("Installed release unknown · local or legacy build"))
                    .font(.system(size: 11, weight: .medium, design: .rounded))
            }
            Text(verbatim: LD(installed.bundleDescription))
                .foregroundStyle(Theme.textSecondary)

            if ReleaseUpdates.supportsPlatform {
                Button(action: check) {
                    if case .loading = state {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.small)
                            Text(L("Checking…"))
                        }
                    } else {
                        Label(buttonTitle, systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(isLoading)
            } else {
                Text(verbatim: LD(ReleaseUpdateError.unsupportedPlatform.message))
                    .foregroundStyle(Theme.warning)
            }

            switch state {
            case .idle, .loading:
                EmptyView()
            case .failed(let message):
                Label(LD(message), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.warning)
            case .checked(let release):
                Text(verbatim: resultText(release))
                    .foregroundStyle(Theme.textSecondary)
                Link(downloadTitle(release), destination: release.pageURL)
            }
            Link(L("All releases / manual reinstall on GitHub ↗"), destination: ReleaseUpdates.releasesURL)
            Text(L("Optional check, only when pressed: first 30 GitHub releases, including prereleases; macOS 13+ / Apple Silicon ZIPs only. No automatic checks, downloads or installs. No user data is sent; GitHub sees standard request headers and connection information."))
                .foregroundStyle(Theme.textTertiary)
            Text(L("To update or reinstall manually: quit Agentic Watcher, extract the ZIP, then replace the app in Applications. Preferences and stored data stay. Releases are ad-hoc signed, not notarized; use Privacy & Security → Open Anyway only if you trust the source. Never disable Gatekeeper."))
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
        if case .failed = state { return L("Retry Check for Updates") }
        return L("Check for Updates")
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
        let label = "v\(release.version.label)" + (release.isPrerelease ? L(" · Prerelease") : "")
        switch release.comparison(to: installed.version) {
        case .newerAvailable: return L("Newer release available: {0}", label)
        case .current: return L("You're current: {0} is the newest compatible release in this listing.", label)
        case .runningNewer: return L("You're running a newer release than {0}, the newest compatible release in this listing.", label)
        case .installedUnknown: return L("Available: {0}. Installed release unknown; exact comparison isn't possible.", label)
        }
    }

    private func downloadTitle(_ release: AvailableRelease) -> String {
        switch release.comparison(to: installed.version) {
        case .newerAvailable: return L("Download update on GitHub ↗")
        case .current: return L("Reinstall this release on GitHub ↗")
        case .runningNewer: return L("View older release on GitHub ↗")
        case .installedUnknown: return L("Download / reinstall on GitHub ↗")
        }
    }
}
