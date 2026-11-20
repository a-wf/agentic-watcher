import Foundation

/// Compiled with the actual application preference source and MonitorSettings.
/// Does not import the executable, instantiate AppModel, launch UI, or use
/// UserDefaults.standard. Each persistent domain is test-owned and removed.
@main
enum PresentationPreferencesChecks {
    static func main() throws {
        let suite = "CAMPreferenceTests.\(UUID().uuidString)"
        let otherSuite = "CAMPreferenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let otherDefaults = UserDefaults(suiteName: otherSuite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            otherDefaults.removePersistentDomain(forName: otherSuite)
        }

        assert(!PresentationPreferences.loadIconOnly(defaults: defaults),
               "An absent preference defaults to count-visible")
        assert(defaults.persistentDomain(forName: suite) == nil,
               "Loading the default must not persist a preference")
        print("PASS preference default")

        defaults.set(true, forKey: "menuBarIconOnly.v1")
        assert(PresentationPreferences.loadIconOnly(defaults: defaults),
               "An existing persisted true value must load")
        PresentationPreferences.saveIconOnly(false, defaults: defaults)
        assert(!PresentationPreferences.loadIconOnly(defaults: UserDefaults(suiteName: suite)!))
        assert(defaults.persistentDomain(forName: suite)?["menuBarIconOnly.v1"] as? Bool == false)
        PresentationPreferences.saveIconOnly(true, defaults: defaults)
        assert(PresentationPreferences.loadIconOnly(defaults: UserDefaults(suiteName: suite)!))
        assert(defaults.persistentDomain(forName: suite)?["menuBarIconOnly.v1"] as? Bool == true)
        print("PASS preference load/save true and false across instances")

        assert(!PresentationPreferences.loadIconOnly(defaults: otherDefaults),
               "A separate isolated suite must remain unchanged")
        assert(otherDefaults.persistentDomain(forName: otherSuite) == nil)
        print("PASS isolated suites")

        let numericKey = "monitorSettings.v1"
        let settings = MonitorSettings(pollIntervalSeconds: 42, retentionDays: 250)
        let numericJSON = try JSONEncoder().encode(settings)
        defaults.set(numericJSON, forKey: numericKey)
        PresentationPreferences.saveIconOnly(false, defaults: defaults)
        PresentationPreferences.saveIconOnly(true, defaults: defaults)
        assert(defaults.data(forKey: numericKey) == numericJSON,
               "Presentation writes must leave numeric settings byte-identical")
        let restored = try JSONDecoder().decode(MonitorSettings.self, from: defaults.data(forKey: numericKey)!)
        assert(restored == settings)
        let object = try JSONSerialization.jsonObject(with: numericJSON) as! [String: Any]
        assert(Set(object.keys) == Set([
            "maxRecordBytes", "maxBytesPerPass", "backfillWindowDays",
            "pollIntervalSeconds", "retentionDays"
        ]), "Presentation preference must not enter the numeric settings schema")
        defaults.set(Data("invalid numeric settings".utf8), forKey: numericKey)
        assert(PresentationPreferences.loadIconOnly(defaults: defaults))
        defaults.removeObject(forKey: numericKey)
        assert(PresentationPreferences.loadIconOnly(defaults: defaults),
               "Missing/corrupt numeric JSON must not clear the presentation preference")
        defaults.set(numericJSON, forKey: numericKey)
        defaults.removeObject(forKey: "menuBarIconOnly.v1")
        assert(!PresentationPreferences.loadIconOnly(defaults: defaults))
        assert(defaults.data(forKey: numericKey) == numericJSON)
        print("PASS numeric settings JSON independence")

        let fallback = try JSONDecoder().decode(MonitorSettings.self, from: Data("{}".utf8))
        assert(fallback.pollIntervalSeconds == 10, "Absent polling JSON retains the default ten-second fallback")
        for poll in [6, 42] {
            let selected = MonitorSettings(pollIntervalSeconds: poll, retentionDays: 250)
            let encoded = try JSONEncoder().encode(selected)
            defaults.set(encoded, forKey: numericKey)
            PresentationPreferences.savePetReactionFrequency(.frequent, defaults: defaults)
            let reopened = UserDefaults(suiteName: suite)!
            let loaded = try JSONDecoder().decode(MonitorSettings.self, from: reopened.data(forKey: numericKey)!)
            assert(loaded == selected)
            assert(loaded.pollIntervalSeconds == poll,
                   "The six-second choice and an off-list stored value must survive persistence unchanged")
            assert(reopened.data(forKey: numericKey) == encoded,
                   "Pet cadence edits must not change polling or any other numeric setting")
            assert(PresentationPreferences.loadPetReactionFrequency(defaults: reopened) == .frequent)
        }
        defaults.set(numericJSON, forKey: numericKey)
        defaults.removeObject(forKey: PresentationPreferences.petReactionFrequencyKey)
        print("PASS polling default, six-second and off-list persistence, independent of pet frequency")

