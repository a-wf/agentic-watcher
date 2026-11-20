import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class PetLibraryTests: XCTestCase {
    private func publish(_ store: PetLibraryStore, _ package: ValidatedPetPackage, now: Date) async throws -> PetRecord {
        try await store.publish(package, source: .localArchive, usageConfirmedAt: now, select: true, now: now)
    }

    func testOfflineReloadSelectionDisableRemovalPrivateFilesAndNoOriginalData() async throws {
        let home = try SyntheticHome(createRoots: false)
        let store = PetLibraryStore(location: .directory(home.url))
        let package = try PetTestFixtures.package()
        let record = try await publish(store, package, now: home.now)
        XCTAssertNotEqual(record.id, package.packageIdentifier)
        _ = try await store.setShowsPet(false)
        let reloaded = PetLibraryStore(location: .directory(home.url))
        let snapshot = await reloaded.load()
        XCTAssertEqual(snapshot.selectedID, record.id)
        XCTAssertFalse(snapshot.showsPet)
        XCTAssertEqual(snapshot.pets, [record])
        let sheet = try await reloaded.spriteSheet(for: record.id)
        XCTAssertEqual(sheet.image.width, 1536)
        let files = try FileManager.default.subpathsOfDirectory(atPath: home.path("Pets").path)
        XCTAssertEqual(Set(files), ["pets.json", record.id, "\(record.id)/spritesheet.png"])
        for (path, mode) in [("Pets", 0o700), ("Pets/pets.json", 0o600),
                             ("Pets/\(record.id)", 0o700), ("Pets/\(record.id)/spritesheet.png", 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: home.path(path).path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, mode)
        }
        let persisted = try String(contentsOf: home.path("Pets/pets.json"), encoding: .utf8)
        for forbidden in [home.url.path, ".copilot", "events.jsonl", ".zip", "prompt", "toolCallId"] {
            XCTAssertFalse(persisted.contains(forbidden), "Only pet metadata/selection should persist")
        }
        XCTAssertEqual(record.source, .localArchive)
        XCTAssertNil(record.source.petdex)
        XCTAssertEqual(record.usageConfirmedAt, home.now)
        let cleared = try await reloaded.select(nil)
        XCTAssertNil(cleared.selectedID)
        _ = try await reloaded.setShowsPet(true)
        let removed = try await reloaded.remove(record.id)
        XCTAssertTrue(removed.pets.isEmpty)
        XCTAssertNil(removed.selectedID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path("Pets/\(record.id)").path))
    }

    func testCorruptIndexPreservedUntilChangeAndUnknownSelectionClearedOnReload() async throws {
        let home = try SyntheticHome(createRoots: false)
        let first = PetLibraryStore(location: .directory(home.url))
        let record = try await publish(first, PetTestFixtures.package(), now: home.now)
        let indexURL = home.path("Pets/pets.json")
        var index = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as? [String: Any])
        index["selectedID"] = UUID().uuidString.lowercased()
        try PetTestFixtures.json(index).write(to: indexURL)
        let missingSelection = await PetLibraryStore(location: .directory(home.url)).load()
        XCTAssertNil(missingSelection.selectedID)
        XCTAssertEqual(missingSelection.pets.count, 1)
        let corrupt = Data("{synthetic-corrupt".utf8)
        try corrupt.write(to: indexURL)
        let reload = PetLibraryStore(location: .directory(home.url))
        let unreadable = await reload.load()
        XCTAssertEqual(unreadable.status, .unreadable)
        XCTAssertTrue(unreadable.pets.isEmpty)
        XCTAssertEqual(try Data(contentsOf: indexURL), corrupt, "Read alone must not replace corrupt index")
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.path("Pets/\(record.id)/spritesheet.png").path))
        _ = try await reload.setShowsPet(false)
        XCTAssertEqual(try Data(contentsOf: home.path("Pets/pets.json.unreadable")), corrupt)
        let changed = await PetLibraryStore(location: .directory(home.url)).load()
        XCTAssertEqual(changed.status, .ready)
        XCTAssertFalse(changed.showsPet)
    }

    func testMissingDamagedOrLinkedSheetDoesNotDestroyMetadata() async throws {
        let home = try SyntheticHome(createRoots: false)
        let store = PetLibraryStore(location: .directory(home.url))
        let record = try await publish(store, PetTestFixtures.package(), now: home.now)
        let sheetURL = home.path("Pets/\(record.id)/spritesheet.png")
        try Data("not PNG".utf8).write(to: sheetURL)
        do { _ = try await store.spriteSheet(for: record.id); XCTFail("Damaged sheet accepted") }
        catch { XCTAssertEqual(error as? PetLibraryError, .sheetUnreadable) }
        try FileManager.default.removeItem(at: sheetURL)
        do { _ = try await store.spriteSheet(for: record.id); XCTFail("Missing sheet accepted") }
        catch { XCTAssertEqual(error as? PetLibraryError, .sheetUnreadable) }
        let outside = try home.write("synthetic-outside.png", PetTestFixtures.png())
        try FileManager.default.createSymbolicLink(at: sheetURL, withDestinationURL: outside)
        do { _ = try await store.spriteSheet(for: record.id); XCTFail("Linked sheet accepted") }
        catch { XCTAssertEqual(error as? PetLibraryError, .sheetUnreadable) }
        let snapshot = await store.snapshot
        XCTAssertEqual(snapshot.pets, [record])
        XCTAssertEqual(snapshot.selectedID, record.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testInMemoryLimitAndMissingIDsLeavePreviousStateUnchanged() async throws {
        let store = PetLibraryStore(location: .inMemory)
        let package = try PetTestFixtures.package()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        for _ in 0..<PetLibraryStore.maxPets { _ = try await publish(store, package, now: now) }
        let full = await store.snapshot
        XCTAssertTrue(full.isFull)
        XCTAssertEqual(full.status, .memoryOnly)
        do { _ = try await publish(store, package, now: now); XCTFail("Library exceeded cap") }
        catch { XCTAssertEqual(error as? PetLibraryError, .limitReached) }
        for remove in [false, true] {
            do {
                if remove { _ = try await store.remove("unknown") }
                else { _ = try await store.select("unknown") }
                XCTFail("Unknown ID accepted")
            } catch { XCTAssertEqual(error as? PetLibraryError, .notFound) }
        }
        let unchanged = await store.snapshot
        XCTAssertEqual(unchanged, full)
    }

    func testUnusableOrLinkedRootAndFailedIndexWriteDoNotPublishPartialPet() async throws {
        let home = try SyntheticHome(createRoots: false)
        let package = try PetTestFixtures.package()
        try home.write("Pets", "synthetic non-directory")
        let blocked = PetLibraryStore(location: .directory(home.url))
        let unavailable = await blocked.load()
        XCTAssertEqual(unavailable.status, .unavailable)
        do { _ = try await publish(blocked, package, now: home.now); XCTFail("Blocked storage accepted") }
        catch { XCTAssertEqual(error as? PetLibraryError, .storageFailed) }
        let empty = await blocked.snapshot
        XCTAssertTrue(empty.pets.isEmpty)
        XCTAssertEqual(try String(contentsOf: home.path("Pets"), encoding: .utf8), "synthetic non-directory")
        try FileManager.default.removeItem(at: home.path("Pets"))
        let outside = try home.directory("synthetic-outside")
        try FileManager.default.createSymbolicLink(at: home.path("Pets"), withDestinationURL: outside)
        let linked = PetLibraryStore(location: .directory(home.url))
        do { _ = try await publish(linked, package, now: home.now); XCTFail("Linked root accepted") }
        catch { XCTAssertEqual(error as? PetLibraryError, .storageFailed) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        try FileManager.default.removeItem(at: home.path("Pets"))
        let writeFailure = PetLibraryStore(location: .directory(home.url))
        _ = await writeFailure.load()
        // Introduce the index obstruction after loading, so this is a write
        // failure rather than the documented unreadable-index recovery flow.
        try home.directory("Pets/pets.json")
        do { _ = try await publish(writeFailure, package, now: home.now); XCTFail("Directory index was replaced") }
        catch { XCTAssertEqual(error as? PetLibraryError, .storageFailed) }
        let failed = await writeFailure.snapshot
        XCTAssertTrue(failed.pets.isEmpty)
        XCTAssertNil(failed.selectedID)
        let remains = try FileManager.default.contentsOfDirectory(atPath: home.path("Pets").path)
        XCTAssertFalse(remains.contains { PetLibraryStore.isGeneratedID($0) }, "Sheet publish must roll back")
    }

    func testCorruptIndexThenNewPetAndRelaunchPreserveUnlistedSheetAndRecoveryBackup() async throws {
        let home = try SyntheticHome(createRoots: false)
        let package = try PetTestFixtures.package()
        let original = try await publish(PetLibraryStore(location: .directory(home.url)), package, now: home.now)
        let originalSheet = home.path("Pets/\(original.id)/spritesheet.png")
        let sheetBytes = try Data(contentsOf: originalSheet)
        let corrupt = Data("{synthetic-corrupt-index-retention".utf8)
        try corrupt.write(to: home.path("Pets/pets.json"))
        let recovering = PetLibraryStore(location: .directory(home.url))
        let unreadable = await recovering.load()
        XCTAssertEqual(unreadable.status, .unreadable)
        XCTAssertTrue(unreadable.pets.isEmpty)
        XCTAssertEqual(try Data(contentsOf: originalSheet), sheetBytes)
        let added = try await publish(recovering, package, now: home.now.addingTimeInterval(1))
        XCTAssertEqual(try Data(contentsOf: home.path("Pets/pets.json.unreadable")), corrupt)
        for _ in 0..<2 {
            let relaunched = PetLibraryStore(location: .directory(home.url))
            let snapshot = await relaunched.load()
            XCTAssertEqual(snapshot.status, .ready)
            XCTAssertEqual(snapshot.pets.map(\.id), [added.id], "Recovery must not silently merge orphan metadata")
            XCTAssertEqual(snapshot.selectedID, added.id)
            XCTAssertEqual(try Data(contentsOf: originalSheet), sheetBytes,
                           "A readable replacement list must not authorize deleting recoverable old sheets")
            XCTAssertEqual(try Data(contentsOf: home.path("Pets/pets.json.unreadable")), corrupt)
            let sheet = try await relaunched.spriteSheet(for: added.id)
            XCTAssertEqual(sheet.version, .v1)
        }
    }

    func testMissingIndexWithEarlierSheetRemainsRecoverableAfterNewPetAndRelaunch() async throws {
        let home = try SyntheticHome(createRoots: false)
        let package = try PetTestFixtures.package()
        let original = try await publish(PetLibraryStore(location: .directory(home.url)), package, now: home.now)
        let originalSheet = home.path("Pets/\(original.id)/spritesheet.png")
        let sheetBytes = try Data(contentsOf: originalSheet)
        try FileManager.default.removeItem(at: home.path("Pets/pets.json"))
        let recovering = PetLibraryStore(location: .directory(home.url))
        let missing = await recovering.load()
        XCTAssertEqual(missing.status, .unreadable, "A missing index with earlier sheets is not a new empty library")
        XCTAssertTrue(missing.pets.isEmpty)
        XCTAssertNil(missing.selectedID)
        XCTAssertEqual(try Data(contentsOf: originalSheet), sheetBytes)
        let added = try await publish(recovering, package, now: home.now.addingTimeInterval(1))
        XCTAssertEqual(try Data(contentsOf: originalSheet), sheetBytes)
        let relaunched = PetLibraryStore(location: .directory(home.url))
        let snapshot = await relaunched.load()
        XCTAssertEqual(snapshot.status, .ready)
        XCTAssertEqual(snapshot.pets.map(\.id), [added.id])
        XCTAssertEqual(snapshot.selectedID, added.id)
        let retained = FileManager.default.fileExists(atPath: originalSheet.path)
        XCTAssertTrue(retained, "Replacing a missing index must not cause a later launch to delete the earlier sheet")
        if retained { XCTAssertEqual(try Data(contentsOf: originalSheet), sheetBytes) }
    }

    func testLaterUnreadableRecoveryNeverReplacesEarlierBackupOrDeletesEitherOrphan() async throws {
        let home = try SyntheticHome(createRoots: false)
        let package = try PetTestFixtures.package()
        let first = try await publish(PetLibraryStore(location: .directory(home.url)), package, now: home.now)
        let firstCorrupt = Data("{synthetic-first-unreadable".utf8)
        try firstCorrupt.write(to: home.path("Pets/pets.json"))
        let firstRecovery = PetLibraryStore(location: .directory(home.url))
        _ = await firstRecovery.load()
        let second = try await publish(firstRecovery, package, now: home.now.addingTimeInterval(1))
        let earlierBackup = home.path("Pets/pets.json.unreadable")
        XCTAssertEqual(try Data(contentsOf: earlierBackup), firstCorrupt)
        let secondCorrupt = Data("{synthetic-second-unreadable".utf8)
        try secondCorrupt.write(to: home.path("Pets/pets.json"))
        let secondRecovery = PetLibraryStore(location: .directory(home.url))
        let unreadable = await secondRecovery.load()
        XCTAssertEqual(unreadable.status, .unreadable)
        let third = try await publish(secondRecovery, package, now: home.now.addingTimeInterval(2))
        XCTAssertEqual(try Data(contentsOf: earlierBackup), firstCorrupt, "Exclusive recovery must not overwrite a backup")
        let names = try FileManager.default.contentsOfDirectory(atPath: home.path("Pets").path)
        let backups = names.filter { $0.hasPrefix("pets.json.unreadable") }
        XCTAssertEqual(backups.count, 2)
        let laterName = try XCTUnwrap(backups.first { $0 != "pets.json.unreadable" })
        XCTAssertTrue(PetLibraryStore.isGeneratedID(String(laterName.dropFirst("pets.json.unreadable.".count))))
        XCTAssertEqual(try Data(contentsOf: home.path("Pets/\(laterName)")), secondCorrupt)
        let relaunched = PetLibraryStore(location: .directory(home.url))
        let snapshot = await relaunched.load()
        XCTAssertEqual(snapshot.status, .ready)
        XCTAssertEqual(snapshot.pets.map(\.id), [third.id])
        for id in [first.id, second.id, third.id] {
            XCTAssertEqual(try Data(contentsOf: home.path("Pets/\(id)/spritesheet.png")), package.canonicalPNG)
        }
        XCTAssertEqual(try Data(contentsOf: earlierBackup), firstCorrupt)
        XCTAssertEqual(try Data(contentsOf: home.path("Pets/\(laterName)")), secondCorrupt)
    }
}
