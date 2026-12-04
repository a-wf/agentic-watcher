import CryptoKit
import Darwin
import Foundation

// The bundled Copilot CLI observer: a fixed entry placed once, and the
// app-bundled implementation it loads.
//
// A packaged Agentic Watcher carries (scripts/observer-payload.sh) in
// `Contents/Resources/CopilotObserver/`: the observer implementation
// (`integrations/copilot-extension/agentic-watcher-observer/`), a small fixed
// loader (`integrations/copilot-extension/agentic-watcher-loader/`, bundled
// as `loader.mjs`), the project LICENSE and a manifest (implementation and
// entry revisions, every file's SHA-256, the module order and the SHA-256s of
// released standalone entries). This file does two separate things:
//
// 1. Placement (per Copilot folder): the loader is placed once, with
//    LICENSE, as `<copilot home>/extensions/agentic-watcher-observer/
//    extension.mjs`, where the Copilot CLI looks for user extensions. The
//    loader only changes with its own entry revision, so normal app updates
//    never touch the Copilot folder and leave no copy behind.
// 2. Selection (global): on every pass the app records, in its private data
//    folder (`selection.json`), which bundle the loader may use: this app's
//    own payload folder (canonical path), its implementation revision and
//    the SHA-256 of the manifest bytes it verified (with every file they
//    list), plus the highest revision ever selected. The loader reads the
//    selection in each new Copilot session, re-verifies all bytes against
//    that manifest hash, imports them from memory and otherwise stays
//    passive (see the loader). "Automatic observer updates" off records
//    "paused": new sessions load nothing, running observers stop writing
//    within about 5 seconds (they re-read the selection), and the app falls
//    back to session logs. Nothing hot-reloads: a newly selected bundle is
//    used by new sessions only.
//
// Neither ever runs, loads or contacts the extension, changes Copilot CLI
// settings, experimental mode, folder trust, extension-launch approval or
// enterprise policy, uses the network or escalates privileges. Whether the
// CLI loads the entry (and whether its sandbox lets it read the bundle and
// the selection) stays entirely under the user's and Copilot's control, so
// "installed" is never "connected" (that is `PetObserverStatus`, from the
// feed alone).
//
// Selection rules (`select`):
// - Never a downgrade: a bundle whose revision is below the highest one
//   ever selected (kept in the selection and in the records) is never
//   selected; the newer selection stays (the loader also refuses a selected
//   revision below the recorded high-water mark).
// - Only a payload this app verified completely (exact file set, manifest,
//   every SHA-256) and only from a writable volume: a bundle on a read-only
//   volume (a disk image, an App Translocation path) would disappear, so it
//   is never selected. The same path at the same revision with other bytes
//   (a replaced app) is refused by the loader until an app records it again.
// - Trust is "the app the user opened, pinned to the exact bytes it
//   verified": the selection and its folder are private to this user, the
//   ad-hoc signature is not treated as identifying a publisher, and a
//   process of this same user that can rewrite both the selection and the
//   bundle is outside what this protects against.
//
// Placement safety rules:
// - Only the exact target folder (or, in an adopted folder, only its
//   `extension.mjs`) is ever created, replaced or moved, and only what this
//   app provably placed or what the user explicitly let it replace: a
//   private receipt records the destination, the folder identity
//   (device:inode), every placed file's SHA-256 and exact permission bits.
//   A copy without a matching receipt -- manual, unknown, even
//   byte-identical -- is never touched without explicit consent; a managed
//   copy that changed (files, owner, group/other write permission) is never
//   touched.
// - Adoption (migration of a manual copy, explicit one-time consent): a
//   folder without a matching receipt whose `extension.mjs` is a released
//   standalone observer entry (manifest `adoptable`) is offered. Confirming
//   replaces only that one file with the loader, by one atomic swap with a
//   staged file; the replaced `extension.mjs` is kept whole in the private
//   staging folder (`replaced-…`), and every other entry of the folder (your
//   tests, the old modules, anything else; a missing LICENSE stays missing)
//   is left exactly where and as it is. The confirmation is bound to the
//   folder and that file (identities, bytes, mode) and to the listed
//   entries; anything different under the lock refuses it. From then on
//   only `extension.mjs` is managed (Remove moves only it out), and only as
//   the very file placed: its receipt records that file's durable identity
//   (device:inode and birth time) besides bytes and mode, so a replacement
//   -- even with identical bytes and mode -- counts as changed and is never
//   removed, replaced or claimed. The receipt has no folder mode, so
//   earlier builds, which require one, never treat that folder as theirs.
// - A managed copy the user deleted is not put back automatically; restores
//   and removal are explicit. Nothing downgrades: after a newer entry
//   revision was placed, an older app never restores older bytes.
// - Copilot folders are opened descriptor-relative without following a
//   symlink at the Copilot home, `extensions` or target components; they
//   must be real folders owned by this user and not writable by others.
//   Preexisting folders are never created over, re-permissioned or repaired
//   (only a missing `extensions` folder is created, `0700`).
// - Files are written in a private staging folder inside Watcher's data
//   folder and published with one atomic, non-overwriting rename
//   (`RENAME_EXCL`); entry changes swap atomically (`RENAME_SWAP`), each
//   checked right before (identity, bytes, mode) and after (both names hold
//   the expected identities); a swap is undone only while our own staged
//   item is the one published. Removal moves the copy (or, adopted, the
//   entry file) out first. Nothing is ever deleted, unlinked or moved to the
//   Trash: replaced and removed items stay whole in the private staging
//   folder (`replaced-…`: the one-time switch of an older standalone copy to
//   the fixed entry, an adopted copy's former entry, or an entry-revision
//   change; `removed-…`: Remove; `kept-…`: anything unverified or
//   unfinished), each moved with one non-overwriting rename through the
//   staging folder's descriptor. Every staging entry is counted and shown;
//   new placements and replacements pause while `maxKept` entries wait.
// - Darwin has no identity-conditioned rename: between a check and its
//   rename, another process of this user could substitute an entry (in the
//   Copilot folder or in Watcher's private staging folder). The after-checks
//   detect that and nothing is claimed; whatever moved is kept, never
//   deleted. Two listings are never treated as an atomic proof.
// - One cooperating process at a time (`flock` on a private lock file). An
//   interrupted transaction is finished on the next run from its recorded
//   intent (stage name and identity recorded before anything is published);
//   something is claimed only when its identity and every byte match, an
//   interrupted folder update only if the displaced old copy is found
//   unchanged. Intents for entry swaps use an operation earlier builds
//   cannot decode, so while one is pending they refuse the records and
//   change nothing. Records stay version 1 (earlier builds read them);
//   records of the unreleased version 2 are refused (fail closed).

/// The observer files bundled in a packaged app (verified, in memory).
public struct CopilotObserverPayload: Sendable, Equatable {
    public static let directoryName = "CopilotObserver"
    static let manifestName = "manifest.json"
    static let manifestFormat = "agentic-watcher-observer-payload"
    static let manifestVersion = 2
    static let loaderName = "loader.mjs"
    static let licenseName = "LICENSE"
    /// Exactly these files (plus the manifest) are bundled.
    static let fileNames: Set<String> = ["LICENSE", "extension.mjs", "feed-writer.mjs", "loader.mjs", "observer-core.mjs"]
    /// The implementation modules, in dependency order (the loader imports
    /// them from memory; the last one exports `runObserver`).
    static let moduleNames = ["observer-core.mjs", "feed-writer.mjs", "extension.mjs"]
    /// What placement writes into the Copilot folder: placed name -> bundled name.
    static let placedSources = [CopilotObserverDeployer.entryFileName: loaderName, licenseName: licenseName]
    static let maxFileBytes = 256 * 1_024
    static let maxManifestBytes = 8 * 1_024
    static let maxRevision = 1_000_000
    static let maxAdoptable = 16

