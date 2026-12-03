import Foundation

// Pet expressions: an optional, local-model choice of a tiny nonverbal
// accent (a bob or a small system symbol) and, optionally, one sprite
// animation from a closed per-category list (`PetModelAnimation`, see
// `PetAgentRole.swift`) when the watcher observes a reaction-worthy
// transition. It refines, never replaces, the pet's factual status row and
// the deterministic reactions, which are always shown first and without the
// model; the desktop pet plays a chosen animation only after any reaction
// that is showing, and only while still fresh (`FloatingPetCoordinator`).
//
// Inputs are only the anonymous pet frames the collector already publishes:
// the session states (for a coarse status) and `liveEvents`, the ordered
// categories the collector derives from committed *live* slices only (see
// `PetLiveEvents.swift`: same live proof as completion reactions; history,
// backfill, first reads of any log, rewrites, rediscovery and rolled-back
// slices never produce one). No log, event, prompt, name, ID, path or
// project text is read or sent; the model sees only categories (including
// a sub-agent start's anonymous agent-type category, never a name).
//
// A snapshot's new events are the live events with a token above the last
// one seen (the first snapshot after enabling, and any snapshot while
// ingestion is paused or a backfill is pending, only advance that baseline).
// `subagent_completed` counts only when the user enabled completion
// reactions. The most significant new event triggers a request; all new
// events, in collector order, extend the ephemeral timeline.
// Never derived: completion from idle or expiry, a root turn end, errors,
// requests for input or attention, permissions, project meaning, an agent
// type from anything but the exact list in `PetAgentRole.swift`.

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

    /// The most significant live event, agent-type aware: a verified
    /// completion first, then a sub-agent start of a known type (review,
    /// plan/test), then the `priority` order; ties keep collector order.
    public static func mostSignificantEvent(_ events: [PetLiveEvent]) -> PetLiveEvent? {
        func rank(_ event: PetLiveEvent) -> Int {
            switch event.kind {
            case .subagentCompleted: return 0
            case .subagentActive:
                return event.agentRole == .review || event.agentRole == .planTest ? 1 : 4
            case .workStarted: return 2
            case .workAdded: return 3
            case .sessionOpened: return 5
            }
        }
        var best: PetLiveEvent?
        for event in events where best.map({ rank(event) < rank($0) }) ?? true { best = event }
        return best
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
        // Exact dedup by the collector's in-run token: one event per token.
        var seen = Set<UInt64>()
        let fresh = snapshot.frame.liveEvents.filter { $0.token > baseline }.sorted { $0.token < $1.token }
            .filter { seen.insert($0.token).inserted }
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

/// The fixed prompt (closed categories only, at most `maxBytes`), shared
/// by every engine (Apple Intelligence, the integrated Qwen model and the
/// legacy Ollama path). It explains the accents and the animations allowed
/// for this category, the anonymous agent type of a sub-agent start, and
/// that the model must not infer anything else.
public enum PetExpressionPrompt {
    public static let maxBytes = 1_024

    /// Legacy entry point (no agent type; `subagent_active` is then `other`).
    public static func make(
        event: PetExpressionEvent, status: PetExpressionStatus,
        sequence: [PetExpressionEvent], recent: [(PetExpressionEvent, String)]
    ) -> String? {
        make(query: PetExpressionQuery(event: event), status: status, sequence: sequence, recent: recent)
    }

    /// - Parameters:
    ///   - query: the category (and agent type) the lists are built from.
    ///   - sequence: recent categories, oldest first, ending with this
    ///     batch (at most `PetExpressionTimeline.capacity`); no times.
    ///   - recent: category count buckets over the same window.
    /// nil only if even the shortened form exceeds `maxBytes`.
    public static func make(
        query: PetExpressionQuery, status: PetExpressionStatus,
        sequence: [PetExpressionEvent], recent: [(PetExpressionEvent, String)]
    ) -> String? {
        // Full order first; a shorter tail if the bound would be exceeded.
        for keep in [PetExpressionTimeline.capacity, 4, 1] {
            if let prompt = build(query: query, status: status, sequence: Array(sequence.suffix(keep)), recent: recent),
               prompt.utf8.count <= maxBytes {
                return prompt
            }
        }
        return nil
    }

    private static func build(
        query: PetExpressionQuery, status: PetExpressionStatus,
        sequence: [PetExpressionEvent], recent: [(PetExpressionEvent, String)]
    ) -> String? {
        let order = sequence.isEmpty ? "none" : sequence.map(\.rawValue).joined(separator: " > ")
        let history = recent.isEmpty ? "none" : recent.map { "\($0.0.rawValue)=\($0.1)" }.joined(separator: ", ")
        let expressions = query.allowedExpressions.map { "\($0.rawValue)=\($0.meaning)" }.joined(separator: "; ")
        let animations = query.allowedAnimations.map { "\($0.rawValue)=\($0.meaning)" }.joined(separator: "; ")
        let agent = query.agentRole.map { "\nAgent type: \($0.rawValue)" } ?? ""
        // Focus is offered only for verified work (`work_started`,
        // `subagent_active`); there, lean toward it over a bare none. This is
        // guidance only: none stays a valid answer, the closed lists and the
        // strict response validation are unchanged, and nothing is forced.
        let guidance = query.allowedExpressions.contains(.focus)
            ? "This is verified work: prefer focus over none; none is still allowed."
            : "Prefer none when routine."
        return """
        Pick a tiny nonverbal reaction for a desktop pet watching a coding assistant. No words; invent nothing.
        Event: \(query.event.rawValue)\(agent)
        Status: \(status.rawValue)
        Recent (60 s, oldest first): \(order)
        Counts: \(history)
        Expressions: \(expressions)
        Animations: \(animations)
        Agent type (review, plan_test or other) comes from an exact local list; never guess one. wait is a posture only, never a claim that anyone waits. \(guidance)
        Answer only JSON: {"expression":"<expression>","animation":"<animation>"}
        """
    }
}

/// Strict validation of model output (every engine uses the same rule).
public enum PetExpressionResponse {
    public static let maxModelTextBytes = 256

    /// Legacy: the chosen expression, or nil for anything not exactly
    /// `{"expression":"<allowed>"}` inside a completed Ollama
    /// `/api/generate` non-streaming reply.
    public static func expression(from body: Data, event: PetExpressionEvent) -> PetExpression? {
        guard let text = ollamaText(body) else { return nil }
        return expression(fromModelText: text, event: event)
    }

    /// Legacy: the chosen expression from a local engine's raw text: at most
    /// 256 bytes that parse as exactly `{"expression":"<allowed>"}`
    /// (surrounding whitespace only; no code fences, prose or extra keys).
    public static func expression(fromModelText text: String, event: PetExpressionEvent) -> PetExpression? {
        guard let inner = object(text), inner.count == 1, let raw = inner["expression"] as? String,
              let expression = PetExpression(rawValue: raw),
              event.allowedExpressions.contains(expression) else { return nil }
        return expression
    }

    /// The validated choice inside a completed Ollama non-streaming reply.
    public static func choice(from body: Data, query: PetExpressionQuery) -> PetExpressionChoice? {
        guard let text = ollamaText(body) else { return nil }
        return choice(fromModelText: text, query: query)
    }

    /// The validated choice from a local engine's raw text: at most 256 bytes
    /// that parse as exactly `{"expression":"<allowed>"}` (the earlier form;
    /// no animation) or `{"expression":"<allowed>","animation":"<allowed>"}`
    /// — string values from the query's closed lists, no other key, no code
    /// fences or prose. Anything else is nil (nothing is shown).
    public static func choice(fromModelText text: String, query: PetExpressionQuery) -> PetExpressionChoice? {
        guard let inner = object(text), let raw = inner["expression"] as? String,
              let expression = PetExpression(rawValue: raw),
              query.allowedExpressions.contains(expression) else { return nil }
        switch inner.count {
        case 1:
            return PetExpressionChoice(expression: expression)
        case 2:
            guard let rawAnimation = inner["animation"] as? String,
                  let animation = PetModelAnimation(rawValue: rawAnimation),
                  query.allowedAnimations.contains(animation) else { return nil }
            return PetExpressionChoice(expression: expression, animation: animation)
        default:
            return nil
        }
    }

    private static func ollamaText(_ body: Data) -> String? {
        guard body.count <= OllamaExpressionClient.maxResponseBytes,
              !StrictJSON.hasDuplicateKeys(body),
              let outer = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let done = outer["done"] as? NSNumber, CFGetTypeID(done) == CFBooleanGetTypeID(), done.boolValue,
              let text = outer["response"] as? String else { return nil }
        return text
    }

    /// One JSON object, refusing any object (at any depth) that repeats a
    /// key: `JSONSerialization` silently keeps one of them, which strict
    /// validation must not accept.
    private static func object(_ text: String) -> [String: Any]? {
        guard text.utf8.count <= maxModelTextBytes else { return nil }
        let data = Data(text.utf8)
        guard !StrictJSON.hasDuplicateKeys(data) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

/// Duplicate-key detection for small JSON texts (model output ≤ 256 bytes,
/// Ollama envelope ≤ 4 KiB). It only tracks object keys; syntax itself is
/// left to `JSONSerialization`, which runs afterwards on the same bytes.
/// Keys are compared after decoding escapes (`\"`, `\\`, `\/`, `\b`, `\f`,
/// `\n`, `\r`, `\t`, `\uXXXX` including surrogate pairs), so an escaped
/// spelling of the same key is a duplicate too. Comparison uses Swift string
/// equality (canonical equivalence), which can only reject more, never
/// accept a repeated key. Unparseable input is reported as duplicated
/// (fail closed).
enum StrictJSON {
    static func hasDuplicateKeys(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        enum Container {
            case object(keys: Set<String>, expectsKey: Bool)
            case array
        }
        var stack: [Container] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "{"):
                stack.append(.object(keys: [], expectsKey: true))
                index += 1
            case UInt8(ascii: "["):
                stack.append(.array)
                index += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                guard !stack.isEmpty else { return true }
                stack.removeLast()
                index += 1
            case UInt8(ascii: ","):
                if case .object(let keys, _)? = stack.last {
                    stack[stack.count - 1] = .object(keys: keys, expectsKey: true)
                }
                index += 1
            case UInt8(ascii: "\""):
                guard let (string, next) = decodeString(bytes, from: index + 1) else { return true }
                index = next
                if case .object(var keys, true)? = stack.last {
                    guard keys.insert(string).inserted else { return true }
                    stack[stack.count - 1] = .object(keys: keys, expectsKey: false)
                }
            default:
                index += 1
            }
        }
        return false
    }

    /// The decoded string starting after an opening quote, and the index
    /// after its closing quote; nil if unterminated or malformed.
    private static func decodeString(_ bytes: [UInt8], from start: Int) -> (String, Int)? {
        var units: [UInt16] = []
        var raw: [UInt8] = []
        func flush() {
            guard !raw.isEmpty else { return }
            units.append(contentsOf: String(decoding: raw, as: UTF8.self).utf16)
            raw.removeAll()
        }
        var index = start
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                flush()
                return (String(decoding: units, as: UTF16.self), index + 1)
            }
            guard byte == UInt8(ascii: "\\") else {
                raw.append(byte)
                index += 1
                continue
            }
            flush()
            guard index + 1 < bytes.count else { return nil }
            let escape = bytes[index + 1]
            switch escape {
            case UInt8(ascii: "\""): units.append(0x22)
            case UInt8(ascii: "\\"): units.append(0x5C)
            case UInt8(ascii: "/"): units.append(0x2F)
            case UInt8(ascii: "b"): units.append(0x08)
            case UInt8(ascii: "f"): units.append(0x0C)
            case UInt8(ascii: "n"): units.append(0x0A)
            case UInt8(ascii: "r"): units.append(0x0D)
            case UInt8(ascii: "t"): units.append(0x09)
            case UInt8(ascii: "u"):
                guard index + 5 < bytes.count,
                      let unit = UInt16(String(decoding: bytes[(index + 2)...(index + 5)], as: UTF8.self), radix: 16)
                else { return nil }
                units.append(unit)
                index += 6
                continue
            default:
                return nil
            }
            index += 2
        }
        return nil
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
