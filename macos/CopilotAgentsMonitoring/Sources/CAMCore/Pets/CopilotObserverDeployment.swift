import CryptoKit
import Darwin
import Foundation

// Automatic placement of the bundled Copilot CLI observer extension.
//
// A packaged Agentic Watcher carries the canonical observer files
// (`integrations/copilot-extension/agentic-watcher-observer/`, plus the
// project LICENSE and a revision/SHA-256 manifest) in
// `Contents/Resources/CopilotObserver/` (scripts/install-app.sh). On launch
// the app copies them, once, to `<copilot home>/extensions/
// agentic-watcher-observer/`, where the Copilot CLI looks for user
// extensions. That is all it does: it never runs, loads or contacts the
// extension, never changes Copilot CLI settings, experimental mode, folder
// trust, extension-launch approval or enterprise policy, never uses the
// network and never escalates privileges. Whether the CLI loads the files
// stays entirely under the user's and Copilot's control, so "installed" is
// never "connected" (that is `PetObserverStatus`, from the feed alone).
//
// Safety rules:
// - Only the exact target folder is ever created, replaced or removed, and
//   only a copy this app provably placed: a private receipt (Watcher's own
//   data folder) records the destination, the directory identity
//   (device:inode) and every file's SHA-256. A copy without a matching
//   receipt -- manual, unknown, or even byte-identical -- is never touched;
//   a managed copy that changed (files, owner, or group/other write
//   permission on the folder or any file) is never touched either.
// - A managed copy the user deleted is not put back automatically, and a
//   newer revision never silently replaces the previously approved bytes:
//   updates, restores and removal are explicit actions. Nothing downgrades:
//   after a newer revision was placed, an older app never restores older
//   bytes (not even with Install).
// - Copilot folders are opened descriptor-relative without following a
//   symlink at the Copilot home, `extensions` or target components; they
//   must be real folders owned by this user and not writable by others.
//   Preexisting folders are never created over, re-permissioned or repaired
//   (only a missing `extensions` folder is created, `0700`).
// - Files are written in a private staging folder inside Watcher's data
//   folder (never where the CLI discovers extensions) and published with one
//   atomic, non-overwriting rename (`RENAME_EXCL`); updates swap atomically
//   (`RENAME_SWAP`) and removal moves the copy out first. A copy found
//   changed after it was moved is put back (or, if that fails, kept in
//   Watcher's data folder), never deleted. A replaced or removed copy is
//   never deleted either: it stays whole in the private staging folder,
//   retired as `removed-…` (verified unchanged) or kept as `kept-…`, for
//   the user to review. Every such move is one atomic, non-overwriting
//   rename through the staging folder's descriptor (no path-based call, no
//   Trash), so a concurrent path swap cannot redirect it. The app deletes
//   no stage entry at all -- not even an empty folder it created -- and
//   never unlinks or moves an individual file. Every staging entry
//   (including `removed-…`) is counted and shown; new placements and
//   updates pause while `maxKept` entries wait (Remove stays available).
// - Unchanged means the recorded folder identity, every file's SHA-256 and
//   the exact permission bits of the folder and every file as placed;
//   records without recorded modes (earlier builds) never match.
// - One cooperating process at a time (`flock` on a private lock file). An
//   interrupted transaction is finished on the next run from its recorded
//   intent (stage name, stage identity recorded before anything is written,
//   staged and old snapshots); files are claimed only when their identity
//   and every byte match, and a staged entry that is not provably this
//   app's own is kept, never deleted.

/// The observer files bundled in a packaged app.
public struct CopilotObserverPayload: Sendable, Equatable {
    public static let directoryName = "CopilotObserver"
    static let manifestName = "manifest.json"
    static let manifestFormat = "agentic-watcher-observer-payload"
    static let manifestVersion = 1
    /// Exactly these files are bundled and placed.
    static let fileNames: Set<String> = ["extension.mjs", "observer-core.mjs", "feed-writer.mjs", "LICENSE"]
    static let maxFileBytes = 256 * 1_024
    static let maxManifestBytes = 4 * 1_024
    static let maxRevision = 1_000_000

    /// One monotonically increasing package revision (scripts/observer-payload.sh).
    public let revision: Int
    /// File name -> SHA-256 (lowercase hex).
    let hashes: [String: String]
    let contents: [String: Data]

    enum Problem: Error, Equatable {
        /// No payload folder (for example `swift run`).
        case notBundled
        /// Present but not exactly the manifest's files and bytes.
        case invalid
    }

    private struct Manifest: Decodable {
        let format: String
        let version: Int
        let revision: Int
        let files: [String: String]
    }

