import Foundation

/// USD list price per 1 million tokens.
///
/// Input and output rates are always known. A cache rate is `nil` when the
/// source does not supply one (unknown, never zero); an estimate that needs
/// a missing rate (cache-read or cache-write tokens reported) is unavailable
/// instead of being priced at zero or at another rate (see `PriceTable.cost`).
public struct ModelPrice: Sendable, Equatable {
    public let input: Double
    public let output: Double
    public let cacheRead: Double?
    public let cacheWrite: Double?

    public init(input: Double, output: Double, cacheRead: Double?, cacheWrite: Double?) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }
}

/// Bundled, editable price table: **fallback estimate only**.
///
/// The Tokens tab and header show GitHub Copilot's own billed amount per
/// call (`copilotUsage.totalNanoAiu`, see `CopilotBilling`) wherever usage
/// records carry it. This table prices only calls without one (logs written
/// before Copilot recorded billing, BYOK calls, missing or non-final
/// values); such amounts are labelled "est." / "partial est.".
///
/// - Provenance: approximate public pay-as-you-go API list prices per model
///   family as known on `asOf`. Copilot's own per-token prices (and its
///   tiered/discounted rates) differ: these numbers are an "if you paid API
///   list price" estimate, never a bill.
/// - Editing: change or add rows in `entries` and rebuild. Normalization
///   lowercases the ID and maps `.`/`_`/space to `-`, so `claude-opus-5.5`
///   and `claude-opus-5-5` are the same ID.
///   - Claude rows match by tier and version (`claude: (tier, minVersion)`):
///     the ID's (major, minor) version is parsed (`claude-opus-4-6` = 4.6,
///     `claude-opus-4-20250514` = 4.0, `claude-3-5-haiku` = 3.5; compared
///     as integers, so 4.10 > 4.5) and the row with the highest
///     `minVersion` ≤ that version wins, so any newer minor version (4.6,
///     4.7, 5, …) gets the current row, not a legacy one. An unversioned
///     tier ID (`claude-sonnet`) gets the newest row of that tier.
///   - Other rows list normalized prefixes; the longest matching prefix
///     (ending at the ID's end or a `-`) wins.
/// - Cache semantics (verified for Copilot usage records): `inputTokens`
///   *includes* cache-read and cache-write tokens. Cost =
///   max(0, input − cacheRead − cacheWrite) × input rate + cacheRead ×
///   cache-read rate + cacheWrite × cache-write rate + output × output rate.
///   If a provider reports input *excluding* cache tokens, this
///   under-estimates (uncached input is clamped at zero).
/// - Unknown models have no price; their tokens make an estimate partial.
/// - This table is the default (`ModelPricingSnapshot.bundled`). A manual
///   refresh from the models.dev catalog replaces it with exact catalog
///   matches only (`ModelPricingSnapshot`); this table is never extrapolated
///   into, or mixed with, refreshed rates.
public enum PriceTable {
    public static let asOf = "2026-11-01"
    public static let note = "Calls without a Copilot billed amount are estimated from bundled API list prices (as of \(asOf)); Copilot's own rates differ."

    struct Entry {
        let family: String
        let prefixes: [String]
        let price: ModelPrice
        /// Claude tier (`opus`/`sonnet`/`haiku`) and minimum (major, minor)
        /// version.
        var claude: (tier: String, minVersion: ClaudeVersion)? = nil

        init(family: String, prefixes: [String] = [], price: ModelPrice, claude: (tier: String, minVersion: ClaudeVersion)? = nil) {
            self.family = family
            self.prefixes = prefixes
            self.price = price
            self.claude = claude
        }
    }

