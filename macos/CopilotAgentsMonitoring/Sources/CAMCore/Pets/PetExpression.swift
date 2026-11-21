import Foundation

// Pet expressions: an optional, local-model choice of a tiny nonverbal
// accent (a bob or a small system symbol) when the watcher observes a
// reaction-worthy transition. It refines, never replaces, the pet's factual
// status row and the completion acknowledgment, which are always shown
// first and without the model.
//
// Inputs are only the anonymous pet frames the collector already publishes:
// the session states (for a coarse status) and `liveEvents`, the ordered
// categories the collector derives from committed *live* slices only (see
// `PetLiveEvents.swift`: same live proof as completion reactions; history,
// backfill, first reads of any log, rewrites, rediscovery and rolled-back
// slices never produce one). No log, event, prompt, name, ID, path or
// project text is read or sent; the model sees only categories.
//
// A snapshot's new events are the live events with a token above the last
// one seen (the first snapshot after enabling, and any snapshot while
// ingestion is paused or a backfill is pending, only advance that baseline).
// `subagent_completed` counts only when the user enabled completion
// reactions. The most significant new event triggers a request; all new
// events, in collector order, extend the ephemeral timeline.
// Never derived: completion from idle or expiry, a root turn end, errors,
// requests for input, permissions, review roles, project meaning.

/// Reaction-worthy transition categories (the only facts sent to the model).
public enum PetExpressionEvent: String, Sendable, CaseIterable, Equatable {
    case subagentCompleted = "subagent_completed"
    case workStarted = "work_started"
    case workAdded = "work_added"
    case subagentActive = "subagent_active"
    case sessionOpened = "session_opened"

    /// Expressions the model may choose for this event (`none` always).
    public var allowedExpressions: [PetExpression] {
        switch self {
        case .subagentCompleted: return [.none, .nod, .sparkle]
        case .workStarted: return [.none, .nod, .focus, .spark]
        case .workAdded: return [.none, .nod, .spark]
        case .subagentActive: return [.none, .nod, .focus]
        case .sessionOpened: return [.none, .nod]
        }
    }
}

/// Nonverbal accents. `none` means no embellishment (the factual status
/// and any acknowledgment still show).
public enum PetExpression: String, Sendable, CaseIterable, Equatable {
    case none
    /// A small acknowledging bob.
    case nod
    /// Settling in to concentrate (small scope symbol).
    case focus
    /// An energetic burst (small bolt symbol).
    case spark
    /// A small celebration (sparkles symbol and a bob).
    case sparkle

    var meaning: String {
        switch self {
        case .none: return "no accent"
        case .nod: return "small acknowledging bob"
        case .focus: return "settling in to concentrate"
        case .spark: return "energetic burst"
        case .sparkle: return "small celebration"
        }
    }
}

/// Coarse current status category for the prompt.
public enum PetExpressionStatus: String, Sendable, Equatable {
    case working
    case opened
    case quiet
}

/// What the expression rules need from one snapshot.
public struct PetExpressionSnapshot: Sendable, Equatable {
    public let frame: PetActivityFrame
    public let generatedAt: Date
    public let backfillInProgress: Bool

    public init(frame: PetActivityFrame, generatedAt: Date, backfillInProgress: Bool) {
        self.frame = frame
        self.generatedAt = generatedAt
        self.backfillInProgress = backfillInProgress
    }
}

/// Coarse status of one frame (prompt context only).
struct PetActivityDigest: Equatable {
    var working = 0
    var opened = 0

    init() {}

    init(frame: PetActivityFrame, now: Date) {
        for session in frame.sessions {
            switch session.state(now: now) {
            case .working: working += 1
            case .opened: opened += 1
            default: break
            }
        }
    }

    var status: PetExpressionStatus {
        working > 0 ? .working : (opened > 0 ? .opened : .quiet)
    }
}

/// Reports a snapshot's new live events (collector order) and which one is
/// most significant.
public struct PetTransitionDetector: Sendable {
    /// Live events older than this (pass time vs. snapshot) are not new.
    public static let freshness: TimeInterval = 30

    private var lastToken: UInt64?
    private var previousAt: Date?
    private var current = PetActivityDigest()

    public init() {}

    /// Status of the latest observed snapshot.
    public var status: PetExpressionStatus { current.status }

