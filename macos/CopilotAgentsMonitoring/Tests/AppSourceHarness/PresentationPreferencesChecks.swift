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
    }
}
