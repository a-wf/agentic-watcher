import Foundation

// Pet activity log: one in-memory, chronological history (shown under the
// Pets page's "Actions") of what the pet observed and did:
//
// - observed: the anonymous live Copilot categories the collector already
//   publishes (`PetLiveEvent`; see `PetLiveEvents.swift`), each once, in
//   collector order, from the first snapshot the app reads. Nothing is
//   backfilled or replayed; history read at launch never produces one.
// - interpreted: what a surface's existing rules made of them (the header
//   and desktop reaction rhythm, `PetVisualRhythm`; the optional local-model
//   accent, `PetExpressionController`).
// - applied: a cue, accent, walk or Actions move actually set on that
//   surface's pet state. The log never claims what pixels were drawn.
// - suppressed: a known reason it was not applied, held or was cut short.
// - not sampled: live events the collector's short window (16 events /
//   60 s) dropped before the app read it are counted, never invented.
//
// Spontaneous resting life and walks and the user's Actions presses are
// logged as such, never as Copilot activity. Entries carry only fixed enum
// payloads (categories, animation rows, expressions, reasons, a rounded
// duration or a count): no prompt, model text, session, agent, name, path,
// project, time of record or identifier. Memory only: nothing is stored,
// exported or sent, and it is gone when the app quits.
//
// Bounds: at most `capacity` entries, oldest dropped first (FIFO). Order is
// the log's own sequence number (assigned on record, never reused, never
// reset by `removeAllEntries`), so wall-clock changes cannot reorder it.
// Links point only from a later entry to retained observation entries of
// the same live events (by the collector's anonymous in-run token, which is
// never shown); a source that was cleared or dropped is counted as unlinked,
// never guessed. When FIFO eviction drops an observation, every retained
// link to it (including on the entry whose append caused the eviction) is
// turned into an unlinked count in the same append. Clearing keeps the live-event cursor, so cleared events
// are never logged again.

/// Where a log entry came from.
public enum PetActivityLogOrigin: String, Sendable, CaseIterable {
    /// Observed Copilot activity and what the pet did about it.
    case copilot
    /// Spontaneous resting animation (means nothing happened).
    case resting
    /// Spontaneous desktop walk (wandering).
    case walk
    /// The user's Actions press.
    case manual

    public var label: String {
        switch self {
        case .copilot: return "Copilot"
        case .resting: return "Resting"
        case .walk: return "Walk"
        case .manual: return "Manual"
        }
    }
}

/// Lifecycle stage of a log entry.
public enum PetActivityLogStage: String, Sendable, CaseIterable {
    case observed
    case interpreted
    /// Held for later (it may still be dropped).
    case deferred
    /// Set on a surface's pet state (not a claim about drawn pixels).
    case applied
    /// A cue, walk or move that ran its full course.
    case ended
    case suppressed
    /// Not observed (e.g. dropped before the app read it).
    case notSampled

    public var label: String {
        switch self {
        case .observed: return "Observed"
        case .interpreted: return "Interpreted"
        case .deferred: return "Waiting"
        case .applied: return "Applied"
        case .ended: return "Ended"
        case .suppressed: return "Suppressed"
        case .notSampled: return "Not sampled"
        }
    }
}

/// The surface a log entry concerns.
public enum PetActivityLogSurface: String, Sendable, CaseIterable {
    /// The collector (observation, not a pet surface).
    case watcher
    /// The header pet in the menu-bar panel.
    case header
    /// The floating desktop pet.
    case desktop
    /// The shared local-model accent state (header and desktop pet).
    case shared

    public var label: String {
        switch self {
        case .watcher: return "Watcher"
        case .header: return "Header pet"
        case .desktop: return "Desktop pet"
        case .shared: return "Header and desktop accent"
        }
    }
}

/// Known reasons, from the existing rules only; `unknown` when not proven.
public enum PetActivityLogReason: String, Sendable, CaseIterable {
    case cooldown
    case replaced
    case expired
    case stale
    case cannotAnimate
    case notPresentable
    case statusRow
    case watcherNotCaughtUp
    case completionReactionsOff
    case reactionPlaying
    case actionPlaying
    case pointer
    case hidden
    case placementChanged
    case settingChanged
    case reduceMotion
    case busy
    case copilotActive
    case walking
    case modelUnavailable
    case unsupported
    case petChanged
    case discontinuity
    case unknown

