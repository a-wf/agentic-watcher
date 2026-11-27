import CAMCore
import CoreGraphics
import Foundation

// Pure, AppKit-free roaming rules for the optional floating pet. Roaming is
// a transient 2D offset from the pet's home frame (default corner or
// dragged anchor): walks go in any direction — left/right, up/down and the
// diagonals — at one constant speed per walk (1×, 1.5× or 2× the baseline,
// drawn once) along a straight line, lasting at least the user's shortest
// walk duration, within a bounded
// neighbourhood of home that stays inside the display's visible area (the
// whole panel). It is never persisted and never changes the home.
// `FloatingPetCoordinator` drives it from its own injected movement tick
// and decides when it may run; tests can step it directly.

/// Conservative defaults: a slow walk within a short distance of home,
/// with long rests in between.
///
/// Walk planning (see `FloatingPetRoamState.step`): each walk first takes
/// the baseline draws at `speed` within the baseline neighbourhood
/// (`halfRange`/`verticalHalfRange`), which give its baseline duration
/// (distance ÷ `speed`). That duration is kept, raised to
/// `minimumWalkDuration` when shorter. One speed multiplier is then drawn
/// (`speedMultipliers`, equal likelihood) and the pet covers proportionally
/// more ground in the same time, inside the larger roaming neighbourhood
/// (`roamingHalfRange`/`roamingVerticalHalfRange`, the half ranges times
/// the largest multiplier) and the display. A walk always moves at exactly
/// its reported multiplier and for its whole planned duration: where the
/// drawn speed has no room for that duration, another direction, then a
/// lower multiplier is used (the duration is never shortened).
struct FloatingPetRoamConfiguration: Equatable {
    /// Baseline walking speed (1×), points per second.
    var speed: CGFloat = 16
    /// Baseline farthest horizontal distance from home either way, points
    /// (the actual roaming range is `roamingHalfRange`).
    var halfRange: CGFloat = 120
    /// Baseline farthest vertical distance from home either way, points (0:
    /// walks stay horizontal, exactly as before 2D walking; the actual
    /// roaming range is `roamingVerticalHalfRange`).
    var verticalHalfRange: CGFloat = 80
    /// Shortest baseline walk worth taking, points.
    var minimumWalk: CGFloat = 24
    /// Speed multipliers of `speed`, one drawn per walk with equal
    /// likelihood (no draw for a single value) and kept for the whole walk,
    /// across pauses. Non-finite or non-positive values are ignored, values
    /// below 1 count as 1; none left means 1×.
    var speedMultipliers: [CGFloat] = [1, 1.5, 2]
    /// Shortest planned walk duration, seconds: a shorter baseline walk is
    /// stretched to it (the user's "Shortest walk" setting, applied by the
    /// coordinator). Non-finite or negative values mean no minimum. A walk
    /// is only taken where the display leaves room for it at 1× or faster.
    var minimumWalkDuration: TimeInterval = FloatingPetWalkDuration.standard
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
    /// Spontaneous gestures after a finished walk (desktop pet only; only
    /// where resting life is on, Moderate/Frequent). Each has its own
    /// shortest gap, sampled once per gap, seconds; never a completion and
    /// never a request for attention.
    /// Hop (Jumping row).
    var gestureGap: ClosedRange<Double> = 90...180
    /// Wave (Waving row).
    var waveGap: ClosedRange<Double> = 45...90
    /// Shortest time between any two spontaneous gestures, seconds.
    var gestureSpacing: TimeInterval = 20

    static let standard = FloatingPetRoamConfiguration()

    /// The usable multipliers (see `speedMultipliers`), never empty.
    var validSpeedMultipliers: [CGFloat] {
        let valid = speedMultipliers.filter { $0.isFinite && $0 > 0 }.map { max($0, 1) }
        return valid.isEmpty ? [1] : valid
    }

    /// The largest usable multiplier (at least 1).
    var maximumSpeedMultiplier: CGFloat { validSpeedMultipliers.max() ?? 1 }

    /// Actual farthest horizontal distance from home either way, points
    /// (the caller's `offsetRange` half range).
    var roamingHalfRange: CGFloat { halfRange * maximumSpeedMultiplier }

    /// Actual farthest vertical distance from home either way, points (the
    /// caller's `verticalOffsetRange` half range).
    var roamingVerticalHalfRange: CGFloat { verticalHalfRange * maximumSpeedMultiplier }

    /// `minimumWalkDuration` as used (0 when not a finite positive value).
    var validMinimumWalkDuration: TimeInterval {
        minimumWalkDuration.isFinite && minimumWalkDuration > 0 ? minimumWalkDuration : 0
    }
}

/// Bounds of the user's "Shortest walk" setting, seconds.
enum FloatingPetWalkDuration {
    static let range: ClosedRange<TimeInterval> = 2...10
    static let standard: TimeInterval = 3
    static let step: TimeInterval = 1
}

/// What one companion-life opportunity chose (one random draw each).
enum FloatingPetLifeChoice: Equatable {
    /// A short walk near home (directional rows while it moves).
    case walk
    /// The existing resting Idle life (`PetVisualRhythm.startAmbientLife`).
    case idle
}

