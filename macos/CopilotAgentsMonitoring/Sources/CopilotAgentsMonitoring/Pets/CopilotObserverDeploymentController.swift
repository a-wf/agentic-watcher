import AppKit
import CAMCore
import Foundation

/// Runs the bundled observer placement (`CopilotObserverDeployer`) off the
/// main thread: once at launch (automatic setup) and on the Pets page's
/// explicit actions. No polling and no prompts: a failed attempt is retried
/// at the next launch or with "Try Again". It only places files; it never
/// runs the extension or changes anything in the Copilot CLI, so whether the
/// observer is *connected* stays `PetObserverStatus`'s job (feed evidence).
@MainActor
final class CopilotObserverDeploymentController: ObservableObject {
    static let shared = CopilotObserverDeploymentController()

    @Published private(set) var status = CopilotObserverDeploymentStatus.checking
    /// An action is running (buttons are disabled meanwhile).
    @Published private(set) var isWorking = false

    private let deployer: CopilotObserverDeployer
    private var started = false

    init(deployer: CopilotObserverDeployer = .forThisApp(payloadDirectory: CopilotObserverDeploymentController.bundledPayload)) {
        self.deployer = deployer
    }

    /// The payload of a packaged `.app` only; nil for `swift run` and other
    /// unbundled executables, which therefore never place anything.
    nonisolated static var bundledPayload: URL? {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app", let resources = bundle.resourceURL else { return nil }
        return resources.appendingPathComponent(CopilotObserverPayload.directoryName, isDirectory: true)
    }

    /// Launch: one automatic evaluation (places the files only into a fresh
    /// destination while automatic setup is on).
    func start() {
        guard !started else { return }
        started = true
        perform(.automatic)
    }

    func perform(_ action: CopilotObserverDeployer.Action) {
        guard !isWorking else { return }
        isWorking = true
        let deployer = deployer
        Task.detached(priority: .utility) {
            let result = deployer.run(action)
            await MainActor.run {
                self.status = result
                self.isWorking = false
            }
        }
    }

    /// A Watcher-only choice of the Copilot CLI folder (for a COPILOT_HOME
    /// this app cannot see). Never written to any Copilot setting.
    func chooseCopilotFolder() {
        guard !isWorking else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.showsHiddenFiles = true
        panel.message = L("Choose your Copilot CLI folder (the one your COPILOT_HOME points to). Agentic Watcher uses it only to place the observer extension; it changes no Copilot CLI setting.")
        panel.prompt = L("Use This Folder")
        if let current = status.homePath {
            panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform(.chooseHome(url.path))
    }

    /// Opens the private staging folder holding kept copies (`kept-…`).
    func showKeptCopies() {
        guard let folder = status.dataFolder else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("staging", isDirectory: true))
    }
}

// MARK: - Presentation (English source text; translated with `L`)

extension CopilotObserverDeploymentStatus {
    /// Short state name. Placement only: whether any observer is connected
    /// is `PetObserverStatus`'s separate evidence, never linked to this copy.
    var title: String {
        switch state {
        case .checking: return L("Checking…")
        case .notBundled: return L("Not included in this build")
        case .payloadInvalid: return L("Bundled files invalid")
        case .homeMissing: return L("Copilot folder not found")
        case .folderRefused: return L("Copilot folder not usable")
        case .installed: return L("Installed")
        case .newerInstalled: return L("Newer revision installed")
        case .updateAvailable: return L("Update available")
        case .userManaged: return L("Your own copy is in place")
        case .modified: return L("Changed after installation")
        case .deletedByUser: return L("Deleted outside Agentic Watcher")
        case .removed: return L("Removed")
        case .optedOut: return L("Automatic setup off")
        case .notInstalled: return L("Not installed")
        case .downgradeBlocked: return L("Newer revision was installed here")
        case .differentVolume: return L("Copilot folder on another volume")
        case .busy: return L("Busy")
        case .failed(.tooManyKept): return installedRevision == nil ? L("Setup paused") : L("Update paused")
        case .failed: return L("Setup failed")
        }
    }

