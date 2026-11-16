import Darwin
import Foundation

/// The two approved source families. Apart from these, only the exact
/// saved-names file `~/.copilot-sessions` is read (see
/// `SourceRoots.openSavedSessionNames()` and `SavedSessionNamesReader`).
public enum SourceKind: String, Sendable, CaseIterable, Hashable, Codable {
    /// `~/.copilot/session-state/<session>/events.jsonl` (immediate session
    /// directories only). The same guarded root also permits the dedicated
    /// memory-only title reader to read only `<session>/workspace.yaml`
    /// (root `name`, then root `summary`; nothing else is extracted).
    case sessionEvents = "session-events"
    /// `~/.copilot/otel/copilot-otel-*.jsonl` (immediate files only).
    case otel = "otel"

    public var displayName: String {
        switch self {
        case .sessionEvents: return "Session event logs"
        case .otel: return "OpenTelemetry files"
        }
    }

    /// Path shown to the user. Uses `~` and never an absolute path.
    public var displayRoot: String {
        switch self {
        case .sessionEvents: return "~/.copilot/session-state/"
        case .otel: return "~/.copilot/otel/"
        }
    }

    var rootComponent: String {
        switch self {
        case .sessionEvents: return "session-state"
        case .otel: return "otel"
        }
    }
}

public enum RootStatus: Error, Sendable, Equatable {
    case available
    case missing
    case rejected(SourceRejection)
    case homeUnavailable

    public var displayText: String {
        switch self {
        case .available: return "available"
        case .missing: return "not present"
        case .rejected(let reason): return "refused: \(reason.displayText)"
        case .homeUnavailable: return "home directory unavailable"
        }
    }
}

/// Resolves the approved roots from the account home directory.
///
/// The home directory comes from the user database (`getpwuid`), not `$HOME`,
/// so an environment override cannot widen the roots. `.copilot` and the root
/// directory itself are opened with `O_NOFOLLOW`; a symlink at either
/// component is refused. Ancestors of the home directory are not inspected.
struct SourceRoots: Sendable {
    static let copilotDirectoryName = ".copilot"
    /// The single approved file directly in the home directory.
    static let savedSessionNamesFileName = ".copilot-sessions"

    /// Absolute anchor standing in for the home directory. `nil` when the user
    /// database has no usable entry.
    let homeDirectory: String?

    /// Internal seam: tests pass a disposable directory standing in for home.
    init(homeDirectory: String?) {
        if let homeDirectory, homeDirectory.hasPrefix("/") {
            self.homeDirectory = homeDirectory
        } else {
            self.homeDirectory = nil
        }
    }

    static func currentUser() -> SourceRoots {
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else {
            return SourceRoots(homeDirectory: nil)
        }
        return SourceRoots(homeDirectory: String(cString: dir))
    }

    func open(_ kind: SourceKind) -> Result<FileDescriptor, RootStatus> {
        guard let homeDirectory else { return .failure(.homeUnavailable) }
        let home: FileDescriptor
        switch SecureFS.openAnchorDirectory(homeDirectory) {
        case .success(let fd): home = fd
        case .failure: return .failure(.homeUnavailable)
        }
        let copilot: FileDescriptor
        switch SecureFS.openDirectory(in: home, name: Self.copilotDirectoryName, fixedName: true) {
        case .success(let fd): copilot = fd
        case .failure(.notFound): return .failure(.missing)
        case .failure(let reason): return .failure(.rejected(reason))
        }
        switch SecureFS.openDirectory(in: copilot, name: kind.rootComponent, fixedName: true) {
        case .success(let fd): return .success(fd)
        case .failure(.notFound): return .failure(.missing)
        case .failure(let reason): return .failure(.rejected(reason))
        }
    }

    /// Opens exactly `~/.copilot-sessions` (the copilot-s toolkit's saved
    /// session-name cache) read-only: `home → file` with `O_NOFOLLOW`, regular
    /// single-link file only, identity re-checked on the descriptor. Nothing
    /// else in the home directory is opened or listed, and nothing is written.
    func openSavedSessionNames() -> Result<(FileDescriptor, FileStat), SavedNamesStatus> {
        guard let homeDirectory else { return .failure(.homeUnavailable) }
        let home: FileDescriptor
        switch SecureFS.openAnchorDirectory(homeDirectory) {
        case .success(let fd): home = fd
        case .failure: return .failure(.homeUnavailable)
        }
        switch SecureFS.openRegularFile(in: home, name: Self.savedSessionNamesFileName, fixedName: true) {
        case .success(let opened): return .success(opened)
        case .failure(.notFound): return .failure(.notPresent)
        case .failure(let reason): return .failure(.refused(reason))
        }
    }

    /// Path handed to FSEvents purely as a change signal. Event paths are
    /// ignored; every read still goes through `open(_:)`.
    func watchPath(for kind: SourceKind) -> String? {
        guard let homeDirectory else { return nil }
        return ((homeDirectory as NSString)
            .appendingPathComponent(Self.copilotDirectoryName) as NSString)
            .appendingPathComponent(kind.rootComponent)
    }
}
