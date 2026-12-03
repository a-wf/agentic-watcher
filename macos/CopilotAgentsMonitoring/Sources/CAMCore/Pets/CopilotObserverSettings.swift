import Darwin
import Foundation

// Explicit, consent-gated "Enable Observer Support…" (Pets page and the
// Getting Started & Help window).
//
// This is the only place where Agentic Watcher may change a Copilot setting,
// and only after the user confirmed a dialog that names the exact file and
// keys. Placement (`CopilotObserverDeployment.swift`) still never edits any
// Copilot configuration. Reading here is side-effect free (used at launch and
// on "Check Again"); nothing is ever written automatically.
//
// Scope:
// - Exactly `<Copilot folder>/settings.json`, where the Copilot folder is the
//   one placement resolved (`CopilotObserverDeploymentStatus.homePath`: the
//   Watcher-only chosen folder, else `COPILOT_HOME` visible to the app, else
//   the account's `~/.copilot`). There is no fallback to another folder and
//   no arbitrary file URL.
// - Copilot reads `experimental` (a top-level boolean) and the extension mode
//   from `extensions`: an explicit boolean `extensions.enabled` wins;
//   otherwise a legacy `extensions.mode` of `disabled` or `load_only` means
//   off and anything else (including a missing `extensions`) means on.
// - Enabling sets `"experimental": true` when it is not already true and
//   `extensions.enabled` to `true` only when extensions are effectively off,
//   and only within the edits the user confirmed
//   (`CopilotObserverSettingsChanges`): if the file now needs an edit the
//   dialog did not show, nothing is written.
//   Everything else -- `disabledExtensions` (individually disabled
//   extensions stay disabled; no extension ID is ever guessed), trust,
//   permissions, unknown keys, formatting, key order and number spellings --
//   is preserved byte for byte: the change is a narrow byte edit validated by
//   a strict, bounded parser, never a parse-and-reencode.
//
// Safety rules (refused, never repaired):
// - The Copilot folder must be a real folder owned by this user and not
//   writable by group or others (its last component not a symlink).
// - `settings.json` must already exist (never created), be a regular,
//   single-link file owned by this user, not writable by group or others,
//   writable by its owner, at most `maxBytes`, valid UTF-8 strict JSON
//   (no BOM or comments) with an object root, no duplicate keys in any object,
//   and the expected types for the keys above.
// - Files are reached descriptor-relative without following symlinks. Before
//   committing, the folder identity, the file identity, size, times and every
//   byte are compared with what was inspected; a difference cancels the
//   change. The new bytes go to a same-folder, exclusive, randomly named
//   private temporary file that gets the original permission bits (never a
//   chmod of the existing file) and are swapped in atomically
//   (`RENAME_SWAP`). The previous file is then verified once more (identity
//   and bytes) and removed: no backup or staging copy of the settings
//   persists. A detected last-moment change never reverts or hides a newer
//   file: if the previous file changed while ours is still in place, the
//   swap is undone; if `settings.json` was replaced by someone else, it is
//   left exactly as found; if it was deleted, the unchanged previous file is
//   put back only where nothing exists (`RENAME_EXCL`). Our own temporary
//   file (by identity) is the only thing ever removed; any other displaced
//   version is kept whole next to `settings.json` and reported by path
//   (`.conflict(keptAt:)`), never deleted or overwritten.
// - Residual risk (accepted, documented to the user): a client that rewrites
//   the file through an already-open descriptor, or between the final check
//   and the swap, is not coordinated with. That is why the dialog asks the
//   user to quit Copilot Desktop and every Copilot CLI session first.
// - Results are fixed enums and booleans: no setting values, keys or file
//   contents other than the two documented ones are ever reported or logged.

/// Fixed, content-free reasons the settings file was not used.
public enum CopilotObserverSettingsProblem: String, Error, Sendable, Equatable, CaseIterable {
    /// No Copilot folder was resolved (yet).
    case folderUnknown
    case invalidPath
    case folderMissing
    /// The Copilot folder is a symlink, not a folder, not owned by this
    /// user, writable by others or unreadable.
    case folderNotUsable
    /// No `settings.json` (it is never created).
    case fileMissing
    case symbolicLink
    case notRegularFile
    case hardLinked
    case notOwned
    case writableByOthers
    /// The owner cannot write the file (left as the user set it).
    case readOnly
    case tooLarge
    case unreadable
    /// Not strict JSON with an object root (comments, BOM, trailing data…).
    case malformed
    /// The same key twice in one object (ambiguous).
    case duplicateKey
    /// `experimental`, `extensions` or one of its known keys has another type.
    case unexpectedType
    /// The file or folder changed while the change was being made.
    case changed
    case writeFailed
}

