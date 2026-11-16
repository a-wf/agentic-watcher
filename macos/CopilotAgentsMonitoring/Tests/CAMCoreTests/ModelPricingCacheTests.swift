import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class ModelPricingCacheTests: XCTestCase {
    func testRoundTripNormalizedCachePermissionsReplacementAndNoUsageData() throws {
        let home = try SyntheticHome(createRoots: false)
        let cache = ModelPricingCache(directory: home.storeURL)
        if case .missing = cache.load(now: home.now) {} else { XCTFail("Missing cache") }
        let first = try pricingSnapshot(revision: 7, fetchedAt: home.now)
        try cache.save(first)
        let old = try Data(contentsOf: cache.fileURL)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(["format", "version", "parserVersion", "source", "endpoint",
                                              "license", "currency", "unit", "fetchedAt", "coverage", "models"]))
        XCTAssertEqual(object["currency"] as? String, "USD")
        XCTAssertEqual(object["unit"] as? String, "per-1M-tokens")
        XCTAssertTrue((object["license"] as? String)?.contains("MIT License") == true)
        let models = try XCTUnwrap(object["models"] as? [[String: Any]])
        XCTAssertEqual(models.first?["model"] as? String, "gpt-5-1")
        XCTAssertEqual(try permissions(cache.directory), 0o700)
        XCTAssertEqual(try permissions(cache.fileURL), 0o600)
        guard case .snapshot(let loaded) = cache.load(now: home.now) else { return XCTFail("Valid cache") }
        XCTAssertEqual(loaded.entries, first.entries)
        XCTAssertEqual(loaded.fetchedAt, first.fetchedAt)
        XCTAssertEqual(loaded.coverage, first.coverage)
        XCTAssertEqual(loaded.revision, 0, "Service assigns the process-local revision")
        try cache.save(pricingSnapshot(revision: 8, input: 9, fetchedAt: home.now))
        guard case .snapshot(let replaced) = cache.load(now: home.now) else { return XCTFail("Replacement") }
        XCTAssertEqual(replaced.price(provider: "OpenAI", model: "gpt-5.1")?.input, 9)
        XCTAssertNotEqual(try Data(contentsOf: cache.fileURL), old)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.storeURL.path), [ModelPricingCache.fileName])
    }

    func testCorruptIncompatibleOrPartiallyInvalidCacheIsRejectedAsAWholeWithoutDeletion() throws {
        let home = try SyntheticHome(createRoots: false)
        let cache = ModelPricingCache(directory: home.storeURL)
        try cache.save(pricingSnapshot(fetchedAt: home.now))
        let good = try Data(contentsOf: cache.fileURL)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        var mutations: [(String, [String: Any])] = []
        for (field, value) in [
            ("format", "wrong"), ("version", 99), ("parserVersion", 99),
            ("source", "official"), ("endpoint", "https://example.invalid"),
            ("currency", "EUR"), ("unit", "per-token"), ("fetchedAt", "2099-01-01T00:00:00Z"),
            ("models", [])
        ] as [(String, Any)] {
            var changed = original
            changed[field] = value
            mutations.append((field, changed))
        }
        for (field, value) in [
            ("input", -1), ("output", true), ("cacheRead", "1"), ("provider", "reseller"),
            ("model", "gpt-5.1"), ("model", String(repeating: "a", count: 129)),
            ("metadataUpdated", "not-a-date")
        ] as [(String, Any)] {
            var changed = original
            var models = try XCTUnwrap(changed["models"] as? [[String: Any]])
            models[0][field] = value
            changed["models"] = models
            mutations.append(("model.\(field)=\(value)", changed))
        }
        var duplicate = original
        let models = try XCTUnwrap(original["models"] as? [[String: Any]])
        duplicate["models"] = models + models
        var coverage = try XCTUnwrap(original["coverage"] as? [String: Any])
        coverage["usable"] = 2
        duplicate["coverage"] = coverage
        mutations.append(("duplicate", duplicate))
        for value in [-1, 2] {
            var changed = original
            var coverage = try XCTUnwrap(original["coverage"] as? [String: Any])
            coverage["usable"] = value
            changed["coverage"] = coverage
            mutations.append(("coverage \(value)", changed))
        }
        var anthropicTTL = original
        var ttlModels = models
        ttlModels[0]["provider"] = "anthropic"
        ttlModels[0]["cacheWrite"] = 2
        anthropicTTL["models"] = ttlModels
        mutations.append(("ambiguous cache TTL", anthropicTTL))
        for (name, mutation) in mutations {
            let data = try JSONSerialization.data(withJSONObject: mutation, options: [.sortedKeys])
            try data.write(to: cache.fileURL)
            if case .invalid = cache.load(now: home.now) {} else { XCTFail("Accepted invalid cache: \(name)") }
            XCTAssertEqual(try Data(contentsOf: cache.fileURL), data, "Do not delete corrupt cache: \(name)")
        }
        try Data("{broken".utf8).write(to: cache.fileURL)
        if case .invalid = cache.load(now: home.now) {} else { XCTFail("Accepted malformed JSON") }
    }

    func testCacheRefusesSymlinkAndOversizeFileAndFailedRenameCleansTemporary() throws {
        let home = try SyntheticHome(createRoots: false)
        let cache = ModelPricingCache(directory: home.storeURL)
        try cache.save(pricingSnapshot(fetchedAt: home.now))
        let preserved = try Data(contentsOf: cache.fileURL)
        let moved = home.path("last-good.json")
        try FileManager.default.moveItem(at: cache.fileURL, to: moved)
        try FileManager.default.createSymbolicLink(at: cache.fileURL, withDestinationURL: moved)
        if case .invalid = cache.load(now: home.now) {} else { XCTFail("Followed file symlink") }
        try FileManager.default.removeItem(at: cache.fileURL)
        try FileManager.default.createDirectory(at: cache.fileURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try cache.save(pricingSnapshot(input: 9, fetchedAt: home.now)))
        XCTAssertEqual(try Data(contentsOf: moved), preserved)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.directory.path), [ModelPricingCache.fileName],
                       "Failed rename must remove its temporary")
        try FileManager.default.removeItem(at: cache.fileURL)
        XCTAssertTrue(FileManager.default.createFile(atPath: cache.fileURL.path, contents: nil))
        let handle = try FileHandle(forWritingTo: cache.fileURL)
        try handle.truncate(atOffset: UInt64(ModelPricingCache.maxFileBytes + 1))
        try handle.close()
        if case .invalid = cache.load(now: home.now) {} else { XCTFail("Accepted oversized cache") }
        let link = home.path("linked-directory")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home.storeURL)
        let linked = ModelPricingCache(directory: link)
        if case .invalid = linked.load(now: home.now) {} else { XCTFail("Followed directory symlink") }
        XCTAssertThrowsError(try linked.save(pricingSnapshot(fetchedAt: home.now)))
    }

    private func permissions(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber).intValue
    }
}
