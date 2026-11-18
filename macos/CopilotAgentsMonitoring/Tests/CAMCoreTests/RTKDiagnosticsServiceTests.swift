import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class RTKDiagnosticsServiceTests: XCTestCase {
    func testLiveApprovedRTKRefreshesTwiceWithBoundedProductionService() async throws {
        guard ProcessInfo.processInfo.environment["CAM_RTK_LIVE_TEST"] == "1" else {
            throw XCTSkip("Real RTK execution requires explicit CAM_RTK_LIVE_TEST=1 consent.")
        }
        // Explicit opt-in only: RTK can create/migrate its own database.
        // Never open that database or retain/print raw process output here.
        let path = "/usr/local/bin/rtk"
        let expectedTarget = "/usr/local/Cellar/rtk/1.2.0/bin/rtk"
        let expectedHash = "47c618411c33b25b714ad5e145508d63989e18c6eeff2c34a243714f4bd0e934"
        func checkedIdentity(_ stage: String) -> RTKExecutableIdentity? {
            switch RTKExecutableValidator.validate(path: path) {
            case .success(let identity):
                print("RTK live \(stage): device=\(identity.device) inode=\(identity.inode) " +
                      "size=\(identity.size) mtime_ns=\(identity.modifiedNanos) ctime_ns=\(identity.changeNanos) " +
                      "uid=\(identity.ownerUID) mode=\(identity.mode)")
                guard identity.resolvedPath == expectedTarget else {
                    XCTFail("The authorized RTK resolved path changed; no further refresh is permitted.")
                    return nil
                }
                return identity
            case .failure(let reason):
                XCTFail("RTK live \(stage) validation failed: \(reason.displayText). No further refresh is permitted.")
                return nil
            }
        }
        guard let approved = checkedIdentity("before hashing") else { return }
        // Hash only the authorized executable, not any RTK configuration/history.
        let digest = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: approved.resolvedPath)))
            .map { String(format: "%02x", $0) }.joined()
        guard digest == expectedHash else {
            return XCTFail("The authorized RTK SHA256 changed; no refresh is permitted.")
        }
        print("RTK live verified SHA256: \(digest)")
        let service = RTKDiagnosticsService() // Actual default runner, limits, home, environment and clock.
        var latest: RTKGainSnapshot?
        var successfulReads = 0
        for attempt in 1...2 { // At most two sequential launches; never retry a failure.
            guard let before = checkedIdentity("before refresh \(attempt)") else { return }
            guard before == approved else {
                return XCTFail("RTK executable metadata changed before refresh \(attempt); approval is not renewed.")
            }
            let startedAt = Date()
            let result = await service.refresh(approved: approved) // Reuse exactly the first identity.
            let completedAt = Date()
            let after = checkedIdentity("after refresh \(attempt)")
            guard case .success(let snapshot) = result else {
                if case .failure(let error) = result {
                    XCTFail("RTK live refresh \(attempt) failed: \(error.message) No retry will be made.")
                }
                return
            }
            guard let after else { return }
            guard after == approved else {
                return XCTFail("RTK executable metadata drifted during refresh \(attempt); no further refresh is permitted.")
            }
            let summary = snapshot.summary
            let counts = [summary.commandsTracked, summary.estimatedInputTokens,
                          summary.estimatedOutputTokens, summary.estimatedSavedTokens]
                + (summary.oversizedExcluded.map { [$0] } ?? [])
            let validCounts = counts.allSatisfy { (0...Int64(9_007_199_254_740_992)).contains($0) }
            let validPercent = summary.averageSavingsPercent.map {
                $0.isFinite && (0...100).contains($0)
            } ?? true
            guard validCounts && validPercent else {
                return XCTFail("RTK live summary has invalid decoded scalars; no retry will be made.")
            }
            guard snapshot.executable == approved,
                  snapshot.readAt.timeIntervalSince1970.isFinite,
                  snapshot.readAt >= startedAt, snapshot.readAt <= completedAt else {
                return XCTFail("RTK live snapshot does not match this approved read; no retry will be made.")
            }
            if let previous = latest {
                // Retained totals may change in other terminals. Fresh read
                // timestamps, not equal global numbers, distinguish replacement.
                guard snapshot.readAt > previous.readAt else {
                    return XCTFail("The second RTK refresh reused an old read timestamp.")
                }
            }
            latest = snapshot
            successfulReads += 1
            print("RTK live refresh \(attempt): decoded summary valid; fresh readAt=\(snapshot.readAt.timeIntervalSince1970); identity unchanged.")
        }
        XCTAssertEqual(successfulReads, 2, "Both sequential production-service reads must succeed.")
    }

    private func service(
        _ launcher: RTKTestLauncher, home: String? = "/synthetic-home",
        identity: RTKExecutableIdentity = rtkIdentity(),
        limits: BoundedProcessLimits = BoundedProcessLimits(timeout: 1),
        validate: (@Sendable (String) -> Result<RTKExecutableIdentity, RTKExecutableRejection>)? = nil
    ) -> RTKDiagnosticsService {
        RTKDiagnosticsService(
            runner: BoundedProcessRunner(launcher: launcher, limits: limits),
            homeDirectory: home, validate: validate ?? { _ in .success(identity) },
            now: { Date(timeIntervalSince1970: 12345) }
        )
    }

    func testConstructionNeverLaunchesAndExplicitRefreshUsesExactApprovedCommandAndClock() async throws {
        let validations = RTKLocked<[String]>([])
        let identity = rtkIdentity()
        let launcher = RTKTestLauncher { child in
            DispatchQueue.global().async { child.complete() }
        }
        let service = service(launcher, validate: { path in
            validations.change { $0.append(path) }
            return .success(identity)
        })
        XCTAssertTrue(launcher.commands.read().isEmpty)
        XCTAssertTrue(validations.read().isEmpty)
        let snapshot = try await service.refresh(approved: identity).get()
        XCTAssertEqual(snapshot.summary, try RTKGainDecoder.decode(rtkFixture()))
        XCTAssertEqual(snapshot.readAt, Date(timeIntervalSince1970: 12345))
        XCTAssertEqual(snapshot.executable, identity)
        let command = try XCTUnwrap(launcher.commands.read().first)
        XCTAssertEqual(command.executableURL.path, identity.resolvedPath)
        XCTAssertEqual(command.arguments, ["gain", "--all", "--format", "json"])
        XCTAssertEqual(command.currentDirectoryURL.path, "/")
        XCTAssertEqual(command.environment, [
            "HOME": "/synthetic-home", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"
        ])
        XCTAssertNil(command.environment["RTK_DB_PATH"])
        XCTAssertEqual(validations.read(), [identity.requestedPath])
    }

    func testMissingOrRelativeHomeFailsBeforeValidationAndLaunch() async {
        for home in [nil, "", "relative"] as [String?] {
            let launcher = RTKTestLauncher()
            let service = service(launcher, home: home, validate: { _ in
                XCTFail("Invalid home must not proceed to executable validation")
                return .success(rtkIdentity())
            })
            let result = await service.refresh(approved: rtkIdentity())
            XCTAssertEqual(result, .failure(.homeUnavailable))
            XCTAssertTrue(launcher.commands.read().isEmpty)
        }
    }

    func testUnavailableExecutableFailsClosedWithoutLaunching() async {
        for reason in [RTKExecutableRejection.notFound, .writableByOthers, .unsafeDirectory, .notExecutable] {
            let launcher = RTKTestLauncher()
            let service = service(launcher, validate: { _ in .failure(reason) })
            let result = await service.refresh(approved: rtkIdentity())
            XCTAssertEqual(result, .failure(.executableUnavailable(reason)))
            XCTAssertTrue(launcher.commands.read().isEmpty)
        }
    }

    func testEveryIdentityComponentIsApprovalBoundAndChangedIdentityNeverLaunches() async {
        let approved = rtkIdentity()
        func changed(path: String? = nil, resolved: String? = nil, device: Int64? = nil,
                     inode: UInt64? = nil, size: Int64? = nil, mtime: Int64? = nil,
                     ctime: Int64? = nil, uid: UInt32? = nil, mode: UInt16? = nil) -> RTKExecutableIdentity {
            RTKExecutableIdentity(
                requestedPath: path ?? approved.requestedPath, resolvedPath: resolved ?? approved.resolvedPath,
                device: device ?? approved.device, inode: inode ?? approved.inode, size: size ?? approved.size,
                modifiedNanos: mtime ?? approved.modifiedNanos, changeNanos: ctime ?? approved.changeNanos,
                ownerUID: uid ?? approved.ownerUID, mode: mode ?? approved.mode
            )
        }
        for current in [
            changed(path: "/changed"), changed(resolved: "/other-target"), changed(device: 2), changed(inode: 11),
            changed(size: 21), changed(mtime: 31), changed(ctime: 41), changed(uid: approved.ownerUID &+ 1),
            changed(mode: 0o100500)
        ] {
            let launcher = RTKTestLauncher()
            let service = service(launcher, identity: current)
            let result = await service.refresh(approved: approved)
            XCTAssertEqual(result, .failure(.executableChanged))
            XCTAssertTrue(launcher.commands.read().isEmpty)
        }
    }

    func testIdentityRevalidatedBeforeEachRunAndNoRetryAfterMutation() async throws {
        let approved = rtkIdentity()
        let identity = RTKLocked(approved)
        let validations = RTKLocked(0)
        let launcher = RTKTestLauncher { child in DispatchQueue.global().async { child.complete() } }
        let service = service(launcher, validate: { _ in
            validations.change { $0 += 1 }
            return .success(identity.read())
        })
        _ = try await service.refresh(approved: approved).get()
        identity.change { $0 = rtkIdentity(inode: 999) }
        let result = await service.refresh(approved: approved)
        XCTAssertEqual(result, .failure(.executableChanged))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(validations.read(), 2)
        XCTAssertEqual(launcher.commands.read().count, 1)
    }

    func testConcurrentRefreshFailsSingleFlightAndSubsequentExplicitRefreshWorks() async throws {
        let launched = expectation(description: "held first request")
        let calls = RTKLocked(0)
        let launcher = RTKTestLauncher { _ in
            if calls.change({ $0 += 1; return $0 }) == 1 { launched.fulfill() }
        }
        let service = service(launcher)
        let first = Task { await service.refresh(approved: rtkIdentity()) }
        await fulfillment(of: [launched], timeout: 1)
        let second = await service.refresh(approved: rtkIdentity())
        XCTAssertEqual(second, .failure(.alreadyRunning))
        XCTAssertEqual(launcher.commands.read().count, 1)
        launcher.children.read().first?.complete()
        _ = try await first.value.get()
        let next = Task { await service.refresh(approved: rtkIdentity()) }
        // Wait on a deterministic recorded launch, not any real child.
        let deadline = Date().addingTimeInterval(1)
        while launcher.children.read().count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(launcher.children.read().count, 2)
        launcher.children.read().last?.complete()
        _ = try await next.value.get()
    }

    func testCancellationReleasesSingleFlightAndPrecancelDoesNotValidateOrLaunch() async throws {
        let launched = expectation(description: "held cancellable request")
        let calls = RTKLocked(0)
        let launcher = RTKTestLauncher { _ in
            if calls.change({ $0 += 1; return $0 }) == 1 { launched.fulfill() }
        }
        let service = service(launcher)
        let task = Task { await service.refresh(approved: rtkIdentity()) }
        await fulfillment(of: [launched], timeout: 1)
        task.cancel()
        let cancelled = await task.value
        XCTAssertEqual(cancelled, .failure(.cancelled))
        XCTAssertEqual(launcher.children.read().first?.terminations, 1)
        let precancel = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.refresh(approved: rtkIdentity())
        }
        let result = await precancel.value
        XCTAssertEqual(result, .failure(.cancelled))
        XCTAssertEqual(launcher.commands.read().count, 1)
        let retry = Task { await service.refresh(approved: rtkIdentity()) }
        let deadline = Date().addingTimeInterval(1)
        while launcher.children.read().count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        launcher.children.read().last?.complete()
        _ = try await retry.value.get()
    }

    func testRunErrorsMapToFixedContentFreeFailuresWithoutAutomaticRetry() async throws {
        let cases: [(RTKDiagnosticsError, Bool, @Sendable (RTKTestChild) -> Void)] = [
            (.launchFailed, true, { _ in }),
            (.exitStatus(17), false, { $0.complete(exit: .exited(17)) }),
            (.terminatedBySignal(SIGABRT), false, { $0.complete(exit: .signaled(SIGABRT)) }),
            (.invalidOutput(.notJSON), false, { $0.complete(stdout: Data("SYNTHETIC_PRIVATE_OUTPUT".utf8)) }),
            (.invalidOutput(.missingSummary), false, { $0.complete(stdout: Data("{}".utf8)) }),
            (.invalidOutput(.empty), false, { $0.complete(stdout: Data()) }),
            (.outputTooLarge, false, { $0.complete(stdout: Data(repeating: 0x41, count: 1025)) }),
            (.errorOutputTooLarge, false, { $0.complete(stderr: Data(repeating: 0x45, count: 1025)) }),
            (.timedOut, false, { _ in })
        ]
        for (expected, fails, action) in cases {
            let launcher = RTKTestLauncher(failLaunch: fails) { child in
                DispatchQueue.global().async { action(child) }
            }
            let service = service(launcher, limits: BoundedProcessLimits(
                timeout: 0.1, maxStdoutBytes: 1024, maxStderrBytes: 1024, terminationGrace: 0.02
            ))
            let result = await service.refresh(approved: rtkIdentity())
            XCTAssertEqual(result, .failure(expected))
            XCTAssertFalse(expected.message.contains("SYNTHETIC_PRIVATE"))
            try await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertEqual(launcher.commands.read().count, 1, "No automatic retry for \(expected)")
        }
    }
}