/// Read-only readiness of the Copilot settings for the observer.
public struct CopilotObserverSettingsReport: Sendable, Equatable {
    public enum Readiness: Sendable, Equatable {
        /// Experimental features and extensions are both on in the file.
        case enabled
        /// Which of the two would change.
        case needsChange(experimental: Bool, extensions: Bool)
        case refused(CopilotObserverSettingsProblem)
    }

    public var readiness: Readiness
    /// The Copilot folder used (as given; data, never translated).
    public var homePath: String?
    public var experimentalEnabled = false
    public var extensionsEnabled = false
    /// Some extensions are individually disabled (count only; no IDs). The
    /// observer may be one of them; that choice is the user's.
    public var hasIndividuallyDisabledExtensions = false

    public init(readiness: Readiness, homePath: String?) {
        self.readiness = readiness
        self.homePath = homePath
    }

    /// The exact file (data).
    public var settingsPath: String? {
        homePath.map { ($0.hasSuffix("/") ? String($0.dropLast()) : $0) + "/" + CopilotObserverSettings.fileName }
    }

    public var canEnable: Bool {
        if case .needsChange = readiness { return true }
        return false
    }

    /// The changes "Enable Observer Support…" would make now (nil unless
    /// `.needsChange`). The confirmation shows exactly these.
    public var neededChanges: CopilotObserverSettingsChanges? {
        guard case .needsChange(let experimental, let extensions) = readiness else { return nil }
        return CopilotObserverSettingsChanges(experimental: experimental, extensions: extensions)
    }
}

/// The exact edits the user confirmed: `experimental` → true and/or
/// `extensions.enabled` → true. `enable` never makes an edit outside it.
public struct CopilotObserverSettingsChanges: Sendable, Equatable {
    public var experimental: Bool
    public var extensions: Bool

    public init(experimental: Bool, extensions: Bool) {
        self.experimental = experimental
        self.extensions = extensions
    }

    public var isEmpty: Bool { !experimental && !extensions }

    /// Every edit in `other` is also in `self` (fewer or no edits are fine).
    public func covers(_ other: CopilotObserverSettingsChanges) -> Bool {
        (!other.experimental || experimental) && (!other.extensions || extensions)
    }
}

/// What an explicit "Enable Observer Support…" did.
public enum CopilotObserverSettingsOutcome: Sendable, Equatable {
    /// Both were already on: nothing was written.
    case alreadyEnabled
    case updated
    /// Nothing was written (or a detected last-moment change was undone
    /// without overwriting anything newer). `.changed` also covers edits
    /// that are needed now but were not confirmed.
    case refused(CopilotObserverSettingsProblem)
    /// `settings.json` was changed by someone else while it was being
    /// updated. The current `settings.json` was left as found (never
    /// overwritten or deleted) and the other version was kept whole at
    /// `keptAt` (absolute path, data) for the user to compare; it is not
    /// deleted automatically.
    case conflict(keptAt: String)
}

public struct CopilotObserverSettingsResult: Sendable, Equatable {
    public var outcome: CopilotObserverSettingsOutcome
    /// Fresh inspection after the action.
    public var report: CopilotObserverSettingsReport
}

/// Inspects and (only when explicitly asked) updates `settings.json`; see the
/// file comment. Not thread-safe by itself: callers run one action at a time
/// off the main thread.
public final class CopilotObserverSettings: @unchecked Sendable {
    public static let fileName = "settings.json"
    /// 1 MiB: far above a normal settings file; larger files are refused.
    public static let defaultMaxBytes = 1 << 20
    static let temporaryPrefix = ".settings.json.agentic-watcher-"
    static let temporarySuffix = ".tmp"

    let uid: uid_t
    let maxBytes: Int
    /// Test seam: runs after the new bytes are in the private temporary file
    /// and before the final unchanged-checks and the swap (a test may
    /// replace or edit the file here to exercise the fail-closed path).
    let beforeCommit: (@Sendable () -> Void)?
    /// Test seam: runs right after the swap, before the previous file is
    /// verified once more (a test may edit the swapped-out file here).
    let afterSwap: (@Sendable () -> Void)?

    public init() {
        self.uid = getuid()
        self.maxBytes = Self.defaultMaxBytes
        self.beforeCommit = nil
        self.afterSwap = nil
    }

