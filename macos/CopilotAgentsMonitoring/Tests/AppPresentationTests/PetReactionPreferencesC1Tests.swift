import Foundation
import XCTest
@testable import CopilotAgentsMonitoring

// No AppModel, AppKit host, standard defaults, logs or rendered views.
final class PetReactionPreferencesC1Tests: XCTestCase {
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
