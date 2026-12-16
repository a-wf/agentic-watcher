import Foundation

/// Presentation identity only, never an agent's mutable name or ordinal.
/// Collector IDs use the session key and stable tool-call digest, including
/// terminal records whose start was not observed.
///
/// This file stays Foundation-only (app-source harnesses compile it without
/// CAMCore). The eligibility initializer `init?(sessionKey:invocation:)` is in
/// `ReadFailureIdentity+Invocation.swift`; the explicit decoder below keeps
/// the memberwise initializer unsynthesized, so identities are created only
/// by that check or by decoding stored preferences.
struct ReadFailureIdentity: Codable, Hashable {
    let sessionKey: String
    let invocationID: String

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionKey = try container.decode(String.self, forKey: .sessionKey)
        invocationID = try container.decode(String.self, forKey: .invocationID)
    }
}

/// The pet-expression engine choice (Pet page). Foundation-only so the
/// preference harnesses can compile it without CAMCore.
///
/// New installs are `.off`. No choice ever falls back to another engine or
/// to any network service; an unavailable engine simply adds nothing.
enum PetExpressionProvider: String, CaseIterable, Equatable, Sendable {
    case off
    /// Apple's on-device `SystemLanguageModel` (macOS 26+, when available).
    case appleIntelligence = "apple-intelligence"
    /// The pinned Qwen GGUF run by the privately bundled llama.cpp runtime,
    /// after explicit download consent and explicit activation.
    case integratedQwen = "integrated-qwen"
    /// Never stored: derived from the legacy boolean for existing enabled
    /// users and kept only until their first explicit choice.
    case legacyOllama = "legacy-ollama"

    /// Choices the user can pick (legacy is shown only while active).
    var isSelectable: Bool { self != .legacyOllama }

    var label: String {
        switch self {
        case .off: return "Off"
        case .appleIntelligence: return "Apple Intelligence (on this Mac)"
        case .integratedQwen: return "Integrated Qwen model (on this Mac)"
        case .legacyOllama: return "Legacy: local Ollama (previous setting)"
        }
    }
}

/// Decorative pet life only, not Copilot reactions and not local-model
/// request pacing. Foundation-only so preference harnesses do not need
/// CAMCore. It sets the minimum spacing between decorative starts
/// (`decorativeSpacing`, 15/8/6 s: resting life, spontaneous gestures and
/// optional local-model accents/poses; walks keep their longer gaps), an
/// optional `ambientInterval` for a meaningless resting animation (none at
/// Discreet; 45/20 s, stricter than the minimum) and, at Frequent, the
/// desktop pet's companion life. Copilot reactions and ongoing activity are
/// never throttled or delayed by it. Unrelated to the collector's polling
/// fallback.
enum PetReactionFrequency: String, CaseIterable, Equatable, Sendable {
    case discreet
    case moderate
    case frequent

    var level: Double {
        switch self {
        case .discreet: return 0
        case .moderate: return 1
        case .frequent: return 2
        }
    }

    init(level: Double) {
        guard level.isFinite, (0...2).contains(level) else {
            self = .discreet
            return
        }
        switch level.rounded() {
        case 0: self = .discreet
        case 1: self = .moderate
        default: self = .frequent
        }
    }

    /// Minimum start-to-start spacing of decorative starts (never applied to
    /// Copilot activity or reactions).
    var decorativeSpacing: TimeInterval {
        switch self {
        case .discreet: return 15
        case .moderate: return 8
        case .frequent: return 6
        }
    }

    /// Minimum start-to-start gap between ambient Idle cues (each 3–10 s)
    /// while a surface is eligible; nil means no ambient animation.
    var ambientInterval: TimeInterval? {
        switch self {
        case .discreet: return nil
        case .moderate: return 45
        case .frequent: return 20
        }
    }

    /// Frequent only: with "Let the pet wander" on, the desktop pet's
    /// resting life comes every 6–10 s, about half the time as a short walk
    /// and otherwise as the Idle animation (replacing the 20 s interval
    /// there), only while Copilot shows no ongoing activity. The header is
    /// unchanged.
    var wandersOften: Bool { self == .frequent }

