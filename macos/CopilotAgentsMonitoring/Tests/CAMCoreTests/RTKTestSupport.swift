import Darwin
import Foundation
@testable import CAMCore

// Synthetic process boundary only: never resolves or launches a real RTK.
final class RTKLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { lock.lock(); defer { lock.unlock() }; return value }
    @discardableResult
    func change<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

func rtkFixture(_ summary: String =
    """
    "total_commands":7,"total_input":4001,"total_output":1000,
    "total_saved":3001,"avg_savings_pct":75.00625
    """
) -> Data {
    Data("{\"summary\":{\(summary)},\"daily\":[],\"weekly\":[],\"monthly\":[]}".utf8)
}

func rtkIdentity(path: String = "/synthetic-only/rtk", inode: UInt64 = 10) -> RTKExecutableIdentity {
    RTKExecutableIdentity(
        requestedPath: path, resolvedPath: path, device: 1, inode: inode, size: 20,
        modifiedNanos: 30, changeNanos: 40, ownerUID: UInt32(getuid()), mode: 0o100700
    )
}

final class RTKTestLauncher: BoundedProcessLaunching, @unchecked Sendable {
    let commands = RTKLocked<[BoundedProcessCommand]>([])
    let children = RTKLocked<[RTKTestChild]>([])
    let failLaunch: Bool
    let onLaunch: @Sendable (RTKTestChild) -> Void

    init(failLaunch: Bool = false, onLaunch: @escaping @Sendable (RTKTestChild) -> Void = { _ in }) {
        self.failLaunch = failLaunch
        self.onLaunch = onLaunch
    }

    func launch(
        _ command: BoundedProcessCommand, stdout: FileHandle, stderr: FileHandle,
        onExit: @escaping @Sendable (BoundedProcessExit) -> Void
    ) throws -> BoundedProcessHandle {
        commands.change { $0.append(command) }
        if failLaunch { throw NSError(domain: "Synthetic-only launch failure", code: 1) }
        let child = RTKTestChild(stdout: stdout.fileDescriptor, stderr: stderr.fileDescriptor, onExit: onExit)
        children.change { $0.append(child) }
        onLaunch(child)
        return child
    }
}

final class RTKTestChild: BoundedProcessHandle, @unchecked Sendable {
    private struct State {
        var stdout: Int32
        var stderr: Int32
        var exited = false
        var ignoresTermination = false
        var terminations = 0
        var forceKills = 0
    }
    private let state: RTKLocked<State>
    private let onExit: @Sendable (BoundedProcessExit) -> Void

    init(stdout: Int32, stderr: Int32, onExit: @escaping @Sendable (BoundedProcessExit) -> Void) {
        let out = dup(stdout)
        let err = dup(stderr)
        precondition(out >= 0 && err >= 0)
        // A simulated writer must get EPIPE, never SIGPIPE in the test host.
        for fd in [out, err] {
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        state = RTKLocked(State(stdout: out, stderr: err))
        self.onExit = onExit
    }

    var terminations: Int { state.read().terminations }
    var forceKills: Int { state.read().forceKills }
    func ignoreTermination() { state.change { $0.ignoresTermination = true } }

    func writeStdout(_ data: Data) { writeAll(data, stdout: true) }
    func writeStderr(_ data: Data) { writeAll(data, stdout: false) }

    private func writeAll(_ data: Data, stdout: Bool) {
        // Own a duplicate while writing: cancellation can close the child's
        // original ends without racing descriptor reuse in this test host.
        let fd = state.change { value -> Int32 in
            let original = stdout ? value.stdout : value.stderr
            return original >= 0 ? dup(original) : -1
        }
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        defer { close(fd) }
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count > 0 { offset += count }
                else if count < 0 && errno == EINTR { continue }
                else { break }
            }
        }
    }

    func closePipes() {
        let descriptors = state.change { value -> [Int32] in
            let result = [value.stdout, value.stderr]
            value.stdout = -1
            value.stderr = -1
            return result
        }
        for fd in descriptors where fd >= 0 { close(fd) }
    }

    func exit(_ outcome: BoundedProcessExit = .exited(0), closePipes: Bool = true) {
        if closePipes { self.closePipes() }
        let notify = state.change { value -> Bool in
            guard !value.exited else { return false }
            value.exited = true
            return true
        }
        if notify { onExit(outcome) }
    }

    func complete(stdout: Data = rtkFixture(), stderr: Data = Data(), exit: BoundedProcessExit = .exited(0)) {
        writeStdout(stdout)
        writeStderr(stderr)
        self.exit(exit)
    }

    func terminate() {
        let ignore = state.change { value -> Bool in
            value.terminations += 1
            return value.ignoresTermination
        }
        if !ignore { exit(.signaled(SIGTERM)) }
    }

    func forceKill() {
        state.change { $0.forceKills += 1 }
        exit(.signaled(SIGKILL))
    }

    deinit { closePipes() }
}
