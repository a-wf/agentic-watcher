import CAMCore
import SwiftUI

/// Fallback model-price source and its manual refresh (Tokens tab, also
/// reachable with no records or after an accounting read failure).
///
/// Shows which rates price calls without a Copilot billed amount (bundled
/// table or a downloaded models.dev catalog), when they were fetched, the
/// catalog's model-metadata date separately, cache state, filtering coverage
/// and unpriced calls in the shown period. The Refresh button is the only
/// pricing network trigger; opening the tab or starting the app never
/// fetches.
struct ModelPricingCard: View {
    @ObservedObject var model: AppModel
    let usage: TokenUsageSnapshot?

    var body: some View {
        let pricing = model.pricing
        Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    SectionTitle(text: L("Fallback model prices"))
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
                    Text(verbatim: unpriced == 1
                         ? L("{0} without a Copilot billed amount in this period has no usable list price and is not estimated.", TokenFormat.calls(unpriced))
                         : L("{0} without a Copilot billed amount in this period have no usable list price and are not estimated.", TokenFormat.calls(unpriced)))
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
                    Text(L("Source details"))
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
                    Text(L("Refreshing…"))
                }
            } else {
                Label(refreshTitle, systemImage: "arrow.clockwise")
            }
        }
        .font(.system(size: 10.5, weight: .medium, design: .rounded))
        .buttonStyle(.borderless)
        .disabled(model.isRefreshingPricing)
        .fixedSize()
        .help(L("Download standard API list prices from {0}. One HTTPS request; no session or model IDs, prompts or usage data are sent, though standard request headers include app, system and language information.", ModelsDevCatalog.endpoint.absoluteString))
        .accessibilityLabel(refreshAccessibilityLabel)
        .accessibilityHint(L("Downloads current list prices from models.dev for calls without a Copilot billed amount"))
    }

    /// What the active rates are, dated by source; never presented as a
    /// historical tariff or a bill.
    private func scopeText(_ pricing: ModelPricingSnapshot) -> String {
        let rates: String
        switch pricing.source {
        case .bundled:
            rates = L("standard API list prices bundled with the app (as of {0})", PriceTable.asOf)
        case .modelsDev:
            rates = L("standard API list prices fetched on {0} (UTC)", pricing.asOf)
        }
        return L("Used only for calls without a Copilot billed amount: {0}, applied to all retained usage regardless of when calls were made. Not the tariffs in effect at the time of each call and not a bill. Copilot-billed amounts never change.", rates)
    }

    private var refreshTitle: String {
        model.pricingRefreshError == nil ? L("Refresh") : L("Retry")
    }

    private var refreshAccessibilityLabel: String {
        if model.isRefreshingPricing { return L("Refreshing model prices") }
        return model.pricingRefreshError == nil ? L("Refresh model prices") : L("Retry refreshing model prices")
    }

    private func failureText(_ error: String, pricing: ModelPricingSnapshot) -> String {
        let active = pricing.source == .bundled ? L("bundled table") : L("previously fetched prices")
        return L("{0} Still using the {1}.", LD(error), active)
    }

    /// Unpriced unbilled calls in the displayed period, when the displayed
    /// response was priced with the active snapshot.
    private var unpricedCallsInPeriod: Int64? {
        guard let usage, usage.pricingRevision == model.pricing.revision else { return nil }
        return usage.cost.unpricedCalls
    }

    private func sourceLine(_ pricing: ModelPricingSnapshot) -> String {
        switch pricing.source {
        case .bundled:
            return L("Bundled table as of {0}", PriceTable.asOf)
        case .modelsDev:
            let fetched = pricing.fetchedAt.map { Format.dateTime($0) } ?? L("unknown time")
            return L("{0} catalog · fetched {1} · {2} models", ModelsDevCatalog.sourceName, fetched, pricing.entries.count)
        }
    }

    private func detailLines(_ pricing: ModelPricingSnapshot) -> [String] {
        var lines: [String] = []
        switch pricing.source {
        case .bundled:
            lines.append(L("Bundled table as of {0}: approximate public API list prices compiled into the app.", PriceTable.asOf))
            lines.append(L("Last successful fetch: none."))
        case .modelsDev:
            let fetched = pricing.fetchedAt.map {
                Localization.isEnglish
                    ? $0.formatted(date: .long, time: .standard)
                    : $0.formatted(Date.FormatStyle(date: .long, time: .standard).locale(Localization.formatLocale))
            } ?? L("unknown")
            lines.append(L("Last successful fetch: {0}.", fetched))
            lines.append(L("Catalog model metadata (last_updated, not a price-change date): ")
                         + (pricing.newestMetadataDate.map { L("newest {0}.", $0) } ?? L("not supplied.")))
            if let coverage = pricing.coverage {
                lines.append(coverageLine(coverage))
                if coverage.cacheWriteWithheld > 0 {
                    lines.append(L("Anthropic cache-write rates depend on a cache lifetime that usage records do not report, so Claude calls with cache writes stay unpriced."))
                }
                if coverage.alternateModesIgnored > 0 {
                    lines.append(L("Alternate modes (such as fast mode) are not applied; standard rates are used."))
                }
            }
            lines.append(L("Community data, not official GitHub Copilot or vendor pricing. Only first-party Anthropic, Google, OpenAI and xAI entries are used, matched exactly by model ID; other providers and unmatched models stay unpriced (no bundled rates are mixed in)."))
        }
        lines.append(L("Source: {0}, fetched only when you press Refresh (no automatic or startup requests; no usage data sent).", ModelsDevCatalog.endpoint.absoluteString))
        lines.append(cacheLine(pricing))
        lines.append(ModelsDevCatalog.attribution + " " + ModelsDevCatalog.licenseURL)
        return lines
    }

    private func coverageLine(_ coverage: ModelsDevCatalog.Coverage) -> String {
        var skipped: [String] = []
        if coverage.contextTiers > 0 { skipped.append(L("{0} with context-size tiers", coverage.contextTiers)) }
        if coverage.conditionalRates > 0 { skipped.append(L("{0} with conditional rates", coverage.conditionalRates)) }
        if coverage.noCost > 0 { skipped.append(L("{0} without a price", coverage.noCost)) }
        if coverage.invalid > 0 { skipped.append(L("{0} invalid", coverage.invalid)) }
        if coverage.ambiguous > 0 { skipped.append(L("{0} with ambiguous IDs", coverage.ambiguous)) }
        let priced = Localization.isEnglish
            ? "\(coverage.usable) model\(coverage.usable == 1 ? "" : "s") priced"
            : L("{0} models priced", coverage.usable)
        return skipped.isEmpty ? priced + L(".") : priced + L("; skipped ") + skipped.joined(separator: L(", ")) + L(".")
    }

    private func cacheLine(_ pricing: ModelPricingSnapshot) -> String {
        if pricing.source == .modelsDev, pricing.revision > 1 || model.pricingCacheState != .loaded {
            // Fetched during this run.
            return model.pricingCacheState == .notPersisted
                ? L("Not saved: the price cache location (Application Support) is unavailable, so these prices last only for this run. Usage history is stored separately.")
                : L("Saved for offline use; reloaded at startup without network access.")
        }
        switch model.pricingCacheState {
        case .loaded: return L("Loaded from the offline cache at startup (no network access).")
        case .none: return L("No saved catalog; Reset history does not affect saved prices.")
        case .invalid: return L("The saved catalog was invalid and is ignored; the next successful refresh replaces it.")
        case .notPersisted: return L("Price cache unavailable (Application Support could not be resolved): refreshed prices would apply only for this run. Usage history is stored separately.")
        }
    }
}