    var label: String {
        switch self {
        case .discreet: return "Discreet"
        case .moderate: return "Moderate"
        case .frequent: return "Frequent"
        }
    }

    var accessibilityValue: String {
        let resting: String
        switch self {
        case .discreet: resting = "no resting animation"
        case .moderate: resting = "occasional resting animation"
        case .frequent: resting = "more frequent resting animation"
        }
        return "\(label), at least \(Int(decorativeSpacing)) seconds between decorative animations, \(resting); Copilot activity and reactions are not affected"
    }
}

/// The app's interface language (Settings → General). Foundation-only so
/// preference harnesses do not need CAMCore; the raw values match CAMCore's
/// `UILanguage`. Each choice is named in its own language, so it can be
/// found whatever is currently shown.
enum AppLanguage: String, CaseIterable, Equatable, Sendable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    /// Existing and new installations start in English.
    static let defaultValue: AppLanguage = .english

    /// Endonym (never translated).
    var nativeName: String {
        switch self {
        case .english: return "English"
        case .simplifiedChinese: return "简体中文"
        }
    }
}

/// What the menu-bar status item shows beside its icon (Settings).
/// Foundation-only so preference harnesses do not need CAMCore. Only the raw
/// value is stored; absent, wrongly typed or unknown values load as the
/// original main-session count. "Menu bar icon only" still hides the text
/// visually; the chosen content stays in the help and accessibility label.
enum MenuBarDisplay: String, CaseIterable, Equatable, Sendable {
    /// Main sessions without a shutdown record plus the coverage dot
    /// (the original and default presentation).
    case sessionCount = "session-count"
    /// Today's (local calendar day) usage-record tokens and cost, from the
    /// shared accounting frame (the same Today as the header and Tokens tab).
    case todayUsage = "today-usage"

    static let defaultValue: MenuBarDisplay = .sessionCount

