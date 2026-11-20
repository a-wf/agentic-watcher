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
    /// Companion life (Frequent with wandering on): the visible rest before
    /// the first and between life moments (after a walk or an Idle life),
    /// seconds. Replaces `pause`/`initialPause` in that mode.
    var companionPause: ClosedRange<Double> = 6...10
    /// Companion life: chance that an opportunity walks rather than plays
    /// the Idle life (one draw in 0...1 per opportunity; walk below it).
    /// Non-finite values use 0.5; others are clamped to 0...1.
    var companionWalkChance: Double = 0.5

    static let standard = FloatingPetRoamConfiguration()
}

/// What one companion-life opportunity chose (one random draw each).
enum FloatingPetLifeChoice: Equatable {
    /// A short walk near home (directional rows while it moves).
    case walk
    /// The existing resting Idle life (`PetVisualRhythm.startAmbientLife`).
    case idle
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
        /// Companion life chose the Idle life: no walking until the caller
        /// reports its end (`endLife`), which starts the next rest.
        case living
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

    /// The next `step` at `now` would end the rest and take a decision (a
    /// walk, or in companion mode one walk/Idle draw). False on the first
    /// step after start/resume, which only records time.
    func isOpportunityDue(at now: Date) -> Bool {
        guard lastStep != nil, case .resting(let until?) = phase else { return false }
        return now >= until
    }

    /// Clears the last step's direction before a stationary decision step,
    /// keeping offset, phase and step time.
    mutating func stand() {
        locomotion = nil
    }

    /// Companion mode: an Idle life is already playing at an opportunity
    /// (no new draw); the next rest starts at its end (`endLife`).
    mutating func holdForLife() {
        phase = .living
    }

    /// Companion mode: the Idle life ended, was refused or was cleared;
    /// rests for `companionPause` before the next opportunity. Only from
    /// `living`.
    mutating func endLife(
        now: Date, configuration: FloatingPetRoamConfiguration = .standard,
        random: (ClosedRange<Double>) -> Double
    ) {
        guard phase == .living else { return }
        phase = .resting(until: now.addingTimeInterval(Self.pick(configuration.companionPause, random)))
    }

    /// One movement tick at `now` within `range` (from `offsetRange`).
    /// `random` returns a value in the given range (injected for tests;
    /// out-of-range or non-finite results are clamped).
    ///
    /// `companion` (Frequent with wandering on): rests use `companionPause`,
    /// and each ended rest is one opportunity with exactly one draw: below
    /// `companionWalkChance` it walks (when there is room), otherwise it
    /// enters `living` and returns `.idle` for the caller to start the Idle
    /// life. Returns the choice only on the step that took it.
    @discardableResult
    mutating func step(
        now: Date, range: ClosedRange<CGFloat>,
        configuration: FloatingPetRoamConfiguration = .standard,
        companion: Bool = false,
        random: (ClosedRange<Double>) -> Double
    ) -> FloatingPetLifeChoice? {
        let previous = lastStep
        lastStep = now
        locomotion = nil
        guard range.lowerBound.isFinite, range.upperBound.isFinite else { return nil }
        if !range.contains(offset) {
            // Only reachable if the caller did not reset after a geometry
            // change; settle inside and rest rather than walk from outside.
            offset = min(max(offset, range.lowerBound), range.upperBound)
            phase = .resting(until: nil)
        }
        func rest(_ duration: ClosedRange<Double>) -> Phase {
            .resting(until: now.addingTimeInterval(Self.pick(duration, random)))
        }
        let pause = companion ? configuration.companionPause : configuration.pause
        let initialPause = companion ? configuration.companionPause : configuration.initialPause
        guard let previous else {
            // First step after start/resume only records time.
            if case .resting(nil) = phase { phase = rest(initialPause) }
            return nil
        }
        let elapsed = min(max(now.timeIntervalSince(previous), 0), configuration.maximumStep)
        switch phase {
        case .living:
            // Left companion mode during an Idle life: rest as usual.
            if !companion { phase = rest(pause) }
            return nil
        case .resting(let until):
            guard let until else {
                phase = rest(initialPause)
                return nil
            }
            guard now >= until else { return nil }
            guard companion else {
                if let target = Self.target(from: offset, in: range, minimumWalk: configuration.minimumWalk, random: random) {
                    phase = .walking(target: target)
                } else {
                    phase = rest(pause)
                }
                return nil
            }
            // One draw per opportunity, before any destination is sampled;
            // no room to walk falls back to the Idle life.
            if Self.pick(0...1, random) < Self.walkChance(configuration),
               let target = Self.target(from: offset, in: range, minimumWalk: configuration.minimumWalk, random: random) {
                phase = .walking(target: target)
                return .walk
            }
            phase = .living
            return .idle
        case .walking(let rawTarget):
            let target = min(max(rawTarget, range.lowerBound), range.upperBound)
            let distance = target - offset
            let stride = configuration.speed * CGFloat(elapsed)
            guard stride.isFinite, stride > 0 else { return nil }
            if abs(distance) <= stride {
                offset = target
                phase = rest(pause)
            } else {
                offset += distance < 0 ? -stride : stride
            }
            if distance != 0 { locomotion = distance < 0 ? .left : .right }
            return nil
        }
    }

    private static func walkChance(_ configuration: FloatingPetRoamConfiguration) -> Double {
        let chance = configuration.companionWalkChance
        guard chance.isFinite else { return 0.5 }
        return min(max(chance, 0), 1)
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
