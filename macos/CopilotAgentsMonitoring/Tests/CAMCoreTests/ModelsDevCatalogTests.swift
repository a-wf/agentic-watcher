import Foundation
import XCTest
@testable import CAMCore

final class ModelsDevCatalogTests: XCTestCase {
    func testOnlyFirstPartyStandardTextPricesWithFilteringAndMetadata() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "openai": ["id": "openai", "models": [
                "gpt-5.1": ["id": "gpt-5.1", "last_updated": "2026-10-25",
                            "cost": ["input": 2, "output": 8, "input_audio": 999, "output_audio": 999],
                            "experimental": ["modes": ["fast": ["cost": ["input": 99, "output": 99]]]]],
                "free": ["cost": ["input": 0, "output": 0]],
                "no-cost": ["name": "No price"],
                "tiered": ["cost": ["input": 1, "output": 2, "context_over_200k": ["input": 9]]],
                "tiers": ["cost": ["input": 1, "output": 2, "tiers": []]],
                "reasoning": ["cost": ["input": 1, "output": 2, "reasoning": 3]],
                "future-key": ["cost": ["input": 1, "output": 2, "new_dimension": 3]],
                "bad-id": ["id": "different", "cost": ["input": 1, "output": 2]]
            ]],
            "anthropic": ["models": ["claude-opus-5-5": [
                "cost": ["input": 5, "output": 25, "cache_read": 0.5, "cache_write": 6.25]
            ]]],
            "google": ["models": ["gemini-example": ["cost": ["input": 1, "output": 2, "cache_write": 3]]]],
            "xai": ["models": ["grok-example": ["cost": ["input": 1, "output": 2]]]],
            "openrouter": ["models": ["gpt-5.1": ["cost": ["input": 0.01, "output": 0.01]]]],
            "reseller": "irrelevant malformed provider"
        ])
        let parsed = try ModelsDevCatalog.parse(data)
        XCTAssertEqual(parsed.coverage.usable, 5)
        XCTAssertEqual(parsed.coverage.noCost, 1)
        XCTAssertEqual(parsed.coverage.contextTiers, 2)
        XCTAssertEqual(parsed.coverage.conditionalRates, 2)
        XCTAssertEqual(parsed.coverage.invalid, 1)
        XCTAssertEqual(parsed.coverage.rejected, 6)
        XCTAssertEqual(parsed.coverage.cacheWriteWithheld, 1)
        XCTAssertEqual(parsed.coverage.alternateModesIgnored, 1)
        let openai = try XCTUnwrap(parsed.entries["openai/gpt-5-1"])
        XCTAssertEqual(openai.price, ModelPrice(input: 2, output: 8, cacheRead: nil, cacheWrite: nil))
        XCTAssertEqual(openai.metadataUpdated, "2026-10-25")
        XCTAssertNil(parsed.entries["anthropic/claude-opus-5-5"]?.price.cacheWrite)
        XCTAssertEqual(parsed.entries["google/gemini-example"]?.price.cacheWrite, 3)
        XCTAssertFalse(parsed.entries.keys.contains { $0.hasPrefix("openrouter/") })
    }

    func testRatesRejectBooleanStringNonfiniteNegativeAndUnreasonableValues() throws {
        for value in [true, false, "2", -0.01, Double.nan, Double.infinity,
                      -Double.infinity, 100_000.01] as [Any] {
            XCTAssertEqual(ModelsDevCatalog.rate(value), .invalid, "\(value)")
        }
        XCTAssertEqual(ModelsDevCatalog.rate(nil), .absent)
        XCTAssertEqual(ModelsDevCatalog.rate(NSNull()), .absent)
        for value in [0.0, 0.0001, 100_000] {
            XCTAssertEqual(ModelsDevCatalog.rate(value), .valid(value))
        }
        // Exercise the JSON bridge as well as the direct numeric seam.
        var models: [String: Any] = ["good": ["cost": ["input": 0, "output": 100_000]]]
        for (index, bad) in ([true, "1", -1, 100_001] as [Any]).enumerated() {
            for field in ["input", "output", "cache_read", "cache_write"] {
                var cost: [String: Any] = ["input": 1, "output": 2]
                cost[field] = bad
                models["bad-\(index)-\(field)"] = ["cost": cost]
            }
        }
        models["missing-input"] = ["cost": ["output": 2]]
        models["null-output"] = ["cost": ["input": 1, "output": NSNull()]]
        models["null-cache"] = ["cost": ["input": 1, "output": 2, "cache_read": NSNull()]]
        let parsed = try ModelsDevCatalog.parse(JSONSerialization.data(withJSONObject: ["openai": ["models": models]]))
        XCTAssertEqual(parsed.coverage.invalid, 18)
        XCTAssertEqual(parsed.coverage.usable, 2)
        XCTAssertNil(parsed.entries["openai/null-cache"]?.price.cacheRead)
    }

    func testNormalizedCollisionsDropEveryConflictingSpellingButMergeIdenticalRates() throws {
        let parsed = try ModelsDevCatalog.parse(JSONSerialization.data(withJSONObject: ["openai": ["models": [
            "gpt-5.1": ["cost": ["input": 2, "output": 8]],
            "gpt-5_1": ["cost": ["input": 3, "output": 8]],
            "gpt-5-1": ["cost": ["input": 2, "output": 8]],
            "same.1": ["last_updated": "2026-01-01", "cost": ["input": 1, "output": 2]],
            "same_1": ["last_updated": "2026-02-01", "cost": ["input": 1, "output": 2]]
        ]]]))
        XCTAssertEqual(parsed.coverage.ambiguous, 3)
        XCTAssertEqual(parsed.coverage.usable, 1)
        XCTAssertNil(parsed.entries["openai/gpt-5-1"])
        XCTAssertEqual(parsed.entries["openai/same-1"]?.metadataUpdated, "2026-02-01")
    }

    func testMalformedCatalogsAndCountBoundsAreRejected() throws {
        for bytes in [Data(), Data("not json".utf8), Data("[]".utf8), Data("null".utf8)] {
            XCTAssertThrowsError(try ModelsDevCatalog.parse(bytes)) {
                XCTAssertEqual($0 as? ModelsDevCatalog.ParseError, .notJSONObject)
            }
        }
        for root: [String: Any] in [
            [:], ["openrouter": ["models": [:]]], ["openai": ["models": ["empty": [:]]]]
        ] {
            XCTAssertThrowsError(try ModelsDevCatalog.parse(JSONSerialization.data(withJSONObject: root))) {
                XCTAssertEqual($0 as? ModelsDevCatalog.ParseError, .noUsableRecords)
            }
        }
        for provider: Any in [42, ["id": "reseller", "models": [:]], ["models": []]] {
            XCTAssertThrowsError(try ModelsDevCatalog.parse(JSONSerialization.data(withJSONObject: ["openai": provider]))) {
                XCTAssertEqual($0 as? ModelsDevCatalog.ParseError, .invalidProvider("openai"))
            }
        }
        let providers = Dictionary(uniqueKeysWithValues: (0...ModelsDevCatalog.maxProviders).map { ("p\($0)", 0) })
        XCTAssertThrowsError(try ModelsDevCatalog.parse(JSONSerialization.data(withJSONObject: providers))) {
            XCTAssertEqual($0 as? ModelsDevCatalog.ParseError, .tooManyProviders)
        }
        let models = Dictionary(uniqueKeysWithValues: (0...ModelsDevCatalog.maxModelsPerProvider).map { ("m\($0)", [:] as [String: Int]) })
        XCTAssertThrowsError(try ModelsDevCatalog.parse(JSONSerialization.data(withJSONObject: ["openai": ["models": models]]))) {
            XCTAssertEqual($0 as? ModelsDevCatalog.ParseError, .tooManyModels)
        }
    }

    func testExactLookupRequiresAllVendorSignalsToAgree() {
        let accepted: [(String, String, String)] = [
            ("GitHub Copilot", " CLAUDE_OPUS_5.5 ", "anthropic/claude-opus-5-5"),
            ("", "gpt 5.1", "openai/gpt-5-1"),
            (" OpenAI ", "openai/GPT-5.1", "openai/gpt-5-1"),
            ("", "o3-mini", "openai/o3-mini"),
            ("GitHub Copilot", "chatgpt-example", "openai/chatgpt-example"),
            ("", "gemini-2.5-pro", "google/gemini-2-5-pro"),
            ("xAI", "grok-4", "xai/grok-4"),
            ("OpenAI", "non-family", "openai/non-family"),
            ("", "google/non-family", "google/non-family")
        ]
        for (provider, model, key) in accepted {
            XCTAssertEqual(ModelsDevCatalog.lookupKey(providerLabel: provider, model: model), key)
        }
        for (provider, model) in [
            ("OpenAI", "claude-opus-5.5"), ("Google", "openai/gpt-5.1"),
            ("", "anthropic/gpt-5.1"), ("Reseller", "openai/gpt-5.1"),
            ("OpenRouter", "gpt-5.1"), ("", "custom"), ("", "oX-mini"),
            ("", "reseller/gpt-5.1"), ("", "openai/a/b"), ("", ""), ("", "openai/")
        ] {
            XCTAssertNil(ModelsDevCatalog.lookupKey(providerLabel: provider, model: model), "\(provider):\(model)")
        }
    }

    func testSnapshotUsesExactCatalogOnlyAndPreservesLegacyBundledResolver() throws {
        let snapshot = try pricingSnapshot(revision: 7)
        XCTAssertEqual(snapshot.price(provider: "GitHub Copilot", model: "GPT_5.1")?.input, 2)
        for model in ["gpt-5", "gpt-5.1-extra", "gpt-5.2", "claude-opus-5.5"] {
            XCTAssertNil(snapshot.price(provider: "GitHub Copilot", model: model), model)
        }
        XCTAssertNil(snapshot.price(provider: "Anthropic", model: "gpt-5.1"))
        for model in ["gpt-5.1-extra", "claude-opus-9.9", "anthropic/claude-opus-4-1"] {
            XCTAssertEqual(ModelPricingSnapshot.bundled.price(provider: "unknown", model: model), PriceTable.price(for: model))
        }
        XCTAssertEqual(ModelPricingSnapshot.bundled.revision, 0)
        XCTAssertEqual(snapshot.revision, 7)
        XCTAssertEqual(snapshot.source, .modelsDev)
        XCTAssertEqual(snapshot.asOf, "2024-01-02")
        XCTAssertEqual(snapshot.newestMetadataDate, "2026-10-25")
        XCTAssertTrue(snapshot.note.contains("not historical tariffs and not a bill"))
        XCTAssertTrue(snapshot.provenance.contains("community data, not official Copilot pricing"))
    }
}