    /// Observer implementation revision (the selection never goes lower).
    public let revision: Int
    /// Revision of the fixed entry placed in Copilot folders (always > 1,
    /// the full-copy revision of earlier builds).
    public let entryRevision: Int
    /// SHA-256 of the manifest bytes as verified (recorded in the selection).
    let manifestHash: String
    /// Placed files (`extension.mjs` = the loader, LICENSE): name -> SHA-256.
    let hashes: [String: String]
    /// Placed files: name -> bytes.
    let contents: [String: Data]
    /// SHA-256s of standalone observer entries a manual copy may hold.
    let adoptableEntries: Set<String>
    /// Canonical absolute path of the verified payload folder.
    let location: String?
    /// On a read-only volume (disk image, App Translocation): never selected.
    let readOnlyLocation: Bool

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
        let entryRevision: Int
        let files: [String: String]
        let modules: [String]
        let adoptable: [String]
    }

    /// Reads and verifies the payload folder: exactly the manifest plus the
    /// expected regular files (bounded), each matching its SHA-256.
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
              (2...maxRevision).contains(manifest.entryRevision),
              Set(manifest.files.keys) == fileNames,
              manifest.files.values.allSatisfy(isSHA256Hex),
              manifest.modules == moduleNames,
              (1...maxAdoptable).contains(manifest.adoptable.count),
              manifest.adoptable.allSatisfy(isSHA256Hex)
        else { return .failure(.invalid) }
        var bundled: [String: Data] = [:]
        for name in fileNames {
            guard let data = readRegularFile(in: folder, name: name, limit: maxFileBytes),
                  !data.isEmpty, sha256Hex(data) == manifest.files[name]
            else { return .failure(.invalid) }
            bundled[name] = data
        }
        var hashes: [String: String] = [:]
        var contents: [String: Data] = [:]
        for (placed, source) in placedSources {
            guard let data = bundled[source], let hash = manifest.files[source] else { return .failure(.invalid) }
            hashes[placed] = hash
            contents[placed] = data
        }
        let location = CopilotObserverDeployer.canonicalPath(of: folder)
        var volume = statfs()
        let readOnly = fstatfs(folder.raw, &volume) != 0
            || volume.f_flags & UInt32(MNT_RDONLY) != 0
            || (location?.contains("/AppTranslocation/") ?? true)
        return .success(CopilotObserverPayload(
            revision: manifest.revision, entryRevision: manifest.entryRevision, manifestHash: sha256Hex(manifestData),
            hashes: hashes, contents: contents, adoptableEntries: Set(manifest.adoptable),
            location: location, readOnlyLocation: readOnly
        ))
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
    /// A folder or file changed identity while the entry was being placed.
    case changedDuringSetup
    /// An interrupted earlier change could not be finished yet.
    case interruptedChange
    /// The account home folder is unknown.
    case accountHome
    /// Too many kept items are waiting in Watcher's data folder; new
    /// placements pause until the user reviews them (nothing is deleted).
    case tooManyKept
}

/// Which bundled observer new Copilot sessions load (global, recorded in
/// Watcher's private data folder; see the file comment).
public enum CopilotObserverSelection: Sendable, Equatable {
    /// New sessions load this app's bundled observer.
    case active
    /// Automatic observer updates are off: the placed entry stays passive.
    case paused
    /// A higher revision selected before stays selected (never a
    /// downgrade). `available`: its bundle is still there and verifies.
    case newerSelected(revision: Int, path: String?, available: Bool)
    /// This copy runs from a read-only location (disk image, App
    /// Translocation) and is not selected; the previous selection stays.
    case unsupportedLocation
    /// The selection could not be saved; the previous one, if any, stays.
    case failed
}

/// A one-time offer to switch a manual copy of the observer to the fixed
/// entry (explicit consent). Only its `extension.mjs` -- a released
/// standalone observer entry -- is replaced; every other entry stays exactly
/// as it is. `.adopt` re-checks the folder, that file and the listed
/// entries under the lock and changes nothing if anything differs.
public struct CopilotObserverAdoptionOffer: Sendable, Equatable {
    /// Receipt key (canonical Copilot home path).
    public let homePath: String
    /// The fixed-entry revision that would be placed.
    public let revision: Int
    /// The folder's other entries (sorted): never touched, now or later.
    public let preservedFiles: [String]
    /// Bundled files the folder lacks (`LICENSE`); adoption does not add them.
    public let missingFiles: [String]
    let homeIdentity: String
    let extensionsIdentity: String
    let folderIdentity: String
    let entryIdentity: String
    let entryBirth: Int64
    let entryHash: String
    let entryMode: Int

    /// The target folder (absolute; data, never translated).
    public var targetPath: String {
        homePath + "/" + CopilotObserverDeployer.extensionsDirectoryName + "/" + CopilotObserverDeployer.extensionName
    }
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
        /// The managed, unchanged fixed entry of the bundled revision.
        case installed
        /// A managed, unchanged older entry (or an older standalone copy).
        case updateAvailable
        /// A managed entry of a newer revision is in place (never downgraded).
        case newerInstalled
        /// A copy this app did not place is there; it is never touched (an
        /// `adoptionOffer` may let the user switch it, with consent).
        case userManaged
        /// The managed copy changed after placement or adoption; it is never
        /// touched.
        case modified
        /// The managed copy (or entry) was deleted outside the app.
        case deletedByUser
        /// Removed with the app's Remove action (not put back).
        case removed
        /// Automatic observer updates are off and nothing is installed.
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
    /// "Automatic observer updates": off pauses the observer.
    public var automaticSetup: Bool = true
    public var homeSource: CopilotObserverHomeSource?
    /// The Copilot home as resolved (absolute).
    public var homePath: String?
    /// `homePath` with the account home shown as `~`.
    public var homeDisplay: String?
    /// The Watcher-only folder choice, if any.
    public var chosenHome: String?
    /// This app's fixed-entry revision.
    public var bundledRevision: Int?
    /// The managed copy's (entry) revision, when one is in place.
    public var installedRevision: Int?
    /// For `.downgradeBlocked`: the newer revision recorded for this folder.
    public var recordedRevision: Int?
    /// The managed copy is an adopted folder (only its entry is managed).
    public var adopted: Bool = false
    /// This app's observer implementation revision.
    public var observerRevision: Int?
    /// This app's verified payload folder (what it selects).
    public var payloadPath: String?
    /// Which observer new sessions load (nil: not evaluated).
    public var selection: CopilotObserverSelection?
    /// Every entry kept whole in Watcher's private staging folder. Never
    /// deleted by the app.
    public var keptCopies: Int = 0
    /// Watcher's private deployment data folder (records, kept items).
    public var dataFolder: String?
    /// For `.userManaged`/`.modified`: a manual copy of the observer that
    /// may be switched to the fixed entry after explicit confirmation.
    public var adoptionOffer: CopilotObserverAdoptionOffer?
    /// What this run changed (or refused), for a one-line notice.
    public var notice: Notice?

    public enum Notice: Sendable, Equatable {
        /// The managed copy was replaced by the bundled entry (this run).
        case updated(from: Int)
        /// A manual copy's entry was switched to the fixed entry (this run).
        case adopted
        /// Adoption was refused: the copy (or its folder) no longer matched
        /// what was confirmed, so nothing was changed.
        case adoptionOutdated
    }

    public init(state: State) { self.state = state }

    public static let checking = CopilotObserverDeploymentStatus(state: .checking)

    public var canAdopt: Bool { adoptionOffer != nil }

    /// The managed copy is an older standalone copy (placed by an earlier
    /// build): it observes on its own, so pausing does not apply to it.
    public var installedIsStandalone: Bool {
        !adopted && (installedRevision.map { $0 < CopilotObserverDeployer.firstEntryRevision } ?? false)
    }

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

