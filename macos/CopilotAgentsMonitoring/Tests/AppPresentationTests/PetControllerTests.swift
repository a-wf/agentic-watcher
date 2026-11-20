import Foundation
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

// Headless controller checks only: no NSApplication, AppDelegate/AppModel,
// collector service, updater, preferences, open panel, installed app, or art.
final class PetControllerTests: XCTestCase {
    private static let manifest = Data("""
    {"v":2,"assetBase":"https://assets.petdex.dev","fields":["slug","displayName","kind","submittedBy","spritesheet","petJson","zip","spriteVersionNumber"],"pets":[["synthetic-pet","Synthetic",null,null,null,null,"pets/synthetic/synthetic.zip",1]]}
    """.utf8)
    private static let archiveURL = URL(string: "https://assets.petdex.dev/pets/synthetic/synthetic.zip")!

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Headless controller did not settle within 3 seconds")
        throw URLError(.timedOut)
    }

    @MainActor
    private func controller(store: PetLibraryStore = PetLibraryStore(location: .inMemory)) -> PetController {
        PetController(store: store, client: PetdexClient(configuration: { PetControllerHTTPStub.configuration() }))
    }

    @MainActor
    func testStartupInvalidURLOfflineAndPopoverVisibilityWithoutLaunchingApp() async throws {
        PetControllerHTTPStub.install { _ in XCTFail("Startup/offline URL parse must not request anything") }
        let pets = controller()
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        XCTAssertEqual(pets.library.status, .memoryOnly)
        XCTAssertTrue(pets.library.pets.isEmpty)
        XCTAssertNil(pets.displaySheet)
        pets.beginURLEntry()
        pets.urlText = "https://petdex.dev.evil.invalid/pets/a"
        pets.lookUp()
        XCTAssertNotNil(pets.urlError)
        XCTAssertEqual(pets.phase, .enteringURL)
        XCTAssertTrue(PetControllerHTTPStub.requests.isEmpty)
        XCTAssertFalse(pets.popoverVisible)
        pets.setPopoverVisible(true)
        XCTAssertTrue(pets.popoverVisible)
        pets.setPopoverVisible(false)
        XCTAssertFalse(pets.popoverVisible)
        XCTAssertEqual(pets.phase, .enteringURL)
        pets.dismissImport()
        XCTAssertEqual(pets.phase, .idle)
    }

    @MainActor
    func testDownloadRequiresConsentAndInvalidZIPNeverPublishes() async throws {
        PetControllerHTTPStub.install { stub in
            stub.respond(stub.request.url == PetdexURLPolicy.manifestURL ? Self.manifest : Data("invalid synthetic ZIP".utf8))
        }
        let pets = controller()
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        pets.urlText = "https://petdex.dev/pets/synthetic-pet"
        pets.lookUp()
        try await waitUntil {
            if case .reviewPetdex = pets.phase { return true }
            return false
        }
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
        pets.approveDownload()
        XCTAssertEqual(PetControllerHTTPStub.requests.count, 1, "No ZIP before explicit unknown-license acknowledgement")
        pets.acknowledgesUnknownLicense = true
        pets.approveDownload()
        try await waitUntil {
            if case .failed = pets.phase { return true }
            return false
        }
        XCTAssertEqual(PetControllerHTTPStub.requests.map(\.url), [PetdexURLPolicy.manifestURL, Self.archiveURL])
        XCTAssertTrue(pets.library.pets.isEmpty)
        XCTAssertNil(pets.library.selectedID)
        XCTAssertFalse(pets.isPublishing)
        XCTAssertTrue(pets.needsAttention)
        pets.dismissImport()
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
        XCTAssertFalse(pets.needsAttention)
    }

    @MainActor
    func testCancelledLookupLateCompletionCannotEnterReviewOrPublish() async throws {
        let box = PetControllerStubBox()
        let started = expectation(description: "Synthetic lookup reached the interceptor")
        PetControllerHTTPStub.install { stub in box.set(stub); started.fulfill() }
        let pets = controller()
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        pets.urlText = "https://petdex.dev/pets/synthetic-pet"
        pets.lookUp()
        await fulfillment(of: [started], timeout: 3)
        pets.dismissImport()
        try box.get().respond(Self.manifest)
        // Deliver the held synthetic reply after cancellation and allow the
        // controller's worker/result tasks to drain; no real transport exists.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(pets.phase, .idle)
        XCTAssertFalse(pets.isBusy)
        XCTAssertTrue(pets.library.pets.isEmpty)
        XCTAssertEqual(PetControllerHTTPStub.requests.count, 1)
    }

    @MainActor
    func testDamagedStoredSheetHideDeselectAndRemoveRemainOffline() async throws {
        PetControllerHTTPStub.install { _ in XCTFail("Local library operations must be offline") }
        let store = PetLibraryStore(location: .inMemory)
        // Synthetic corrupted stored bytes, not a bypass of an import approval.
        let damaged = ValidatedPetPackage(
            displayName: "Synthetic damaged sheet", description: nil, packageIdentifier: nil,
            declaredLicense: nil, declaredCredit: nil, atlasVersion: .v1,
            sourceWidth: 96, sourceHeight: 117, canonicalPNG: Data([1])
        )
        let record = try await store.publish(damaged, source: .localArchive, usageConfirmedAt: Date(), select: true)
        let pets = controller(store: store)
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded && pets.sheetError != nil }
        XCTAssertNil(pets.displaySheet)
        XCTAssertEqual(pets.library.selectedID, record.id)
        pets.setShowsPet(false)
        try await waitUntil { !pets.library.showsPet && pets.sheetError == nil }
        XCTAssertNil(pets.sheet)
        pets.setShowsPet(true)
        try await waitUntil { pets.library.showsPet && pets.sheetError != nil }
        pets.select(nil)
        try await waitUntil { pets.library.selectedID == nil && pets.sheetError == nil }
        pets.remove(record.id)
        try await waitUntil { pets.library.pets.isEmpty }
        XCTAssertTrue(PetControllerHTTPStub.requests.isEmpty)
    }

    @MainActor
    func testSuccessfulPetdexImportRequiresConsentAndReloadsSelectedAttributionOffline() async throws {
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = try PetControllerFixtures.manifest()
        let archive = try PetControllerFixtures.zip()
        PetControllerHTTPStub.install { stub in
            if stub.request.url == PetdexURLPolicy.manifestURL { stub.respond(manifest) }
            else if stub.request.url == Self.archiveURL { stub.respond(archive) }
            else {
                XCTFail("Unexpected request in synthetic successful import")
                stub.client?.urlProtocol(stub, didFailWithError: URLError(.unsupportedURL))
            }
        }
        let pets = controller(store: PetLibraryStore(location: .directory(root)))
        defer { pets.shutdown() }
        try await waitUntil { pets.libraryLoaded }
        XCTAssertTrue(PetControllerHTTPStub.requests.isEmpty)
        pets.beginURLEntry()
        pets.urlText = PetControllerFixtures.pageURL.absoluteString
        pets.lookUp()
        try await waitUntil {
            if case .reviewPetdex = pets.phase { return true }
            return false
        }
        guard case .reviewPetdex(let listing) = pets.phase else {
            return XCTFail("Expected synthetic listing review")
        }
        XCTAssertEqual(listing.archiveURL, Self.archiveURL)
        XCTAssertEqual(PetControllerHTTPStub.requests.map(\.url), [PetdexURLPolicy.manifestURL])
        XCTAssertFalse(pets.acknowledgesUnknownLicense)
        pets.approveDownload()
        XCTAssertEqual(PetControllerHTTPStub.requests.count, 1, "Consent is required before fetching even a valid ZIP")
        XCTAssertTrue(pets.library.pets.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Pets").path))

        let beforeConsent = Date()
        pets.acknowledgesUnknownLicense = true
        pets.approveDownload()
        let afterConsent = Date()
        try await waitUntil { pets.phase == .added(PetControllerFixtures.packageName) && pets.displaySheet != nil }
        let selected = try XCTUnwrap(pets.library.selected)
        let attribution = try XCTUnwrap(selected.source.petdex)
        XCTAssertEqual(pets.library.pets.count, 1)
        XCTAssertEqual(pets.library.selectedID, selected.id)
        XCTAssertEqual(selected.source.kind, .petdex)
        XCTAssertEqual(selected.displayName, PetControllerFixtures.packageName)
        XCTAssertEqual(selected.packageIdentifier, "synthetic-pet-package")
        XCTAssertEqual(selected.declaredLicense, PetDeclaredText(field: "license", value: "Synthetic unverified license"))
        XCTAssertEqual(selected.declaredCredit, PetDeclaredText(field: "author", value: "Synthetic package author"))
        XCTAssertEqual(attribution.slug, "synthetic-pet")
        XCTAssertEqual(attribution.pageURL, PetControllerFixtures.pageURL.absoluteString)
        XCTAssertEqual(attribution.archiveURL, Self.archiveURL.absoluteString)
        XCTAssertEqual(attribution.manifestURL, PetdexURLPolicy.manifestURL.absoluteString)
        XCTAssertEqual(attribution.manifestFormat, .compact)
        XCTAssertEqual(attribution.manifestGeneratedAt, PetControllerFixtures.generatedAt)
        XCTAssertEqual(attribution.manifestDisplayName, PetControllerFixtures.manifestName)
        XCTAssertEqual(attribution.kind, "synthetic-kind")
        XCTAssertEqual(attribution.submittedBy, "Synthetic manifest submitter")
        XCTAssertEqual(attribution.declaredVersion, 1)
        XCTAssertGreaterThanOrEqual(selected.usageConfirmedAt, beforeConsent)
        XCTAssertLessThanOrEqual(selected.usageConfirmedAt, afterConsent)
        XCTAssertGreaterThanOrEqual(attribution.downloadedAt, selected.usageConfirmedAt)
        XCTAssertGreaterThanOrEqual(selected.importedAt, attribution.downloadedAt)
        XCTAssertFalse(pets.acknowledgesUnknownLicense, "Successful publication consumes the acknowledgement")
        XCTAssertFalse(pets.isBusy)
        XCTAssertNil(pets.libraryError)
        XCTAssertNil(pets.sheetError)
        XCTAssertEqual(pets.displaySheet?.version, .v1)
        XCTAssertEqual(PetControllerHTTPStub.requests.map(\.url), [PetdexURLPolicy.manifestURL, Self.archiveURL])
        XCTAssertEqual(PetControllerHTTPStub.requests.map { $0.value(forHTTPHeaderField: "Accept") },
                       ["application/json", "application/zip"])
        for request in PetControllerHTTPStub.requests {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        }

        // New store + controller: attribution and consent come from the
        // private on-disk index, never the first controller's cached record.
        let restarted = controller(store: PetLibraryStore(location: .directory(root)))
        defer { restarted.shutdown() }
        try await waitUntil { restarted.libraryLoaded && restarted.displaySheet != nil }
        let restored = try XCTUnwrap(restarted.library.selected)
        XCTAssertEqual(restarted.library.status, .ready)
        XCTAssertEqual(restarted.library.selectedID, selected.id)
        XCTAssertEqual(restored.id, selected.id)
        XCTAssertEqual(restored.displayName, selected.displayName)
        XCTAssertEqual(restored.packageIdentifier, selected.packageIdentifier)
        XCTAssertEqual(restored.declaredLicense, selected.declaredLicense)
        XCTAssertEqual(restored.declaredCredit, selected.declaredCredit)
        XCTAssertEqual(restored.atlasVersion, .v1)
        // The library's documented ISO-8601 index stores whole seconds.
        let formatter = ISO8601DateFormatter()
        let savedConsent = try XCTUnwrap(formatter.date(from: formatter.string(from: selected.usageConfirmedAt)))
        let savedDownload = try XCTUnwrap(formatter.date(from: formatter.string(from: attribution.downloadedAt)))
        XCTAssertEqual(restored.usageConfirmedAt, savedConsent)
        XCTAssertEqual(restored.source, .fromPetdex(PetdexAttribution(listing: listing, downloadedAt: savedDownload)))
        XCTAssertEqual(restarted.phase, .idle)
        XCTAssertFalse(restarted.acknowledgesUnknownLicense)
        XCTAssertEqual(PetControllerHTTPStub.requests.count, 2, "Fresh offline reload must not repeat lookup or download")
    }

    func testMissingOrSlugMismatchedPetdexAttributionIsRefusedOnPublishAndReload() async throws {
        let root = try PetControllerFixtures.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = try PetPackageValidator.validate(zipData: PetControllerFixtures.zip())
        let listing = try PetdexManifest.listing(for: "synthetic-pet", in: PetControllerFixtures.manifest())
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = PetLibraryStore(location: .directory(root))
        let record = try await store.publish(
            package, source: .fromPetdex(PetdexAttribution(listing: listing, downloadedAt: now)),
            usageConfirmedAt: now, select: true, now: now
        )
        let initialSnapshot = await store.snapshot
        let indexURL = root.appendingPathComponent("Pets/pets.json")
        let originalIndex = try Data(contentsOf: indexURL)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: originalIndex) as? [String: Any])
        let originalPets = try XCTUnwrap(original["pets"] as? [[String: Any]])
        for missing in [true, false] {
            try originalIndex.write(to: indexURL)
            var pet = try XCTUnwrap(originalPets.first)
            var source = try XCTUnwrap(pet["source"] as? [String: Any])
            if missing { source.removeValue(forKey: "petdex") }
            else {
                var attribution = try XCTUnwrap(source["petdex"] as? [String: Any])
                attribution["pageURL"] = "https://petdex.dev/pets/other-pet"
                source["petdex"] = attribution
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let badSource = try decoder.decode(PetSourceRecord.self, from: JSONSerialization.data(withJSONObject: source))
            do {
                _ = try await store.publish(package, source: badSource, usageConfirmedAt: now, select: true, now: now)
                return XCTFail("Missing or slug-mismatched attribution was published")
            } catch { XCTAssertEqual(error as? PetLibraryError, .storageFailed) }
            let unchanged = await store.snapshot
            XCTAssertEqual(unchanged, initialSnapshot)
            XCTAssertEqual(try Data(contentsOf: indexURL), originalIndex)

            pet["source"] = source
            var invalidIndex = original
            invalidIndex["pets"] = [pet]
            let invalidBytes = try JSONSerialization.data(withJSONObject: invalidIndex, options: [.sortedKeys])
            try invalidBytes.write(to: indexURL)
            let fresh = PetLibraryStore(location: .directory(root))
            let rejected = await fresh.load()
            XCTAssertEqual(rejected.status, .unreadable)
            XCTAssertTrue(rejected.pets.isEmpty)
            XCTAssertNil(rejected.selectedID)
            XCTAssertEqual(try Data(contentsOf: indexURL), invalidBytes, "Read must not rewrite provenance evidence")
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: root.appendingPathComponent("Pets/\(record.id)/spritesheet.png").path
            ))
        }
    }
}

private final class PetControllerHTTPStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: ((PetControllerHTTPStub) -> Void)?
    private static var captured: [URLRequest] = []

    static func install(_ handler: @escaping (PetControllerHTTPStub) -> Void) {
        lock.lock(); self.handler = handler; captured = []; lock.unlock()
    }
    static var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }; return captured
    }
    static func configuration() -> URLSessionConfiguration {
        let result = URLSessionConfiguration.ephemeral
        result.protocolClasses = [PetControllerHTTPStub.self]
        return result
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.captured.append(request); let handler = Self.handler; Self.lock.unlock()
        if let handler { handler(self) }
        else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)) }
    }
    override func stopLoading() {}
    func respond(_ data: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class PetControllerStubBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PetControllerHTTPStub?
    func set(_ value: PetControllerHTTPStub) { lock.lock(); self.value = value; lock.unlock() }
    func get() throws -> PetControllerHTTPStub {
        lock.lock(); defer { lock.unlock() }; return try XCTUnwrap(value)
    }
}
