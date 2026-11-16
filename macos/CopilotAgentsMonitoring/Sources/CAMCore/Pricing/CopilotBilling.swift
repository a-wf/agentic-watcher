import Foundation

/// GitHub Copilot's own billing unit, as recorded per model call in
/// `session.usage_record` events (`data.usage.copilotUsage.totalNanoAiu`).
///
/// - 1 AIU = 1 GitHub AI credit = $0.01 USD.
/// - `totalNanoAiu` is Copilot's billed amount for one call in nano-AIU
///   (10⁻⁹ AIU), so credits = nanoAiu / 10⁹ and USD = nanoAiu / 10¹¹.
///   It already reflects Copilot's per-token prices (input, cache read,
///   cache write, output; per-model and tiered/discounted rates — see the
///   informational `copilotUsage.tokenDetails[]`), so it is authoritative
///   and used as is; `tokenDetails` is not re-priced.
/// - Calls without a usable billed amount (older logs, BYOK calls, missing
///   or non-final values) fall back to the bundled `PriceTable` estimate.
public enum CopilotBilling {
    public static let nanoAiuPerCredit: Double = 1_000_000_000
    public static let usdPerCredit: Double = 0.01

    public static func credits(nanoAiu: Int64) -> Double {
        Double(max(0, nanoAiu)) / nanoAiuPerCredit
    }

    public static func usd(nanoAiu: Int64) -> Double {
        credits(nanoAiu: nanoAiu) * usdPerCredit
    }

    public static let note = "Cost = GitHub Copilot's billed amount per call (totalNanoAiu in session.usage_record; 1 AI credit = $0.01)."
}
