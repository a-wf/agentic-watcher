import AppKit
import CAMCore
import Foundation

/// The user's answer to the "Enable Observer Support…" confirmation.
enum CopilotObserverSettingsConfirmationAnswer: Equatable {
    /// Cancel: nothing is written.
    case cancelled
    /// Confirmed, but without confirming that Copilot is quit: nothing is written.
    case confirmedWithoutQuitting
    case confirmed
}

/// What the confirmation dialog shows (exact file and changes).
struct CopilotObserverSettingsConfirmation: Equatable {
    /// Absolute path of the exact `settings.json` (data, never translated).
    let settingsPath: String
    let changesExperimental: Bool
    let changesExtensions: Bool

    /// The exact edit scope shown, and the only one `enable` may apply.
    var changes: CopilotObserverSettingsChanges {
        CopilotObserverSettingsChanges(experimental: changesExperimental, extensions: changesExtensions)
    }
}

/// The latest explicit "Enable Observer Support…" result.
enum CopilotObserverSettingsActionResult: Equatable {
    case outcome(CopilotObserverSettingsOutcome)
    /// The dialog was confirmed without confirming that Copilot is quit.
    case notConfirmed
    /// The Copilot folder changed while the dialog was open.
    case folderChanged
}

/// Runs the bundled observer placement and selection
/// (`CopilotObserverDeployer`) off the main thread: once at launch and on the
/// Pets page's explicit actions. Each pass records which app bundle the
/// placed fixed entry loads in new Copilot sessions (or "paused" while
/// automatic observer updates are off). No polling and no prompts: a failed
/// attempt is retried at the next launch or with "Try Again". It never runs
/// the extension or changes Copilot settings, so whether the observer is
/// *connected* stays `PetObserverStatus`'s job (feed evidence).
///
/// Separately, it reads (never writes) the Copilot folder's `settings.json`
/// readiness after each placement pass and on "Check Again", and runs the
/// explicit, user-confirmed "Enable Observer Support…" change
/// (`CopilotObserverSettings`) for exactly the folder shown in the dialog.
/// All of these run one at a time (`isWorking`), off the main thread. There
/// is no automatic write, startup prompt, restart, launch or approval.
@MainActor
final class CopilotObserverDeploymentController: ObservableObject {
    static let shared = CopilotObserverDeploymentController()

    @Published private(set) var status = CopilotObserverDeploymentStatus.checking
    /// An action is running (buttons are disabled meanwhile).
    @Published private(set) var isWorking = false
    /// Read-only readiness of `<status.homePath>/settings.json` (nil until
    /// the first pass). Configuration only: never a connection.
    @Published private(set) var settingsReport: CopilotObserverSettingsReport?
    /// The latest explicit settings action, for the folder still shown.
    @Published private(set) var settingsAction: CopilotObserverSettingsActionResult?

    private let deployer: CopilotObserverDeployer
    private let settings: CopilotObserverSettings
    private let confirmSettingsChange: @MainActor (CopilotObserverSettingsConfirmation) -> CopilotObserverSettingsConfirmationAnswer
    private let confirmAdoption: @MainActor (CopilotObserverAdoptionOffer) -> Bool
    private var started = false

    /// `settings`, `confirm` and `confirmAdoption` are test seams
    /// (disposable folders; scripted answers instead of the modal dialogs).
    init(
        deployer: CopilotObserverDeployer = .forThisApp(payloadDirectory: CopilotObserverDeploymentController.bundledPayload),
        settings: CopilotObserverSettings = CopilotObserverSettings(),
        confirm: @escaping @MainActor (CopilotObserverSettingsConfirmation) -> CopilotObserverSettingsConfirmationAnswer
            = CopilotObserverDeploymentController.presentSettingsConfirmation,
        confirmAdoption: @escaping @MainActor (CopilotObserverAdoptionOffer) -> Bool
            = CopilotObserverDeploymentController.presentAdoptionConfirmation
    ) {
        self.deployer = deployer
        self.settings = settings
        self.confirmSettingsChange = confirm
        self.confirmAdoption = confirmAdoption
    }

