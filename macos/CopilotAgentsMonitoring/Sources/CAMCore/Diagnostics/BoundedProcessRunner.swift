import Darwin
import Foundation

/// One external command for `BoundedProcessRunner`: a fixed absolute
/// executable and argument vector (no shell), an explicit environment (the
/// app's environment is never inherited) and an explicit working directory.
public struct BoundedProcessCommand: Sendable, Equatable {
    public let executableURL: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let currentDirectoryURL: URL

    public init(executableURL: URL, arguments: [String], environment: [String: String], currentDirectoryURL: URL) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.currentDirectoryURL = currentDirectoryURL
    }
}

public struct BoundedProcessLimits: Sendable, Equatable {
    /// Wall-clock bound from launch until the child has exited and both
    /// pipes reached EOF.
    public var timeout: TimeInterval
    public var maxStdoutBytes: Int
    /// stderr is drained and counted only; its content is never kept.
    public var maxStderrBytes: Int
    /// After SIGTERM, how long the owned child may take to exit before it
    /// alone (never its process group or anything by name) gets SIGKILL.
    public var terminationGrace: TimeInterval

    public init(
        timeout: TimeInterval = 5,
        maxStdoutBytes: Int = 4 << 20,
        maxStderrBytes: Int = 64 << 10,
        terminationGrace: TimeInterval = 1
    ) {
        self.timeout = timeout
        self.maxStdoutBytes = maxStdoutBytes
        self.maxStderrBytes = maxStderrBytes
        self.terminationGrace = terminationGrace
    }
}

/// How a launched child ended (reported once it has been reaped).
public enum BoundedProcessExit: Sendable, Equatable {
    case exited(Int32)
    case signaled(Int32)
}

/// The single outcome of a run. Only `.succeeded` carries data: the
/// complete stdout (≤ `maxStdoutBytes`) of a child that exited with status 0
/// and closed both pipes. stderr content is never retained or reported.
public enum BoundedProcessOutcome: Sendable, Equatable {
    case succeeded(stdout: Data)
    case exitStatus(Int32)
    case signaled(Int32)
    /// The executable could not be started (missing, not executable, wrong
    /// architecture without Rosetta, pipe creation failed, ...).
    case launchFailed
    /// Not finished (exit + EOF on both pipes) within `timeout`; also when
    /// a descendant keeps a pipe open after the child exited.
    case timedOut
    case stdoutTooLarge
    case stderrTooLarge
    case readFailed
    case cancelled
}

/// The launched child as seen by the runner. Implementations signal exactly
/// the child they started, by its own PID, and only while it has not been
/// reaped.
public protocol BoundedProcessHandle: AnyObject, Sendable {
    /// SIGTERM to the child if still running.
    func terminate()
    /// SIGKILL to the child if still running (after the grace period only).
    func forceKill()
}

/// Test seam for process creation. `launch` starts the command with stdin
/// from `/dev/null` and the given write ends as stdout/stderr, and returns
/// once started (or throws). The write handles are valid only until `launch`
/// returns (the runner then closes its copies); a fake that writes later must
/// `dup` them. `onExit` must be called exactly once, from any queue, after
/// the child has ended (never when `launch` throws).
public protocol BoundedProcessLaunching: Sendable {
    func launch(
        _ command: BoundedProcessCommand,
        stdout: FileHandle,
        stderr: FileHandle,
        onExit: @escaping @Sendable (BoundedProcessExit) -> Void
    ) throws -> BoundedProcessHandle
}

/// Production launcher: Foundation `Process` with an explicit executable
/// URL, arguments, environment and working directory (no shell, no `PATH`
/// lookup).
public struct FoundationProcessLauncher: BoundedProcessLaunching {
    public init() {}

    public func launch(
        _ command: BoundedProcessCommand,
        stdout: FileHandle,
        stderr: FileHandle,
        onExit: @escaping @Sendable (BoundedProcessExit) -> Void
    ) throws -> BoundedProcessHandle {
        let process = Process()
        process.executableURL = command.executableURL
        process.arguments = command.arguments
        process.environment = command.environment
        process.currentDirectoryURL = command.currentDirectoryURL
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        let handle = FoundationProcessHandle(process)
        process.terminationHandler = { finished in
            let exit: BoundedProcessExit = finished.terminationReason == .uncaughtSignal
                ? .signaled(finished.terminationStatus)
                : .exited(finished.terminationStatus)
            handle.markReaped()
            onExit(exit)
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            handle.markReaped()
            throw error
        }
        return handle
    }
}

