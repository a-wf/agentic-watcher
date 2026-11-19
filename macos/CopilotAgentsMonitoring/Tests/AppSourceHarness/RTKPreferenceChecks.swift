import Foundation

@main
enum RTKPreferenceChecks {
    static func main() throws {
        let suite = "CAMRTKPreferenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            if !condition { failures += 1; print("FAIL RTK preference: \(message)") }
        }
        let key = PresentationPreferences.rtkDiagnosticsEnabledKey
        check(!PresentationPreferences.loadRTKDiagnosticsEnabled(defaults: defaults), "absent must be off")
        check(defaults.persistentDomain(forName: suite) == nil, "loading absent must not write")
        for value: Any in [1, 0, 2, -1, 1.0, "true", "1", ["enabled": true], [true], Data([1])] {
            defaults.set(value, forKey: key)
            let before = defaults.persistentDomain(forName: suite)! as NSDictionary
            check(!PresentationPreferences.loadRTKDiagnosticsEnabled(defaults: defaults),
                  "non-boolean \(String(reflecting: value)) must be off")
            check(defaults.persistentDomain(forName: suite)! as NSDictionary == before,
                  "loading invalid must not normalize or persist")
        }
        defaults.removePersistentDomain(forName: suite)
        let numeric = Data("synthetic-numeric-settings-sentinel".utf8)
        defaults.set(numeric, forKey: "monitorSettings.v1")
        for enabled in [true, false, true] {
            PresentationPreferences.saveRTKDiagnosticsEnabled(enabled, defaults: defaults)
            check(PresentationPreferences.loadRTKDiagnosticsEnabled(defaults: UserDefaults(suiteName: suite)!) == enabled,
                  "explicit boolean must round-trip across instances")
            check(defaults.data(forKey: "monitorSettings.v1") == numeric, "numeric settings must remain byte-identical")
            check(Set(defaults.persistentDomain(forName: suite)!.keys) == Set([key, "monitorSettings.v1"]),
                  "no path, approval, raw output, or snapshot may be persisted")
        }
        defaults.removePersistentDomain(forName: suite)
        let exportKey = PresentationPreferences.copilotSRTKExportEnabledKey
        check(!PresentationPreferences.loadCopilotSRTKExportEnabled(defaults: defaults), "automatic monitor absent must be off")
        check(defaults.persistentDomain(forName: suite)?.isEmpty ?? true, "export load must not write")
        for value: Any in [1, 0, -1, 1.0, "true", "1", ["enabled": true], [true], Data([1])] {
            defaults.set(value, forKey: exportKey)
            let before = defaults.persistentDomain(forName: suite)! as NSDictionary
            check(!PresentationPreferences.loadCopilotSRTKExportEnabled(defaults: defaults),
                  "export non-boolean \(String(reflecting: value)) must be off")
            check(defaults.persistentDomain(forName: suite)! as NSDictionary == before, "export load must not normalize")
        }
        defaults.removePersistentDomain(forName: suite)
        PresentationPreferences.saveRTKDiagnosticsEnabled(true, defaults: defaults)
        check(!PresentationPreferences.loadCopilotSRTKExportEnabled(defaults: defaults), "global opt-in must not enable automatic monitoring")
        PresentationPreferences.saveRTKDiagnosticsEnabled(false, defaults: defaults)
        for enabled in [true, false, true] {
            PresentationPreferences.saveCopilotSRTKExportEnabled(enabled, defaults: defaults)
            check(PresentationPreferences.loadCopilotSRTKExportEnabled(defaults: UserDefaults(suiteName: suite)!) == enabled,
                  "export strict boolean must persist")
            check(!PresentationPreferences.loadRTKDiagnosticsEnabled(defaults: defaults), "export must not enable global")
            check(Set(defaults.persistentDomain(forName: suite)!.keys) == Set([key, exportKey]),
                  "only independent booleans may persist, never snapshots/IDs")
        }
        if failures > 0 { exit(1) }
        print("PASS RTK preference: strict boolean, disabled default, non-writing loads, isolated persistence")
    }
}