    static let entries: [Entry] = [
        // Anthropic Claude
        Entry(family: "Claude Opus (≥ 4.5)",
              price: ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25),
              claude: ("opus", ClaudeVersion(4, 5))),
        Entry(family: "Claude Opus (< 4.5)",
              price: ModelPrice(input: 15, output: 75, cacheRead: 1.5, cacheWrite: 18.75),
              claude: ("opus", ClaudeVersion(0, 0))),
        Entry(family: "Claude Sonnet",
              price: ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75),
              claude: ("sonnet", ClaudeVersion(0, 0))),
        Entry(family: "Claude Haiku (≥ 4.5)",
              price: ModelPrice(input: 1, output: 5, cacheRead: 0.1, cacheWrite: 1.25),
              claude: ("haiku", ClaudeVersion(4, 5))),
        Entry(family: "Claude Haiku (< 4.5)",
              price: ModelPrice(input: 0.8, output: 4, cacheRead: 0.08, cacheWrite: 1),
              claude: ("haiku", ClaudeVersion(0, 0))),
        // OpenAI GPT (cache writes are not billed separately: input rate)
        Entry(family: "GPT-6 Sol", prefixes: ["gpt-6-sol", "gpt-6-1-sol", "gpt-6-2-sol"],
              price: ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 1.25)),
        Entry(family: "GPT-6 Astra", prefixes: ["gpt-6-astra", "gpt-6-1-astra"],
              price: ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 1.25)),
        Entry(family: "GPT-6 Terra", prefixes: ["gpt-6-terra", "gpt-6-1-terra"],
              price: ModelPrice(input: 0.25, output: 2, cacheRead: 0.025, cacheWrite: 0.25)),
        Entry(family: "GPT-6 Luna", prefixes: ["gpt-6-luna", "gpt-6-1-luna"],
              price: ModelPrice(input: 0.05, output: 0.4, cacheRead: 0.005, cacheWrite: 0.05)),
        Entry(family: "GPT-5 Codex", prefixes: ["gpt-5-codex", "gpt-5-1-codex", "gpt-5-2-codex", "gpt-5-3-codex"],
              price: ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 1.25)),
        Entry(family: "GPT-5 mini", prefixes: ["gpt-5-mini", "gpt-5-1-mini"],
              price: ModelPrice(input: 0.25, output: 2, cacheRead: 0.025, cacheWrite: 0.25)),
        Entry(family: "GPT-5 nano", prefixes: ["gpt-5-nano"],
              price: ModelPrice(input: 0.05, output: 0.4, cacheRead: 0.005, cacheWrite: 0.05)),
        Entry(family: "GPT-5", prefixes: ["gpt-5"],
              price: ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 1.25)),
        Entry(family: "GPT-4.1 mini", prefixes: ["gpt-4-1-mini"],
              price: ModelPrice(input: 0.4, output: 1.6, cacheRead: 0.1, cacheWrite: 0.4)),
        Entry(family: "GPT-4.1", prefixes: ["gpt-4-1"],
              price: ModelPrice(input: 2, output: 8, cacheRead: 0.5, cacheWrite: 2)),
        Entry(family: "GPT-4o mini", prefixes: ["gpt-4o-mini"],
              price: ModelPrice(input: 0.15, output: 0.6, cacheRead: 0.075, cacheWrite: 0.15)),
        Entry(family: "GPT-4o", prefixes: ["gpt-4o"],
              price: ModelPrice(input: 2.5, output: 10, cacheRead: 1.25, cacheWrite: 2.5)),
        // Google Gemini
        Entry(family: "Gemini Flash", prefixes: ["gemini-2-5-flash", "gemini-3-flash", "gemini-3-8-flash", "gemini-4-flash"],
              price: ModelPrice(input: 0.3, output: 2.5, cacheRead: 0.03, cacheWrite: 0.3)),
        Entry(family: "Gemini Pro", prefixes: ["gemini-2-5-pro", "gemini-3-pro", "gemini-4-argon", "gemini-4-carbon", "gemini-4-pro"],
              price: ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 1.25)),
        // xAI Grok
        Entry(family: "Grok", prefixes: ["grok-4", "grok-code"],
              price: ModelPrice(input: 3, output: 15, cacheRead: 0.75, cacheWrite: 3))
    ]

    static func normalize(_ model: String) -> String {
        var out = model.lowercased()
        for separator in [".", "_", " "] { out = out.replacingOccurrences(of: separator, with: "-") }
        // Strip a vendor path prefix such as "anthropic/".
        if let slash = out.lastIndex(of: "/") { out = String(out[out.index(after: slash)...]) }
        return out
    }

    static let claudeTiers: Set<String> = ["opus", "sonnet", "haiku"]

    /// Integer (major, minor) version, compared component-wise (4.10 > 4.5).
    struct ClaudeVersion: Comparable {
        let major: Int
        let minor: Int

        init(_ major: Int, _ minor: Int) {
            self.major = major
            self.minor = minor
        }

        static func < (lhs: ClaudeVersion, rhs: ClaudeVersion) -> Bool {
            (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
        }
    }

    /// Tier and version of a normalized Claude ID, in either naming scheme:
    /// `claude-<tier>-<major>[-<minor>]…` or `claude-<major>[-<minor>]-<tier>…`.
    /// A minor component must be 1–2 digits (an 8-digit date suffix is not a
    /// minor version). `version` is `nil` for an unversioned tier ID.
    static func claudeVersion(_ id: String) -> (tier: String, version: ClaudeVersion?)? {
        let parts = id.split(separator: "-").map(String.init)
        guard parts.count >= 2, parts[0] == "claude" else { return nil }
        func smallNumber(_ index: Int) -> Int? {
            guard index < parts.count, (1...2).contains(parts[index].count),
                  parts[index].allSatisfy(\.isNumber) else { return nil }
            return Int(parts[index])
        }
        func version(major: Int, minorIndex: Int) -> ClaudeVersion {
            ClaudeVersion(major, smallNumber(minorIndex) ?? 0)
        }
        if claudeTiers.contains(parts[1]) {
            guard let major = smallNumber(2) else { return (parts[1], nil) }
            return (parts[1], version(major: major, minorIndex: 3))
        }
        guard let major = smallNumber(1) else { return nil }
        if let minor = smallNumber(2), parts.count > 3, claudeTiers.contains(parts[3]) {
            return (parts[3], ClaudeVersion(major, minor))
        }
        if parts.count > 2, claudeTiers.contains(parts[2]) { return (parts[2], ClaudeVersion(major, 0)) }
        return nil
    }

    /// Price for a model ID: Claude by tier/version (most specific
    /// `minVersion` first), others by longest normalized prefix. A prefix
    /// must end at the ID's end or at a `-` boundary, so `gpt-5` does not
    /// match `gpt-50`.
    public static func price(for model: String) -> ModelPrice? {
        let id = normalize(model)
        guard !id.isEmpty else { return nil }
        if let claude = claudeVersion(id) {
            let candidates = entries.compactMap { entry -> (ClaudeVersion, ModelPrice)? in
                guard let rule = entry.claude, rule.tier == claude.tier else { return nil }
                if let version = claude.version, rule.minVersion > version { return nil }
                return (rule.minVersion, entry.price)
            }
            if let best = candidates.max(by: { $0.0 < $1.0 }) { return best.1 }
        }
        var best: (length: Int, price: ModelPrice)?
        for entry in entries {
            for prefix in entry.prefixes where id.hasPrefix(prefix) {
                let rest = id.dropFirst(prefix.count)
                guard rest.isEmpty || rest.first == "-" else { continue }
                if prefix.count > (best?.length ?? 0) { best = (prefix.count, entry.price) }
            }
        }
        return best?.price
    }

    /// Estimated USD for known token sums (see type documentation), or
    /// `nil` when a rate the sums need is missing (cache-read or cache-write
    /// tokens without a cache-read or cache-write rate).
    public static func cost(input: Int64, output: Int64, cacheRead: Int64, cacheWrite: Int64, price: ModelPrice) -> Double? {
        guard cacheRead <= 0 || price.cacheRead != nil,
              cacheWrite <= 0 || price.cacheWrite != nil else { return nil }
        // Same arithmetic and summation order as before optional rates; a
        // missing rate only ever multiplies zero (or fewer) tokens here.
        let uncached = max(0, Double(input) - Double(cacheRead) - Double(cacheWrite))
        let total = uncached * price.input
            + Double(cacheRead) * (price.cacheRead ?? 0)
            + Double(cacheWrite) * (price.cacheWrite ?? 0)
            + Double(output) * price.output
        return total / 1_000_000
    }
}

