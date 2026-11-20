import CAMCore
import CoreGraphics
import Foundation

// Pure, AppKit-free roaming rules for the optional floating pet. Roaming is
// a transient horizontal offset from the pet's home frame (default corner
// or dragged anchor); it is never persisted and never changes the home.
// `FloatingPetCoordinator` drives it from its own injected movement tick
// and decides when it may run; tests can step it directly.

/// Conservative defaults: a slow walk within a short distance of home,
/// with long rests in between.
struct FloatingPetRoamConfiguration: Equatable {
    /// Walking speed, points per second.
    var speed: CGFloat = 16
    /// Farthest distance from home either way, points.
    var halfRange: CGFloat = 120
    /// Shortest walk worth taking, points.
    var minimumWalk: CGFloat = 24
    /// Rest after each walk, seconds.
    var pause: ClosedRange<Double> = 6...15
    /// Rest before the first walk after starting or a reset, seconds.
    var initialPause: ClosedRange<Double> = 3...8
    /// Longest elapsed time one step may use: a late tick (sleep, busy main
    /// thread) never makes the pet jump to catch up.
    var maximumStep: TimeInterval = 0.2

    static let standard = FloatingPetRoamConfiguration()
}

/// Actual horizontal locomotion during the last step.
enum FloatingPetLocomotion: Equatable {
    case left
    case right

    /// Directional rows only; `running` remains the Copilot status.
    var animationState: PetAnimationState {
        switch self {
        case .left: return .runningLeft
        case .right: return .runningRight
        }
    }
}

struct FloatingPetRoamState: Equatable {
    enum Phase: Equatable {
        /// Resting; `until` is chosen on the first step (nil before).
        case resting(until: Date?)
        case walking(target: CGFloat)
    }

    /// Horizontal offset from the home frame, points.
    private(set) var offset: CGFloat = 0
    private(set) var phase: Phase = .resting(until: nil)
    /// Set only by a step that actually moved the pet.
    private(set) var locomotion: FloatingPetLocomotion?
    /// Time of the previous step while running; nil after start/pause.
    private(set) var lastStep: Date?

    /// Offsets that keep `home` inside `visibleFrame`, at most `halfRange`
    /// either way. Always contains 0 for valid input; `0...0` for unusable
    /// geometry (no movement).
    static func offsetRange(home: CGRect, visibleFrame: CGRect, halfRange: CGFloat) -> ClosedRange<CGFloat> {
        guard FloatingPetPlacement.isUsable(home), FloatingPetPlacement.fits(home.size, in: visibleFrame),
              halfRange.isFinite, halfRange > 0 else { return 0...0 }
        let lower = max(visibleFrame.minX - home.minX, -halfRange)
        let upper = min(visibleFrame.maxX - home.maxX, halfRange)
        guard lower <= 0, upper >= 0 else { return 0...0 }
        return lower...upper
    }

    /// Stops locomotion and forgets the step time, keeping the offset and
    /// phase: the next step after resuming only records time (no jump).
    mutating func pause() {
        lastStep = nil
        locomotion = nil
    }

    /// Back to home, resting (home or geometry changed, or hidden).
    mutating func reset() {
        self = FloatingPetRoamState()
    }

    /// One movement tick at `now` within `range` (from `offsetRange`).
    /// `random` returns a value in the given range (injected for tests;
    /// out-of-range or non-finite results are clamped).
    mutating func step(
        now: Date, range: ClosedRange<CGFloat>,
        configuration: FloatingPetRoamConfiguration = .standard,
        random: (ClosedRange<Double>) -> Double
    ) {
        let previous = lastStep
        lastStep = now
        locomotion = nil
        guard range.lowerBound.isFinite, range.upperBound.isFinite else { return }
        if !range.contains(offset) {
            // Only reachable if the caller did not reset after a geometry
            // change; settle inside and rest rather than walk from outside.
            offset = min(max(offset, range.lowerBound), range.upperBound)
            phase = .resting(until: nil)
        }
        func rest(_ duration: ClosedRange<Double>) -> Phase {
            .resting(until: now.addingTimeInterval(Self.pick(duration, random)))
        }
        guard let previous else {
            // First step after start/resume only records time.
            if case .resting(nil) = phase { phase = rest(configuration.initialPause) }
            return
        }
        let elapsed = min(max(now.timeIntervalSince(previous), 0), configuration.maximumStep)
        switch phase {
        case .resting(let until):
            guard let until else {
                phase = rest(configuration.initialPause)
                return
            }
            guard now >= until else { return }
            if let target = Self.target(from: offset, in: range, minimumWalk: configuration.minimumWalk, random: random) {
                phase = .walking(target: target)
            } else {
                phase = rest(configuration.pause)
            }
        case .walking(let rawTarget):
            let target = min(max(rawTarget, range.lowerBound), range.upperBound)
            let distance = target - offset
            let stride = configuration.speed * CGFloat(elapsed)
            guard stride.isFinite, stride > 0 else { return }
            if abs(distance) <= stride {
                offset = target
                phase = rest(configuration.pause)
            } else {
                offset += distance < 0 ? -stride : stride
            }
            if distance != 0 { locomotion = distance < 0 ? .left : .right }
        }
    }

    /// A destination at least `minimumWalk` away within `range`, or nil
    /// when there is no such room.
    static func target(
        from offset: CGFloat, in range: ClosedRange<CGFloat>, minimumWalk: CGFloat,
        random: (ClosedRange<Double>) -> Double
    ) -> CGFloat? {
        let walk = max(minimumWalk, 0)
        let leftLength = max(offset - walk - range.lowerBound, 0)
        let rightLength = max(range.upperBound - (offset + walk), 0)
        let leftOpen = offset - walk >= range.lowerBound
        let rightOpen = offset + walk <= range.upperBound
        guard leftOpen || rightOpen else { return nil }
        let total = Double(leftLength + rightLength)
        guard total > 0 else {
            // Exactly `walk` of room on one side.
            return leftOpen ? offset - walk : offset + walk
        }
        let choice = CGFloat(pick(0...total, random))
        if leftOpen, choice <= leftLength { return range.lowerBound + choice }
        guard rightOpen else { return range.lowerBound + min(choice, leftLength) }
        return offset + walk + max(choice - (leftOpen ? leftLength : 0), 0)
    }

    private static func pick(_ range: ClosedRange<Double>, _ random: (ClosedRange<Double>) -> Double) -> Double {
        let value = random(range)
        guard value.isFinite else { return range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}