    /// One or two plain sentences; paths are data and never translated.
    var detail: String {
        let target = targetDisplay ?? "~/.copilot/extensions/agentic-watcher-observer"
        let home = homeDisplay ?? homePath ?? "~/.copilot"
        switch state {
        case .checking:
            return L("Checking the Copilot CLI extension folder…")
        case .notBundled:
            return L("This build carries no observer files (for example swift run), so nothing is placed. Copy the files manually if you want the observer.")
        case .payloadInvalid:
            return L("The observer files bundled with this app failed verification, so nothing was placed. Reinstall Agentic Watcher.")
        case .homeMissing:
            return L("No Copilot CLI folder was found at {0}. Run the Copilot CLI once (or choose its folder below), then press Try Again.", home)
        case .folderRefused(let problem):
            return L("{0} cannot be used ({1}). Nothing was placed, and Agentic Watcher does not fall back to another folder.", home, Self.text(problem))
        case .installed:
            return L("The observer files are in {0}. Installed files are not a connection: the Copilot CLI loads them only if extensions are enabled for your CLI version (they are experimental; some organizations disable them) and you accept its folder-trust and extension-launch prompts yourself; then start a new session. The Observer line above reports live feeds on their own evidence and cannot tell which copy of the observer sent them. Agentic Watcher never runs the extension.", target)
        case .newerInstalled:
            return L("Revision {0} in {1} is newer than this app's revision {2}; it is left unchanged (never downgraded).",
                     installedRevision.map { "\($0)" } ?? "?", target, bundledRevision.map { "\($0)" } ?? "?")
        case .updateAvailable:
            return L("Revision {0} is installed in {1}; this app carries revision {2}. Nothing is replaced until you press Update, and the Copilot CLI may ask you to approve the extension again.",
                     installedRevision.map { "\($0)" } ?? "?", target, bundledRevision.map { "\($0)" } ?? "?")
        case .userManaged:
            return L("{0} already contains a copy that Agentic Watcher did not install. It is never changed, updated or removed by the app; remove or rename it yourself if you want the bundled observer.", target)
        case .modified:
            return L("The copy in {0} changed after Agentic Watcher installed it (its files, owner or permissions), so the app leaves it exactly as it is and never updates or removes it.", target)
        case .deletedByUser:
            return L("The copy in {0} was deleted outside Agentic Watcher, so it is not put back automatically. Press Install to restore it.", target)
        case .removed:
            return L("You removed the observer from {0}; its copy was moved whole into Agentic Watcher's data folder (Show Kept Copies), never deleted. It is not put back automatically; press Install to restore it.", target)
        case .notInstalled:
            return L("Nothing is installed in {0}, so there is nothing to update or remove. Press Install to place the files once.", target)
        case .downgradeBlocked:
            return L("Revision {0} was placed in {1} before and is no longer there; this app carries the older revision {2}, so it never puts back older files. Use Agentic Watcher with revision {0} or newer, or copy the files yourself if you really want the older revision.",
                     recordedRevision.map { "\($0)" } ?? "?", target, bundledRevision.map { "\($0)" } ?? "?")
        case .optedOut:
            return L("Automatic setup is off, so nothing is placed in {0}. Press Install to place the files once.", target)
        case .differentVolume:
            return L("{0} is on a different volume from Agentic Watcher's data folder, so the files cannot be placed atomically and nothing was changed. Copy them manually if you want the observer.", home)
        case .busy:
            return L("Another Agentic Watcher process is changing the observer files. Press Try Again in a moment.")
        case .failed(.tooManyKept):
            if let installed = installedRevision {
                return L("Revision {0} stays installed in {1} and unchanged, but updates pause while too many kept folders wait in Agentic Watcher's data folder. Review them with Show Kept Copies, then press Try Again. Remove still works.", installed, target)
            }
            return L("Nothing was placed and no folder was created: too many kept folders wait in Agentic Watcher's data folder. Review them with Show Kept Copies, then press Try Again.")
        case .failed(.records):
            return L("Agentic Watcher could not read or save its own setup records. If this happened while an action was running, that action may have been carried out partly or completely in the Copilot folder; nothing was deleted, and the Copilot folder, your choices and any kept copies in {0} stay as they are. Install, Update and Remove stay unavailable until the records can be saved. Do not delete that folder: press Try Again later, and if this persists check that it is readable and writable by you.", dataFolder ?? "CopilotObserver")
        case .failed(let failure):
            return L("The observer could not be placed ({0}). No partial copy is left in the Copilot folder; Agentic Watcher tries again at the next launch, or press Try Again.", Self.text(failure))
        }
    }

    /// Where the folder came from (shown with the folder).
    var sourceLine: String? {
        guard let source = homeSource, let path = homeDisplay ?? homePath else { return nil }
        switch source {
        case .chosen: return L("Copilot folder: {0} (chosen in Agentic Watcher)", path)
        case .environment: return L("Copilot folder: {0} (from COPILOT_HOME)", path)
        case .standard: return L("Copilot folder: {0} (default)", path)
        }
    }

    var keptLine: String? {
        switch keptCopies {
        case 0: return nil
        case 1: return L("1 folder is kept whole in Agentic Watcher's data folder (a copy you removed or replaced, a copy that changed during an update or removal, or files from an unfinished setup). Agentic Watcher never deletes it; review or delete it yourself.")
        default: return L("{0} folders are kept whole in Agentic Watcher's data folder (copies you removed or replaced, copies that changed during an update or removal, or files from unfinished setups). Agentic Watcher never deletes them; review or delete them yourself.", keptCopies)
        }
    }

    static func text(_ problem: CopilotObserverFolderProblem) -> String {
        switch problem {
        case .invalidPath: return L("not a plain absolute folder path")
        case .notFound: return L("it does not exist")
        case .symbolicLink: return L("it is a symbolic link")
        case .notDirectory: return L("it is not a folder")
        case .notOwned: return L("it is not owned by you")
        case .writableByOthers: return L("other users can write to it")
        case .unreadable: return L("it could not be read")
        case .extensionsSymbolicLink: return L("its extensions folder is a symbolic link")
        case .extensionsNotDirectory: return L("its extensions item is not a folder")
        case .extensionsNotOwned: return L("its extensions folder is not owned by you")
        case .extensionsWritableByOthers: return L("other users can write to its extensions folder")
        case .extensionsUnreadable: return L("its extensions folder could not be read or created")
        }
    }

    static func text(_ failure: CopilotObserverDeploymentFailure) -> String {
        switch failure {
        case .appData: return L("Agentic Watcher's data folder is missing or not private")
        case .records: return L("Agentic Watcher's setup records could not be read or saved")
        case .fileSystem: return L("a file operation failed")
        case .changedDuringSetup: return L("a folder changed while the files were being placed")
        case .interruptedChange: return L("an interrupted earlier change cannot be finished yet")
        case .accountHome: return L("your home folder could not be determined")
        case .tooManyKept: return L("too many kept folders are waiting in Agentic Watcher's data folder; review them with Show Kept Copies")
        }
    }
}
