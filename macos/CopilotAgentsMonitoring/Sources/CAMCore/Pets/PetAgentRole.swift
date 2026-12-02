import Foundation

// Anonymous agent-type categories and the local-model reaction contract.
//
// Source of a role (the only one): a *live* sub-agent `subagent.started`
// record (see `PetLiveEvents.swift`) whose top-level `agentId` is a
// well-formed identifier and whose `data.toolCallId` (the spawning `task`
// call, i.e. the invocation this agent instance was assigned to; documented
// S3 field, rule J1 in docs/collector-contract.md) is present. Its
// `data.agentName` (documented S3 field naming the agent *type*, not the
// task) is compared, as an exact string, to the fixed list below; it is
// never stored, logged, hashed or sent. Anything else — another name, a
// missing/non-string name, a missing link — is `other` (other/unknown).
// `agentDisplayName`, `agentDescription` (an agent-definition description,
// never its assignment), prompts, tool arguments and every free-text field
// are never read for this. No substring, case folding or inference.
//
// The category is a *type* of helper that started; it says nothing about
// how long it works or whether anyone waits. How long it runs comes only
// from that same actor's own records (`PetActivity.swift`): while it is a
// working actor its pose (`PetActivityPose`) loops. `planTest` is shown with
// the Waiting row as a calm Plan/Test activity posture, never as a wait for
// the user.

/// Anonymous agent-type category of a verified live sub-agent start.
public enum PetAgentRole: String, Sendable, CaseIterable, Equatable {
    /// Exactly `reviewer` or `test-reviewer`.
    case review
    /// Exactly `tester` or `planner`.
    case planTest = "plan_test"
    /// Any other or missing name, or an unlinked start (other/unknown).
    case other

    /// The exact, case-sensitive agent names recognised. Nothing else maps
    /// to `review` or `planTest`.
    public static let exactNames: [String: PetAgentRole] = [
        "reviewer": .review,
        "test-reviewer": .review,
        "tester": .planTest,
        "planner": .planTest
    ]

    /// Exact-match classification of an `agentName` value (any JSON value).
    /// The input is compared and dropped; only the category leaves.
    public static func classify(agentName value: Any?) -> PetAgentRole {
        guard let name = value as? String, name.utf8.count <= 64 else { return .other }
        return exactNames[name] ?? .other
    }

    /// Short fixed label for the activity log (no agent name).
    public var label: String {
        switch self {
        case .review: return "review"
        case .planTest: return "plan/test"
        case .other: return "other/unknown"
        }
    }
}

/// Continuous pose of a working actor (exact role mapping only): reviewer
/// and test-reviewer → Review; planner and tester → Plan/Test (a calm
/// activity posture on the Waiting row, never "waiting for you"); the root
/// and every other or unknown sub-agent → Work.
public enum PetActivityPose: String, Sendable, CaseIterable, Equatable, Hashable {
    case work
    case review
    case planTest = "plan_test"

    public init(role: PetAgentRole) {
        switch role {
        case .review: self = .review
        case .planTest: self = .planTest
        case .other: self = .work
        }
    }

    /// Shown when several actors work at once: Review, then Plan/Test, then Work.
    public static let precedence: [PetActivityPose] = [.review, .planTest, .work]

    /// The verified row it loops.
    public var row: PetAnimationState {
        switch self {
        case .work: return .running
        case .review: return .review
        case .planTest: return .waiting
        }
    }

    public var label: String {
        switch self {
        case .work: return "Work"
        case .review: return "Review"
        case .planTest: return "Plan/Test"
        }
    }

    public var headline: String {
        switch self {
        case .work: return "Working"
        case .review: return "Reviewing"
        case .planTest: return "Planning or testing"
        }
    }
}

/// Sprite animations a local model may choose (a closed list; each maps to
/// one verified row). Never a status, position or event.
public enum PetModelAnimation: String, Sendable, CaseIterable, Equatable {
    /// Keep the current pose (no model animation).
    case none
    /// Busy pose (Running row), for verified work.
    case work
    /// Reviewing pose (Review row), only for a `review`-type helper start.
    case review
    /// Calm posture (Waiting row), only for a `plan_test`-type helper start.
    /// A posture, never a claim that anyone or anything is waiting.
    case wait
    /// Small hop (Jumping row), only for a verified sub-agent completion.
    case jump

    /// The verified row it plays (nil for `none`).
    public var row: PetAnimationState? {
        switch self {
        case .none: return nil
        case .work: return .running
        case .review: return .review
        case .wait: return .waiting
        case .jump: return .jumping
        }
    }

    var meaning: String {
        switch self {
        case .none: return "keep pose"
        case .work: return "busy pose"
        case .review: return "reviewing pose"
        case .wait: return "calm posture"
        case .jump: return "small hop"
        }
    }
}

/// What one model request is about: a category and, for a sub-agent start,
/// its anonymous agent type. Defines the closed lists the model may pick from.
public struct PetExpressionQuery: Sendable, Equatable {
    public let event: PetExpressionEvent
    /// Only for `subagent_active` (nil otherwise).
    public let agentRole: PetAgentRole?

    public init(event: PetExpressionEvent, agentRole: PetAgentRole? = nil) {
        self.event = event
        self.agentRole = event == .subagentActive ? (agentRole ?? .other) : nil
    }

    public var allowedExpressions: [PetExpression] { event.allowedExpressions }

    /// Animations allowed for this category (`none` always). Review only
    /// for a `review` start, Wait only for a `plan_test` start, Jump only for
    /// a verified completion; a session opening allows none. Waving is
    /// never offered: it is only a spontaneous gesture of the pet itself.
    public var allowedAnimations: [PetModelAnimation] {
        switch event {
        case .subagentCompleted: return [.none, .jump]
        case .workStarted, .workAdded: return [.none, .work]
        case .subagentActive:
            switch agentRole ?? .other {
            case .review: return [.none, .review, .work]
            case .planTest: return [.none, .wait, .work]
            case .other: return [.none, .work]
            }
        case .sessionOpened: return [.none]
        }
    }

    /// The existing pose that matches this anonymous context, for pairing
    /// with a Focus accent whose answer names no animation: Review for a
    /// `review` start, Wait for a `plan_test` start, Work for verified work
    /// or any other start. Deterministic and only ever one of
    /// `allowedAnimations`; nil when the context has none (a completion, a
    /// session opening). Never infers a role or adds a meaning.
    public var contextualAnimation: PetModelAnimation? {
        let preferred: PetModelAnimation
        switch event {
        case .workStarted, .workAdded: preferred = .work
        case .subagentActive:
            switch agentRole ?? .other {
            case .review: preferred = .review
            case .planTest: preferred = .wait
            case .other: preferred = .work
            }
        case .subagentCompleted, .sessionOpened: return nil
        }
        return allowedAnimations.contains(preferred) ? preferred : nil
    }
}

/// A validated model answer: an accent and an optional animation.
public struct PetExpressionChoice: Sendable, Equatable {
    public let expression: PetExpression
    public let animation: PetModelAnimation

    public init(expression: PetExpression, animation: PetModelAnimation = .none) {
        self.expression = expression
        self.animation = animation
    }

    /// Adds nothing (no accent, no animation).
    public var isEmpty: Bool { expression == .none && animation == .none }
}