    /// Reads and verifies the payload folder: exactly the manifest plus the
    /// four expected regular files (bounded), each matching its SHA-256.
    static func load(directory: URL) -> Result<CopilotObserverPayload, Problem> {
        let parentFD: FileDescriptor
        switch SecureFS.openAnchorDirectory(directory.deletingLastPathComponent().path) {
        case .success(let fd): parentFD = fd
        case .failure: return .failure(.notBundled)
        }
        let folder: FileDescriptor
        switch SecureFS.openDirectory(in: parentFD, name: directory.lastPathComponent, fixedName: true) {
        case .success(let fd): folder = fd
        case .failure(.notFound): return .failure(.notBundled)
        case .failure: return .failure(.invalid)
        }
        let listing = SecureFS.listNames(in: folder, limit: 16)
        guard !listing.failed, !listing.truncated,
              listing.names.count == fileNames.count + 1,
              Set(listing.names) == fileNames.union([manifestName]),
              let manifestData = readRegularFile(in: folder, name: manifestName, limit: maxManifestBytes),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: manifestData),
              manifest.format == manifestFormat, manifest.version == manifestVersion,
              (1...maxRevision).contains(manifest.revision),
              Set(manifest.files.keys) == fileNames,
              manifest.files.values.allSatisfy(isSHA256Hex)
        else { return .failure(.invalid) }
        var contents: [String: Data] = [:]
        for name in fileNames {
            guard let data = readRegularFile(in: folder, name: name, limit: maxFileBytes),
                  !data.isEmpty, sha256Hex(data) == manifest.files[name]
            else { return .failure(.invalid) }
            contents[name] = data
        }
        return .success(CopilotObserverPayload(revision: manifest.revision, hashes: manifest.files, contents: contents))
    }

    static func readRegularFile(in folder: FileDescriptor, name: String, limit: Int) -> Data? {
        guard case .success(let opened) = SecureFS.openRegularFile(in: folder, name: name) else { return nil }
        return CopilotObserverDeployer.readAll(opened.0, limit: limit)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func isSHA256Hex(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Where the Copilot home used for placement came from.
public enum CopilotObserverHomeSource: String, Sendable, Equatable {
    /// Chosen in Agentic Watcher (a Watcher-only setting; never Copilot's).
    case chosen
    /// `COPILOT_HOME` as visible to this app process.
    case environment
    /// `~/.copilot` of the account (user database, not `$HOME`).
    case standard
}

/// Why a Copilot home or its `extensions` folder was refused (no fallback).
public enum CopilotObserverFolderProblem: String, Sendable, Equatable {
    case invalidPath
    case notFound
    case symbolicLink
    case notDirectory
    case notOwned
    case writableByOthers
    case unreadable
    case extensionsSymbolicLink
    case extensionsNotDirectory
    case extensionsNotOwned
    case extensionsWritableByOthers
    case extensionsUnreadable
}

/// Fixed, path-free reasons a placement attempt failed (retried at the next
/// launch or with an explicit "Try Again").
public enum CopilotObserverDeploymentFailure: String, Sendable, Equatable {
    /// Watcher's own data folder is missing or not private.
    case appData
    /// Watcher's deployment records could not be read or saved.
    case records
    case fileSystem
    /// A folder changed identity while the files were being placed.
    case changedDuringSetup
    /// An interrupted earlier change could not be finished yet.
    case interruptedChange
    /// The account home folder is unknown.
    case accountHome
    /// Too many kept folders are waiting in Watcher's data folder; new
    /// placements pause until the user reviews them (nothing is deleted).
    case tooManyKept
}

/// The placement state shown on the Pets page. Separate from
/// `PetObserverStatus`: placed files are never a connection.
public struct CopilotObserverDeploymentStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case checking
        /// No bundled payload (e.g. `swift run`): nothing is ever placed.
        case notBundled
        /// The bundled files failed verification: nothing is placed.
        case payloadInvalid
        /// The default `~/.copilot` does not exist (yet).
        case homeMissing
        case folderRefused(CopilotObserverFolderProblem)
        /// A managed, unchanged copy of the bundled revision is in place.
        case installed
        /// A managed, unchanged older revision is in place.
        case updateAvailable
        /// A managed copy of a newer revision is in place (never downgraded).
        case newerInstalled
        /// A copy this app did not place is there; it is never touched.
        case userManaged
        /// The managed copy changed after placement; it is never touched.
        case modified
        /// The managed copy was deleted outside the app (not put back).
        case deletedByUser
        /// Removed with the app's Remove action (not put back).
        case removed
        /// Automatic setup is off and nothing is installed.
        case optedOut
        /// Nothing is installed (reported for an explicit Update/Remove of a
        /// fresh destination, which never installs anything).
        case notInstalled
        /// Nothing is installed, but a newer revision (`recordedRevision`)
        /// was placed here before; this older app never restores older bytes.
        case downgradeBlocked
        /// The Copilot folder is on another volume than Watcher's data
        /// folder, so an atomic placement is impossible.
        case differentVolume
        /// Another Agentic Watcher process holds the deployment lock.
        case busy
        case failed(CopilotObserverDeploymentFailure)
    }

    public var state: State
    public var automaticSetup: Bool = true
    public var homeSource: CopilotObserverHomeSource?
    /// The Copilot home as resolved (absolute).
    public var homePath: String?
    /// `homePath` with the account home shown as `~`.
    public var homeDisplay: String?
    /// The Watcher-only folder choice, if any.
    public var chosenHome: String?
    public var bundledRevision: Int?
    /// The managed copy's revision, when one is in place.
    public var installedRevision: Int?
    /// For `.downgradeBlocked`: the newer revision recorded for this folder.
    public var recordedRevision: Int?
    /// Every entry kept whole in Watcher's private staging folder: previous
    /// copies retired by Update/Remove, copies that changed during them,
    /// unfinished staged files and anything of unknown origin. Never deleted
    /// by the app.
    public var keptCopies: Int = 0
    /// Watcher's private deployment data folder (records, kept copies).
    public var dataFolder: String?

    public init(state: State) { self.state = state }

    public static let checking = CopilotObserverDeploymentStatus(state: .checking)

    /// The target folder for display.
    public var targetDisplay: String? {
        homeDisplay.map { $0 + "/" + CopilotObserverDeployer.extensionsDirectoryName + "/" + CopilotObserverDeployer.extensionName }
    }

    /// Explicit install/restore (never automatic after a deletion/removal).
    public var canInstall: Bool {
        switch state {
        case .deletedByUser, .removed, .optedOut, .notInstalled: return true
        default: return false
        }
    }

    public var canUpdate: Bool { state == .updateAvailable }

    /// Removal of a proven, unchanged managed copy only. An update paused by
    /// the kept-folder limit still has that copy (`installedRevision` is set
    /// only for a verified managed copy), so Remove stays available; the
    /// removal itself re-verifies it.
    public var canRemove: Bool {
        switch state {
        case .installed, .updateAvailable, .newerInstalled: return true
        case .failed(.tooManyKept): return installedRevision != nil
        default: return false
        }
    }

    public var canRetry: Bool {
        switch state {
        case .homeMissing, .folderRefused, .differentVolume, .busy, .failed: return true
        default: return false
        }
    }
}

/// Places, updates and removes the bundled observer (see the file comment).
/// Not thread-safe by itself: callers run one action at a time off the main
/// thread; separate processes are serialized by the lock file.
public final class CopilotObserverDeployer: @unchecked Sendable {
    public static let extensionName = "agentic-watcher-observer"
    static let extensionsDirectoryName = "extensions"
    static let copilotDirectoryName = ".copilot"
    static let dataDirectoryName = "CopilotObserver"
    static let stagingDirectoryName = "staging"
    static let recordsName = "state.json"
    static let recordsTemporaryName = "state.json.tmp"
    static let lockName = "deploy.lock"
    static let stagePrefix = "stage-"
    static let keptPrefix = "kept-"
    /// Verified, unchanged previous copies moved out by Update/Remove.
    static let retiredPrefix = "removed-"
    static let maxRecordsBytes = 64 * 1_024
    static let maxReceipts = 16
    static let maxPathBytes = 1_024
    static let maxCopyEntries = 16
    /// New placements/updates pause (`.failed(.tooManyKept)`) while this many
    /// entries of any kind (`removed-…`, `kept-…`, unfinished or unknown)
    /// wait in the staging folder, so leftovers stay bounded; nothing is
    /// deleted, and Remove stays available.
    static let maxKept = 16