/// Signals only the `Process` it wraps, only while Foundation still reports
/// it running (not yet reaped, so its PID cannot have been reused). The
/// reference is dropped once the child is reaped.
final class FoundationProcessHandle: BoundedProcessHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?

    init(_ process: Process) {
        self.process = process
    }

    func markReaped() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    func terminate() {
        lock.lock()
        defer { lock.unlock() }
        guard let process, process.isRunning else { return }
        process.terminate()
    }

    func forceKill() {
        lock.lock()
        defer { lock.unlock() }
        guard let process, process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        _ = Darwin.kill(pid, SIGKILL)
    }
}

/// Runs one external command with hard bounds and completes exactly once.
///
/// - stdout and stderr are drained concurrently through non-blocking pipes
///   with dispatch read sources (no thread ever blocks in `read`); stdout is
///   buffered up to `maxStdoutBytes`, stderr is only counted up to
///   `maxStderrBytes`.
/// - Success requires exit status 0 and EOF on both pipes within `timeout`.
/// - Timeout, overflow, read failure or `cancel()` finishes the run at
///   once: the read ends are closed (a writer then gets EPIPE/SIGPIPE), the
///   owned child gets SIGTERM and, if it has not exited after
///   `terminationGrace`, SIGKILL — the child's own PID only, never a process
///   group or anything found by name.
/// - Limitation: descendants the child spawned are not tracked or signalled
///   (containing them would need a sandbox or helper). The run still
///   finishes on time if one holds a pipe open.
public final class BoundedProcessRunner: Sendable {
    private let launcher: BoundedProcessLaunching
    public let limits: BoundedProcessLimits

    public init(launcher: BoundedProcessLaunching = FoundationProcessLauncher(), limits: BoundedProcessLimits = BoundedProcessLimits()) {
        self.launcher = launcher
        self.limits = limits
    }

    /// Starts `command`; `completion` is called exactly once, on a background
    /// queue. The returned run can be cancelled.
    @discardableResult
    public func start(
        _ command: BoundedProcessCommand,
        completion: @escaping @Sendable (BoundedProcessOutcome) -> Void
    ) -> BoundedProcessRun {
        let run = BoundedProcessRun(limits: limits, completion: completion)
        run.begin(command, launcher: launcher)
        return run
    }

    /// Async form. Cancelling the calling task cancels the run (a task
    /// already cancelled launches nothing).
    public func run(_ command: BoundedProcessCommand) async -> BoundedProcessOutcome {
        let box = CancellationBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<BoundedProcessOutcome, Never>) in
                guard !box.isCancelled else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                let run = self.start(command) { continuation.resume(returning: $0) }
                box.attach(run)
            }
        } onCancel: {
            box.cancel()
        }
    }
}

private final class CancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var run: BoundedProcessRun?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ run: BoundedProcessRun) {
        lock.lock()
        if cancelled {
            lock.unlock()
            run.cancel()
            return
        }
        self.run = run
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let run = self.run
        lock.unlock()
        run?.cancel()
    }
}

