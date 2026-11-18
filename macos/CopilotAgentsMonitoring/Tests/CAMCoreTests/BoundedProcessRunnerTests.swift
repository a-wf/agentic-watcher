import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class BoundedProcessRunnerTests: XCTestCase {
    private let command = RTKDiagnosticsService.command(for: rtkIdentity(), homeDirectory: "/synthetic-home")

    private func runner(_ launcher: RTKTestLauncher, timeout: TimeInterval = 1,
                        stdout: Int = 4 << 20, stderr: Int = 64 << 10) -> BoundedProcessRunner {
        BoundedProcessRunner(launcher: launcher, limits: BoundedProcessLimits(
            timeout: timeout, maxStdoutBytes: stdout, maxStderrBytes: stderr, terminationGrace: 0.03
        ))
    }

    func testDefaultProductionBounds() {
        let limits = BoundedProcessLimits()
        XCTAssertEqual(limits.timeout, 5)
        XCTAssertEqual(limits.maxStdoutBytes, 4 * 1024 * 1024)
        XCTAssertEqual(limits.maxStderrBytes, 64 * 1024)
        XCTAssertEqual(limits.terminationGrace, 1)
    }

    func testConcurrentPipesLargerThanPipeCapacityDrainWithoutDeadlockAndIgnoreStderrContent() async {
        let output = Data(repeating: 0x41, count: 256 << 10)
        let errors = Data(repeating: 0x42, count: 64 << 10)
        let launcher = RTKTestLauncher { child in
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async { child.writeStdout(output); group.leave() }
            group.enter()
            DispatchQueue.global().async { child.writeStderr(errors); group.leave() }
            group.notify(queue: .global()) { child.exit() }
        }
        let result = await runner(launcher, timeout: 3).run(command)
        XCTAssertEqual(result, .succeeded(stdout: output))
        XCTAssertEqual(launcher.commands.read(), [command])
        XCTAssertEqual(launcher.children.read().first?.terminations, 0)
    }

    func testExactStdoutLimitAcceptedAndOneExtraByteRejected() async {
        for extra in [0, 1] {
            let output = Data(repeating: 0x41, count: (4 << 20) + extra)
            let launcher = RTKTestLauncher { child in
                DispatchQueue.global().async { child.complete(stdout: output) }
            }
            let result = await runner(launcher, timeout: 3).run(command)
            XCTAssertEqual(result, extra == 0 ? .succeeded(stdout: output) : .stdoutTooLarge)
        }
    }

    func testStderrOneByteOverLimitFailsWithoutReturningEitherOutput() async {
        let launcher = RTKTestLauncher { child in
            DispatchQueue.global().async {
                child.complete(stdout: Data("SYNTHETIC_PRIVATE_STDOUT".utf8),
                               stderr: Data(repeating: 0x45, count: (64 << 10) + 1))
            }
        }
        let result = await runner(launcher).run(command)
        XCTAssertEqual(result, .stderrTooLarge)
    }

    func testNonzeroExitAndSignalNeverExposeBufferedOutput() async {
        for (exit, expected) in [(BoundedProcessExit.exited(23), BoundedProcessOutcome.exitStatus(23)),
                                 (.signaled(SIGABRT), .signaled(SIGABRT))] {
            let launcher = RTKTestLauncher { child in
                DispatchQueue.global().async {
                    child.complete(stdout: Data("SYNTHETIC_PRIVATE_STDOUT".utf8),
                                   stderr: Data("SYNTHETIC_PRIVATE_STDERR".utf8), exit: exit)
                }
            }
            let result = await runner(launcher).run(command)
            XCTAssertEqual(result, expected)
        }
    }

    func testEOFAloneDoesNotCompleteBeforeChildExit() async throws {
        let launched = expectation(description: "synthetic launched")
        let completions = RTKLocked<[BoundedProcessOutcome]>([])
        let done = expectation(description: "completed")
        done.assertForOverFulfill = true
        let launcher = RTKTestLauncher { child in child.closePipes(); launched.fulfill() }
        let run = runner(launcher).start(command) { result in
            completions.change { $0.append(result) }
            done.fulfill()
        }
        await fulfillment(of: [launched], timeout: 1)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(completions.read().count, 0)
        launcher.children.read().first?.exit()
        await fulfillment(of: [done], timeout: 1)
        run.cancel() // No second completion after success.
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(completions.read(), [.succeeded(stdout: Data())])
    }

    func testExitWithPipeHeldOpenTimesOutWithoutSignallingReapedChild() async throws {
        let launcher = RTKTestLauncher { child in child.exit(closePipes: false) }
        let start = Date()
        let result = await runner(launcher, timeout: 0.08).run(command)
        XCTAssertEqual(result, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        try await Task.sleep(nanoseconds: 60_000_000)
        let child = try XCTUnwrap(launcher.children.read().first)
        XCTAssertEqual(child.terminations, 0)
        XCTAssertEqual(child.forceKills, 0)
        child.closePipes()
    }

    func testTimeoutCompletesOnceAndEscalatesOnlyUnreapedHandleAfterGrace() async throws {
        let done = expectation(description: "timeout once")
        done.assertForOverFulfill = true
        let outcomes = RTKLocked<[BoundedProcessOutcome]>([])
        let launcher = RTKTestLauncher { $0.ignoreTermination() }
        let run = runner(launcher, timeout: 0.06).start(command) { outcome in
            outcomes.change { $0.append(outcome) }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 1)
        let child = try XCTUnwrap(launcher.children.read().first)
        XCTAssertEqual(child.terminations, 1)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(child.forceKills, 1)
        run.cancel()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(outcomes.read(), [.timedOut])
    }

    func testCancellationTerminatesOnceAndDoesNotKillAfterReapOrCompleteAgain() async throws {
        let launched = expectation(description: "held synthetic child")
        let done = expectation(description: "cancel once")
        done.assertForOverFulfill = true
        let outcomes = RTKLocked<[BoundedProcessOutcome]>([])
        let launcher = RTKTestLauncher { _ in launched.fulfill() }
        let run = runner(launcher, timeout: 0.2).start(command) { outcome in
            outcomes.change { $0.append(outcome) }
            done.fulfill()
        }
        await fulfillment(of: [launched], timeout: 1)
        run.cancel()
        run.cancel()
        await fulfillment(of: [done], timeout: 1)
        try await Task.sleep(nanoseconds: 250_000_000)
        let child = try XCTUnwrap(launcher.children.read().first)
        XCTAssertEqual(child.terminations, 1)
        XCTAssertEqual(child.forceKills, 0)
        XCTAssertEqual(outcomes.read(), [.cancelled])
    }

    func testAsyncPrecancelLaunchesNothing() async {
        let launcher = RTKTestLauncher()
        let runner = runner(launcher)
        let command = command
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await runner.run(command)
        }
        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(launcher.commands.read().isEmpty)
    }

    func testAsyncMidflightCancellationReachesOwnedHandle() async {
        let launched = expectation(description: "launched")
        let launcher = RTKTestLauncher { _ in launched.fulfill() }
        let runner = runner(launcher)
        let command = command
        let task = Task { await runner.run(command) }
        await fulfillment(of: [launched], timeout: 1)
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(launcher.children.read().first?.terminations, 1)
    }

    func testLaunchFailureCompletesOnceEvenIfCancelledAndDeadlineElapses() async throws {
        let done = expectation(description: "launch failure")
        done.assertForOverFulfill = true
        let results = RTKLocked<[BoundedProcessOutcome]>([])
        let launcher = RTKTestLauncher(failLaunch: true)
        let run = runner(launcher, timeout: 0.05).start(command) { outcome in
            results.change { $0.append(outcome) }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 1)
        run.cancel()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(results.read(), [.launchFailed])
        XCTAssertEqual(launcher.commands.read().count, 1)
        XCTAssertTrue(launcher.children.read().isEmpty)
    }

    func testFoundationLauncherUsesOnlySyntheticChildWithExactEnvironmentCwdArgumentsAndNullStdin() async throws {
        let home = try SyntheticHome(createRoots: false)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = home.path("owned-synthetic-process")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        // A libc-only child observes the actual exec environment, before
        // Foundation can add its own __CF_USER_TEXT_ENCODING on startup.
        compiler.arguments = ["clang", "-Wall", "-Wextra", "-Werror", package.appendingPathComponent(
            "Tests/AppSourceHarness/RTKSyntheticChild.c"
        ).path, "-o", binary.path]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)
        guard compiler.terminationStatus == 0 else { return }
        let command = RTKDiagnosticsService.command(
            for: rtkIdentity(path: binary.path), homeDirectory: home.url.path
        )
        let result = await BoundedProcessRunner().run(command)
        guard case .succeeded(let bytes) = result else { return XCTFail("Synthetic child failed: \(result)") }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(object["environment"] as? [String: String], [
            "HOME": home.url.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"
        ])
        XCTAssertEqual(object["arguments"] as? [String], ["gain", "--all", "--format", "json"])
        XCTAssertEqual(object["cwd"] as? String, "/")
        XCTAssertEqual(object["stdinEOF"] as? Bool, true)
    }
}
