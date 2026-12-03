import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class CopilotObserverSettingsTests: XCTestCase {
    private let bothEdits = CopilotObserverSettingsChanges(experimental: true, extensions: true)

    func testEnableReplacesOnlyRequiredScalarsAndKeepsModeAndDisabledExtensions() throws {
        let home = try SyntheticHome(createRoots: false)
        let original = #"""
        {
          "unrelated" : {"message":"你好 \"experimental\": false \u0061","integer":1844674407370955161600,"ratio":1.2300e+04},
          "experimental"  : false,
          "extensions": { "enabled":false, "mode":"load_and_augment", "disabledExtensions": [ "agentic-watcher-observer", "another" ], "future":false },
          "trust": {"folders":["/fixture"]}, "permissions": ["keep"]
        }
        """# + "\n"
        let target = try home.write("settings.json", original)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        let settings = CopilotObserverSettings()

        XCTAssertEqual(settings.inspect(homePath: home.url.path).readiness,
                       .needsChange(experimental: true, extensions: true))
        let result = settings.enable(homePath: home.url.path, confirmed: bothEdits)
        XCTAssertEqual(result.outcome, .updated)
        XCTAssertEqual(result.report.readiness, .enabled)
        XCTAssertTrue(result.report.hasIndividuallyDisabledExtensions)
        XCTAssertEqual(try Data(contentsOf: target), Data(original
            .replacingOccurrences(of: #""experimental"  : false"#, with: #""experimental"  : true"#)
            .replacingOccurrences(of: #""enabled":false"#, with: #""enabled":true"#).utf8))
        XCTAssertEqual(try attributes(of: target)[.posixPermissions] as? NSNumber, NSNumber(value: 0o640))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.url.path), ["settings.json"])
    }

    func testMissingFlagsAndLegacyModesUseOnlyTheRequiredAdditions() throws {
        let home = try SyntheticHome(createRoots: false)
        let settings = CopilotObserverSettings()
        let fixtures: [(String, Bool, String)] = [
            (#"{"unknown":9007199254740993}"#, false, #"{"unknown":9007199254740993, "experimental":true}"#),
            (#"{"extensions":{"mode":"disabled"}}"#, true,
             #"{"extensions":{"mode":"disabled", "enabled":true}, "experimental":true}"#),
            (#"{"extensions":{"mode":"load_only"}}"#, true,
             #"{"extensions":{"mode":"load_only", "enabled":true}, "experimental":true}"#),
            (#"{"extensions":{"mode":"load_and_augment"}}"#, false,
             #"{"extensions":{"mode":"load_and_augment"}, "experimental":true}"#),
        ]
        for (original, changeExtensions, expected) in fixtures {
            let target = try home.write("settings.json", original)
            XCTAssertEqual(settings.inspect(homePath: home.url.path).readiness,
                           .needsChange(experimental: true, extensions: changeExtensions), original)
            let result = settings.enable(homePath: home.url.path,
                                         confirmed: .init(experimental: true, extensions: changeExtensions))
            XCTAssertEqual(result.outcome, .updated, original)
            XCTAssertEqual(result.report.readiness, .enabled, original)
            XCTAssertEqual(try Data(contentsOf: target), Data(expected.utf8), original)
        }
    }

    func testAlreadyEnabledWithExplicitOverrideDoesNotRewriteOrReplaceFile() throws {
        let home = try SyntheticHome(createRoots: false)
        let original = Data(#"{"experimental":true, "extensions":{"mode":"disabled", "enabled":true}}"#.utf8)
        let target = try home.write("settings.json", original)
        let before = try attributes(of: target)

        let result = CopilotObserverSettings().enable(homePath: home.url.path, confirmed: bothEdits)

        XCTAssertEqual(result.outcome, .alreadyEnabled)
        XCTAssertEqual(result.report.readiness, .enabled)
        XCTAssertEqual(try Data(contentsOf: target), original)
        let after = try attributes(of: target)
        XCTAssertEqual(before[.systemFileNumber] as? NSNumber, after[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(before[.modificationDate] as? Date, after[.modificationDate] as? Date)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.url.path), ["settings.json"])
    }

    func testFreshSettingsRequiringAnUnconfirmedKeyAreNotWritten() throws {
        let home = try SyntheticHome(createRoots: false)
        let target = try home.write("settings.json", #"{"experimental":false,"extensions":{"enabled":true}}"#)
        let settings = CopilotObserverSettings(uid: getuid(), beforeCommit: {
            XCTFail("An unconfirmed edit must not reach the commit")
        })
        let confirmed = try XCTUnwrap(settings.inspect(homePath: home.url.path).neededChanges)
        XCTAssertEqual(confirmed, .init(experimental: true, extensions: false))

        // The extra key can be in addition to or instead of the confirmed one.
        for experimental in [false, true] {
            let current = Data("""
                {"experimental":\(experimental),"extensions":{"enabled":false,"disabledExtensions":["keep-off"]}}
                """.utf8)
            try current.write(to: target)
            let inode = try XCTUnwrap(attributes(of: target)[.systemFileNumber] as? NSNumber)

            let result = settings.enable(homePath: home.url.path, confirmed: confirmed)

            XCTAssertEqual(result.outcome, .refused(.changed))
            XCTAssertEqual(result.report.readiness, .needsChange(experimental: !experimental, extensions: true))
            XCTAssertEqual(try Data(contentsOf: target), current)
            XCTAssertEqual(try attributes(of: target)[.systemFileNumber] as? NSNumber, inode)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.url.path), ["settings.json"])
        }
    }

    func testOnlyStillNeededEditsFromTheConfirmedSetAreApplied() throws {
        let home = try SyntheticHome(createRoots: false)
        let target = try home.write("settings.json", #"{"experimental":false,"extensions":{"enabled":false}}"#)
        let settings = CopilotObserverSettings()
        let confirmed = try XCTUnwrap(settings.inspect(homePath: home.url.path).neededChanges)
        XCTAssertEqual(confirmed, bothEdits)
        let current = #"{"experimental":true,"extensions":{"enabled":false,"disabledExtensions":["keep-off"]},"note":9007199254740993}"#
        try Data(current.utf8).write(to: target)

        let result = settings.enable(homePath: home.url.path, confirmed: confirmed)

        XCTAssertEqual(result.outcome, .updated)
        XCTAssertEqual(result.report.readiness, .enabled)
        XCTAssertEqual(try Data(contentsOf: target),
                       Data(current.replacingOccurrences(of: #""enabled":false"#, with: #""enabled":true"#).utf8))
    }

    func testInvalidSettingsAreRefusedWithoutReplacementOrRepair() throws {
        let home = try SyntheticHome(createRoots: false)
        let settings = CopilotObserverSettings()
        let strings: [(String, CopilotObserverSettingsProblem)] = [
            (#"{"experimental":false,"experim\u0065ntal":true}"#, .duplicateKey),
            (#"{"other":{"x":1,"x":2}}"#, .duplicateKey),
            (#"{"experimental":"false"}"#, .unexpectedType),
            (#"{"extensions":null}"#, .unexpectedType),
            (#"{"extensions":{"enabled":1}}"#, .unexpectedType),
            (#"{"extensions":{"disabledExtensions":["keep",null]}}"#, .unexpectedType),
            (#"{"experimental":false,}"#, .malformed),
            (#"{/*not JSON*/}"#, .malformed),
            (#"[{}]"#, .malformed),
        ]
        let fixtures = strings.map { (Data($0.0.utf8), $0.1) } + [
            (Data(#"{"text":""#.utf8) + Data([0xFF, 0x22, 0x7D]), .malformed),
        ]
        for (original, reason) in fixtures {
            let target = try home.write("settings.json", original)
            let inode = try XCTUnwrap(attributes(of: target)[.systemFileNumber] as? NSNumber)
            assertRefused(settings, home.url, reason)
            XCTAssertEqual(try Data(contentsOf: target), original, reason.rawValue)
            XCTAssertEqual(try attributes(of: target)[.systemFileNumber] as? NSNumber, inode)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.url.path), ["settings.json"])
    }

    func testRefusesMissingLinkedUnsafeAndOversizeSettingsWithoutTouchingOtherFiles() throws {
        let home = try SyntheticHome(createRoots: false)
        let folder = try home.directory("copilot")
        let target = folder.appendingPathComponent("settings.json")
        let original = Data(#"{"experimental":false,"unrelated":123}"#.utf8)
        let outside = try home.write("other/settings.json", original)
        let settings = CopilotObserverSettings()
        let files = FileManager.default

        assertRefused(settings, folder, .fileMissing)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [])
        try files.createSymbolicLink(at: target, withDestinationURL: outside)
        assertRefused(settings, folder, .symbolicLink)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: target.path), outside.path)
        try files.removeItem(at: target)
        try files.linkItem(at: outside, to: target)
        assertRefused(settings, folder, .hardLinked)
        XCTAssertEqual(try attributes(of: target)[.referenceCount] as? NSNumber, NSNumber(value: 2))
        try files.removeItem(at: target)

        let alias = home.path("copilot-alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: folder)
        try original.write(to: target)
        assertRefused(settings, alias, .folderNotUsable)
        try files.setAttributes([.posixPermissions: 0o770], ofItemAtPath: folder.path)
        assertRefused(settings, folder, .folderNotUsable)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try files.setAttributes([.posixPermissions: 0o660], ofItemAtPath: target.path)
        assertRefused(settings, folder, .writableByOthers)
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: target.path)
        assertRefused(settings, folder, .readOnly)
        XCTAssertEqual(try attributes(of: target)[.posixPermissions] as? NSNumber, NSNumber(value: 0o400))
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        assertRefused(CopilotObserverSettings(uid: getuid(), maxBytes: original.count - 1), folder, .tooLarge)
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try Data(contentsOf: outside), original)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), ["settings.json"])
    }

    func testConcurrentInPlaceEditOrReplacementBeforeCommitSurvives() throws {
        for replacement in [false, true] {
            let home = try SyntheticHome(createRoots: false)
            let target = try home.write("settings.json", #"{"experimental":false,"note":1}"#)
            let concurrent = Data(#"{"experimental":false,"note":2}"#.utf8)
            let settings = CopilotObserverSettings(uid: getuid(), beforeCommit: {
                do { try concurrent.write(to: target, options: replacement ? .atomic : []) }
                catch { XCTFail("Could not simulate concurrent settings save: \(error)") }
            })

            XCTAssertEqual(settings.enable(homePath: home.url.path, confirmed: bothEdits).outcome, .refused(.changed))
            XCTAssertEqual(try Data(contentsOf: target), concurrent)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.url.path), ["settings.json"])
        }
    }

    func testAfterSwapEditOfDisplacedFileIsRestoredAndOnlyStagedFileIsCleanedUp() throws {
        let home = try SyntheticHome(createRoots: false)
        let target = try home.write("settings.json", #"{"experimental":false,"note":1}"#)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        let inode = try XCTUnwrap(attributes(of: target)[.systemFileNumber] as? NSNumber)
        let concurrent = Data(#"{"experimental":false,"note":2}"#.utf8)
        let settings = CopilotObserverSettings(uid: getuid(), afterSwap: {
            do { try concurrent.write(to: Self.displacedSettings(nextTo: target)) }
            catch { XCTFail("Could not simulate edit to displaced settings: \(error)") }
        })

        let result = settings.enable(homePath: home.url.path, confirmed: bothEdits)
        XCTAssertEqual(result.outcome, .refused(.changed))
        XCTAssertEqual(result.report.readiness, .needsChange(experimental: true, extensions: false))
        XCTAssertEqual(try Data(contentsOf: target), concurrent)
        XCTAssertEqual(try attributes(of: target)[.systemFileNumber] as? NSNumber, inode)
        XCTAssertEqual(try attributes(of: target)[.posixPermissions] as? NSNumber, NSNumber(value: 0o640))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.url.path), ["settings.json"])
    }

    func testAfterSwapReplacementStaysAtTargetAndDisplacedOriginalIsReported() throws {
        let home = try SyntheticHome(createRoots: false)
        let folder = try home.directory("copilot")
        let original = Data(#"{"experimental":false,"note":1}"#.utf8)
        let target = try home.write("copilot/settings.json", original)
        let previousInode = try XCTUnwrap(attributes(of: target)[.systemFileNumber] as? NSNumber)
        let concurrent = Data(#"{"experimental":false,"note":2}"#.utf8)
        let replacement = try home.write("replacement.json", concurrent)
        let replacementInode = try XCTUnwrap(attributes(of: replacement)[.systemFileNumber] as? NSNumber)
        let settings = CopilotObserverSettings(uid: getuid(), afterSwap: {
            XCTAssertEqual(rename(replacement.path, target.path), 0, "Replace settings atomically after Watcher's swap")
        })

        let result = settings.enable(homePath: folder.path, confirmed: bothEdits)

        let retained = try Self.displacedSettings(nextTo: target)
        XCTAssertEqual(result.outcome, .conflict(keptAt: retained.path))
        XCTAssertEqual(try Data(contentsOf: retained), original)
        XCTAssertEqual(try attributes(of: retained)[.systemFileNumber] as? NSNumber, previousInode)
        XCTAssertEqual(try Data(contentsOf: target), concurrent, "The newest bytes must stay at settings.json")
        XCTAssertEqual(try attributes(of: target)[.systemFileNumber] as? NSNumber, replacementInode)
    }

    func testAfterSwapTargetDeletionRestoresOnlyAnUnchangedDisplacedFile() throws {
        for changed in [false, true] {
            let home = try SyntheticHome(createRoots: false)
            let original = Data(#"{"experimental":false,"note":1}"#.utf8)
            let target = try home.write("settings.json", original)
            let previousInode = try XCTUnwrap(attributes(of: target)[.systemFileNumber] as? NSNumber)
            let concurrent = Data(#"{"experimental":false,"note":2}"#.utf8)
            let settings = CopilotObserverSettings(uid: getuid(), afterSwap: {
                do {
                    if changed { try concurrent.write(to: Self.displacedSettings(nextTo: target)) }
                    try FileManager.default.removeItem(at: target)
                } catch { XCTFail("Could not simulate post-swap deletion: \(error)") }
            })

            let result = settings.enable(homePath: home.url.path, confirmed: bothEdits)

            if changed {
                XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
                XCTAssertEqual(result.report.readiness, .refused(.fileMissing))
                let retained = try Self.displacedSettings(nextTo: target)
                XCTAssertEqual(result.outcome, .conflict(keptAt: retained.path))
                XCTAssertEqual(try Data(contentsOf: retained), concurrent)
                XCTAssertEqual(try attributes(of: retained)[.systemFileNumber] as? NSNumber, previousInode)
            } else {
                XCTAssertEqual(result.outcome, .refused(.changed))
                XCTAssertEqual(try Data(contentsOf: target), original)
                XCTAssertEqual(try attributes(of: target)[.systemFileNumber] as? NSNumber, previousInode)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.url.path), ["settings.json"])
            }
        }
    }

    private static func displacedSettings(nextTo target: URL) throws -> URL {
        let others = try FileManager.default.contentsOfDirectory(
            at: target.deletingLastPathComponent(), includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent != target.lastPathComponent }
        XCTAssertEqual(others.count, 1, "Expected exactly one displaced settings file")
        return try XCTUnwrap(others.first)
    }

    private func attributes(of file: URL) throws -> [FileAttributeKey: Any] {
        try FileManager.default.attributesOfItem(atPath: file.path)
    }

    private func assertRefused(
        _ settings: CopilotObserverSettings, _ folder: URL, _ reason: CopilotObserverSettingsProblem,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(settings.inspect(homePath: folder.path).readiness, .refused(reason), file: file, line: line)
        XCTAssertEqual(settings.enable(homePath: folder.path, confirmed: bothEdits).outcome, .refused(reason),
                       file: file, line: line)
    }
}