        let providerKey = PresentationPreferences.petExpressionProviderKey
        let legacyKey = PresentationPreferences.petExpressionsKey
        let activationKey = PresentationPreferences.petQwenActivationKey
        assert(providerKey == "petExpressionProvider.v1")
        assert(legacyKey == "petExpressions.v1")
        assert(activationKey == "petQwenActivation.v1")
        assert(PresentationPreferences.loadPetExpressionProvider(defaults: otherDefaults) == .off)
        assert(!PresentationPreferences.loadPetQwenActivation(defaults: otherDefaults))
        assert(otherDefaults.persistentDomain(forName: otherSuite) == nil)
        let invalidBooleans: [Any] = [false, 1, 1.0, 0, "true", ["enabled": true]]
        for value in invalidBooleans {
            otherDefaults.set(value, forKey: legacyKey)
            assert(PresentationPreferences.loadPetExpressionProvider(defaults: otherDefaults) == .off)
            otherDefaults.set(value, forKey: activationKey)
            assert(!PresentationPreferences.loadPetQwenActivation(defaults: otherDefaults))
        }
        otherDefaults.removePersistentDomain(forName: otherSuite)
        otherDefaults.set(true, forKey: legacyKey)
        let beforeLoad = otherDefaults.persistentDomain(forName: otherSuite)! as NSDictionary
        assert(PresentationPreferences.loadPetExpressionProvider(defaults: otherDefaults) == .legacyOllama)
        assert(otherDefaults.persistentDomain(forName: otherSuite)! as NSDictionary == beforeLoad,
               "Legacy migration is read-only until an explicit choice")
        otherDefaults.set("integrated-qwen", forKey: "petExpressionProvider.v2")
        assert(PresentationPreferences.loadPetExpressionProvider(defaults: otherDefaults) == .legacyOllama,
               "An unknown schema version does not silently migrate")
        let invalidProviders: [Any] = [true, 1, ["provider": "integrated-qwen"], "unknown", "legacy-ollama", ""]
        for value in invalidProviders {
            otherDefaults.set(value, forKey: providerKey)
            assert(PresentationPreferences.loadPetExpressionProvider(defaults: otherDefaults) == .off,
                   "Malformed explicit choices cannot fall back to legacy true")
        }
        otherDefaults.removePersistentDomain(forName: otherSuite)
        for provider in [PetExpressionProvider.off, .appleIntelligence, .integratedQwen] {
            otherDefaults.set(true, forKey: legacyKey)
            PresentationPreferences.savePetExpressionProvider(provider, defaults: otherDefaults)
            assert(PresentationPreferences.loadPetExpressionProvider(defaults: UserDefaults(suiteName: otherSuite)!) == provider)
            assert(otherDefaults.string(forKey: providerKey) == provider.rawValue)
            assert(!PresentationPreferences.loadPetExpressions(defaults: otherDefaults),
                   "An older build must not resume Ollama after an explicit choice")
            let stored = otherDefaults.persistentDomain(forName: otherSuite)! as NSDictionary
            PresentationPreferences.savePetExpressionProvider(.legacyOllama, defaults: otherDefaults)
            assert(otherDefaults.persistentDomain(forName: otherSuite)! as NSDictionary == stored)
        }
        PresentationPreferences.savePetQwenActivation(true, defaults: otherDefaults)
        assert(PresentationPreferences.loadPetQwenActivation(defaults: UserDefaults(suiteName: otherSuite)!))
        PresentationPreferences.savePetQwenActivation(false, defaults: otherDefaults)
        assert(!PresentationPreferences.loadPetQwenActivation(defaults: otherDefaults))
        assert(Set(otherDefaults.persistentDomain(forName: otherSuite)!.keys) == [providerKey, legacyKey, activationKey])
        assert(defaults.data(forKey: numericKey) == numericJSON)
        print("PASS versioned provider defaults, strict types, legacy migration, choices and activation")
    }
}