    /// Removal of a proven, unchanged managed copy only (the removal itself
    /// re-verifies it). An update paused by the kept limit still has that
    /// copy (`installedRevision` is set only for a verified managed copy).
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

/// Places, updates and removes the fixed entry and records the selection
/// (see the file comment). Not thread-safe by itself: callers run one action
/// at a time off the main thread; separate processes are serialized by the
/// lock file.
public final class CopilotObserverDeployer: @unchecked Sendable {
    public static let extensionName = "agentic-watcher-observer"
    /// The CLI's entry file name (the first one it looks for).
    static let entryFileName = "extension.mjs"
    /// An `extension.json` beside the entry would make the CLI start it
    /// only on request (never for a pure observer); such folders are not
    /// offered for adoption.
    static let activationManifestName = "extension.json"
    /// The first entry revision that is the fixed loader; managed copies of
    /// lower revisions are standalone full copies of earlier builds.
    static let firstEntryRevision = 3
    static let extensionsDirectoryName = "extensions"
    static let copilotDirectoryName = ".copilot"
    static let dataDirectoryName = "CopilotObserver"
    static let stagingDirectoryName = "staging"
    static let recordsName = "state.json"
    static let recordsTemporaryName = "state.json.tmp"
    static let selectionName = "selection.json"
    static let selectionTemporaryName = "selection.json.tmp"
    static let selectionFormat = "agentic-watcher-observer-selection"
    static let lockName = "deploy.lock"
    static let stagePrefix = "stage-"
    static let keptPrefix = "kept-"
    /// Verified, unchanged copies (or entries) moved out by Remove.
    static let retiredPrefix = "removed-"
    /// Verified items replaced by an entry change or an adoption.
    static let replacedPrefix = "replaced-"
    static let maxRecordsBytes = 256 * 1_024
    static let maxSelectionBytes = 4 * 1_024
    static let maxReceipts = 16
    static let maxPathBytes = 1_024
    static let maxCopyEntries = 16
    /// Entries listed for an adoption offer (more: no offer).
    static let maxListedEntries = 64
    /// New placements and replacements pause (`.failed(.tooManyKept)`) while
    /// this many entries of any kind wait in the staging folder, so leftovers
    /// stay bounded; nothing is deleted, and Remove stays available.
    static let maxKept = 16
    /// `maxKept`, for the UI's explanation of the pause.
    public static var keptLimit: Int { maxKept }

    public enum Action: Sendable, Equatable {
        /// Launch / "Try Again": places the entry only into a fresh
        /// destination and replaces an unchanged managed older entry, both
        /// only while automatic observer updates are on.
        case automatic
        /// Explicit install or restore into an empty destination.
        case install
        /// Explicit replacement of an unchanged managed older entry.
        case update
        /// Explicit removal of an unchanged managed copy (adopted: its entry).
        case remove
        /// Watcher-only "automatic observer updates" (off pauses the
        /// observer; removes nothing).
        case setAutomaticSetup(Bool)
        /// Watcher-only Copilot folder choice (nil: default resolution).
        case chooseHome(String?)
        /// Explicit, confirmed switch of exactly the offered manual copy.
        case adopt(CopilotObserverAdoptionOffer)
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
    /// `~/Library/Application Support/CopilotAgentsMonitoring` (the loader
    /// derives the same path from the account database), the account home
    /// comes from the user database and `COPILOT_HOME` only from this
    /// process's environment (shell startup files are never read).
    public static func forThisApp(payloadDirectory: URL?) -> CopilotObserverDeployer {
        var account: String?
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            account = String(cString: directory)
        }
        let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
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
            // Unpackaged builds never touch any folder or the selection.
            status.state = .notBundled
            return status
        case .failure(.invalid):
            status.state = .payloadInvalid
            return status
        }
        status.bundledRevision = payload.entryRevision
        status.observerRevision = payload.revision
        status.payloadPath = payload.location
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
        guard var records = store.loadRecords() else {
            // Pausing is always safe: honored even when the records cannot
            // be read (nothing else changes).
            if action == .setAutomaticSetup(false) { status.selection = pauseSelection(store: store) }
            return .failed(.records)
        }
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
        if records != loaded, !store.saveRecords(records) {
            if action == .setAutomaticSetup(false) { status.selection = pauseSelection(store: store) }
            return .failed(.records)
        }
        status.automaticSetup = records.automaticSetup
        status.chosenHome = records.chosenHome
        // The selection is global (not per Copilot folder) and recorded
        // before anything else, so pausing never waits for placement.
        status.selection = select(payload: payload, records: &records, store: store)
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
        var adopting: CopilotObserverAdoptionOffer?
        if case .adopt(let offer) = action { adopting = offer }
        switch copy {
        case .failed:
            return .failed(.fileSystem)
        case .other:
            if adopting != nil { status.notice = .adoptionOutdated }
            return receipt?.status == .installed ? .modified : .userManaged
        case .directory:
            guard let extensions else { return .failed(.fileSystem) }
            if let receipt, receipt.copy.isAdopted, Self.sameDirectory(copy, receipt.copy),
               let result = evaluateAdopted(
                   action, payload: payload, home: home, extensions: extensions, key: key, receipt: receipt,
                   records: &records, store: store, status: &status
               ) {
                return result
            }
            if let receipt, receipt.status == .installed, !receipt.copy.isAdopted, Self.matches(copy, receipt.copy) {
                return evaluateManaged(
                    action, payload: payload, home: home, extensions: extensions, key: key, receipt: receipt,
                    records: &records, store: store, status: &status
                )
            }
            let unmanaged: CopilotObserverDeploymentStatus.State = receipt?.status == .installed ? .modified : .userManaged
            // Read-only: offered (never applied) unless `.adopt` confirms
            // exactly this offer.
            let offer = adoptionOffer(payload: payload, home: home, extensions: extensions, key: key, receipt: receipt, records: records)
            guard let adopting else {
                status.adoptionOffer = offer
                return unmanaged
            }
            guard let offer, offer == adopting else {
                status.adoptionOffer = offer
                status.notice = .adoptionOutdated
                return unmanaged
            }
            let result = replaceEntry(
                .adopt,
                old: OldEntry(hash: offer.entryHash, mode: offer.entryMode, identity: offer.entryIdentity, birth: offer.entryBirth),
                folderIdentity: offer.folderIdentity, home: home, extensions: extensions, key: key,
                payload: payload, records: &records, store: store
            )
            switch result {
            case .installed:
                status.installedRevision = payload.entryRevision
                status.adopted = true
                status.notice = .adopted
            case .failed(.changedDuringSetup), .userManaged:
                status.notice = .adoptionOutdated
            default:
                break
            }
            return result
        case .absent:
            if adopting != nil { status.notice = .adoptionOutdated }
            // Adoption, Update and Remove never install or restore anything.
            let reportOnly = action == .update || action == .remove || adopting != nil
            if let receipt, receipt.copy.revision > payload.entryRevision {
                // A newer revision was placed here and is gone (deleted or
                // removed): this older app never puts back older bytes,
                // automatically or with Install. The newer receipt is kept.
                status.recordedRevision = receipt.copy.revision
                if receipt.status == .installed, !reportOnly {
                    records.receipts[key]?.status = .deletedByUser
                    guard store.saveRecords(records) else { return .failed(.records) }
                }
                return .downgradeBlocked
            }
            if reportOnly {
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
            if result == .installed { status.installedRevision = payload.entryRevision }
            return result
        }
    }

    /// A managed copy this app placed whole (the fixed entry, or an older
    /// standalone copy of an earlier build), unchanged.
    private func evaluateManaged(
        _ action: Action, payload: CopilotObserverPayload, home: Home, extensions: FileDescriptor, key: String,
        receipt: Receipt, records: inout Records, store: Store, status: inout CopilotObserverDeploymentStatus
    ) -> CopilotObserverDeploymentStatus.State {
        status.installedRevision = receipt.copy.revision
        if case .adopt = action { status.notice = .adoptionOutdated }
        if action == .remove {
            let result = remove(home: home, extensions: extensions, key: key, receipt: receipt, records: &records, store: store)
            // Removed, or put back changed: no managed revision is in place.
            if result == .removed || result == .modified { status.installedRevision = nil }
            return result
        }
        if receipt.copy.revision < payload.entryRevision {
            // Launch/Try Again replaces it only while automatic observer
            // updates are on; otherwise only the explicit Update does. For
            // the fixed entry this happens only when its own revision
            // changes, never for an ordinary app update.
            let automatic = action == .automatic && records.automaticSetup
            guard action == .update || automatic else { return .updateAvailable }
            let result = update(
                payload: payload, home: home, extensions: extensions, key: key, receipt: receipt,
                records: &records, store: store
            )
            if result == .installed {
                status.installedRevision = payload.entryRevision
                status.notice = .updated(from: receipt.copy.revision)
            }
            if result == .modified { status.installedRevision = nil }
            return result
        }
        return receipt.copy.revision > payload.entryRevision ? .newerInstalled : .installed
    }