/// One run's state. Every transition happens on its private serial queue.
public final class BoundedProcessRun: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CAMCore.BoundedProcessRun", qos: .utility)
    private let limits: BoundedProcessLimits
    private let cancelLock = NSLock()
    private var cancelRequested = false

    // Queue-confined.
    private var completion: (@Sendable (BoundedProcessOutcome) -> Void)?
    private var finished = false
    private var handle: BoundedProcessHandle?
    private var exit: BoundedProcessExit?
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var stdoutEOF = false
    private var stderrEOF = false
    private var stdout = Data()
    private var stderrBytes = 0
    private var chunk = [UInt8](repeating: 0, count: 64 << 10)

    init(limits: BoundedProcessLimits, completion: @escaping @Sendable (BoundedProcessOutcome) -> Void) {
        self.limits = limits
        self.completion = completion
    }

    /// Finishes the run as `.cancelled` (no effect once finished). A run
    /// cancelled before it launched never launches.
    public func cancel() {
        cancelLock.lock()
        cancelRequested = true
        cancelLock.unlock()
        queue.async { self.finish(.cancelled) }
    }

    private var isCancelRequested: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelRequested
    }

    fileprivate func begin(_ command: BoundedProcessCommand, launcher: BoundedProcessLaunching) {
        queue.async { self.launch(command, launcher: launcher) }
    }

    private func launch(_ command: BoundedProcessCommand, launcher: BoundedProcessLaunching) {
        guard !finished else { return }
        guard !isCancelRequested else {
            finish(.cancelled)
            return
        }
        guard let out = Self.makePipe() else {
            finish(.launchFailed)
            return
        }
        guard let err = Self.makePipe() else {
            close(out.read)
            close(out.write)
            finish(.launchFailed)
            return
        }
        let outWrite = FileHandle(fileDescriptor: out.write, closeOnDealloc: false)
        let errWrite = FileHandle(fileDescriptor: err.write, closeOnDealloc: false)
        do {
            handle = try launcher.launch(command, stdout: outWrite, stderr: errWrite) { exit in
                self.queue.async { self.childEnded(exit) }
            }
        } catch {
            close(out.read)
            close(out.write)
            close(err.read)
            close(err.write)
            finish(.launchFailed)
            return
        }
        // The child holds its own copies; ours must go so EOF can arrive.
        close(out.write)
        close(err.write)
        stdoutSource = makeSource(fd: out.read, isStdout: true)
        stderrSource = makeSource(fd: err.read, isStdout: false)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + limits.timeout)
        timer.setEventHandler { self.finish(.timedOut) }
        self.timer = timer
        timer.resume()
    }

    private func makeSource(fd: Int32, isStdout: Bool) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { self.drain(fd: fd, isStdout: isStdout) }
        // The only close of a read end, exactly once, after the source stops.
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func drain(fd: Int32, isStdout: Bool) {
        while !finished {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                if isStdout {
                    guard stdout.count + count <= limits.maxStdoutBytes else {
                        finish(.stdoutTooLarge)
                        return
                    }
                    stdout.append(contentsOf: chunk[0..<count])
                } else {
                    stderrBytes += count
                    guard stderrBytes <= limits.maxStderrBytes else {
                        finish(.stderrTooLarge)
                        return
                    }
                }
            } else if count == 0 {
                if isStdout {
                    stdoutEOF = true
                    stdoutSource?.cancel()
                    stdoutSource = nil
                } else {
                    stderrEOF = true
                    stderrSource?.cancel()
                    stderrSource = nil
                }
                completeIfDone()
                return
            } else {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK { return }
                finish(.readFailed)
                return
            }
        }
    }

    private func childEnded(_ exit: BoundedProcessExit) {
        guard self.exit == nil else { return }
        self.exit = exit
        // Reaped: nothing left to signal.
        handle = nil
        completeIfDone()
    }

    private func completeIfDone() {
        guard !finished, stdoutEOF, stderrEOF, let exit else { return }
        switch exit {
        case .exited(0): finish(.succeeded(stdout: stdout))
        case .exited(let status): finish(.exitStatus(status))
        case .signaled(let signal): finish(.signaled(signal))
        }
    }

    private func finish(_ outcome: BoundedProcessOutcome) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        timer = nil
        stdoutSource?.cancel()
        stdoutSource = nil
        stderrSource?.cancel()
        stderrSource = nil
        stdout = Data()
        if exit == nil, let handle {
            handle.terminate()
            queue.asyncAfter(deadline: .now() + limits.terminationGrace) {
                guard self.exit == nil else { return }
                self.handle?.forceKill()
            }
        }
        let completion = self.completion
        self.completion = nil
        DispatchQueue.global(qos: .utility).async { completion?(outcome) }
    }

    /// Close-on-exec pipe; the read end is non-blocking.
    private static func makePipe() -> (read: Int32, write: Int32)? {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        let flags = fcntl(fds[0], F_GETFL)
        guard flags >= 0, fcntl(fds[0], F_SETFL, flags | O_NONBLOCK) == 0 else {
            close(fds[0])
            close(fds[1])
            return nil
        }
        return (fds[0], fds[1])
    }
}