    public var text: String {
        switch self {
        case .cooldown: return "Too soon after the previous reaction (the selected reaction frequency)."
        case .replaced: return "A newer event took its place."
        case .expired: return "It waited too long."
        case .stale: return "It was already too old when this surface saw it."
        case .cannotAnimate:
            return "The pet could not animate here then (hidden or just appearing, covered, pointer on it, walking, loading, Reduce Motion or an Actions move)."
        case .notPresentable:
            return "No pet was on screen, it was being dragged, or a starting, stale or paused status was showing."
        case .statusRow: return "A starting, stale or paused status took precedence."
        case .watcherNotCaughtUp: return "The watcher was paused, catching up or had no data."
        case .completionReactionsOff: return "Reactions to finished sub-agents are off."
        case .reactionPlaying: return "An activity reaction was playing."
        case .actionPlaying: return "An Actions move was playing."
        case .pointer: return "The pointer was on the pet or it was dragged."
        case .hidden: return "The pet was hidden, covered or closed."
        case .placementChanged: return "Its display, size or position changed."
        case .settingChanged: return "A pet setting changed."
        case .reduceMotion: return "Reduce Motion is on."
        case .busy: return "A pet was loading."
        case .copilotActive: return "Copilot was not idle (wandering waits)."
        case .walking: return "The pet was walking."
        case .modelUnavailable: return "The chosen local model was not available."
        case .unsupported: return "This pet has no such move."
        case .petChanged: return "The selected pet or its image changed."
        case .discontinuity: return "A gap between checks or a clock change restarted the resting wait."
        case .unknown: return "Reason not recorded."
        }
    }
}

/// What the local model returned (validated; never its text).
public enum PetActivityLogModelAnswer: Sendable, Equatable {
    /// A valid, allowed accent other than `none`.
    case accent(PetExpression)
    /// A valid `none` answer.
    case noAccent
    /// Failure, timeout, unavailable engine or output that did not validate
    /// (indistinguishable to the app, so never told apart).
    case noValidAnswer
}

/// One log event: fixed, finite payloads only.
public enum PetActivityLogEvent: Sendable, Equatable {
    // Watcher
    case observed(PetExpressionEvent)
    /// Live events the collector's window dropped before the app read it.
    case observationGap(omitted: Int)
    // Activity reaction (header or desktop rhythm)
    case reactionNotUsed(PetActivityLogReason)
    case reactionChosen(PetExpressionEvent, considered: Int)
    case reactionHeld
    case reactionStarted(PetAnimationState)
    case reactionSkipped(PetActivityLogReason)
    case reactionStopped(PetActivityLogReason)
    // Resting life (header or desktop)
    case restingStarted(seconds: Int)
    case restingPaused
    case restingStopped(PetActivityLogReason)
    // Wandering (desktop)
    case walkStarted
    case walkFinished
    case walkPaused(PetActivityLogReason)
    case walkResumed
    case walkStopped(PetActivityLogReason)
    // Actions (desktop)
    case manualStarted(PetAnimationState)
    case manualFinished(PetAnimationState)
    case manualStopped(PetAnimationState, PetActivityLogReason)
    case manualNotStarted(PetAnimationState, PetActivityLogReason)
    // Local-model accent (shared)
    case accentRequested(PetExpressionEvent)
    case accentAnswered(PetActivityLogModelAnswer)
    case accentShown(PetExpression)
    case accentSkipped(PetActivityLogReason)
    case accentCancelled(PetActivityLogReason)
    case accentRemoved(PetActivityLogReason)

    public var origin: PetActivityLogOrigin {
        switch self {
        case .restingStarted, .restingPaused, .restingStopped: return .resting
        case .walkStarted, .walkFinished, .walkPaused, .walkResumed, .walkStopped: return .walk
        case .manualStarted, .manualFinished, .manualStopped, .manualNotStarted: return .manual
        default: return .copilot
        }
    }

    public var stage: PetActivityLogStage {
        switch self {
        case .observed: return .observed
        case .observationGap: return .notSampled
        case .reactionNotUsed, .reactionSkipped, .reactionStopped, .restingStopped,
             .walkPaused, .walkStopped, .manualStopped, .manualNotStarted,
             .accentSkipped, .accentCancelled, .accentRemoved:
            return .suppressed
        case .reactionChosen, .accentRequested, .accentAnswered: return .interpreted
        case .reactionHeld: return .deferred
        case .reactionStarted, .restingStarted, .restingPaused, .walkStarted, .walkResumed,
             .manualStarted, .accentShown:
            return .applied
        case .walkFinished, .manualFinished: return .ended
        }
    }