    /// The payload of a packaged `.app` only; nil for `swift run` and other
    /// unbundled executables, which therefore never place anything.
    nonisolated static var bundledPayload: URL? {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app", let resources = bundle.resourceURL else { return nil }
        return resources.appendingPathComponent(CopilotObserverPayload.directoryName, isDirectory: true)
    }

    /// Launch: one automatic evaluation (records this app's bundled observer
    /// as the one new sessions load, or "paused"; places the fixed entry only
    /// into a fresh destination and replaces an unchanged managed older
    /// entry or standalone copy, both only while automatic observer updates
    /// are on).
    func start() {
        guard !started else { return }
        started = true
        perform(.automatic)
    }

    func perform(_ action: CopilotObserverDeployer.Action) {
        guard !isWorking else { return }
        isWorking = true
        let deployer = deployer
        let settings = settings
        Task.detached(priority: .utility) {
            let result = deployer.run(action)
            // Read-only, for the folder placement just resolved.
            let report = settings.inspect(homePath: result.homePath)
            await MainActor.run {
                if result.homePath != self.status.homePath { self.settingsAction = nil }
                var shown = result
                shown.notice = Self.carriedNotice(result, previous: self.status)
                self.status = shown
                self.settingsReport = report
                self.isWorking = false
            }
        }
    }

    /// Keeps an "updated"/"adopted" notice (with its restart advice) across
    /// later passes that change nothing, while the same revision stays
    /// installed in the same folder.
    nonisolated static func carriedNotice(
        _ result: CopilotObserverDeploymentStatus, previous: CopilotObserverDeploymentStatus
    ) -> CopilotObserverDeploymentStatus.Notice? {
        if let notice = result.notice { return notice }
        guard let notice = previous.notice, notice != .adoptionOutdated,
              result.state == .installed, previous.state == .installed,
              result.homePath == previous.homePath, result.installedRevision == previous.installedRevision
        else { return nil }
        return notice
    }

    /// "Adopt This Copy…": explains exactly which one file is replaced (the
    /// manual copy's `extension.mjs`, by the fixed entry), what stays and
    /// what happens afterwards, then (only if confirmed) switches exactly the
    /// offer shown. The deployer re-checks the folder, that file and the
    /// listed entries under its lock and changes nothing if anything
    /// differs. Cancel and Return do nothing; nothing is ever adopted
    /// without this dialog.
    func adoptCopy() {
        guard !isWorking, let offer = status.adoptionOffer else { return }
        guard confirmAdoption(offer) else { return }
        // The dialog is modal: a pass may have finished meanwhile; the
        // deployer still refuses if the folder no longer matches the offer.
        guard !isWorking else { return }
        perform(.adopt(offer))
    }

    /// The native adoption confirmation (Cancel is the default button).
    static func presentAdoptionConfirmation(_ offer: CopilotObserverAdoptionOffer) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L("Switch this observer copy to the fixed entry?")
        alert.informativeText = offer.confirmationMessage
        let adopt = alert.addButton(withTitle: L("Adopt"))
        let cancel = alert.addButton(withTitle: L("Cancel"))
        adopt.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// "Check Again": re-reads `settings.json` of the folder shown (read-only).
    func recheckSettings() {
        guard !isWorking else { return }
        isWorking = true
        let settings = settings
        let home = status.homePath
        Task.detached(priority: .utility) {
            let report = settings.inspect(homePath: home)
            await MainActor.run {
                if home == self.status.homePath { self.settingsReport = report }
                self.isWorking = false
            }
        }
    }

    /// "Enable Observer Support…": asks for explicit consent naming the
    /// exact file and the exact edits, then (only if confirmed, including
    /// that Copilot is quit) updates exactly that file off the main thread,
    /// within exactly the confirmed edits (fixed before the dialog and never
    /// widened: if more is needed by then, nothing is written). Cancel
    /// writes nothing. Bound to the folder shown in the dialog: if it changed
    /// meanwhile, nothing is written.
    func enableObserverSupport() {
        guard !isWorking, let report = settingsReport, let needed = report.neededChanges, !needed.isEmpty,
              let home = status.homePath, report.homePath == home, let path = report.settingsPath
        else { return }
        let request = CopilotObserverSettingsConfirmation(
            settingsPath: path, changesExperimental: needed.experimental, changesExtensions: needed.extensions
        )
        let confirmed = request.changes
        let answer = confirmSettingsChange(request)
        switch answer {
        case .cancelled:
            return
        case .confirmedWithoutQuitting:
            settingsAction = .notConfirmed
            return
        case .confirmed:
            break
        }
        // The dialog is modal: a placement pass may have finished meanwhile.
        guard !isWorking, status.homePath == home else {
            settingsAction = .folderChanged
            return
        }
        isWorking = true
        settingsAction = nil
        let settings = settings
        Task.detached(priority: .utility) {
            let result = settings.enable(homePath: home, confirmed: confirmed)
            await MainActor.run {
                if home == self.status.homePath {
                    self.settingsReport = result.report
                    self.settingsAction = .outcome(result.outcome)
                }
                self.isWorking = false
            }
        }
    }