    /// Significance order for choosing the trigger.
    static let priority: [PetExpressionEvent] = [
        .subagentCompleted, .workStarted, .workAdded, .subagentActive, .sessionOpened
    ]

    public static func mostSignificant(_ events: [PetExpressionEvent]) -> PetExpressionEvent? {
        priority.first { events.contains($0) }
    }

    /// New live events in collector order (empty for a baseline snapshot).
    public mutating func observe(_ snapshot: PetExpressionSnapshot, completionReactions: Bool) -> [PetExpressionEvent] {
        observeBatch(snapshot, completionReactions: completionReactions).accepted.map(\.kind)
    }

    /// The same decision as `observe`, with the live events themselves (for
    /// the activity log): `accepted` is exactly what `observe` returns, in
    /// order; `ignored` holds the other events above the baseline, each with
    /// the rule that dropped it. A baseline snapshot, or one not newer than
    /// the previous, reports nothing (nothing new was consumed then).
    public mutating func observeBatch(_ snapshot: PetExpressionSnapshot, completionReactions: Bool) -> PetTransitionBatch {
        let now = snapshot.generatedAt
        if let previousAt, now <= previousAt { return PetTransitionBatch() }
        previousAt = now
        current = PetActivityDigest(frame: snapshot.frame, now: now)
        let newestToken = snapshot.frame.liveEvents.map(\.token).max()
        let baseline = lastToken
        lastToken = max(lastToken ?? 0, newestToken ?? 0)
        guard let baseline else { return PetTransitionBatch() }
        let fresh = snapshot.frame.liveEvents.filter { $0.token > baseline }.sorted { $0.token < $1.token }
        var batch = PetTransitionBatch()
        guard !snapshot.frame.ingestionPaused, !snapshot.backfillInProgress else {
            batch.ignored = fresh.map { PetIgnoredLiveEvent(event: $0, reason: .watcherNotCaughtUp) }
            return batch
        }
        for event in fresh {
            let age = now.timeIntervalSince(event.at)
            if !(age >= 0 && age <= Self.freshness) {
                batch.ignored.append(PetIgnoredLiveEvent(event: event, reason: .stale))
            } else if !completionReactions && event.kind == .subagentCompleted {
                batch.ignored.append(PetIgnoredLiveEvent(event: event, reason: .completionReactionsOff))
            } else {
                batch.accepted.append(event)
            }
        }
        return batch
    }
}

/// One snapshot's new live events as a detector saw them (see
/// `PetTransitionDetector.observeBatch`).
public struct PetTransitionBatch: Sendable, Equatable {
    /// New, fresh, eligible events in collector order.
    public var accepted: [PetLiveEvent] = []
    /// New events the detector's existing rules dropped.
    public var ignored: [PetIgnoredLiveEvent] = []

    public init() {}
}

/// A new live event a detector rule dropped, and that rule.
public struct PetIgnoredLiveEvent: Sendable, Equatable {
    public let event: PetLiveEvent
    public let reason: PetActivityLogReason
}

/// Ephemeral recent-event context: at most `capacity` entries within
/// `window`, reported as an ordered category sequence and count buckets.
public struct PetExpressionTimeline: Sendable {
    public static let capacity = 8
    public static let window: TimeInterval = 60

    private var entries: [(event: PetExpressionEvent, at: Date)] = []

    public init() {}

    public var count: Int { entries.count }

    public mutating func record(_ event: PetExpressionEvent, at: Date) {
        entries.removeAll { at.timeIntervalSince($0.at) > Self.window }
        entries.append((event, at))
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
    }

    public mutating func removeAll() { entries.removeAll() }

    /// Recorded categories within `window`, oldest first (no times).
    public func sequence(now: Date) -> [PetExpressionEvent] {
        entries.filter {
            let age = now.timeIntervalSince($0.at)
            return age >= 0 && age <= Self.window
        }.map(\.event)
    }

    /// `event=bucket` pairs in a fixed order; buckets are `1`, `2-3`, `4+`.
    public func buckets(now: Date) -> [(PetExpressionEvent, String)] {
        let recent = entries.filter {
            let age = now.timeIntervalSince($0.at)
            return age >= 0 && age <= Self.window
        }
        return PetExpressionEvent.allCases.compactMap { event in
            let count = recent.filter { $0.event == event }.count
            switch count {
            case 0: return nil
            case 1: return (event, "1")
            case 2...3: return (event, "2-3")
            default: return (event, "4+")
            }
        }
    }
}