    /// An adopted folder (the user's), of which only `extension.mjs` is
    /// managed. nil: not a managed adopted entry any more (the caller
    /// handles the folder as unmanaged and may offer it again).
    private func evaluateAdopted(
        _ action: Action, payload: CopilotObserverPayload, home: Home, extensions: FileDescriptor, key: String,
        receipt: Receipt, records: inout Records, store: Store, status: inout CopilotObserverDeploymentStatus
    ) -> CopilotObserverDeploymentStatus.State? {
        guard case .success(let folder) = SecureFS.openDirectory(in: extensions, name: Self.extensionName, fixedName: true),
              Self.identity(of: folder).map(Self.identityText) == receipt.copy.identity,
              let info = Self.info(of: folder), info.st_uid == uid, info.st_mode & 0o022 == 0
        else { return nil }
        switch entryFile(in: folder) {
        case .failed:
            return .failed(.fileSystem)
        case .other:
            return nil
        case .absent:
            // The managed entry is gone; the folder stays the user's.
            let reportOnly = action == .update || action == .remove
            if case .adopt = action { status.notice = .adoptionOutdated }
            if receipt.copy.revision > payload.entryRevision {
                status.recordedRevision = receipt.copy.revision
                if receipt.status == .installed, !reportOnly {
                    records.receipts[key]?.status = .deletedByUser
                    guard store.saveRecords(records) else { return .failed(.records) }
                }
                return .downgradeBlocked
            }
            if action == .install {
                // Explicit restore of the entry only (never over anything).
                let result = replaceEntry(
                    .install, old: nil, folderIdentity: receipt.copy.identity, home: home, extensions: extensions,
                    key: key, payload: payload, records: &records, store: store
                )
                if result == .installed {
                    status.installedRevision = payload.entryRevision
                    status.adopted = true
                }
                return result
            }
            switch receipt.status {
            case .installed:
                if reportOnly { return .deletedByUser }
                // Deleted outside the app: remembered, never put back automatically.
                records.receipts[key]?.status = .deletedByUser
                return store.saveRecords(records) ? .deletedByUser : .failed(.records)
            case .deletedByUser: return .deletedByUser
            case .removed: return .removed
            }
        case .file(let found):
            // Ownership is the very file this app placed (durable identity:
            // device:inode and birth time), not its content: a replacement,
            // even with the same bytes and mode, is the user's and is never
            // removed, replaced or claimed (reported as changed). A receipt
            // without a recorded entry identity never matches.
            guard receipt.status == .installed,
                  let entryIdentity = receipt.copy.entryIdentity, let entryBirth = receipt.copy.entryBirth,
                  found.identity == entryIdentity, found.birth == entryBirth,
                  found.hash == receipt.copy.files[Self.entryFileName],
                  found.mode == receipt.copy.fileModes?[Self.entryFileName]
            else { return nil }
            status.installedRevision = receipt.copy.revision
            status.adopted = true
            if case .adopt = action { status.notice = .adoptionOutdated }
            if action == .remove {
                let result = removeEntry(found, folder: folder, home: home, extensions: extensions, key: key, records: &records, store: store)
                if result == .removed { status.installedRevision = nil }
                return result
            }
            if receipt.copy.revision < payload.entryRevision {
                let automatic = action == .automatic && records.automaticSetup
                guard action == .update || automatic else { return .updateAvailable }
                let result = replaceEntry(
                    .update, old: OldEntry(hash: found.hash, mode: found.mode, identity: found.identity, birth: found.birth),
                    folderIdentity: receipt.copy.identity, home: home, extensions: extensions, key: key,
                    payload: payload, records: &records, store: store
                )
                if result == .installed {
                    status.installedRevision = payload.entryRevision
                    status.notice = .updated(from: receipt.copy.revision)
                }
                return result
            }
            return receipt.copy.revision > payload.entryRevision ? .newerInstalled : .installed
        }
    }

    // MARK: Selection

    /// Records which bundle new sessions load (see the file comment):
    /// paused while automatic observer updates are off, otherwise this
    /// app's verified payload unless a higher revision was selected before
    /// (kept) or this copy runs from a read-only location (previous kept).
    private func select(
        payload: CopilotObserverPayload, records: inout Records, store: Store
    ) -> CopilotObserverSelection {
        let existing: Selection?
        switch store.loadSelection() {
        case .absent, .invalid:
            // An unreadable selection is rewritten below; the records keep
            // the high-water mark too.
            existing = nil
        case .loaded(let selection):
            existing = selection
        }
        let highest = max(existing?.highest ?? 0, records.highestRevision ?? 0)
        var next: Selection
        let result: CopilotObserverSelection
        if !records.automaticSetup {
            next = existing ?? Selection(state: .paused)
            next.state = .paused
            next.highest = highest
            result = .paused
        } else if payload.revision < highest {
            next = existing ?? Selection(state: .active)
            next.state = .active
            next.highest = highest
            var available = false
            if let path = next.payload,
               case .success(let other) = CopilotObserverPayload.load(directory: URL(fileURLWithPath: path, isDirectory: true)) {
                // As the loader sees it: the same canonical (link-free)
                // path, manifest and revision.
                available = other.location == path && other.manifestHash == next.manifest && other.revision == next.revision
            }
            result = .newerSelected(revision: highest, path: next.payload, available: available)
        } else if let location = payload.location, !payload.readOnlyLocation {
            next = Selection(
                state: .active, payload: location, revision: payload.revision, manifest: payload.manifestHash,
                highest: max(highest, payload.revision)
            )
            result = .active
        } else {
            next = existing ?? Selection(state: .active)
            next.state = .active
            next.highest = highest
            result = .unsupportedLocation
        }
        // Never leaves a selected revision below the high-water mark (the
        // loader would refuse it anyway): such a selection selects nothing.
        if let selected = next.revision, selected < next.highest {
            next.payload = nil
            next.revision = nil
            next.manifest = nil
            if result == .active { return .failed }
        }
        guard next.isValid else { return .failed }
        if next != existing {
            guard store.saveSelection(next) else { return .failed }
        }
        if records.highestRevision != next.highest, next.highest > 0 {
            records.highestRevision = next.highest
            // The selection already holds it; a failed save is retried on the next pass.
            _ = store.saveRecords(records)
        }
        return result
    }

    /// Records "paused" without anything else (keeps the rest as found).
    private func pauseSelection(store: Store) -> CopilotObserverSelection {
        var next: Selection
        if case .loaded(let existing) = store.loadSelection() {
            next = existing
        } else {
            next = Selection(state: .paused)
        }
        next.state = .paused
        return store.saveSelection(next) ? .paused : .failed
    }

    // MARK: Folder transactions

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

