import Combine
import Foundation
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

// Synthetic archives and private temporary stores only. The URL seam avoids
// NSOpenPanel; no app, preferences, real artwork, or live transport is used.
final class MultiPetZipC1Tests: XCTestCase {
    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Synthetic ZIP import did not settle within 5 seconds")
        throw URLError(.timedOut)
    }

    @MainActor
    private func controller(store: PetLibraryStore) -> PetController {
        PetController(store: store, client: PetdexClient(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MultiPetZipOfflineProtocol.self]
            return configuration
        }))
    }

    private func write(_ data: Data, named name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    @MainActor
    private func finished(_ pets: PetController) throws -> (summary: String, failures: [String]) {
        guard case .batchFinished(let summary, let failures) = pets.phase else {
            XCTFail("Expected a batch completion report, got \(pets.phase)")
            throw URLError(.unknown)
        }
        return (summary, failures)
    }

    @MainActor
    func testMixedBatchRequiresOneConsentPersistsValidPetsAndSelectsFirstSuccess() async throws {
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = try PetControllerFixtures.zip()
        let package = try PetPackageValidator.validate(zipData: zip)
        let store = PetLibraryStore(location: .directory(root))
        let previous = try await store.publish(
            package, source: .localArchive, usageConfirmedAt: .distantPast, select: true
        )
        let indexURL = root.appendingPathComponent("Pets/pets.json")
        let before = try Data(contentsOf: indexURL)
        let invalid = try write(Data("not a ZIP".utf8), named: "invalid-first.zip", in: root)
        // Valid files do not exist during review: selection must not read them.
        let firstValid = root.appendingPathComponent("first-valid.zip")
        let secondInvalid = root.appendingPathComponent("missing.zip")
        let secondValid = root.appendingPathComponent("second-valid.zip")
        let urls = [invalid, firstValid, secondInvalid, secondValid]
        let pets = controller(store: store)
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        XCTAssertFalse(pets.popoverVisible)
        pets.checkLocalZipFiles(urls)
        XCTAssertEqual(pets.phase, .reviewLocalBatch(urls))
        XCTAssertFalse(pets.popoverVisible, "ZIP selection must not open the panel")
        pets.setPopoverVisible(true)
        XCTAssertTrue(pets.popoverVisible)
        pets.setPopoverVisible(false)
        XCTAssertFalse(pets.popoverVisible)
        XCTAssertEqual(pets.phase, .reviewLocalBatch(urls), "Closing the panel must preserve batch review")
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
        XCTAssertTrue(pets.needsAttention)
        pets.confirmLocalBatch()
        XCTAssertEqual(pets.phase, .reviewLocalBatch(urls), "No work starts without the one rights decision")
        XCTAssertEqual(try Data(contentsOf: indexURL), before)
        XCTAssertEqual(pets.library.selectedID, previous.id)
        try zip.write(to: firstValid)
        try zip.write(to: secondValid)

        let beforeConsent = Date()
        pets.acknowledgesUnknownLicense = true
        pets.confirmLocalBatch()
        let afterConsent = Date()
        try await waitUntil { if case .batchFinished = pets.phase { return !pets.isBusy }; return false }
        let report = try finished(pets)
        XCTAssertTrue(report.summary.contains("Added 2 of 4 pets."))
        XCTAssertEqual(report.failures.count, 2)
        XCTAssertTrue(report.failures[0].hasPrefix("1. invalid-first.zip:"))
        XCTAssertTrue(report.failures[1].hasPrefix("3. missing.zip:"))
        XCTAssertTrue(report.failures[1].contains(PetPackageError.fileUnreadable.message))
        XCTAssertFalse(report.failures.joined().contains(root.path), "Reports must not reveal source paths")
        XCTAssertEqual(pets.library.pets.count, 3)
        let additions = Array(pets.library.pets.dropFirst())
        XCTAssertEqual(pets.library.selectedID, additions.first?.id, "Invalid first ZIP must not claim the selection")
        XCTAssertNotEqual(pets.library.selectedID, previous.id)
        XCTAssertEqual(Set(additions.map(\.usageConfirmedAt)).count, 1, "Both valid ZIPs use the same single consent")
        for record in additions {
            XCTAssertEqual(record.source, .localArchive)
            XCTAssertGreaterThanOrEqual(record.usageConfirmedAt, beforeConsent)
            XCTAssertLessThanOrEqual(record.usageConfirmedAt, afterConsent)
        }
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
        XCTAssertFalse(pets.isPublishing)
        XCTAssertNil(pets.libraryError)

        let reloaded = await PetLibraryStore(location: .directory(root)).load()
        XCTAssertEqual(reloaded.status, .ready)
        XCTAssertEqual(reloaded.pets.map(\.id), pets.library.pets.map(\.id))
        XCTAssertEqual(reloaded.selectedID, additions.first?.id)
        XCTAssertEqual(Set(reloaded.pets.dropFirst().map(\.usageConfirmedAt)).count, 1)
        for record in additions {
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: root.appendingPathComponent("Pets/\(record.id)/spritesheet.png").path
            ))
        }
        let savedIndex = try String(contentsOf: indexURL, encoding: .utf8)
        for url in urls {
            XCTAssertFalse(savedIndex.contains(url.lastPathComponent), "Source filenames must not be persisted")
        }
    }

    @MainActor
    func testAllFailedBatchPreservesSavedSelectionAndIndex() async throws {
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = try PetControllerFixtures.zip()
        let target = try write(zip, named: "target.zip", in: root)
        let link = root.appendingPathComponent("link.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let invalid = try write(Data([0, 1, 2]), named: "bad.zip", in: root)
        let store = PetLibraryStore(location: .directory(root))
        let previous = try await store.publish(
            PetPackageValidator.validate(zipData: zip),
            source: .localArchive, usageConfirmedAt: .distantPast, select: true
        )
        let indexURL = root.appendingPathComponent("Pets/pets.json")
        let before = try Data(contentsOf: indexURL)
        let pets = controller(store: store)
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        pets.checkLocalZipFiles([invalid, link])
        pets.acknowledgesUnknownLicense = true
        pets.confirmLocalBatch()
        try await waitUntil { if case .batchFinished = pets.phase { return !pets.isBusy }; return false }
        let report = try finished(pets)
        XCTAssertTrue(report.summary.contains("Added 0 of 2 pets."))
        XCTAssertTrue(report.summary.contains("previous selection is unchanged"))
        XCTAssertEqual(report.failures.count, 2)
        XCTAssertEqual(report.failures[1], "2. link.zip: \(PetPackageError.fileUnreadable.message)")
        XCTAssertEqual(pets.library.pets.map(\.id), [previous.id])
        XCTAssertEqual(pets.library.selectedID, previous.id)
        XCTAssertEqual(try Data(contentsOf: indexURL), before)
        XCTAssertEqual(try Data(contentsOf: target), zip, "The symlink target must not be changed")
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
    }

    @MainActor
    func testFinishedImportSummaryAndFileErrorsFollowLanguageSwitchWithoutAnotherImport() async throws {
        let language = InterfaceLanguage.shared
        let original = language.language
        defer { language.apply(original) }
        language.apply(.simplifiedChinese)
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileName = "General · 测试.zip"
        let bad = try write(Data([0, 1, 2]), named: fileName, in: root)
        let other = try write(Data([0, 1, 2]), named: "other.zip", in: root)
        let pets = controller(store: PetLibraryStore(location: .inMemory))
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        pets.checkLocalZipFiles([bad, other])
        pets.acknowledgesUnknownLicense = true
        pets.confirmLocalBatch()
        try await waitUntil { if case .batchFinished = pets.phase { return !pets.isBusy }; return false }

        let phase = pets.phase
        let prefixes = ["1. \(fileName): ", "2. other.zip: "]
        let englishSummary = "Added 0 of 2 pets. No pets were added; your previous selection is unchanged."
        let chineseSummary = "已添加 0/2 个宠物。未添加任何宠物；之前的选择保持不变。"
        for choice: UILanguage in [.simplifiedChinese, .english, .simplifiedChinese, .english] {
            language.apply(choice)
            // Use the display transforms used for both strings in PetViews.
            let current = try finished(pets)
            let chinese = choice == .simplifiedChinese
            XCTAssertEqual(LD(current.summary), chinese ? chineseSummary : englishSummary)
            let reason = chinese ? "该文件不是 ZIP 归档。" : "The file is not a ZIP archive."
            XCTAssertEqual(current.failures.map { LD($0) }, prefixes.map { $0 + reason })
            XCTAssertEqual(pets.phase, phase, "Redrawing must not restart or change the import result")
        }
    }

    @MainActor
    func testImportFailuresLocalizeReasonsAndGeneratedFallbackWithoutRewritingFilenames() async throws {
        let language = InterfaceLanguage.shared
        let original = language.language
        defer { language.apply(original) }
        language.apply(.english)
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let colonName = "Build: General · 测试 {2}{=1}{#0}.zip"
        // The controller accepts local URLs with or without an extension.
        // One invisible basename exercises its display fallback; another
        // contains the fallback's exact words as actual user data.
        let names = [colonName, "\u{200B}", "ZIP file"]
        let urls = try names.map { try write(Data([0, 1, 2]), named: $0, in: root) }
        let englishNames = [colonName, "ZIP file", "ZIP file"]
        let chineseNames = [colonName, "ZIP 文件", "ZIP file"]
        let englishStatus = englishNames.enumerated().map { index, name in
            "Checking ZIP \(index + 1) of \(urls.count): \(name)…"
        }
        let chineseStatus = chineseNames.enumerated().map { index, name in
            "正在检查第 \(index + 1)/\(urls.count) 个 ZIP：\(name)…"
        }
        let pets = controller(store: PetLibraryStore(location: .inMemory))
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        pets.checkLocalZipFiles(urls)
        XCTAssertEqual(pets.phase, .reviewLocalBatch(urls))
        XCTAssertEqual(urls.map { PetController.localFileDisplayLabel($0) }, englishNames)
        language.apply(.simplifiedChinese)
        XCTAssertEqual(urls.map { PetController.localFileDisplayLabel($0) }, chineseNames)
        language.apply(.english)

        var checking: [String] = []
        let subscription = pets.$phase.sink { phase in
            if case .working(let status) = phase { checking.append(status) }
        }
        defer { subscription.cancel() }
        pets.acknowledgesUnknownLicense = true
        pets.confirmLocalBatch()
        // The first checking state is synchronous on the main actor. Switch
        // before yielding, so this is the same in-progress operation.
        XCTAssertEqual(pets.phase, .working(englishStatus[0]))
        for choice: UILanguage in [.english, .simplifiedChinese, .english, .simplifiedChinese] {
            language.apply(choice)
            guard case .working(let status) = pets.phase else {
                XCTFail("Changing language must not leave the in-progress ZIP check")
                return
            }
            XCTAssertEqual(status, englishStatus[0], "The stored status must not change")
            XCTAssertEqual(LD(status), choice == .english ? englishStatus[0] : chineseStatus[0])
        }
        language.apply(.english)
        try await waitUntil { if case .batchFinished = pets.phase { return !pets.isBusy }; return false }

        XCTAssertEqual(checking.map { LD($0) }, englishStatus)
        let english = try finished(pets).failures.map { LD($0) }
        XCTAssertEqual(english, [
            "1. \(colonName): The file is not a ZIP archive.",
            "2. ZIP file: The file is not a ZIP archive.",
            "3. ZIP file: The file is not a ZIP archive.",
        ])
        language.apply(.simplifiedChinese)
        XCTAssertEqual(checking.map { LD($0) }, chineseStatus)
        let chinese = try finished(pets).failures.map { LD($0) }
        XCTAssertEqual(chinese, [
            "1. \(colonName): 该文件不是 ZIP 归档。",
            "2. ZIP 文件: 该文件不是 ZIP 归档。",
            "3. ZIP file: 该文件不是 ZIP 归档。",
        ])
        language.apply(.english)
        XCTAssertEqual(checking.map { LD($0) }, englishStatus)
        XCTAssertEqual(try finished(pets).failures.map { LD($0) }, english)
    }

    @MainActor
    func testRetriedFailureStillLocalizesInAFullBatchAfterPreviousImports() async throws {
        let language = InterfaceLanguage.shared
        let original = language.language
        defer { language.apply(original) }
        language.apply(.english)
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let pets = controller(store: PetLibraryStore(location: .inMemory))
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }

        let limit = PetController.maxLocalSelection
        let retryName = "Retry: General {2}.zip"
        let retry = try write(Data([0, 1, 2]), named: retryName, in: root)
        func runBatch(_ urls: [URL]) async throws -> [String] {
            pets.checkLocalZipFiles(urls)
            XCTAssertEqual(pets.phase, .reviewLocalBatch(urls))
            pets.acknowledgesUnknownLicense = true
            pets.confirmLocalBatch()
            try await waitUntil { if case .batchFinished = pets.phase { return !pets.isBusy }; return false }
            let result = try finished(pets)
            XCTAssertEqual(result.failures.count, limit)
            return result.failures
        }

        // At the supported 32 files per selection, four all-failure
        // batches exercise 256 distinct checks and failure lines. The next
        // batch retries a previous file in the same position, with other
        // files the app hasn't seen before.
        for batch in 0...4 {
            let start = batch == 0 || batch == 4 ? [retry] : []
            let urls = start + (try (start.count..<limit).map { index in
                try write(Data([0, 1, 2]), named: "registry-\(batch)-\(index).zip", in: root)
            })
            let failures = try await runBatch(urls)
            if batch == 4 {
                let first = try XCTUnwrap(failures.first)
                let last = try XCTUnwrap(failures.last)
                let lastName = try XCTUnwrap(urls.last).lastPathComponent
                XCTAssertEqual(LD(first), "1. \(retryName): The file is not a ZIP archive.")
                language.apply(.simplifiedChinese)
                XCTAssertEqual(LD(first), "1. \(retryName): 该文件不是 ZIP 归档。",
                               "An earlier attempt must not lose localization in the current visible report")
                XCTAssertEqual(LD(last), "\(limit). \(lastName): 该文件不是 ZIP 归档。")
            }
        }
    }

    @MainActor
    func testBatchStopsAtLibraryCapacityAndReportsUnprocessedFiles() async throws {
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = try PetControllerFixtures.zip()
        let package = try PetPackageValidator.validate(zipData: zip)
        let valid = try write(zip, named: "last-slot.zip", in: root)
        let unprocessed = root.appendingPathComponent("not-read.zip")
        let store = PetLibraryStore(location: .inMemory)
        for index in 0..<(PetLibraryStore.maxPets - 1) {
            _ = try await store.publish(
                package, source: .localArchive, usageConfirmedAt: .distantPast, select: index == 0
            )
        }
        let pets = controller(store: store)
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        let previousSelection = pets.library.selectedID
        pets.checkLocalZipFiles([valid, unprocessed])
        pets.acknowledgesUnknownLicense = true
        pets.confirmLocalBatch()
        try await waitUntil { if case .batchFinished = pets.phase { return !pets.isBusy }; return false }
        let report = try finished(pets)
        XCTAssertTrue(report.summary.contains("Added 1 of 2 pets."))
        XCTAssertEqual(report.failures, ["2. not-read.zip: \(PetLibraryError.limitReached.message)"])
        XCTAssertEqual(pets.library.pets.count, PetLibraryStore.maxPets)
        XCTAssertEqual(pets.library.selectedID, pets.library.pets.last?.id)
        XCTAssertNotEqual(pets.library.selectedID, previousSelection)
        XCTAssertFalse(pets.canStartImport)
        let full = pets.library
        pets.checkLocalZipFiles([valid])
        XCTAssertEqual(pets.library, full)
        XCTAssertEqual(pets.phase, .batchFinished(report.summary, failures: report.failures))
    }

    @MainActor
    func testSelectionBoundsRejectOversizedAndRemoteBatchesWithoutReadingFiles() async throws {
        let pets = controller(store: PetLibraryStore(location: .inMemory))
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        pets.checkLocalZipFiles([])
        XCTAssertEqual(pets.phase, .idle)
        let missing = URL(fileURLWithPath: "/synthetic-does-not-exist/never-read.zip")
        let oversized = Array(repeating: missing, count: PetController.maxLocalSelection + 1)
        pets.acknowledgesUnknownLicense = true
        pets.checkLocalZipFiles(oversized)
        guard case .failed(let boundsMessage) = pets.phase else { return XCTFail("Expected bounded selection failure") }
        XCTAssertTrue(boundsMessage.contains("at most \(PetController.maxLocalSelection)"))
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
        XCTAssertFalse(pets.isBusy)
        pets.dismissImport()
        pets.checkLocalZipFiles([missing, URL(string: "https://example.invalid/never-fetch.zip")!])
        XCTAssertEqual(pets.phase, .failed(boundsMessage))
        XCTAssertTrue(pets.library.pets.isEmpty)
        XCTAssertNil(pets.library.selectedID)
        XCTAssertFalse(pets.isBusy)
    }

    @MainActor
    func testCancellationDiscardsLateBatchResultAndNewReviewRequiresFreshConsent() async throws {
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = try PetControllerFixtures.zip()
        let first = try write(zip, named: "cancelled-first.zip", in: root)
        let second = try write(zip, named: "cancelled-second.zip", in: root)
        let pets = controller(store: PetLibraryStore(location: .inMemory))
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        pets.checkLocalZipFiles([first, second])
        pets.acknowledgesUnknownLicense = true
        pets.dismissImport()
        XCTAssertEqual(pets.phase, .idle)
        XCTAssertFalse(pets.acknowledgesUnknownLicense)

        pets.checkLocalZipFiles([first, second])
        pets.acknowledgesUnknownLicense = true
        pets.confirmLocalBatch()
        // No suspension: the main-actor result cannot publish before Cancel.
        XCTAssertTrue(pets.isBusy)
        XCTAssertFalse(pets.isPublishing)
        pets.dismissImport()
        let cancelled = try finished(pets)
        XCTAssertTrue(cancelled.summary.contains("Added 0 of 2 pets."))
        XCTAssertTrue(cancelled.summary.contains("Import cancelled."))
        XCTAssertTrue(cancelled.summary.contains("2 ZIPs were not imported."))
        XCTAssertTrue(cancelled.failures.isEmpty)
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
        pets.checkLocalZipFiles([second, first])
        XCTAssertEqual(pets.phase, .batchFinished(cancelled.summary, failures: []),
                       "Another review is blocked until the cancelled worker unwinds")
        try await waitUntil { !pets.isBusy }
        XCTAssertTrue(pets.library.pets.isEmpty, "Late completion must not publish a cancelled ZIP")
        XCTAssertNil(pets.library.selectedID)

        pets.checkLocalZipFiles([second, first])
        XCTAssertEqual(pets.phase, .reviewLocalBatch([second, first]))
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
        pets.confirmLocalBatch()
        XCTAssertEqual(pets.phase, .reviewLocalBatch([second, first]))
        pets.acknowledgesUnknownLicense = true
        pets.confirmLocalBatch()
        try await waitUntil { if case .batchFinished = pets.phase { return !pets.isBusy }; return false }
        XCTAssertEqual(pets.library.pets.count, 2, "Only the new batch may publish")
        XCTAssertEqual(pets.library.selectedID, pets.library.pets.first?.id)
        XCTAssertTrue(try finished(pets).failures.isEmpty)
    }

    @MainActor
    func testSingleZIPKeepsValidatedReviewAndConsentBeforeSelectingNewPet() async throws {
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = try PetControllerFixtures.zip()
        let file = try write(zip, named: "single.zip", in: root)
        let store = PetLibraryStore(location: .inMemory)
        let previous = try await store.publish(
            PetPackageValidator.validate(zipData: zip),
            source: .localArchive, usageConfirmedAt: .distantPast, select: true
        )
        let pets = controller(store: store)
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        XCTAssertFalse(pets.popoverVisible)
        pets.checkLocalZipFiles([file])
        try await waitUntil { if case .reviewLocal = pets.phase { return true }; return false }
        XCTAssertFalse(pets.popoverVisible, "ZIP validation must not open the panel")
        let review = pets.phase
        pets.setPopoverVisible(true)
        XCTAssertTrue(pets.popoverVisible)
        pets.setPopoverVisible(false)
        XCTAssertFalse(pets.popoverVisible)
        XCTAssertEqual(pets.phase, review, "Closing the panel must preserve the validated single-ZIP review")
        XCTAssertTrue(pets.needsAttention)
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
        pets.confirmLocal()
        XCTAssertEqual(pets.library.pets.map(\.id), [previous.id])
        XCTAssertEqual(pets.library.selectedID, previous.id)
        pets.acknowledgesUnknownLicense = true
        pets.confirmLocal()
        try await waitUntil { pets.phase == .added(PetControllerFixtures.packageName) && !pets.isBusy }
        XCTAssertEqual(pets.library.pets.count, 2)
        XCTAssertEqual(pets.library.selectedID, pets.library.pets.last?.id)
        XCTAssertNotEqual(pets.library.selectedID, previous.id)
        XCTAssertEqual(pets.library.selected?.source, .localArchive)
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
    }
}

private final class MultiPetZipOfflineProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("Local ZIP tests must never make an HTTP request")
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }
    override func stopLoading() {}
}