/// Facing of the last step (the sprite has left/right run rows only; a
/// vertical walk keeps the facing of its horizontal part, or the previous
/// one when it has none — no up/down rows are invented).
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
        /// Horizontal target; the vertical one is `verticalTarget`.
        case walking(target: CGFloat)
        /// Companion life chose the Idle life: no walking until the caller
        /// reports its end (`endLife`), which starts the next rest.
        case living
    }

    /// Horizontal offset from the home frame, points.
    private(set) var offset: CGFloat = 0
    /// Vertical offset from the home frame, points (AppKit: up is positive).
    private(set) var verticalOffset: CGFloat = 0
    /// Vertical target of the current walk (meaningful only while walking).
    private(set) var verticalTarget: CGFloat = 0
    /// Speed of the current walk, points per second: planned once when it
    /// starts (`walkMultiplier` × `speed`) and kept until it ends, across
    /// pauses.
    private(set) var walkSpeed: CGFloat = 0
    /// Multiplier the current walk moves at: the drawn one, or a lower one
    /// when the drawn one had no room (1 before any walk).
    private(set) var walkMultiplier: CGFloat = 1
    /// Planned moving time of the current walk, seconds: the baseline
    /// duration, raised to the minimum (time paused or lost to late ticks
    /// is not counted).
    private(set) var walkDuration: TimeInterval = 0
    /// Facing kept across walks (a purely vertical walk keeps it).
    private(set) var facing: FloatingPetLocomotion = .right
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

    /// Vertical offsets that keep `home` inside `visibleFrame`, at most
    /// `halfRange` either way; `0...0` for unusable geometry or no range.
    static func verticalOffsetRange(home: CGRect, visibleFrame: CGRect, halfRange: CGFloat) -> ClosedRange<CGFloat> {
        guard FloatingPetPlacement.isUsable(home), FloatingPetPlacement.fits(home.size, in: visibleFrame),
              halfRange.isFinite, halfRange > 0 else { return 0...0 }
        let lower = max(visibleFrame.minY - home.minY, -halfRange)
        let upper = min(visibleFrame.maxY - home.maxY, halfRange)
        guard lower <= 0, upper >= 0 else { return 0...0 }
        return lower...upper
    }

    /// Both offsets lie inside their ranges.
    func isInside(_ range: ClosedRange<CGFloat>, vertical: ClosedRange<CGFloat>) -> Bool {
        range.contains(offset) && vertical.contains(verticalOffset)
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
    ///
    /// `verticalRange` (from `verticalOffsetRange`; default `0...0`) enables
    /// 2D walks: a destination is a direction (any angle: cardinal, diagonal
    /// or in between) and a baseline distance of at least `minimumWalk`;
    /// the walk is then planned once (see `beginWalk` and `plan`): its
    /// duration is the baseline one (distance ÷ `speed`), raised to
    /// `minimumWalkDuration`, and it moves in a straight line at one of the
    /// multipliers of `speed` (each step's norm is at most that speed ×
    /// `maximumStep`). Ranges are the roaming ranges
    /// (`roamingHalfRange`). With no vertical room it walks horizontally.
    @discardableResult
    mutating func step(
        now: Date, range: ClosedRange<CGFloat>,
        verticalRange: ClosedRange<CGFloat> = 0...0,
        configuration: FloatingPetRoamConfiguration = .standard,
        companion: Bool = false,
        random: (ClosedRange<Double>) -> Double
    ) -> FloatingPetLifeChoice? {
        let previous = lastStep
        lastStep = now
        locomotion = nil
        guard range.lowerBound.isFinite, range.upperBound.isFinite,
              verticalRange.lowerBound.isFinite, verticalRange.upperBound.isFinite else { return nil }
        if !range.contains(offset) || !verticalRange.contains(verticalOffset) {
            // Only reachable if the caller did not reset after a geometry
            // change; settle inside and rest rather than walk from outside.
            offset = min(max(offset, range.lowerBound), range.upperBound)
            verticalOffset = min(max(verticalOffset, verticalRange.lowerBound), verticalRange.upperBound)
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
                if beginWalk(range: range, verticalRange: verticalRange, configuration: configuration, random: random) {
                    return nil
                }
                phase = rest(pause)
                return nil
            }
            // One draw per opportunity, before any destination is sampled;
            // no room to walk falls back to the Idle life.
            if Self.pick(0...1, random) < Self.walkChance(configuration),
               beginWalk(range: range, verticalRange: verticalRange, configuration: configuration, random: random) {
                return .walk
            }
            phase = .living
            return .idle
        case .walking(let rawTarget):
            let target = min(max(rawTarget, range.lowerBound), range.upperBound)
            let targetY = min(max(verticalTarget, verticalRange.lowerBound), verticalRange.upperBound)
            let dx = target - offset, dy = targetY - verticalOffset
            let distance = (dx * dx + dy * dy).squareRoot()
            // The walk's own planned speed (never re-drawn mid-walk).
            let speed = walkSpeed.isFinite && walkSpeed > 0 ? walkSpeed : configuration.speed
            let stride = speed * CGFloat(elapsed)
            guard stride.isFinite, stride > 0, distance.isFinite else { return nil }
            if distance <= stride {
                offset = target
                verticalOffset = targetY
                phase = rest(pause)
            } else {
                // Constant speed along the straight line (norm = stride).
                offset += dx / distance * stride
                verticalOffset += dy / distance * stride
            }
            if distance != 0 {
                // Facing follows the horizontal part; a (nearly) vertical
                // walk keeps the last facing (no up/down rows exist).
                if abs(dx) > Self.facingThreshold { facing = dx < 0 ? .left : .right }
                locomotion = facing
            }
            return nil
        }
    }

    /// Horizontal remainder below which a step does not change the facing.
    static let facingThreshold: CGFloat = 0.01

    /// Plans a walk and enters `walking`; false when there is no viable
    /// room (nothing changes then; the caller rests or, in companion mode,
    /// plays the Idle life as before).
    ///
    /// Draw order (all from `random`): with vertical room, one direction
    /// (0...2π); the first viable ray of that one and its opposite gets one
    /// baseline distance draw; otherwise (or without vertical room) the
    /// horizontal-only rule (`target`, one draw). Then one multiplier draw
    /// (only with several multipliers). Nothing is re-drawn during the walk.
    /// That first viable ray (or side) and its baseline distance fix the
    /// walk's duration; `plan` then fits the drawn speed (see there).
    ///
    /// Baseline distances are drawn exactly as before the speeds existed:
    /// in the baseline neighbourhood (`halfRange`/`verticalHalfRange`) and
    /// the display. Farther from home than that (only after a faster walk),
    /// the neighbourhood is scaled just to contain the pet and its room is
    /// divided by that scale, so baseline durations never exceed the old
    /// longest ones and outward rays have no room (the pet drifts back).
    ///
    /// A ray (or side) is viable with at least `minimumWalk` of baseline
    /// room and, in the roaming ranges, room for a walk of
    /// `minimumWalkDuration` at `speed` (1×); a ray without it is skipped
    /// like one without room, so a walk never leaves the ranges.
    private mutating func beginWalk(
        range: ClosedRange<CGFloat>, verticalRange: ClosedRange<CGFloat>,
        configuration: FloatingPetRoamConfiguration, random: (ClosedRange<Double>) -> Double
    ) -> Bool {
        let walk = max(configuration.minimumWalk, 0)
        let base = configuration.speed
        // Roaming room a walk of the minimum duration needs at 1×.
        let needed = base.isFinite && base > 0 ? base * CGFloat(configuration.validMinimumWalkDuration) : 0
        let origin = CGPoint(x: offset, y: verticalOffset)
        let neighbourhood = Self.baselineNeighbourhood(
            origin: origin, range: range, verticalRange: verticalRange, configuration: configuration
        )
        if verticalRange.lowerBound < verticalRange.upperBound {
            let angle = Self.pick(0...(2 * Double.pi), random)
            let rays = [angle, angle + Double.pi].map { direction -> Ray in
                let ux = CGFloat(cos(direction)), uy = CGFloat(sin(direction))
                return Ray(ux: ux, uy: uy, room: Self.room(
                    from: origin, ux: ux, uy: uy, range: range, verticalRange: verticalRange
                ))
            }
            for (index, ray) in rays.enumerated() {
                let baselineRoom = Self.room(
                    from: origin, ux: ray.ux, uy: ray.uy,
                    range: neighbourhood.range, verticalRange: neighbourhood.verticalRange
                ) / neighbourhood.scale
                let budget = min(baselineRoom, ray.room)
                guard budget >= walk, budget > 0, ray.room >= needed else { continue }
                let length = CGFloat(Self.pick(Double(walk)...Double(budget), random))
                // Alternatives for the drawn speed: the opposite ray, then
                // horizontally (its own side first; usually the most room).
                let leftRoom = max(offset - range.lowerBound, 0), rightRoom = max(range.upperBound - offset, 0)
                let left = Ray(ux: -1, uy: 0, room: leftRoom), right = Ray(ux: 1, uy: 0, room: rightRoom)
                let sides = ray.ux < 0 ? [left, right] : [right, left]
                plan(
                    length: length, rays: [ray, rays[1 - index]] + sides,
                    range: range, verticalRange: verticalRange, configuration: configuration, random: random
                )
                return true
            }
        }
        // Horizontal-only: the old rule on the baseline range, a side
        // without room for the minimum duration closed.
        let leftRoom = max(offset - range.lowerBound, 0), rightRoom = max(range.upperBound - offset, 0)
        let leftViable = leftRoom >= needed, rightViable = rightRoom >= needed
        let leftBudget = leftViable
            ? min(max(offset - neighbourhood.range.lowerBound, 0) / neighbourhood.scale, leftRoom) : 0
        let rightBudget = rightViable
            ? min(max(neighbourhood.range.upperBound - offset, 0) / neighbourhood.scale, rightRoom) : 0
        guard leftViable || rightViable,
              let target = Self.target(
                from: offset, in: (offset - leftBudget)...(offset + rightBudget),
                minimumWalk: configuration.minimumWalk, random: random
              ) else { return false }
        // A zero-length draw (only with `minimumWalk` 0) goes to a viable side.
        let ux: CGFloat = target < offset ? -1 : target > offset ? 1 : (rightViable ? 1 : -1)
        guard ux < 0 ? leftViable : rightViable else { return false }
        let left = Ray(ux: -1, uy: 0, room: leftRoom), right = Ray(ux: 1, uy: 0, room: rightRoom)
        plan(
            length: abs(target - offset), rays: ux < 0 ? [left, right] : [right, left],
            range: range, verticalRange: verticalRange, configuration: configuration, random: random
        )
        return true
    }

    /// A unit direction from the pet and its room in the roaming ranges.
    private struct Ray {
        let ux: CGFloat
        let uy: CGFloat
        let room: CGFloat
    }

    /// Enters `walking` for a baseline walk of `length` whose first ray,
    /// `rays[0]`, was drawn and is viable (room for `length` and for the
    /// minimum duration at 1×); the other rays are alternatives in order.
    ///
    /// Duration: the baseline one (`length` ÷ `speed`), raised to
    /// `minimumWalkDuration` — never shortened. One multiplier draw, then,
    /// for each multiplier from the drawn one down through the smaller
    /// valid ones, that speed for the whole duration along the first ray
    /// with room for it (the drawn ray first, so the walk is unchanged when
    /// it fits; then the alternatives in order). A speed without room on
    /// any ray is downgraded, never fitted by shortening the walk. 1× along
    /// the drawn ray always fits (it was accepted with room for the full
    /// duration at 1×), and is the last resort also when 1× is not among
    /// the multipliers. The walk moves at exactly the multiplier it reports
    /// (`walkMultiplier` × `speed`), never leaves the ranges and is never
    /// skipped here; the plan is fixed for the whole walk.
    private mutating func plan(
        length: CGFloat, rays: [Ray],
        range: ClosedRange<CGFloat>, verticalRange: ClosedRange<CGFloat>,
        configuration: FloatingPetRoamConfiguration, random: (ClosedRange<Double>) -> Double
    ) {
        let base = configuration.speed
        let drawn = Self.speedMultiplier(configuration, random)
        guard let first = rays.first else { return }
        guard base.isFinite, base > 0 else {
            // Unusable speed: the old behaviour (the baseline distance; no movement).
            enterWalk(ray: first, distance: length, duration: 0, multiplier: drawn, speed: base,
                      range: range, verticalRange: verticalRange)
            return
        }
        let duration = max(Double(length / base), configuration.validMinimumWalkDuration)
        func fits(_ distance: CGFloat, _ room: CGFloat) -> Bool {
            distance <= room + max(room, 1) * 1e-9
        }
        let multipliers = [drawn] + configuration.validSpeedMultipliers
            .filter { $0 < drawn }.sorted(by: >)
        for multiplier in multipliers {
            let speed = multiplier * base
            let distance = speed * CGFloat(duration)
            if let ray = rays.first(where: { fits(distance, $0.room) }) {
                enterWalk(ray: ray, distance: min(distance, ray.room), duration: duration, multiplier: multiplier,
                          speed: speed, range: range, verticalRange: verticalRange)
                return
            }
        }
        // Only when no valid multiplier is 1× (custom configurations): the
        // drawn ray always has room for 1× over the full duration.
        enterWalk(ray: first, distance: min(base * CGFloat(duration), first.room), duration: duration,
                  multiplier: 1, speed: base, range: range, verticalRange: verticalRange)
    }

    /// Enters `walking` along `ray` for `distance` (within its room).
    private mutating func enterWalk(
        ray: Ray, distance: CGFloat, duration: TimeInterval, multiplier: CGFloat, speed: CGFloat,
        range: ClosedRange<CGFloat>, verticalRange: ClosedRange<CGFloat>
    ) {
        let x = min(max(offset + ray.ux * distance, range.lowerBound), range.upperBound)
        let y = min(max(verticalOffset + ray.uy * distance, verticalRange.lowerBound), verticalRange.upperBound)
        phase = .walking(target: x)
        verticalTarget = y
        walkMultiplier = multiplier
        walkDuration = duration
        walkSpeed = speed
    }

    /// One multiplier of `validSpeedMultipliers`, equally likely (one draw
    /// in 0...1; none when there is a single one).
    static func speedMultiplier(
        _ configuration: FloatingPetRoamConfiguration, _ random: (ClosedRange<Double>) -> Double
    ) -> CGFloat {
        let choices = configuration.validSpeedMultipliers
        guard choices.count > 1 else { return choices.first ?? 1 }
        let index = Int(pick(0...1, random) * Double(choices.count))
        return choices[min(max(index, 0), choices.count - 1)]
    }

    /// The neighbourhood baseline distances are drawn in: `scale` (≥ 1) is
    /// the smallest factor of the baseline half ranges that contains the
    /// pet (1 within them), with the ranges ±half range × `scale`. An axis
    /// without a usable half range uses the given range.
    static func baselineNeighbourhood(
        origin: CGPoint, range: ClosedRange<CGFloat>, verticalRange: ClosedRange<CGFloat>,
        configuration: FloatingPetRoamConfiguration
    ) -> (scale: CGFloat, range: ClosedRange<CGFloat>, verticalRange: ClosedRange<CGFloat>) {
        let half = configuration.halfRange, verticalHalf = configuration.verticalHalfRange
        let horizontalValid = half.isFinite && half > 0, verticalValid = verticalHalf.isFinite && verticalHalf > 0
        var scale: CGFloat = 1
        if horizontalValid { scale = max(scale, abs(origin.x) / half) }
        if verticalValid { scale = max(scale, abs(origin.y) / verticalHalf) }
        guard scale.isFinite else { return (1, range, verticalRange) }
        return (
            scale,
            horizontalValid ? (-half * scale)...(half * scale) : range,
            verticalValid ? (-verticalHalf * scale)...(verticalHalf * scale) : verticalRange
        )
    }

    /// How far a ray from `origin` in unit direction (`ux`, `uy`) stays in
    /// both ranges (0 when it leaves at once).
    static func room(
        from origin: CGPoint, ux: CGFloat, uy: CGFloat,
        range: ClosedRange<CGFloat>, verticalRange: ClosedRange<CGFloat>
    ) -> CGFloat {
        func limit(_ value: CGFloat, _ unit: CGFloat, _ bounds: ClosedRange<CGFloat>) -> CGFloat {
            guard abs(unit) > 1e-9 else { return .infinity }
            let edge = unit > 0 ? bounds.upperBound : bounds.lowerBound
            return max((edge - value) / unit, 0)
        }
        let room = min(limit(origin.x, ux, range), limit(origin.y, uy, verticalRange))
        return room.isFinite ? room : 0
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

// MARK: - Following the mouse pointer ("Follow mouse cursor")

/// Pure rules for the optional cursor following (off by default; the
/// coordinator decides when it may run and feeds it only the pointer
/// location its existing pointer probe already read, on that probe's tick).
///
/// - A run (`chasing`) starts only on fresh pointer movement: the pointer
///   moved at least `movementThreshold` since the previous sample and lies
///   more than `startGap` from the panel. The first sample after a start,
///   resume or reset is only a baseline, so an old pointer location never
///   makes the pet run; the pet walking away from a still pointer (e.g.
///   wandering) never starts a run either. A sample more than
///   `discontinuity` after the previous one, or before it (sleep, a stalled
///   main thread, a clock change), is likewise only a new baseline: it ends
///   any run without moving, so a still pointer never resumes an old run.
/// - While running, the panel moves its centre straight towards the pointer
///   at `speed` (each step at most `speed × maximumStep`: a late tick, sleep
///   or a clock moving backwards never makes it jump), clamped to the
///   current display's visible area, until it is within `stopGap` of the
///   pointer (panel edge to pointer) or the area's edge stops it. A step is
///   never longer than the gap left above `stopGap` and clamping only
///   shortens it, so following alone never moves the panel under the
///   pointer (it cannot capture or steal a click by itself).
/// - `locomotion` is set only by a step that actually moved (directional
///   run rows; facing follows the horizontal part, as for walks).
/// Continuous: there is no duration limit while following is allowed.
struct FloatingPetFollowState: Equatable {
    /// Running speed, points per second (about 1,000 pt in 8 s).
    static let speed: CGFloat = 120
    /// Longest elapsed time one step may use, seconds.
    static let maximumStep: TimeInterval = 0.1
    /// The pet stops this far from the pointer (panel edge to pointer), points.
    static let stopGap: CGFloat = 24
    /// A new run needs the pointer farther than this from the panel, points.
    static let startGap: CGFloat = 56
    /// Pointer travel between two samples that counts as moving, points.
    static let movementThreshold: CGFloat = 1
    /// Smaller actual movement (held at the visible area's edge) ends the run.
    static let minimumMove: CGFloat = 0.01
    /// Longest gap between two samples that still counts as continuous, seconds.
    static let discontinuity: TimeInterval = 1

    /// The previous sample (nil: the next sample is only a baseline).
    private(set) var previousPointer: CGPoint?
    /// When the previous sample was taken.
    private(set) var previousSampleAt: Date?
    private(set) var chasing = false
    /// Time of the previous running step (nil: the next one only records time).
    private(set) var lastStep: Date?
    /// Facing kept across runs.
    private(set) var facing: FloatingPetLocomotion = .right
    /// Set only by a step that actually moved the panel.
    private(set) var locomotion: FloatingPetLocomotion?

    /// Anything to forget on a pause (a baseline, a run or a moving row).
    var isActive: Bool { previousPointer != nil || chasing || locomotion != nil }

    /// Forgets the baseline and any run (the facing is kept).
    mutating func reset() {
        previousPointer = nil
        previousSampleAt = nil
        chasing = false
        lastStep = nil
        locomotion = nil
    }

    /// Distance from `point` to the nearest point of `frame` (0 inside).
    static func gap(from point: CGPoint, to frame: CGRect) -> CGFloat {
        guard point.x.isFinite, point.y.isFinite else { return .infinity }
        let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
        let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// One sample at `now`: the panel's next frame when it moved (inside
    /// `visibleFrame`), else nil. `frame` is where the panel is now.
    mutating func step(pointer: CGPoint, frame: CGRect, visibleFrame: CGRect, now: Date) -> CGRect? {
        locomotion = nil
        guard pointer.x.isFinite, pointer.y.isFinite, FloatingPetPlacement.isUsable(frame),
              FloatingPetPlacement.fits(frame.size, in: visibleFrame) else {
            reset()
            return nil
        }
        let previous = previousPointer
        let sampleGap = previousSampleAt.map { now.timeIntervalSince($0) }
        previousPointer = pointer
        previousSampleAt = now
        let gap = Self.gap(from: pointer, to: frame)
        guard gap.isFinite else {
            reset()
            return nil
        }
        guard let sampleGap, sampleGap.isFinite, sampleGap >= 0, sampleGap <= Self.discontinuity else {
            // First sample, or one after a discontinuity: only a new baseline.
            chasing = false
            lastStep = nil
            return nil
        }
        guard chasing else {
            guard let previous else { return nil }
            let mx = pointer.x - previous.x, my = pointer.y - previous.y
            guard (mx * mx + my * my).squareRoot() >= Self.movementThreshold, gap > Self.startGap else { return nil }
            // The run starts now; the first step only records time.
            chasing = true
            lastStep = now
            return nil
        }
        let elapsed = lastStep.map { min(max(now.timeIntervalSince($0), 0), Self.maximumStep) } ?? 0
        lastStep = now
        guard gap > Self.stopGap else {
            // Arrived: rest until the pointer moves away again.
            chasing = false
            lastStep = nil
            return nil
        }
        let stride = min(Self.speed * CGFloat(elapsed), gap - Self.stopGap)
        let dx = pointer.x - frame.midX, dy = pointer.y - frame.midY
        let length = (dx * dx + dy * dy).squareRoot()
        guard stride.isFinite, stride > 0, length.isFinite, length > 0 else { return nil }
        guard let next = FloatingPetPlacement.clamp(
            frame.offsetBy(dx: dx / length * stride, dy: dy / length * stride), into: visibleFrame
        ) else {
            reset()
            return nil
        }
        let moveX = next.minX - frame.minX, moveY = next.minY - frame.minY
        guard (moveX * moveX + moveY * moveY).squareRoot() >= Self.minimumMove else {
            // Held at the visible area's edge: no closer place on this display.
            chasing = false
            lastStep = nil
            return nil
        }
        if abs(moveX) > FloatingPetRoamState.facingThreshold { facing = moveX < 0 ? .left : .right }
        locomotion = facing
        return next
    }
}

// MARK: - Drag motion ("picked up → held → put down")

/// Timing and bounds of the purely visual drag motion (injectable through
/// `FloatingPetMotionEnvironment.dragMotion`). It never moves the panel,
/// never touches status, cues, events, rows or placement.
struct FloatingPetDragMotionConfiguration: Equatable {
    /// Pickup squash → straighten, from the moment the press becomes a drag.
    var pickupDuration: TimeInterval = 0.24
    /// On-the-spot landing squash → rebound after release; ends at rest.
    var releaseDuration: TimeInterval = 0.36
    /// Any remaining sway straightens within this time after release.
    var swayFadeDuration: TimeInterval = 0.12
    /// Lag spring: natural frequency (Hz) and damping ratio (underdamped,
    /// clamped to 0.05...0.95), so a stopped hand gives one small settle.
    var swayFrequency: Double = 1.7
    var swayDamping: Double = 0.42
    /// Tilt per point of horizontal lag (radians), before the soft limit.
    var swayPerPoint: Double = 0.0026
    /// Soft limit of the tilt (radians; ±6°): `max · tanh(raw / max)`.
    var maximumSway: Double = 6 * Double.pi / 180
    /// Hard bounds of the lag state (points, points per second): a jump or
    /// flick can never wind the spring up beyond a short settle.
    var maximumLag: Double = 160
    var maximumLagSpeed: Double = 4000
    /// Lag below which the sway counts as settled (points).
    var settleLag: Double = 0.05
    /// Render step of the finite SwiftUI schedule (seconds).
    var frameInterval: TimeInterval = 1.0 / 60

    static let standard = FloatingPetDragMotionConfiguration()
}

/// Pure, AppKit-free drag motion of the floating pet: a brief squash that
/// straightens on an actual pickup, a gentle bounded sway driven only by
/// the panel's own horizontal movement (a damped lag spring that settles
/// once the hand stops), and a short on-the-spot squash/rebound after
/// release that ends exactly at rest. Every value is a function of the
/// injected dates, so the renderer (SwiftUI timeline) and the pointer mask
/// (coordinator probe) evaluate the same transform.
///
/// Geometry is panel-local AppKit coordinates (origin bottom-left, as
/// `FloatingPetOpacityMask.contains`). The transform is contained: the
/// sprite's opaque bounds (or the whole cell) always stay inside the panel,
/// so nothing is clipped and the panel frame never changes.
struct FloatingPetDragMotion: Equatable {
    struct Pose: Equatable {
        var scaleX: CGFloat = 1
        var scaleY: CGFloat = 1
        /// Radians, counter-clockwise in AppKit coordinates.
        var rotation: CGFloat = 0

        static let identity = Pose()

        var isIdentity: Bool {
            abs(scaleX - 1) < 1e-4 && abs(scaleY - 1) < 1e-4 && abs(rotation) < 1e-5
        }
    }

    let configuration: FloatingPetDragMotionConfiguration
    let pickedUpAt: Date
    /// Panel size the motion was made for.
    let size: CGSize
    /// Where the sprite was grabbed (sway pivot), panel-local.
    let grab: CGPoint
    /// Opaque bounds kept inside the panel (only ever grows), panel-local.
    private(set) var contentBounds: CGRect
    private(set) var releasedAt: Date?
    /// Squash in progress at release (the landing starts from it: no jump).
    private var releaseScaleX: CGFloat = 1
    private var releaseScaleY: CGFloat = 1
    /// Last panel `minX` (the "hand").
    private var handX: CGFloat
    /// Lag spring state (body minus hand, points) at `lagDate`.
    private var lag: Double = 0
    private var lagRate: Double = 0
    private var lagDate: Date

    /// Nil for unusable sizes or positions.
    init?(
        pickedUpAt: Date, size: CGSize, grab: CGPoint, handX: CGFloat, contentBounds: CGRect,
        configuration: FloatingPetDragMotionConfiguration = .standard
    ) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              grab.x.isFinite, grab.y.isFinite, handX.isFinite else { return nil }
        self.configuration = configuration
        self.pickedUpAt = pickedUpAt
        self.size = size
        self.grab = grab
        self.handX = handX
        self.lagDate = pickedUpAt
        self.contentBounds = Self.sanitized(contentBounds, size: size)
    }

    // MARK: Input

    /// The panel moved to `x` (its `minX`) at `date`. Only horizontal hand
    /// movement drives the sway; ignored after release.
    mutating func handMoved(to x: CGFloat, at date: Date) {
        guard releasedAt == nil, x.isFinite else { return }
        let at = max(date, lagDate)
        let state = lagState(at: at)
        let delta = Double(x - handX)
        handX = x
        // The body stays where it was in the world: the lag jumps by the
        // hand's step; its rate is unchanged (the hand rests between events).
        lag = Self.clamp(state.lag - delta, configuration.maximumLag)
        lagRate = Self.clamp(state.rate, configuration.maximumLagSpeed)
        lagDate = at
    }

    /// Starts the landing (once). The sway keeps its current tilt and fades.
    mutating func release(at date: Date) {
        guard releasedAt == nil else { return }
        let at = max(date, pickedUpAt)
        let squash = pickupScale(at: at)
        releaseScaleX = squash.x
        releaseScaleY = squash.y
        releasedAt = at
    }

    /// Grows the contained bounds (e.g. the shown row changed).
    mutating func include(contentBounds rect: CGRect) {
        contentBounds = Self.sanitized(contentBounds.union(Self.sanitized(rect, size: size)), size: size)
    }

    // MARK: Output

    /// After this the pose is identity until the next input (a new schedule).
    var endDate: Date {
        if let releasedAt { return releasedAt.addingTimeInterval(max(configuration.releaseDuration, 0)) }
        let pickupEnd = pickedUpAt.addingTimeInterval(max(configuration.pickupDuration, 0))
        return max(pickupEnd, settleDate)
    }

    /// From here the held sway is exactly zero until the next movement.
    private var settleDate: Date {
        lagDate.addingTimeInterval(settleTime())
    }

    /// The landing has fully played (the motion can be dropped).
    func isFinished(at date: Date) -> Bool {
        releasedAt != nil && date >= endDate
    }

    func pose(at date: Date) -> Pose {
        var pose = Pose.identity
        if let releasedAt, date >= releasedAt {
            // Exactly at rest once the landing is over (same date as `endDate`).
            guard date < endDate else { return .identity }
            let elapsed = date.timeIntervalSince(releasedAt)
            let scale = Self.keyframes(
                Self.releaseKeys, start: CGPoint(x: releaseScaleX, y: releaseScaleY),
                progress: Self.progress(elapsed, configuration.releaseDuration)
            )
            pose.scaleX = scale.x
            pose.scaleY = scale.y
            let fade = 1 - Self.smoothstep(Self.progress(elapsed, configuration.swayFadeDuration))
            pose.rotation = sway(at: date) * CGFloat(fade)
        } else {
            let scale = pickupScale(at: date)
            pose.scaleX = scale.x
            pose.scaleY = scale.y
            pose.rotation = sway(at: date)
        }
        return pose
    }

    /// Panel-local AppKit transform of the drawn cell: squash about the
    /// feet (bottom centre of the opaque bounds), tilt about the grab point,
    /// then contained in the panel. Identity at rest.
    func transform(at date: Date) -> CGAffineTransform {
        let pose = self.pose(at: date)
        guard !pose.isIdentity else { return .identity }
        let feet = CGPoint(x: contentBounds.midX, y: contentBounds.minY)
        let squash = Self.about(feet, CGAffineTransform(scaleX: pose.scaleX, y: pose.scaleY))
        let tilt = Self.about(grab, CGAffineTransform(rotationAngle: pose.rotation))
        return Self.contained(
            squash.concatenating(tilt), content: contentBounds, in: CGRect(origin: .zero, size: size)
        )
    }

    /// `transform(at:)` in SwiftUI's top-left coordinates of the same panel
    /// (for `transformEffect`).
    func swiftUITransform(at date: Date) -> CGAffineTransform {
        let transform = self.transform(at: date)
        guard !transform.isIdentity else { return .identity }
        let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height)
        return flip.concatenating(transform).concatenating(flip)
    }

    // MARK: Internals

    private static let pickupKeys: [(t: Double, x: CGFloat, y: CGFloat)] = [
        (0, 1, 1), (0.3, 1.06, 0.92), (0.7, 0.98, 1.03), (1, 1, 1)
    ]
    /// The first key is replaced by the squash in progress at release.
    private static let releaseKeys: [(t: Double, x: CGFloat, y: CGFloat)] = [
        (0, 1, 1), (0.25, 1.07, 0.89), (0.55, 0.97, 1.04), (0.8, 1.01, 0.99), (1, 1, 1)
    ]

    private func pickupScale(at date: Date) -> CGPoint {
        let elapsed = date.timeIntervalSince(pickedUpAt)
        // Exactly straight from the pickup end (same date arithmetic as `endDate`).
        guard elapsed > 0, date < pickedUpAt.addingTimeInterval(max(configuration.pickupDuration, 0)) else {
            return CGPoint(x: 1, y: 1)
        }
        return Self.keyframes(
            Self.pickupKeys, start: CGPoint(x: 1, y: 1),
            progress: Self.progress(elapsed, configuration.pickupDuration)
        )
    }

    /// Soft-limited tilt from the lag: hanging below the grab, the body
    /// trails the hand; standing on it (grab under the middle), it leans back.
    private func sway(at date: Date) -> CGFloat {
        let limit = configuration.maximumSway
        guard limit.isFinite, limit > 0, configuration.swayPerPoint.isFinite else { return 0 }
        let lever: Double = grab.y >= contentBounds.midY ? 1 : -1
        let raw = lever * configuration.swayPerPoint * lagState(at: date).lag
        guard raw.isFinite else { return 0 }
        return CGFloat(limit * tanh(raw / limit))
    }

    private var springConstants: (omega: Double, damping: Double)? {
        let frequency = configuration.swayFrequency, damping = configuration.swayDamping
        guard frequency.isFinite, frequency > 0, damping.isFinite else { return nil }
        return (2 * Double.pi * frequency, min(max(damping, 0.05), 0.95))
    }

    /// Closed-form underdamped spring toward zero lag (the hand at rest).
    /// Exactly zero from the settle time on (`endDate` of a hold), so the
    /// last scheduled frame is the straight rest pose and later movement
    /// starts from a fully settled body (no hidden residual).
    private func lagState(at date: Date) -> (lag: Double, rate: Double) {
        guard let spring = springConstants else { return (0, 0) }
        let omega = spring.omega, zeta = spring.damping
        // Same date arithmetic as `endDate`: equal dates compare exactly.
        guard date < settleDate else { return (0, 0) }
        let t = max(date.timeIntervalSince(lagDate), 0)
        guard t > 0 else { return (lag, lagRate) }
        let alpha = zeta * omega
        let omegaD = omega * (1 - zeta * zeta).squareRoot()
        let a = lag, b = (lagRate + alpha * lag) / omegaD
        let decay = exp(-alpha * t), c = cos(omegaD * t), s = sin(omegaD * t)
        let value = decay * (a * c + b * s)
        let rate = decay * ((b * omegaD - alpha * a) * c - (a * omegaD + alpha * b) * s)
        guard value.isFinite, rate.isFinite else { return (0, 0) }
        return (value, rate)
    }

    /// Time from `lagDate` until the lag envelope is below `settleLag`.
    private func settleTime() -> TimeInterval {
        guard let spring = springConstants else { return 0 }
        let omega = spring.omega, zeta = spring.damping
        let alpha = zeta * omega
        let omegaD = omega * (1 - zeta * zeta).squareRoot()
        let b = (lagRate + alpha * lag) / omegaD
        let amplitude = (lag * lag + b * b).squareRoot()
        let threshold = max(configuration.settleLag, 1e-6)
        guard amplitude.isFinite, amplitude > threshold else { return 0 }
        return log(amplitude / threshold) / alpha
    }

    private static func progress(_ elapsed: TimeInterval, _ duration: TimeInterval) -> Double {
        guard elapsed.isFinite, duration.isFinite, duration > 0 else { return 1 }
        return min(max(elapsed / duration, 0), 1)
    }

    private static func smoothstep(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func keyframes(
        _ keys: [(t: Double, x: CGFloat, y: CGFloat)], start: CGPoint, progress: Double
    ) -> CGPoint {
        guard progress < 1 else { return CGPoint(x: 1, y: 1) }
        var previous = (t: 0.0, x: start.x, y: start.y)
        for key in keys.dropFirst() {
            if progress <= key.t {
                let span = key.t - previous.t
                let f = CGFloat(smoothstep(span > 0 ? (progress - previous.t) / span : 1))
                return CGPoint(x: previous.x + (key.x - previous.x) * f, y: previous.y + (key.y - previous.y) * f)
            }
            previous = key
        }
        return CGPoint(x: 1, y: 1)
    }

    private static func about(_ point: CGPoint, _ transform: CGAffineTransform) -> CGAffineTransform {
        CGAffineTransform(translationX: -point.x, y: -point.y)
            .concatenating(transform)
            .concatenating(CGAffineTransform(translationX: point.x, y: point.y))
    }

    /// Shrinks (per axis, about the transformed centre) and shifts
    /// `transform` so `content` stays inside `bounds`. Pure geometry.
    static func contained(_ transform: CGAffineTransform, content: CGRect, in bounds: CGRect) -> CGAffineTransform {
        var result = transform
        let box = content.applying(result)
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { return .identity }
        let fitX = box.width > bounds.width ? bounds.width / box.width : 1
        let fitY = box.height > bounds.height ? bounds.height / box.height : 1
        if fitX < 1 || fitY < 1 {
            result = result.concatenating(about(CGPoint(x: box.midX, y: box.midY), CGAffineTransform(scaleX: fitX, y: fitY)))
        }
        let fitted = content.applying(result)
        let dx = fitted.minX < bounds.minX ? bounds.minX - fitted.minX
            : fitted.maxX > bounds.maxX ? bounds.maxX - fitted.maxX : 0
        let dy = fitted.minY < bounds.minY ? bounds.minY - fitted.minY
            : fitted.maxY > bounds.maxY ? bounds.maxY - fitted.maxY : 0
        guard dx.isFinite, dy.isFinite else { return .identity }
        return result.concatenating(CGAffineTransform(translationX: dx, y: dy))
    }

    private static func clamp(_ value: Double, _ limit: Double) -> Double {
        guard value.isFinite else { return 0 }
        let bound = limit.isFinite ? abs(limit) : 0
        return min(max(value, -bound), bound)
    }

    /// Finite, non-empty and inside the panel; else the whole panel.
    private static func sanitized(_ rect: CGRect, size: CGSize) -> CGRect {
        let panel = CGRect(origin: .zero, size: size)
        guard !rect.isNull, !rect.isInfinite, rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite else { return panel }
        let inside = rect.standardized.intersection(panel)
        guard !inside.isNull, inside.width > 0, inside.height > 0 else { return panel }
        return inside
    }
}
