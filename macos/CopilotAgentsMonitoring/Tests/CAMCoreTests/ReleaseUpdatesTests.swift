import Foundation
import XCTest
@testable import CAMCore

final class ReleaseUpdatesTests: XCTestCase {
    override func tearDown() {
        PricingHTTPStub.install { $0.fail(URLError(.unsupportedURL)) }
        super.tearDown()
    }

    private func asset(
        _ version: String = "0.1.0", name: String? = nil, state: String = "uploaded",
        size: Int64 = 1, contentType: String = "application/zip"
    ) -> [String: Any] {
        [
            "name": name ?? "Agentic-Watcher-v\(version)-macos-arm64.zip",
            "state": state, "size": size, "content_type": contentType
        ]
    }

    private func release(
        _ version: String = "0.1.0", draft: Bool = false, prerelease: Bool = false,
        assets: [[String: Any]]? = nil
    ) -> [String: Any] {
        [
            "tag_name": "v\(version)", "draft": draft, "prerelease": prerelease,
            "assets": assets ?? [asset(version)]
        ]
    }

    private func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
    }

    private func assertError(
        _ expected: ReleaseUpdateError, operation: () throws -> AvailableRelease,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            assertError(error, matches: expected, file: file, line: line)
        }
    }

    private func assertError(
        _ actual: Error, matches expected: ReleaseUpdateError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let actual = actual as? ReleaseUpdateError else {
            return XCTFail("Unexpected error: \(actual)", file: file, line: line)
        }
        switch (actual, expected) {
        case (.unsupportedPlatform, .unsupportedPlatform), (.invalidResponse, .invalidResponse),
             (.tooLarge, .tooLarge), (.noCompatibleRelease, .noCompatibleRelease), (.network, .network):
            break
        case let (.httpStatus(actualStatus), .httpStatus(expectedStatus)):
            XCTAssertEqual(actualStatus, expectedStatus, file: file, line: line)
        default:
            XCTFail("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }

    func testReleaseVersionAcceptsExactLabelsAndRejectsMalformedOrUnsafeLabels() throws {
        for label in ["0.0.0", "0.1.0", "12.34.56", "0.1.0-beta.0", "0.1.0-0",
                      "0.1.0-beta.01a", "0.1.0-x-y.Z", "0.1.0--"] {
            let version = try XCTUnwrap(ReleaseVersion(label), label)
            XCTAssertEqual(version.label, label)
            XCTAssertEqual(version.isPrerelease, label.contains("-"), label)
        }
        let invalid = [
            "", "0.1", "0.1.0.1", "v0.1.0", "V0.1.0", "01.1.0", "0.01.0", "0.1.00",
            "-1.0.0", "0.1.0-", "0.1.0-01", "0.1.0-beta.01", "0.1.0-.beta",
            "0.1.0-beta.", "0.1.0-beta..1", "0.1.0+build.1", "0.1.0-beta+build",
            " 0.1.0", "0.1.0\n", "0.1.0-β", "0.1.0-beta_1",
            "0.1.0-../../other", "0.1.0-%2F", "0.1.0-?redirect=evil",
            "0.1.0-" + String(repeating: "a", count: 123)
        ]
        for label in invalid {
            XCTAssertNil(ReleaseVersion(label), label)
        }
        let maximum = "0.1.0-" + String(repeating: "a", count: 122)
        XCTAssertEqual(maximum.utf8.count, 128)
        XCTAssertNotNil(ReleaseVersion(maximum))
    }

    func testSemVerOrderingIncludesNumericBetaIdentifiersAndStableRelease() throws {
        let labels = [
            "0.1.0-alpha", "0.1.0-alpha.1", "0.1.0-alpha.beta", "0.1.0-beta",
            "0.1.0-beta.2", "0.1.0-beta.9", "0.1.0-beta.10", "0.1.0-beta.11",
            "0.1.0-rc.1", "0.1.0", "0.1.1-alpha", "0.1.1", "0.2.0",
            "0.2.1-beta.1", "0.2.1", "0.10.0",
            "1.0.0", "2.0.0", "10.0.0"
        ]
        let versions = try labels.map { try XCTUnwrap(ReleaseVersion($0)) }
        for (index, left) in versions.enumerated() {
            XCTAssertEqual(left, try XCTUnwrap(ReleaseVersion(left.label)))
            XCTAssertFalse(left < left)
            for right in versions.dropFirst(index + 1) {
                XCTAssertLessThan(left, right, "\(left.label) < \(right.label)")
                XCTAssertFalse(right < left, "\(right.label) must not precede \(left.label)")
            }
        }
        XCTAssertEqual(versions.reversed().sorted().map(\.label), labels)
    }

    func testPrereleaseOrderingHandlesLargeNumbersPrefixesAndASCIIIdentifiers() throws {
        let pairs = [
            ("0.1.0-999999999999999999999999999999", "0.1.0-1000000000000000000000000000000"),
            ("0.1.0-999999999999999999999999999999", "0.1.0-a"),
            ("0.1.0-alpha.1", "0.1.0-alpha.1.0"),
            ("0.1.0-A", "0.1.0-a"),
            ("0.1.0-alpha.9a", "0.1.0-alpha.a")
        ]
        for (left, right) in pairs {
            XCTAssertLessThan(try XCTUnwrap(ReleaseVersion(left)), try XCTUnwrap(ReleaseVersion(right)))
        }
    }

    func testInstalledIdentityRequiresExactMetadataEvenWhenNumericBundleKeysMatch() throws {
        let labels: [String?] = [nil, "", "v0.1.0", "0.1.0+build.1", "0.1.0-beta.01"]
        for label in labels {
            let legacy = InstalledRelease(releaseLabel: label, shortVersion: "0.1.0", build: "1")
            XCTAssertNil(legacy.version, "\(label ?? "missing") must not fall back to numeric keys")
            XCTAssertEqual(legacy.bundleDescription, "Bundle 0.1.0 (build 1)")
        }
        for label in ["0.1.0-beta.10", "0.1.0"] {
            let installed = InstalledRelease(releaseLabel: label, shortVersion: "0.1.0", build: "1")
            XCTAssertEqual(try XCTUnwrap(installed.version).label, label)
        }
        let exactOnly = InstalledRelease(releaseLabel: "0.1.0-beta.10", shortVersion: nil, build: nil)
        XCTAssertEqual(exactOnly.version?.label, "0.1.0-beta.10")
        XCTAssertEqual(exactOnly.bundleDescription, "Bundle version unavailable")
    }

    func testBundleDescriptionIsDisplayOnlyAndHandlesMissingOrUnsafeValues() {
        let cases: [(String?, String?, String)] = [
            (nil, nil, "Bundle version unavailable"),
            ("0.1.0", nil, "Bundle 0.1.0"),
            (nil, "1", "Build 1"),
            ("<untrusted>", "1", "Build 1"),
            ("0.1.0", "1\ninjected", "Bundle 0.1.0"),
            ("", "", "Bundle version unavailable"),
            (String(repeating: "1", count: 65), "1", "Build 1")
        ]
        for (shortVersion, build, description) in cases {
            let installed = InstalledRelease(releaseLabel: nil, shortVersion: shortVersion, build: build)
            XCTAssertNil(installed.version)
            XCTAssertEqual(installed.bundleDescription, description)
        }
    }

    func testZeroTwoPreparedIdentityAndReleaseSelectionUpgradeZeroOneWithoutNetwork() throws {
        for (label, core) in [
            ("0.1.0-beta.1", "0.1.0"), ("0.1.0", "0.1.0"),
            ("0.2.0-beta.1", "0.2.0"), ("0.2.0", "0.2.0")
        ] {
            let installed = InstalledRelease(releaseLabel: label, shortVersion: core, build: "1")
            XCTAssertEqual(installed.version?.label, label)
            XCTAssertEqual(installed.bundleDescription, "Bundle \(core) (build 1)")
        }
        let old = InstalledRelease(releaseLabel: "0.1.0", shortVersion: "0.1.0", build: "1")
        let beta = try ReleaseUpdates.select(from: json([
            release("0.1.0"), release("0.2.0-beta.1"),
            release("0.2.0", assets: [asset("0.1.0")])
        ]))
        XCTAssertEqual(beta.version.label, "0.2.0-beta.1", "A mismatched old ZIP cannot make the stable release eligible")
        XCTAssertTrue(beta.isPrerelease)
        XCTAssertTrue(beta.comparison(to: old.version) == .newerAvailable)
        XCTAssertEqual(beta.pageURL.absoluteString,
                       "https://github.com/a-wf/agentic-watcher/releases/tag/v0.2.0-beta.1")
        let stable = try ReleaseUpdates.select(from: json([
            release("0.2.0-beta.1"), release("0.1.0"), release("0.2.0")
        ]))
        XCTAssertEqual(stable.version.label, "0.2.0")
        XCTAssertFalse(stable.isPrerelease)
        XCTAssertTrue(stable.comparison(to: beta.version) == .newerAvailable)
        XCTAssertTrue(stable.comparison(to: ReleaseVersion("0.2.0")) == .current)
        XCTAssertNil(InstalledRelease(releaseLabel: nil, shortVersion: "0.2.0", build: "1").version,
                     "The numeric bundle version is still not an exact release identity")
    }

    func testZeroTwoOnePreparedIdentityAndReleaseSelectionUpgradeZeroTwoWithoutNetwork() throws {
        for label in ["0.2.1-beta.1", "0.2.1"] {
            let installed = InstalledRelease(releaseLabel: label, shortVersion: "0.2.1", build: "1")
            XCTAssertEqual(installed.version?.label, label)
            XCTAssertEqual(installed.bundleDescription, "Bundle 0.2.1 (build 1)")
        }
        let old = InstalledRelease(releaseLabel: "0.2.0", shortVersion: "0.2.0", build: "1")
        let beta = try ReleaseUpdates.select(from: json([
            release("0.2.0"), release("0.2.1-beta.1"),
            release("0.2.1", assets: [asset("0.2.0")])
        ]))
        XCTAssertEqual(beta.version.label, "0.2.1-beta.1", "A mismatched old ZIP cannot make the stable release eligible")
        XCTAssertTrue(beta.isPrerelease)
        XCTAssertTrue(beta.comparison(to: old.version) == .newerAvailable)
        XCTAssertEqual(beta.pageURL.absoluteString,
                       "https://github.com/a-wf/agentic-watcher/releases/tag/v0.2.1-beta.1")
        let stable = try ReleaseUpdates.select(from: json([
            release("0.2.1-beta.1"), release("0.2.0"), release("0.2.1")
        ]))
        XCTAssertEqual(stable.version.label, "0.2.1")
        XCTAssertFalse(stable.isPrerelease)
        XCTAssertTrue(stable.comparison(to: old.version) == .newerAvailable)
        XCTAssertTrue(stable.comparison(to: beta.version) == .newerAvailable)
        XCTAssertTrue(stable.comparison(to: ReleaseVersion("0.2.1")) == .current)
        XCTAssertNil(InstalledRelease(releaseLabel: nil, shortVersion: "0.2.1", build: "1").version,
                     "The numeric bundle version is still not an exact release identity")
    }

    func testZeroFiveStableReleaseUpgradesZeroFourOneAndZeroFivePrereleaseWithoutNetwork() throws {
        let prior = InstalledRelease(releaseLabel: "0.4.1", shortVersion: "0.4.1", build: "1")
        let candidate = InstalledRelease(releaseLabel: "0.5.0-rc.1", shortVersion: "0.5.0", build: "1")
        let stable = InstalledRelease(releaseLabel: "0.5.0", shortVersion: "0.5.0", build: "1")

        let selected = try ReleaseUpdates.select(from: json([
            release("0.5.0-rc.1", prerelease: true), release("0.5.0"), release("0.4.1")
        ]))
        XCTAssertEqual(selected.version.label, "0.5.0")
        XCTAssertFalse(selected.isPrerelease)
        XCTAssertTrue(selected.comparison(to: prior.version) == .newerAvailable)
        XCTAssertTrue(selected.comparison(to: candidate.version) == .newerAvailable)
        XCTAssertTrue(selected.comparison(to: stable.version) == .current)
    }

    func testReleasePreparationParsersKeepSupportedCoresDefaultsAndRejectUnsafeLabels() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let home = try SyntheticHome(createRoots: false)
        // Run only the actual argument-validation preambles in a disposable
        // layout. Fail closed if their boundaries change: never build, bundle,
        // install, fetch a runtime, or inspect an existing app/release output.
        let scripts = [
            ("install-app.sh", "\ncd \"$package_dir\"\n"),
            ("package-release.sh", "\n[[ \"$(uname -s)\"")
        ]
        let maximumZeroFourLabel = "0.4.0-" + String(repeating: "a", count: 122)
        let overlongZeroFourLabel = maximumZeroFourLabel + "a"
        let maximumZeroFiveLabel = "0.5.0-" + String(repeating: "a", count: 122)
        let overlongZeroFiveLabel = maximumZeroFiveLabel + "a"
        let maximumZeroFiveOneLabel = "0.5.1-" + String(repeating: "a", count: 122)
        let overlongZeroFiveOneLabel = maximumZeroFiveOneLabel + "a"
        let maximumZeroSixLabel = "0.6.0-" + String(repeating: "a", count: 122)
        let overlongZeroSixLabel = maximumZeroSixLabel + "a"
        let maximumZeroSevenLabel = "0.7.0-" + String(repeating: "a", count: 122)
        let overlongZeroSevenLabel = maximumZeroSevenLabel + "a"
        let maximumZeroSevenOneLabel = "0.7.1-" + String(repeating: "a", count: 122)
        let overlongZeroSevenOneLabel = maximumZeroSevenOneLabel + "a"
        let maximumZeroSevenTwoLabel = "0.7.2-" + String(repeating: "a", count: 122)
        let overlongZeroSevenTwoLabel = maximumZeroSevenTwoLabel + "a"
        let maximumZeroSevenThreeLabel = "0.7.3-" + String(repeating: "a", count: 122)
        let overlongZeroSevenThreeLabel = maximumZeroSevenThreeLabel + "a"
        let maximumZeroSevenFourLabel = "0.7.4-" + String(repeating: "a", count: 122)
        let overlongZeroSevenFourLabel = maximumZeroSevenFourLabel + "a"
        let maximumZeroSevenFiveLabel = "0.7.5-" + String(repeating: "a", count: 122)
        let overlongZeroSevenFiveLabel = maximumZeroSevenFiveLabel + "a"
        let maximumZeroEightLabel = "0.8.0-" + String(repeating: "a", count: 122)
        let overlongZeroEightLabel = maximumZeroEightLabel + "a"
        let maximumZeroEightOneLabel = "0.8.1-" + String(repeating: "a", count: 122)
        let overlongZeroEightOneLabel = maximumZeroEightOneLabel + "a"
        let maximumZeroEightTwoLabel = "0.8.2-" + String(repeating: "a", count: 122)
        let overlongZeroEightTwoLabel = maximumZeroEightTwoLabel + "a"
        let maximumZeroEightThreeLabel = "0.8.3-" + String(repeating: "a", count: 122)
        let overlongZeroEightThreeLabel = maximumZeroEightThreeLabel + "a"
        let maximumZeroNineLabel = "0.9.0-" + String(repeating: "a", count: 122)
        let overlongZeroNineLabel = maximumZeroNineLabel + "a"
        XCTAssertEqual(maximumZeroFourLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroFourLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroFiveLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroFiveLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroFiveOneLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroFiveOneLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroSixLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroSixLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroSevenLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroSevenLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroSevenOneLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroSevenOneLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroSevenTwoLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroSevenTwoLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroSevenThreeLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroSevenThreeLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroSevenFourLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroSevenFourLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroSevenFiveLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroSevenFiveLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroEightLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroEightLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroEightOneLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroEightOneLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroEightTwoLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroEightTwoLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroEightThreeLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroEightThreeLabel.utf8.count, 129)
        XCTAssertEqual(maximumZeroNineLabel.utf8.count, 128)
        XCTAssertEqual(overlongZeroNineLabel.utf8.count, 129)
        let advertisedCores = [
            "0.5.1", "0.6.0", "0.7.0", "0.7.1", "0.7.2", "0.7.3", "0.7.4", "0.7.5",
            "0.8.0", "0.8.1", "0.8.2", "0.8.3", "0.9.0"
        ]
        for (name, boundary) in scripts {
            let source = try String(contentsOf: package.appendingPathComponent("scripts/\(name)"), encoding: .utf8)
            let end = try XCTUnwrap(source.range(of: boundary), "Missing safe preamble boundary for \(name)")
            let diagnostic = name == "install-app.sh"
                ? "\nprintf '%s|%s\\n' \"$release_version\" \"$short_version\"\n"
                : "\nprintf '%s|%s\\n' \"$version\" \"$short_version\"\n"
            let script = try home.write("scripts/\(name)", String(source[..<end.lowerBound]) + diagnostic)
            func run(_ arguments: [String]) throws -> (Int32, String) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/bash")
                process.arguments = [script.path] + arguments
                process.currentDirectoryURL = home.url
                process.environment = ["PATH": "/usr/bin:/bin", "HOME": home.url.path, "LC_ALL": "C"]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (process.terminationStatus, String(decoding: data, as: UTF8.self))
            }
            func arguments(_ label: String) -> [String] {
                name == "install-app.sh" ? ["--no-install", "--release-version", label] : [label]
            }
            let defaults = try run([])
            XCTAssertEqual(defaults.0, 0, defaults.1)
            XCTAssertEqual(defaults.1, name == "install-app.sh" ? "|0.1.0\n" : "0.1.0-beta.1|0.1.0\n")
            let explicitEmpty = try run(arguments(""))
            let emptyErrorPrefix = name == "install-app.sh"
                ? "Error: --release-version requires " : "Error: Expected 0.1.0"
            XCTAssertEqual(explicitEmpty.0, 1, "\(name) must reject an explicit empty version: \(explicitEmpty.1)")
            XCTAssertTrue(explicitEmpty.1.hasPrefix(emptyErrorPrefix),
                          "\(name) must reject an explicit empty version during validation: \(explicitEmpty.1)")
            for label in [
                "0.1.0", "0.1.0-beta.1", "0.2.0", "0.2.0-beta.1", "0.2.1", "0.2.1-beta.1",
                "0.2.0-0", "0.2.0-beta.01a", "0.2.0-" + String(repeating: "a", count: 122),
                "0.3.0", "0.3.0-beta.1", "0.3.0-0", "0.3.0-beta.01a", "0.3.0-x-y.Z",
                "0.3.0--", "0.3.0-" + String(repeating: "a", count: 122),
                "0.3.1", "0.3.1-beta.1", "0.3.2", "0.3.2-beta.1",
                "0.4.0", "0.4.0-rc.1", maximumZeroFourLabel, "0.4.1", "0.4.1-rc.1",
                "0.5.0", "0.5.0-rc.1", maximumZeroFiveLabel,
                "0.5.1", "0.5.1-rc.1", maximumZeroFiveOneLabel,
                "0.6.0", "0.6.0-rc.1", maximumZeroSixLabel,
                "0.7.0", "0.7.0-rc.1", maximumZeroSevenLabel,
                "0.7.1", "0.7.1-rc.1", "0.7.1-beta.1", maximumZeroSevenOneLabel,
                "0.7.2", "0.7.2-rc.1", "0.7.2-beta.1", maximumZeroSevenTwoLabel,
                "0.7.3", "0.7.3-rc.1", "0.7.3-beta.1", maximumZeroSevenThreeLabel,
                "0.7.4", "0.7.4-rc.1", maximumZeroSevenFourLabel,
                "0.7.5", "0.7.5-rc.1", "0.7.5-0", "0.7.5-rc.01a", maximumZeroSevenFiveLabel,
                "0.8.0", "0.8.0-rc.1", "0.8.0-0", "0.8.0-rc.01a", maximumZeroEightLabel,
                "0.8.1", "0.8.1-rc.1", "0.8.1-0", "0.8.1-rc.01a", maximumZeroEightOneLabel,
                "0.8.2", "0.8.2-rc.1", "0.8.2-0", "0.8.2-rc.01a", maximumZeroEightTwoLabel,
                "0.8.3", "0.8.3-rc.1", "0.8.3-0", "0.8.3-rc.01a", maximumZeroEightThreeLabel,
                "0.9.0", "0.9.0-rc.1", "0.9.0-0", "0.9.0-rc.01a", maximumZeroNineLabel
            ] {
                let result = try run(arguments(label))
                let core = String(label.prefix(5))
                XCTAssertEqual(result.0, 0, "\(name): \(label): \(result.1)")
                XCTAssertEqual(result.1, "\(label)|\(core)\n", name)
                XCTAssertNotNil(ReleaseVersion(label), "The script's accepted identity must be accepted by Swift")
            }
            for label in [
                "0.2.2", "v0.2.0", "0.2.0+build.1", "0.2.0-beta.01",
                "0.1.0-beta.01", "0.2.0-β", "0.2.0-beta..1", "0.2.0\n",
                "0.2.0-" + String(repeating: "a", count: 123),
                "0.3.3", "0.3.3-beta.1", "0.03.2", "0.3.02", "v0.3.2",
                "0.3.2+build.1", "0.3.2-beta+build.1", "0.3.2-beta.01",
                "0.03.1", "0.03.0", "v0.3.0", "0.3.0+build.1",
                "0.3.0-beta+build.1", "0.3.0-", "0.3.0-01", "0.3.0-beta.01",
                "0.3.0-.beta", "0.3.0-beta.", "0.3.0-beta..1", "0.3.0-beta_1",
                "0.3.0-β", " 0.3.0", "0.3.0\n", "0.3.0-../../other",
                "0.3.0-" + String(repeating: "a", count: 123),
                "0.4.2", "0.4.2-rc.1", "0.4.0-rc.01", "0.4.0+build.1", "v0.4.0", overlongZeroFourLabel,
                "0.5.10", "0.5.00", "v0.5.0", "0.5.0+build.1",
                "0.5.0-", "0.5.0-rc.01", "0.5.0-rc..1", "0.5.0-β", overlongZeroFiveLabel,
                "0.5.2", "0.5.2-rc.1", "0.5.10-rc.1", "v0.5.1", "0.5.1-rc.1+build.1",
                "0.5.1-", "0.5.1-rc.01", "0.5.1-rc..1", "0.5.1-β", overlongZeroFiveOneLabel,
                "0.6.1", "0.6.1-rc.1", "0.6.00", "v0.6.0", "0.6.0-rc.1+build.1",
                "0.6.0-", "0.6.0-rc.01", "0.6.0-rc..1", "0.6.0-β", overlongZeroSixLabel,
                "0.7.00", "v0.7.0", "0.7.0+build.1", "0.7.0-rc.1+build.1",
                "0.7.0-", "0.7.0-rc.01", "0.7.0-rc..1", "0.7.0-β", overlongZeroSevenLabel,
                "0.7.01", "v0.7.1", "0.7.1+build", "0.7.1-rc.1+build",
                "0.7.1-rc.01", overlongZeroSevenOneLabel,
                "0.7.02", "v0.7.2", "0.7.2+build", "0.7.2-rc.1+build",
                "0.7.2-", "0.7.2-rc.01", "0.7.2-rc..1", overlongZeroSevenTwoLabel,
                "0.7.03", "v0.7.3", "0.7.3+build", "0.7.3-rc.1+build",
                "0.7.3-", "0.7.3-rc.01", "0.7.3-rc..1", "0.7.3-β", overlongZeroSevenThreeLabel,
                "0.7.04", "v0.7.4", "0.7.4+build", "0.7.4-rc.01", "0.7.4-β", overlongZeroSevenFourLabel,
                "0.7.6", "0.7.6-rc.1", "0.7.05", "v0.7.5", "0.7.5+build", "0.7.5-rc.1+build",
                "0.7.5-", "0.7.5-rc.01", "0.7.5-rc..1", "0.7.5-β", "0.7.5\n", overlongZeroSevenFiveLabel,
                "0.8.4", "0.8.4-rc.1", "0.8.00", "0.8.01", "v0.8.0", "v0.8.1",
                "0.8.0+build.1", "0.8.1+build.1", "0.8.1-rc.01", "0.8.1-rc..1", "0.8.1-β",
                "0.8.0-rc.1+build.1", "0.8.0-", "0.8.0-rc.01",
                "0.8.0-rc..1", "0.8.0-β", "0.8.0\n", overlongZeroEightLabel,
                "0.8.1-", "0.8.1\n", overlongZeroEightOneLabel,
                "0.8.02", "v0.8.2", "0.8.2+build.1", "0.8.2-rc.1+build.1",
                "0.8.2-", "0.8.2-rc.01", "0.8.2-rc..1", "0.8.2-β",
                "0.8.2\n", overlongZeroEightTwoLabel,
                "0.8.03", "v0.8.3", "0.8.3+build.1", "0.8.3-rc.1+build.1",
                "0.8.3-", "0.8.3-rc.01", "0.8.3-rc..1", "0.8.3-β",
                "0.8.3\n", overlongZeroEightThreeLabel,
                "0.9.1", "0.9.1-rc.1", "0.10.0", "0.10.0-rc.1",
                "0.09.0", "0.9.00", "v0.9.0", "0.9.0+build.1", "0.9.0-rc.1+build.1",
                "0.9.0-", "0.9.0-rc.01", "0.9.0-rc..1", "0.9.0-β", "0.9.0\n", overlongZeroNineLabel
            ] {
                let result = try run(arguments(label))
                XCTAssertEqual(result.0, 1, "\(name) must reject \(label): \(result.1)")
                XCTAssertTrue(result.1.hasPrefix("Error:") && result.1.contains("optional ASCII SemVer prerelease"),
                              "\(name) must reject \(label) during version validation: \(result.1)")
                for core in advertisedCores {
                    XCTAssertTrue(result.1.contains(core), "\(name) must advertise \(core): \(result.1)")
                }
            }
            let malformed = try run(name == "install-app.sh" ? ["--release-version"] : ["0.3.0", "extra"])
            XCTAssertEqual(malformed.0, 1, malformed.1)
            XCTAssertTrue(malformed.1.contains("Error:") || malformed.1.contains("Usage:"), malformed.1)
            for core in advertisedCores {
                XCTAssertTrue(malformed.1.contains("\(core)[-PRERELEASE]"), "\(name): \(malformed.1)")
            }
            if name == "install-app.sh" {
                let usage = try run(["--unknown-option"])
                XCTAssertEqual(usage.0, 1, usage.1)
                XCTAssertTrue(usage.1.hasPrefix("Usage:"), usage.1)
                for core in advertisedCores {
                    XCTAssertTrue(usage.1.contains("\(core)[-PRERELEASE]"), usage.1)
                }
            }
        }
    }

    func testComparisonDistinguishesNewerCurrentRunningNewerAndUnknown() throws {
        let beta = try ReleaseUpdates.select(from: json([release("0.1.0-beta.10")]))
        XCTAssertTrue(beta.comparison(to: nil) == .installedUnknown)
        XCTAssertTrue(beta.comparison(to: try XCTUnwrap(ReleaseVersion("0.1.0-beta.9"))) == .newerAvailable)
        XCTAssertTrue(beta.comparison(to: try XCTUnwrap(ReleaseVersion("0.1.0-beta.10"))) == .current)
        XCTAssertTrue(beta.comparison(to: try XCTUnwrap(ReleaseVersion("0.1.0"))) == .runningNewer)
        let stable = try ReleaseUpdates.select(from: json([release()]))
        XCTAssertTrue(stable.comparison(to: beta.version) == .newerAvailable)
    }

    func testSelectionUsesSemVerNotListingOrderOrPublicationDate() throws {
        let beta9 = release("0.1.0-beta.9")
        let beta10 = release("0.1.0-beta.10")
        for listing in [[beta9, beta10], [beta10, beta9]] {
            let result = try ReleaseUpdates.select(from: json(listing))
            XCTAssertEqual(result.version.label, "0.1.0-beta.10")
        }
        var stable = release()
        stable["published_at"] = "2020-01-01T00:00:00Z"
        var laterBeta = beta10
        laterBeta["published_at"] = "2026-11-19T00:00:00Z"
        let result = try ReleaseUpdates.select(from: json([laterBeta, release("9.0.0", draft: true), stable, beta9]))
        XCTAssertEqual(result.version.label, "0.1.0")
    }

    func testSelectionRejectsDraftInvalidTagsAndIncompatibleZIPMetadata() throws {
        let high = "1.0.0"
        var missingPrefix = release(high)
        missingPrefix["tag_name"] = high
        let wrongNames = [
            "Agentic-Watcher-v1.0.0-macos-x86_64.zip", "Agentic-Watcher-v1.0.0-macos-universal.zip",
            "Agentic-Watcher-v1.0.0-linux-arm64.zip", "Other-App-v1.0.0-macos-arm64.zip",
            "Agentic-Watcher-v0.1.0-macos-arm64.zip", "Agentic-Watcher-v1.0.0-macos-arm64.tar.gz",
            "Agentic-Watcher-v1.0.0-macos-arm64.ZIP"
        ]
        var rejected = [
            release(high, draft: true), missingPrefix, release("1.0.0-beta.01"),
            release("1.0.0-../../evil"), release(high, assets: []),
            release(high, assets: [asset(high, state: "new")]),
            release(high, assets: [asset(high, size: 0)]),
            release(high, assets: [asset(high, size: -1)]),
            release(high, assets: [asset(high, size: (1 << 30) + 1)]),
            release(high, assets: [asset(high, contentType: "text/html")])
        ]
        rejected += wrongNames.map { release(high, assets: [asset(high, name: $0)]) }
        for (index, candidate) in rejected.enumerated() {
            let result = try ReleaseUpdates.select(from: json([candidate, release()]))
            XCTAssertEqual(result.version.label, "0.1.0", "Candidate \(index)")
            assertError(.noCompatibleRelease) {
                try ReleaseUpdates.select(from: json([candidate]))
            }
        }
    }

    func testSelectionAcceptsSupportedMIMETypesAndAssetSizeBoundaries() throws {
        for contentType in ["application/zip", "application/x-zip-compressed", "application/octet-stream"] {
            for size in [Int64(1), Int64(1 << 30)] {
                let result = try ReleaseUpdates.select(from: json([
                    release(assets: [asset(name: "irrelevant.txt"), asset(size: size, contentType: contentType)])
                ]))
                XCTAssertEqual(result.version.label, "0.1.0")
            }
        }
    }

    func testPrereleaseWarningUsesTagOrAPIFlag() throws {
        for (label, flag, expected) in [
            ("0.1.0-beta.10", false, true), ("0.1.0-beta.10", true, true),
            ("0.1.0", false, false), ("0.1.0", true, true)
        ] {
            let result = try ReleaseUpdates.select(from: json([release(label, prerelease: flag)]))
            XCTAssertEqual(result.isPrerelease, expected, "\(label), API prerelease=\(flag)")
        }
    }

    func testPageURLIsConstructedFromTrustedRepositoryAndValidatedTagOnly() throws {
        var untrustedAsset = asset("0.1.0-beta.10")
        untrustedAsset["browser_download_url"] = "https://evil.invalid/download"
        untrustedAsset["url"] = "file:///untrusted-asset"
        var untrustedRelease = release("0.1.0-beta.10", assets: [untrustedAsset])
        untrustedRelease["html_url"] = "https://evil.invalid/release"
        untrustedRelease["url"] = "javascript:untrusted"
        untrustedRelease["assets_url"] = "https://evil.invalid/assets"
        let result = try ReleaseUpdates.select(from: json([untrustedRelease]))
        XCTAssertEqual(result.pageURL.absoluteString, "https://github.com/a-wf/agentic-watcher/releases/tag/v0.1.0-beta.10")
        XCTAssertEqual(ReleaseUpdates.releasesURL.absoluteString, "https://github.com/a-wf/agentic-watcher/releases")
        XCTAssertNil(result.pageURL.query)
        XCTAssertNil(result.pageURL.fragment)
    }

    func testMalformedJSONAndMissingOrWronglyTypedFieldsAreExplicitErrors() throws {
        for body in ["", "{bad", "{}", "null", "[null]", "[1]"] {
            assertError(.invalidResponse) {
                try ReleaseUpdates.select(from: Data(body.utf8))
            }
        }
        for field in ["tag_name", "draft", "prerelease", "assets"] {
            var missing = release()
            missing.removeValue(forKey: field)
            assertError(.invalidResponse) { try ReleaseUpdates.select(from: json([missing])) }
        }
        for field in ["name", "state", "size", "content_type"] {
            var missingAsset = asset()
            missingAsset.removeValue(forKey: field)
            assertError(.invalidResponse) {
                try ReleaseUpdates.select(from: json([release(assets: [missingAsset])]))
            }
        }
        var wrongBoolean = release()
        wrongBoolean["draft"] = "false"
        var wrongSize = asset()
        wrongSize["size"] = "1"
        for candidate in [wrongBoolean, release(assets: [wrongSize])] {
            assertError(.invalidResponse) { try ReleaseUpdates.select(from: json([candidate])) }
        }
    }

    func testEmptyOrWhollyIncompatibleListingHasNoCompatibleRelease() throws {
        for listing in [[], [release(draft: true)], [release(assets: [])]] {
            assertError(.noCompatibleRelease) { try ReleaseUpdates.select(from: json(listing)) }
        }
    }

    func testListingAndAssetCountLimitsAreInclusive() throws {
        let assets = Array(repeating: asset(name: "irrelevant.txt"), count: 99) + [asset()]
        let thirty = Array(repeating: release(draft: true), count: 29) + [release(assets: assets)]
        XCTAssertEqual(try ReleaseUpdates.select(from: json(thirty)).version.label, "0.1.0")
        assertError(.invalidResponse) {
            try ReleaseUpdates.select(from: json(thirty + [release()]))
        }
        assertError(.invalidResponse) {
            try ReleaseUpdates.select(from: json([release(assets: assets + [asset()])]))
        }
    }

    func testSelectionBodySizeLimitIsInclusive() throws {
        var body = try json([release()])
        body.append(Data(repeating: 0x20, count: ReleaseUpdates.maxBodyBytes - body.count))
        XCTAssertEqual(try ReleaseUpdates.select(from: body).version.label, "0.1.0")
        body.append(0x20)
        assertError(.tooLarge) { try ReleaseUpdates.select(from: body) }
    }

    func testInjectedDownloadIsOnePublicGETAndHardensConfiguration() async throws {
        // Reuse the repository's every-URL interceptor; no request can fall through to the network.
        let body = try json([release("0.1.0-beta.10")])
        PricingHTTPStub.install { $0.respond(body) }
        let config = PricingHTTPStub.configuration()
        config.urlCache = URLCache(memoryCapacity: 1024, diskCapacity: 0)
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.timeoutIntervalForRequest = 500
        config.timeoutIntervalForResource = 500
        config.waitsForConnectivity = true
        let result = try await ReleaseUpdates.download(configuration: config)
        XCTAssertEqual(result.version.label, "0.1.0-beta.10")
        XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1)
        let request = try XCTUnwrap(PricingHTTPStub.capturedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/a-wf/agentic-watcher/releases?per_page=30&page=1")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.httpBodyStream)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.timeoutInterval, 15)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(config.timeoutIntervalForRequest, 15)
        XCTAssertEqual(config.timeoutIntervalForResource, 30)
        XCTAssertFalse(config.waitsForConnectivity)
    }

    func testInjectedDownloadReportsHTTPMalformedNoMatchNetworkAndFinalURLFailures() async throws {
        let goodBody = try json([release()])
        let cases: [(String, ReleaseUpdateError, (PricingHTTPStub) -> Void)] = [
            ("forbidden", .httpStatus(403), { $0.respond(goodBody, status: 403) }),
            ("rate limited", .httpStatus(429), { $0.respond(goodBody, status: 429) }),
            ("server error", .httpStatus(503), { $0.respond(goodBody, status: 503) }),
            ("redirect status", .httpStatus(302), {
                $0.respond(Data(), status: 302, headers: ["Location": "https://evil.invalid/releases"])
            }),
            ("malformed", .invalidResponse, { $0.respond(Data("{bad".utf8)) }),
            ("no match", .noCompatibleRelease, { $0.respond(Data("[]".utf8)) }),
            ("offline", .network, { $0.fail(URLError(.notConnectedToInternet)) }),
            ("timeout", .network, { $0.fail(URLError(.timedOut)) }),
            ("oversized length", .tooLarge, {
                $0.respond(Data(), headers: ["Content-Length": "\(ReleaseUpdates.maxBodyBytes + 1)"])
            }),
            // This checks the final-URL guard, not a real URLSession redirect delegate callback.
            ("wrong response URL", .invalidResponse, {
                $0.respond(goodBody, url: URL(string: "https://evil.invalid/releases")!)
            }),
            ("non-HTTP response", .invalidResponse, { stub in
                let response = URLResponse(url: ReleaseUpdates.endpoint, mimeType: "application/json",
                                           expectedContentLength: goodBody.count, textEncodingName: "utf-8")
                stub.client?.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
                stub.client?.urlProtocol(stub, didLoad: goodBody)
                stub.client?.urlProtocolDidFinishLoading(stub)
            })
        ]
        for (name, expected, reply) in cases {
            PricingHTTPStub.install(reply)
            do {
                _ = try await ReleaseUpdates.download(configuration: PricingHTTPStub.configuration())
                XCTFail("Unexpected success: \(name)")
            } catch {
                assertError(error, matches: expected)
            }
            XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1, "No automatic retry: \(name)")
        }
    }

    func testInjectedDownloadEnforcesStreamedBodyLimitWithoutContentLength() async throws {
        var maximumBody = try json([release()])
        maximumBody.append(Data(repeating: 0x20, count: ReleaseUpdates.maxBodyBytes - maximumBody.count))
        for overLimit in [false, true] {
            var body = maximumBody
            if overLimit { body.append(0x20) }
            let responseBody = body
            PricingHTTPStub.install { $0.respond(responseBody) }
            do {
                let result = try await ReleaseUpdates.download(configuration: PricingHTTPStub.configuration())
                if overLimit { XCTFail("Accepted an over-limit body without Content-Length") }
                else { XCTAssertEqual(result.version.label, "0.1.0") }
            } catch {
                if overLimit { assertError(error, matches: .tooLarge) }
                else { XCTFail("Rejected exact-limit body: \(error)") }
            }
            XCTAssertEqual(PricingHTTPStub.capturedRequests.count, 1)
        }
    }
}
