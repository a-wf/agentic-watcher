import Foundation

/// Presentation only; independent of numeric collector settings and history.
/// Injectable defaults keep synthetic preference checks out of the user's suite.
enum PresentationPreferences {
    private static let iconOnlyKey = "menuBarIconOnly.v1"
    /// Tokens-tab presentation choices; separate versioned keys, raw-value
    /// strings only (no history, identifiers or content).
    static let panelTabKey = "panelTab.v1"
    static let tokensViewKey = "tokensView.v1"
    static let tokensPeriodKey = "tokensPeriod.v1"
    /// Header token summary period: `month` or `day` only (CAMCore
    /// `HeaderTokenPeriod`); absent, `total` or any other value loads as
    /// `month` through `loadChoice`.
    static let headerTokenPeriodKey = "headerTokenPeriod.v1"
    /// Completed sub-agent order (CAMCore `CompletedSubagentSort`), one
    /// global choice; absent or unknown loads as newest first.
    static let completedSubagentSortKey = "completedSubagentSort.v1"
    /// Optional global RTK diagnostics card (Tokens › Home), off by default.
    /// Only this boolean is stored: no executable path, approval or RTK data
    /// (the latest RTK snapshot lives in memory only).
    static let rtkDiagnosticsEnabledKey = "rtkDiagnosticsEnabled.v1"

    /// `true` only for a stored boolean `true`; absent or any other value
    /// (including numeric 1/1.0, which `as? Bool` would bridge to `true`, and
    /// strings) is off. Booleans are told apart from other numbers by their
    /// CoreFoundation type ID (same check as CAMCore `JSONFields`). Loading
    /// never persists anything.
    static func loadRTKDiagnosticsEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard let number = defaults.object(forKey: rtkDiagnosticsEnabledKey) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func saveRTKDiagnosticsEnabled(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: rtkDiagnosticsEnabledKey)
    }

    /// Optional "copilot-s — RTK per launch" card and its session badges
    /// (Tokens › Home), off by default and independent of the global RTK
    /// card. Only this boolean is stored: no publication content, run or
    /// session IDs (accepted publications live in memory only).
    static let copilotSRTKExportEnabledKey = "copilotSRTKExportEnabled.v1"

    /// Same strict rule as `loadRTKDiagnosticsEnabled`: only a stored
    /// boolean `true` enables it. Loading never persists anything.
    static func loadCopilotSRTKExportEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard let number = defaults.object(forKey: copilotSRTKExportEnabledKey) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func saveCopilotSRTKExportEnabled(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: copilotSRTKExportEnabledKey)
    }

    static func loadIconOnly(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: iconOnlyKey)
    }

    static func saveIconOnly(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: iconOnlyKey)
    }

    /// Stored choice, or `fallback` when absent, not a string, or not a
    /// known case. Loading never persists anything.
    static func loadChoice<Choice: RawRepresentable & CaseIterable>(
        _ key: String, fallback: Choice, defaults: UserDefaults = .standard
    ) -> Choice where Choice.RawValue == String {
        guard let raw = defaults.string(forKey: key), let value = Choice(rawValue: raw) else { return fallback }
        return value
    }

    static func saveChoice<Choice: RawRepresentable>(
        _ value: Choice, key: String, defaults: UserDefaults = .standard
    ) where Choice.RawValue == String {
        defaults.set(value.rawValue, forKey: key)
    }
}