    public enum Action: Sendable, Equatable {
        /// Launch / "Try Again": places the files only into a fresh
        /// destination (no receipt, nothing there) when automatic setup is on.
        case automatic
        /// Explicit install or restore into an empty destination.
        case install
        /// Explicit update of an unchanged managed older revision.
        case update
        /// Explicit removal of an unchanged managed copy.
        case remove
        /// Watcher-only opt-out/in of automatic setup (removes nothing).
        case setAutomaticSetup(Bool)
        /// Watcher-only Copilot folder choice (nil: default resolution).
        case chooseHome(String?)
    }

    let payloadDirectory: URL?
    let appDataDirectory: URL?
    let accountHome: String?
    let environmentHome: String?
    let uid: uid_t
    /// Internal seam: tests pass disposable folders and an environment value.
    init(
        payloadDirectory: URL?, appDataDirectory: URL?, accountHome: String?, environmentHome: String?,
        uid: uid_t = getuid()
    ) {
        self.payloadDirectory = payloadDirectory
        self.appDataDirectory = appDataDirectory
        if let accountHome, accountHome.hasPrefix("/") {
            self.accountHome = accountHome
        } else {
            self.accountHome = nil
        }
        self.environmentHome = environmentHome
        self.uid = uid
    }

    /// This app's deployer: `payloadDirectory` is the bundled payload (nil
    /// when the app is not a packaged bundle), Watcher's data folder is
    /// `~/Library/Application Support/CopilotAgentsMonitoring`, the account
    /// home comes from the user database and `COPILOT_HOME` only from this
    /// process's environment (shell startup files are never read).
    public static func forThisApp(payloadDirectory: URL?) -> CopilotObserverDeployer {
        let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
        var account: String?
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            account = String(cString: directory)
        }
        return CopilotObserverDeployer(
            payloadDirectory: payloadDirectory,
            appDataDirectory: base?.appendingPathComponent(AggregateStore.directoryName, isDirectory: true),
            accountHome: account,
            environmentHome: ProcessInfo.processInfo.environment["COPILOT_HOME"]
        )
    }

    // MARK: Running

    public func run(_ action: Action) -> CopilotObserverDeploymentStatus {
        var status = CopilotObserverDeploymentStatus(state: .checking)
        let payload: CopilotObserverPayload
        switch payloadDirectory.map({ CopilotObserverPayload.load(directory: $0) }) ?? .failure(.notBundled) {
        case .success(let loaded): payload = loaded
        case .failure(.notBundled):
            // Unpackaged builds never touch any folder.
            status.state = .notBundled
            return status
        case .failure(.invalid):
            status.state = .payloadInvalid
            return status
        }
        status.bundledRevision = payload.revision
        guard let store = Store.open(appData: appDataDirectory, uid: uid) else {
            status.state = .failed(.appData)
            return status
        }
        status.dataFolder = store.dataPath
        let lock: FileDescriptor
        switch store.acquireLock() {
        case .locked(let fd): lock = fd
        case .busy:
            status.state = .busy
            return status
        case .failed:
            status.state = .failed(.appData)
            return status
        }
        defer { withExtendedLifetime(lock) {} }
        let state = evaluate(action, payload: payload, store: store, status: &status)
        status.state = state
        status.keptCopies = store.leftoverCount()
        return status
    }

    private func evaluate(
        _ action: Action, payload: CopilotObserverPayload, store: Store, status: inout CopilotObserverDeploymentStatus
    ) -> CopilotObserverDeploymentStatus.State {
        guard var records = store.loadRecords() else { return .failed(.records) }
        let loaded = records
        switch action {
        case .setAutomaticSetup(let enabled):
            records.automaticSetup = enabled
        case .chooseHome(let path):
            if let path, Self.split(path) == nil {
                status.homeSource = .chosen
                status.homePath = path
                return .folderRefused(.invalidPath)
            }
            records.chosenHome = path
        default:
            break
        }
        if records != loaded, !store.saveRecords(records) { return .failed(.records) }
        status.automaticSetup = records.automaticSetup
        status.chosenHome = records.chosenHome
        if records.pending != nil {
            guard recover(&records, store: store) else { return .failed(.interruptedChange) }
            guard store.saveRecords(records) else { return .failed(.records) }
        }

        let resolution = resolveHome(chosen: records.chosenHome)
        status.homeSource = resolution.source
        status.homePath = resolution.path
        status.homeDisplay = resolution.path.map { display($0) }
        let home: Home
        switch resolution.outcome {
        case nil: return .failed(.accountHome)
        case .missing?: return resolution.source == .standard ? .homeMissing : .folderRefused(.notFound)
        case .refused(let problem)?: return .folderRefused(problem)
        case .opened(let opened)?: home = opened
        }
        status.homePath = home.path
        status.homeDisplay = display(home.path)
        let key = home.path

        let extensions: FileDescriptor?
        switch openExtensions(in: home.fd) {
        case .absent: extensions = nil
        case .opened(let fd): extensions = fd
        case .refused(let problem): return .folderRefused(problem)
        }
        let copy = extensions.map { inspectCopy(in: $0, name: Self.extensionName) } ?? .absent
        let receipt = records.receipts[key]
        switch copy {
        case .failed:
            return .failed(.fileSystem)
        case .other:
            return receipt?.status == .installed ? .modified : .userManaged
        case .directory:
            guard let receipt, receipt.status == .installed, Self.matches(copy, receipt.copy) else {
                return receipt?.status == .installed ? .modified : .userManaged
            }
            status.installedRevision = receipt.copy.revision
            guard let extensions else { return .failed(.fileSystem) }
            if action == .remove {
                let result = remove(home: home, extensions: extensions, key: key, receipt: receipt, records: &records, store: store)
                // Removed, or put back changed: no managed revision is in place.
                if result == .removed || result == .modified { status.installedRevision = nil }
                return result
            }
            if receipt.copy.revision < payload.revision {
                guard action == .update else { return .updateAvailable }
                let result = update(
                    payload: payload, home: home, extensions: extensions, key: key, receipt: receipt,
                    records: &records, store: store
                )
                if result == .installed { status.installedRevision = payload.revision }
                if result == .modified { status.installedRevision = nil }
                return result
            }
            return receipt.copy.revision > payload.revision ? .newerInstalled : .installed
        case .absent:
            if let receipt, receipt.copy.revision > payload.revision {
                // A newer revision was placed here and is gone (deleted or
                // removed): this older app never puts back older bytes,
                // automatically or with Install. The newer receipt is kept.
                status.recordedRevision = receipt.copy.revision
                if receipt.status == .installed, action != .update, action != .remove {
                    records.receipts[key]?.status = .deletedByUser
                    guard store.saveRecords(records) else { return .failed(.records) }
                }
                return .downgradeBlocked
            }
            if action == .update || action == .remove {
                // Nothing managed is in place: report only. Never installs,
                // creates `extensions` or changes the records.
                switch receipt?.status {
                case .installed?, .deletedByUser?: return .deletedByUser
                case .removed?: return .removed
                case nil: return records.automaticSetup ? .notInstalled : .optedOut
                }
            }
            let explicit = action == .install
            if let receipt, !explicit {
                switch receipt.status {
                case .installed:
                    // Deleted outside the app: remembered, never put back automatically.
                    records.receipts[key]?.status = .deletedByUser
                    return store.saveRecords(records) ? .deletedByUser : .failed(.records)
                case .deletedByUser: return .deletedByUser
                case .removed: return .removed
                }
            }
            guard explicit || records.automaticSetup else { return .optedOut }
            let result = install(payload: payload, home: home, extensions: extensions, key: key, records: &records, store: store)
            if result == .installed { status.installedRevision = payload.revision }
            return result
        }
    }

    // MARK: Transactions

    private func install(
        payload: CopilotObserverPayload, home: Home, extensions existing: FileDescriptor?, key: String,
        records: inout Records, store: Store
    ) -> CopilotObserverDeploymentStatus.State {
        guard Self.device(of: home.fd) == store.stagingDevice else { return .differentVolume }
        guard records.receipts[key] != nil || records.receipts.count < Self.maxReceipts else { return .failed(.records) }
        // Checked before anything is created (not even `extensions`).
        guard store.leftoverCount() < Self.maxKept else { return .failed(.tooManyKept) }
        let extensions: FileDescriptor
        if let existing {
            extensions = existing
        } else {
            switch createExtensions(in: home.fd) {
            case .opened(let fd): extensions = fd
            case .refused(let problem): return .folderRefused(problem)
            case .absent: return .failed(.fileSystem)
            }
        }
        guard Self.device(of: extensions) == store.stagingDevice else { return .differentVolume }
        // Intent first: a crash from here on is finished from the records.
        guard let staged = prepareStage(.install, key: key, old: nil, payload: payload, records: &records, store: store),
              let stageName = records.pending?.stage
        else {
            return records.pending == nil ? .failed(.records) : abandon(records: &records, store: store, result: .failed(.fileSystem))
        }
        guard stillInPlace(home: home, extensions: extensions) else {
            return abandon(records: &records, store: store, result: .failed(.changedDuringSetup))
        }
        // Atomic and never overwriting: anything that appeared meanwhile wins.
        if renameatx_np(store.staging.raw, stageName, extensions.raw, Self.extensionName, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            let result: CopilotObserverDeploymentStatus.State =
                code == EEXIST ? .userManaged : (code == EXDEV ? .differentVolume : .failed(.fileSystem))
            return abandon(records: &records, store: store, result: result)
        }
        let published = inspectCopy(in: extensions, name: Self.extensionName)
        records.pending = nil
        guard Self.matches(published, staged) else {
            // Replaced right after publication: never claimed.
            _ = store.saveRecords(records)
            return .userManaged
        }
        records.receipts[key] = Receipt(status: .installed, copy: staged)
        // On failure the saved intent still lets the next run claim it.
        return store.saveRecords(records) ? .installed : .failed(.records)
    }

    private func update(
        payload: CopilotObserverPayload, home: Home, extensions: FileDescriptor, key: String, receipt: Receipt,
        records: inout Records, store: Store
    ) -> CopilotObserverDeploymentStatus.State {
        guard Self.device(of: extensions) == store.stagingDevice else { return .differentVolume }
        guard store.leftoverCount() < Self.maxKept else { return .failed(.tooManyKept) }
        guard let staged = prepareStage(.update, key: key, old: receipt.copy, payload: payload, records: &records, store: store),
              let stage = records.pending?.stage
        else {
            return records.pending == nil ? .failed(.records) : abandon(records: &records, store: store, result: .failed(.fileSystem))
        }
        guard stillInPlace(home: home, extensions: extensions),
              Self.matches(inspectCopy(in: extensions, name: Self.extensionName), receipt.copy)
        else { return abandon(records: &records, store: store, result: .failed(.changedDuringSetup)) }
        if renameatx_np(store.staging.raw, stage, extensions.raw, Self.extensionName, UInt32(RENAME_SWAP)) != 0 {
            let result: CopilotObserverDeploymentStatus.State = errno == EXDEV ? .differentVolume : .failed(.fileSystem)
            return abandon(records: &records, store: store, result: result)
        }
        // The stage name now holds what was at the target a moment ago.
        if Self.matches(inspectCopy(in: store.staging, name: stage), receipt.copy) {
            // Unchanged old copy: retired whole in the private staging folder, else kept.
            settleStage(records.pending, mayBePublished: true, store: store)
            records.receipts[key] = Receipt(status: .installed, copy: staged)
            records.pending = nil
            return store.saveRecords(records) ? .installed : .failed(.records)
        }
        // It changed in the meantime: swap it back untouched.
        if renameatx_np(store.staging.raw, stage, extensions.raw, Self.extensionName, UInt32(RENAME_SWAP)) == 0 {
            // The stage again holds our briefly published copy: retired only
            // if it still matches exactly, otherwise kept.
            settleStage(records.pending, mayBePublished: true, store: store)
            records.pending = nil
            _ = store.saveRecords(records)
            return .modified
        }
        // Could not swap back: our new copy stays published; theirs is kept.
        store.keep(stage)
        records.receipts[key] = Receipt(status: .installed, copy: staged)
        records.pending = nil
        return store.saveRecords(records) ? .installed : .failed(.records)
    }

    private func remove(
        home: Home, extensions: FileDescriptor, key: String, receipt: Receipt, records: inout Records, store: Store
    ) -> CopilotObserverDeploymentStatus.State {
        guard Self.device(of: extensions) == store.stagingDevice else { return .differentVolume }
        let stage = Self.newName(Self.stagePrefix)
        records.pending = Pending(operation: .remove, destination: key, stage: stage, stageIdentity: nil, new: nil, old: receipt.copy)
        guard store.saveRecords(records) else {
            records.pending = nil
            return .failed(.records)
        }
        var result: CopilotObserverDeploymentStatus.State?
        if !stillInPlace(home: home, extensions: extensions) {
            result = .failed(.changedDuringSetup)
        } else if renameatx_np(extensions.raw, Self.extensionName, store.staging.raw, stage, UInt32(RENAME_EXCL)) != 0 {
            result = errno == EXDEV ? .differentVolume : .failed(.fileSystem)
        }
        if let result {
            // Nothing was moved.
            records.pending = nil
            return store.saveRecords(records) ? result : .failed(.records)
        }
        if Self.matches(inspectCopy(in: store.staging, name: stage), receipt.copy) {
            // Out of the CLI's folder: retired whole in the private staging folder, else kept.
            settleStage(records.pending, mayBePublished: true, store: store)
            records.receipts[key]?.status = .removed
            records.pending = nil
            return store.saveRecords(records) ? .removed : .failed(.records)
        }
        // Changed in the meantime: move it back untouched (or keep it).
        let restored = renameatx_np(store.staging.raw, stage, extensions.raw, Self.extensionName, UInt32(RENAME_EXCL)) == 0
        if !restored {
            store.keep(stage)
            records.receipts[key]?.status = .removed
        }
        records.pending = nil
        guard store.saveRecords(records) else { return .failed(.records) }
        return restored ? .modified : .removed
    }

    /// Records the intent, creates the private stage, records its identity,
    /// writes the payload and records the result -- each step saved before
    /// the next, so recovery always knows which folder is ours and whether
    /// it could have been published. nil: failed (`records.pending` is nil
    /// if even the intent could not be saved).
    private func prepareStage(
        _ operation: Pending.Operation, key: String, old: Snapshot?, payload: CopilotObserverPayload,
        records: inout Records, store: Store
    ) -> Snapshot? {
        let name = Self.newName(Self.stagePrefix)
        records.pending = Pending(operation: operation, destination: key, stage: name, stageIdentity: nil, new: nil, old: old)
        guard store.saveRecords(records) else {
            records.pending = nil
            return nil
        }
        guard let identity = store.createStage(name) else { return nil }
        records.pending?.stageIdentity = Self.identityText(identity)
        guard store.saveRecords(records),
              let staged = store.fillStage(name, identity: identity, payload: payload)
        else { return nil }
        records.pending?.new = staged
        return store.saveRecords(records) ? staged : nil
    }

    /// Settles our unpublished stage and clears the intent.
    private func abandon(
        records: inout Records, store: Store, result: CopilotObserverDeploymentStatus.State
    ) -> CopilotObserverDeploymentStatus.State {
        settleStage(records.pending, mayBePublished: false, store: store)
        records.pending = nil
        // If this save fails the next run's recovery finds no published copy
        // and claims nothing.
        _ = store.saveRecords(records)
        return result
    }

    /// Disposes of whatever is at the recorded stage name (used for aborted
    /// attempts and by startup recovery alike). Every move is one atomic,
    /// non-overwriting rename inside the private staging folder through its
    /// descriptor (no path is resolved, nothing leaves the folder); no file
    /// is ever unlinked or moved individually:
    /// - the old managed folder (recorded identity), or our own stage that
    ///   may have been published, is retired as `removed-…` only if
    ///   identity, every byte and the exact recorded modes still match;
    /// - everything else (our own unpublished or changed stage, even an empty
    ///   one; a foreign folder swapped in; an unknown or unrecorded identity)
    ///   is kept whole as `kept-…`. Nothing is ever deleted (no `rmdir`:
    ///   an identity check before a path-based delete could not exclude a
    ///   concurrently substituted folder).
    /// If a rename fails the entry simply stays where it is; every entry in
    /// the staging folder is counted and shown (`Store.leftoverCount`).
    private func settleStage(_ pending: Pending?, mayBePublished: Bool, store: Store) {
        guard let pending else { return }
        let name = pending.stage
        let lookup = inspectCopy(in: store.staging, name: name)
        switch lookup {
        case .absent:
            return
        case .failed, .other:
            store.keep(name)
            return
        case .directory(let identity, _):
            let text = Self.identityText(identity)
            if let old = pending.old, text == old.identity {
                if Self.matches(lookup, old) { store.retire(name) } else { store.keep(name) }
            } else if let own = pending.stageIdentity, text == own,
                      mayBePublished, let new = pending.new, Self.matches(lookup, new) {
                // Our possibly published copy, unchanged.
                store.retire(name)
            } else {
                // Anything else, even empty: kept whole.
                store.keep(name)
            }
        }
    }

    /// Finishes an interrupted transaction. Claims a copy only when its
    /// identity and every byte match what this app staged; staged leftovers
    /// are settled by `settleStage` (nothing unproven is ever deleted).
    /// Returns false (intent kept for a later run) when the destination or
    /// stage cannot be read now.
    private func recover(_ records: inout Records, store: Store) -> Bool {
        guard let pending = records.pending else { return true }
        let target: CopyLookup
        switch openHome(path: pending.destination) {
        case .missing:
            target = .absent
        case .refused(.unreadable):
            return false
        case .refused:
            target = .other
        case .opened(let home):
            switch openExtensions(in: home.fd) {
            case .absent: target = .absent
            case .opened(let extensions): target = inspectCopy(in: extensions, name: Self.extensionName)
            case .refused(.extensionsUnreadable): return false
            case .refused: target = .other
            }
        }
        if case .failed = target { return false }
        if case .failed = inspectCopy(in: store.staging, name: pending.stage) { return false }
        switch pending.operation {
        case .install, .update:
            if let new = pending.new, Self.matches(target, new) {
                records.receipts[pending.destination] = Receipt(status: .installed, copy: new)
            }
        case .remove:
            if case .absent = target, let old = pending.old,
               records.receipts[pending.destination]?.copy == old {
                records.receipts[pending.destination]?.status = .removed
            }
        }
        // After a crash our stage may have been published (and swapped back).
        settleStage(pending, mayBePublished: true, store: store)
        records.pending = nil
        return true
    }

    /// True while the Copilot home path still names the opened folder and
    /// `extensions` in it is still the opened folder.
    private func stillInPlace(home: Home, extensions: FileDescriptor) -> Bool {
        guard case .opened(let again) = openHome(path: home.path),
              let first = Self.identity(of: home.fd), Self.identity(of: again.fd) == first,
              case .success(let entry) = SecureFS.statEntry(in: home.fd, name: Self.extensionsDirectoryName, fixedName: true),
              entry.isDirectory, entry.identity == Self.identity(of: extensions)
        else { return false }
        return true
    }

    // MARK: Copilot folders

    struct Home {
        let fd: FileDescriptor
        /// Canonical absolute path (`F_GETPATH`), the receipt key.
        let path: String
    }

    enum HomeOutcome {
        case opened(Home)
        case missing
        case refused(CopilotObserverFolderProblem)
    }

    /// The chosen folder, else an absolute `COPILOT_HOME` visible to this
    /// process, else the account's `~/.copilot`. An explicit folder that is
    /// unusable is refused; it never falls back to another folder.
    private func resolveHome(chosen: String?) -> (source: CopilotObserverHomeSource, path: String?, outcome: HomeOutcome?) {
        if let chosen {
            return (.chosen, chosen, openHome(path: chosen))
        }
        if let environment = environmentHome, !environment.isEmpty {
            return (.environment, environment, openHome(path: environment))
        }
        guard let accountHome else { return (.standard, nil, nil) }
        let base = accountHome.hasSuffix("/") ? String(accountHome.dropLast()) : accountHome
        let path = base + "/" + Self.copilotDirectoryName
        return (.standard, path, openHome(path: path))
    }

    /// Opens an absolute folder path: ancestors as the system resolves them
    /// (like the account home), the last component without following a
    /// symlink; it must be owned by this user and not writable by others.
    private func openHome(path: String) -> HomeOutcome {
        guard let parts = Self.split(path) else { return .refused(.invalidPath) }
        let parentFD: FileDescriptor
        switch SecureFS.openAnchorDirectory(parts.parent) {
        case .success(let fd): parentFD = fd
        case .failure(.notFound), .failure(.notDirectory): return .missing
        case .failure: return .refused(.unreadable)
        }
        let fd: FileDescriptor
        switch SecureFS.openDirectory(in: parentFD, name: parts.leaf, fixedName: true) {
        case .success(let opened): fd = opened
        case .failure(.notFound): return .missing
        case .failure(.symbolicLink): return .refused(.symbolicLink)
        case .failure(.notDirectory): return .refused(.notDirectory)
        case .failure: return .refused(.unreadable)
        }
        guard let info = Self.info(of: fd) else { return .refused(.unreadable) }
        guard info.st_uid == uid else { return .refused(.notOwned) }
        guard info.st_mode & 0o022 == 0 else { return .refused(.writableByOthers) }
        let fallback = parts.parent == "/" ? "/" + parts.leaf : parts.parent + "/" + parts.leaf
        return .opened(Home(fd: fd, path: Self.canonicalPath(of: fd) ?? fallback))
    }

    enum ExtensionsOutcome {
        case absent
        case opened(FileDescriptor)
        case refused(CopilotObserverFolderProblem)
    }

    private func openExtensions(in home: FileDescriptor) -> ExtensionsOutcome {
        switch SecureFS.openDirectory(in: home, name: Self.extensionsDirectoryName, fixedName: true) {
        case .success(let fd):
            guard let info = Self.info(of: fd) else { return .refused(.extensionsUnreadable) }
            guard info.st_uid == uid else { return .refused(.extensionsNotOwned) }
            guard info.st_mode & 0o022 == 0 else { return .refused(.extensionsWritableByOthers) }
            return .opened(fd)
        case .failure(.notFound): return .absent
        case .failure(.symbolicLink): return .refused(.extensionsSymbolicLink)
        case .failure(.notDirectory): return .refused(.extensionsNotDirectory)
        case .failure: return .refused(.extensionsUnreadable)
        }
    }

    /// Creates only a missing `extensions` folder (`0700`); an existing one
    /// is validated as found, never changed.
    private func createExtensions(in home: FileDescriptor) -> ExtensionsOutcome {
        if mkdirat(home.raw, Self.extensionsDirectoryName, 0o700) != 0, errno != EEXIST {
            return .refused(.extensionsUnreadable)
        }
        return openExtensions(in: home)
    }

    // MARK: Copies

    enum CopyLookup: Equatable {
        case absent
        case failed
        /// Something that is not a real folder (symlink, file, ...).
        case other
        /// A real folder; `contents` is nil unless the folder and every
        /// file in it are owned by this user and not writable by group or
        /// others, and it holds only safe-named, single-link regular files.
        /// A nil `contents` never matches a receipt, so such a copy is never
        /// updated, removed or claimed (and never modified).
        case directory(FileIdentity, contents: Contents?)
    }

    /// What a copy is made of: per-file SHA-256 and the exact permission
    /// bits (`st_mode & 0o7777`) of the folder and of every file.
    struct Contents: Equatable {
        var directoryMode: Int
        var files: [String: String]
        var fileModes: [String: Int]
    }

    func inspectCopy(in parent: FileDescriptor, name: String) -> CopyLookup {
        switch SecureFS.statEntry(in: parent, name: name, fixedName: true) {
        case .failure(.notFound): return .absent
        case .failure: return .failed
        case .success(let info):
            guard info.isDirectory else { return .other }
        }
        let folder: FileDescriptor
        switch SecureFS.openDirectory(in: parent, name: name, fixedName: true) {
        case .success(let fd): folder = fd
        case .failure(.notFound): return .absent
        case .failure(.symbolicLink), .failure(.notDirectory): return .other
        case .failure: return .failed
        }
        guard let info = Self.info(of: folder) else { return .failed }
        let identity = FileStat(info).identity
        guard info.st_uid == uid, info.st_mode & 0o022 == 0 else { return .directory(identity, contents: nil) }
        return .directory(identity, contents: contents(of: folder, mode: Self.permissionBits(info)))
    }

    private func contents(of folder: FileDescriptor, mode: Int) -> Contents? {
        let listing = SecureFS.listNames(in: folder, limit: Self.maxCopyEntries)
        guard !listing.failed, !listing.truncated else { return nil }
        var result = Contents(directoryMode: mode, files: [:], fileModes: [:])
        for name in listing.names {
            guard SecureFS.isSafeEntryName(name),
                  case .success(let opened) = SecureFS.openRegularFile(in: folder, name: name),
                  let info = Self.info(of: opened.0), info.st_uid == uid, info.st_mode & 0o022 == 0,
                  let data = Self.readAll(opened.0, limit: CopilotObserverPayload.maxFileBytes)
            else { return nil }
            result.files[name] = CopilotObserverPayload.sha256Hex(data)
            result.fileModes[name] = Self.permissionBits(info)
        }
        return result
    }

    static func permissionBits(_ info: stat) -> Int { Int(info.st_mode & 0o7777) }

    /// Identity, every byte and the exact recorded permissions. A snapshot
    /// without recorded modes (written by an earlier build) never matches:
    /// such a copy is treated as changed and never modified.
    static func matches(_ lookup: CopyLookup, _ copy: Snapshot) -> Bool {
        guard case .directory(let identity, let found) = lookup, let contents = found,
              let directoryMode = copy.directoryMode, let fileModes = copy.fileModes
        else { return false }
        return identityText(identity) == copy.identity && contents.files == copy.files
            && contents.directoryMode == directoryMode && contents.fileModes == fileModes
    }

    static func sameDirectory(_ lookup: CopyLookup, _ copy: Snapshot) -> Bool {
        guard case .directory(let identity, _) = lookup else { return false }
        return identityText(identity) == copy.identity
    }

    // MARK: Records (Watcher's private data folder only)

    struct Snapshot: Codable, Equatable {
        /// "device:inode" of the copy's folder.
        var identity: String
        var revision: Int
        /// File name -> SHA-256.
        var files: [String: String]
        /// Exact permission bits of the folder and of each file as placed
        /// (nil only in records of an earlier build: never matches).
        var directoryMode: Int?
        var fileModes: [String: Int]?

        var isValid: Bool {
            CopilotObserverDeployer.isIdentityText(identity)
                && (1...CopilotObserverPayload.maxRevision).contains(revision)
                && files.count <= Self.maxFiles
                && files.allSatisfy { SecureFS.isSafeEntryName($0.key) && CopilotObserverPayload.isSHA256Hex($0.value) }
                && (directoryMode.map { (0...0o7777).contains($0) } ?? true)
                && (fileModes.map { modes in
                    Set(modes.keys) == Set(files.keys) && modes.values.allSatisfy { (0...0o7777).contains($0) }
                } ?? true)
        }

        static let maxFiles = 8
    }

    struct Receipt: Codable, Equatable {
        enum Status: String, Codable {
            case installed
            case deletedByUser
            case removed
        }

        var status: Status
        var copy: Snapshot
    }

    struct Pending: Codable, Equatable {
        enum Operation: String, Codable {
            case install
            case update
            case remove
        }

        var operation: Operation
        /// Receipt key (canonical Copilot home path).
        var destination: String
        /// Entry name in the private staging folder.
        var stage: String
        /// "device:inode" of the stage folder this app created (recorded
        /// before anything is written into it); nil until then.
        var stageIdentity: String?
        /// The staged copy; set only once fully written, and always before
        /// it can be published.
        var new: Snapshot?
        /// The managed copy being replaced or removed.
        var old: Snapshot?

        var isValid: Bool {
            CopilotObserverDeployer.isAcceptableKey(destination)
                && CopilotObserverDeployer.isStageName(stage)
                && (stageIdentity.map(CopilotObserverDeployer.isIdentityText) ?? true)
                && (new?.isValid ?? true) && (old?.isValid ?? true)
        }
    }

    struct Records: Codable, Equatable {
        var version = 1
        var automaticSetup = true
        var chosenHome: String?
        var receipts: [String: Receipt] = [:]
        var pending: Pending?

        var isValid: Bool {
            version == 1
                && (chosenHome.map { CopilotObserverDeployer.split($0) != nil } ?? true)
                && receipts.count <= CopilotObserverDeployer.maxReceipts
                && receipts.allSatisfy { CopilotObserverDeployer.isAcceptableKey($0.key) && $0.value.copy.isValid }
                && (pending?.isValid ?? true)
        }
    }

    enum LockResult {
        case locked(FileDescriptor)
        case busy
        case failed
    }

    /// Watcher's private deployment folder:
    /// `<app data>/CopilotObserver/` (`0700`) with `state.json` (`0600`),
    /// `deploy.lock` and `staging/` (`0700`).
    final class Store {
        let directory: FileDescriptor
        let staging: FileDescriptor
        let dataPath: String
        var stagingPath: String { dataPath + "/" + CopilotObserverDeployer.stagingDirectoryName }
        let stagingDevice: Int64
        let uid: uid_t

        private init(directory: FileDescriptor, staging: FileDescriptor, dataPath: String, stagingDevice: Int64, uid: uid_t) {
            self.directory = directory
            self.staging = staging
            self.dataPath = dataPath
            self.stagingDevice = stagingDevice
            self.uid = uid
        }

        static func open(appData: URL?, uid: uid_t) -> Store? {
            guard let appData, appData.path.hasPrefix("/") else { return nil }
            // The app's own data folder (the collector creates it too).
            if mkdir(appData.path, 0o700) != 0, errno != EEXIST { return nil }
            guard case .success(let parent) = SecureFS.openAnchorDirectory(appData.deletingLastPathComponent().path),
                  case .success(let app) = SecureFS.openDirectory(in: parent, name: appData.lastPathComponent, fixedName: true),
                  let appInfo = CopilotObserverDeployer.info(of: app),
                  appInfo.st_uid == uid, appInfo.st_mode & 0o022 == 0,
                  let directory = privateFolder(in: app, name: CopilotObserverDeployer.dataDirectoryName, uid: uid),
                  let staging = privateFolder(in: directory, name: CopilotObserverDeployer.stagingDirectoryName, uid: uid),
                  let stagingDevice = CopilotObserverDeployer.device(of: staging)
            else { return nil }
            let dataPath = appData.appendingPathComponent(CopilotObserverDeployer.dataDirectoryName, isDirectory: true).path
            return Store(directory: directory, staging: staging, dataPath: dataPath, stagingDevice: stagingDevice, uid: uid)
        }

        /// Creates a missing private folder; an existing one must already be
        /// a real folder owned by this user with no group/other access.
        private static func privateFolder(in parent: FileDescriptor, name: String, uid: uid_t) -> FileDescriptor? {
            if mkdirat(parent.raw, name, 0o700) != 0, errno != EEXIST { return nil }
            guard case .success(let fd) = SecureFS.openDirectory(in: parent, name: name, fixedName: true),
                  let info = CopilotObserverDeployer.info(of: fd),
                  info.st_uid == uid, info.st_mode & 0o077 == 0
            else { return nil }
            return fd
        }

        func acquireLock() -> LockResult {
            let raw = openat(directory.raw, CopilotObserverDeployer.lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard raw >= 0 else { return .failed }
            let fd = FileDescriptor(raw)
            guard let info = CopilotObserverDeployer.info(of: fd),
                  info.st_mode & S_IFMT == S_IFREG, info.st_uid == uid
            else { return .failed }
            if flock(raw, LOCK_EX | LOCK_NB) != 0 {
                return errno == EAGAIN ? .busy : .failed
            }
            return .locked(fd)
        }

        /// nil: present but unreadable or invalid (nothing is changed then).
        func loadRecords() -> Records? {
            switch SecureFS.openRegularFile(in: directory, name: CopilotObserverDeployer.recordsName) {
            case .failure(.notFound):
                return Records()
            case .failure:
                return nil
            case .success(let opened):
                guard let info = CopilotObserverDeployer.info(of: opened.0), info.st_uid == uid,
                      let data = CopilotObserverDeployer.readAll(opened.0, limit: CopilotObserverDeployer.maxRecordsBytes),
                      let records = try? JSONDecoder().decode(Records.self, from: data),
                      records.isValid
                else { return nil }
                return records
            }
        }

        /// Written to a private temporary file, `fsync`ed and renamed.
        func saveRecords(_ records: Records) -> Bool {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard records.isValid, let data = try? encoder.encode(records),
                  data.count <= CopilotObserverDeployer.maxRecordsBytes
            else { return false }
            let temporary = CopilotObserverDeployer.recordsTemporaryName
            unlinkat(directory.raw, temporary, 0)
            let raw = openat(directory.raw, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard raw >= 0 else { return false }
            let written: Bool = {
                let fd = FileDescriptor(raw)
                return CopilotObserverDeployer.writeAll(fd.raw, data) && fsync(fd.raw) == 0
            }()
            guard written,
                  renameat(directory.raw, temporary, directory.raw, CopilotObserverDeployer.recordsName) == 0
            else {
                unlinkat(directory.raw, temporary, 0)
                return false
            }
            fsync(directory.raw)
            return true
        }

        /// Creates a new private stage folder; returns its identity.
        func createStage(_ name: String) -> FileIdentity? {
            guard mkdirat(staging.raw, name, 0o700) == 0,
                  case .success(let folder) = SecureFS.openDirectory(in: staging, name: name)
            else { return nil }
            return CopilotObserverDeployer.identity(of: folder)
        }

        /// Writes the payload into the stage folder created as `identity`.
        func fillStage(_ name: String, identity: FileIdentity, payload: CopilotObserverPayload) -> Snapshot? {
            guard case .success(let folder) = SecureFS.openDirectory(in: staging, name: name),
                  CopilotObserverDeployer.identity(of: folder) == identity
            else { return nil }
            var fileModes: [String: Int] = [:]
            for fileName in payload.contents.keys.sorted() {
                guard let data = payload.contents[fileName] else { return nil }
                let raw = openat(folder.raw, fileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard raw >= 0 else { return nil }
                let fd = FileDescriptor(raw)
                guard CopilotObserverDeployer.writeAll(fd.raw, data), fsync(fd.raw) == 0,
                      let info = CopilotObserverDeployer.info(of: fd)
                else { return nil }
                fileModes[fileName] = CopilotObserverDeployer.permissionBits(info)
            }
            guard fsync(folder.raw) == 0, let folderInfo = CopilotObserverDeployer.info(of: folder) else { return nil }
            return Snapshot(
                identity: CopilotObserverDeployer.identityText(identity), revision: payload.revision, files: payload.hashes,
                directoryMode: CopilotObserverDeployer.permissionBits(folderInfo), fileModes: fileModes
            )
        }

        /// Retires a verified, unchanged previous copy as `removed-…`.
        func retire(_ name: String) { relocate(name, prefix: CopilotObserverDeployer.retiredPrefix) }

        /// Keeps an entry whole under a `kept-` name.
        func keep(_ name: String) { relocate(name, prefix: CopilotObserverDeployer.keptPrefix) }

        /// One atomic, non-overwriting rename within the staging folder,
        /// through its descriptor. On failure the entry stays where it is
        /// (still counted by `leftoverCount`). The app never deletes these.
        private func relocate(_ name: String, prefix: String) {
            _ = renameatx_np(staging.raw, name, staging.raw, CopilotObserverDeployer.newName(prefix), UInt32(RENAME_EXCL))
        }

        /// Every entry in the staging folder is a leftover kept for the
        /// user (retired copies, kept copies, unfinished or orphaned stages,
        /// names from earlier builds); all of them are shown and count toward
        /// `maxKept`, with no distinction by name. A listing that fails or is
        /// truncated counts as 64 (at the limit).
        func leftoverCount() -> Int {
            let listing = SecureFS.listNames(in: staging, limit: 64)
            guard !listing.failed, !listing.truncated else { return 64 }
            return listing.names.count
        }
    }

    // MARK: Helpers

    static func split(_ path: String) -> (parent: String, leaf: String)? {
        guard path.hasPrefix("/"), path.utf8.count <= maxPathBytes, !path.utf8.contains(0) else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        guard let leaf = parts.last, !parts.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return ("/" + parts.dropLast().joined(separator: "/"), leaf)
    }

    static func isAcceptableKey(_ path: String) -> Bool { split(path) != nil }

    static func isStageName(_ name: String) -> Bool {
        guard name.hasPrefix(stagePrefix), SecureFS.isSafeEntryName(name) else { return false }
        let suffix = name.dropFirst(stagePrefix.count)
        return suffix.utf8.count == 32 && suffix.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func newName(_ prefix: String) -> String {
        prefix + (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    static func isIdentityText(_ text: String) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 20 && $0.utf8.allSatisfy { (48...57).contains($0) }
        }
    }

    static func identityText(_ identity: FileIdentity) -> String {
        "\(UInt32(truncatingIfNeeded: identity.device)):\(identity.inode)"
    }

    static func info(of fd: FileDescriptor) -> stat? {
        var info = stat()
        guard fstat(fd.raw, &info) == 0 else { return nil }
        return info
    }

    static func identity(of fd: FileDescriptor) -> FileIdentity? {
        info(of: fd).map { FileStat($0).identity }
    }

    static func device(of fd: FileDescriptor) -> Int64? {
        identity(of: fd)?.device
    }

    static func canonicalPath(of fd: FileDescriptor) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let result = buffer.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return -1 }
            return fcntl(fd.raw, F_GETPATH, base)
        }
        guard result != -1 else { return nil }
        let path = String(cString: buffer)
        return split(path) != nil ? path : nil
    }

    /// `~` for the account home in displayed paths.
    private func display(_ path: String) -> String {
        guard let accountHome else { return path }
        let base = accountHome.hasSuffix("/") ? String(accountHome.dropLast()) : accountHome
        if path == base { return "~" }
        if path.hasPrefix(base + "/") { return "~" + path.dropFirst(base.count) }
        return path
    }

    static func readAll(_ fd: FileDescriptor, limit: Int) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd.raw, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
            if data.count > limit { return nil }
        }
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var base = raw.baseAddress else { return true }
            var remaining = raw.count
            while remaining > 0 {
                let count = write(fd, base, remaining)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                remaining -= count
                base = base.advanced(by: count)
            }
            return true
        }
    }
}
