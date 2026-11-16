import CAMCore
import SwiftUI

/// Fallback model-price source and its manual refresh (Tokens tab, mounted
/// outside the usage/no-data states so it is always reachable).
///
/// Shows which rates price calls without a Copilot billed amount (bundled
/// table or a downloaded models.dev catalog), when they were fetched, the
/// catalog's model-metadata date separately, cache state, filtering coverage
/// and unpriced calls in the shown period. The Refresh button is the only
/// network trigger in the app; opening the tab or starting the app never
/// fetches.
struct ModelPricingCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let pricing = model.pricing
        Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    SectionTitle(text: "Fallback model prices")
                    refreshButton
                }
                Label(sourceLine(pricing), systemImage: pricing.source == .bundled ? "shippingbox" : "arrow.down.circle")
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                if let error = model.pricingRefreshError {
                    Label(failureText(error, pricing: pricing), systemImage: "exclamationmark.triangle")
                        .font(.system(size: 10.5, design: .rounded))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let unpriced = unpricedCallsInPeriod, unpriced > 0 {
                    Text(verbatim: "\(TokenFormat.calls(unpriced)) without a Copilot billed amount in this period \(unpriced == 1 ? "has" : "have") no usable list price and \(unpriced == 1 ? "is" : "are") not estimated.")
                        .font(.system(size: 10.5, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(verbatim: scopeText(pricing))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(detailLines(pricing).enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line)
                                .font(.system(size: 10.5))
                                .foregroundStyle(Theme.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("Source details")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private var refreshButton: some View {
        Button {
            model.refreshModelPricing()
        } label: {
            if model.isRefreshingPricing {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text("Refreshing…")
                }
            } else {
                Label(refreshTitle, systemImage: "arrow.clockwise")
            }
        }
        .font(.system(size: 10.5, weight: .medium, design: .rounded))
        .buttonStyle(.borderless)
        .disabled(model.isRefreshingPricing)
        .fixedSize()
        .help("Download standard API list prices from \(ModelsDevCatalog.endpoint.absoluteString). One HTTPS request; no session or model IDs, prompts or usage data are sent, though standard request headers include app, system and language information.")
        .accessibilityLabel(refreshAccessibilityLabel)
        .accessibilityHint("Downloads current list prices from models.dev for calls without a Copilot billed amount")
    }

    /// What the active rates are, dated by source; never presented as a
    /// historical tariff or a bill.
    private func scopeText(_ pricing: ModelPricingSnapshot) -> String {
        let rates: String
        switch pricing.source {
        case .bundled:
            rates = "standard API list prices bundled with the app (as of \(PriceTable.asOf))"
        case .modelsDev:
            rates = "standard API list prices fetched on \(pricing.asOf) (UTC)"
        }
        return "Used only for calls without a Copilot billed amount: \(rates), applied to all retained usage regardless of when calls were made. Not the tariffs in effect at the time of each call and not a bill. Copilot-billed amounts never change."
    }

    private var refreshTitle: String {
        model.pricingRefreshError == nil ? "Refresh" : "Retry"
    }

    private var refreshAccessibilityLabel: String {
        if model.isRefreshingPricing { return "Refreshing model prices" }
        return model.pricingRefreshError == nil ? "Refresh model prices" : "Retry refreshing model prices"
    }

    private func failureText(_ error: String, pricing: ModelPricingSnapshot) -> String {
        let active = pricing.source == .bundled ? "bundled table" : "previously fetched prices"
        return "\(error) Still using the \(active)."
    }

    /// Unpriced unbilled calls in the displayed period, when the displayed
    /// response was priced with the active snapshot.
    private var unpricedCallsInPeriod: Int64? {
        guard let usage = model.tokenUsage, usage.pricingRevision == model.pricing.revision else { return nil }
        return usage.cost.unpricedCalls
    }

    private func sourceLine(_ pricing: ModelPricingSnapshot) -> String {
        switch pricing.source {
        case .bundled:
            return "Bundled table as of \(PriceTable.asOf)"
        case .modelsDev:
            let fetched = pricing.fetchedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "unknown time"
            return "\(ModelsDevCatalog.sourceName) catalog · fetched \(fetched) · \(pricing.entries.count) models"
        }
    }

    private func detailLines(_ pricing: ModelPricingSnapshot) -> [String] {
        var lines: [String] = []
        switch pricing.source {
        case .bundled:
            lines.append("Bundled table as of \(PriceTable.asOf): approximate public API list prices compiled into the app.")
            lines.append("Last successful fetch: none.")
        case .modelsDev:
            let fetched = pricing.fetchedAt.map { $0.formatted(date: .long, time: .standard) } ?? "unknown"
            lines.append("Last successful fetch: \(fetched).")
            lines.append("Catalog model metadata (last_updated, not a price-change date): "
                         + (pricing.newestMetadataDate.map { "newest \($0)." } ?? "not supplied."))
            if let coverage = pricing.coverage {
                lines.append(coverageLine(coverage))
                if coverage.cacheWriteWithheld > 0 {
                    lines.append("Anthropic cache-write rates depend on a cache lifetime that usage records do not report, so Claude calls with cache writes stay unpriced.")
                }
                if coverage.alternateModesIgnored > 0 {
                    lines.append("Alternate modes (such as fast mode) are not applied; standard rates are used.")
                }
            }
            lines.append("Community data, not official GitHub Copilot or vendor pricing. Only first-party Anthropic, Google, OpenAI and xAI entries are used, matched exactly by model ID; other providers and unmatched models stay unpriced (no bundled rates are mixed in).")
        }
        lines.append("Source: \(ModelsDevCatalog.endpoint.absoluteString), fetched only when you press Refresh (no automatic or startup requests; no usage data sent).")
        lines.append(cacheLine(pricing))
        lines.append(ModelsDevCatalog.attribution + " " + ModelsDevCatalog.licenseURL)
        return lines
    }

    private func coverageLine(_ coverage: ModelsDevCatalog.Coverage) -> String {
        var skipped: [String] = []
        if coverage.contextTiers > 0 { skipped.append("\(coverage.contextTiers) with context-size tiers") }
        if coverage.conditionalRates > 0 { skipped.append("\(coverage.conditionalRates) with conditional rates") }
        if coverage.noCost > 0 { skipped.append("\(coverage.noCost) without a price") }
        if coverage.invalid > 0 { skipped.append("\(coverage.invalid) invalid") }
        if coverage.ambiguous > 0 { skipped.append("\(coverage.ambiguous) with ambiguous IDs") }
        let priced = "\(coverage.usable) model\(coverage.usable == 1 ? "" : "s") priced"
        return skipped.isEmpty ? priced + "." : priced + "; skipped " + skipped.joined(separator: ", ") + "."
    }

    private func cacheLine(_ pricing: ModelPricingSnapshot) -> String {
        if pricing.source == .modelsDev, pricing.revision > 1 || model.pricingCacheState != .loaded {
            // Fetched during this run.
            return model.pricingCacheState == .notPersisted
                ? "Not saved: the price cache location (Application Support) is unavailable, so these prices last only for this run. Usage history is stored separately."
                : "Saved for offline use; reloaded at startup without network access."
        }
        switch model.pricingCacheState {
        case .loaded: return "Loaded from the offline cache at startup (no network access)."
        case .none: return "No saved catalog; Reset history does not affect saved prices."
        case .invalid: return "The saved catalog was invalid and is ignored; the next successful refresh replaces it."
        case .notPersisted: return "Price cache unavailable (Application Support could not be resolved): refreshed prices would apply only for this run. Usage history is stored separately."
        }
    }
}
