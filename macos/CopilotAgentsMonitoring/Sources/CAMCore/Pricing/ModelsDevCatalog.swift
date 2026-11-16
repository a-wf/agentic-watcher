import Foundation

/// Parser and exact-match rules for the models.dev public model catalog
/// (`https://models.dev/api.json`), used only for **fallback estimates** of
/// calls without a Copilot billed amount, after an explicit user refresh.
///
/// - Source: community-maintained catalog (MIT License, Copyright (c) 2025
///   models.dev), not official GitHub Copilot or vendor pricing. Shape:
///   `{ providerKey: { id, models: { modelKey: { id, last_updated,
///   cost: { input, output, cache_read?, cache_write?, … } } } } }`, rates in
///   USD per 1M tokens. `last_updated` is model metadata, not a price
///   revision date.
/// - Namespaces: only the first-party vendor entries `anthropic`, `google`,
///   `openai` and `xai` are read; resellers/aggregators and every other
///   provider entry are ignored (no "cheapest provider" choice).
/// - Accepted records: `id` (when present) equals the key; `input` and
///   `output` are JSON numbers (never booleans or strings), finite, ≥ 0 and
///   ≤ `maxRate`; `cache_read` / `cache_write` follow the same rules when
///   present, and absent/null means unknown (never zero).
/// - Rejected records (counted in `Coverage`): no `cost`; context-size
///   tiers (`tiers`, `context_over_200k`), because stored aggregates do not
///   keep per-call context sizes; conditional rates such as a separate
///   `reasoning` price or any unknown cost key; invalid values or IDs; and
///   normalized-ID collisions with different rates.
/// - Ignored dimensions: audio-modality rates (`input_audio`,
///   `output_audio`; usage records report text-token counts) and alternate
///   opt-in modes under `experimental.modes` (standard-mode rates are used).
/// - Anthropic cache writes are billed at different rates per cache
///   lifetime (5 minutes vs 1 hour), which usage records do not report; the
///   catalog lists one flattened rate, so Anthropic `cache_write` is withheld
///   (unknown) instead of being chosen silently. Calls with cache-write
///   tokens then stay unpriced.
public enum ModelsDevCatalog {
    public static let endpoint = URL(string: "https://models.dev/api.json")!
    public static let sourceName = "models.dev"
    public static let licenseURL = "https://github.com/anomalyco/models.dev/blob/dev/LICENSE"
    public static let attribution = "Price data: models.dev community catalog, MIT License, Copyright (c) 2025 models.dev."

    /// Bump when parsing or filtering rules change: caches written by an
    /// older parser are then ignored.
    static let parserVersion = 1
    /// Decompressed response body bound.
    static let maxBodyBytes = 32 << 20
    static let maxProviders = 2_000
    static let maxModelsPerProvider = 5_000
    static let maxIdentifierBytes = 128
    /// Sanity bound in USD per 1M tokens.
    static let maxRate = 100_000.0

    /// First-party namespaces read from the catalog.
    public static let namespaces: [String] = ["anthropic", "google", "openai", "xai"]
    /// Namespaces whose single catalog cache-write rate hides a cache-TTL
    /// dimension the usage records do not report.
    static let ttlAmbiguousCacheWrite: Set<String> = ["anthropic"]
    /// Provider labels that name the host (Copilot), not the model vendor:
    /// the vendor then comes from the model family. `""` = not reported.
    static let hostLabels: Set<String> = ["", "github copilot"]
    /// Provider labels that name a first-party vendor (lowercased).
    static let vendorLabels: [String: String] = [
        "anthropic": "anthropic", "google": "google", "openai": "openai", "xai": "xai"
    ]

    static let rateKeys: Set<String> = ["input", "output", "cache_read", "cache_write"]
    static let ignoredModalityKeys: Set<String> = ["input_audio", "output_audio"]
    static let contextTierKeys: Set<String> = ["tiers", "context_over_200k"]

    /// Filtering counts for one catalog download.
    public struct Coverage: Sendable, Equatable, Codable {
        /// Distinct priced (namespace, normalized model) entries; spellings
        /// with identical rates are merged into one.
        public var usable = 0
        /// Records without any cost.
        public var noCost = 0
        /// Records with context-size tiers.
        public var contextTiers = 0
        /// Records with conditional or unknown rate dimensions.
        public var conditionalRates = 0
        /// Records with invalid IDs or rate values.
        public var invalid = 0
        /// Source records dropped because their normalized ID is shared by
        /// spellings with different rates (every record of such a group is
        /// counted, including ones with matching rates).
        public var ambiguous = 0
        /// Valid source records (counted before the collision check) whose
        /// cache-write rate was withheld (TTL).
        public var cacheWriteWithheld = 0
        /// Valid source records (counted before the collision check) whose
        /// alternate-mode rates were ignored.
        public var alternateModesIgnored = 0

