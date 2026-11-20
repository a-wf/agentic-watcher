import Foundation

// Petdex-compatible sprite atlas contract.
//
// The geometry (192 x 208 px cells, 8 columns, 9 rows for version 1 and 11
// rows for version 2) and the nine animation rows below (row, frame count,
// whole-loop duration) are interoperability data taken from the public
// Petdex project (`src/lib/sprite-atlas.ts`, `src/lib/pet-states.ts`;
// MIT License, Copyright (c) 2026 Crafter Station — see
// THIRD_PARTY_NOTICES.md). No Petdex source code or artwork is included.
// Version 2 atlases have two extra rows whose meaning is not part of the
// verified contract; they are validated as geometry and never animated.

/// Declared/detected atlas layout version.
public enum PetAtlasVersion: Int, Sendable, Codable, CaseIterable {
    case v1 = 1
    case v2 = 2

    public var rows: Int {
        switch self {
        case .v1: return 9
        case .v2: return 11
        }
    }

    /// Canonical pixel size (`columns * cellWidth` x `rows * cellHeight`):
    /// 1536 x 1872 (v1) or 1536 x 2288 (v2).
    public var canonicalWidth: Int { PetAtlas.columns * PetAtlas.cellWidth }
    public var canonicalHeight: Int { rows * PetAtlas.cellHeight }
}

public enum PetAtlas {
    public static let columns = 8
    public static let cellWidth = 192
    public static let cellHeight = 208
    /// Largest accepted source pixel count, checked from image properties
    /// before any full decode: the canonical version 2 atlas (1536 x 2288).
    public static let maxSourcePixels = 1536 * 2288

    /// Layout for a source image of `width` x `height` pixels: exactly the
    /// canonical size, or a uniformly downscaled atlas whose rows and columns
    /// still fall on integer pixel boundaries (normalized to canonical cells
    /// on import). Larger or irregular images are refused.
    public static func detect(width: Int, height: Int) -> PetAtlasVersion? {
        guard width > 0, height > 0, width <= columns * cellWidth,
              height <= PetAtlasVersion.v2.canonicalHeight,
              width * height <= maxSourcePixels else { return nil }
        for version in PetAtlasVersion.allCases {
            guard width % columns == 0, height % version.rows == 0 else { continue }
            // Same aspect ratio as the canonical atlas (no distortion).
            if width * version.canonicalHeight == height * version.canonicalWidth { return version }
        }
        return nil
    }
}

/// The nine verified Petdex animation rows. No other state is animated.
public enum PetAnimationState: String, Sendable, CaseIterable, Codable {
    case idle
    case runningRight = "running-right"
    case runningLeft = "running-left"
    case waving
    case jumping
    case failed
    case waiting
    case running
    case review

    public var row: Int {
        switch self {
        case .idle: return 0
        case .runningRight: return 1
        case .runningLeft: return 2
        case .waving: return 3
        case .jumping: return 4
        case .failed: return 5
        case .waiting: return 6
        case .running: return 7
        case .review: return 8
        }
    }

    public var frameCount: Int {
        switch self {
        case .idle: return 6
        case .runningRight, .runningLeft: return 8
        case .waving: return 4
        case .jumping: return 5
        case .failed: return 8
        case .waiting: return 6
        case .running: return 6
        case .review: return 6
        }
    }

    /// Whole-loop duration in milliseconds.
    public var loopMilliseconds: Int {
        switch self {
        case .idle: return 1100
        case .runningRight, .runningLeft: return 1060
        case .waving: return 700
        case .jumping: return 840
        case .failed: return 1220
        case .waiting: return 1010
        case .running: return 820
        case .review: return 1030
        }
    }

    public var displayName: String {
        switch self {
        case .idle: return "Idle"
        case .runningRight: return "Run right"
        case .runningLeft: return "Run left"
        case .waving: return "Waving"
        case .jumping: return "Jumping"
        case .failed: return "Failed"
        case .waiting: return "Waiting"
        case .running: return "Running"
        case .review: return "Review"
        }
    }

    /// Frame index (column) to show `elapsed` seconds into the loop. Frames
    /// share the loop equally; negative or non-finite input shows frame 0.
    public func frameIndex(elapsed: TimeInterval) -> Int {
        guard elapsed.isFinite, elapsed > 0 else { return 0 }
        let loop = Double(loopMilliseconds) / 1_000
        let position = elapsed.truncatingRemainder(dividingBy: loop)
        let index = Int((position / loop) * Double(frameCount))
        return min(max(index, 0), frameCount - 1)
    }
}
