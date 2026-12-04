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
        XCTAssertEqual(status.bundledRevision, 3)
        XCTAssertEqual(status.observerRevision, 3)
        XCTAssertEqual(status.selection, .active)
        XCTAssertEqual(status.installedRevision, 3)
        XCTAssertTrue(status.canRemove)
        XCTAssertFalse(status.canUpdate)
        try assertCopy(host.target, matches: host.contents(revision: 3))
        let installed = try diskStat(host.target)
        let records = try Data(contentsOf: host.state)
        let receipt = try XCTUnwrap(try host.records().receipts[host.home.path])
        XCTAssertEqual(receipt.status, .installed)
        XCTAssertEqual(receipt.copy, try host.snapshot(at: host.target, revision: 3))
        XCTAssertEqual(receipt.copy.directoryMode, 0o700)
        XCTAssertEqual(receipt.copy.fileModes, host.contents(revision: 3).mapValues { _ in 0o600 })
        XCTAssertEqual(try names(host.staging), [])
        XCTAssertEqual(try mode(host.state), 0o600)
        XCTAssertEqual(try mode(host.selectionFile), 0o600)
        XCTAssertEqual(try host.selection().payload, host.payload(3).path)
        XCTAssertEqual(try mode(host.store), 0o700)
        XCTAssertEqual(try mode(host.target), 0o700)

        XCTAssertEqual(host.deployer().run(.automatic), status)
        XCTAssertEqual(try diskStat(host.target).st_ino, installed.st_ino)
        XCTAssertEqual(try Data(contentsOf: host.state), records)
        XCTAssertEqual(try legacyRecords(host).version, 1, "Completed placement remains decodable by version-1 builds")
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
            XCTAssertEqual(host.deployer(revision: 4).run(action).state, .notBundled)
        }
        let feedWriter = host.payload(3).appendingPathComponent("feed-writer.mjs")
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

    func testManualCopiesIncludingByteIdenticalCopiesAreNotAdoptedOrTouchedWithoutConsent() throws {
        let host = try fixture()
        try directory(host.home)
        try directory(host.extensions)
        let official = host.standalone(revision: 3)
        try host.write(official, at: host.target)
        try host.writePayload(4, historicalRevisions: [1, 3])
        let original = try diskStat(host.target).st_ino
        let extensionFile = host.target.appendingPathComponent("extension.mjs")
        for contents in [official, ["extension.mjs": Data("// foreign".utf8)]] {
            try XCTUnwrap(contents["extension.mjs"]).write(to: extensionFile)
            var allFiles = official
            allFiles["extension.mjs"] = contents["extension.mjs"]
            for action in [CopilotObserverDeployer.Action.automatic, .install, .update, .remove] {
                let result = host.deployer(revision: action == .update ? 4 : 3).run(action)
                XCTAssertEqual(result.state, .userManaged, "\(action)")
                XCTAssertFalse(result.canRemove || result.canUpdate)
                XCTAssertEqual(result.canAdopt, allFiles == official)
                XCTAssertNil(result.installedRevision)
                XCTAssertEqual(try diskStat(host.target).st_ino, original)
                try assertCopy(host.target, matches: allFiles)
            }
        }
        XCTAssertEqual(try host.records().receipts, [:], "Unowned copies get no receipt")
    }

    func testAdoptionReplacesOnlyTheConsentedEntryAndRemoveAndRestoreArePerEntry() throws {
        for historical in [false, true] {
            let host = try fixture()
            var before = try host.writeManualCopy()
            if historical {
                before["extension.mjs"] = host.standalone(revision: 1)["extension.mjs"]
                try XCTUnwrap(before["extension.mjs"]).write(to: host.entry)
            }
            let entries = try entryIdentities(in: host.target)
            let originalMode = try mode(host.entry)
            let folder = try identityText(at: host.target)
            let extras = before.filter { $0.key != "extension.mjs" }
            let testFile = host.target.appendingPathComponent("feed-writer.test.mjs")
            let note = Data("private fixture metadata".utf8)
            try setStageNote(note, at: testFile)
            let deployer = host.deployer()
            let offer = try XCTUnwrap(deployer.run(.automatic).adoptionOffer)
            XCTAssertEqual(offer.preservedFiles, extras.keys.sorted())
            XCTAssertEqual(offer.missingFiles, ["LICENSE"])
            try assertCopy(host.target, matches: before)
            XCTAssertEqual(try names(host.staging), [])

            let adopted = deployer.run(.adopt(offer))
            XCTAssertEqual(adopted.state, .installed)
            XCTAssertEqual(adopted.notice, .adopted)
            XCTAssertTrue(adopted.adopted)
            let receipt = try XCTUnwrap(try host.records().receipts[host.home.path])
            XCTAssertEqual(receipt.copy.adopted, true)
            XCTAssertEqual(Set(receipt.copy.files.keys), ["extension.mjs"])
            XCTAssertNil(receipt.copy.directoryMode, "A whole-folder legacy matcher cannot own an adopted folder")
            let backupName = try XCTUnwrap(try names(host.staging).first)
            XCTAssertTrue(backupName.hasPrefix("replaced-"))
            let backup = host.staging.appendingPathComponent(backupName)
            XCTAssertEqual(try identityText(at: backup), entries["extension.mjs"])
            XCTAssertEqual(try mode(backup), originalMode)
            XCTAssertEqual(try Data(contentsOf: backup), before["extension.mjs"])
            var expected = extras
            expected["extension.mjs"] = host.contents(revision: 3)["extension.mjs"]
            try assertCopy(host.target, matches: expected)
            let fixedEntry = try identityText(at: host.entry)

            try host.writePayload(4, entryRevision: 3)
            let newer = host.deployer(revision: 4)
            let update = newer.run(.automatic)
            XCTAssertEqual(update.state, .installed)
            XCTAssertEqual(update.observerRevision, 4)
            XCTAssertEqual(update.installedRevision, 3)
            XCTAssertNil(update.notice)
            XCTAssertEqual(try names(host.staging), [backupName])
            XCTAssertEqual(try identityText(at: host.entry), fixedEntry)
            XCTAssertEqual(try host.records().receipts[host.home.path], receipt)

            XCTAssertEqual(newer.run(.remove).state, .removed)
            XCTAssertEqual(newer.run(.automatic).state, .removed)
            XCTAssertTrue(try names(host.staging).contains { $0.hasPrefix("removed-") })
            try assertCopy(host.target, matches: extras)
            XCTAssertEqual(newer.run(.install).state, .installed)
            try assertCopy(host.target, matches: expected)
            XCTAssertEqual(try identityText(at: host.target), folder)
            XCTAssertEqual(try entryIdentities(in: host.target).filter { $0.key != "extension.mjs" },
                           entries.filter { $0.key != "extension.mjs" })
            XCTAssertEqual(try stageNote(at: testFile), note)
            XCTAssertEqual(try names(host.staging).count, 2)
        }
    }

    func testConsentRejectsReplacedFolderOrEntryEvenWithIdenticalBytes() throws {
        for checkpoint in ["entry inode", "entry mode", "target inode", "extensions inode", "home inode", "listing"] {
            let host = try fixture()
            _ = try host.writeManualCopy()
            let offer = try XCTUnwrap(host.deployer().run(.automatic).adoptionOffer)
            switch checkpoint {
            case "entry inode":
                try replaceFileWithSameBytesAndMode(host.entry, savingOriginalAt: host.root.appendingPathComponent("old"))
            case "entry mode": XCTAssertEqual(chmod(host.entry.path, 0o740), 0)
            case "target inode": try replaceDirectoryKeepingChildren(host.target, under: host.root)
            case "extensions inode": try replaceDirectoryKeepingChildren(host.extensions, under: host.root)
            case "home inode": try replaceDirectoryKeepingChildren(host.home, under: host.root)
            default: try Data("new user file".utf8).write(to: host.target.appendingPathComponent("local.txt"))
            }
            try assertStaleAdoptionRefused(host, offer: offer, reason: checkpoint)
        }
    }

    func testUnknownModifiedOrUnsafeEntriesAreNeverOfferedOrOverwritten() throws {
        for kind in ["modified", "hard link", "symbolic link", "writable entry", "writable folder", "activation manifest"] {
            let host = try fixture()
            _ = try host.writeManualCopy()
            let deployer = host.deployer()
            let consent = try XCTUnwrap(deployer.run(.automatic).adoptionOffer)
            let outside = host.root.appendingPathComponent("original")
            switch kind {
            case "modified": try Data("// unknown entry".utf8).write(to: host.entry)
            case "hard link": try FileManager.default.linkItem(at: host.entry, to: outside)
            case "symbolic link":
                try FileManager.default.moveItem(at: host.entry, to: outside)
                try FileManager.default.createSymbolicLink(at: host.entry, withDestinationURL: outside)
            case "writable entry": XCTAssertEqual(chmod(host.entry.path, 0o772), 0)
            case "writable folder": XCTAssertEqual(chmod(host.target.path, 0o770), 0)
            default: try Data("{}".utf8).write(to: host.target.appendingPathComponent("extension.json"))
            }
            let identity = try entryIdentities(in: host.target)
            let bytes = try Data(contentsOf: host.entry)
            for action in [CopilotObserverDeployer.Action.automatic, .install, .update, .remove, .adopt(consent)] {
                let result = deployer.run(action)
                XCTAssertEqual(result.state, .userManaged, kind)
                XCTAssertFalse(result.canAdopt || result.canRemove || result.canUpdate, kind)
            }
            XCTAssertEqual(try entryIdentities(in: host.target), identity, kind)
            XCTAssertEqual(try Data(contentsOf: host.entry), bytes, kind)
            XCTAssertEqual(try host.records().receipts, [:])
            XCTAssertEqual(try names(host.staging), [])
        }
    }

    func testAdoptedEntryIsNotClaimedAfterUserReplacesItWithIdenticalBytes() throws {
        let host = try fixture()
        _ = try host.writeManualCopy()
        let deployer = host.deployer()
        let consent = try XCTUnwrap(deployer.run(.automatic).adoptionOffer)
        XCTAssertEqual(deployer.run(.adopt(consent)).state, .installed)
        try replaceFileWithSameBytesAndMode(host.entry, savingOriginalAt: host.root.appendingPathComponent("managed-loader"))
        let replacement = try entryIdentities(in: host.target)
        let receipt = try host.records().receipts
        let kept = try names(host.staging)
        for action in [CopilotObserverDeployer.Action.install, .update, .remove] {
            let refused = deployer.run(action)
            XCTAssertEqual(refused.state, .modified, "\(action): matching bytes and mode are not ownership of a replacement file")
            XCTAssertFalse(refused.canInstall || refused.canRemove || refused.canUpdate)
            XCTAssertEqual(try entryIdentities(in: host.target), replacement)
            XCTAssertEqual(try host.records().receipts, receipt)
            XCTAssertEqual(try names(host.staging), kept)
        }
    }

    func testOneTimeLegacyMigrationRespectsOptOutAndPreservesLegacyCopyAndExceptions() throws {
        let host = try fixture()
        try directory(host.home)
        try directory(host.extensions)
        try host.writeCopy(at: host.target, revision: 1)
        let legacy = try host.snapshot(at: host.target, revision: 1)
        let legacyItems = try entryIdentities(in: host.target)
        let deployer = host.deployer()
        XCTAssertEqual(deployer.run(.setAutomaticSetup(false)).selection, .paused)
        try host.writeRecords(.init(automaticSetup: false, receipts: [host.home.path: .init(status: .installed, copy: legacy)]))
        let exceptions = try host.seedStaging(["kept-exception", "stage-orphan"])
        let paused = deployer.run(.automatic)
        XCTAssertEqual(paused.state, .updateAvailable)
        XCTAssertTrue(paused.installedIsStandalone)
        XCTAssertEqual(try host.snapshot(at: host.target, revision: 1), legacy)
        XCTAssertEqual(try host.stagingSnapshots(), exceptions)

        let migrated = deployer.run(.update)
        XCTAssertEqual(migrated.state, .installed)
        XCTAssertEqual(migrated.notice, .updated(from: 1))
        XCTAssertEqual(migrated.selection, .paused, "Explicit migration does not opt in")
        XCTAssertFalse(migrated.installedIsStandalone)
        XCTAssertFalse(try legacyRecords(host).automaticSetup)
        let backup = try assertRetired(host, copy: legacy)
        XCTAssertTrue(backup.lastPathComponent.hasPrefix("replaced-"))
        XCTAssertEqual(try entryIdentities(in: backup), legacyItems)
        let fixed = try host.snapshot(at: host.target, revision: 3)
        let fixedItems = try entryIdentities(in: host.target)
        let kept = try host.stagingSnapshots()
        for (name, snapshot) in exceptions { XCTAssertEqual(kept[name], snapshot) }
        XCTAssertEqual(kept.count, 3)

        for revision in [4, 5, 6] {
            try host.writePayload(revision, entryRevision: 3)
            let later = host.deployer(revision: revision)
            XCTAssertEqual(later.run(.automatic).selection, .paused)
            XCTAssertFalse(try host.records().automaticSetup)
            XCTAssertEqual(later.run(.setAutomaticSetup(true)).selection, .active)
            XCTAssertEqual(try host.selection().revision, revision)
            XCTAssertEqual(later.run(.setAutomaticSetup(false)).selection, .paused)
            XCTAssertEqual(try host.snapshot(at: host.target, revision: 3), fixed)
            XCTAssertEqual(try entryIdentities(in: host.target), fixedItems)
            XCTAssertEqual(try host.stagingSnapshots(), kept)
            XCTAssertEqual(try names(host.store), ["deploy.lock", "selection.json", "state.json", "staging"])
        }
    }

    func testNoDowngradeWithMissingOrChangedNewerPayloadOrMissingSelection() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(4, entryRevision: 3)
        XCTAssertEqual(host.deployer(revision: 4).run(.automatic).selection, .active)
        let fixed = try entryIdentities(in: host.target)
        let pin = try host.selection()
        XCTAssertEqual(host.deployer().run(.automatic).selection,
                       .newerSelected(revision: 4, path: host.payload(4).path, available: true))
        try host.writePayload(4, entryRevision: 3, sourceRevision: 5)
        XCTAssertEqual(host.deployer().run(.automatic).selection,
                       .newerSelected(revision: 4, path: host.payload(4).path, available: false))
        XCTAssertEqual(try host.selection(), pin, "An equal-revision replacement does not satisfy the old pin")
        try FileManager.default.removeItem(at: host.selectionFile)
        XCTAssertEqual(host.deployer().run(.automatic).selection, .newerSelected(revision: 4, path: nil, available: false))
        XCTAssertEqual(try host.selection().highest, 4)
        XCTAssertNil(try host.selection().payload)
        XCTAssertEqual(try host.records().highestRevision, 4)
        XCTAssertEqual(try entryIdentities(in: host.target), fixed)
        XCTAssertEqual(try names(host.staging), [])
    }

    func testUnsupportedLocationNeverSelectsTranslocatedPayload() throws {
        let host = try fixture()
        try directory(host.home)
        let translocation = host.root.appendingPathComponent("AppTranslocation")
        try directory(translocation)
        let destination = translocation.appendingPathComponent("CopilotObserver")
        try FileManager.default.moveItem(at: host.payload(3), to: destination)
        let status = CopilotObserverDeployer(payloadDirectory: destination, appDataDirectory: host.appData,
                                             accountHome: host.account.path, environmentHome: nil).run(.automatic)
        XCTAssertEqual(status.selection, .unsupportedLocation)
        XCTAssertNil(try host.selection().payload, "No runnable selection should be left by the translocated App")
    }

    func testInterruptedEntryMigrationKeepsFilesAndOldReaderCannotParseIntent() throws {
        for checkpoint in ["before swap", "after swap", "replacement inode", "after retirement"] {
            let host = try fixture()
            let before = try host.writeManualCopy()
            let original = try identityText(at: host.entry)
            let folder = try identityText(at: host.target)
            let extras = try entryIdentities(in: host.target).filter { $0.key != "extension.mjs" }
            let deployer = host.deployer()
            _ = deployer.run(.automatic)
            let stageName = "stage-" + String(repeating: "a", count: 32)
            let stage = host.staging.appendingPathComponent(stageName)
            let loader = try XCTUnwrap(host.contents(revision: 3)["extension.mjs"])
            try loader.write(to: stage)
            XCTAssertEqual(chmod(stage.path, 0o600), 0)
            let staged = try identityText(at: stage)
            let birth = try diskStat(stage).st_birthtimespec
            let stagedBirth = Int64(birth.tv_sec) * 1_000_000_000 + Int64(birth.tv_nsec)
            var records = try host.records()
            records.pending = .init(operation: .replaceEntry, destination: host.home.path, stage: stageName,
                                    stageIdentity: staged, new: nil, old: nil,
                                    entry: .init(kind: .adopt, folder: folder, revision: 3, newHash: sha256(loader),
                                                 newMode: 0o600, newBirth: stagedBirth,
                                                 oldHash: sha256(try XCTUnwrap(before["extension.mjs"])),
                                                 oldIdentity: original))
            try host.writeRecords(records)
            XCTAssertThrowsError(try legacyRecords(host))
            if checkpoint != "before swap" {
                XCTAssertEqual(renamex_np(stage.path, host.entry.path, UInt32(RENAME_SWAP)), 0)
            }
            var preserved = original
            if checkpoint == "replacement inode" {
                try replaceFileWithSameBytesAndMode(host.entry, savingOriginalAt: host.root.appendingPathComponent("ours"))
            }
            if checkpoint == "after retirement" {
                try FileManager.default.moveItem(at: stage, to: host.staging.appendingPathComponent("replaced-fixture"))
            }
            if checkpoint == "before swap" { preserved = staged }

            let recovered = deployer.run(.automatic)
            let installed = checkpoint == "after swap" || checkpoint == "after retirement"
            XCTAssertEqual(recovered.state, installed ? .installed : .userManaged, checkpoint)
            XCTAssertEqual(recovered.adopted, installed, checkpoint)
            XCTAssertEqual(recovered.keptCopies, 1, checkpoint)
            let recoveredRecords = try host.records()
            XCTAssertNil(recoveredRecords.pending)
            XCTAssertEqual(recoveredRecords.receipts[host.home.path]?.copy.entryIdentity, installed ? staged : nil, checkpoint)
            XCTAssertEqual(recoveredRecords.receipts[host.home.path]?.copy.entryBirth, installed ? stagedBirth : nil, checkpoint)
            XCTAssertNoThrow(try legacyRecords(host), checkpoint)
            XCTAssertEqual(try identityText(at: host.target), folder, checkpoint)
            XCTAssertEqual(try entryIdentities(in: host.target).filter { $0.key != "extension.mjs" }, extras, checkpoint)
            let kept = try XCTUnwrap(try names(host.staging).first)
            XCTAssertEqual(try identityText(at: host.staging.appendingPathComponent(kept)), preserved, checkpoint)
            for name in extras.keys {
                XCTAssertEqual(try Data(contentsOf: host.target.appendingPathComponent(name)), before[name], checkpoint)
            }
            XCTAssertEqual(deployer.run(.automatic), recovered, checkpoint)
        }
    }

    func testUnreleasedRecordsAreNotRewrittenAndPauseStillPersists() throws {
        let host = try fixture()
        try directory(host.home)
        let deployer = host.deployer()
        XCTAssertEqual(deployer.run(.automatic).state, .installed)
        let entries = try entryIdentities(in: host.target)
        let kept = try host.seedStaging(["kept-legacy"])
        var historical = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: host.state)) as? [String: Any])
        historical["version"] = 2
        historical["automaticSetup"] = false
        historical["unreturned"] = [["folder": "kept-legacy", "files": ["extension.mjs"]]]
        let original = try JSONSerialization.data(withJSONObject: historical)
        try original.write(to: host.state)
        let stateIdentity = try identityText(at: host.state)
        for action in [CopilotObserverDeployer.Action.automatic, .install, .remove, .setAutomaticSetup(false)] {
            let refused = deployer.run(action)
            XCTAssertEqual(refused.state, .failed(.records))
            XCTAssertEqual(try Data(contentsOf: host.state), original)
            XCTAssertEqual(try identityText(at: host.state), stateIdentity)
            XCTAssertEqual(try entryIdentities(in: host.target), entries)
            XCTAssertEqual(try host.stagingSnapshots(), kept)
        }
        XCTAssertEqual(try host.selection().state, .paused)
        XCTAssertEqual(deployer.run(.automatic).state, .failed(.records))
        XCTAssertEqual(try host.selection().state, .paused)
    }

    func testEditedAndByteIdenticalReplacementManagedCopiesAreRefused() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(4)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let original = try host.snapshot(at: host.target, revision: 3)
        let priorReceipt = try host.records().receipts
        let extensionFile = host.target.appendingPathComponent("extension.mjs")
        let edited = Data("// user edited".utf8)
        try edited.write(to: extensionFile)
        for action in [CopilotObserverDeployer.Action.update, .remove] {
            XCTAssertEqual(host.deployer(revision: 4).run(action).state, .modified)
            XCTAssertEqual(try Data(contentsOf: extensionFile), edited)
        }
        let backup = host.root.appendingPathComponent("old-managed")
        try FileManager.default.moveItem(at: host.target, to: backup)
        try host.writeCopy(at: host.target, revision: 3)
        XCTAssertNotEqual(try host.snapshot(at: host.target, revision: 3).identity, original.identity)
        XCTAssertEqual(host.deployer(revision: 4).run(.update).state, .modified)
        XCTAssertEqual(host.deployer(revision: 4).run(.remove).state, .modified)
        try assertCopy(host.target, matches: host.contents(revision: 3))
        XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("extension.mjs")), edited)
        XCTAssertEqual(try host.records().receipts, priorReceipt)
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
        try assertCopy(host.target, matches: host.contents(revision: 3))
    }

    func testRetirementUsesOpenStagingDescriptorAfterStagingParentReplacement() throws {
        let host = try fixture()
        try directory(host.home)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let store = try XCTUnwrap(CopilotObserverDeployer.Store.open(appData: host.appData, uid: getuid()))
        let stage = "stage-" + String(repeating: "1", count: 32)
        let original = try host.snapshot(at: host.target, revision: 3)
        let originalFiles = try entryIdentities(in: host.target)
        try FileManager.default.moveItem(at: host.target, to: host.staging.appendingPathComponent(stage))

        // Deterministic descriptor-level substitution, not a timed deployment race.
        let originalStore = host.root.appendingPathComponent("moved-store")
        let unrelatedStore = host.root.appendingPathComponent("unrelated-store")
        let unrelatedStaging = unrelatedStore.appendingPathComponent("staging")
        try directory(unrelatedStore)
        try directory(unrelatedStaging)
        let foreign = unrelatedStaging.appendingPathComponent(stage)
        try host.writeCopy(at: foreign, revision: 4)
        let foreignBefore = try host.snapshot(at: foreign, revision: 4)
        let foreignFiles = try entryIdentities(in: foreign)
        try FileManager.default.moveItem(at: host.store, to: originalStore)
        try FileManager.default.createSymbolicLink(at: host.store, withDestinationURL: unrelatedStore)

        store.relocate(stage, prefix: "removed-")
        let actualStaging = originalStore.appendingPathComponent("staging")
        let retired = try assertRetired(host, copy: original, in: actualStaging)
        XCTAssertEqual(try names(actualStaging), [retired.lastPathComponent])
        XCTAssertEqual(try entryIdentities(in: retired), originalFiles)
        XCTAssertEqual(try names(unrelatedStaging), [stage])
        XCTAssertEqual(try host.snapshot(at: foreign, revision: 4), foreignBefore)
        XCTAssertEqual(try entryIdentities(in: foreign), foreignFiles)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: host.store.path), unrelatedStore.path)
    }

    func testManagedCopyWithWritableFolderOrFileIsNeverChanged() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(4)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let stateBefore = try host.records().receipts
        let file = host.target.appendingPathComponent("extension.mjs")
        let originalFile = try diskStat(file)
        for item in [host.target, file] {
            let originalMode = try mode(item)
            for unsafeBit: mode_t in [0o020, 0o002] {
                let unsafeMode = originalMode | unsafeBit
                XCTAssertEqual(chmod(item.path, unsafeMode), 0)
                let unsafeCopy = try host.snapshot(at: host.target, revision: 3)
                for action in [CopilotObserverDeployer.Action.update, .remove] {
                    let result = host.deployer(revision: 4).run(action)
                    XCTAssertEqual(result.state, .modified, "\(item.lastPathComponent) \(unsafeMode) \(action)")
                    XCTAssertFalse(result.canUpdate || result.canRemove)
                    XCTAssertNil(result.installedRevision)
                    XCTAssertEqual(try host.snapshot(at: host.target, revision: 3), unsafeCopy)
                    XCTAssertEqual(try diskStat(file).st_ino, originalFile.st_ino)
                    XCTAssertEqual(try mode(item), unsafeMode)
                    XCTAssertEqual(try host.records().receipts, stateBefore)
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
        try host.writePayload(4)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let upgrade = host.deployer(revision: 4)
        let original = try host.snapshot(at: host.target, revision: 3)
        let files = try entryIdentities(in: host.target)
        let file = host.target.appendingPathComponent("extension.mjs")
        let originalRecords = try host.records().receipts

        let changes: [(URL, mode_t, mode_t)] = [(file, 0o600, 0o644), (host.target, 0o700, 0o755)]
        for (path, oldMode, newMode) in changes {
            XCTAssertEqual(try mode(path), oldMode)
            XCTAssertEqual(chmod(path.path, newMode), 0)
            let chmodOnly = try host.snapshot(at: host.target, revision: 3)
            XCTAssertEqual(chmodOnly.identity, original.identity)
            XCTAssertEqual(chmodOnly.files, original.files)
            for action in [CopilotObserverDeployer.Action.update, .remove] {
                let refused = upgrade.run(action)
                XCTAssertEqual(refused.state, .modified)
                XCTAssertFalse(refused.canUpdate || refused.canRemove)
                XCTAssertEqual(try host.snapshot(at: host.target, revision: 3), chmodOnly)
                XCTAssertEqual(try entryIdentities(in: host.target), files)
                XCTAssertEqual(try mode(path), newMode)
                XCTAssertEqual(try host.records().receipts, originalRecords)
                XCTAssertEqual(try names(host.staging), [])
            }
            XCTAssertEqual(chmod(path.path, oldMode), 0)
            XCTAssertEqual(host.deployer().run(.automatic).state, .installed, "Restoring the exact mode restores trust")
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
            XCTAssertEqual(try host.snapshot(at: host.target, revision: 3), original)
            XCTAssertEqual(try entryIdentities(in: host.target), files)
            XCTAssertEqual(try Data(contentsOf: host.state), legacy)
            XCTAssertEqual(try names(host.staging), [])
        }
    }

    func testInstallAndAutomaticNeverDowngradeAfterRemovalOrDeletion() throws {
        for removedThroughApp in [true, false] {
            let host = try fixture()
            try directory(host.home)
            try host.writePayload(4)
            let newer = host.deployer(revision: 4)
            XCTAssertEqual(newer.run(.automatic).state, .installed)
            let revisionTwo = try host.snapshot(at: host.target, revision: 4)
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
                XCTAssertEqual(blocked.bundledRevision, 3)
                XCTAssertEqual(blocked.recordedRevision, 4)
                XCTAssertNil(blocked.installedRevision)
                XCTAssertFalse(blocked.canInstall || blocked.canRemove || blocked.canUpdate)
                XCTAssertEqual(try names(host.extensions), [])
                let receipt = try XCTUnwrap(try host.records().receipts[host.home.path])
                XCTAssertEqual(receipt.status, removedThroughApp ? .removed : .deletedByUser)
                XCTAssertEqual(receipt.copy, revisionTwo)
            }
            try host.write(host.standalone(revision: 3), at: host.target)
            let manual = older.run(.automatic)
            XCTAssertEqual(manual.state, .userManaged)
            XCTAssertNil(manual.adoptionOffer, "Adoption must not lower a newer receipt's recorded revision")
            XCTAssertEqual(try host.records().receipts[host.home.path]?.copy, revisionTwo)
            try FileManager.default.moveItem(at: host.target, to: host.root.appendingPathComponent("older-manual"))
            XCTAssertEqual(newer.run(.install).installedRevision, 4)
            try assertCopy(host.target, matches: host.contents(revision: 4))
        }
    }

    func testKeptCapRefusesFreshPlacementWithoutCreatingExtensionsOrReceipt() throws {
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
                XCTAssertEqual(try host.records().receipts, [:])
                XCTAssertNil(try host.records().pending)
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
        try host.writePayload(4)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let installed = try host.snapshot(at: host.target, revision: 3)
        let installedFiles = try entryIdentities(in: host.target)
        let otherHome = host.root.appendingPathComponent("other-cli-home")
        try directory(otherHome)
        let older = host.deployer(environment: otherHome.path)
        for count in 1...16 {
            XCTAssertEqual(older.run(.install).state, .installed)
            let previous = try host.snapshot(at: host.target(in: otherHome), revision: 3)
            let result = older.run(.remove)
            XCTAssertEqual(result.state, .removed)
            XCTAssertEqual(result.keptCopies, count)
            _ = try assertRetired(host, copy: previous)
        }
        let kept = try host.stagingSnapshots()
        XCTAssertEqual(kept.count, 16)
        XCTAssertTrue(kept.keys.allSatisfy { $0.hasPrefix("removed-") })
        let records = try host.records().receipts
        let upgrade = host.deployer(revision: 4)

        for action in [CopilotObserverDeployer.Action.automatic, .update] {
            let blocked = upgrade.run(action)
            XCTAssertEqual(blocked.state, .failed(.tooManyKept))
            XCTAssertEqual(blocked.keptCopies, 16)
            XCTAssertEqual(blocked.installedRevision, 3)
            XCTAssertTrue(blocked.canRetry)
            XCTAssertTrue(blocked.canRemove, "A cap-blocked update must not hide Remove for the unchanged managed copy")
            XCTAssertEqual(try host.snapshot(at: host.target, revision: 3), installed)
            XCTAssertEqual(try entryIdentities(in: host.target), installedFiles)
            XCTAssertEqual(try host.records().receipts, records)
            XCTAssertNil(try host.records().pending)
            XCTAssertEqual(try host.stagingSnapshots(), kept)
        }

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
            XCTAssertEqual(try host.snapshot(at: reviewedCopy, revision: 3), kept[reviewed])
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
        try assertCopy(host.target, matches: host.contents(revision: 4))
    }

    func testExplicitUpdateAndRemoveOfAFreshDestinationDoNotInstall() throws {
        for action in [CopilotObserverDeployer.Action.update, .remove] {
            let host = try fixture()
            try directory(host.home)
            let result = host.deployer().run(action)
            XCTAssertFalse(result.canRemove, "A fresh destination has no managed copy to \(action)")
            XCTAssertEqual(try names(host.home), [], "\(action) must not create extensions or install anything")
            XCTAssertEqual(try host.records().receipts, [:], "\(action) must not claim ownership")
            XCTAssertNil(try host.records().pending)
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
        try assertCopy(host.target(in: chosen), matches: host.contents(revision: 3))
        XCTAssertEqual(try names(alternate), [])
        XCTAssertEqual(visible.run(.chooseHome(nil)).homeSource, .environment)
        try assertCopy(host.target(in: alternate), matches: host.contents(revision: 3))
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
        XCTAssertEqual(try host.records().receipts, [:])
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
        XCTAssertEqual(try host.records().receipts, [:])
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
        XCTAssertEqual(try host.records().receipts, [:])
        XCTAssertEqual(flock(lock, LOCK_UN), 0)

        let malformed = Data("invalid records".utf8)
        try malformed.write(to: host.state)
        XCTAssertEqual(host.deployer().run(.automatic).state, .failed(.records))
        XCTAssertEqual(try Data(contentsOf: host.state), malformed)
        XCTAssertEqual(try names(host.home), [])
        try FileManager.default.removeItem(at: host.state)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        try assertCopy(host.target, matches: host.contents(revision: 3))
    }

    func testInterruptedInstallClaimsOnlyThePublishedIdentity() throws {
        let host = try fixture()
        try directory(host.home)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let installed = try host.snapshot(at: host.target, revision: 3)
        let stage = "stage-" + String(repeating: "a", count: 32)
        let intent = CopilotObserverDeployer.Pending(operation: .install, destination: host.home.path,
                                                     stage: stage, stageIdentity: installed.identity,
                                                     new: installed, old: nil)

        // Simulate a stop after publication but before the receipt was committed.
        try host.writeRecords(.init(pending: intent))
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        XCTAssertEqual(try host.records().receipts[host.home.path]?.copy, installed)
        XCTAssertNil(try host.records().pending)
        XCTAssertEqual(try host.snapshot(at: host.target, revision: 3), installed)

        // Same bytes under the target name, but from a different directory.
        try FileManager.default.moveItem(at: host.target, to: host.staging.appendingPathComponent(stage))
        try host.writeCopy(at: host.target, revision: 3)
        try host.writeRecords(.init(pending: intent))
        XCTAssertEqual(host.deployer().run(.automatic).state, .userManaged)
        XCTAssertEqual(try host.records().receipts, [:])
        XCTAssertNil(try host.records().pending)
        try assertCopy(host.target, matches: host.contents(revision: 3))
        let retired = try assertRetired(host, copy: installed)
        XCTAssertEqual(try names(host.staging), [retired.lastPathComponent])
    }

    func testInterruptedUpdateRestoresChangedOldCopyAndInterruptedRemovalCommitsTombstone() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(4)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        let stage = "stage-" + String(repeating: "b", count: 32)
        let staged = host.staging.appendingPathComponent(stage)
        var records = try host.records()
        let old = try XCTUnwrap(records.receipts[host.home.path]?.copy)
        let oldEntries = try entryIdentities(in: host.target)
        try FileManager.default.moveItem(at: host.target, to: staged)
        try host.writeCopy(at: host.target, revision: 4)
        let new = try host.snapshot(at: host.target, revision: 4)
        let newEntries = try entryIdentities(in: host.target)
        let edit = Data("// old copy changed".utf8)
        try edit.write(to: staged.appendingPathComponent("extension.mjs"))
        records.pending = .init(operation: .update, destination: host.home.path, stage: stage,
                                stageIdentity: new.identity, new: new, old: old)
        try host.writeRecords(records)

        let deployer = host.deployer(revision: 4)
        let recovered = deployer.run(.automatic)
        XCTAssertEqual(recovered.state, .modified)
        XCTAssertNil(recovered.installedRevision)
        XCTAssertNil(recovered.notice)
        XCTAssertEqual(recovered.keptCopies, 1)
        let kept = try XCTUnwrap(try names(host.staging).first)
        let backup = host.staging.appendingPathComponent(kept)
        var expectedOld = host.contents(revision: 3)
        expectedOld["extension.mjs"] = edit
        try assertCopy(host.target, matches: expectedOld)
        XCTAssertEqual(try identityText(at: host.target), old.identity)
        XCTAssertEqual(try entryIdentities(in: host.target), oldEntries)
        try assertCopy(backup, matches: host.contents(revision: 4))
        XCTAssertEqual(try host.snapshot(at: backup, revision: 4), new)
        XCTAssertEqual(try entryIdentities(in: backup), newEntries)
        XCTAssertEqual(try names(host.staging), [kept])

        records = try host.records()
        XCTAssertNil(records.pending)
        XCTAssertEqual(records.receipts[host.home.path]?.copy, old)
        // Move the changed copy aside by hand, then install a new verified
        // copy for the separate interrupted-removal checkpoint.
        let movedByUser = host.root.appendingPathComponent("user-moved-old-copy")
        try FileManager.default.moveItem(at: host.target, to: movedByUser)
        XCTAssertEqual(deployer.run(.install).state, .installed)
        records = try host.records()
        let installed = try XCTUnwrap(records.receipts[host.home.path]?.copy)
        try FileManager.default.moveItem(at: host.target, to: staged)
        records.pending = .init(operation: .remove, destination: host.home.path, stage: stage,
                                stageIdentity: nil, new: nil, old: installed)
        try host.writeRecords(records)
        let removed = deployer.run(.automatic)
        XCTAssertEqual(removed.state, .removed)
        XCTAssertEqual(removed.keptCopies, 2)
        XCTAssertEqual(try host.records().receipts[host.home.path]?.status, .removed)
        XCTAssertNil(try host.records().pending)
        XCTAssertEqual(try names(host.extensions), [])
        let retired = try assertRetired(host, copy: installed)
        XCTAssertEqual(try names(host.staging), [kept, retired.lastPathComponent])
        try assertCopy(backup, matches: host.contents(revision: 4))
        try assertCopy(movedByUser, matches: expectedOld)
    }

    func testInterruptedSwapNeverClaimsNewTargetWithForeignOrAbsentDisplacedCopy() throws {
        for extraCount in [0, 1, 17] {
            let host = try fixture()
            try directory(host.home)
            try host.writePayload(4)
            XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
            var records = try host.records()
            let old = try XCTUnwrap(records.receipts[host.home.path]?.copy)
            let backup = host.root.appendingPathComponent("previous-target")
            try FileManager.default.moveItem(at: host.target, to: backup)
            try host.writeCopy(at: host.target, revision: 4)
            let new = try host.snapshot(at: host.target, revision: 4)
            let stage = "stage-" + String(repeating: "c", count: 32)
            let staged = host.staging.appendingPathComponent(stage)
            var expected = host.contents(revision: 3)
            if extraCount > 0 {
                try host.writeCopy(at: staged, revision: 3)
                for index in 0..<extraCount {
                    let name = "local-notes-\(index).txt"
                    let extra = Data("foreign note \(index)".utf8)
                    try extra.write(to: staged.appendingPathComponent(name))
                    expected[name] = extra
                }
            }
            let foreign = extraCount > 0 ? try host.snapshot(at: staged, revision: 3) : nil
            let foreignEntries = extraCount > 0 ? try entryIdentities(in: staged) : [:]
            XCTAssertNotEqual(foreign?.identity, old.identity)
            XCTAssertNotEqual(foreign?.identity, new.identity)
            records.pending = .init(operation: .update, destination: host.home.path, stage: stage,
                                    stageIdentity: new.identity, new: new, old: old)
            try host.writeRecords(records)

            let deployer = host.deployer(revision: 4)
            let recovered = deployer.run(.automatic)
            XCTAssertEqual(recovered.state, .modified)
            XCTAssertNil(recovered.installedRevision)
            XCTAssertFalse(recovered.canRemove || recovered.canUpdate)
            XCTAssertEqual(try host.records().receipts[host.home.path]?.copy, old)
            XCTAssertEqual(try host.snapshot(at: host.target, revision: 4), new)
            XCTAssertEqual(try host.snapshot(at: backup, revision: 3), old)
            XCTAssertNil(try host.records().pending)

            if let foreign {
                XCTAssertEqual(recovered.keptCopies, 1)
                let kept = try assertKept(host, copy: foreign, bytes: expected)
                XCTAssertEqual(try names(host.staging), [kept.lastPathComponent])
                XCTAssertEqual(try entryIdentities(in: kept), foreignEntries)
            } else {
                XCTAssertEqual(recovered.keptCopies, 0)
                XCTAssertEqual(try names(host.staging), [])
            }
            XCTAssertEqual(deployer.run(.automatic).keptCopies, recovered.keptCopies)
        }
    }

    func testLegacyInterruptedUpdateWithoutStageIdentityKeepsNonemptyStage() throws {
        let host = try fixture()
        try directory(host.home)
        try host.writePayload(4)
        XCTAssertEqual(host.deployer().run(.automatic).state, .installed)
        var records = try host.records()
        records.automaticSetup = false // Isolate recovery from a subsequent new automatic update.
        let old = try XCTUnwrap(records.receipts[host.home.path]?.copy)
        let stage = "stage-" + String(repeating: "d", count: 32)
        let staged = host.staging.appendingPathComponent(stage)
        try host.writeCopy(at: staged, revision: 4)
        let new = try host.snapshot(at: staged, revision: 4)
        records.pending = .init(operation: .update, destination: host.home.path, stage: stage,
                                stageIdentity: nil, new: new, old: old)
        try host.writeRecords(records)

        let recovered = host.deployer(revision: 4).run(.automatic)
        XCTAssertEqual(recovered.state, .updateAvailable)
        XCTAssertEqual(recovered.keptCopies, 1)
        let kept = try assertKept(host, copy: new, bytes: host.contents(revision: 4))
        XCTAssertEqual(try host.records().receipts[host.home.path]?.copy, old)
        XCTAssertEqual(try host.snapshot(at: host.target, revision: 3), old)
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
            let before = try host.snapshot(at: empty, revision: 3)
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
            XCTAssertEqual(try host.snapshot(at: retained, revision: 3), before)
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
        try host.writeCopy(at: unrelated, revision: 3)
        let before = try host.snapshot(at: unrelated, revision: 3)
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
        XCTAssertEqual(try host.snapshot(at: unrelated, revision: 3), before)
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
        let contents = host.contents(revision: 3)
        try directory(staged, mode: 0o750)
        let note = Data("user note on an empty folder".utf8)
        try setStageNote(note, at: staged)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: staged.path)
        let emptyBefore = try host.snapshot(at: staged, revision: 3)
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
        let partial = try host.snapshot(at: staged, revision: 3)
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

        try host.writeCopy(at: staged, revision: 3)
        var unexpected = contents
        unexpected["local-notes.txt"] = Data("keep this whole folder".utf8)
        try XCTUnwrap(unexpected["local-notes.txt"]).write(to: staged.appendingPathComponent("local-notes.txt"))
        let withExtra = try host.snapshot(at: staged, revision: 3)
        let extraFiles = try entryIdentities(in: staged)
        try host.writeRecords(.init(automaticSetup: false, pending: .init(
            operation: .install, destination: host.home.path, stage: stage,
            stageIdentity: withExtra.identity, new: nil, old: nil
        )))
        XCTAssertEqual(deployer.run(.automatic).keptCopies, 3)
        XCTAssertEqual(try entryIdentities(in: assertKept(host, copy: withExtra, bytes: unexpected)), extraFiles)
        try assertCopy(retainedPartial, matches: ["LICENSE": license])
        XCTAssertEqual(try host.snapshot(at: retainedEmpty, revision: 3), emptyBefore)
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
        let before = try host.snapshot(at: staged, revision: 3)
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
        XCTAssertEqual(try host.snapshot(at: staged, revision: 3), before)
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

    private func assertStaleAdoptionRefused(
        _ host: Fixture, offer: CopilotObserverAdoptionOffer, reason: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let copy = try host.snapshot(at: host.target, revision: 3)
        let entries = try entryIdentities(in: host.target)
        let outcome = host.deployer().run(.adopt(offer))
        XCTAssertEqual(outcome.state, .userManaged, reason, file: file, line: line)
        XCTAssertEqual(outcome.notice, .adoptionOutdated, reason, file: file, line: line)
        XCTAssertTrue(outcome.canAdopt, "A fresh confirmation is still possible: \(reason)", file: file, line: line)
        XCTAssertFalse(outcome.canRemove || outcome.canUpdate, reason, file: file, line: line)
        XCTAssertEqual(try host.snapshot(at: host.target, revision: 3), copy, reason, file: file, line: line)
        XCTAssertEqual(try entryIdentities(in: host.target), entries, reason, file: file, line: line)
        XCTAssertEqual(try host.records().receipts, [:], reason, file: file, line: line)
        XCTAssertEqual(try names(host.staging), [], reason, file: file, line: line)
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
        let entries = try names(staging).filter { $0.hasPrefix("removed-") || $0.hasPrefix("replaced-") }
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
    var selectionFile: URL { store.appendingPathComponent("selection.json") }
    var entry: URL { target.appendingPathComponent("extension.mjs") }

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
            try writePayload(3)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func deployer(revision: Int = 3, environment: String? = nil, bundled: Bool = true,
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
            (name, try snapshot(at: staging.appendingPathComponent(name), revision: 3))
        })
    }

    func standalone(revision: Int) -> [String: Data] {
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

    func contents(revision: Int) -> [String: Data] {
        revision < 3 ? standalone(revision: revision) : [
            "extension.mjs": Data("// fixed loader \(revision)".utf8),
            "LICENSE": Data("synthetic license".utf8),
        ]
    }

    func writeCopy(at destination: URL, revision: Int) throws {
        try write(contents(revision: revision), at: destination)
    }

    func write(_ files: [String: Data], at destination: URL) throws {
        try directory(destination)
        for (name, bytes) in files {
            let file = destination.appendingPathComponent(name)
            try bytes.write(to: file)
            XCTAssertEqual(chmod(file.path, 0o600), 0)
        }
    }

    func writeManualCopy() throws -> [String: Data] {
        try directory(home)
        try directory(extensions, mode: 0o755)
        try directory(target, mode: 0o750)
        var files = standalone(revision: 3)
        files["LICENSE"] = nil
        files["feed-writer.test.mjs"] = Data("// local feed writer test".utf8)
        files["observer-core.test.mjs"] = Data("// local observer core test".utf8)
        for (name, data) in files {
            let file = target.appendingPathComponent(name)
            try data.write(to: file)
            XCTAssertEqual(chmod(file.path, name == "extension.mjs" ? 0o750 : 0o644), 0)
        }
        return files
    }

    func writePayload(_ revision: Int, entryRevision: Int? = nil, sourceRevision: Int? = nil,
                      historicalRevisions: [Int] = [1]) throws {
        let path = payload(revision)
        var files = standalone(revision: sourceRevision ?? revision)
        files["loader.mjs"] = contents(revision: entryRevision ?? revision)["extension.mjs"]
        if !FileManager.default.fileExists(atPath: path.path) { try directory(path) }
        for (name, data) in files { try data.write(to: path.appendingPathComponent(name)) }
        let manifest: [String: Any] = [
            "format": "agentic-watcher-observer-payload", "version": 2,
            "revision": revision, "entryRevision": entryRevision ?? revision, "files": files.mapValues(sha256),
            "modules": ["observer-core.mjs", "feed-writer.mjs", "extension.mjs"],
            "adoptable": [sha256(try XCTUnwrap(files["extension.mjs"]))] + (try historicalRevisions.map {
                sha256(try XCTUnwrap(standalone(revision: $0)["extension.mjs"]))
            }),
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: path.appendingPathComponent("manifest.json"))
    }

    func selection() throws -> CopilotObserverDeployer.Selection {
        try JSONDecoder().decode(CopilotObserverDeployer.Selection.self, from: Data(contentsOf: selectionFile))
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
            let info = try diskStat(file)
            modes[name] = Int(info.st_mode & 0o7777)
        }
        return .init(identity: try identityText(at: path), revision: revision, files: hashes,
                     directoryMode: Int(try diskStat(path).st_mode & 0o7777), fileModes: modes)
    }
}