    /// Short fixed title.
    public var title: String {
        switch self {
        case .observed(let kind): return "Copilot: \(Self.label(kind))"
        case .observationGap(let count):
            return count == 1 ? "1 live event not seen" : "\(count) live events not seen"
        case .reactionNotUsed: return "Not used for a reaction"
        case .reactionChosen(let kind, _): return "Reaction picked for “\(Self.label(kind))”"
        case .reactionHeld: return "Reaction waiting"
        case .reactionStarted(let row): return "Reaction set: \(row.displayName)"
        case .reactionSkipped: return "No reaction"
        case .reactionStopped: return "Reaction cut short"
        case .restingStarted(let seconds): return "Resting animation set (about \(seconds) s)"
        case .restingPaused: return "Resting animation paused"
        case .restingStopped: return "Resting animation cleared"
        case .walkStarted: return "Walk started"
        case .walkFinished: return "Walk finished"
        case .walkPaused: return "Walk paused"
        case .walkResumed: return "Walk resumed"
        case .walkStopped: return "Walk abandoned"
        case .manualStarted(let row): return "Action \(row.displayName) started"
        case .manualFinished(let row): return "Action \(row.displayName) finished"
        case .manualStopped(let row, _): return "Action \(row.displayName) ended early"
        case .manualNotStarted(let row, _): return "Action \(row.displayName) not started"
        case .accentRequested(let kind): return "Local model asked about “\(Self.label(kind))”"
        case .accentAnswered(.accent(let expression)): return "Local model chose “\(expression.rawValue)”"
        case .accentAnswered(.noAccent): return "Local model chose no accent"
        case .accentAnswered(.noValidAnswer): return "No valid local-model answer"
        case .accentShown(let expression): return "Accent set: \(expression.rawValue)"
        case .accentSkipped: return "No accent"
        case .accentCancelled: return "Local-model request cancelled"
        case .accentRemoved: return "Accent cleared early"
        }
    }

    /// One fixed sentence (state set, not pixels drawn).
    public var detail: String {
        switch self {
        case .observed: return "Anonymous live category from the watcher (no session, name or text)."
        case .observationGap:
            return "The watcher's short event window dropped them before the app read it; they are not listed."
        case .reactionNotUsed(let reason), .reactionSkipped(let reason), .reactionStopped(let reason),
             .restingStopped(let reason), .walkPaused(let reason), .walkStopped(let reason),
             .manualStopped(_, let reason), .manualNotStarted(_, let reason),
             .accentSkipped(let reason), .accentRemoved(let reason):
            return reason.text
        case .accentCancelled(let reason): return reason.text + " Its answer is never shown."
        case .reactionChosen(_, let count):
            return count == 1 ? "The one new event." : "The most significant of \(count) new events."
        case .reactionHeld: return "Held until the resting animation's protected first 3 seconds end."
        case .reactionStarted: return "Applied to this pet's state for 3 s; what was drawn is not recorded."
        case .restingStarted: return "Spontaneous; it means nothing happened."
        case .restingPaused: return "For a reaction; set to continue where it left off afterwards."
        case .walkStarted: return "Spontaneous short walk near its spot."
        case .walkFinished: return "Reached its spot."
        case .walkResumed: return "Continues to the same spot."
        case .manualStarted: return "Your press; applied to the desktop pet's state for 3 s."
        case .manualFinished: return "Played its full 3 s."
        case .accentRequested: return "One request with categories only."
        case .accentAnswered(.noValidAnswer):
            return "Failed, timed out, unavailable or unusable output; nothing is shown."
        case .accentAnswered: return "Validated answer."
        case .accentShown: return "Applied to the shared accent state for 2.5 s; what was drawn is not recorded."
        }
    }

    static func label(_ kind: PetExpressionEvent) -> String {
        switch kind {
        case .subagentCompleted: return "a sub-agent finished"
        case .workStarted: return "work started"
        case .workAdded: return "more work started alongside"
        case .subagentActive: return "a sub-agent started working"
        case .sessionOpened: return "a session opened"
        }
    }
}

/// One retained entry.
public struct PetActivityLogEntry: Sendable, Equatable, Identifiable {
    /// The log's own order (never reused; not reset by clearing).
    public let sequence: UInt64
    /// Wall-clock time of the transition (display only; order is `sequence`).
    public let at: Date
    public let surface: PetActivityLogSurface
    public let event: PetActivityLogEvent
    /// Sequences of retained observation entries for the same live events.
    /// Always retained: a link whose observation is evicted is removed and
    /// counted in `unlinkedSources` instead (never left dangling).
    public fileprivate(set) var links: [UInt64]
    /// Source live events no longer (or never) in the log.
    public fileprivate(set) var unlinkedSources: Int