    /// The native confirmation. Return does not confirm (Cancel is the
    /// default button); the change also needs the "quit" checkbox.
    static func presentSettingsConfirmation(
        _ request: CopilotObserverSettingsConfirmation
    ) -> CopilotObserverSettingsConfirmationAnswer {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Enable Observer Support in your Copilot settings?")
        alert.informativeText = request.message
        let confirm = alert.addButton(withTitle: L("Update settings.json"))
        let cancel = alert.addButton(withTitle: L("Cancel"))
        confirm.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L("I have quit Copilot Desktop and every Copilot CLI session")
        alert.suppressionButton?.state = .off
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return .cancelled }
        return alert.suppressionButton?.state == .on ? .confirmed : .confirmedWithoutQuitting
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
        panel.message = L("Choose your Copilot folder (the one your COPILOT_HOME points to). Agentic Watcher uses it only to place the observer extension and to read its settings.json; choosing it changes no Copilot setting.")
        panel.prompt = L("Use This Folder")
        if let current = status.homePath {
            panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform(.chooseHome(url.path))
    }

    /// Opens the private staging folder holding kept items (`replaced-…`,
    /// `removed-…`, `kept-…`) in Finder, for the user to review and clean
    /// up. The app itself never deletes them or moves them to the Trash.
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
        case .updateAvailable: return installedIsStandalone ? L("Older standalone copy") : L("Update available")
        case .userManaged: return L("Your own copy is in place")
        case .modified: return L("Changed after installation")
        case .deletedByUser: return L("Deleted outside Agentic Watcher")
        case .removed: return L("Removed")
        case .optedOut: return L("Not installed (observer paused)")
        case .notInstalled: return L("Not installed")
        case .downgradeBlocked: return L("Newer revision was installed here")
        case .differentVolume: return L("Copilot folder on another volume")
        case .busy: return L("Busy")
        case .failed(.tooManyKept): return installedRevision == nil ? L("Setup paused") : L("Update paused")
        case .failed: return installedRevision == nil ? L("Setup failed") : L("Update failed")
        }
    }

    /// One or two plain sentences; paths are data and never translated.
    var detail: String {
        let target = targetDisplay ?? "~/.copilot/extensions/agentic-watcher-observer"
        let home = homeDisplay ?? homePath ?? "~/.copilot"
        let installed = installedRevision.map { "\($0)" } ?? "?"
        let bundled = bundledRevision.map { "\($0)" } ?? "?"
        switch state {
        case .checking:
            return L("Checking the Copilot CLI extension folder…")
        case .notBundled:
            return L("This build carries no observer files (for example swift run), so nothing is placed. Copy the files manually if you want the observer.")
        case .payloadInvalid:
            return L("The observer files bundled with this app failed verification, so nothing was placed. Reinstall Agentic Watcher.")
        case .homeMissing:
            return L("No Copilot folder was found at {0}. Agentic Watcher does not create it: once Copilot has created it (or after you choose its folder below), press Try Again.", home)
        case .folderRefused(let problem):
            return L("{0} cannot be used ({1}). Nothing was placed, and Agentic Watcher does not fall back to another folder.", home, Self.text(problem))
        case .installed:
            var parts = [L("The fixed observer entry is in {0}. For each new Copilot session it loads the observer bundled with the Agentic Watcher app selected below, so app updates do not change this folder.", target)]
            if adopted {
                parts.append(L("Only its extension.mjs is managed; your other files there stay exactly as they are."))
            }
            parts.append(L("Installed files are not a connection: Copilot loads the entry only when experimental features and extensions are on for this Copilot folder (some organizations disable extensions), in a new local session, after any extension prompt is approved. The Observer line above reports live feeds on their own evidence and cannot tell which copy of the observer sent them. Agentic Watcher never runs the extension."))
            return parts.joined(separator: " ")
        case .newerInstalled:
            return L("Entry revision {0} in {1} is newer than this app's entry revision {2}; it is left unchanged (never downgraded).", installed, target, bundled)
        case .updateAvailable:
            if installedIsStandalone {
                if automaticSetup {
                    return L("{0} holds an older standalone copy of the observer (revision {1}) placed by an earlier Agentic Watcher. It is switched to the fixed entry at the next launch (or press Update now); the replaced copy is kept once in Agentic Watcher's data folder, and the Copilot CLI may ask you to approve the extension again.", target, installed)
                }
                return L("{0} holds an older standalone copy of the observer (revision {1}) placed by an earlier Agentic Watcher. It runs on its own, so pausing does not stop it: press Update to switch it to the fixed entry (the replaced copy is kept once in Agentic Watcher's data folder), or Remove it.", target, installed)
            }
            if automaticSetup {
                return L("Entry revision {0} is in {1}; this app carries entry revision {2}. It is replaced at the next launch (or press Update now); the replaced entry is kept in Agentic Watcher's data folder, and the Copilot CLI may ask you to approve the extension again.", installed, target, bundled)
            }
            return L("Entry revision {0} is in {1}; this app carries entry revision {2}. Nothing is replaced until you press Update, and the Copilot CLI may ask you to approve the extension again.", installed, target, bundled)
        case .userManaged:
            return L("{0} already contains a copy that Agentic Watcher did not install. Unless you let Agentic Watcher manage it, it is never changed, updated or removed by the app; remove or rename it yourself if you want the bundled observer.", target)
        case .modified:
            return L("The copy in {0} changed after Agentic Watcher installed or adopted it (its files, owner or permissions), so the app leaves it exactly as it is and never updates or removes it.", target)
        case .deletedByUser:
            return L("The copy in {0} was deleted outside Agentic Watcher, so it is not put back automatically. Press Install to restore it.", target)
        case .removed:
            return L("You removed the observer from {0}; its copy was moved whole into Agentic Watcher's data folder (Show Kept Copies), never deleted. It is not put back automatically; press Install to restore it.", target)
        case .notInstalled:
            return L("Nothing is installed in {0}, so there is nothing to update or remove. Press Install to place the files once.", target)
        case .downgradeBlocked:
            return L("Revision {0} was placed in {1} before and is no longer there; this app carries the older revision {2}, so it never puts back older files. Use Agentic Watcher with revision {0} or newer, or copy the files yourself if you really want the older revision.",
                     recordedRevision.map { "\($0)" } ?? "?", target, bundled)
        case .optedOut:
            return L("Automatic observer updates are off, so the observer is paused and nothing is placed in {0}. Press Install to place the fixed entry once; it stays passive until you turn automatic observer updates back on.", target)
        case .differentVolume:
            return L("{0} is on a different volume from Agentic Watcher's data folder, so the files cannot be placed atomically and nothing was changed. Copy them manually if you want the observer.", home)
        case .busy:
            return L("Another Agentic Watcher process is changing the observer files. Press Try Again in a moment.")
        case .failed(.tooManyKept):
            if let installedRevision {
                return L("Revision {0} stays installed in {1} and unchanged, but updates (automatic ones included) pause while too many kept folders wait in Agentic Watcher's data folder: the limit is {2}. Review them with Show Kept Copies, which opens that folder in Finder, delete the old copies you no longer need yourself, then press Try Again. Agentic Watcher never deletes them or moves them to the Trash. Remove still works.", installedRevision, target, CopilotObserverDeployer.keptLimit)
            }
            return L("Nothing was placed and no folder was created: too many kept folders wait in Agentic Watcher's data folder (the limit is {0}). Review them with Show Kept Copies, which opens that folder in Finder, delete the ones you no longer need yourself, then press Try Again. Agentic Watcher never deletes them or moves them to the Trash.", CopilotObserverDeployer.keptLimit)
        case .failed(.records):
            return L("Agentic Watcher could not read or save its own setup records. If this happened while an action was running, that action may have been carried out partly or completely in the Copilot folder; nothing was deleted, and the Copilot folder, your choices and any kept copies in {0} stay as they are. Install, Update and Remove stay unavailable until the records can be saved. Do not delete that folder: press Try Again later, and if this persists check that it is readable and writable by you.", dataFolder ?? "CopilotObserver")
        case .failed(let failure):
            if let installedRevision {
                return L("The update of {0} to revision {1} could not be completed ({2}). Agentic Watcher left revision {3} there as it found it and tries again at the next launch, or press Try Again.",
                         target, bundled, Self.text(failure), installedRevision)
            }
            return L("The observer could not be placed ({0}). No partial copy is left in the Copilot folder; Agentic Watcher tries again at the next launch, or press Try Again.", Self.text(failure))
        }
    }

    /// Which observer new Copilot sessions load (global, separate from the
    /// folder above; paths are data). Never a connection.
    var selectionLine: String? {
        let own = observerRevision.map { "\($0)" } ?? "?"
        switch selection {
        case nil:
            return nil
        case .active?:
            return L("Observer updates: on. New Copilot sessions load observer revision {0} from this app ({1}). After you replace, update or move the app, new sessions stay passive until you open it once.", own, payloadPath ?? "?")
        case .paused?:
            return L("Observer updates: off, so the observer is paused. New Copilot sessions load nothing, observers already running stop writing within about 5 seconds, and the pet uses session logs. Turning this back on applies to new sessions only. A copy of the observer you manage yourself is not affected.")
        case .newerSelected(let revision, let path, let available)?:
            if available {
                return L("Observer updates: on. New Copilot sessions keep loading the newer observer revision {0} from {1}; this app (revision {2}) never selects an older revision.", revision, path ?? "?", own)
            }
            return L("Observer updates: on, but the newer observer revision {0} selected before ({1}) is no longer there or has changed, so new sessions stay passive and the pet uses session logs. Open that Agentic Watcher (or a newer one) again; this app (revision {2}) never selects an older revision.", revision, path ?? "?", own)
        case .unsupportedLocation?:
            return L("This copy of Agentic Watcher runs from a read-only location (a disk image or a quarantined download), so new sessions do not load its observer; any earlier selection stays. Move Agentic Watcher to a writable folder such as Applications and open it from there.")
        case .failed?:
            return L("The observer selection could not be saved, so new Copilot sessions keep the previous one. Press Try Again; if this persists, check Agentic Watcher's data folder.")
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
        case 1: return L("1 item is kept whole in Agentic Watcher's data folder: something you removed, an older copy or entry replaced once by the fixed entry, or something that changed during a change or was left unfinished. App updates do not add to these. Agentic Watcher never deletes it or moves it to the Trash; cleaning up is yours: Show Kept Copies opens the folder in Finder. New placements and replacements pause at {0} kept items.", CopilotObserverDeployer.keptLimit)
        default: return L("{0} items are kept whole in Agentic Watcher's data folder: things you removed, older copies or entries replaced once by the fixed entry, or things that changed during a change or were left unfinished. App updates do not add to these. Agentic Watcher never deletes them or moves them to the Trash; cleaning up is yours: Show Kept Copies opens the folder in Finder, where you can delete the ones you no longer need. New placements and replacements pause at {1} kept items.", keptCopies, CopilotObserverDeployer.keptLimit)
        }
    }

    /// What the latest pass changed (or refused), with restart advice.
    var noticeText: String? {
        switch notice {
        case nil: return nil
        case .updated(let from)?:
            let to = installedRevision.map { "\($0)" } ?? bundledRevision.map { "\($0)" } ?? "?"
            return L("Replaced revision {0} with the fixed entry (revision {1}); the replaced copy is kept in Agentic Watcher's data folder. Copilot sessions that were already running keep the observer they loaded: start a new local session (or reopen Copilot Desktop or the Copilot CLI) to use it. Copilot may ask you to approve the extension again.", from, to)
        case .adopted?:
            return L("Your copy now uses the fixed entry: only its extension.mjs was replaced (the old file is kept in Agentic Watcher's data folder) and your other files are unchanged. Agentic Watcher updates no longer change that folder. Running Copilot sessions keep what they loaded until you start a new session; Copilot may ask you to approve the extension again.")
        case .adoptionOutdated?:
            return L("Nothing was adopted: the copy or its folder changed after you confirmed, so it no longer matches what you were shown. Nothing was changed; check the folder and try again.")
        }
    }

    /// Shown with `.userManaged`/`.modified` when the copy can be switched.
    var adoptionLine: String? {
        guard adoptionOffer != nil else { return nil }
        return L("Its extension.mjs is a released Agentic Watcher observer entry. Adopt This Copy… (asks first) replaces only that file with the fixed entry, so later Agentic Watcher updates no longer need to change this folder; everything else in it stays as it is.")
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

extension CopilotObserverAdoptionOffer {
    /// The adoption dialog's informative text: the exact file replaced, what
    /// stays untouched, what happens afterwards, and restart advice. Paths
    /// and file names are data.
    var confirmationMessage: String {
        var lines = [L("Agentic Watcher will change exactly one file in this folder:"), targetPath + "/extension.mjs", ""]
        lines.append(L("• extension.mjs (a released Agentic Watcher observer entry) is replaced by the fixed entry bundled with this app (entry revision {0}) in one atomic step. The replaced file is kept whole in Agentic Watcher's data folder (Show Kept Copies), never deleted.", revision))
        if !preservedFiles.isEmpty {
            lines.append(L("• Everything else stays exactly where and as it is: {0}.", preservedFiles.joined(separator: ", ")))
        }
        if !missingFiles.isEmpty {
            lines.append(L("• Missing files ({0}) are not added.", missingFiles.joined(separator: ", ")))
        }
        lines.append(L("Nothing is changed if the folder or that file changed after this dialog opened. No Copilot setting is changed."))
        lines.append("")
        lines.append(L("Afterwards, while automatic observer updates are on, new Copilot sessions load the observer bundled with the selected Agentic Watcher app, so Agentic Watcher updates no longer change this folder; turning automatic observer updates off pauses it. Remove later moves only that entry out of the folder."))
        lines.append(L("Copilot sessions that are already running keep the observer they loaded; start a new session to use the fixed entry. Copilot may ask you to approve the extension again."))
        return lines.joined(separator: "\n")
    }
}

// MARK: - Settings readiness presentation (English source text; translated with `L`)

extension CopilotObserverSettingsReport {
    /// Short state name. Configuration only: never a connection.
    var title: String {
        switch readiness {
        case .enabled: return L("On in settings.json")
        case .needsChange: return L("Off in settings.json")
        case .refused(.fileMissing): return L("No settings.json yet")
        case .refused(.folderMissing): return L("Copilot folder not found")
        case .refused(.folderUnknown): return L("Copilot folder not known yet")
        case .refused: return L("settings.json not usable")
        }
    }

    /// One or two plain sentences; the path is data and never translated.
    var detail: String {
        let file = settingsPath ?? "~/.copilot/settings.json"
        switch readiness {
        case .enabled:
            return L("Experimental features and extensions are on in {0}. That is configuration, not a connection: Copilot loads the observer only in a new local session, after any extension prompt is approved.", file)
        case .needsChange:
            return L("In {0}: experimental features {1}, extensions {2}. Copilot loads extensions only when both are on. Enable Observer Support… can turn them on after you confirm; you can also turn them on in Copilot yourself.",
                     file, experimentalEnabled ? L("on") : L("off"), extensionsEnabled ? L("on") : L("off"))
        case .refused(.folderUnknown):
            return L("Agentic Watcher has not determined the Copilot folder yet. Nothing is read or changed until it has.")
        case .refused(.fileMissing), .refused(.folderMissing):
            return L("{0} does not exist. Agentic Watcher never creates it. Once Copilot has created its settings file, press Check Again; you can also turn on experimental features and extensions in Copilot yourself.", file)
        case .refused(let problem):
            return L("{0} is left exactly as it is ({1}). Agentic Watcher does not repair it; you can turn on experimental features and extensions in Copilot yourself.", file, Self.text(problem))
        }
    }

    /// Shown only when some extensions are individually disabled (no IDs).
    var disabledExtensionsNote: String? {
        guard hasIndividuallyDisabledExtensions else { return nil }
        return L("Some extensions are individually disabled in this file. Those choices are kept: if the Agentic Watcher observer is one of them, turn it on again in Copilot's extension list yourself.")
    }

    static func text(_ problem: CopilotObserverSettingsProblem) -> String {
        switch problem {
        case .folderUnknown: return L("the Copilot folder is not known yet")
        case .invalidPath: return L("not a plain absolute folder path")
        case .folderMissing: return L("the Copilot folder does not exist")
        case .folderNotUsable: return L("the Copilot folder is a symbolic link, not yours, writable by others or unreadable")
        case .fileMissing: return L("settings.json does not exist")
        case .symbolicLink: return L("settings.json is a symbolic link")
        case .notRegularFile: return L("settings.json is not a regular file")
        case .hardLinked: return L("settings.json has more than one hard link")
        case .notOwned: return L("settings.json is not owned by you")
        case .writableByOthers: return L("other users can write to settings.json")
        case .readOnly: return L("settings.json is read-only")
        case .tooLarge: return L("settings.json is larger than 1 MB")
        case .unreadable: return L("settings.json could not be read")
        case .malformed: return L("settings.json is not plain JSON, for example it contains comments")
        case .duplicateKey: return L("settings.json repeats a key")
        case .unexpectedType: return L("a related setting in settings.json has an unexpected type")
        case .changed: return L("settings.json or its folder changed meanwhile")
        case .writeFailed: return L("the updated file could not be written")
        }
    }
}

extension CopilotObserverSettingsActionResult {
    /// The latest action's result. "Configured" is never "running".
    var text: String {
        switch self {
        case .outcome(.alreadyEnabled):
            return L("Already on: nothing was written. Observer support is configured, which does not mean the observer is running.")
        case .outcome(.updated):
            return L("settings.json was updated. Observer support is configured, not running: reopen Copilot Desktop (or start the Copilot CLI), approve the extension if Copilot asks, then start a new local session. Only a live feed on the Observer line shows a connection.")
        case .outcome(.refused(.changed)):
            return L("Nothing was changed: settings.json or its folder changed meanwhile. Press Check Again, then confirm the changes shown.")
        case .outcome(.refused(let problem)):
            return L("Nothing was changed ({0}).", CopilotObserverSettingsReport.text(problem))
        case .outcome(.conflict(let kept)):
            return L("Another program changed settings.json while it was being updated. Agentic Watcher overwrote and deleted neither version: settings.json stays as it is now, and the other version is kept at {0}. Compare them, keep what you need and delete the extra file yourself, then press Check Again.", kept)
        case .notConfirmed:
            return L("Nothing was changed: tick the confirmation that Copilot Desktop and every Copilot CLI session are quit, then try again.")
        case .folderChanged:
            return L("Nothing was changed: the Copilot folder changed while the dialog was open. Check the folder, then try again.")
        }
    }

    var isSuccess: Bool {
        switch self {
        case .outcome(.alreadyEnabled), .outcome(.updated): return true
        default: return false
        }
    }
}

extension CopilotObserverSettingsConfirmation {
    /// The dialog's informative text: exact file, exact keys, global effects
    /// and what is never done. The path is data.
    var message: String {
        var lines = [L("Agentic Watcher will edit only this file:"), settingsPath, ""]
        if changesExperimental {
            lines.append(L("• Sets \"experimental\": true. This turns on Copilot's experimental features for every Copilot session that uses this folder, not only for the observer."))
        }
        if changesExtensions {
            lines.append(L("• Sets \"enabled\": true inside \"extensions\". Every other installed extension also becomes eligible to load, still subject to Copilot's own approval prompts and your organization's policies."))
        }
        lines.append(L("Everything else in the file stays exactly as it is, including individually disabled extensions, trust and permissions. No file is created and no backup is kept. Agentic Watcher does not restart, launch or approve anything, and changes nothing if the file changes meanwhile."))
        lines.append("")
        lines.append(L("First quit Copilot Desktop and every Copilot CLI session, so they cannot write the file at the same time. Afterwards reopen Copilot, approve the extension if asked, and start a new local session. To undo, set these values back yourself, in the file or in Copilot's own settings where available."))
        return lines.joined(separator: "\n")
    }
}