private func directory(_ path: URL, mode: mode_t = 0o700) throws {
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    guard chmod(path.path, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private func replaceDirectoryKeepingChildren(_ path: URL, under root: URL) throws {
    let before = try identityText(at: path)
    let originalMode = try mode(path)
    let moved = root.appendingPathComponent("original-\(UUID().uuidString)")
    try FileManager.default.moveItem(at: path, to: moved)
    try directory(path, mode: originalMode)
    for name in try names(moved) {
        try FileManager.default.moveItem(at: moved.appendingPathComponent(name), to: path.appendingPathComponent(name))
    }
    XCTAssertNotEqual(try identityText(at: path), before)
}

private func replaceFileWithSameBytesAndMode(_ path: URL, savingOriginalAt aside: URL) throws {
    let originalMode = try mode(path)
    try FileManager.default.moveItem(at: path, to: aside)
    try Data(contentsOf: aside).write(to: path)
    XCTAssertEqual(chmod(path.path, originalMode), 0)
    XCTAssertNotEqual(try identityText(at: path), try identityText(at: aside))
}

private func diskStat(_ path: URL) throws -> stat {
    var info = stat()
    guard lstat(path.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return info
}

private func mode(_ path: URL) throws -> mode_t { try diskStat(path).st_mode & 0o777 }

// Decode the old persisted fields and, crucially, the old three-value
// operation enum. No old binary, install, or CLI session is involved.
private struct LegacyRecords: Decodable {
    struct Pending: Decodable {
        enum Operation: String, Decodable { case install, update, remove }
        let operation: Operation
    }
    let version: Int
    let automaticSetup: Bool
    let pending: Pending?
}

private func legacyRecords(_ host: Fixture) throws -> LegacyRecords {
    try JSONDecoder().decode(LegacyRecords.self, from: Data(contentsOf: host.state))
}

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
