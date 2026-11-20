import Foundation

/// Presentation only: never changes factual activity, health or roaming eligibility.
/// Each surface consumes live tokens even when it cannot animate; nothing is queued.
public struct PetVisualRhythm: Sendable {
    public static let cooldown: TimeInterval = 15

    private var detector = PetTransitionDetector()
    private var lastAcknowledgedAt: Date?
    public private(set) var acknowledgment: PetVisualAcknowledgment?

    public init() {}

    /// Ongoing work/openings/completion text does not imply perpetual movement.
    /// Keep health (and any intentional locomotive rows) independent of calm rest.
    public static func restState(for factualState: PetAnimationState) -> PetAnimationState {
        switch factualState {
        case .running, .waving, .jumping: return .idle
        default: return factualState
        }
    }

    public mutating func suspend() {
        acknowledgment = nil
    }

    /// Call once with `canAnimate: false` when a surface appears, before allowing
    /// subsequent snapshots to play. This consumes the visible snapshot as a
    /// baseline, including events that arrived while the surface was absent.
    public mutating func observe(
        _ snapshot: PetExpressionSnapshot?, factualState: PetAnimationState,
        completionReactions: Bool, canAnimate: Bool, now: Date
    ) {
        let events = snapshot.map {
            detector.observe($0, completionReactions: completionReactions)
        } ?? []
        let age = snapshot.map { now.timeIntervalSince($0.generatedAt) }
        guard canAnimate, factualState != .waiting, factualState != .failed,
              let snapshot, !snapshot.frame.ingestionPaused, !snapshot.backfillInProgress,
              let age, age >= 0, age <= PetTransitionDetector.freshness else {
            suspend()
            return
        }
        if let acknowledgment,
           acknowledgment.state(at: now) == nil
            || (!completionReactions && acknowledgment.row == .jumping) {
            suspend()
        }
        // Events during a cue/cooldown are already consumed above: no chaining,
        // retries, delayed playback or extending the current cycle.
        guard acknowledgment == nil,
              lastAcknowledgedAt.map({ now.timeIntervalSince($0) >= Self.cooldown }) ?? true,
              let event = PetTransitionDetector.mostSignificant(events) else { return }
        let row: PetAnimationState
        switch event {
        case .subagentCompleted: row = .jumping
        case .workStarted, .workAdded, .subagentActive: row = .running
        case .sessionOpened: row = .waving
        }
        acknowledgment = PetVisualAcknowledgment(row: row, startedAt: now)
        lastAcknowledgedAt = now
    }
}

/// Exactly one canonical atlas cycle, timed from acceptance, not wall-clock phase.
/// The existing SwiftUI animation timeline resolves expiry without a native timer.
public struct PetVisualAcknowledgment: Sendable, Equatable {
    public let row: PetAnimationState
    public let startedAt: Date

    public init(row: PetAnimationState, startedAt: Date) {
        self.row = row
        self.startedAt = startedAt
    }

    public var duration: TimeInterval { Double(row.loopMilliseconds) / 1_000 }

    public func state(at now: Date) -> PetAnimationState? {
        let elapsed = now.timeIntervalSince(startedAt)
        return elapsed >= 0 && elapsed < duration ? row : nil
    }

    public func frameIndex(at now: Date) -> Int {
        let elapsed = now.timeIntervalSince(startedAt)
        guard elapsed.isFinite, elapsed > 0 else { return 0 }
        return min(Int(min(elapsed / duration, 1) * Double(row.frameCount)), row.frameCount - 1)
    }
}
