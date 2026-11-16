// swift-tools-version:5.9
//
// M1 feasibility prototype (bounded, in-memory, single process).
// This is NOT the M3 menu-bar MVP and does not satisfy the PLAN.md M1 gate on
// its own. See docs/m1-prototype-evidence.md for scope and unverified conditions.
//
// No networking, credentials, database, IPC, daemon, or CLI. No third-party
// dependencies.

import PackageDescription

let package = Package(
    name: "CAMM1Prototype",
    platforms: [
        // MenuBarExtra requires macOS 13. This is a prototype floor, not a
        // final platform decision.
        .macOS(.v13)
    ],
    products: [
        .library(name: "M1PrototypeCore", targets: ["M1PrototypeCore"]),
        .executable(name: "M1PrototypeMenuBar", targets: ["M1PrototypeMenuBar"])
    ],
    targets: [
        // Foundation-only core: bounded source guard, parser, and minimal
        // in-memory snapshot. Kept free of SwiftUI so it can be exercised by a
        // test target added separately.
        .target(name: "M1PrototypeCore"),
        // SwiftUI MenuBarExtra front end. Renders snapshots only; never parses.
        .executableTarget(
            name: "M1PrototypeMenuBar",
            dependencies: ["M1PrototypeCore"]
        ),
        .testTarget(
            name: "M1PrototypeCoreTests",
            dependencies: ["M1PrototypeCore"]
        )
    ]
)