    var label: String {
        switch self {
        case .sessionCount: return "Main session count"
        case .todayUsage: return "Today's tokens & cost"
        }
    }
}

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
    static let sessionMapDimensionKey = "sessionMapDimension.v1"
    static let sessionMapColorKey = "sessionMapColor.v1"
    /// Read failures remain failures in collector history. Only stable
    /// session/invocation identities are stored here, never session payloads.
    static let readFailuresKey = "readFailures.v1"

    static func loadReadFailures(defaults: UserDefaults = .standard) -> Set<ReadFailureIdentity> {
        guard let data = defaults.data(forKey: readFailuresKey),
              let identities = try? JSONDecoder().decode([ReadFailureIdentity].self, from: data) else { return [] }
        return Set(identities.filter { !$0.sessionKey.isEmpty && !$0.invocationID.isEmpty })
    }

    static func saveReadFailures(_ value: Set<ReadFailureIdentity>, defaults: UserDefaults = .standard) {
        let identities = value.sorted {
            if $0.sessionKey != $1.sessionKey { return $0.sessionKey < $1.sessionKey }
            return $0.invocationID < $1.invocationID
        }
        guard let data = try? JSONEncoder().encode(identities) else { return }
        defaults.set(data, forKey: readFailuresKey)
    }

    /// Optional pet acknowledgment of verified sub-agent completions, off
    /// by default. Only this boolean is stored (reactions are memory-only).
    static let petCompletionReactionsKey = "petCompletionReactions.v1"

    /// `true` only for a stored boolean `true`; absent or any other value
    /// (including numeric 1/1.0, which `as? Bool` would bridge to `true`, and
    /// strings) is off. Booleans are told apart from other numbers by their
    /// CoreFoundation type ID (same check as CAMCore `JSONFields`). Loading
    /// never persists anything.
    static func loadPetCompletionReactions(defaults: UserDefaults = .standard) -> Bool {
        guard let number = defaults.object(forKey: petCompletionReactionsKey) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func savePetCompletionReactions(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: petCompletionReactionsKey)
    }

    /// Three known raw strings only. Missing/invalid values preserve the
    /// original 15-second Discreet cadence; loading never writes.
    static let petReactionFrequencyKey = "petReactionFrequency.v1"

    static func loadPetReactionFrequency(defaults: UserDefaults = .standard) -> PetReactionFrequency {
        guard let raw = defaults.object(forKey: petReactionFrequencyKey) as? String,
              let frequency = PetReactionFrequency(rawValue: raw) else { return .discreet }
        return frequency
    }

    static func savePetReactionFrequency(_ value: PetReactionFrequency, defaults: UserDefaults = .standard) {
        defaults.set(value.rawValue, forKey: petReactionFrequencyKey)
    }

    /// Shows the "Copilot" source label on the pets (desktop text badge,
    /// header "C"); on by default. Only a stored boolean `false` hides it.
    static let petShowsCopilotBadgeKey = "petShowsCopilotBadge.v1"

    static func loadPetShowsCopilotBadge(defaults: UserDefaults = .standard) -> Bool {
        guard let number = defaults.object(forKey: petShowsCopilotBadgeKey) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return true }
        return number.boolValue
    }

    static func savePetShowsCopilotBadge(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: petShowsCopilotBadgeKey)
    }

    /// One setting for every visible origin badge on both pet surfaces
    /// (desktop text badge, header letter): Copilot · Live/Log, Pet, Mouse,
    /// You and Model. On by default. Supersedes the Copilot-only
    /// `petShowsCopilotBadge.v1`, which is read (never written or removed)
    /// only while no new choice is stored, so an existing "hide the Copilot
    /// label" choice now hides all badges.
    static let petShowsOriginBadgesKey = "petShowsOriginBadges.v1"

    /// A stored boolean under the new key wins; otherwise a stored boolean
    /// under the legacy Copilot-only key; otherwise `true`. Non-boolean
    /// values (numbers, strings, …) are ignored like absent ones under each
    /// key. Loading never persists anything.
    static func loadPetShowsOriginBadges(defaults: UserDefaults = .standard) -> Bool {
        if let number = defaults.object(forKey: petShowsOriginBadgesKey) as? NSNumber,
           CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        return loadPetShowsCopilotBadge(defaults: defaults)
    }

    /// Saves only the new key (the legacy key is left as it is).
    static func savePetShowsOriginBadges(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: petShowsOriginBadgesKey)
    }

    /// Evidence window for Copilot animations, seconds (60/180/300). Missing
    /// or any other value uses the 3-minute default; loading never writes.
    /// (Raw seconds here: this file stays Foundation-only.)
    static let petEvidenceWindowKey = "petEvidenceWindowSeconds.v1"
    static let petEvidenceWindowChoices = [60, 180, 300]
    static let petEvidenceWindowDefault = 180

    static func loadPetEvidenceWindowSeconds(defaults: UserDefaults = .standard) -> Int {
        guard let number = defaults.object(forKey: petEvidenceWindowKey) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == number.doubleValue.rounded(),
              petEvidenceWindowChoices.contains(number.intValue) else { return petEvidenceWindowDefault }
        return number.intValue
    }

    static func savePetEvidenceWindowSeconds(_ seconds: Int, defaults: UserDefaults = .standard) {
        guard petEvidenceWindowChoices.contains(seconds) else { return }
        defaults.set(seconds, forKey: petEvidenceWindowKey)
    }

    /// Use the optional native observer feed when it is connected; on by
    /// default. Only a stored boolean `false` turns it off. This never
    /// installs, enables or approves anything in the Copilot CLI.
    static let petUsesNativeObserverKey = "petUsesNativeObserver.v1"

    static func loadPetUsesNativeObserver(defaults: UserDefaults = .standard) -> Bool {
        guard let number = defaults.object(forKey: petUsesNativeObserverKey) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return true }
        return number.boolValue
    }

    static func savePetUsesNativeObserver(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: petUsesNativeObserverKey)
    }

    /// Legacy optional local-model pet accents (Ollama), off by default.
    /// Only this boolean is stored (the recent-event timeline is memory
    /// only). Superseded by `petExpressionProviderKey`: it is read only to
    /// keep an existing enabled user on the visibly labelled legacy Ollama
    /// behaviour until their first explicit provider choice, and is never
    /// migrated silently to a new provider.
    static let petExpressionsKey = "petExpressions.v1"

    /// Same strict rule as `loadPetCompletionReactions`.
    static func loadPetExpressions(defaults: UserDefaults = .standard) -> Bool {
        guard let number = defaults.object(forKey: petExpressionsKey) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func savePetExpressions(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: petExpressionsKey)
    }

    /// The explicit pet-expression engine choice (raw string).
    static let petExpressionProviderKey = "petExpressionProvider.v1"

    /// Stored explicit choice if present: an unknown or wrongly typed value
    /// loads as `.off` (fails closed, never falls back to another engine).
    /// Without an explicit choice, a stored legacy `true` loads as
    /// `.legacyOllama`; everything else (including new installs) is `.off`.
    /// Loading never persists anything.
    static func loadPetExpressionProvider(defaults: UserDefaults = .standard) -> PetExpressionProvider {
        if defaults.object(forKey: petExpressionProviderKey) != nil {
            guard let raw = defaults.object(forKey: petExpressionProviderKey) as? String,
                  let provider = PetExpressionProvider(rawValue: raw), provider.isSelectable else { return .off }
            return provider
        }
        return loadPetExpressions(defaults: defaults) ? .legacyOllama : .off
    }

    /// Records an explicit choice (never `.legacyOllama`). The legacy
    /// boolean is set to `false` so an older build does not resume Ollama
    /// after the user chose something else.
    static func savePetExpressionProvider(_ provider: PetExpressionProvider, defaults: UserDefaults = .standard) {
        guard provider.isSelectable else { return }
        defaults.set(provider.rawValue, forKey: petExpressionProviderKey)
        defaults.set(false, forKey: petExpressionsKey)
    }

    /// The user's explicit activation of the integrated Qwen engine
    /// (consent to lazy loading on this Mac). Strict boolean, off by default.
    static let petQwenActivationKey = "petQwenActivation.v1"

    static func loadPetQwenActivation(defaults: UserDefaults = .standard) -> Bool {
        guard let number = defaults.object(forKey: petQwenActivationKey) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func savePetQwenActivation(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: petQwenActivationKey)
    }

    static func loadIconOnly(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: iconOnlyKey)
    }

    static func saveIconOnly(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: iconOnlyKey)
    }

    /// Menu-bar text choice (`MenuBarDisplay` raw string only; no usage
    /// data, identifiers or content). Independent of `menuBarIconOnly.v1`.
    static let menuBarDisplayKey = "menuBarDisplay.v1"

    /// Stored choice; absent, non-string or unknown values load as the main
    /// session count. Loading never persists anything.
    static func loadMenuBarDisplay(defaults: UserDefaults = .standard) -> MenuBarDisplay {
        loadChoice(menuBarDisplayKey, fallback: MenuBarDisplay.defaultValue, defaults: defaults)
    }

    static func saveMenuBarDisplay(_ value: MenuBarDisplay, defaults: UserDefaults = .standard) {
        saveChoice(value, key: menuBarDisplayKey, defaults: defaults)
    }

    /// Interface language (`AppLanguage` raw string only). Absent, non-string
    /// or unknown values load as English; loading never persists anything,
    /// so existing installations stay in English until the user picks.
    static let appLanguageKey = "appLanguage.v1"

    static func loadAppLanguage(defaults: UserDefaults = .standard) -> AppLanguage {
        loadChoice(appLanguageKey, fallback: AppLanguage.defaultValue, defaults: defaults)
    }

    static func saveAppLanguage(_ value: AppLanguage, defaults: UserDefaults = .standard) {
        saveChoice(value, key: appLanguageKey, defaults: defaults)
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
