import Foundation
import XCTest

/// Native synthetic process; never starts AppModel or either Watcher app.
/// Retain the source, binaries, Mach-O metadata, commands, and raw output.
final class TokenPopoverRenderedSizeTests: XCTestCase {
    func testNativeBackendIsExplicitlySkippedWithoutDisablingSwiftbuildLayout() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // No fixture artifacts exist: native layouts must skip before touching
        // modules, archives, SDK tools, or the Xcode link-task database.
        for architecture in ["arm64", "x86_64"] {
            let native = fixture.appendingPathComponent("\(architecture)-apple-macosx/debug")
            do {
                try requireSwiftbuildLayout(native)
                XCTFail("The native backend must produce an explicit unsupported-layout skip")
            } catch is XCTSkip {
                print("TOKEN_PROBE_LAYOUT native \(architecture): explicit XCTSkip (expected)")
            } catch {
                XCTFail("Expected XCTSkip, not an artifact enumeration error: \(error)")
            }
        }
        for configuration in ["Debug", "Release"] {
            // Recognized layouts must proceed to the existing strict artifact,
            // link-task, metadata, and rendered-size checks, never skip them.
            try requireSwiftbuildLayout(fixture.appendingPathComponent("Products/\(configuration)"))
        }
    }

    func testPresentedTrendAndDailyContentHugTheirRenderedSizeAndKeepWrapping() throws {
        let build = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        try requireSwiftbuildLayout(build)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let artifacts = package.appendingPathComponent(".build/token-popover-rendered-c1/extension1")
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: true)
        let relativeSource = "macos/CopilotAgentsMonitoring/Sources/CopilotAgentsMonitoring/Views/TokensSubviews.swift"
        let source: String
        if let ref = ProcessInfo.processInfo.environment["CAM_TOKEN_POPOVER_BASELINE_REF"] {
            let result = try run("/usr/bin/git", ["show", "\(ref):\(relativeSource)"],
                                 name: "source-baseline", package: package, artifacts: artifacts)
            XCTAssertEqual(result.status, 0)
            source = result.output
            print("TOKEN_POPOVER_SOURCE baseline \(ref)")
        } else {
            source = try String(contentsOf: package.appendingPathComponent(
                "Sources/CopilotAgentsMonitoring/Views/TokensSubviews.swift"
            ))
            print("TOKEN_POPOVER_SOURCE working tree")
        }
        let helper = try String(contentsOf: package.appendingPathComponent(
            "Tests/AppSourceHarness/TokenPopoverRenderedChecks.swift"
        ))
        let generated = artifacts.appendingPathComponent("TokensSubviewsProbe.swift")
        // Full production cards: preserve the conditional daily closure and
        // real Chart/GeometryReader/positioned 1 pt trend attachment.
        // Same-file initializers in the probe only seed selection state.
        try (source + helper).write(to: generated, atomically: true, encoding: .utf8)
        let appSource = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/AppModel.swift"
        ))
        let header = try XCTUnwrap(appSource.range(of: "struct HeaderTokenSummary: Equatable {"))
        let headerFile = artifacts.appendingPathComponent("HeaderTokenSummary.swift")
        try ("import CAMCore\nimport Foundation\n" + appSource[header.lowerBound...])
            .write(to: headerFile, atomically: true, encoding: .utf8)
        let tab = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/TokensTabView.swift"
        ))
        let sharedStart = try XCTUnwrap(tab.range(of: "struct TokenTotalHeader: View {"))
        let sharedFile = artifacts.appendingPathComponent("TokenSharedViews.swift")
        try ("import CAMCore\nimport SwiftUI\n" + tab[sharedStart.lowerBound...])
            .write(to: sharedFile, atomically: true, encoding: .utf8)
        let session = try String(contentsOf: package.appendingPathComponent(
            "Sources/CopilotAgentsMonitoring/Views/SessionViews.swift"
        ))
        let scheduleStart = try XCTUnwrap(session.range(of: "struct ObserverDeadlineSchedule:"))
        let scheduleFile = artifacts.appendingPathComponent("ObserverDeadlineSchedule.swift")
        try ("import SwiftUI\n" + session[scheduleStart.lowerBound...])
            .write(to: scheduleFile, atomically: true, encoding: .utf8)

        let environment = ProcessInfo.processInfo.environment
        let selector = environment["SDKROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? "macosx"
        let sdk = try run("/usr/bin/xcrun", ["--sdk", selector, "--show-sdk-path"], name: "sdk-path",
                          package: package, artifacts: artifacts)
        XCTAssertEqual(sdk.status, 0)
        let sdkPath = sdk.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let sdkSettings = try XCTUnwrap(try JSONSerialization.jsonObject(with:
            Data(contentsOf: URL(fileURLWithPath: sdkPath).appendingPathComponent("SDKSettings.json"))
        ) as? [String: Any])
        let sdkVersion = try XCTUnwrap(sdkSettings["Version"] as? String)
        // A nested SwiftPM command must not wait on the outer swift test's
        // workspace lock. Evaluate this same manifest in an ignored scratch root.
        let manifest = try run("/usr/bin/xcrun", ["swift", "package", "--scratch-path",
                               artifacts.appendingPathComponent("manifest-default-build").path, "dump-package"],
                               name: "manifest-default", package: package, artifacts: artifacts)
        let flags = try evaluatedLinkerFlags(manifest, sdkPath: sdkPath)
        XCTAssertFalse(flags.isEmpty, "Acceptance must consume Package.swift's evaluated settings")

        // Bounded environment-selection checks, no alternate build or GUI run.
        let developer = try run("/usr/bin/xcode-select", ["-p"], name: "developer-path",
                                package: package, artifacts: artifacts)
        var selectedEnvironment = environment
        selectedEnvironment["SDKROOT"] = sdkPath
        selectedEnvironment["DEVELOPER_DIR"] = environment["DEVELOPER_DIR"] ??
            developer.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedSDK = try run("/usr/bin/xcrun",
                                 ["--sdk", sdkPath, "--show-sdk-path"],
                                 name: "explicit-sdk-path", package: package, artifacts: artifacts,
                                 environment: selectedEnvironment)
        XCTAssertEqual(selectedSDK.status, 0)
        let selectedSDKPath = selectedSDK.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let overridden = try run("/usr/bin/xcrun", ["swift", "package", "--scratch-path",
                                 artifacts.appendingPathComponent("manifest-explicit-build").path, "dump-package"],
                                 name: "manifest-explicit-sdk-developer", package: package,
                                 artifacts: artifacts, environment: selectedEnvironment)
        if overridden.status == 0 {
            _ = try evaluatedLinkerFlags(overridden, sdkPath: selectedSDKPath)
        } else {
            XCTFail("The documented SDKROOT/DEVELOPER_DIR selection must evaluate; see manifest-explicit-sdk-developer.log")
        }
        for key in ["SDKROOT", "DEVELOPER_DIR"] {
            var invalid = environment
            invalid[key] = artifacts.appendingPathComponent("absent-\(key)-\(UUID().uuidString)").path
            let rejected = try run("/usr/bin/xcrun", ["swift", "package", "--scratch-path",
                                   artifacts.appendingPathComponent("manifest-invalid-\(key)-build").path, "dump-package"],
                                   name: "manifest-invalid-\(key)", package: package,
                                   artifacts: artifacts, environment: invalid)
            XCTAssertNotEqual(rejected.status, 0, "\(key) must fail closed rather than silently select another SDK")
        }

        // Guard normally linked products, not a manually repaired probe.
        var products: [(String, URL, String?)] = [
            ("app-debug", build.appendingPathComponent("CopilotAgentsMonitoring"), "13.0"),
            ("test-app", build.appendingPathComponent("AppPresentationTests.xctest/Contents/MacOS/AppPresentationTests"), nil),
            ("test-core", build.appendingPathComponent("CAMCoreTests.xctest/Contents/MacOS/CAMCoreTests"), nil),
        ]
        let release = build.deletingLastPathComponent().appendingPathComponent("Release/CopilotAgentsMonitoring")
        if FileManager.default.fileExists(atPath: release.path) {
            products.append(("app-release", release, "13.0"))
        }
        for (name, binary, minimum) in products {
            try checkBuildVersion(binary, minimum: minimum, sdkVersion: sdkVersion,
                                  name: name, package: package, artifacts: artifacts)
            try checkActualLinkTask(binary, expectedFlags: flags, build: build, name: name, artifacts: artifacts)
        }
        let compiled = artifacts.appendingPathComponent("probe-compiled")
        var arguments = ["swiftc", "-parse-as-library", "-Onone", "-target", "arm64-apple-macos13.0",
                         "-sdk", sdkPath, "-I", build.path]
        // Read from the evaluated production manifest and require the same
        // arguments in normal app/test link tasks. No hand-coded SDK repair.
        arguments += flags
        for file in ["Views/Format.swift", "Views/TokenFormat.swift", "Views/Theme.swift",
                     "Views/TokensDetailView.swift", "PanelTabs.swift", "PresentationPreferences.swift"] {
            arguments.append(package.appendingPathComponent("Sources/CopilotAgentsMonitoring/\(file)").path)
        }
        arguments += [generated.path, headerFile.path, sharedFile.path, scheduleFile.path,
                      build.appendingPathComponent("libCAMCore.a").path, "-lsqlite3", "-o", compiled.path]
        let compile = try run("/usr/bin/xcrun", arguments, name: "compile",
                              package: package, artifacts: artifacts)
        XCTAssertEqual(compile.status, 0, "Full production cards must compile")
        guard compile.status == 0 else { return }
        try checkBuildVersion(compiled, minimum: "13.0", sdkVersion: sdkVersion,
                              name: "probe-compiled-metadata", package: package, artifacts: artifacts)
        // POSITIVE ACCEPTANCE: execute the compiler output directly. Never
        // modify/sign/patch this binary after linking.
        let positive = try run(compiled.path, ["normal-production-link"], name: "positive-checks",
                               package: package, artifacts: artifacts)
        XCTAssertEqual(positive.status, 0, "Normally linked native sizing failed; see \(artifacts.path)")
        let positiveSummary = try summary(positive.output)
        XCTAssertEqual(positiveSummary["passed"] as? Int, 6)
        XCTAssertEqual(positiveSummary["failed"] as? Int, 0)

        // Opt-in diagnostic only: a separate SDK13 copy must reproduce the
        // original failure. It is not the positive acceptance build path.
        if environment["CAM_TOKEN_POPOVER_SDK13_CONTROL"] == "1" {
            let binary = artifacts.appendingPathComponent("negative-sdk13")
            let patch = try run("/usr/bin/xcrun",
                                ["vtool", "-set-build-version", "macos", "13.0", "13.0",
                                 "-replace", "-output", binary.path, compiled.path],
                                name: "negative-sdk13-patch", package: package, artifacts: artifacts)
            XCTAssertEqual(patch.status, 0)
            guard patch.status == 0 else { return }
            let sign = try run("/usr/bin/codesign", ["--force", "--sign", "-", binary.path],
                               name: "negative-sdk13-sign", package: package, artifacts: artifacts)
            XCTAssertEqual(sign.status, 0)
            guard sign.status == 0 else { return }
            try checkBuildVersion(binary, minimum: "13.0", sdkVersion: "13.0",
                                  name: "negative-sdk13-metadata", package: package, artifacts: artifacts)
            let negative = try run(binary.path, ["negative-sdk13"], name: "negative-sdk13-checks",
                                   package: package, artifacts: artifacts)
            XCTAssertEqual(negative.status, 1, "The SDK13 control must fail on actual sizing")
            let negativeSummary = try summary(negative.output)
            let measurements = try XCTUnwrap(negativeSummary["measurements"] as? [String: [String: Any]])
            for name in ["production-daily-if-let", "production-chart-positioned-1pt"] {
                let values = try XCTUnwrap(measurements[name])
                let height = try XCTUnwrap(values["height"] as? Double)
                let idealHeight = try XCTUnwrap(values["idealHeight"] as? Double)
                XCTAssertGreaterThan(height - idealHeight, 40, "Control must reproduce the original excessive height: \(name)")
            }
        }
    }

    private func requireSwiftbuildLayout(_ build: URL) throws {
        guard build.deletingLastPathComponent().lastPathComponent == "Products" else {
            throw XCTSkip(
                "Rendered popover probe requires SwiftPM's swiftbuild Products/<configuration> layout " +
                "(CAMCore.swiftmodule, libCAMCore.a, and XCBuildData); native/other layout unsupported: \(build.path). " +
                "Run swift build --build-system swiftbuild --product CopilotAgentsMonitoring, then " +
                "swift test --build-system swiftbuild --filter TokenPopoverRenderedSizeTests. " +
                "This skip is not rendering acceptance."
            )
        }
    }

    private func evaluatedLinkerFlags(
        _ result: (status: Int32, output: String), sdkPath: String
    ) throws -> [String] {
        XCTAssertEqual(result.status, 0, "The SDK-resolving manifest must evaluate")
        let data = try XCTUnwrap(result.output.data(using: .utf8))
        let package = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let targets = try XCTUnwrap(package["targets"] as? [[String: Any]])
        var executableFlags: [String] = []
        for name in ["CopilotAgentsMonitoring", "CAMCoreTests", "AppPresentationTests"] {
            let target = try XCTUnwrap(targets.first { $0["name"] as? String == name })
            let settings = target["settings"] as? [[String: Any]] ?? []
            let flags = settings.filter { $0["tool"] as? String == "linker" }.flatMap { setting -> [String] in
                let kind = setting["kind"] as? [String: Any]
                let unsafe = kind?["unsafeFlags"] as? [String: Any]
                return unsafe?["_0"] as? [String] ?? []
            }
            XCTAssertTrue(flags.contains("-isysroot"), "\(name) must forward a Darwin SDK sysroot")
            XCTAssertTrue(flags.contains(sdkPath), "\(name) must use the selected SDK, not a hardcoded version")
            if name == "CopilotAgentsMonitoring" { executableFlags = flags }
            else { XCTAssertEqual(flags, executableFlags, "\(name) must use the executable's SDK settings") }
        }
        return executableFlags
    }

    private func checkBuildVersion(
        _ binary: URL, minimum: String?, sdkVersion: String, name: String, package: URL, artifacts: URL
    ) throws {
        let metadata = try run("/usr/bin/xcrun", ["vtool", "-show-build", binary.path],
                               name: name, package: package, artifacts: artifacts)
        XCTAssertEqual(metadata.status, 0)
        let fields = metadata.output.split(whereSeparator: \.isWhitespace).map(String.init)
        func value(_ key: String) -> String? {
            guard let index = fields.firstIndex(of: key), index + 1 < fields.count else { return nil }
            return fields[index + 1]
        }
        func normalized(_ version: String?) -> [Int] {
            var parts = (version ?? "").split(separator: ".").compactMap { Int($0) }
            while parts.last == 0 { parts.removeLast() }
            return parts
        }
        if let minimum { XCTAssertEqual(normalized(value("minos")), normalized(minimum), name) }
        XCTAssertEqual(normalized(value("sdk")), normalized(sdkVersion), "\(name) must be linked against the selected SDK")
    }

    private func checkActualLinkTask(
        _ binary: URL, expectedFlags: [String], build: URL, name: String, artifacts: URL
    ) throws {
        let database = build.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Intermediates.noindex/XCBuildData")
        let directories = try FileManager.default.contentsOfDirectory(
            at: database, includingPropertiesForKeys: [.contentModificationDateKey]
        ).filter { $0.pathExtension == "xcbuilddata" }.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >
            ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        let expectedOutput = binary.resolvingSymlinksInPath().path
        for directory in directories {
            let manifest = directory.appendingPathComponent("manifest.json")
            let data = try Data(contentsOf: manifest)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let commands = json["commands"] as? [String: [String: Any]] ?? [:]
            for command in commands.values {
                guard let args = command["args"] as? [String],
                      let outputIndex = args.firstIndex(of: "-o"), outputIndex + 1 < args.count,
                      URL(fileURLWithPath: args[outputIndex + 1]).resolvingSymlinksInPath().path == expectedOutput
                else { continue }
                let containsFlags = !expectedFlags.isEmpty && args.indices.contains { index in
                    index + expectedFlags.count <= args.count &&
                        Array(args[index..<(index + expectedFlags.count)]) == expectedFlags
                }
                XCTAssertTrue(containsFlags, "\(name)'s actual link task must consume the evaluated Package.swift SDK flags")
                try JSONSerialization.data(withJSONObject: [
                    "manifest": manifest.path, "arguments": args, "binary": expectedOutput,
                ], options: [.prettyPrinted, .sortedKeys])
                    .write(to: artifacts.appendingPathComponent("\(name)-actual-link-task.json"))
                return
            }
        }
        XCTFail("No normal link task found for \(name)")
    }

    private func summary(_ output: String) throws -> [String: Any] {
        let prefix = "TOKEN_PROBE_SUMMARY "
        let line = try XCTUnwrap(output.split(separator: "\n").first { $0.hasPrefix(prefix) })
        let data = Data(line.dropFirst(prefix.count).utf8)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func run(
        _ executable: String, _ arguments: [String], name: String, package: URL, artifacts: URL,
        environment: [String: String]? = nil
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = package
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let raw = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try raw.write(to: artifacts.appendingPathComponent("\(name).log"))
        var command: [String: Any] = [
            "executable": executable, "arguments": arguments,
            "workingDirectory": package.path, "exitStatus": process.terminationStatus,
        ]
        if let environment {
            command["selectionEnvironment"] = environment.filter {
                ["SDKROOT", "DEVELOPER_DIR"].contains($0.key)
            }
        }
        try JSONSerialization.data(withJSONObject: command, options: [.prettyPrinted, .sortedKeys])
            .write(to: artifacts.appendingPathComponent("\(name).command.json"))
        print("TOKEN_PROBE_COMMAND \(name) exit=\(process.terminationStatus)")
        FileHandle.standardOutput.write(raw)
        return (process.terminationStatus, String(decoding: raw, as: UTF8.self))
    }
}