/// The fixed prompt (categories only, at most `maxBytes`).
public enum PetExpressionPrompt {
    public static let maxBytes = 1_024

    /// - Parameters:
    ///   - sequence: recent categories, oldest first, ending with this
    ///     batch (at most `PetExpressionTimeline.capacity`); no times.
    ///   - recent: category count buckets over the same window.
    public static func make(
        event: PetExpressionEvent, status: PetExpressionStatus,
        sequence: [PetExpressionEvent], recent: [(PetExpressionEvent, String)]
    ) -> String? {
        let allowed = event.allowedExpressions
        let order = sequence.isEmpty ? "none" : sequence.suffix(PetExpressionTimeline.capacity)
            .map(\.rawValue).joined(separator: " > ")
        let history = recent.isEmpty ? "none" : recent.map { "\($0.0.rawValue)=\($0.1)" }.joined(separator: ", ")
        let meanings = allowed.map { "\($0.rawValue)=\($0.meaning)" }.joined(separator: "; ")
        let prompt = """
        You pick a tiny nonverbal accent for a desktop pet that watches a coding assistant. Never write words.
        Event: \(event.rawValue)
        Status: \(status.rawValue)
        Recent order (last 60 s, oldest first): \(order)
        Recent counts: \(history)
        Allowed: \(allowed.map(\.rawValue).joined(separator: ", "))
        Meanings: \(meanings)
        Prefer none when the event is routine. Answer only JSON: {"expression":"<allowed value>"}
        """
        return prompt.utf8.count <= maxBytes ? prompt : nil
    }
}

/// Strict validation of model output (every engine uses the same rule).
public enum PetExpressionResponse {
    public static let maxModelTextBytes = 256

    /// The chosen expression, or nil for anything not exactly
    /// `{"expression":"<allowed>"}` inside a completed Ollama
    /// `/api/generate` non-streaming reply.
    public static func expression(from body: Data, event: PetExpressionEvent) -> PetExpression? {
        guard body.count <= OllamaExpressionClient.maxResponseBytes,
              let outer = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let done = outer["done"] as? NSNumber, CFGetTypeID(done) == CFBooleanGetTypeID(), done.boolValue,
              let text = outer["response"] as? String else { return nil }
        return expression(fromModelText: text, event: event)
    }

    /// The chosen expression from a local engine's raw text (Apple
    /// Intelligence or the integrated Qwen model): at most 256 bytes that
    /// parse as exactly `{"expression":"<allowed>"}` (surrounding whitespace
    /// only; no code fences, prose or extra keys). Anything else is nil.
    public static func expression(fromModelText text: String, event: PetExpressionEvent) -> PetExpression? {
        guard text.utf8.count <= maxModelTextBytes,
              let inner = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              inner.count == 1, let raw = inner["expression"] as? String,
              let expression = PetExpression(rawValue: raw),
              event.allowedExpressions.contains(expression) else { return nil }
        return expression
    }
}

/// Shared bounds for the on-device engines (same budget as the legacy
/// Ollama request: one fixed category prompt, 32 generated tokens, 3 s).
public enum PetLocalEngineLimits {
    /// Inference deadline per request (excludes a separately bounded,
    /// cancellable first model load for the integrated engine).
    public static let deadline: TimeInterval = OllamaExpressionClient.deadline
    public static let maxGeneratedTokens = OllamaExpressionClient.maxGeneratedTokens
    public static let temperature = 0.7
}

/// Chat framing for the integrated Qwen engine.
public enum PetExpressionLocalPrompt {
    /// Qwen2.5's ChatML turn around the fixed category prompt and nothing
    /// else (no session text exists to include). nil if the prompt is not a
    /// bounded category prompt or could contain chat control markers.
    public static func qwenChatML(_ prompt: String) -> String? {
        guard !prompt.isEmpty, prompt.utf8.count <= PetExpressionPrompt.maxBytes,
              !prompt.contains("<|"), !prompt.contains("|>") else { return nil }
        return "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n<|im_start|>user\n\(prompt)<|im_end|>\n<|im_start|>assistant\n"
    }
}
