// swift-tools-version:5.9
//
// Agentic Watcher — first production slice.
//
// Swift-only, single process: the SwiftUI menu-bar app embeds the collector
// (architecture-proposal.md option L2). No credentials, hooks, telemetry
// export, IPC, daemon, or CLI. Besides the approved Copilot roots, the
// collector may read one optional local input: bounded, private metadata files
// in the app's own data directory (`NativeFeed/`) written by the Copilot CLI
// observer extension in `integrations/copilot-extension/` (never launched or
// contacted by the app; plain files, no socket or server; see
// Sources/CAMCore/Pets/PetNativeFeed.swift). A packaged app bundles that
// extension's files and copies them, locally and without running them, into
// the Copilot CLI's user extension folder (once; explicit update/remove;
// existing or changed copies are never touched; placement leaves Copilot
// settings, trust and launch approval with the user; see
// Sources/CAMCore/Pets/CopilotObserverDeployment.swift). The one exception to
// "never writes Copilot configuration" is the explicit, consent-gated
// "Enable Observer Support…" action: after a native confirmation naming the
// file and keys, a narrow byte edit sets `experimental` and
// `extensions.enabled` to true in that Copilot folder's existing
// settings.json, preserving everything else (no backup, no creation; read-only
// readiness checks otherwise; see Sources/CAMCore/Pets/CopilotObserverSettings.swift).
// The native Settings window shows a localized Getting Started & Help guide
// (no second model or collector). Networking has two narrow manual exceptions: a single
// HTTPS GET of the public models.dev price catalog, only when the user presses
// "Refresh" on the Tokens tab's fallback-prices card (no automatic, startup or
// background requests; no session/model IDs, prompts or usage data are sent; see
// Sources/CAMCore/Pricing/ModelPricingService.swift), and the public GitHub release
// listing only on Settings' "Check for Updates" press (no automatic requests or
// asset downloads; see Sources/CAMCore/Updates/ReleaseUpdates.swift).
// The optional pet panel adds one more manual-only exception: after explicit
// "Look Up" / "Download & Add" presses, the fixed Petdex manifest and one approved
// pet ZIP (exact hosts, bounded; see Sources/CAMCore/Pets/PetdexRemote.swift).
// The optional, off-by-default pet expression accents choose one engine on the
// Pet page: Apple Intelligence (Apple's on-device SystemLanguageModel only,
// macOS 26+, weak-linked FoundationModels), the integrated Qwen model, or -- only
// for existing users until their first explicit choice -- the legacy local
// Ollama server on the loopback address only (http://127.0.0.1:11434/api/generate;
// see Sources/CAMCore/Pets/OllamaExpressionClient.swift). The integrated engine
// adds one more manual-only network exception: after explicit, informed consent,
// one GET of the pinned Qwen GGUF from huggingface.co, following only the exact
// verified CDN path (bounded, hashed, isolated session; see
// Sources/CAMCore/Pets/LocalModels/). Its llama.cpp runtime is a pinned, verified
// prebuilt framework that a developer build may embed (scripts/embed-llama-runtime.sh);
// it is never linked: `CLlamaBridge` loads only the exact private framework path
// inside the app bundle at run time, so a build without it, and macOS 13.0-13.2,
// simply show the engine as unavailable. No third-party code
// dependencies at build time: only Apple system frameworks/libraries (Foundation,
// Darwin, CryptoKit, CoreServices/FSEvents, SQLite3, SwiftUI, AppKit, Security;
// Compression and ImageIO for pet ZIP/spritesheet validation; FoundationModels,
// weak). The optional llama.cpp framework is a run-time-only, packaging-verified
// artifact (ThirdParty/llama-runtime.pin); ordinary builds and tests never need it.
//
// Tests: `Tests/CAMCoreTests` and the headless app-presentation checks in
// `Tests/AppPresentationTests` (synthetic fixtures only); run with `swift test`.

import Foundation
import PackageDescription

// Swift's link driver can forward -sdk to Clang as --sysroot. On Darwin,
// Clang reads SDKSettings.json for the linked SDK version from -isysroot
// (or SDKROOT), not --sysroot; without it, LC_BUILD_VERSION.sdk falls back
// to the deployment minimum. That changes SwiftUI's native popover sizing
// on newer macOS even when the executable's machine code is identical.
// Supply the actual selected SDK to Clang, without changing the deployment
// target or rewriting the executable after linking.
let macOSSDKLinkerSettings: [LinkerSetting] = {
    #if os(macOS)
    let selectedSDK = Context.environment["SDKROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? "macosx"
    let resolver = Process()
    resolver.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    resolver.arguments = ["--sdk", selectedSDK, "--show-sdk-path"]
    resolver.environment = Context.environment
    let output = Pipe()
    resolver.standardOutput = output
    do {
        try resolver.run()
    } catch {
        fatalError("Cannot resolve the selected macOS SDK with xcrun: \(error)")
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    resolver.waitUntilExit()
    guard resolver.terminationStatus == 0,
          let sdkPath = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          sdkPath.hasPrefix("/") else {
        fatalError("Cannot resolve macOS SDK \(selectedSDK). Select Xcode with xcode-select/DEVELOPER_DIR or set SDKROOT.")
    }
    return [.unsafeFlags([
        "-Xclang-linker", "-isysroot", "-Xclang-linker", sdkPath
    ], .when(platforms: [.macOS]))]
    #else
    return []
    #endif
}()

let package = Package(
    name: "CopilotAgentsMonitoring",
    platforms: [
        // The SwiftUI front end targets macOS 13. Minimum supported OS for release is
        // still an open decision (see README "Release-distribution unknowns").
        .macOS(.v13)
    ],
    products: [
        .library(name: "CAMCore", targets: ["CAMCore"]),
        .executable(name: "CopilotAgentsMonitoring", targets: ["CopilotAgentsMonitoring"])
    ],
    targets: [
        // Foundation-only collector core: path guard, discovery, bounded
        // incremental reader, candidate adapters, aggregate store, snapshot,
        // fallback pricing (bundled table, user-triggered catalog refresh).
        .target(
            name: "CAMCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // AppKit status item/popover with SwiftUI content. Renders snapshots only; never parses
        // or opens source files.
        // Tiny C bridge to the optional, privately bundled llama.cpp runtime:
        // exact-path dlopen + a pinned ABI subset (no llama.cpp source, headers
        // or binary in the repository; nothing is linked).
        .target(
            name: "CLlamaBridge"
        ),
        .executableTarget(
            name: "CopilotAgentsMonitoring",
            dependencies: ["CAMCore", "CLlamaBridge"],
            linkerSettings: macOSSDKLinkerSettings
        ),
        .testTarget(
            name: "CAMCoreTests",
            dependencies: ["CAMCore"],
            linkerSettings: macOSSDKLinkerSettings
        ),
        // Headless app-presentation checks (pet controller, floating pet,
        // multi-ZIP import, read failures); no rendered UI or GUI host.
        .testTarget(
            name: "AppPresentationTests",
            dependencies: ["CopilotAgentsMonitoring", "CAMCore"],
            linkerSettings: macOSSDKLinkerSettings
        )
    ]
)