        public init() {}

        /// Records not priced at all.
        public var rejected: Int { noCost + contextTiers + conditionalRates + invalid + ambiguous }
    }

    public enum ParseError: Error, Sendable, Equatable {
        case notJSONObject
        case tooLarge
        case tooManyProviders
        case tooManyModels
        case invalidProvider(String)
        case noUsableRecords
    }

    struct Parsed {
        let entries: [String: ModelPricingSnapshot.Entry]
        let coverage: Coverage
    }

    // MARK: - Parsing

    static func parse(_ data: Data) throws -> Parsed {
        guard data.count <= maxBodyBytes else { throw ParseError.tooLarge }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError.notJSONObject
        }
        guard root.count <= maxProviders else { throw ParseError.tooManyProviders }
        var coverage = Coverage()
        // Valid records grouped by normalized lookup key, keeping how many
        // source records each group holds so coverage counts records, not
        // keys. A group whose spellings disagree on rates is dropped whole.
        struct Group {
            var entry: ModelPricingSnapshot.Entry
            var records: Int
            var conflicting: Bool
        }
        var groups: [String: Group] = [:]
        for namespace in namespaces {
            guard let value = root[namespace] else { continue }
            guard let provider = value as? [String: Any],
                  let models = provider["models"] as? [String: Any],
                  provider["id"].map({ ($0 as? String) == namespace }) ?? true else {
                throw ParseError.invalidProvider(namespace)
            }
            guard models.count <= maxModelsPerProvider else { throw ParseError.tooManyModels }
            for key in models.keys.sorted() {
                guard let entry = record(namespace: namespace, key: key, value: models[key], coverage: &coverage) else {
                    continue
                }
                let lookup = self.key(namespace: namespace, model: normalize(key))
                guard var group = groups[lookup] else {
                    groups[lookup] = Group(entry: entry, records: 1, conflicting: false)
                    continue
                }
                group.records += 1
                if group.entry.price != entry.price {
                    group.conflicting = true
                } else {
                    // Same rates under two spellings (e.g. `gpt-5.1` and
                    // `gpt-5-1`): one entry, newest metadata date.
                    let newest = [group.entry.metadataUpdated, entry.metadataUpdated].compactMap { $0 }.max()
                    group.entry = ModelPricingSnapshot.Entry(price: entry.price, metadataUpdated: newest)
                }
                groups[lookup] = group
            }
        }
        var accepted: [String: ModelPricingSnapshot.Entry] = [:]
        for (lookup, group) in groups {
            if group.conflicting {
                // Every source record of the colliding spellings, including
                // ones whose rates matched an earlier spelling.
                coverage.ambiguous += group.records
            } else {
                accepted[lookup] = group.entry
            }
        }
        coverage.usable = accepted.count
        guard !accepted.isEmpty else { throw ParseError.noUsableRecords }
        return Parsed(entries: accepted, coverage: coverage)
    }

    /// One model record, or `nil` (counted in `coverage`).
    private static func record(
        namespace: String, key: String, value: Any?, coverage: inout Coverage
    ) -> ModelPricingSnapshot.Entry? {
        guard isValidIdentifier(key), let model = value as? [String: Any],
              model["id"].map({ ($0 as? String) == key }) ?? true else {
            coverage.invalid += 1
            return nil
        }
        guard let rawCost = model["cost"], !(rawCost is NSNull) else {
            coverage.noCost += 1
            return nil
        }
        guard let cost = rawCost as? [String: Any] else {
            coverage.invalid += 1
            return nil
        }
        let keys = Set(cost.keys)
        if !keys.isDisjoint(with: contextTierKeys) {
            coverage.contextTiers += 1
            return nil
        }
        if !keys.subtracting(rateKeys).subtracting(ignoredModalityKeys).isEmpty {
            coverage.conditionalRates += 1
            return nil
        }
        guard case .valid(let input) = rate(cost["input"]),
              case .valid(let output) = rate(cost["output"]) else {
            coverage.invalid += 1
            return nil
        }
        let cacheRead: Double?
        switch rate(cost["cache_read"]) {
        case .absent: cacheRead = nil
        case .valid(let value): cacheRead = value
        case .invalid:
            coverage.invalid += 1
            return nil
        }
        var cacheWrite: Double?
        switch rate(cost["cache_write"]) {
        case .absent: cacheWrite = nil
        case .valid(let value): cacheWrite = value
        case .invalid:
            coverage.invalid += 1
            return nil
        }
        if cacheWrite != nil, ttlAmbiguousCacheWrite.contains(namespace) {
            cacheWrite = nil
            coverage.cacheWriteWithheld += 1
        }
        if let experimental = model["experimental"] as? [String: Any],
           let modes = experimental["modes"] as? [String: Any],
           modes.values.contains(where: { ($0 as? [String: Any])?["cost"] != nil }) {
            coverage.alternateModesIgnored += 1
        }
        return ModelPricingSnapshot.Entry(
            price: ModelPrice(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite),
            metadataUpdated: metadataDate(model["last_updated"])
        )
    }

    enum Rate: Equatable {
        case absent
        case valid(Double)
        case invalid
    }

    /// A JSON number (not a boolean), finite, 0…`maxRate`. `nil`/null is
    /// absent; anything else is invalid.
    static func rate(_ value: Any?) -> Rate {
        guard let value, !(value is NSNull) else { return .absent }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return .invalid }
        let rate = number.doubleValue
        return isValidRate(rate) ? .valid(rate) : .invalid
    }

    static func isValidRate(_ rate: Double) -> Bool {
        rate.isFinite && rate >= 0 && rate <= maxRate
    }

    /// ASCII letters, digits and `-._:`, 1…`maxIdentifierBytes` bytes.
    static func isValidIdentifier(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= maxIdentifierBytes else { return false }
        return id.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x3A
        }
    }

    /// `YYYY-MM-DD`, else `nil` (not supplied).
    static func metadataDate(_ value: Any?) -> String? {
        guard let text = value as? String, text.utf8.count == 10 else { return nil }
        let bytes = Array(text.utf8)
        for (index, byte) in bytes.enumerated() {
            if index == 4 || index == 7 {
                guard byte == 0x2D else { return nil }
            } else if !(byte >= 0x30 && byte <= 0x39) {
                return nil
            }
        }
        return text
    }

    // MARK: - Matching

    /// Lowercased, `.`/`_`/space mapped to `-` (the `PriceTable`
    /// convention, so `claude-opus-5.5` matches catalog key
    /// `claude-opus-5-5`). No prefix/suffix stripping.
    static func normalize(_ model: String) -> String {
        var out = model.lowercased()
        for separator in [".", "_", " "] { out = out.replacingOccurrences(of: separator, with: "-") }
        return out
    }

    static func key(namespace: String, model: String) -> String {
        namespace + "/" + model
    }

    /// Exact catalog key for a stored usage row, or `nil` when the vendor is
    /// unknown, ambiguous or a reseller. Up to three explicit signals must
    /// agree and at least one must exist:
    /// - the provider label: a host label (`GitHub Copilot`, or none
    ///   reported) carries no vendor; a first-party vendor name
    ///   (`Anthropic`, `Google`, `OpenAI`, `xAI`) names it; any other label
    ///   (reseller, BYOK gateway, …) makes the row unknown;
    /// - a `vendor/` path prefix on the model ID (must be a namespace);
    /// - the model family: `claude-` → anthropic, `gpt-`/`chatgpt-`/`o<N>` →
    ///   openai, `gemini-` → google, `grok-` → xai.
    public static func lookupKey(providerLabel: String, model: String) -> String? {
        let id = normalize(model.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !id.isEmpty, id.utf8.count <= maxIdentifierBytes * 2 else { return nil }
        var pathNamespace: String?
        var bare = id
        if let slash = id.firstIndex(of: "/") {
            let prefix = String(id[..<slash])
            bare = String(id[id.index(after: slash)...])
            guard namespaces.contains(prefix), !bare.isEmpty, !bare.contains("/") else { return nil }
            pathNamespace = prefix
        }
        let label = providerLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let labelNamespace: String?
        if hostLabels.contains(label) {
            labelNamespace = nil
        } else if let vendor = vendorLabels[label] {
            labelNamespace = vendor
        } else {
            return nil
        }
        let signals = Set([labelNamespace, pathNamespace, familyNamespace(bare)].compactMap { $0 })
        guard signals.count == 1, let namespace = signals.first else { return nil }
        return key(namespace: namespace, model: bare)
    }

    /// Vendor implied by a normalized model ID's family, if any.
    static func familyNamespace(_ id: String) -> String? {
        if id.hasPrefix("claude-") { return "anthropic" }
        if id.hasPrefix("gpt-") || id.hasPrefix("chatgpt-") { return "openai" }
        let head = id.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        if head.count >= 2, head.first == "o", head.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }) { return "openai" }
        if id.hasPrefix("gemini-") { return "google" }
        if id.hasPrefix("grok-") { return "xai" }
        return nil
    }
}
