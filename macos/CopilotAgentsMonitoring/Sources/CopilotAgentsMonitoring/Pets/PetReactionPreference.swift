import CAMCore
import Foundation

/// Shared header and desktop reaction duration. Loading never writes or
/// repairs the optional stored value.
enum PetReactionPreference {
    static let minimumDurationKey = "petMinimumReactionSeconds.v1"

    static func load(defaults: UserDefaults = .standard) -> TimeInterval {
        guard let number = defaults.object(forKey: minimumDurationKey) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return PetReactionDuration.standard }
        let seconds = number.doubleValue
        guard PetReactionDuration.range.contains(seconds) else { return PetReactionDuration.standard }
        return seconds
    }

    static func save(_ seconds: TimeInterval, defaults: UserDefaults = .standard) {
        defaults.set(PetReactionDuration.clamped(seconds), forKey: minimumDurationKey)
    }
}