/// Where the active fallback rates come from.
public enum ModelPricingSource: String, Sendable, Codable {
    /// `PriceTable`, compiled into the app (dated `PriceTable.asOf`).
    case bundled
    /// The models.dev community catalog, fetched on the user's explicit
    /// request (`ModelPricingService.refresh`) and cached on disk.
    case modelsDev
}

/// One immutable set of fallback rates plus its provenance. Each Tokens-tab
/// or header query receives exactly one snapshot (never a global mutable
/// table), so a response is always priced consistently and carries the
/// `revision` it was built with.
///
/// - Bundled (`revision` 0): the legacy `PriceTable` resolver, unchanged
///   (provider label ignored; Claude tier/version and prefix rules).
/// - models.dev: exact matches only. The model's first-party namespace comes
///   from `ModelsDevCatalog.lookupKey` (explicit, conflict-free provider
///   label / vendor path / model-family rules); the normalized model ID must
///   then equal a catalog key in that namespace. No prefix, suffix, version
///   or "cheapest reseller" fallbacks, and no bundled rates mixed in: a model
///   the catalog does not price is unpriced (shown as missing coverage).
///
/// Only calls without a Copilot billed amount are ever priced; billed
/// amounts (`CopilotBilling`) are identical under every snapshot.
public struct ModelPricingSnapshot: Sendable {
    public struct Entry: Sendable, Equatable {
        public let price: ModelPrice
        /// The catalog's `last_updated` for the model record (YYYY-MM-DD):
        /// model *metadata* date, not guaranteed to be when the price
        /// changed. `nil` when not supplied.
        public let metadataUpdated: String?