    /// Replaces an unchanged managed copy placed whole (the fixed entry of
    /// an older entry revision, or an earlier build's standalone copy) by
    /// one atomic swap. The displaced old copy is retired whole as
    /// `replaced-…` (a one-time event per entry revision, never per app
    /// update).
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
            let code = errno
            let result: CopilotObserverDeploymentStatus.State = code == EXDEV ? .differentVolume : .failed(.fileSystem)
            return abandon(records: &records, store: store, result: result)
        }
        // Both sides are checked: the stage name must now hold the old copy
        // and the target (named path chain re-checked, not only the held
        // descriptors) exactly the staged copy.
        let displacedUnchanged = Self.matches(inspectCopy(in: store.staging, name: stage), receipt.copy)
        let publishedExact = stillInPlace(home: home, extensions: extensions)
            && Self.matches(inspectCopy(in: extensions, name: Self.extensionName), staged)
        if displacedUnchanged && publishedExact {
            settleStage(records.pending, mayBePublished: true, store: store)
            records.receipts[key] = Receipt(status: .installed, copy: staged)
            records.pending = nil
            return store.saveRecords(records) ? .installed : .failed(.records)
        }
        guard let pending = records.pending else { return .failed(.records) }
        // Something changed in the meantime: swap back, but only while our
        // own staged copy is what the target holds (never moves anything
        // else out of the Copilot folder). A same-user process renaming
        // entries inside Watcher's private staging folder at this instant
        // could still substitute what goes back (not claimed either way).
        if case .success(let published) = SecureFS.statEntry(in: extensions, name: Self.extensionName, fixedName: true),
           Self.identityText(published.identity) == staged.identity,
           renameatx_np(store.staging.raw, stage, extensions.raw, Self.extensionName, UInt32(RENAME_SWAP)) == 0 {
            settleStage(pending, mayBePublished: true, store: store)
            records.pending = nil
            _ = store.saveRecords(records)
            // The old copy is back at the target as it was found.
            return displacedUnchanged ? .failed(.changedDuringSetup) : .modified
        }
        // Could not swap back: whatever was displaced is kept; nothing is
        // claimed, so the target (which no longer matches the receipt) is
        // never touched.
        settleStage(pending, mayBePublished: false, store: store)
        records.pending = nil
        guard store.saveRecords(records) else { return .failed(.records) }
        return .modified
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
            // Out of the CLI's folder: retired whole in the private staging folder.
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
    /// writes the placed files and records the result -- each step saved
    /// before the next, so recovery always knows which folder is ours and
    /// whether it could have been published. nil: failed
    /// (`records.pending` is nil if even the intent could not be saved).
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
        guard let pending = records.pending else { return result }
        settleStage(pending, mayBePublished: false, store: store)
        records.pending = nil
        // If this save fails the next run's recovery finds no published copy
        // and claims nothing.
        _ = store.saveRecords(records)
        return result
    }

    /// Disposes of whatever is at the recorded stage name (aborted attempts
    /// and startup recovery alike). Every move is one atomic,
    /// non-overwriting rename inside the private staging folder through its
    /// descriptor; nothing is ever unlinked:
    /// - the old managed folder (recorded identity), or our own stage that
    ///   may have been published, is retired (`removed-…` for Remove,
    ///   `replaced-…` otherwise) only if identity, every byte and the exact
    ///   recorded modes still match;
    /// - everything else (our own unpublished or changed stage, even an
    ///   empty one; a foreign folder swapped in; an unknown identity) is
    ///   kept whole as `kept-…`.
    /// If a rename fails the entry simply stays where it is; every entry in
    /// the staging folder is counted and shown (`Store.leftoverCount`).
    @discardableResult
    private func settleStage(_ pending: Pending?, mayBePublished: Bool, store: Store) -> String? {
        guard let pending else { return nil }
        let name = pending.stage
        let retired = pending.operation == .remove ? Self.retiredPrefix : Self.replacedPrefix
        let lookup = inspectCopy(in: store.staging, name: name)
        switch lookup {
        case .absent:
            return nil
        case .failed, .other:
            return store.keep(name)
        case .directory(let identity, _):
            let text = Self.identityText(identity)
            if let old = pending.old, text == old.identity {
                return Self.matches(lookup, old) ? store.relocate(name, prefix: retired) : store.keep(name)
            }
            if let own = pending.stageIdentity, text == own, mayBePublished, let new = pending.new, Self.matches(lookup, new) {
                // Our possibly published copy, unchanged.
                return store.relocate(name, prefix: retired)
            }
            return store.keep(name)
        }
    }

    // MARK: Entry transactions (adopted folders)

    struct OldEntry {
        var hash: String
        var mode: Int
        /// The exact file confirmed (adoption) or recorded (update): its
        /// "device:inode" and birth time. nil: whatever matches now.
        var identity: String?
        var birth: Int64?
    }

    /// Places the loader as `extension.mjs` in the existing folder
    /// `folderIdentity` (an adopted folder), touching nothing else in it.
    /// With `old`: one atomic swap with a staged file, only if the entry is
    /// still exactly `old`; the displaced entry ends up in the staging
    /// folder, retired as `replaced-…` once both names are verified.
    /// Without `old`: one atomic, non-overwriting publish into a missing
    /// entry. On success the folder is recorded as adopted (only its entry
    /// is managed).
    private func replaceEntry(
        _ kind: EntryChange.Kind, old: OldEntry?, folderIdentity: String, home: Home, extensions: FileDescriptor,
        key: String, payload: CopilotObserverPayload, records: inout Records, store: Store
    ) -> CopilotObserverDeploymentStatus.State {
        guard Self.device(of: extensions) == store.stagingDevice else { return .differentVolume }
        guard records.receipts[key] != nil || records.receipts.count < Self.maxReceipts else { return .failed(.records) }
        guard store.leftoverCount() < Self.maxKept else { return .failed(.tooManyKept) }
        guard let data = payload.contents[Self.entryFileName], let hash = payload.hashes[Self.entryFileName] else {
            return .failed(.fileSystem)
        }
        // Intent first: a crash from here on is finished from the records.
        let stage = Self.newName(Self.stagePrefix)
        records.pending = Pending(
            operation: .replaceEntry, destination: key, stage: stage, stageIdentity: nil, new: nil, old: nil,
            entry: EntryChange(kind: kind, folder: folderIdentity, revision: payload.entryRevision, newHash: hash, oldHash: old?.hash)
        )
        guard store.saveRecords(records) else {
            records.pending = nil
            return .failed(.records)
        }
        guard let staged = store.createStageFile(stage, data: data) else {
            return abandonEntry(records: &records, store: store, result: .failed(.fileSystem))
        }
        let stagedText = Self.identityText(staged.identity)
        records.pending?.stageIdentity = stagedText
        records.pending?.entry?.newMode = staged.mode
        records.pending?.entry?.newBirth = staged.birth
        guard store.saveRecords(records) else { return abandonEntry(records: &records, store: store, result: .failed(.records)) }
        // Right before the change: the same folders, and (with `old`) the
        // very entry checked.
        guard stillInPlace(home: home, extensions: extensions),
              case .success(let folder) = SecureFS.openDirectory(in: extensions, name: Self.extensionName, fixedName: true),
              Self.identity(of: folder).map(Self.identityText) == folderIdentity,
              let info = Self.info(of: folder), info.st_uid == uid, info.st_mode & 0o022 == 0
        else { return abandonEntry(records: &records, store: store, result: .failed(.changedDuringSetup)) }
        guard let old else {
            if renameatx_np(store.staging.raw, stage, folder.raw, Self.entryFileName, UInt32(RENAME_EXCL)) != 0 {
                let code = errno
                let result: CopilotObserverDeploymentStatus.State =
                    code == EEXIST ? .userManaged : (code == EXDEV ? .differentVolume : .failed(.fileSystem))
                return abandonEntry(records: &records, store: store, result: result)
            }
            records.pending = nil
            guard entryIdentity(in: folder, name: Self.entryFileName) == stagedText else {
                // Replaced right after publication: never claimed.
                _ = store.saveRecords(records)
                return .userManaged
            }
            records.receipts[key] = Receipt(
                status: .installed,
                copy: Snapshot.adoptedEntry(
                    folder: folderIdentity, revision: payload.entryRevision, hash: hash, mode: staged.mode,
                    entry: stagedText, birth: staged.birth
                )
            )
            return store.saveRecords(records) ? .installed : .failed(.records)
        }
        guard case .file(let found) = entryFile(in: folder), found.hash == old.hash, found.mode == old.mode,
              old.identity.map({ $0 == found.identity }) ?? true, old.birth.map({ $0 == found.birth }) ?? true
        else { return abandonEntry(records: &records, store: store, result: .failed(.changedDuringSetup)) }
        records.pending?.entry?.oldIdentity = found.identity
        guard store.saveRecords(records) else { return abandonEntry(records: &records, store: store, result: .failed(.records)) }
        if renameatx_np(store.staging.raw, stage, folder.raw, Self.entryFileName, UInt32(RENAME_SWAP)) != 0 {
            let code = errno
            return abandonEntry(records: &records, store: store, result: code == EXDEV ? .differentVolume : .failed(.fileSystem))
        }
        let published = entryIdentity(in: folder, name: Self.entryFileName)
        let displaced = entryIdentity(in: store.staging, name: stage)
        if published == stagedText, displaced == found.identity {
            records.receipts[key] = Receipt(
                status: .installed,
                copy: Snapshot.adoptedEntry(
                    folder: folderIdentity, revision: payload.entryRevision, hash: hash, mode: staged.mode,
                    entry: stagedText, birth: staged.birth
                )
            )
            // The replaced entry, verified: kept whole, never deleted.
            store.relocate(stage, prefix: Self.replacedPrefix)
            records.pending = nil
            return store.saveRecords(records) ? .installed : .failed(.records)
        }
        // Something changed at the instant of the swap: undone only while our
        // own staged file is the one published (nothing else is ever moved
        // back); then whatever is at the stage name is kept whole.
        if published == stagedText {
            _ = renameatx_np(store.staging.raw, stage, folder.raw, Self.entryFileName, UInt32(RENAME_SWAP))
        }
        return abandonEntry(records: &records, store: store, result: .failed(.changedDuringSetup))
    }

    /// Keeps whatever is at the recorded stage name whole and clears the
    /// intent (an entry change that did not happen or was undone).
    private func abandonEntry(
        records: inout Records, store: Store, result: CopilotObserverDeploymentStatus.State
    ) -> CopilotObserverDeploymentStatus.State {
        guard let pending = records.pending else { return result }
        if case .failure(.notFound) = SecureFS.statEntry(in: store.staging, name: pending.stage) {
            // Nothing there.
        } else {
            store.keep(pending.stage)
        }
        records.pending = nil
        _ = store.saveRecords(records)
        return result
    }

    /// Remove for an adopted folder: moves only the managed entry out (one
    /// non-overwriting rename into the staging folder, retired as
    /// `removed-…`); the folder and everything else in it stay. A crash
    /// right after the move leaves the entry missing, which the next run
    /// reports as deleted (never put back automatically).
    private func removeEntry(
        _ found: EntryFile, folder: FileDescriptor, home: Home, extensions: FileDescriptor, key: String,
        records: inout Records, store: Store
    ) -> CopilotObserverDeploymentStatus.State {
        guard Self.device(of: extensions) == store.stagingDevice else { return .differentVolume }
        guard stillInPlace(home: home, extensions: extensions) else { return .failed(.changedDuringSetup) }
        let target = Self.newName(Self.retiredPrefix)
        guard renameatx_np(folder.raw, Self.entryFileName, store.staging.raw, target, UInt32(RENAME_EXCL)) == 0 else {
            return errno == EXDEV ? .differentVolume : .failed(.fileSystem)
        }
        if entryIdentity(in: store.staging, name: target) == found.identity {
            records.receipts[key]?.status = .removed
            return store.saveRecords(records) ? .removed : .failed(.records)
        }
        // Replaced between the check and the move: put back what was moved
        // (never over anything), otherwise keep it whole.
        if renameatx_np(store.staging.raw, target, folder.raw, Self.entryFileName, UInt32(RENAME_EXCL)) != 0 {
            store.keep(target)
        }
        return .failed(.changedDuringSetup)
    }

    // MARK: Recovery

    /// Finishes an interrupted transaction. Claims a copy (or entry) only
    /// when its identity and every byte match what this app staged; staged
    /// leftovers are retired or kept, never deleted. Returns false (intent
    /// kept for a later run) when the destination or stage cannot be read
    /// now.
    private func recover(_ records: inout Records, store: Store) -> Bool {
        guard let pending = records.pending else { return true }
        let target: CopyLookup
        var targetExtensions: FileDescriptor?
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
            case .opened(let extensions):
                targetExtensions = extensions
                target = inspectCopy(in: extensions, name: Self.extensionName)
            case .refused(.extensionsUnreadable): return false
            case .refused: target = .other
            }
        }
        if case .failed = target { return false }
        if case .failed = inspectCopy(in: store.staging, name: pending.stage) { return false }
        switch pending.operation {
        case .replaceEntry:
            recoverEntry(pending, extensions: targetExtensions, records: &records, store: store)
        case .install:
            // Published with a non-overwriting rename: nothing displaced.
            if let new = pending.new, Self.matches(target, new) {
                records.receipts[pending.destination] = Receipt(status: .installed, copy: new)
            }
            settleStage(pending, mayBePublished: true, store: store)
        case .update:
            // Published by a swap: claimed only if the stage name now holds
            // the old folder (recorded identity) exactly as recorded. A
            // changed old folder is swapped back (the user's own folder,
            // proven by identity, while our copy is what the target holds);
            // a foreign folder, or nothing, at the stage name proves nothing,
            // so nothing is claimed or moved (the target then never matches
            // the receipt and is never touched) and that entry is kept.
            if let new = pending.new, Self.matches(target, new) {
                let stageLookup = inspectCopy(in: store.staging, name: pending.stage)
                let displacedIsOld = pending.old.map { Self.sameDirectory(stageLookup, $0) } ?? false
                if displacedIsOld, let old = pending.old, Self.matches(stageLookup, old) {
                    records.receipts[pending.destination] = Receipt(status: .installed, copy: new)
                } else if displacedIsOld, let extensions = targetExtensions,
                          case .success(let published) = SecureFS.statEntry(in: extensions, name: Self.extensionName, fixedName: true),
                          Self.identityText(published.identity) == new.identity {
                    _ = renameatx_np(store.staging.raw, pending.stage, extensions.raw, Self.extensionName, UInt32(RENAME_SWAP))
                }
            }
            settleStage(pending, mayBePublished: true, store: store)
        case .remove:
            if case .absent = target, let old = pending.old,
               records.receipts[pending.destination]?.copy == old {
                records.receipts[pending.destination]?.status = .removed
            }
            settleStage(pending, mayBePublished: true, store: store)
        }
        records.pending = nil
        return true
    }

    /// Finishes an interrupted entry change: claimed only if the folder
    /// (recorded identity) holds our staged file (recorded identity) as its
    /// entry; the displaced entry is retired only if it is the very one
    /// checked before the swap, anything else at the stage name is kept.
    private func recoverEntry(_ pending: Pending, extensions: FileDescriptor?, records: inout Records, store: Store) {
        guard let entry = pending.entry else { return }
        var published: String?
        if let extensions,
           case .success(let folder) = SecureFS.openDirectory(in: extensions, name: Self.extensionName, fixedName: true),
           Self.identity(of: folder).map(Self.identityText) == entry.folder {
            published = entryIdentity(in: folder, name: Self.entryFileName)
        }
        let atStage = entryIdentity(in: store.staging, name: pending.stage)
        var stageIsOld = false
        if let own = pending.stageIdentity, published == own, let mode = entry.newMode, let birth = entry.newBirth {
            records.receipts[pending.destination] = Receipt(
                status: .installed,
                copy: Snapshot.adoptedEntry(
                    folder: entry.folder, revision: entry.revision, hash: entry.newHash, mode: mode, entry: own, birth: birth
                )
            )
            stageIsOld = atStage != nil && atStage == entry.oldIdentity
        }
        switch SecureFS.statEntry(in: store.staging, name: pending.stage) {
        case .failure(.notFound): break
        default:
            if stageIsOld {
                store.relocate(pending.stage, prefix: Self.replacedPrefix)
            } else {
                store.keep(pending.stage)
            }
        }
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

    /// Birth time in nanoseconds (kept by a rename, never by a replacement).
    static func birthTime(_ info: stat) -> Int64 {
        Int64(info.st_birthtimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_birthtimespec.tv_nsec)
    }

    /// Identity, every byte and the exact recorded permissions of a copy
    /// placed whole. A snapshot without recorded modes (an earlier build, or
    /// an adopted folder's receipt) never matches.
    static func matches(_ lookup: CopyLookup, _ copy: Snapshot) -> Bool {
        guard !copy.isAdopted,
              case .directory(let identity, let found) = lookup, let contents = found,
              let directoryMode = copy.directoryMode, let fileModes = copy.fileModes
        else { return false }
        return identityText(identity) == copy.identity && contents.files == copy.files
            && contents.directoryMode == directoryMode && contents.fileModes == fileModes
    }

    static func sameDirectory(_ lookup: CopyLookup, _ copy: Snapshot) -> Bool {
        guard case .directory(let identity, _) = lookup else { return false }
        return identityText(identity) == copy.identity
    }

    // MARK: Entry files and adoption

    struct EntryFile: Equatable {
        /// "device:inode".
        var identity: String
        /// Birth time (nanoseconds): with the identity, a durable identity
        /// that a replacement (even with the same bytes and mode) never has.
        var birth: Int64
        var hash: String
        var mode: Int
    }

    enum EntryLookup: Equatable {
        case absent
        case failed
        /// Not a single-link regular file owned by this user and not
        /// writable by others (or too large).
        case other
        case file(EntryFile)
    }

    /// The folder's `extension.mjs`, read once through one no-follow
    /// descriptor.
    private func entryFile(in folder: FileDescriptor) -> EntryLookup {
        switch SecureFS.openRegularFile(in: folder, name: Self.entryFileName) {
        case .failure(.notFound): return .absent
        case .failure(.permissionDenied), .failure(.readFailed): return .failed
        case .failure: return .other
        case .success(let opened):
            guard let info = Self.info(of: opened.0), info.st_uid == uid, info.st_mode & 0o022 == 0,
                  let data = Self.readAll(opened.0, limit: CopilotObserverPayload.maxFileBytes)
            else { return .other }
            return .file(EntryFile(
                identity: Self.identityText(opened.1.identity), birth: Self.birthTime(info),
                hash: CopilotObserverPayload.sha256Hex(data),
                mode: Self.permissionBits(info)
            ))
        }
    }

    /// "device:inode" of a regular file at `name` (not followed), else nil.
    private func entryIdentity(in folder: FileDescriptor, name: String) -> String? {
        guard case .success(let info) = SecureFS.statEntry(in: folder, name: name), info.isRegular else { return nil }
        return Self.identityText(info.identity)
    }

    /// The adoption offer for an unmanaged folder, or nil (read-only).
    /// Conservative: a real folder owned by this user and not writable by
    /// others whose `extension.mjs` is a single-link regular file with the
    /// same properties and the bytes of a released standalone observer entry
    /// (manifest `adoptable`), no `extension.json` beside it, a complete
    /// listing of at most `maxListedEntries` entries, and no newer entry
    /// revision recorded for this folder.
    private func adoptionOffer(
        payload: CopilotObserverPayload, home: Home, extensions: FileDescriptor, key: String,
        receipt: Receipt?, records: Records
    ) -> CopilotObserverAdoptionOffer? {
        if let receipt, receipt.copy.revision > payload.entryRevision { return nil }
        guard records.receipts[key] != nil || records.receipts.count < Self.maxReceipts,
              let homeIdentity = Self.identity(of: home.fd), let extensionsIdentity = Self.identity(of: extensions),
              case .success(let folder) = SecureFS.openDirectory(in: extensions, name: Self.extensionName, fixedName: true),
              let info = Self.info(of: folder), info.st_uid == uid, info.st_mode & 0o022 == 0,
              case .file(let entry) = entryFile(in: folder), payload.adoptableEntries.contains(entry.hash),
              case .failure(.notFound) = SecureFS.statEntry(in: folder, name: Self.activationManifestName)
        else { return nil }
        let listing = SecureFS.listNames(in: folder, limit: Self.maxListedEntries)
        guard !listing.failed, !listing.truncated else { return nil }
        let others = listing.names.filter { $0 != Self.entryFileName }.sorted()
        return CopilotObserverAdoptionOffer(
            homePath: key, revision: payload.entryRevision, preservedFiles: others,
            missingFiles: others.contains(CopilotObserverPayload.licenseName) ? [] : [CopilotObserverPayload.licenseName],
            homeIdentity: Self.identityText(homeIdentity), extensionsIdentity: Self.identityText(extensionsIdentity),
            folderIdentity: Self.identityText(FileStat(info).identity), entryIdentity: entry.identity, entryBirth: entry.birth,
            entryHash: entry.hash, entryMode: entry.mode
        )
    }

    // MARK: Records (Watcher's private data folder only)

    struct Snapshot: Codable, Equatable {
        /// "device:inode" of the copy's folder.
        var identity: String
        var revision: Int
        /// File name -> SHA-256.
        var files: [String: String]
        /// Exact permission bits of the folder and of each file as placed
        /// (nil folder mode: an earlier build's record, or an adopted
        /// folder -- then never matched as a whole folder, by any build).
        var directoryMode: Int?
        var fileModes: [String: Int]?
        /// An adopted folder: the user's own folder, of which only
        /// `extension.mjs` (the only entry of `files`) is managed.
        var adopted: Bool? = nil
        /// Adopted folders: the durable identity of the very entry file this
        /// app placed ("device:inode" and birth time, nanoseconds). Required
        /// for the entry to count as managed (nil never matches).
        var entryIdentity: String? = nil
        var entryBirth: Int64? = nil

        var isAdopted: Bool { adopted == true }

        static func adoptedEntry(
            folder: String, revision: Int, hash: String, mode: Int, entry: String, birth: Int64
        ) -> Snapshot {
            Snapshot(
                identity: folder, revision: revision, files: [CopilotObserverDeployer.entryFileName: hash],
                directoryMode: nil, fileModes: [CopilotObserverDeployer.entryFileName: mode], adopted: true,
                entryIdentity: entry, entryBirth: birth
            )
        }

        var isValid: Bool {
            CopilotObserverDeployer.isIdentityText(identity)
                && (1...CopilotObserverPayload.maxRevision).contains(revision)
                && files.count <= Self.maxFiles
                && files.allSatisfy { SecureFS.isSafeEntryName($0.key) && CopilotObserverPayload.isSHA256Hex($0.value) }
                && (directoryMode.map { (0...0o7777).contains($0) } ?? true)
                && (fileModes.map { modes in
                    Set(modes.keys) == Set(files.keys) && modes.values.allSatisfy { (0...0o7777).contains($0) }
                } ?? true)
                && (!isAdopted
                    || (Set(files.keys) == [CopilotObserverDeployer.entryFileName] && directoryMode == nil && fileModes != nil))
                && (entryIdentity.map(CopilotObserverDeployer.isIdentityText) ?? true)
                && (entryIdentity == nil) == (entryBirth == nil)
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

    /// An entry change in an adopted (or to-be-adopted) folder.
    struct EntryChange: Codable, Equatable {
        enum Kind: String, Codable {
            /// A manual copy's entry is switched (explicit consent).
            case adopt
            /// A missing entry is restored (explicit Install).
            case install
            /// The managed entry is replaced by a newer entry revision.
            case update
        }

        var kind: Kind
        /// "device:inode" of the folder.
        var folder: String
        var revision: Int
        var newHash: String
        /// Permission bits of the staged file (set once it is written).
        var newMode: Int? = nil
        /// Birth time of the staged file (set with `newMode`).
        var newBirth: Int64? = nil
        var oldHash: String? = nil
        /// "device:inode" of the entry checked right before the swap.
        var oldIdentity: String? = nil

        var isValid: Bool {
            CopilotObserverDeployer.isIdentityText(folder)
                && (1...CopilotObserverPayload.maxRevision).contains(revision)
                && CopilotObserverPayload.isSHA256Hex(newHash)
                && (newMode.map { (0...0o7777).contains($0) } ?? true)
                && (oldHash.map(CopilotObserverPayload.isSHA256Hex) ?? true)
                && (oldIdentity.map(CopilotObserverDeployer.isIdentityText) ?? true)
        }
    }

    struct Pending: Codable, Equatable {
        enum Operation: String, Codable {
            case install
            case update
            case remove
            /// Unknown to earlier builds: while it is pending they cannot
            /// decode the records and change nothing (fail closed).
            case replaceEntry
        }

        var operation: Operation
        /// Receipt key (canonical Copilot home path).
        var destination: String
        /// Entry name in the private staging folder.
        var stage: String
        /// "device:inode" of the stage this app created (recorded before
        /// anything is written into it, or before it can be published).
        var stageIdentity: String?
        /// The staged copy; set only once fully written, and always before
        /// it can be published.
        var new: Snapshot?
        /// The managed copy being replaced or removed.
        var old: Snapshot?
        /// `.replaceEntry` only.
        var entry: EntryChange? = nil

        var isValid: Bool {
            CopilotObserverDeployer.isAcceptableKey(destination)
                && CopilotObserverDeployer.isStageName(stage)
                && (stageIdentity.map(CopilotObserverDeployer.isIdentityText) ?? true)
                && (new?.isValid ?? true) && (old?.isValid ?? true)
                && (operation == .replaceEntry) == (entry != nil)
                && (entry?.isValid ?? true)
        }
    }

    struct Records: Codable, Equatable {
        /// Always 1: earlier builds read these records (new fields are
        /// optional and ignored by them). The unreleased version 2 is
        /// refused (fail closed).
        var version = 1
        /// "Automatic observer updates" (off: the observer is paused).
        var automaticSetup = true
        var chosenHome: String?
        var receipts: [String: Receipt] = [:]
        var pending: Pending?
        /// Highest implementation revision ever selected (also in the
        /// selection); never selected lower.
        var highestRevision: Int? = nil

        var isValid: Bool {
            version == 1
                && (chosenHome.map { CopilotObserverDeployer.split($0) != nil } ?? true)
                && receipts.count <= CopilotObserverDeployer.maxReceipts
                && receipts.allSatisfy { CopilotObserverDeployer.isAcceptableKey($0.key) && $0.value.copy.isValid }
                && (pending?.isValid ?? true)
                && (highestRevision.map { (1...CopilotObserverPayload.maxRevision).contains($0) } ?? true)
        }
    }

    /// What the loader reads (`selection.json`; see the loader for the exact
    /// checks it applies).
    struct Selection: Codable, Equatable {
        enum State: String, Codable {
            case active
            case paused
        }

        var format = CopilotObserverDeployer.selectionFormat
        var version = 1
        var state: State
        /// Canonical absolute path of the selected payload folder.
        var payload: String? = nil
        var revision: Int? = nil
        /// SHA-256 of that payload's manifest bytes as verified.
        var manifest: String? = nil
        /// Highest implementation revision ever selected (0: none yet).
        var highest = 0

        var isValid: Bool {
            format == CopilotObserverDeployer.selectionFormat && version == 1
                && (0...CopilotObserverPayload.maxRevision).contains(highest)
                && (payload == nil) == (revision == nil) && (payload == nil) == (manifest == nil)
                && (payload.map { CopilotObserverDeployer.split($0) != nil } ?? true)
                && (revision.map { (1...CopilotObserverPayload.maxRevision).contains($0) && $0 >= highest } ?? true)
                && (manifest.map(CopilotObserverPayload.isSHA256Hex) ?? true)
        }
    }

    enum SelectionLoad {
        case absent
        case invalid
        case loaded(Selection)
    }

    enum LockResult {
        case locked(FileDescriptor)
        case busy
        case failed
    }

    /// Watcher's private deployment folder:
    /// `<app data>/CopilotObserver/` (`0700`) with `state.json` and
    /// `selection.json` (`0600`), `deploy.lock` and `staging/` (`0700`).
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

        func saveRecords(_ records: Records) -> Bool {
            var records = records
            records.version = 1
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard records.isValid, let data = try? encoder.encode(records),
                  data.count <= CopilotObserverDeployer.maxRecordsBytes
            else { return false }
            return replaceFile(
                CopilotObserverDeployer.recordsName, temporary: CopilotObserverDeployer.recordsTemporaryName, data: data
            )
        }

        func loadSelection() -> SelectionLoad {
            switch SecureFS.openRegularFile(in: directory, name: CopilotObserverDeployer.selectionName) {
            case .failure(.notFound):
                return .absent
            case .failure:
                return .invalid
            case .success(let opened):
                guard let info = CopilotObserverDeployer.info(of: opened.0), info.st_uid == uid,
                      let data = CopilotObserverDeployer.readAll(opened.0, limit: CopilotObserverDeployer.maxSelectionBytes),
                      let selection = try? JSONDecoder().decode(Selection.self, from: data),
                      selection.isValid
                else { return .invalid }
                return .loaded(selection)
            }
        }

        func saveSelection(_ selection: Selection) -> Bool {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard selection.isValid, let data = try? encoder.encode(selection),
                  data.count <= CopilotObserverDeployer.maxSelectionBytes
            else { return false }
            return replaceFile(
                CopilotObserverDeployer.selectionName, temporary: CopilotObserverDeployer.selectionTemporaryName, data: data
            )
        }

        /// Written to a private (`0600`) temporary file, `fsync`ed and
        /// renamed over `name` (readers see the old or the new file whole).
        private func replaceFile(_ name: String, temporary: String, data: Data) -> Bool {
            unlinkat(directory.raw, temporary, 0)
            let raw = openat(directory.raw, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard raw >= 0 else { return false }
            let written: Bool = {
                let fd = FileDescriptor(raw)
                return CopilotObserverDeployer.writeAll(fd.raw, data) && fsync(fd.raw) == 0
            }()
            guard written, renameat(directory.raw, temporary, directory.raw, name) == 0 else {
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

        /// Creates a new private (`0600`) stage file holding `data`; returns
        /// its identity and permission bits. A partly written file stays
        /// (kept by the caller, never deleted).
        func createStageFile(_ name: String, data: Data) -> (identity: FileIdentity, mode: Int, birth: Int64)? {
            let raw = openat(staging.raw, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard raw >= 0 else { return nil }
            let fd = FileDescriptor(raw)
            guard CopilotObserverDeployer.writeAll(fd.raw, data), fsync(fd.raw) == 0,
                  let info = CopilotObserverDeployer.info(of: fd)
            else { return nil }
            fsync(staging.raw)
            return (FileStat(info).identity, CopilotObserverDeployer.permissionBits(info), CopilotObserverDeployer.birthTime(info))
        }

        /// Writes the placed files into the stage folder created as `identity`.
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
                identity: CopilotObserverDeployer.identityText(identity), revision: payload.entryRevision, files: payload.hashes,
                directoryMode: CopilotObserverDeployer.permissionBits(folderInfo), fileModes: fileModes
            )
        }

        /// Keeps an entry whole under a `kept-` name (returned; the old name
        /// if the rename failed).
        @discardableResult
        func keep(_ name: String) -> String { relocate(name, prefix: CopilotObserverDeployer.keptPrefix) }

        /// One atomic, non-overwriting rename within the staging folder,
        /// through its descriptor, to a fresh `prefix` name. On failure the
        /// entry stays where it is (still counted by `leftoverCount`). The
        /// app never deletes these.
        @discardableResult
        func relocate(_ name: String, prefix: String) -> String {
            let target = CopilotObserverDeployer.newName(prefix)
            return renameatx_np(staging.raw, name, staging.raw, target, UInt32(RENAME_EXCL)) == 0 ? target : name
        }

        /// Every entry in the staging folder is a leftover kept for the
        /// user (replaced, removed or kept items, unfinished or orphaned
        /// stages, names from earlier builds); all of them are shown and
        /// count toward `maxKept`, with no distinction by name. A listing
        /// that fails or is truncated counts as 64 (at the limit).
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
