import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class CopilotObserverDeploymentTests: XCTestCase {
    func testFreshDefaultPlacementLeavesCopilotSettingsAndOtherExtensionsAlone() throws {
        let host = try fixture()
        try directory(host.home, mode: 0o750)
        try directory(host.extensions, mode: 0o755)
        let other = host.extensions.appendingPathComponent("unrelated")
        try directory(other, mode: 0o750)
        let settings = host.home.appendingPathComponent("config.json")
        let approvals = host.home.appendingPathComponent("extension-approvals.json")
        let sibling = other.appendingPathComponent("extension.mjs")
        let sentinels = [settings: Data(#"{"experimental":false}"#.utf8),
                         approvals: Data(#"{"trustedFolders":[],"allowedExtensions":[]}"#.utf8),
                         sibling: Data("// independent extension".utf8)]
        for (path, data) in sentinels {
            try data.write(to: path)
            XCTAssertEqual(chmod(path.path, 0o640), 0)
        }

        let status = host.deployer().run(.automatic)
        XCTAssertEqual(status.state, .installed)
        XCTAssertEqual(status.homeSource, .standard)
        XCTAssertEqual(status.targetDisplay, "~/.copilot/extensions/agentic-watcher-observer")
        XCTAssertEqual(status.bundledRevision, 1)
        XCTAssertEqual(status.installedRevision, 1)
        XCTAssertTrue(status.canRemove)
        XCTAssertFalse(status.canUpdate)
        try assertCopy(host.target, matches: host.contents(revision: 1))
        let installed = try diskStat(host.target)
        let records = try Data(contentsOf: host.state)
        let receipt = try XCTUnwrap(try host.records().receipts[host.home.path])
        XCTAssertEqual(receipt.status, .installed)
        XCTAssertEqual(receipt.copy, try host.snapshot(at: host.target, revision: 1))
        XCTAssertEqual(receipt.copy.directoryMode, 0o700)
        XCTAssertEqual(receipt.copy.fileModes, host.contents(revision: 1).mapValues { _ in 0o600 })
        XCTAssertEqual(try names(host.staging), [])
        XCTAssertEqual(try mode(host.state), 0o600)
        XCTAssertEqual(try mode(host.store), 0o700)
        XCTAssertEqual(try mode(host.target), 0o700)

        XCTAssertEqual(host.deployer().run(.automatic), status)
        XCTAssertEqual(try diskStat(host.target).st_ino, installed.st_ino)
        XCTAssertEqual(try Data(contentsOf: host.state), records)
        XCTAssertEqual(try names(host.home), ["config.json", "extension-approvals.json", "extensions"])
        XCTAssertEqual(try names(host.extensions), ["agentic-watcher-observer", "unrelated"])
        XCTAssertEqual(try names(host.appData), ["CopilotObserver"], "Placement cannot create or run a native feed")
        XCTAssertEqual(try mode(host.home), 0o750)
        XCTAssertEqual(try mode(host.extensions), 0o755)
        XCTAssertEqual(try mode(other), 0o750)
        for (path, data) in sentinels {
            XCTAssertEqual(try Data(contentsOf: path), data)
            XCTAssertEqual(try mode(path), 0o640)
        }
    }

    func testUnbundledAndInvalidPayloadsMakeNoWrites() throws {
        let host = try fixture()
        try directory(host.home)
        for action in [CopilotObserverDeployer.Action.automatic, .install, .chooseHome(host.home.path)] {
            XCTAssertEqual(host.deployer(bundled: false).run(action).state, .notBundled)
            XCTAssertEqual(host.deployer(revision: 2).run(action).state, .notBundled)
        }
        let feedWriter = host.payload(1).appendingPathComponent("feed-writer.mjs")
        let original = try Data(contentsOf: feedWriter)
        try Data("tampered".utf8).write(to: feedWriter)
        XCTAssertEqual(host.deployer().run(.automatic).state, .payloadInvalid)
        try original.write(to: feedWriter)
        try FileManager.default.removeItem(at: feedWriter)
        let outside = host.root.appendingPathComponent("outside.mjs")
        try original.write(to: outside)
        try FileManager.default.createSymbolicLink(at: feedWriter, withDestinationURL: outside)
        XCTAssertEqual(host.deployer().run(.install).state, .payloadInvalid)
        XCTAssertEqual(try names(host.home), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.appData.path))
    }

    func testManualCopiesIncludingByteIdenticalCopiesAreNotAdoptedOrTouched() throws {
        let host = try fixture()
        try directory(host.home)
        try directory(host.extensions)
        try host.writeCopy(at: host.target, revision: 1)
        try host.writePayload(2)
        let original = try diskStat(host.target).st_ino
        let extensionFile = host.target.appendingPathComponent("extension.mjs")
        for contents in [host.contents(revision: 1), ["extension.mjs": Data("// foreign".utf8)]] {
            try XCTUnwrap(contents["extension.mjs"]).write(to: extensionFile)
            var allFiles = host.contents(revision: 1)
            allFiles["extension.mjs"] = contents["extension.mjs"]
            for action in [CopilotObserverDeployer.Action.automatic, .install, .update, .remove] {
                let result = host.deployer(revision: action == .update ? 2 : 1).run(action)
                XCTAssertEqual(result.state, .userManaged, "\(action)")
                XCTAssertFalse(result.canRemove || result.canUpdate)
                XCTAssertNil(result.installedRevision)
                XCTAssertEqual(try diskStat(host.target).st_ino, original)
                try assertCopy(host.target, matches: allFiles)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.state.path), "Unowned copies get no receipt")
    }

    func testEditedAndByteIdenticalReplacementManagedCopiesAreRefused() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(2)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let original = try host.snapshot(at: host.target, revision: 1)
        let priorReceipt = try Data(contentsOf: host.state)
        let extensionFile = host.target.appendingPathComponent("extension.mjs")
        let edited = Data("// user edited".utf8)
        try edited.write(to: extensionFile)
        for action in [CopilotObserverDeployer.Action.update, .remove] {
            XCTAssertEqual(host.deployer(revision: 2).run(action).state, .modified)
            XCTAssertEqual(try Data(contentsOf: extensionFile), edited)
        }
        let backup = host.root.appendingPathComponent("old-managed")
        try FileManager.default.moveItem(at: host.target, to: backup)
        try host.writeCopy(at: host.target, revision: 1)
        XCTAssertNotEqual(try host.snapshot(at: host.target, revision: 1).identity, original.identity)
        XCTAssertEqual(host.deployer(revision: 2).run(.update).state, .modified)
        XCTAssertEqual(host.deployer(revision: 2).run(.remove).state, .modified)
        try assertCopy(host.target, matches: host.contents(revision: 1))
        XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("extension.mjs")), edited)
        XCTAssertEqual(try Data(contentsOf: host.state), priorReceipt)
    }

    func testDeletionRequiresExplicitRestoreAndOptOutDoesNotRemoveAnInstalledCopy() throws {
        let host = try fixture()
        try directory(host.home)
        XCTAssertEqual(host.deployer().run(.setAutomaticSetup(false)).state, .optedOut)
        XCTAssertFalse(host.deployer().run(.automatic).automaticSetup)
        XCTAssertEqual(try names(host.home), [])
        let installed = host.deployer().run(.install)
        XCTAssertEqual(installed.state, .installed)
        XCTAssertFalse(installed.automaticSetup, "One-time install must not re-enable automatic setup")
        XCTAssertEqual(try mode(host.extensions), 0o700)
        XCTAssertEqual(host.deployer().run(.setAutomaticSetup(true)).state, .installed)
        XCTAssertEqual(host.deployer().run(.setAutomaticSetup(false)).state, .installed)
        XCTAssertEqual(host.deployer().run(.setAutomaticSetup(true)).state, .installed)

        try FileManager.default.removeItem(at: host.target)
        for _ in 0..<2 {
            let result = host.deployer().run(.automatic)
            XCTAssertEqual(result.state, .deletedByUser)
            XCTAssertTrue(result.canInstall)
            XCTAssertFalse(result.canRemove)
            XCTAssertEqual(try names(host.extensions), [])
        }
        XCTAssertEqual(try host.records().receipts[host.home.path]?.status, .deletedByUser)
        XCTAssertEqual(host.deployer().run(.install).state, .installed)
        try assertCopy(host.target, matches: host.contents(revision: 1))
    }

    func testOnlyExplicitUpgradeReplacesManagedBytesAndRemovalStaysRemoved() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(2)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let first = try diskStat(host.target).st_ino
        let revisionOne = try host.snapshot(at: host.target, revision: 1)
        let revisionOneEntries = try entryIdentities(in: host.target)
        let upgrade = host.deployer(revision: 2)
        let offer = upgrade.run(.automatic)
        XCTAssertEqual(offer.state, .updateAvailable)
        XCTAssertTrue(offer.canUpdate)
        XCTAssertEqual(offer.installedRevision, 1)
        try assertCopy(host.target, matches: host.contents(revision: 1))
        XCTAssertEqual(try diskStat(host.target).st_ino, first)

        let updated = upgrade.run(.update)
        XCTAssertEqual(updated.installedRevision, 2)
        XCTAssertEqual(updated.keptCopies, 1)
        XCTAssertNotEqual(try diskStat(host.target).st_ino, first)
        try assertCopy(host.target, matches: host.contents(revision: 2))
        let upgraded = try host.snapshot(at: host.target, revision: 2)
        let updatedEntries = try entryIdentities(in: host.target)
        let retiredOld = try assertRetired(host, copy: revisionOne)
        XCTAssertEqual(try entryIdentities(in: retiredOld), revisionOneEntries)
        XCTAssertEqual(try names(host.staging), [retiredOld.lastPathComponent])
        XCTAssertEqual(host.deployer().run(.update).state, .newerInstalled)
        try assertCopy(host.target, matches: host.contents(revision: 2))

        let removed = host.deployer().run(.remove)
        XCTAssertEqual(removed.state, .removed)
        XCTAssertNil(removed.installedRevision, "No revision is installed after removal")
        XCTAssertEqual(removed.keptCopies, 2)
        XCTAssertTrue(removed.canInstall)
        XCTAssertEqual(upgrade.run(.automatic).state, .removed)
        XCTAssertEqual(try host.records().receipts[host.home.path]?.status, .removed)
        XCTAssertEqual(try names(host.extensions), [])
        let retiredUpdate = try assertRetired(host, copy: upgraded)
        XCTAssertEqual(try entryIdentities(in: retiredUpdate), updatedEntries)
        XCTAssertEqual(try names(host.staging), [retiredOld.lastPathComponent, retiredUpdate.lastPathComponent])
    }

    func testRetirementUsesOpenStagingDescriptorAfterStagingParentReplacement() throws {
        let host = try fixture()
        try directory(host.home)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let store = try XCTUnwrap(CopilotObserverDeployer.Store.open(appData: host.appData, uid: getuid()))
        let stage = "stage-" + String(repeating: "1", count: 32)
        let original = try host.snapshot(at: host.target, revision: 1)
        let originalFiles = try entryIdentities(in: host.target)
        try FileManager.default.moveItem(at: host.target, to: host.staging.appendingPathComponent(stage))

        // Deterministic descriptor-level substitution, not a timed deployment race.
        let originalStore = host.root.appendingPathComponent("moved-store")
        let unrelatedStore = host.root.appendingPathComponent("unrelated-store")
        let unrelatedStaging = unrelatedStore.appendingPathComponent("staging")
        try directory(unrelatedStore)
        try directory(unrelatedStaging)
        let foreign = unrelatedStaging.appendingPathComponent(stage)
        try host.writeCopy(at: foreign, revision: 2)
        let foreignBefore = try host.snapshot(at: foreign, revision: 2)
        let foreignFiles = try entryIdentities(in: foreign)
        try FileManager.default.moveItem(at: host.store, to: originalStore)
        try FileManager.default.createSymbolicLink(at: host.store, withDestinationURL: unrelatedStore)

        store.retire(stage)
        let actualStaging = originalStore.appendingPathComponent("staging")
        let retired = try assertRetired(host, copy: original, in: actualStaging)
        XCTAssertEqual(try names(actualStaging), [retired.lastPathComponent])
        XCTAssertEqual(try entryIdentities(in: retired), originalFiles)
        XCTAssertEqual(try names(unrelatedStaging), [stage])
        XCTAssertEqual(try host.snapshot(at: foreign, revision: 2), foreignBefore)
        XCTAssertEqual(try entryIdentities(in: foreign), foreignFiles)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: host.store.path), unrelatedStore.path)
    }

    func testManagedCopyWithWritableFolderOrFileIsNeverChanged() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(2)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let stateBefore = try Data(contentsOf: host.state)
        let file = host.target.appendingPathComponent("extension.mjs")
        let originalFile = try diskStat(file)
        for item in [host.target, file] {
            let originalMode = try mode(item)
            for unsafeBit: mode_t in [0o020, 0o002] {
                let unsafeMode = originalMode | unsafeBit
                XCTAssertEqual(chmod(item.path, unsafeMode), 0)
                let unsafeCopy = try host.snapshot(at: host.target, revision: 1)
                for action in [CopilotObserverDeployer.Action.update, .remove] {
                    let result = host.deployer(revision: 2).run(action)
                    XCTAssertEqual(result.state, .modified, "\(item.lastPathComponent) \(unsafeMode) \(action)")
                    XCTAssertFalse(result.canUpdate || result.canRemove)
                    XCTAssertNil(result.installedRevision)
                    XCTAssertEqual(try host.snapshot(at: host.target, revision: 1), unsafeCopy)
                    XCTAssertEqual(try diskStat(file).st_ino, originalFile.st_ino)
                    XCTAssertEqual(try mode(item), unsafeMode)
                    XCTAssertEqual(try Data(contentsOf: host.state), stateBefore)
                    XCTAssertEqual(try names(host.staging), [])
                }
            }
            XCTAssertEqual(chmod(item.path, originalMode), 0)
        }
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
    }

    func testModeOnlyChangesToReadPermissionsAndLegacyReceiptsRefuseUpdateAndRemove() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(2)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let upgrade = host.deployer(revision: 2)
        let original = try host.snapshot(at: host.target, revision: 1)
        let files = try entryIdentities(in: host.target)
        let file = host.target.appendingPathComponent("extension.mjs")
        let originalRecords = try Data(contentsOf: host.state)

        let changes: [(URL, mode_t, mode_t)] = [(file, 0o600, 0o644), (host.target, 0o700, 0o755)]
        for (path, oldMode, newMode) in changes {
            XCTAssertEqual(try mode(path), oldMode)
            XCTAssertEqual(chmod(path.path, newMode), 0)
            let chmodOnly = try host.snapshot(at: host.target, revision: 1)
            XCTAssertEqual(chmodOnly.identity, original.identity)
            XCTAssertEqual(chmodOnly.files, original.files)
            for action in [CopilotObserverDeployer.Action.update, .remove] {
                let refused = upgrade.run(action)
                XCTAssertEqual(refused.state, .modified)
                XCTAssertFalse(refused.canUpdate || refused.canRemove)
                XCTAssertEqual(try host.snapshot(at: host.target, revision: 1), chmodOnly)
                XCTAssertEqual(try entryIdentities(in: host.target), files)
                XCTAssertEqual(try mode(path), newMode)
                XCTAssertEqual(try Data(contentsOf: host.state), originalRecords)
                XCTAssertEqual(try names(host.staging), [])
            }
            XCTAssertEqual(chmod(path.path, oldMode), 0)
            XCTAssertEqual(upgrade.run(.automatic).state, .updateAvailable)
        }

        var records = try host.records()
        records.receipts[host.home.path]?.copy.directoryMode = nil
        records.receipts[host.home.path]?.copy.fileModes = nil
        try host.writeRecords(records)
        let legacy = try Data(contentsOf: host.state)
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("fileModes"))
        for action in [CopilotObserverDeployer.Action.automatic, .update, .remove] {
            let refused = upgrade.run(action)
            XCTAssertEqual(refused.state, .modified, "Legacy receipts do not prove current permissions")
            XCTAssertFalse(refused.canUpdate || refused.canRemove)
            XCTAssertEqual(try host.snapshot(at: host.target, revision: 1), original)
            XCTAssertEqual(try entryIdentities(in: host.target), files)
            XCTAssertEqual(try Data(contentsOf: host.state), legacy)
            XCTAssertEqual(try names(host.staging), [])
        }
    }

    func testInstallAndAutomaticNeverDowngradeAfterRemovalOrDeletion() throws {
        for removedThroughApp in [true, false] {
            let host = try fixture()
            try directory(host.home)
            try host.writePayload(2)
            let newer = host.deployer(revision: 2)
            XCTAssertEqual(newer.run(.automatic).state, .installed)
            let revisionTwo = try host.snapshot(at: host.target, revision: 2)
            if removedThroughApp {
                XCTAssertEqual(newer.run(.remove).state, .removed)
            } else {
                try FileManager.default.removeItem(at: host.target)
            }
            let older = host.deployer()
            let actions: [CopilotObserverDeployer.Action] = removedThroughApp ? [.automatic, .install] : [.install, .automatic]
            for action in actions {
                let blocked = older.run(action)
                XCTAssertEqual(blocked.state, .downgradeBlocked, "\(action)")
                XCTAssertEqual(blocked.bundledRevision, 1)
                XCTAssertEqual(blocked.recordedRevision, 2)
                XCTAssertNil(blocked.installedRevision)
                XCTAssertFalse(blocked.canInstall || blocked.canRemove || blocked.canUpdate)
                XCTAssertEqual(try names(host.extensions), [])
                let receipt = try XCTUnwrap(try host.records().receipts[host.home.path])
                XCTAssertEqual(receipt.status, removedThroughApp ? .removed : .deletedByUser)
                XCTAssertEqual(receipt.copy, revisionTwo)
            }
            XCTAssertEqual(newer.run(.install).installedRevision, 2)
            try assertCopy(host.target, matches: host.contents(revision: 2))
        }
    }

    func testKeptCapRefusesFreshPlacementWithoutCreatingExtensionsOrRecords() throws {
        let retired = (0..<16).map { "removed-\($0)" }
        let mixed = (0..<14).map { "kept-\($0)" } +
            ["stage-" + String(repeating: "2", count: 32), "agentic-watcher-observer-revision-1-orphan"]
        let overListingLimit = (0..<65).map { "stage-orphan-\($0)" }
        for (entries, visibleCount) in [(retired, 16), (mixed, 16), (overListingLimit, 64)] {
            let host = try fixture()
            let deployer = host.deployer()
            XCTAssertEqual(deployer.run(.automatic).state, .homeMissing)
            try directory(host.home)
            let kept = try host.seedStaging(entries)
            for action in [CopilotObserverDeployer.Action.automatic, .install] {
                let result = deployer.run(action)
                XCTAssertEqual(result.state, .failed(.tooManyKept))
                XCTAssertEqual(result.keptCopies, visibleCount)
                XCTAssertTrue(result.canRetry)
                XCTAssertNil(result.installedRevision)
                XCTAssertEqual(try names(host.home), [], "\(action) at the cap must not create even an empty extensions folder")
                XCTAssertFalse(FileManager.default.fileExists(atPath: host.state.path))
                XCTAssertEqual(try host.stagingSnapshots(), kept)
            }
        }
    }

    func testFailedStagingListingCountsAsFullWithoutChangingEntries() throws {
        let host = try fixture()
        let store = try XCTUnwrap(CopilotObserverDeployer.Store.open(appData: host.appData, uid: getuid()))
        let kept = try host.seedStaging(["kept-original"])
        XCTAssertEqual(store.leftoverCount(), 1)

        // Make only this Store's descriptor unlistable. Passing a missing or
        // unreadable pathname to run() would exit before the listing code.
        let marker = host.root.appendingPathComponent("not-a-directory")
        let bytes = Data("leave me alone".utf8)
        try bytes.write(to: marker)
        let original = try identityText(at: marker)
        let descriptor = open(marker.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        XCTAssertEqual(dup2(descriptor, store.staging.raw), store.staging.raw)
        XCTAssertTrue(SecureFS.listNames(in: store.staging, limit: 64).failed)
        XCTAssertEqual(store.leftoverCount(), 64)
        XCTAssertEqual(try host.stagingSnapshots(), kept)
        XCTAssertEqual(try identityText(at: marker), original)
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.state.path))
    }

    func testKeptCapRefusesUpdateWithoutChangingCopiesAndStillAllowsRemoval() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(2)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let installed = try host.snapshot(at: host.target, revision: 1)
        let installedFiles = try entryIdentities(in: host.target)
        let otherHome = host.root.appendingPathComponent("other-cli-home")
        try directory(otherHome)
        let older = host.deployer(environment: otherHome.path)
        for count in 1...16 {
            XCTAssertEqual(older.run(.install).state, .installed)
            let previous = try host.snapshot(at: host.target(in: otherHome), revision: 1)
            let result = older.run(.remove)
            XCTAssertEqual(result.state, .removed)
            XCTAssertEqual(result.keptCopies, count)
            _ = try assertRetired(host, copy: previous)
        }
        let kept = try host.stagingSnapshots()
        XCTAssertEqual(kept.count, 16)
        XCTAssertTrue(kept.keys.allSatisfy { $0.hasPrefix("removed-") })
        let records = try Data(contentsOf: host.state)
        let recordsIdentity = try identityText(at: host.state)
        let upgrade = host.deployer(revision: 2)

        let offer = upgrade.run(.automatic)
        XCTAssertEqual(offer.state, .updateAvailable)
        XCTAssertTrue(offer.canRemove)
        let blocked = upgrade.run(.update)
        XCTAssertEqual(blocked.state, .failed(.tooManyKept))
        XCTAssertEqual(blocked.keptCopies, 16)
        XCTAssertEqual(blocked.installedRevision, 1)
        XCTAssertTrue(blocked.canRemove, "A cap-blocked update must not hide Remove for the unchanged managed copy")
        XCTAssertEqual(try host.snapshot(at: host.target, revision: 1), installed)
        XCTAssertEqual(try entryIdentities(in: host.target), installedFiles)
        XCTAssertEqual(try Data(contentsOf: host.state), records)
        XCTAssertEqual(try identityText(at: host.state), recordsIdentity)
        XCTAssertEqual(try host.stagingSnapshots(), kept)

        let removed = upgrade.run(.remove)
        XCTAssertEqual(removed.state, .removed)
        XCTAssertNil(removed.installedRevision)
        XCTAssertEqual(removed.keptCopies, 17)
        XCTAssertEqual(try names(host.extensions), [])
        let removedCopy = try assertRetired(host, copy: installed)
        var afterRemoval = kept
        afterRemoval[removedCopy.lastPathComponent] = installed
        XCTAssertEqual(try host.stagingSnapshots(), afterRemoval)
        XCTAssertEqual(try entryIdentities(in: removedCopy), installedFiles)

        for (index, reviewed) in kept.keys.sorted().prefix(2).enumerated() {
            let reviewedCopy = host.root.appendingPathComponent("reviewed-copy-\(index)")
            try FileManager.default.moveItem(at: host.staging.appendingPathComponent(reviewed), to: reviewedCopy)
            XCTAssertEqual(try host.snapshot(at: reviewedCopy, revision: 1), kept[reviewed])
            afterRemoval[reviewed] = nil
            if index == 0 {
                let stillBlocked = upgrade.run(.install)
                XCTAssertEqual(stillBlocked.state, .failed(.tooManyKept))
                XCTAssertEqual(stillBlocked.keptCopies, 16)
                XCTAssertEqual(try names(host.extensions), [])
                XCTAssertEqual(try host.stagingSnapshots(), afterRemoval)
            }
        }
        let restored = upgrade.run(.install)
        XCTAssertEqual(restored.state, .installed, "Placement resumes only after going below the cap")
        XCTAssertEqual(restored.keptCopies, 15)
        XCTAssertEqual(try host.stagingSnapshots(), afterRemoval)
        try assertCopy(host.target, matches: host.contents(revision: 2))
    }

    func testExplicitUpdateAndRemoveOfAFreshDestinationDoNotInstall() throws {
        for action in [CopilotObserverDeployer.Action.update, .remove] {
            let host = try fixture()
            try directory(host.home)
            let result = host.deployer().run(action)
            XCTAssertFalse(result.canRemove, "A fresh destination has no managed copy to \(action)")
            XCTAssertEqual(try names(host.home), [], "\(action) must not create extensions or install anything")
            XCTAssertFalse(FileManager.default.fileExists(atPath: host.state.path), "\(action) must not claim ownership")
        }
    }

    func testExplicitFolderResolutionDoesNotFallBackAndChoiceWinsOverEnvironment() throws {
        let host = try fixture()
        XCTAssertEqual(host.deployer().run(.automatic).state, .homeMissing)
        XCTAssertEqual(try names(host.account), [], "Do not create ~/.copilot")
        try directory(host.home)
        let missing = host.root.appendingPathComponent("missing").path
        for (override, problem) in [("relative/copilot", CopilotObserverFolderProblem.invalidPath), (missing, .notFound)] {
            let result = host.deployer(environment: override).run(.automatic)
            XCTAssertEqual(result.state, .folderRefused(problem))
            XCTAssertEqual(result.homeSource, .environment)
            XCTAssertEqual(result.homePath, override)
            XCTAssertEqual(try names(host.home), [])
        }
        let alternate = host.root.appendingPathComponent("custom CLI 目录")
        let chosen = host.root.appendingPathComponent("chosen CLI")
        try directory(alternate)
        let visible = host.deployer(environment: alternate.path)
        XCTAssertEqual(visible.run(.chooseHome(chosen.path)).state, .folderRefused(.notFound))
        XCTAssertEqual(visible.run(.automatic).chosenHome, chosen.path)
        XCTAssertEqual(try names(alternate), [])
        try directory(chosen)
        let result = visible.run(.automatic)
        XCTAssertEqual(result.state, .installed)
        XCTAssertEqual(result.homeSource, .chosen)
        XCTAssertEqual(result.homePath, chosen.path)
        try assertCopy(host.target(in: chosen), matches: host.contents(revision: 1))
        XCTAssertEqual(try names(alternate), [])
        XCTAssertEqual(visible.run(.chooseHome(nil)).homeSource, .environment)
        try assertCopy(host.target(in: alternate), matches: host.contents(revision: 1))
        XCTAssertEqual(try names(host.home), [])
    }

    func testExistingUnsafeFoldersAreRefusedWithoutRepairOrFollowingLinks() throws {
        let host = try fixture()
        try directory(host.home, mode: 0o770)
        XCTAssertEqual(host.deployer().run(.automatic).state, .folderRefused(.writableByOthers))
        XCTAssertEqual(try mode(host.home), 0o770)
        XCTAssertEqual(try names(host.home), [])
        XCTAssertEqual(chmod(host.home.path, 0o750), 0)
        try directory(host.extensions, mode: 0o707)
        XCTAssertEqual(host.deployer().run(.automatic).state, .folderRefused(.extensionsWritableByOthers))
        XCTAssertEqual(try mode(host.extensions), 0o707)
        XCTAssertEqual(try names(host.extensions), [])
        try FileManager.default.removeItem(at: host.extensions)

        let outside = host.root.appendingPathComponent("outside")
        try directory(outside)
        let linkedHome = host.root.appendingPathComponent("linked-home")
        try FileManager.default.createSymbolicLink(at: linkedHome, withDestinationURL: outside)
        XCTAssertEqual(host.deployer(environment: linkedHome.path).run(.automatic).state, .folderRefused(.symbolicLink))
        try FileManager.default.createSymbolicLink(at: host.extensions, withDestinationURL: outside)
        XCTAssertEqual(host.deployer().run(.automatic).state, .folderRefused(.extensionsSymbolicLink))
        try FileManager.default.removeItem(at: host.extensions)
        try directory(host.extensions)
        try FileManager.default.createSymbolicLink(at: host.target, withDestinationURL: outside)
        XCTAssertEqual(host.deployer().run(.remove).state, .userManaged)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: host.target.path), outside.path)
        XCTAssertEqual(try names(outside), [])
        XCTAssertEqual(host.deployer(uid: getuid() ^ 1).run(.automatic).state, .failed(.appData))
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.state.path))
    }

    func testDifferentVolumeRefusalLeavesExistingHomeAndExtensionsUnchanged() throws {
        guard let path = ProcessInfo.processInfo.environment["TEST_OBSERVER_OTHER_VOLUME"], path.hasPrefix("/") else {
            throw XCTSkip("Set TEST_OBSERVER_OTHER_VOLUME to a disposable writable directory on another volume")
        }
        let volumePath = URL(fileURLWithPath: path, isDirectory: true)
        let host = try fixture()
        guard try diskStat(volumePath).st_dev != diskStat(host.root).st_dev else {
            throw XCTSkip("The supplied disposable directory is on the fixture's volume")
        }
        let externalHome = volumePath.appendingPathComponent("observer-test-\(UUID().uuidString)")
        try directory(externalHome, mode: 0o750)
        defer { try? FileManager.default.removeItem(at: externalHome) }
        let deployer = host.deployer(environment: externalHome.path)
        XCTAssertEqual(deployer.run(.automatic).state, .differentVolume)
        XCTAssertEqual(try names(externalHome), [])
        let extensions = externalHome.appendingPathComponent("extensions")
        try directory(extensions, mode: 0o755)
        XCTAssertEqual(deployer.run(.install).state, .differentVolume)
        XCTAssertEqual(try names(extensions), [])
        XCTAssertEqual(try mode(externalHome), 0o750)
        XCTAssertEqual(try mode(extensions), 0o755)
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.state.path))
    }

    func testLockContentionAndUnreadableRecordsFailClosed() throws {
        let host = try fixture()
        XCTAssertEqual(host.deployer().run(.automatic).state, .homeMissing)
        try directory(host.home)
        let lock = open(host.store.appendingPathComponent("deploy.lock").path, O_RDWR | O_CLOEXEC)
        guard lock >= 0 else { throw POSIXError(.EIO) }
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(host.deployer().run(.automatic).state, .busy)
        XCTAssertEqual(try names(host.home), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.state.path))
        XCTAssertEqual(flock(lock, LOCK_UN), 0)

        let malformed = Data("invalid records".utf8)
        try malformed.write(to: host.state)
        XCTAssertEqual(host.deployer().run(.automatic).state, .failed(.records))
        XCTAssertEqual(try Data(contentsOf: host.state), malformed)
        XCTAssertEqual(try names(host.home), [])
        try FileManager.default.removeItem(at: host.state)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        try assertCopy(host.target, matches: host.contents(revision: 1))
    }

    func testInterruptedInstallClaimsOnlyThePublishedIdentity() throws {
        let host = try fixture()
        try directory(host.home)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let installed = try host.snapshot(at: host.target, revision: 1)
        let stage = "stage-" + String(repeating: "a", count: 32)
        let intent = CopilotObserverDeployer.Pending(operation: .install, destination: host.home.path,
                                                     stage: stage, stageIdentity: installed.identity,
                                                     new: installed, old: nil)

        // Simulate a stop after publication but before the receipt was committed.
        try host.writeRecords(.init(pending: intent))
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        XCTAssertEqual(try host.records().receipts[host.home.path]?.copy, installed)
        XCTAssertNil(try host.records().pending)
        XCTAssertEqual(try host.snapshot(at: host.target, revision: 1), installed)

        // Same bytes under the target name, but from a different directory.
        try FileManager.default.moveItem(at: host.target, to: host.staging.appendingPathComponent(stage))
        try host.writeCopy(at: host.target, revision: 1)
        try host.writeRecords(.init(pending: intent))
        XCTAssertEqual(host.deployer().run(.automatic).state, .userManaged)
        XCTAssertEqual(try host.records().receipts, [:])
        XCTAssertNil(try host.records().pending)
        try assertCopy(host.target, matches: host.contents(revision: 1))
        let retired = try assertRetired(host, copy: installed)
        XCTAssertEqual(try names(host.staging), [retired.lastPathComponent])
    }

    func testInterruptedUpdateKeepsChangedOldCopyAndInterruptedRemovalCommitsTombstone() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(2)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let stage = "stage-" + String(repeating: "b", count: 32)
        let staged = host.staging.appendingPathComponent(stage)
        var records = try host.records()
        let old = try XCTUnwrap(records.receipts[host.home.path]?.copy)
        try FileManager.default.moveItem(at: host.target, to: staged)
        try host.writeCopy(at: host.target, revision: 2)
        let new = try host.snapshot(at: host.target, revision: 2)
        let edit = Data("// old copy changed".utf8)
        try edit.write(to: staged.appendingPathComponent("extension.mjs"))
        records.pending = .init(operation: .update, destination: host.home.path, stage: stage,
                                stageIdentity: new.identity, new: new, old: old)
        try host.writeRecords(records)

        let deployer = host.deployer(revision: 2)
        let upgraded = deployer.run(.automatic)
        XCTAssertEqual(upgraded.state, .installed)
        XCTAssertEqual(upgraded.installedRevision, 2)
        XCTAssertEqual(upgraded.keptCopies, 1)
        let kept = try XCTUnwrap(try names(host.staging).first)
        XCTAssertTrue(kept.hasPrefix("kept-"))
        var expectedOld = host.contents(revision: 1)
        expectedOld["extension.mjs"] = edit
        try assertCopy(host.staging.appendingPathComponent(kept), matches: expectedOld)
        XCTAssertEqual(try host.snapshot(at: host.target, revision: 2), new)
        XCTAssertEqual(try names(host.staging), [kept])

        records = try host.records()
        XCTAssertNil(records.pending)
        XCTAssertEqual(records.receipts[host.home.path]?.copy, new)
        try FileManager.default.moveItem(at: host.target, to: staged)
        records.pending = .init(operation: .remove, destination: host.home.path, stage: stage,
                                stageIdentity: nil, new: nil, old: new)
        try host.writeRecords(records)
        let removed = deployer.run(.automatic)
        XCTAssertEqual(removed.state, .removed)
        XCTAssertEqual(removed.keptCopies, 2)
        XCTAssertEqual(try host.records().receipts[host.home.path]?.status, .removed)
        XCTAssertNil(try host.records().pending)
        XCTAssertEqual(try names(host.extensions), [])
        let retired = try assertRetired(host, copy: new)
        XCTAssertEqual(try names(host.staging), [kept, retired.lastPathComponent])
        try assertCopy(host.staging.appendingPathComponent(kept), matches: expectedOld)
    }

    func testInterruptedSwapPreservesForeignNonemptyStageAndClaimsOnlyTheNewTarget() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(2)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        var records = try host.records()
        let old = try XCTUnwrap(records.receipts[host.home.path]?.copy)
        let backup = host.root.appendingPathComponent("previous-target")
        try FileManager.default.moveItem(at: host.target, to: backup)
        try host.writeCopy(at: host.target, revision: 2)
        let new = try host.snapshot(at: host.target, revision: 2)
        let stage = "stage-" + String(repeating: "c", count: 32)
        let staged = host.staging.appendingPathComponent(stage)
        try host.writeCopy(at: staged, revision: 1)
        let extra = Data("foreign notes".utf8)
        try extra.write(to: staged.appendingPathComponent("local-notes.txt"))
        var expected = host.contents(revision: 1)
        expected["local-notes.txt"] = extra
        let foreign = try host.snapshot(at: staged, revision: 1)
        XCTAssertNotEqual(foreign.identity, old.identity)
        XCTAssertNotEqual(foreign.identity, new.identity)
        records.pending = .init(operation: .update, destination: host.home.path, stage: stage,
                                stageIdentity: new.identity, new: new, old: old)
        try host.writeRecords(records)

        let recovered = host.deployer(revision: 2).run(.automatic)
        XCTAssertEqual(recovered.state, .installed)
        XCTAssertEqual(recovered.keptCopies, 1)
        let kept = try assertKept(host, copy: foreign, bytes: expected)
        XCTAssertEqual(try host.records().receipts[host.home.path]?.copy, new)
        XCTAssertEqual(try host.snapshot(at: host.target, revision: 2), new)
        XCTAssertEqual(try host.snapshot(at: backup, revision: 1), old)
        XCTAssertNil(try host.records().pending)
        XCTAssertEqual(try names(host.staging), [kept.lastPathComponent])
    }

    func testLegacyInterruptedUpdateWithoutStageIdentityKeepsNonemptyStage() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(2)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        var records = try host.records()
        let old = try XCTUnwrap(records.receipts[host.home.path]?.copy)
        let stage = "stage-" + String(repeating: "d", count: 32)
        let staged = host.staging.appendingPathComponent(stage)
        try host.writeCopy(at: staged, revision: 2)
        let new = try host.snapshot(at: staged, revision: 2)
        records.pending = .init(operation: .update, destination: host.home.path, stage: stage,
                                stageIdentity: nil, new: new, old: old)
        try host.writeRecords(records)

        let recovered = host.deployer(revision: 2).run(.automatic)
        XCTAssertEqual(recovered.state, .updateAvailable)
        XCTAssertEqual(recovered.keptCopies, 1)
        let kept = try assertKept(host, copy: new, bytes: host.contents(revision: 2))
        XCTAssertEqual(try host.records().receipts[host.home.path]?.copy, old)
        XCTAssertEqual(try host.snapshot(at: host.target, revision: 1), old)
        XCTAssertNil(try host.records().pending)
        XCTAssertEqual(try names(host.staging), [kept.lastPathComponent])
    }

    func testRecoveryKeepsEmptyStageWithUnknownOrMismatchedIdentity() throws {
        for legacy in [true, false] {
            let host = try fixture()
            try directory(host.home)
            let deployer = host.deployer()
            XCTAssertEqual(deployer.run(.setAutomaticSetup(false)).state, .optedOut)
            let stage = "stage-" + String(repeating: "3", count: 32)
            let empty = host.staging.appendingPathComponent(stage)
            let unrelated = host.root.appendingPathComponent("unrelated-empty")
            try directory(empty, mode: 0o750)
            try directory(unrelated)
            let before = try host.snapshot(at: empty, revision: 1)
            let unrelatedIdentity = try identityText(at: unrelated)
            XCTAssertNotEqual(before.identity, unrelatedIdentity)
            try host.writeRecords(.init(automaticSetup: false, pending: .init(
                operation: .install, destination: host.home.path, stage: stage,
                stageIdentity: legacy ? nil : unrelatedIdentity, new: nil, old: nil
            )))

            let result = deployer.run(.automatic)
            XCTAssertEqual(result.state, .optedOut)
            XCTAssertEqual(result.keptCopies, 1)
            let retained = try assertKept(host, copy: before, bytes: [:])
            XCTAssertEqual(try host.snapshot(at: retained, revision: 1), before)
            XCTAssertEqual(try names(host.staging), [retained.lastPathComponent])
            XCTAssertEqual(try identityText(at: unrelated), unrelatedIdentity)
            XCTAssertEqual(try names(unrelated), [])
            XCTAssertEqual(try names(host.home), [])
            XCTAssertNil(try host.records().pending)
        }
    }

    func testRecoveryKeepsStageSymlinkWithoutFollowingIt() throws {
        let host = try fixture()
        try directory(host.home)
        let deployer = host.deployer()
        XCTAssertEqual(deployer.run(.setAutomaticSetup(false)).state, .optedOut)
        let stage = "stage-" + String(repeating: "4", count: 32)
        let link = host.staging.appendingPathComponent(stage)
        let unrelated = host.root.appendingPathComponent("unrelated-copy")
        try host.writeCopy(at: unrelated, revision: 1)
        let before = try host.snapshot(at: unrelated, revision: 1)
        let files = try entryIdentities(in: unrelated)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: unrelated)
        let linkIdentity = try identityText(at: link)
        try host.writeRecords(.init(automaticSetup: false, pending: .init(
            operation: .install, destination: host.home.path, stage: stage,
            stageIdentity: before.identity, new: nil, old: nil
        )))
        let result = deployer.run(.automatic)
        XCTAssertEqual(result.state, .optedOut)
        XCTAssertEqual(result.keptCopies, 1)
        let kept = try XCTUnwrap(try names(host.staging).first)
        XCTAssertTrue(kept.hasPrefix("kept-"))
        let retained = host.staging.appendingPathComponent(kept)
        XCTAssertEqual(try identityText(at: retained), linkIdentity, "The symlink itself should be renamed")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: retained.path), unrelated.path)
        XCTAssertEqual(try host.snapshot(at: unrelated, revision: 1), before)
        XCTAssertEqual(try entryIdentities(in: unrelated), files)
        XCTAssertNil(try host.records().pending)
    }

    func testRecoveryKeepsOwnedEmptyStageWithMetadataAndRetainsPartialAndUnexpectedFilesWhole() throws {
        let host = try fixture()
        try directory(host.home)
        let deployer = host.deployer()
        XCTAssertEqual(deployer.run(.setAutomaticSetup(false)).state, .optedOut)
        let stage = "stage-" + String(repeating: "e", count: 32)
        let staged = host.staging.appendingPathComponent(stage)
        let contents = host.contents(revision: 1)
        try directory(staged, mode: 0o750)
        let note = Data("user note on an empty folder".utf8)
        try setStageNote(note, at: staged)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: staged.path)
        let emptyBefore = try host.snapshot(at: staged, revision: 1)
        try host.writeRecords(.init(automaticSetup: false, pending: .init(
            operation: .install, destination: host.home.path, stage: stage,
            stageIdentity: emptyBefore.identity, new: nil, old: nil
        )))
        let empty = deployer.run(.automatic)
        XCTAssertEqual(empty.state, .optedOut)
        XCTAssertEqual(empty.keptCopies, 1)
        let retainedEmpty = try assertKept(host, copy: emptyBefore, bytes: [:])
        XCTAssertEqual(try stageNote(at: retainedEmpty), note)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: retainedEmpty.path)[.modificationDate] as? Date,
                       timestamp)
        XCTAssertEqual(try names(host.staging), [retainedEmpty.lastPathComponent])
        XCTAssertNil(try host.records().pending)

        try directory(staged)
        let license = try XCTUnwrap(contents["LICENSE"])
        try license.write(to: staged.appendingPathComponent("LICENSE"))
        let partial = try host.snapshot(at: staged, revision: 1)
        let partialFiles = try entryIdentities(in: staged)
        try host.writeRecords(.init(automaticSetup: false, pending: .init(
            operation: .install, destination: host.home.path, stage: stage,
            stageIdentity: partial.identity, new: nil, old: nil
        )))
        let partialStatus = deployer.run(.automatic)
        XCTAssertEqual(partialStatus.state, .optedOut)
        XCTAssertEqual(partialStatus.keptCopies, 2)
        let retainedPartial = try assertKept(host, copy: partial, bytes: ["LICENSE": license])
        XCTAssertEqual(try entryIdentities(in: retainedPartial), partialFiles)
        XCTAssertNil(try host.records().pending)

        try host.writeCopy(at: staged, revision: 1)
        var unexpected = contents
        unexpected["local-notes.txt"] = Data("keep this whole folder".utf8)
        try XCTUnwrap(unexpected["local-notes.txt"]).write(to: staged.appendingPathComponent("local-notes.txt"))
        let withExtra = try host.snapshot(at: staged, revision: 1)
        let extraFiles = try entryIdentities(in: staged)
        try host.writeRecords(.init(automaticSetup: false, pending: .init(
            operation: .install, destination: host.home.path, stage: stage,
            stageIdentity: withExtra.identity, new: nil, old: nil
        )))
        XCTAssertEqual(deployer.run(.automatic).keptCopies, 3)
        XCTAssertEqual(try entryIdentities(in: assertKept(host, copy: withExtra, bytes: unexpected)), extraFiles)
        try assertCopy(retainedPartial, matches: ["LICENSE": license])
        XCTAssertEqual(try host.snapshot(at: retainedEmpty, revision: 1), emptyBefore)
        XCTAssertEqual(try stageNote(at: retainedEmpty), note)
        XCTAssertEqual(try names(host.home), [])
        XCTAssertNil(try host.records().pending)
    }

    func testFailedRecoveryRenameLeavesStageAndMetadataInPlace() throws {
        try XCTSkipIf(geteuid() == 0, "A privileged process bypasses the staging write restriction")
        let host = try fixture()
        try directory(host.home)
        let deployer = host.deployer()
        XCTAssertEqual(deployer.run(.setAutomaticSetup(false)).state, .optedOut)
        let stage = "stage-" + String(repeating: "9", count: 32)
        let staged = host.staging.appendingPathComponent(stage)
        try directory(staged, mode: 0o750)
        let note = Data("keep this metadata even when rename is denied".utf8)
        try setStageNote(note, at: staged)
        let before = try host.snapshot(at: staged, revision: 1)
        try host.writeRecords(.init(automaticSetup: false, pending: .init(
            operation: .install, destination: host.home.path, stage: stage,
            stageIdentity: before.identity, new: nil, old: nil
        )))
        guard chmod(host.staging.path, 0o500) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = chmod(host.staging.path, 0o700) }
        XCTAssertEqual(access(host.staging.path, W_OK), -1)
        XCTAssertEqual(errno, EACCES)

        let result = deployer.run(.automatic)
        XCTAssertEqual(result.state, .optedOut)
        XCTAssertEqual(result.keptCopies, 1)
        XCTAssertEqual(try names(host.staging), [stage])
        XCTAssertEqual(try mode(host.staging), 0o500)
        XCTAssertEqual(try host.snapshot(at: staged, revision: 1), before)
        XCTAssertEqual(try stageNote(at: staged), note)
        XCTAssertEqual(try names(host.home), [])
        XCTAssertNil(try host.records().pending)
    }

    func testRecoveryKeepsWholeUnpublishedStageContainingAHardLink() throws {
        // Vary which name is linked so the check does not depend on readdir
        // returning the invalid entry first.
        for linkedName in ["extension.mjs", "feed-writer.mjs"] {
            let host = try fixture()
            try directory(host.home)
            XCTAssertEqual(host.deployer().run(.setAutomaticSetup(false)).state, .optedOut)
            let stage = "stage-" + String(repeating: "f", count: 32)
            let staged = host.staging.appendingPathComponent(stage)
            try host.writeCopy(at: staged, revision: 1)
            let linked = staged.appendingPathComponent(linkedName)
            let peer = host.root.appendingPathComponent("other-link")
            try FileManager.default.linkItem(at: linked, to: peer)
            XCTAssertEqual(try diskStat(linked).st_nlink, 2)
            let original = try host.snapshot(at: staged, revision: 1)
            let originalFiles = try entryIdentities(in: staged)
            try host.writeRecords(.init(automaticSetup: false, pending: .init(
                operation: .install, destination: host.home.path, stage: stage,
                stageIdentity: original.identity, new: nil, old: nil
            )))
            let recovered = host.deployer().run(.automatic)
            XCTAssertEqual(recovered.state, .optedOut)
            XCTAssertEqual(recovered.keptCopies, 1)
            let kept = try assertKept(host, copy: original, bytes: host.contents(revision: 1))
            XCTAssertEqual(try entryIdentities(in: kept), originalFiles)
            let retainedLink = try diskStat(kept.appendingPathComponent(linkedName))
            XCTAssertEqual(retainedLink.st_ino, try diskStat(peer).st_ino)
            XCTAssertEqual(retainedLink.st_nlink, 2)
            XCTAssertNil(try host.records().pending)
            XCTAssertEqual(try names(host.staging), [kept.lastPathComponent])
        }
    }

    private func fixture() throws -> Fixture {
        let fixture = try Fixture()
        addTeardownBlock { try FileManager.default.removeItem(at: fixture.root) }
        return fixture
    }

    private func assertCopy(_ path: URL, matches contents: [String: Data],
                            file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try names(path), Set(contents.keys), file: file, line: line)
        for (name, data) in contents {
            XCTAssertEqual(try Data(contentsOf: path.appendingPathComponent(name)), data, name, file: file, line: line)
        }
    }

    private func assertKept(_ host: Fixture, copy: CopilotObserverDeployer.Snapshot, bytes: [String: Data],
                            file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let candidates = try names(host.staging).filter { $0.hasPrefix("kept-") }
        let kept = try XCTUnwrap(try candidates.map { host.staging.appendingPathComponent($0) }.first {
            try identityText(at: $0) == copy.identity
        }, "Kept folder must retain the original inode", file: file, line: line)
        try assertCopy(kept, matches: bytes, file: file, line: line)
        XCTAssertEqual(try host.snapshot(at: kept, revision: copy.revision), copy, file: file, line: line)
        return kept
    }

    private func assertRetired(_ host: Fixture, copy: CopilotObserverDeployer.Snapshot, in staging: URL? = nil,
                               file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let staging = staging ?? host.staging
        let entries = try names(staging).filter { $0.hasPrefix("removed-") }
        let path = try XCTUnwrap(try entries.map { staging.appendingPathComponent($0) }.first {
            try identityText(at: $0) == copy.identity
        }, "Retained staging entries must include the original inode", file: file, line: line)
        XCTAssertEqual(try host.snapshot(at: path, revision: copy.revision), copy, file: file, line: line)
        try assertCopy(path, matches: host.contents(revision: copy.revision), file: file, line: line)
        return path
    }
}