    /// Internal seam: tests pass disposable Copilot folders (never the real
    /// `~/.copilot`), a smaller bound and commit hooks.
    init(
        uid: uid_t, maxBytes: Int = CopilotObserverSettings.defaultMaxBytes,
        beforeCommit: (@Sendable () -> Void)? = nil, afterSwap: (@Sendable () -> Void)? = nil
    ) {
        self.uid = uid
        self.maxBytes = maxBytes
        self.beforeCommit = beforeCommit
        self.afterSwap = afterSwap
    }

    // MARK: Public

    /// Read-only: never writes, creates or changes anything.
    public func inspect(homePath: String?) -> CopilotObserverSettingsReport {
        switch load(homePath: homePath) {
        case .failure(let problem):
            return CopilotObserverSettingsReport(readiness: .refused(problem), homePath: homePath)
        case .success(let loaded):
            return report(for: loaded, homePath: homePath)
        }
    }

    /// The explicit, user-confirmed change. Inspects `homePath` afresh and
    /// writes only the edits needed now, and only if `confirmed` covers all
    /// of them (otherwise `.refused(.changed)` without writing; fewer or no
    /// needed edits are fine). Returns a fresh inspection.
    public func enable(homePath: String?, confirmed: CopilotObserverSettingsChanges) -> CopilotObserverSettingsResult {
        let loaded: Loaded
        switch load(homePath: homePath) {
        case .failure(let problem):
            return CopilotObserverSettingsResult(
                outcome: .refused(problem),
                report: CopilotObserverSettingsReport(readiness: .refused(problem), homePath: homePath)
            )
        case .success(let value): loaded = value
        }
        let before = report(for: loaded, homePath: homePath)
        let needed = CopilotObserverSettingsChanges(
            experimental: !loaded.analysis.experimentalOn, extensions: !loaded.analysis.extensionsOn
        )
        if needed.isEmpty {
            return CopilotObserverSettingsResult(outcome: .alreadyEnabled, report: before)
        }
        if case .refused(let problem) = before.readiness {
            return CopilotObserverSettingsResult(outcome: .refused(problem), report: before)
        }
        // The file changed since the confirmation so that more is needed
        // than the user agreed to: nothing is written.
        guard confirmed.covers(needed) else {
            return CopilotObserverSettingsResult(outcome: .refused(.changed), report: before)
        }
        let outcome: CopilotObserverSettingsOutcome
        switch commit(loaded) {
        case .committed:
            outcome = .updated
        case .refused(let problem):
            outcome = .refused(problem)
        case .kept(let name):
            let base = homePath.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 } ?? ""
            outcome = .conflict(keptAt: base + "/" + name)
        }
        return CopilotObserverSettingsResult(outcome: outcome, report: inspect(homePath: homePath))
    }

    // MARK: Loading

    struct Loaded {
        let home: FileDescriptor
        let homeIdentity: FileIdentity
        let homeParent: String
        let homeLeaf: String
        let info: stat
        let identity: FileIdentity
        let bytes: [UInt8]
        let analysis: Analysis
    }

    private func report(for loaded: Loaded, homePath: String?) -> CopilotObserverSettingsReport {
        let analysis = loaded.analysis
        let readiness: CopilotObserverSettingsReport.Readiness
        if analysis.experimentalOn && analysis.extensionsOn {
            readiness = .enabled
        } else if loaded.info.st_mode & S_IWUSR == 0 {
            readiness = .refused(.readOnly)
        } else {
            readiness = .needsChange(experimental: !analysis.experimentalOn, extensions: !analysis.extensionsOn)
        }
        var report = CopilotObserverSettingsReport(readiness: readiness, homePath: homePath)
        report.experimentalEnabled = analysis.experimentalOn
        report.extensionsEnabled = analysis.extensionsOn
        report.hasIndividuallyDisabledExtensions = analysis.hasDisabledExtensions
        return report
    }

    private func load(homePath: String?) -> Result<Loaded, CopilotObserverSettingsProblem> {
        guard let homePath else { return .failure(.folderUnknown) }
        guard let parts = CopilotObserverDeployer.split(homePath) else { return .failure(.invalidPath) }
        let home: FileDescriptor
        switch openHome(parent: parts.parent, leaf: parts.leaf) {
        case .failure(let problem): return .failure(problem)
        case .success(let fd): home = fd
        }
        guard let homeIdentity = CopilotObserverDeployer.identity(of: home) else { return .failure(.folderNotUsable) }

        var entry = stat()
        guard fstatat(home.raw, Self.fileName, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            switch errno {
            case ENOENT: return .failure(.fileMissing)
            case EACCES, EPERM: return .failure(.unreadable)
            default: return .failure(.unreadable)
            }
        }
        if let problem = validate(entry) { return .failure(problem) }

        let raw = openat(home.raw, Self.fileName, SecureFS.fileFlags)
        guard raw >= 0 else {
            return .failure(errno == ELOOP ? .symbolicLink : (errno == ENOENT ? .changed : .unreadable))
        }
        let file = FileDescriptor(raw)
        guard let opened = CopilotObserverDeployer.info(of: file) else { return .failure(.unreadable) }
        if let problem = validate(opened) { return .failure(problem) }
        let identity = FileStat(opened).identity
        guard identity == FileStat(entry).identity else { return .failure(.changed) }
        guard let data = CopilotObserverDeployer.readAll(file, limit: maxBytes) else {
            return .failure(Int(opened.st_size) > maxBytes ? .tooLarge : .unreadable)
        }
        guard data.count == Int(opened.st_size) else { return .failure(.changed) }
        let bytes = [UInt8](data)
        let analysis: Analysis
        switch Self.analyze(bytes) {
        case .failure(let problem): return .failure(problem)
        case .success(let value): analysis = value
        }
        return .success(Loaded(
            home: home, homeIdentity: homeIdentity, homeParent: parts.parent, homeLeaf: parts.leaf,
            info: opened, identity: identity, bytes: bytes, analysis: analysis
        ))
    }

    /// Like placement: ancestors as the system resolves them, the last
    /// component without following a symlink; owned by this user and not
    /// writable by group or others.
    private func openHome(parent: String, leaf: String) -> Result<FileDescriptor, CopilotObserverSettingsProblem> {
        let parentFD: FileDescriptor
        switch SecureFS.openAnchorDirectory(parent) {
        case .success(let fd): parentFD = fd
        case .failure(.notFound), .failure(.notDirectory): return .failure(.folderMissing)
        case .failure: return .failure(.folderNotUsable)
        }
        let fd: FileDescriptor
        switch SecureFS.openDirectory(in: parentFD, name: leaf, fixedName: true) {
        case .success(let opened): fd = opened
        case .failure(.notFound): return .failure(.folderMissing)
        case .failure: return .failure(.folderNotUsable)
        }
        guard let info = CopilotObserverDeployer.info(of: fd), info.st_uid == uid, info.st_mode & 0o022 == 0 else {
            return .failure(.folderNotUsable)
        }
        return .success(fd)
    }

    private func validate(_ info: stat) -> CopilotObserverSettingsProblem? {
        let file = FileStat(info)
        if file.isSymlink { return .symbolicLink }
        guard file.isRegular else { return .notRegularFile }
        guard file.linkCount == 1 else { return .hardLinked }
        guard info.st_uid == uid else { return .notOwned }
        guard info.st_mode & 0o022 == 0 else { return .writableByOthers }
        guard info.st_size >= 0, Int(info.st_size) <= maxBytes else { return .tooLarge }
        return nil
    }

    // MARK: Committing

    enum CommitResult: Equatable {
        case committed
        /// Nothing of ours is left in place; nothing newer was overwritten.
        case refused(CopilotObserverSettingsProblem)
        /// A conflicting version is kept whole under this name in the
        /// Copilot folder (never deleted or overwritten by the app).
        case kept(String)
    }

    private func commit(_ loaded: Loaded) -> CommitResult {
        let updated: [UInt8]
        switch Self.enabledBytes(loaded.bytes, analysis: loaded.analysis) {
        case .failure(let problem): return .refused(problem)
        case .success(let bytes): updated = bytes
        }
        guard updated.count <= maxBytes else { return .refused(.tooLarge) }

        let home = loaded.home
        let temporary = Self.temporaryPrefix
            + (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            + Self.temporarySuffix
        let raw = openat(home.raw, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard raw >= 0 else { return .refused(.writeFailed) }
        let temp = FileDescriptor(raw)
        guard let tempIdentity = CopilotObserverDeployer.identity(of: temp) else {
            discard(temporary, identity: nil, in: home)
            return .refused(.writeFailed)
        }
        // Original permission bits (owner-writable, no group/other write, no
        // special bits); the existing file itself is never chmod-ed. The
        // group is kept when allowed, otherwise group/other access is dropped.
        var mode = mode_t(loaded.info.st_mode & 0o755)
        if loaded.info.st_gid != (CopilotObserverDeployer.info(of: temp)?.st_gid ?? loaded.info.st_gid),
           fchown(temp.raw, uid_t.max, loaded.info.st_gid) != 0 {
            mode &= 0o700
        }
        guard CopilotObserverDeployer.writeAll(temp.raw, Data(updated)),
              fchmod(temp.raw, mode) == 0,
              fsync(temp.raw) == 0
        else {
            discard(temporary, identity: tempIdentity, in: home)
            return .refused(.writeFailed)
        }

        beforeCommit?()

        guard unchanged(loaded, at: Self.fileName) else {
            discard(temporary, identity: tempIdentity, in: home)
            return .refused(.changed)
        }
        guard renameatx_np(home.raw, temporary, home.raw, Self.fileName, UInt32(RENAME_SWAP)) == 0 else {
            discard(temporary, identity: tempIdentity, in: home)
            return .refused(.writeFailed)
        }

        afterSwap?()

        // `temporary` now holds the previous file. A rename may update the
        // moved file's status-change time, so only that field is not
        // compared when checking it.
        switch target(in: home, ours: tempIdentity) {
        case .ours:
            if unchanged(loaded, at: temporary, afterRename: true) {
                // The verified previous version is not kept (no settings backup).
                unlinkat(home.raw, temporary, 0)
                fsync(home.raw)
                return .committed
            }
            // The previous file changed at the last moment (for example
            // written in place): put it back with a swap, but only while our
            // file is still the target, so nothing newer is ever displaced.
            // If the swap is not possible, our edit stays in place and the
            // changed version is kept; after it, only our own file is removed.
            if target(in: home, ours: tempIdentity) == .ours {
                _ = renameatx_np(home.raw, temporary, home.raw, Self.fileName, UInt32(RENAME_SWAP))
            }
            return settle(temporary, ours: tempIdentity, in: home)
        case .missing:
            // Our file was removed by someone else. Only the unchanged
            // previous file is put back, and only where nothing exists
            // (non-overwriting); otherwise it is kept as found.
            if unchanged(loaded, at: temporary, afterRename: true),
               renameatx_np(home.raw, temporary, home.raw, Self.fileName, UInt32(RENAME_EXCL)) == 0 {
                fsync(home.raw)
                return .refused(.changed)
            }
            return settle(temporary, ours: tempIdentity, in: home)
        case .other:
            // Someone replaced `settings.json` after the swap: their newer
            // file is left exactly as it is, never overwritten or reverted,
            // and the displaced previous version is kept for the user.
            return settle(temporary, ours: tempIdentity, in: home)
        }
    }

    enum Target: Equatable {
        case ours
        case missing
        /// Anything else (another file, another type, unreadable).
        case other
    }

    /// What `settings.json` is now, compared with our own new file.
    private func target(in home: FileDescriptor, ours: FileIdentity) -> Target {
        var entry = stat()
        guard fstatat(home.raw, Self.fileName, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .missing : .other
        }
        return FileStat(entry).identity == ours ? .ours : .other
    }

    /// After an undone or conflicting swap: our own file under `name` (same
    /// identity) is removed; anything else there is kept whole and reported;
    /// nothing there means nothing is left to keep.
    private func settle(_ name: String, ours: FileIdentity, in home: FileDescriptor) -> CommitResult {
        var entry = stat()
        guard fstatat(home.raw, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .refused(.changed) : .kept(name)
        }
        if FileStat(entry).identity == ours {
            discard(name, identity: ours, in: home)
            return .refused(.changed)
        }
        return .kept(name)
    }

    /// The entry `name` in the original Copilot folder (re-resolved from its
    /// path) is still the inspected file: same folder, identity, size,
    /// times, single link, owner, mode and every byte.
    private func unchanged(_ loaded: Loaded, at name: String, afterRename: Bool = false) -> Bool {
        guard case .success(let again) = openHome(parent: loaded.homeParent, leaf: loaded.homeLeaf),
              CopilotObserverDeployer.identity(of: again) == loaded.homeIdentity
        else { return false }
        var entry = stat()
        guard fstatat(loaded.home.raw, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              Self.sameMetadata(entry, loaded.info, compareChangeTime: !afterRename)
        else { return false }
        let raw = openat(loaded.home.raw, name, SecureFS.fileFlags)
        guard raw >= 0 else { return false }
        let file = FileDescriptor(raw)
        guard let opened = CopilotObserverDeployer.info(of: file),
              Self.sameMetadata(opened, loaded.info, compareChangeTime: !afterRename),
              let data = CopilotObserverDeployer.readAll(file, limit: maxBytes)
        else { return false }
        return data.count == loaded.bytes.count && data.elementsEqual(loaded.bytes)
    }

    static func sameMetadata(_ a: stat, _ b: stat, compareChangeTime: Bool) -> Bool {
        let left = FileStat(a), right = FileStat(b)
        return left.identity == right.identity && left.isRegular && left.linkCount == 1
            && left.size == right.size
            && (!compareChangeTime || left.changeTimeNanos == right.changeTimeNanos)
            && left.modified == right.modified && left.mode == right.mode
            && a.st_uid == b.st_uid && a.st_gid == b.st_gid
    }

    /// Removes only our own temporary file (same name and identity).
    private func discard(_ name: String, identity: FileIdentity?, in home: FileDescriptor) {
        var entry = stat()
        guard fstatat(home.raw, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        let found = FileStat(entry)
        guard found.isRegular, found.linkCount == 1, entry.st_uid == uid else { return }
        if let identity, found.identity != identity { return }
        unlinkat(home.raw, name, 0)
    }

    // MARK: Analysis and edits

    struct Analysis {
        var root: SettingsJSON.Object
        var experimental: (value: Bool, range: Range<Int>)?
        var extensions: SettingsJSON.Object?
        var enabled: (value: Bool, range: Range<Int>)?
        var mode: String?
        var hasDisabledExtensions = false

        var experimentalOn: Bool { experimental?.value == true }

        /// Copilot's own rule: explicit `enabled` wins; else legacy
        /// `mode` `disabled`/`load_only` is off; else on.
        var extensionsOn: Bool {
            if let enabled { return enabled.value }
            return !(mode == "disabled" || mode == "load_only")
        }
    }

    static let knownModes: Set<String> = ["disabled", "load_only", "load_and_augment"]

    static func analyze(_ bytes: [UInt8]) -> Result<Analysis, CopilotObserverSettingsProblem> {
        let value: SettingsJSON.Value
        switch SettingsJSON.parse(bytes) {
        case .failure(.duplicateKey): return .failure(.duplicateKey)
        case .failure: return .failure(.malformed)
        case .success(let parsed): value = parsed
        }
        guard case .object(let root) = value else { return .failure(.malformed) }
        var analysis = Analysis(root: root)
        if let member = root.member("experimental") {
            guard case .bool(let flag, let range) = member.value else { return .failure(.unexpectedType) }
            analysis.experimental = (value: flag, range: range)
        }
        if let member = root.member("extensions") {
            guard case .object(let extensions) = member.value else { return .failure(.unexpectedType) }
            analysis.extensions = extensions
            if let enabled = extensions.member("enabled") {
                guard case .bool(let flag, let range) = enabled.value else { return .failure(.unexpectedType) }
                analysis.enabled = (value: flag, range: range)
            }
            if let mode = extensions.member("mode") {
                guard case .string(let text, _) = mode.value, knownModes.contains(text) else {
                    return .failure(.unexpectedType)
                }
                analysis.mode = text
            }
            if let disabled = extensions.member("disabledExtensions") {
                guard case .array(let items, _) = disabled.value else { return .failure(.unexpectedType) }
                for item in items {
                    guard case .string = item else { return .failure(.unexpectedType) }
                }
                analysis.hasDisabledExtensions = !items.isEmpty
            }
        }
        return .success(analysis)
    }

    struct Edit {
        let range: Range<Int>
        let replacement: [UInt8]
    }

    /// The narrow byte edit turning both on, re-validated by parsing it again.
    static func enabledBytes(_ bytes: [UInt8], analysis: Analysis) -> Result<[UInt8], CopilotObserverSettingsProblem> {
        var edits: [Edit] = []
        var addedRootMember = false
        var addedExtensionsMember = false
        if !analysis.experimentalOn {
            if let experimental = analysis.experimental {
                edits.append(Edit(range: experimental.range, replacement: Array("true".utf8)))
            } else {
                edits.append(insertion(of: "experimental", into: analysis.root, bytes: bytes))
                addedRootMember = true
            }
        }
        if !analysis.extensionsOn {
            if let enabled = analysis.enabled {
                edits.append(Edit(range: enabled.range, replacement: Array("true".utf8)))
            } else if let extensions = analysis.extensions {
                // Legacy mode off: an explicit boolean wins; `mode` is kept.
                edits.append(insertion(of: "enabled", into: extensions, bytes: bytes))
                addedExtensionsMember = true
            } else {
                return .failure(.unexpectedType)
            }
        }
        var result = bytes
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            result.replaceSubrange(edit.range, with: edit.replacement)
        }
        // The result must parse, be on, and keep every other member.
        guard case .success(let after) = analyze(result), after.experimentalOn, after.extensionsOn,
              after.root.members.count == analysis.root.members.count + (addedRootMember ? 1 : 0),
              (after.extensions?.members.count ?? 0)
                == (analysis.extensions?.members.count ?? 0) + (addedExtensionsMember ? 1 : 0),
              after.hasDisabledExtensions == analysis.hasDisabledExtensions,
              after.mode == analysis.mode
        else { return .failure(.malformed) }
        return .success(result)
    }

    /// `"key": true` appended after the object's last member, reusing that
    /// member's separator and indentation (or right after `{` when empty).
    static func insertion(of key: String, into object: SettingsJSON.Object, bytes: [UInt8]) -> Edit {
        guard let last = object.members.last else {
            let entry = Array("\"\(key)\": true".utf8)
            let at = object.range.lowerBound + 1
            return Edit(range: at..<at, replacement: entry)
        }
        let leading = Array(bytes[last.leading])
        let separator: [UInt8] = leading.contains(0x0A) || leading.contains(0x0D) ? leading : [0x20]
        let colon = Array(bytes[last.keyRange.upperBound..<last.value.range.lowerBound])
        var entry: [UInt8] = [0x2C]
        entry += separator
        entry += Array("\"\(key)\"".utf8)
        entry += colon
        entry += Array("true".utf8)
        let at = last.value.range.upperBound
        return Edit(range: at..<at, replacement: entry)
    }
}

// MARK: - Strict, bounded JSON reader (ranges only; nothing is re-encoded)

/// RFC 8259 JSON over UTF-8 bytes with byte ranges for every value and
/// member, used only to locate the narrow edit above. Strict: no BOM,
/// comments, trailing commas, lone surrogates or trailing data; duplicate
/// keys (after unescaping) in any object are refused; nesting is bounded.
/// Numbers are validated but never converted, so their spelling is kept.
enum SettingsJSON {
    enum Failure: Error, Equatable {
        case malformed
        case duplicateKey
    }

    indirect enum Value {
        case object(Object)
        case array([Value], Range<Int>)
        case string(String, Range<Int>)
        case number(Range<Int>)
        case bool(Bool, Range<Int>)
        case null(Range<Int>)

        var range: Range<Int> {
            switch self {
            case .object(let object): return object.range
            case .array(_, let range), .string(_, let range), .number(let range), .bool(_, let range), .null(let range):
                return range
            }
        }
    }

    struct Member {
        let key: String
        /// The key including its quotes.
        let keyRange: Range<Int>
        /// Whitespace between the preceding `{` or `,` and the key.
        let leading: Range<Int>
        let value: Value
    }

    struct Object {
        let members: [Member]
        /// Including the braces.
        let range: Range<Int>

        func member(_ key: String) -> Member? { members.first { $0.key == key } }
    }

    static let maxDepth = 64

    static func parse(_ bytes: [UInt8]) -> Result<Value, Failure> {
        guard isUTF8WithoutBOM(bytes) else { return .failure(.malformed) }
        var reader = Reader(bytes: bytes)
        do {
            reader.skipWhitespace()
            let value = try reader.value(depth: 0)
            reader.skipWhitespace()
            guard reader.index == bytes.count else { return .failure(.malformed) }
            return .success(value)
        } catch let failure as Failure {
            return .failure(failure)
        } catch {
            return .failure(.malformed)
        }
    }

    /// Valid UTF-8 without a byte-order mark.
    static func isUTF8WithoutBOM(_ bytes: [UInt8]) -> Bool {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return false }
        var iterator = bytes.makeIterator()
        var decoder = UTF8()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var current: UInt8? { index < bytes.count ? bytes[index] : nil }

        mutating func skipWhitespace() {
            while let byte = current, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
        }

        mutating func expect(_ byte: UInt8) throws {
            guard current == byte else { throw Failure.malformed }
            index += 1
        }

        mutating func value(depth: Int) throws -> Value {
            guard depth <= SettingsJSON.maxDepth, let byte = current else { throw Failure.malformed }
            switch byte {
            case 0x7B: return .object(try object(depth: depth + 1))
            case 0x5B: return try array(depth: depth + 1)
            case 0x22:
                let start = index
                let text = try string()
                return .string(text, start..<index)
            case 0x74: return .bool(true, try literal("true"))
            case 0x66: return .bool(false, try literal("false"))
            case 0x6E: return .null(try literal("null"))
            case 0x2D, 0x30...0x39: return .number(try number())
            default: throw Failure.malformed
            }
        }

        mutating func literal(_ text: String) throws -> Range<Int> {
            let start = index
            for byte in text.utf8 { try expect(byte) }
            return start..<index
        }

        mutating func object(depth: Int) throws -> Object {
            let start = index
            try expect(0x7B)
            var members: [Member] = []
            var keys = Set<String>()
            var leadingStart = index
            skipWhitespace()
            if current == 0x7D {
                index += 1
                return Object(members: [], range: start..<index)
            }
            while true {
                let leading = leadingStart..<index
                guard current == 0x22 else { throw Failure.malformed }
                let keyStart = index
                let key = try string()
                let keyRange = keyStart..<index
                guard keys.insert(key).inserted else { throw Failure.duplicateKey }
                skipWhitespace()
                try expect(0x3A)
                skipWhitespace()
                let item = try value(depth: depth)
                members.append(Member(key: key, keyRange: keyRange, leading: leading, value: item))
                skipWhitespace()
                guard let byte = current else { throw Failure.malformed }
                index += 1
                if byte == 0x7D { return Object(members: members, range: start..<index) }
                guard byte == 0x2C else { throw Failure.malformed }
                leadingStart = index
                skipWhitespace()
            }
        }

        mutating func array(depth: Int) throws -> Value {
            let start = index
            try expect(0x5B)
            var items: [Value] = []
            skipWhitespace()
            if current == 0x5D {
                index += 1
                return .array([], start..<index)
            }
            while true {
                items.append(try value(depth: depth))
                skipWhitespace()
                guard let byte = current else { throw Failure.malformed }
                index += 1
                if byte == 0x5D { return .array(items, start..<index) }
                guard byte == 0x2C else { throw Failure.malformed }
                skipWhitespace()
            }
        }

        mutating func number() throws -> Range<Int> {
            let start = index
            if current == 0x2D { index += 1 }
            guard let first = current, (0x30...0x39).contains(first) else { throw Failure.malformed }
            index += 1
            if first != 0x30 { digits() }
            if current == 0x2E {
                index += 1
                guard digits() > 0 else { throw Failure.malformed }
            }
            if current == 0x65 || current == 0x45 {
                index += 1
                if current == 0x2B || current == 0x2D { index += 1 }
                guard digits() > 0 else { throw Failure.malformed }
            }
            return start..<index
        }

        @discardableResult
        mutating func digits() -> Int {
            let start = index
            while let byte = current, (0x30...0x39).contains(byte) { index += 1 }
            return index - start
        }

        /// Decodes one string (the input is already valid UTF-8).
        mutating func string() throws -> String {
            try expect(0x22)
            var out: [UInt8] = []
            while true {
                guard let byte = current else { throw Failure.malformed }
                index += 1
                switch byte {
                case 0x22:
                    return String(decoding: out, as: UTF8.self)
                case 0x5C:
                    guard let escape = current else { throw Failure.malformed }
                    index += 1
                    switch escape {
                    case 0x22, 0x5C, 0x2F: out.append(escape)
                    case 0x62: out.append(0x08)
                    case 0x66: out.append(0x0C)
                    case 0x6E: out.append(0x0A)
                    case 0x72: out.append(0x0D)
                    case 0x74: out.append(0x09)
                    case 0x75:
                        var scalar = try hex4()
                        if (0xD800...0xDBFF).contains(scalar) {
                            guard current == 0x5C, index + 1 < bytes.count, bytes[index + 1] == 0x75 else {
                                throw Failure.malformed
                            }
                            index += 2
                            let low = try hex4()
                            guard (0xDC00...0xDFFF).contains(low) else { throw Failure.malformed }
                            scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                        } else if (0xDC00...0xDFFF).contains(scalar) {
                            throw Failure.malformed
                        }
                        guard let unicode = Unicode.Scalar(scalar) else { throw Failure.malformed }
                        out.append(contentsOf: Array(String(Character(unicode)).utf8))
                    default:
                        throw Failure.malformed
                    }
                case 0x00...0x1F:
                    throw Failure.malformed
                default:
                    out.append(byte)
                }
            }
        }

        mutating func hex4() throws -> UInt32 {
            guard index + 4 <= bytes.count else { throw Failure.malformed }
            var value: UInt32 = 0
            for _ in 0..<4 {
                let byte = bytes[index]
                let digit: UInt32
                switch byte {
                case 0x30...0x39: digit = UInt32(byte - 0x30)
                case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
                case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
                default: throw Failure.malformed
                }
                value = value << 4 | digit
                index += 1
            }
            return value
        }
    }
}
