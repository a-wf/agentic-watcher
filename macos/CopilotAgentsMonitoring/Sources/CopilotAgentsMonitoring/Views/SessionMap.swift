import CAMCore
import Foundation

enum SessionMapDimension: String, CaseIterable {
    case flat = "2D"
    case spatial = "3D"
}

enum SessionMapColor: String, CaseIterable {
    case role, session
}

/// Only the two presentation choices above are persisted. The map never
/// retains a previous snapshot (which can contain transient detail text).
struct SessionMapSelection: Equatable {
    var sessionSlots: [String] = []
    var focusedID: String?
    var agentSlots: [String: [String]] = [:]
    var detailID: String?
    /// The one main session whose network is shown alone, by the user's
    /// explicit choice; nil shows the overview of every network. Isolation
    /// always focuses that session.
    var isolatedID: String?

    mutating func focus(_ id: String) {
        focusedID = id
        detailID = nil
    }

    /// Shows only this session's network (keeping its details if it was
    /// already focused).
    mutating func isolate(_ id: String) {
        if focusedID != id { focus(id) }
        isolatedID = id
    }

    /// Returns to the overview; focus and details stay.
    mutating func showAll() {
        isolatedID = nil
    }

    mutating func inspect(_ node: SessionMapNode) {
        if node.sessionID != focusedID { focus(node.sessionID) }
        let id = node.agentID ?? node.sessionID
        detailID = detailID == id ? nil : id
    }
}

struct SessionMapNode: Hashable {
    let sessionID: String
    var agentID: String?
}

struct SessionMapNetwork: Identifiable {
    var id: String { session.key }
    let session: SessionSnapshot
    let agents: [InvocationSnapshot]
    let issueCount: Int
}

/// Focus controls inspection, never which agents are drawn. Networks are
/// all drawn in the overview; isolation (an explicit choice) draws only the
/// isolated network. `networks` always holds every network, so indices
/// (and the session colors keyed on them) never change with isolation.
struct SessionMapContent {
    let selection: SessionMapSelection
    let networks: [SessionMapNetwork]
    let focusedIndex: Int
    /// The network shown alone, if any; it is always the focused one.
    let isolatedIndex: Int?
    var focused: SessionMapNetwork { networks[focusedIndex] }
    var isIsolated: Bool { isolatedIndex != nil }
    /// Indices of the networks drawn, in layout order.
    var shownIndices: [Int] { isolatedIndex.map { [$0] } ?? Array(networks.indices) }

    func shows(_ index: Int) -> Bool {
        isolatedIndex.map { $0 == index } ?? networks.indices.contains(index)
    }

    init?(
        sessions: [SessionSnapshot], selection: SessionMapSelection,
        completedSort: CompletedSubagentSort, readFailures: Set<ReadFailureIdentity>, now: Date
    ) {
        guard !sessions.isEmpty else { return nil }
        var next = selection
        let ordered = Self.inSlots(sessions, previous: next.sessionSlots)
        next.sessionSlots = ordered.map(\.key)
        // A session that left the map ends its isolation (back to overview).
        isolatedIndex = next.isolatedID.flatMap { id in ordered.firstIndex { $0.key == id } }
        if isolatedIndex == nil { next.isolatedID = nil }
        focusedIndex = isolatedIndex ?? ordered.firstIndex { $0.key == next.focusedID } ?? 0
        let focus = ordered[focusedIndex]
        if next.focusedID != focus.key { next.focus(focus.key) }
        next.agentSlots = [:]
        networks = ordered.map { session in
            let problems = session.problemAgents.filter { Self.recent($0, now: now) }
            let completed = session.completedAgents.filter { Self.recent($0, now: now) }
            let unread = problems.filter { !Self.isRead($0, in: session, readFailures: readFailures) }
            let read = problems.filter { Self.isRead($0, in: session, readFailures: readFailures) }
            let ranked = session.activeAgents + unread + completedSort.sorted(completed) + read
            let agents = Self.inSlots(ranked, previous: selection.agentSlots[session.key] ?? [])
            next.agentSlots[session.key] = agents.map(\.id)
            return SessionMapNetwork(session: session, agents: agents, issueCount: unread.count)
        }
        if let id = next.detailID, id != focus.key, next.agentSlots[focus.key]?.contains(id) != true {
            next.detailID = nil
        }
        self.selection = next
    }