        public init(price: ModelPrice, metadataUpdated: String?) {
            self.price = price
            self.metadataUpdated = metadataUpdated
        }
    }

    /// Monotonic per app run: 0 = bundled, then +1 per activated snapshot
    /// (cache load or successful refresh). Responses built with an older
    /// revision are discarded by the app.
    public let revision: Int
    public let source: ModelPricingSource
    /// When the catalog was downloaded (models.dev only).
    public let fetchedAt: Date?
    /// Catalog filtering counts (models.dev only).
    public let coverage: ModelsDevCatalog.Coverage?
    /// Keyed by `ModelsDevCatalog.key(namespace:model:)`; empty for bundled.
    public let entries: [String: Entry]

    public static let bundled = ModelPricingSnapshot(
        revision: 0, source: .bundled, fetchedAt: nil, coverage: nil, entries: [:]
    )

    public init(revision: Int, source: ModelPricingSource, fetchedAt: Date?,
                coverage: ModelsDevCatalog.Coverage?, entries: [String: Entry]) {
        self.revision = revision
        self.source = source
        self.fetchedAt = fetchedAt
        self.coverage = coverage
        self.entries = entries
    }

    func withRevision(_ revision: Int) -> ModelPricingSnapshot {
        ModelPricingSnapshot(revision: revision, source: source, fetchedAt: fetchedAt, coverage: coverage, entries: entries)
    }

    /// Rate for a stored usage row's provider label and model ID, or `nil`
    /// (unknown, reseller/ambiguous provider, or not priced by the source).
    public func price(provider: String, model: String) -> ModelPrice? {
        switch source {
        case .bundled:
            return PriceTable.price(for: model)
        case .modelsDev:
            guard let key = ModelsDevCatalog.lookupKey(providerLabel: provider, model: model) else { return nil }
            return entries[key]?.price
        }
    }

    /// Bundled table date, or the catalog download date (UTC, YYYY-MM-DD).
    public var asOf: String {
        switch source {
        case .bundled: return PriceTable.asOf
        case .modelsDev: return fetchedAt.map(Self.utcDay) ?? "unknown date"
        }
    }

    /// Footnote for estimated costs (`TokenUsageSnapshot.pricingNote`).
    public var note: String {
        switch source {
        case .bundled:
            return PriceTable.note
        case .modelsDev:
            return "Calls without a Copilot billed amount are estimated from current standard API list prices (models.dev community catalog, fetched \(asOf) UTC) applied to retained usage: not historical tariffs and not a bill; Copilot's own rates differ."
        }
    }

    /// One-line source description for detail views.
    public var provenance: String {
        switch source {
        case .bundled:
            return "Fallback pricing: bundled table as of \(PriceTable.asOf)."
        case .modelsDev:
            return "Fallback pricing: \(ModelsDevCatalog.sourceName) catalog fetched \(asOf) UTC (\(entries.count) model\(entries.count == 1 ? "" : "s") priced; community data, not official Copilot pricing)."
        }
    }

    /// Newest catalog model-metadata date (`last_updated`), `nil` when none
    /// was supplied (or bundled).
    public var newestMetadataDate: String? {
        entries.values.compactMap(\.metadataUpdated).max()
    }

    static func utcDay(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withFullDate]
        return formatter.string(from: date)
    }
}
