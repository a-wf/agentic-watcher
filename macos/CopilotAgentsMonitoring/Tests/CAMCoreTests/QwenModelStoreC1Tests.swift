import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import CAMCore

// Tiny synthetic header, not model weights and never passed to llama.cpp.
final class QwenModelStoreC1Tests: XCTestCase {
    func testStateAndLoadChecksNeverDownloadAndMemoryStorageIsUnavailable() async throws {
        let home = try SyntheticHome(createRoots: false)
        let fixture = TinyQwenFixture()
        let calls = QwenFetchCounter()
        let transport = QwenModelTransport { fd, _, _, _ in
            await calls.increment()
            return try fixture.write(to: fd)
        }
        let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact, transport: transport)
        let state = await store.state()
        XCTAssertEqual(state, .notInstalled)
        XCTAssertNil(store.loadablePath())
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path("LocalModels").path))
        let count = await calls.count
        XCTAssertEqual(count, 0, "Only an explicit download action may use transport")
        let memory = QwenModelStore(location: .inMemory, artifact: fixture.artifact, transport: transport)
        let memoryState = await memory.state()
        XCTAssertEqual(memoryState, .unavailable)
        await expectQwenError(.unavailable) { try await memory.download(progress: { _ in }) }
    }

    func testExplicitDownloadPublishesExactPrivateFileAndRecordThenReloadVerifyRemoveAreOffline() async throws {
        let home = try SyntheticHome(createRoots: false)
        let fixture = TinyQwenFixture()
        let calls = QwenFetchCounter()
        let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact, transport: .init { fd, _, _, _ in
            await calls.increment()
            return try fixture.write(to: fd).uppercased()
        }, reserveBytes: 0)
        try await store.download(progress: { _ in })
        let folder = home.path("LocalModels")
        let model = folder.appendingPathComponent(fixture.artifact.fileName)
        XCTAssertEqual(try Data(contentsOf: model), fixture.data)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)),
                       [fixture.artifact.fileName, fixture.artifact.fileName + ".install.json"])
        for (url, mode) in [(folder, 0o700), (model, 0o600),
                            (folder.appendingPathComponent(store.recordName), 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, mode)
        }
        let reload = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact, transport: .init { _, _, _, _ in
            XCTFail("Reload, verify and already-installed download must not fetch")
            throw QwenModelError.network(code: -1)
        }, reserveBytes: 0)
        let installed = await reload.state()
        XCTAssertEqual(installed, .installed)
        XCTAssertEqual(reload.loadablePath(), model.path)
        try await reload.download(progress: { _ in })
        let verified = try await reload.verify(progress: { _ in })
        XCTAssertTrue(verified)
        let count = await calls.count
        XCTAssertEqual(count, 1)
        try await reload.remove()
        try await reload.remove()
        let removed = await reload.state()
        XCTAssertEqual(removed, .notInstalled)
        XCTAssertNil(reload.loadablePath())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func testDigestExactSizeAndGGUFHeaderFailuresDiscardAllStaging() async throws {
        let valid = TinyQwenFixture()
        let cases: [(TinyQwenFixture, Data, String, QwenModelError)] = [
            (valid, valid.data, String(repeating: "0", count: 64), .digestMismatch),
            (valid, Data(valid.data.dropLast()), valid.artifact.sha256, .sizeMismatch),
            (valid, valid.data + Data([0]), valid.artifact.sha256, .sizeMismatch),
            (TinyQwenFixture(version: 1), TinyQwenFixture(version: 1).data, TinyQwenFixture(version: 1).artifact.sha256, .notGGUF),
            (TinyQwenFixture(tensors: 0), TinyQwenFixture(tensors: 0).data, TinyQwenFixture(tensors: 0).artifact.sha256, .notGGUF),
            (TinyQwenFixture(metadata: 65_537), TinyQwenFixture(metadata: 65_537).data, TinyQwenFixture(metadata: 65_537).artifact.sha256, .notGGUF)
        ]
        for (fixture, body, digest, expected) in cases {
            let home = try SyntheticHome(createRoots: false)
            let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact, transport: .init { fd, _, _, _ in
                try TinyQwenFixture.write(body, to: fd)
                return digest
            }, reserveBytes: 0)
            await expectQwenError(expected) { try await store.download(progress: { _ in }) }
            XCTAssertNil(store.loadablePath())
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: home.path("LocalModels").path).isEmpty,
                          "\(expected) must not leave a partial model or record")
        }
    }

    func testMissingMalformedOrMismatchedRecordRequiresExplicitFullHashVerification() async throws {
        let home = try SyntheticHome(createRoots: false)
        let fixture = TinyQwenFixture()
        let folder = try home.directory("LocalModels")
        let model = folder.appendingPathComponent(fixture.artifact.fileName)
        try fixture.data.write(to: model)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: model.path)
        let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact, transport: fixture.transport, reserveBytes: 0)
        let missing = await store.state()
        XCTAssertEqual(missing, .needsVerification)
        XCTAssertNil(store.loadablePath())
        let verified = try await store.verify(progress: { _ in })
        XCTAssertTrue(verified)
        let recordURL = folder.appendingPathComponent(store.recordName)
        let recordData = try Data(contentsOf: recordURL)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: recordData) as? [String: Any])
        for key in ["version", "format", "sha256", "inode", "size"] {
            var corrupt = record
            if key == "format" || key == "sha256" { corrupt[key] = "wrong" }
            else { corrupt[key] = -1 }
            try JSONSerialization.data(withJSONObject: corrupt).write(to: recordURL)
            let state = await store.state()
            XCTAssertEqual(state, .needsVerification, key)
            XCTAssertNil(store.loadablePath())
        }
        for data in [Data("invalid".utf8), Data(repeating: 32, count: QwenModelStore.maxRecordBytes + 1)] {
            try data.write(to: recordURL)
            let state = await store.state()
            XCTAssertEqual(state, .needsVerification)
        }
        var changed = fixture.data
        changed[changed.count - 1] ^= 0x01
        try changed.write(to: model)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: model.path)
        let mismatch = try await store.verify(progress: { _ in })
        XCTAssertFalse(mismatch, "A full hash must reject same-size, valid-header corruption")
        XCTAssertNil(store.loadablePath())
        try fixture.data.write(to: model)
        let restored = try await store.verify(progress: { _ in })
        XCTAssertTrue(restored)
        XCTAssertNotNil(store.loadablePath())
    }

    func testLinkedDirectoryAndModelAreNotFollowedAndHardLinksAreUnloadable() async throws {
        let home = try SyntheticHome(createRoots: false)
        let outside = try home.directory("outside")
        try FileManager.default.createSymbolicLink(at: home.path("LocalModels"), withDestinationURL: outside)
        let fixture = TinyQwenFixture()
        let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact, transport: fixture.transport, reserveBytes: 0)
        let linkedRoot = await store.state()
        XCTAssertEqual(linkedRoot, .unavailable)
        await expectQwenError(.storageFailed) { try await store.download(progress: { _ in }) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        try FileManager.default.removeItem(at: home.path("LocalModels"))
        let folder = try home.directory("LocalModels")
        let outsideModel = try home.write("outside-model", fixture.data)
        let model = folder.appendingPathComponent(fixture.artifact.fileName)
        try FileManager.default.createSymbolicLink(at: model, withDestinationURL: outsideModel)
        let linkedFile = await store.state()
        XCTAssertEqual(linkedFile, .needsVerification)
        XCTAssertNil(store.loadablePath())
        await expectQwenError(.notInstalled) { _ = try await store.verify(progress: { _ in }) }
        try await store.remove()
        XCTAssertEqual(try Data(contentsOf: outsideModel), fixture.data)
        try FileManager.default.linkItem(at: outsideModel, to: model)
        let hardLinked = await store.state()
        XCTAssertEqual(hardLinked, .needsVerification)
        let verified = try await store.verify(progress: { _ in })
        XCTAssertFalse(verified)
    }

    func testLowDiskReserveRejectsBeforeTransportAndStaleRegularFilesOnlyAreCleaned() async throws {
        let home = try SyntheticHome(createRoots: false)
        let folder = try home.directory("LocalModels")
        let stale = try home.write("LocalModels/.staging-old.partial", "partial")
        let temporary = try home.write("LocalModels/.tiny.install.json.old.tmp", "record")
        let outside = try home.write("outside-sentinel", "keep")
        let link = folder.appendingPathComponent(".staging-link.partial")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let fixture = TinyQwenFixture()
        // Deterministic insufficient-space check without changing the volume.
        let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact, transport: .init { _, _, _, _ in
            XCTFail("Low disk must be rejected before transport")
            return fixture.artifact.sha256
        }, reserveBytes: Int64.max - fixture.artifact.byteCount)
        let state = await store.state()
        XCTAssertEqual(state, .notInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "keep")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), outside.path)
        await expectQwenError(.insufficientSpace) { try await store.download(progress: { _ in }) }
        XCTAssertNil(store.loadablePath())
    }

    func testCancelledUncooperativeTransportMustRejoinBeforeBusyClearsAndPartialIsDiscarded() async throws {
        let home = try SyntheticHome(createRoots: false)
        let fixture = TinyQwenFixture()
        let started = expectation(description: "synthetic transport is held")
        let held = HeldQwenFetch(fixture: fixture, started: started)
        let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact,
                                   transport: .init { fd, _, _, _ in try await held.fetch(fd) }, reserveBytes: 0)
        let task = Task { try await store.download(progress: { _ in }) }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        let state = await store.state()
        XCTAssertEqual(state, .notInstalled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path("LocalModels").path).count, 1,
                       "A state check must not unlink an active staging file")
        await expectQwenError(.busy) { try await store.download(progress: { _ in }) }
        await expectQwenError(.busy) { _ = try await store.verify(progress: { _ in }) }
        await expectQwenError(.busy) { try await store.remove() }
        await held.release()
        await expectQwenError(.cancelled) { try await task.value }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: home.path("LocalModels").path).isEmpty)
        try await store.remove() // Busy must clear only after actual completion.
    }

    func testExclusivePublishRaceCannotOverwriteAnInterloperAndCleansStaging() async throws {
        let home = try SyntheticHome(createRoots: false)
        let fixture = TinyQwenFixture()
        let model = home.path("LocalModels/\(fixture.artifact.fileName)")
        let sentinel = Data("synthetic competing writer".utf8)
        let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact, transport: .init { fd, _, _, _ in
            let digest = try fixture.write(to: fd)
            try sentinel.write(to: model)
            return digest
        }, reserveBytes: 0)
        await expectQwenError(.storageFailed) { try await store.download(progress: { _ in }) }
        XCTAssertEqual(try Data(contentsOf: model), sentinel)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path("LocalModels").path),
                       [fixture.artifact.fileName])
        XCTAssertNil(store.loadablePath())
    }

    func testRecordPublicationFailureRemovesPublishedModelAndStaging() async throws {
        let home = try SyntheticHome(createRoots: false)
        let fixture = TinyQwenFixture()
        let record = home.path("LocalModels/\(fixture.artifact.fileName).install.json")
        let store = QwenModelStore(location: .directory(home.url), artifact: fixture.artifact, transport: .init { fd, _, _, _ in
            let digest = try fixture.write(to: fd)
            try FileManager.default.createDirectory(at: record, withIntermediateDirectories: false)
            return digest
        }, reserveBytes: 0)
        await expectQwenError(.storageFailed) { try await store.download(progress: { _ in }) }
        XCTAssertNil(store.loadablePath())
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path("LocalModels/\(fixture.artifact.fileName)").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path("LocalModels").path),
                       [fixture.artifact.fileName + ".install.json"])
    }
}

