import Foundation
import XCTest
@testable import CopilotAgentsMonitoring

// No AppModel, AppKit host, standard defaults, logs or rendered views.
final class PetReactionPreferencesC1Tests: XCTestCase {
    func testPetFeedbackPreferencesDefaultOnAndThreeMinutesWithoutWriting() {
        let defaults = PetReactionC1Defaults()
        let badge = PresentationPreferences.petShowsCopilotBadgeKey
        let observer = PresentationPreferences.petUsesNativeObserverKey
        let window = PresentationPreferences.petEvidenceWindowKey
        XCTAssertTrue(PresentationPreferences.loadPetShowsCopilotBadge(defaults: defaults))
        XCTAssertTrue(PresentationPreferences.loadPetUsesNativeObserver(defaults: defaults))
        XCTAssertEqual(PresentationPreferences.loadPetEvidenceWindowSeconds(defaults: defaults), 180)
        XCTAssertTrue(defaults.values.isEmpty)
        for invalid in [0, "false", [false], NSNull()] as [Any] {
            defaults.values[badge] = invalid
            defaults.values[observer] = invalid
            XCTAssertTrue(PresentationPreferences.loadPetShowsCopilotBadge(defaults: defaults))
            XCTAssertTrue(PresentationPreferences.loadPetUsesNativeObserver(defaults: defaults))
        }
        for invalid in [true, "60", 60.5, 120, NSNull()] as [Any] {
            defaults.values[window] = invalid
            XCTAssertEqual(PresentationPreferences.loadPetEvidenceWindowSeconds(defaults: defaults), 180)
        }
        XCTAssertTrue(defaults.writes.isEmpty)

        PresentationPreferences.savePetShowsCopilotBadge(false, defaults: defaults)
        XCTAssertFalse(PresentationPreferences.loadPetShowsCopilotBadge(defaults: defaults))
        XCTAssertTrue(PresentationPreferences.loadPetUsesNativeObserver(defaults: defaults), "Separate opt-outs")
        PresentationPreferences.savePetUsesNativeObserver(false, defaults: defaults)
        XCTAssertFalse(PresentationPreferences.loadPetUsesNativeObserver(defaults: defaults))
        for valid in [60, 180, 300] {
            PresentationPreferences.savePetEvidenceWindowSeconds(valid, defaults: defaults)
            XCTAssertEqual(PresentationPreferences.loadPetEvidenceWindowSeconds(defaults: defaults), valid)
        }
        PresentationPreferences.savePetEvidenceWindowSeconds(120, defaults: defaults)
        XCTAssertEqual(PresentationPreferences.loadPetEvidenceWindowSeconds(defaults: defaults), 300)
        XCTAssertEqual(defaults.writes.map(\.key), [badge, observer, window, window, window])
    }

    func testShortestReactionDefaultsToFiveWithoutWritingMissingOrInvalidValues() {
        let key = PetReactionPreference.minimumDurationKey
        let defaults = PetReactionC1Defaults()
        XCTAssertEqual(PetReactionPreference.load(defaults: defaults), 5)
        XCTAssertTrue(defaults.values.isEmpty)
        let invalid: [Any] = [true, false, "12", [12], NSNull(), 2.99, 30.01, Double.nan, Double.infinity, -Double.infinity]
        for value in invalid {
            defaults.values[key] = value
            XCTAssertEqual(PetReactionPreference.load(defaults: defaults), 5, "\(value)")
        }
        XCTAssertTrue(defaults.writes.isEmpty, "Loading must not repair or persist a preference")
    }

    func testShortestReactionPersistsWithinThreeToThirtySecondsInAnIsolatedSuite() throws {
        let suite = "PetReactionDurationC1-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("frequent", forKey: PresentationPreferences.petReactionFrequencyKey)
        let cases: [(input: TimeInterval, expected: TimeInterval)] = [(3, 3), (30, 30), (12, 12), (2, 3), (31, 30)]
        for (input, expected) in cases {
            PetReactionPreference.save(input, defaults: defaults)
            let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
            XCTAssertEqual(PetReactionPreference.load(defaults: reopened), expected, "\(input)")
            let stored = try XCTUnwrap(reopened.persistentDomain(forName: suite))
            XCTAssertEqual(stored["petMinimumReactionSeconds.v1"] as? Double, expected)
            XCTAssertEqual(stored[PresentationPreferences.petReactionFrequencyKey] as? String, "frequent")
        }
    }

    func testReactionPreferenceIsOffForMissingOrNonBooleanValuesWithoutWrites() {
        let key = PresentationPreferences.petCompletionReactionsKey
        XCTAssertEqual(key, "petCompletionReactions.v1")
        let missing = PetReactionC1Defaults()
        XCTAssertFalse(PresentationPreferences.loadPetCompletionReactions(defaults: missing))
        XCTAssertTrue(missing.values.isEmpty)
        XCTAssertTrue(missing.writes.isEmpty)
        let invalid: [Any] = [1, 1.0, 0, "true", "false", "1", NSNull(), ["enabled": true], [true]]
        for value in invalid {
            let defaults = PetReactionC1Defaults(values: [key: value])
            XCTAssertFalse(PresentationPreferences.loadPetCompletionReactions(defaults: defaults), "\(value)")
            XCTAssertTrue(defaults.writes.isEmpty, "Loading must not repair or persist a preference")
        }
        for value in [false, true] {
            let defaults = PetReactionC1Defaults(values: [key: value])
            XCTAssertEqual(PresentationPreferences.loadPetCompletionReactions(defaults: defaults), value)
            XCTAssertTrue(defaults.writes.isEmpty)
        }
    }

