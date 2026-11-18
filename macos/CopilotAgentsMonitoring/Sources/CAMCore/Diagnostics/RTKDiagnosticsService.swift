import Foundation

/// One successful read of RTK's global gain summary. Held in memory only
/// (never persisted or logged).
public struct RTKGainSnapshot: Sendable, Equatable {
    public let summary: RTKGainSummary
    /// When the summary was read successfully. This is not a report period
    /// or an activity date: the summary covers RTK's retained history.
    public let readAt: Date
    /// The approved executable that produced it.
    public let executable: RTKExecutableIdentity

    public init(summary: RTKGainSummary, readAt: Date, executable: RTKExecutableIdentity) {
        self.summary = summary
        self.readAt = readAt
        self.executable = executable
    }
}

/// Why an RTK refresh produced no new snapshot. Messages are fixed text:
/// no RTK stdout/stderr content, environment or command output is exposed.
public enum RTKDiagnosticsError: Error, Sendable, Equatable {
    case alreadyRunning
    case homeUnavailable
    /// The approved path no longer validates (missing, unsafe, ...).
    case executableUnavailable(RTKExecutableRejection)
    /// The approved path now resolves to a different or modified file; it
    /// was not run (approval is required again).
    case executableChanged
    case launchFailed
    case timedOut
    case outputTooLarge
    case errorOutputTooLarge
    case readFailed
    case exitStatus(Int32)
    case terminatedBySignal(Int32)
    case invalidOutput(RTKGainDecodeError)
    case cancelled

    public var message: String {
        switch self {
        case .alreadyRunning: return "An RTK refresh is already running."
        case .homeUnavailable: return "Your home folder could not be determined, so RTK was not run."
        case .executableUnavailable(let reason): return "The RTK executable is unavailable (\(reason.displayText)); it was not run."
        case .executableChanged: return "The RTK executable changed since you approved it; it was not run. Review and approve it again."
        case .launchFailed: return "RTK could not be started (for an Intel-only build on Apple silicon, Rosetta may be required)."
        case .timedOut: return "RTK did not finish within \(Int(BoundedProcessLimits().timeout)) seconds and was stopped."
        case .outputTooLarge: return "RTK's output exceeded the size limit; it was stopped and nothing was read."
        case .errorOutputTooLarge: return "RTK wrote too much diagnostic output; it was stopped and nothing was read."
        case .readFailed: return "RTK's output could not be read."
        case .exitStatus(let status): return "RTK exited with status \(status); its output was not used."
        case .terminatedBySignal(let signal): return "RTK was terminated by signal \(signal)."
        case .invalidOutput(let error): return error.message
        case .cancelled: return "RTK refresh cancelled."
        }
    }
}

/// Runs RTK's JSON gain export once per explicit request, isolated from the
/// collector (its own actor and runner; never on the ingestion/accounting
/// queue, never automatic, no retries).
///
/// - Command: the approved identity's resolved absolute path with the fixed
///   arguments `gain --all --format json` (no shell, no `PATH` lookup),
///   working directory `/`, and an explicit minimal environment: `HOME`
///   (from the user database, so RTK finds its default config and history
///   database), a fixed system `PATH` and `LC_ALL=C`. Nothing is inherited
///   from the app (notably no `RTK_DB_PATH` or other `RTK_*` variables).
///   RTK's own config may still select another database location.
/// - Before launch the approved path is validated again and must match the
///   approved identity exactly; otherwise it fails closed (nothing runs).
///   A swap between that check and `exec` cannot be fully excluded.
/// - Not read-only: RTK may create, migrate or modify its history database
///   (and run its own startup logic). This service never reads that
///   database or RTK files directly and makes no network request itself.
/// - Output: bounded by `BoundedProcessRunner` (5 s, 4 MiB stdout, 64 KiB
///   stderr counted only); stdout is decoded by `RTKGainDecoder` and the
///   bytes are discarded immediately.
public actor RTKDiagnosticsService {
    public static let arguments = ["gain", "--all", "--format", "json"]
    public static let workingDirectory = URL(fileURLWithPath: "/", isDirectory: true)
    public static let searchPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    private let runner: BoundedProcessRunner
    /// Account home from the user database (not `$HOME`); the child's `HOME`.
    public nonisolated let homeDirectory: String?
    /// "Find RTK" locations (fixed list under the user-database home).
    public nonisolated let defaultCandidates: [String]
    private let validate: @Sendable (String) -> Result<RTKExecutableIdentity, RTKExecutableRejection>
    private let now: @Sendable () -> Date
    private var running = false

    public init() {
        self.init(
            runner: BoundedProcessRunner(),
            homeDirectory: SourceRoots.currentUser().homeDirectory,
            validate: { RTKExecutableValidator.validate(path: $0) },
            now: { Date() }
        )
    }

    /// Test seam: a runner with a fake `BoundedProcessLaunching`, a
    /// disposable home, a synthetic validator and clock.
    init(
        runner: BoundedProcessRunner,
        homeDirectory: String?,
        validate: @escaping @Sendable (String) -> Result<RTKExecutableIdentity, RTKExecutableRejection>,
        now: @escaping @Sendable () -> Date
    ) {
        self.runner = runner
        self.homeDirectory = homeDirectory
        self.defaultCandidates = RTKExecutableValidator.defaultCandidates(homeDirectory: homeDirectory)
        self.validate = validate
        self.now = now
    }

    /// The exact, complete child environment.
    public static func environment(homeDirectory: String) -> [String: String] {
        ["HOME": homeDirectory, "PATH": searchPath, "LC_ALL": "C"]
    }

    public static func command(for identity: RTKExecutableIdentity, homeDirectory: String) -> BoundedProcessCommand {
        BoundedProcessCommand(
            executableURL: URL(fileURLWithPath: identity.resolvedPath, isDirectory: false),
            arguments: arguments,
            environment: environment(homeDirectory: homeDirectory),
            currentDirectoryURL: workingDirectory
        )
    }

    /// One run for `approved` (single flight: a concurrent call fails with
    /// `.alreadyRunning` without launching). Cancelling the calling task
    /// stops the child.
    public func refresh(approved: RTKExecutableIdentity) async -> Result<RTKGainSnapshot, RTKDiagnosticsError> {
        guard !running else { return .failure(.alreadyRunning) }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard let homeDirectory, homeDirectory.hasPrefix("/") else { return .failure(.homeUnavailable) }
        switch validate(approved.requestedPath) {
        case .failure(let reason):
            return .failure(.executableUnavailable(reason))
        case .success(let current):
            guard current == approved else { return .failure(.executableChanged) }
        }
        running = true
        defer { running = false }
        let outcome = await runner.run(Self.command(for: approved, homeDirectory: homeDirectory))
        switch outcome {
        case .succeeded(let stdout):
            do {
                let summary = try RTKGainDecoder.decode(stdout)
                return .success(RTKGainSnapshot(summary: summary, readAt: now(), executable: approved))
            } catch let error as RTKGainDecodeError {
                return .failure(.invalidOutput(error))
            } catch {
                return .failure(.invalidOutput(.notJSON))
            }
        case .exitStatus(let status): return .failure(.exitStatus(status))
        case .signaled(let signal): return .failure(.terminatedBySignal(signal))
        case .launchFailed: return .failure(.launchFailed)
        case .timedOut: return .failure(.timedOut)
        case .stdoutTooLarge: return .failure(.outputTooLarge)
        case .stderrTooLarge: return .failure(.errorOutputTooLarge)
        case .readFailed: return .failure(.readFailed)
        case .cancelled: return .failure(.cancelled)
        }
    }
}