struct TinyQwenFixture: Sendable {
    let data: Data
    let artifact: QwenModelArtifact

    init(version: UInt32 = 3, tensors: UInt64 = 1, metadata: UInt64 = 1) {
        var bytes = Data("GGUF".utf8)
        for (value, width) in [(UInt64(version), 4), (tensors, 8), (metadata, 8)] {
            bytes.append(contentsOf: (0..<width).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        bytes.append(Data(repeating: 0x2A, count: 40))
        data = bytes
        artifact = .init(fileName: "synthetic.gguf", byteCount: Int64(bytes.count), sha256: Self.sha256(bytes))
    }

    var transport: QwenModelTransport { .init { fd, _, _, _ in try write(to: fd) } }
    func write(to fd: Int32) throws -> String {
        try Self.write(data, to: fd)
        return artifact.sha256
    }
    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func write(_ data: Data, to fd: Int32) throws {
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
        guard written == data.count else { throw QwenModelError.storageFailed }
    }
}

private actor QwenFetchCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor HeldQwenFetch {
    let fixture: TinyQwenFixture
    let started: XCTestExpectation
    var continuation: CheckedContinuation<Void, Never>?
    init(fixture: TinyQwenFixture, started: XCTestExpectation) { self.fixture = fixture; self.started = started }
    func fetch(_ fd: Int32) async throws -> String {
        let digest = try fixture.write(to: fd)
        await withCheckedContinuation {
            continuation = $0
            started.fulfill()
        }
        return digest
    }
    func release() { continuation?.resume(); continuation = nil }
}

func expectQwenError(
    _ expected: QwenModelError, file: StaticString = #filePath, line: UInt = #line,
    _ operation: () async throws -> Void
) async {
    do { try await operation(); XCTFail("Expected \(expected)", file: file, line: line) }
    catch { XCTAssertEqual(error as? QwenModelError, expected, "\(error)", file: file, line: line) }
}