    public var id: UInt64 { sequence }
    public var origin: PetActivityLogOrigin { event.origin }
    public var stage: PetActivityLogStage { event.stage }
}

/// Bounded, memory-only log (value type; the app wraps it for SwiftUI).
public struct PetActivityLog: Sendable {
    public static let capacity = 500
    /// Most links kept per entry (a collector frame holds at most 16 events).
    public static let maxLinks = PetLiveEventLog.maxEvents
    /// Largest gap count reported (larger gaps report this value).
    public static let maxReportedGap = 9_999

    public private(set) var entries: [PetActivityLogEntry] = []
    private var nextSequence: UInt64 = 1
    /// Highest live token already logged (or skipped as a gap); never reset
    /// by `removeAllEntries`.
    public private(set) var liveCursor: UInt64 = 0
    /// Retained observation entries by anonymous live token.
    private var observationByToken: [UInt64: UInt64] = [:]

    public init() {}

    /// Whether `events` holds a live event not yet logged.
    public func hasNewLiveEvents(_ events: [PetLiveEvent]) -> Bool {
        events.contains { $0.token > liveCursor }
    }

    /// Logs the snapshot's live events above the cursor in token order, each
    /// once, preceded by a not-sampled count where tokens were skipped (the
    /// collector numbers every live event consecutively within one run).
    /// Returns whether anything was logged.
    @discardableResult
    public mutating func observeLiveEvents(_ events: [PetLiveEvent]) -> Bool {
        let fresh = events.filter { $0.token > liveCursor }.sorted { $0.token < $1.token }
        guard !fresh.isEmpty else { return false }
        for event in fresh where event.token > liveCursor {
            let missing = event.token - liveCursor - 1
            if missing > 0 {
                let count = Int(min(missing, UInt64(Self.maxReportedGap)))
                append(.observationGap(omitted: count), surface: .watcher, at: event.at, links: [], unlinked: 0)
            }
            let entry = append(.observed(event.kind), surface: .watcher, at: event.at, links: [], unlinked: 0)
            observationByToken[event.token] = entry.sequence
            liveCursor = event.token
        }
        return true
    }

    /// Records one entry. `liveTokens` are the anonymous tokens of the live
    /// events it concerns; each is linked only to its retained observation.
    @discardableResult
    public mutating func record(
        _ event: PetActivityLogEvent, surface: PetActivityLogSurface, at: Date, liveTokens: [UInt64] = []
    ) -> PetActivityLogEntry {
        var links: [UInt64] = []
        var unlinked = 0
        for token in Set(liveTokens).sorted() {
            if let sequence = observationByToken[token] { links.append(sequence) } else { unlinked += 1 }
        }
        if links.count > Self.maxLinks {
            unlinked += links.count - Self.maxLinks
            links = Array(links.suffix(Self.maxLinks))
        }
        return append(event, surface: surface, at: at, links: links, unlinked: unlinked)
    }

    /// Clears the history only: sequence numbers and the live cursor are kept
    /// (cleared events are never logged again; later entries about them are
    /// unlinked).
    public mutating func removeAllEntries() {
        entries.removeAll()
        observationByToken.removeAll()
    }

    @discardableResult
    private mutating func append(
        _ event: PetActivityLogEvent, surface: PetActivityLogSurface, at: Date, links: [UInt64], unlinked: Int
    ) -> PetActivityLogEntry {
        let entry = PetActivityLogEntry(
            sequence: nextSequence, at: at, surface: surface, event: event, links: links, unlinkedSources: unlinked
        )
        nextSequence &+= 1
        entries.append(entry)
        if entries.count > Self.capacity {
            let overflow = entries.count - Self.capacity
            let evictedObservation = entries.prefix(overflow).contains {
                if case .observed = $0.event { return true }
                return false
            }
            entries.removeFirst(overflow)
            // Sequences only grow, so everything below the oldest retained
            // sequence is gone. Drop those from the token map and from every
            // retained entry's links (including the one just appended, whose
            // own source may be the entry this append evicted).
            if let oldest = entries.first?.sequence, evictedObservation {
                observationByToken = observationByToken.filter { $0.value >= oldest }
                for index in entries.indices where entries[index].links.contains(where: { $0 < oldest }) {
                    let kept = entries[index].links.filter { $0 >= oldest }
                    entries[index].unlinkedSources += entries[index].links.count - kept.count
                    entries[index].links = kept
                }
            }
        }
        // The stored entry (its links may have been updated above).
        return entries[entries.count - 1]
    }
}
