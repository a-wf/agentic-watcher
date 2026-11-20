// swift-tools-version:5.9
//
// Agentic Watcher — first production slice.
//
// Swift-only, single process: the SwiftUI menu-bar app embeds the collector
// (architecture-proposal.md option L2). No credentials, hooks, telemetry
// export, IPC, daemon, or CLI. Networking has two narrow manual exceptions: a single
// HTTPS GET of the public models.dev price catalog, only when the user presses
// "Refresh" on the Tokens tab's fallback-prices card (no automatic, startup or
// background requests; no session/model IDs, prompts or usage data are sent; see
// Sources/CAMCore/Pricing/ModelPricingService.swift), and the public GitHub release
// listing only on Settings' "Check for Updates" press (no automatic requests or
// asset downloads; see Sources/CAMCore/Updates/ReleaseUpdates.swift).
// The optional pet panel adds one more manual-only exception: after explicit
// "Look Up" / "Download & Add" presses, the fixed Petdex manifest and one approved
// pet ZIP (exact hosts, bounded; see Sources/CAMCore/Pets/PetdexRemote.swift).
// The optional, off-by-default pet expression accents may send one bounded,
// category-only request to a local Ollama server on the loopback address only
// (http://127.0.0.1:11434/api/generate; no other host, proxy, cookie, cache or
// redirect; see Sources/CAMCore/Pets/OllamaExpressionClient.swift).
// Process execution has one
// narrow, opt-in exception: the optional RTK diagnostics card runs a user-approved
// `rtk gain --all --format json` once per explicit "Refresh RTK" press (no shell,
// minimal environment, bounded; see Sources/CAMCore/Diagnostics/). No third-party code
// dependencies: only Apple system frameworks/libraries (Foundation, Darwin, CryptoKit,
// CoreServices/FSEvents, SQLite3, SwiftUI, AppKit; Compression and ImageIO for
// pet ZIP/spritesheet validation).
//
// Tests: `Tests/CAMCoreTests` and the headless app-presentation checks in
// `Tests/AppPresentationTests` (synthetic fixtures only); run with `swift test`.

import PackageDescription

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
        .executableTarget(
            name: "CopilotAgentsMonitoring",
            dependencies: ["CAMCore"]
        ),
        .testTarget(
            name: "CAMCoreTests",
            dependencies: ["CAMCore"]
        ),
        // Headless app-presentation checks (pet controller, floating pet,
        // multi-ZIP import, read failures); no rendered UI or GUI host.
        .testTarget(
            name: "AppPresentationTests",
            dependencies: ["CopilotAgentsMonitoring", "CAMCore"]
        )
    ]
)