    func testReactionPreferenceRoundTripsOnlyOneVersionedBooleanAndLeavesMotionUntouched() {
        let initial: [String: Any] = ["unrelated.synthetic.motion.setting": "preserve"]
        let defaults = PetReactionC1Defaults(values: initial)
        let key = PresentationPreferences.petCompletionReactionsKey
        PresentationPreferences.savePetCompletionReactions(true, defaults: defaults)
        XCTAssertTrue(PresentationPreferences.loadPetCompletionReactions(defaults: defaults))
        PresentationPreferences.savePetCompletionReactions(false, defaults: defaults)
        XCTAssertFalse(PresentationPreferences.loadPetCompletionReactions(defaults: defaults))
        XCTAssertEqual(defaults.writes.map(\.key), [key, key])
        XCTAssertEqual(defaults.writes.compactMap { $0.value as? Bool }, [true, false])
        XCTAssertEqual(Set(defaults.values.keys), Set(initial.keys).union([key]))
        XCTAssertEqual(defaults.values["unrelated.synthetic.motion.setting"] as? String, "preserve")
    }

    func testFrequencyDefaultsToDiscreetAndRejectsMalformedPersistedValuesWithoutRepair() {
        let key = PresentationPreferences.petReactionFrequencyKey
        let defaults = PetReactionC1Defaults()
        XCTAssertEqual(PresentationPreferences.loadPetReactionFrequency(defaults: defaults), .discreet)
        XCTAssertEqual(PresentationPreferences.loadPetReactionFrequency(defaults: defaults).decorativeSpacing, 15)
        XCTAssertNil(PresentationPreferences.loadPetReactionFrequency(defaults: defaults).ambientInterval)
        XCTAssertFalse(PresentationPreferences.loadPetReactionFrequency(defaults: defaults).wandersOften)
        let invalid: [Any] = [
            true, false, 0, 1, 2.0, "Moderate", "frequent ", "unknown", "",
            NSNull(), ["level": 2], ["frequent"]
        ]
        for value in invalid {
            defaults.values[key] = value
            XCTAssertEqual(PresentationPreferences.loadPetReactionFrequency(defaults: defaults), .discreet,
                           "\(value)")
            XCTAssertFalse(PresentationPreferences.loadPetReactionFrequency(defaults: defaults).wandersOften)
        }
        XCTAssertTrue(defaults.writes.isEmpty, "Reading invalid data must not repair or migrate it")
    }

    func testSliderChoicesRoundTripSafelyWithoutChangingReactionOptInOrExpressionEngine() {
        let key = PresentationPreferences.petReactionFrequencyKey
        let initial: [String: Any] = [
            PresentationPreferences.petCompletionReactionsKey: true,
            PresentationPreferences.petExpressionsKey: false,
            "floatingPetRoams.v1": true,
            "unrelated": "preserve"
        ]
        let defaults = PetReactionC1Defaults(values: initial)
        for (level, expected, gap) in [
            (0.0, PetReactionFrequency.discreet, 15.0), (0.49, .discreet, 15), (0.5, .moderate, 8),
            (1.0, .moderate, 8), (1.49, .moderate, 8), (1.5, .frequent, 6), (2.0, .frequent, 6)
        ] {
            let choice = PetReactionFrequency(level: level)
            XCTAssertEqual(choice, expected)
            PresentationPreferences.savePetReactionFrequency(choice, defaults: defaults)
            XCTAssertEqual(PresentationPreferences.loadPetReactionFrequency(defaults: defaults), expected)
            XCTAssertEqual(PresentationPreferences.loadPetReactionFrequency(defaults: defaults).decorativeSpacing, gap)
            XCTAssertEqual(choice.wandersOften, expected == .frequent)
            XCTAssertEqual(choice.ambientInterval, expected == .discreet ? nil : expected == .moderate ? 45 : 20,
                           "Header/legacy ambient cadence is unchanged")
            XCTAssertEqual(defaults.writes.last?.value as? String, expected.rawValue)
            XCTAssertEqual(PetReactionFrequency(level: choice.level), choice)
        }
        for invalid in [-0.001, 2.001, Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(PetReactionFrequency(level: invalid), .discreet, "\(invalid)")
        }
        XCTAssertEqual(Set(defaults.writes.map(\.key)), [key])
        for (key, value) in initial {
            XCTAssertEqual(defaults.values[key] as? AnyHashable, value as? AnyHashable)
        }
    }
}

private final class PetReactionC1Defaults: UserDefaults {
    var values: [String: Any]
    var writes: [(key: String, value: Any?)] = []

    init(values: [String: Any] = [:]) {
        self.values = values
        super.init(suiteName: "PetReactionC1-unused-\(UUID().uuidString)")!
    }

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }

    override func set(_ value: Any?, forKey defaultName: String) {
        values[defaultName] = value
        writes.append((defaultName, value))
    }
}