private struct Fixture {
    let root: URL
    var account: URL { root.appendingPathComponent("account") }
    var home: URL { account.appendingPathComponent(".copilot") }
    var extensions: URL { home.appendingPathComponent("extensions") }
    var target: URL { target(in: home) }
    var appData: URL { root.appendingPathComponent("watcher-data") }
    var store: URL { appData.appendingPathComponent("CopilotObserver") }
    var staging: URL { store.appendingPathComponent("staging") }
    var state: URL { store.appendingPathComponent("state.json") }

    init() throws {
        // Foundation can retain /var where the kernel reports /private/var.
        // Normalize only the temp parent, never a fixture path that may be a symlink.
        guard let temp = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(temp) }
        root = URL(fileURLWithPath: String(cString: temp), isDirectory: true)
            .appendingPathComponent("observer-deployment-\(UUID().uuidString)")
        try directory(root)
        do {
            try directory(account)
            try writePayload(1)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func deployer(revision: Int = 1, environment: String? = nil, bundled: Bool = true,
                  uid: uid_t = getuid()) -> CopilotObserverDeployer {
        CopilotObserverDeployer(
            payloadDirectory: bundled ? payload(revision) : nil, appDataDirectory: appData,
            accountHome: account.path, environmentHome: environment, uid: uid
        )
    }

    func target(in home: URL) -> URL {
        home.appendingPathComponent("extensions/agentic-watcher-observer")
    }

    func payload(_ revision: Int) -> URL { root.appendingPathComponent("payload-\(revision)") }

    func seedStaging(_ entries: [String]) throws -> [String: CopilotObserverDeployer.Snapshot] {
        for (index, name) in entries.enumerated() {
            let folder = staging.appendingPathComponent(name)
            try directory(folder)
            try Data("keep distinct fixture \(index)".utf8).write(to: folder.appendingPathComponent("extension.mjs"))
        }
        return try stagingSnapshots()
    }

    func stagingSnapshots() throws -> [String: CopilotObserverDeployer.Snapshot] {
        try Dictionary(uniqueKeysWithValues: names(staging).map { name in
            (name, try snapshot(at: staging.appendingPathComponent(name), revision: 1))
        })
    }

    func contents(revision: Int) -> [String: Data] {
        [
            "extension.mjs": Data("""
                import { writeFileSync } from 'node:fs';
                writeFileSync(new URL('./observer-ran', import.meta.url), 'revision \(revision)');
                """.utf8),
            "observer-core.mjs": Data("export const revision = \(revision);".utf8),
            "feed-writer.mjs": Data("// synthetic feed writer".utf8),
            "LICENSE": Data("synthetic license".utf8),
        ]
    }

    func writeCopy(at destination: URL, revision: Int) throws {
        try directory(destination)
        for (name, bytes) in contents(revision: revision) {
            try bytes.write(to: destination.appendingPathComponent(name))
        }
    }

    func writePayload(_ revision: Int) throws {
        let path = payload(revision)
        try writeCopy(at: path, revision: revision)
        let manifest: [String: Any] = ["format": "agentic-watcher-observer-payload", "version": 1,
                                       "revision": revision, "files": contents(revision: revision).mapValues(sha256)]
        try JSONSerialization.data(withJSONObject: manifest).write(to: path.appendingPathComponent("manifest.json"))
    }

    func records() throws -> CopilotObserverDeployer.Records {
        try JSONDecoder().decode(CopilotObserverDeployer.Records.self, from: Data(contentsOf: state))
    }

    func writeRecords(_ records: CopilotObserverDeployer.Records) throws {
        try JSONEncoder().encode(records).write(to: state, options: .atomic)
        XCTAssertEqual(chmod(state.path, 0o600), 0)
    }

    func snapshot(at path: URL, revision: Int) throws -> CopilotObserverDeployer.Snapshot {
        var hashes: [String: String] = [:]
        var modes: [String: Int] = [:]
        for name in try names(path) {
            let file = path.appendingPathComponent(name)
            hashes[name] = sha256(try Data(contentsOf: file))
            modes[name] = Int(try diskStat(file).st_mode & 0o7777)
        }
        return .init(identity: try identityText(at: path), revision: revision, files: hashes,
                     directoryMode: Int(try diskStat(path).st_mode & 0o7777), fileModes: modes)
    }
}

private func directory(_ path: URL, mode: mode_t = 0o700) throws {
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    guard chmod(path.path, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private func diskStat(_ path: URL) throws -> stat {
    var info = stat()
    guard lstat(path.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return info
}

private func mode(_ path: URL) throws -> mode_t { try diskStat(path).st_mode & 0o777 }

private let stageNoteName = "com.agenticwatcher.tests.user-note"

private func setStageNote(_ note: Data, at path: URL) throws {
    let result = note.withUnsafeBytes { bytes in
        setxattr(path.path, stageNoteName, bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW)
    }
    guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private func stageNote(at path: URL) throws -> Data {
    let length = getxattr(path.path, stageNoteName, nil, 0, 0, XATTR_NOFOLLOW)
    guard length >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var note = Data(count: length)
    let result = note.withUnsafeMutableBytes { bytes in
        getxattr(path.path, stageNoteName, bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW)
    }
    guard result == length else { throw POSIXError(result < 0 ? (POSIXErrorCode(rawValue: errno) ?? .EIO) : .EIO) }
    return note
}

private func identityText(at path: URL) throws -> String {
    let info = try diskStat(path)
    return "\(UInt32(truncatingIfNeeded: info.st_dev)):\(info.st_ino)"
}

private func entryIdentities(in folder: URL) throws -> [String: String] {
    try Dictionary(uniqueKeysWithValues: names(folder).map { name in
        (name, try identityText(at: folder.appendingPathComponent(name)))
    })
}

private func names(_ path: URL) throws -> Set<String> {
    try Set(FileManager.default.contentsOfDirectory(atPath: path.path))
}

private func sha256(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}