    // Only inactive terminal records come through here. Never guess an
    // ending from the start time or from activity elsewhere in the session.
    private static func recent(_ agent: InvocationSnapshot, now: Date) -> Bool {
        guard let end = agent.endedAt, end.timeIntervalSinceReferenceDate.isFinite else { return true }
        if let start = agent.startedAt, end < start { return true }
        return now.timeIntervalSince(end) <= cutoff
    }

    /// Map only: terminal sub-agents stay up to one hour after they finish.
    static let cutoff: TimeInterval = 60 * 60

    static func isRead(
        _ agent: InvocationSnapshot, in session: SessionSnapshot, readFailures: Set<ReadFailureIdentity>
    ) -> Bool {
        guard let id = ReadFailureIdentity(sessionKey: session.key, invocation: agent) else { return false }
        return readFailures.contains(id)
    }

    // Preserve spatial memory across recency reordering and follow-ups.
    private static func inSlots<Item: Identifiable>(_ items: [Item], previous: [String]) -> [Item] where Item.ID == String {
        guard !previous.isEmpty else { return items }
        var positions = Dictionary(uniqueKeysWithValues: items.indices.map { (items[$0].id, $0) })
        var result = items
        for (slot, id) in previous.prefix(items.count).enumerated() {
            guard let from = positions[id], from != slot else { continue }
            positions[result[slot].id] = from
            positions[id] = slot
            result.swapAt(slot, from)
        }
        return result
    }
}

/// One timeline per invocation, scoped to its own session. A repeating
/// outbound beam represents the open/follow-up state, not a message count.
struct SessionMapSignals {
    struct Pulse: Equatable {
        enum Direction { case outbound, returning }
        let direction: Direction
        let beganAt: Date

        /// 0 is the session, 1 is its sub-agent.
        func position(at now: Date) -> CGFloat? {
            let fraction = now.timeIntervalSince(beganAt) / 1.25
            guard fraction.isFinite, fraction >= 0 else { return nil }
            switch direction {
            case .outbound: return CGFloat(fraction.truncatingRemainder(dividingBy: 1))
            case .returning: return fraction < 1 ? CGFloat(1 - fraction) : nil
            }
        }
    }

    private(set) var pulses: [String: Pulse] = [:]
    private var lastPass: Date?
    private var inactive = Set<String>()

    /// Seed open links immediately, but never replay a historical ending.
    /// Losing a follow-up overlay (e.g. by timeout) is not a new ending.
    mutating func observe(_ agents: [InvocationSnapshot], pass: Date?, now: Date) {
        guard let pass else {
            self = SessionMapSignals()
            return
        }
        if let lastPass, pass <= lastPass { return }
        var next: [String: Pulse] = [:]
        var ended = Set<String>()
        for agent in agents {
            let previous = pulses[agent.id]
            if agent.isInActiveArea {
                if let previous, previous.direction == .outbound {
                    next[agent.id] = previous
                } else {
                    let start = agent.followUp?.lastEvidenceAt ?? agent.startedAt ?? now
                    let began = lastPass == nil && start < now ? start : now
                    next[agent.id] = Pulse(direction: .outbound, beganAt: began)
                }
                continue
            }
            ended.insert(agent.id)
            guard agent.state != .conflicting else { continue }
            if inactive.contains(agent.id) {
                if let previous, previous.position(at: now) != nil { next[agent.id] = previous }
                continue
            }
            guard let lastPass, let end = agent.endedAt, end > lastPass, end <= pass,
                  (0...30).contains(now.timeIntervalSince(end)) else { continue }
            next[agent.id] = Pulse(direction: .returning, beganAt: now)
        }
        pulses = next
        inactive = ended
        // The first snapshot may predate opening the popover.
        lastPass = max(pass, lastPass ?? now)
    }
}
