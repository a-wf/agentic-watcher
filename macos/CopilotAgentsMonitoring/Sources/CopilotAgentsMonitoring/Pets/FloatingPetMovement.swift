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
