import CAMCore
import SwiftUI

/// Original dark palette. Color is never the only carrier of meaning: every
/// state also has a symbol and text.
enum Theme {
    static let background = Color(red: 0.055, green: 0.060, blue: 0.075)
    static let surface = Color.white.opacity(0.045)
    static let surfaceRaised = Color.white.opacity(0.07)
    static let stroke = Color.white.opacity(0.08)
    static let textPrimary = Color.white.opacity(0.93)
    static let textSecondary = Color.white.opacity(0.74)
    static let textTertiary = Color.white.opacity(0.64)

    /// Measured (OTel) usage.
    static let measured = Color(red: 0.38, green: 0.86, blue: 0.78)
    /// Event-log usage and self-reports.
    static let reported = Color(red: 0.98, green: 0.74, blue: 0.38)
    static let warning = Color(red: 0.99, green: 0.62, blue: 0.36)
    static let failure = Color(red: 0.98, green: 0.45, blue: 0.47)
    static let success = Color(red: 0.55, green: 0.84, blue: 0.48)
    static let open = Color(red: 0.55, green: 0.70, blue: 1.0)
    static let tree = Color.white.opacity(0.16)

    static let corner: CGFloat = 12

    static func color(for basis: UsageBasis) -> Color {
        basis.isMeasured ? measured : reported
    }

    static func color(for state: InvocationState) -> Color {
        switch state {
        case .open: return open
        case .completed: return success
        case .failed: return failure
        case .conflicting: return warning
        case .unmatchedCompleted, .unmatchedFailed: return textSecondary
        }
    }

    /// Follow-up-active (resumed) sub-agent; shown with `open` tint.
    static let followUpSymbol = "arrow.triangle.2.circlepath"

    static func symbol(for state: InvocationState) -> String {
        switch state {
        case .open: return "circle.dashed"
        case .completed: return "checkmark.circle"
        case .failed: return "xmark.octagon"
        case .conflicting: return "exclamationmark.triangle"
        case .unmatchedCompleted, .unmatchedFailed: return "questionmark.circle"
        }
    }

    static func color(for status: MainSessionStatus) -> Color {
        switch status {
        case .notObserved: return textTertiary
        // Neutral like the shutdown states; the sub-agent "open" tint is not
        // reused so the chip does not suggest a live session.
        case .openShutdownNotObserved, .shutdownObserved, .shutdownObservedWithLaterEvents,
             .reopenedNoShutdownSinceOpening:
            return textSecondary
        }
    }

    static func symbol(for status: MainSessionStatus) -> String {
        switch status {
        case .notObserved: return "questionmark.circle"
        case .openShutdownNotObserved: return "minus.circle"
        case .shutdownObserved: return "power.circle"
        case .shutdownObservedWithLaterEvents: return "arrow.clockwise.circle"
        case .reopenedNoShutdownSinceOpening: return "arrow.uturn.backward.circle"
        }
    }

    static func symbol(for level: CoverageLevel) -> String {
        switch level {
        case .complete: return "checkmark.seal"
        case .partial: return "circle.lefthalf.filled"
        case .unavailable: return "slash.circle"
        }
    }

    static func color(for level: CoverageLevel) -> Color {
        switch level {
        case .complete: return success
        case .partial: return warning
        case .unavailable: return textTertiary
        }
    }
}

struct Card<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).stroke(Theme.stroke, lineWidth: 1))
    }
}

struct Chip: View {
    let text: String
    var symbol: String?
    var tint: Color = Theme.textSecondary

    var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).imageScale(.small) }
            Text(verbatim: text).lineLimit(1).truncationMode(.middle)
        }
        .font(.system(size: 10, weight: .medium, design: .rounded))
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.12)))
        .overlay(Capsule().stroke(tint.opacity(0.25), lineWidth: 0.5))
    }
}

struct SectionTitle: View {
    let text: String
    var trailing: String?

    var body: some View {
        withAccessory { EmptyView() }
    }

    func withAccessory<Accessory: View>(@ViewBuilder _ accessory: () -> Accessory) -> some View {
        HStack {
            Text(text.uppercased())
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(Theme.textTertiary)
                .accessibilityAddTraits(.isHeader)
            accessory()
            Spacer()
            if let trailing {
                Text(verbatim: trailing)
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }
}

/// Live interface-language switching for SwiftUI. Views that show
/// translated copy but do not otherwise observe `AppModel` hold
/// `@ObservedObject private var interfaceLanguage = InterfaceLanguage.shared`,
/// so a language change re-renders them in place: no view identity, scroll
/// position, expansion, pet animation or monitoring state is reset.
/// `AppModel.appLanguage` is the persisted source of truth and calls `apply`.
final class InterfaceLanguage: ObservableObject {
    static let shared = InterfaceLanguage()

    @Published private(set) var language: UILanguage = Localization.language

    /// Main thread only. Sets the lookup language first, then publishes.
    func apply(_ language: UILanguage) {
        Localization.language = language
        if self.language != language { self.language = language }
    }
}
