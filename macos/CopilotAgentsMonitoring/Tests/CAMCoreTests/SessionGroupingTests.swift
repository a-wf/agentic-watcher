import Foundation
import XCTest
@testable import CAMCore

final class SessionGroupingTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: syntheticTimestamp)!

    func testRecentBoundaryIsInclusiveAndFutureDatesAreNotRecent() {
        for (age, expected) in [(0.0, true), (15.0 * 60, true), (15.0 * 60 + 0.001, false), (-0.001, false)] {
            let value = session("boundary", lastEventAt: now.addingTimeInterval(-age))
            XCTAssertEqual(value.isOpenOrRecentlyUpdated(now: now), expected, "age \(age)")
        }
        XCTAssertFalse(session("undated", lastEventAt: nil).isOpenOrRecentlyUpdated(now: now))
        for date in [nil, now.addingTimeInterval(-86_400), now.addingTimeInterval(60)] {
            let value = session("open", lastEventAt: date, invocations: [invocation("open", .open)])
            XCTAssertTrue(value.isOpenOrRecentlyUpdated(now: now), "Explicit open state, not recency")
        }
        let completed = session("old-completed", lastEventAt: now.addingTimeInterval(-901),
                                invocations: [invocation("done", .completed)])
        XCTAssertFalse(completed.isOpenOrRecentlyUpdated(now: now))
    }

    func testGroupingPrioritizesOpenThenNewestAndKeyWithDeterministicConservation() {
        let input = [
            session("recent-b", lastEventAt: now.addingTimeInterval(-100)),
            session("open-b", lastEventAt: now.addingTimeInterval(-100), invocations: [invocation("o-b", .open)]),
            session("earlier-b", lastEventAt: now.addingTimeInterval(-901)),
            session("undated", lastEventAt: nil),
            session("open-undated", lastEventAt: nil, invocations: [invocation("o-nil", .open)]),
            session("newest-recent", lastEventAt: now),
            session("open-old", lastEventAt: now.addingTimeInterval(-86_400), invocations: [invocation("o-old", .open)]),
            session("future", lastEventAt: now.addingTimeInterval(60)),
            session("recent-a", lastEventAt: now.addingTimeInterval(-100)),
            session("open-a", lastEventAt: now.addingTimeInterval(-100), invocations: [invocation("o-a", .open)]),
            session("earlier-a", lastEventAt: now.addingTimeInterval(-901)),
            session("open-newest", lastEventAt: now.addingTimeInterval(-10), invocations: [invocation("o-new", .open)]),
            session("boundary", lastEventAt: now.addingTimeInterval(-900))
        ]
        let expectedCurrent = ["open-newest", "open-a", "open-b", "open-old", "open-undated",
                               "newest-recent", "recent-a", "recent-b", "boundary"]
        let expectedEarlier = ["future", "earlier-a", "earlier-b", "undated"]
        let permutations = [input, Array(input.reversed())] + input.indices.map {
            Array(input[$0...] + input[..<$0])
        }
        for ordering in permutations {
            let groups = SessionSnapshot.grouped(ordering, now: now)
            XCTAssertEqual(groups.openOrRecent.map(\.key), expectedCurrent)
            XCTAssertEqual(groups.earlier.map(\.key), expectedEarlier)
            let all = groups.openOrRecent + groups.earlier
            XCTAssertEqual(all.count, input.count)
            XCTAssertEqual(Set(all.map(\.key)), Set(input.map(\.key)))
            XCTAssertEqual(Set(all.map(\.key)).count, all.count, "Each session appears exactly once")
        }
        let empty = SessionSnapshot.grouped([], now: now)
        XCTAssertTrue(empty.openOrRecent.isEmpty)
        XCTAssertTrue(empty.earlier.isEmpty)
    }

    func testAllSixInvocationStatesAreStableDisjointPartitionsInDisplayOrder() {
        let resumedStates: [InvocationState] = [
            .completed, .failed, .conflicting, .unmatchedCompleted, .unmatchedFailed
        ]
        let resumedIDs = resumedStates.map { "follow-up-\($0.rawValue)" }
        let invocations = [
            invocation("done", .completed),
            invocation("conflict", .conflicting),
            invocation("open-second", .open),
            invocation("unmatched-done", .unmatchedCompleted),
            invocation("failed", .failed),
            invocation("open-first", .open),
            invocation("unmatched-failed", .unmatchedFailed),
            invocation("done-again", .completed)
        ] + zip(resumedIDs, resumedStates).map { invocation($0.0, $0.1, followUp: followUp) }
        let value = session("all-states", lastEventAt: now, invocations: invocations)
        XCTAssertEqual(Set(invocations.map(\.state)), Set(InvocationState.allCases))
        XCTAssertEqual(value.openInvocations, 2)
        XCTAssertEqual(value.followUpActiveInvocations, 5)
        XCTAssertEqual(value.activeInvocations, 7)
        XCTAssertEqual(value.openAgents.map(\.id), ["open-second", "open-first"])
        XCTAssertEqual(value.activeAgents.map(\.id), ["open-second", "open-first"] + resumedIDs)
        XCTAssertEqual(value.problemAgents.map(\.id), ["conflict", "failed", "unmatched-failed"])
        XCTAssertEqual(value.completedAgents.map(\.id), ["done", "unmatched-done", "done-again"])
        let displayOrder = value.activeAgents + value.problemAgents + value.completedAgents
        XCTAssertEqual(displayOrder.map(\.id), [
            "open-second", "open-first"
        ] + resumedIDs + [
            "conflict", "failed", "unmatched-failed",
            "done", "unmatched-done", "done-again"
        ])
        XCTAssertEqual(displayOrder.count, invocations.count)
        XCTAssertEqual(Set(displayOrder.map(\.id)), Set(invocations.map(\.id)))
        XCTAssertEqual(Set(displayOrder.map(\.id)).count, displayOrder.count)
        let active = Set(value.activeAgents.map(\.id))
        let problems = Set(value.problemAgents.map(\.id))
        let completed = Set(value.completedAgents.map(\.id))
        XCTAssertTrue(active.isDisjoint(with: problems))
        XCTAssertTrue(active.isDisjoint(with: completed))
        XCTAssertTrue(problems.isDisjoint(with: completed))
        XCTAssertEqual(value.invocations.map(\.id), invocations.map(\.id), "Grouping must not mutate observed order")
        let empty = session("empty", lastEventAt: nil)
        XCTAssertEqual(empty.openInvocations, 0)
        XCTAssertTrue((empty.openAgents + empty.problemAgents + empty.completedAgents).isEmpty)
    }

    func testFollowUpOnlySessionsStayInActiveGroupAndContributeToMonitorCount() {
        let followUpOnly = [
            session("undated-follow-up", lastEventAt: nil,
                    invocations: [invocation("resumed-completed", .completed, followUp: followUp)]),
            session("old-follow-up", lastEventAt: now.addingTimeInterval(-86_400),
                    invocations: [invocation("resumed-failed", .failed, followUp: followUp)])
        ]
        for value in followUpOnly {
            XCTAssertEqual(value.openInvocations, 0)
            XCTAssertEqual(value.activeInvocations, 1)
            XCTAssertTrue(value.isOpenOrRecentlyUpdated(now: now),
                          "Only the overlay, not event recency or open lifecycle, puts this session in the active group")
        }
        let recent = session("recent", lastEventAt: now)
        let stale = session("stale", lastEventAt: now.addingTimeInterval(-901))
        let input = [recent, followUpOnly[0], stale, followUpOnly[1]]
        let grouped = SessionSnapshot.grouped(input, now: now)
        XCTAssertEqual(grouped.openOrRecent.map(\.key), ["old-follow-up", "undated-follow-up", "recent"])
        XCTAssertEqual(grouped.earlier.map(\.key), ["stale"])
        let monitor = MonitorSnapshot(
            generatedAt: now, passDuration: 0, lastNewDataAt: nil, sessions: input,
            unmatchedMeasuredUsage: [], todayPerCall: [], todaySubagentSelfReported: TokenStat(),
            daily: [], coverage: [], store: .inMemory, backfillInProgress: false, settings: .default
        )
        XCTAssertEqual(monitor.openInvocations, 0)
        XCTAssertEqual(monitor.followUpActiveInvocations, 2)
    }

    private var followUp: SubagentFollowUp {
        SubagentFollowUp(
            lastEvidenceAt: now, latestEvidence: .resume, resumedAt: now, lastActivityAt: nil,
            expiresAt: now.addingTimeInterval(300), timeout: 300
        )
    }

    private func session(
        _ key: String, lastEventAt: Date?, invocations: [InvocationSnapshot] = []
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: key, firstEventAt: nil, lastEventAt: lastEventAt, records: 0,
            latestSelectedModel: nil, models: [], shutdownRecords: 0, lastShutdownAt: nil,
            invocations: invocations, perCallUsage: [], summaryUsage: [],
            subagentSelfReportedTotal: TokenStat(), readState: .caughtUp
        )
    }

    func testCompletedSortAllOrdersUseEndBeforeStartUnknownLastAndStableTies() {
        let values = sortFixtures()
        let cases: [(CompletedSubagentSort, [String])] = [
            (.newestFirst, ["c", "a", "b", "e", "g", "d", "f", "h"]),
            (.oldestFirst, ["b", "e", "g", "a", "c", "d", "f", "h"]),
            (.mostTokensFirst, ["a", "b", "g", "d", "c", "h", "e", "f"]),
            (.fewestTokensFirst, ["c", "h", "a", "b", "g", "d", "e", "f"])
        ]
        let orderings = [values, Array(values.reversed())] + values.indices.map {
            Array(values[$0...] + values[..<$0])
        }
        for (sort, expected) in cases {
            for input in orderings {
                let sorted = sort.sorted(input)
                XCTAssertEqual(sorted.map(\.id), expected, sort.rawValue)
                XCTAssertEqual(Set(sorted.map(\.id)), Set(values.map(\.id)))
                for value in sorted {
                    XCTAssertEqual(value.ordinal, values.first { $0.id == value.id }?.ordinal)
                }
            }
            XCTAssertTrue(sort.sorted([]).isEmpty)
            XCTAssertEqual(sort.sorted([values[0]]).map(\.id), ["a"])
        }
        XCTAssertEqual(values.map(\.id), ["a", "b", "c", "d", "e", "f", "g", "h"])
    }

    func testCompletedSortComparatorIsStrictAndTransitiveForEveryFixtureTriple() {
        let values = sortFixtures()
        for sort in CompletedSubagentSort.allCases {
            for lhs in values {
                XCTAssertFalse(sort.areInIncreasingOrder(lhs, lhs))
                for rhs in values where lhs.id != rhs.id {
                    XCTAssertNotEqual(sort.areInIncreasingOrder(lhs, rhs), sort.areInIncreasingOrder(rhs, lhs))
                    for third in values where sort.areInIncreasingOrder(lhs, rhs)
                        && sort.areInIncreasingOrder(rhs, third) {
                        XCTAssertTrue(sort.areInIncreasingOrder(lhs, third), "\(sort): \(lhs.id), \(rhs.id), \(third.id)")
                    }
                }
            }
        }
    }

    private func sortFixtures() -> [InvocationSnapshot] {
        [
            invocation("a", .completed, start: 100, end: 30, tokens: 20, ordinal: 1),
            invocation("b", .completed, start: 20, tokens: 20, ordinal: 2),
            invocation("c", .completed, start: 20, end: 40, tokens: 0, ordinal: 3),
            invocation("d", .completed, tokens: 20, ordinal: 4),
            invocation("e", .completed, start: 20, ordinal: 5),
            invocation("f", .completed, ordinal: 6),
            invocation("g", .completed, start: 20, tokens: 20, ordinal: 7),
            invocation("h", .completed, tokens: 0, ordinal: 8)
        ]
    }

    private func invocation(
        _ id: String, _ state: InvocationState, start: TimeInterval? = nil, end: TimeInterval? = nil,
        tokens: Int64? = nil, ordinal: Int = 1, followUp: SubagentFollowUp? = nil
    ) -> InvocationSnapshot {
        InvocationSnapshot(
            id: id, ordinal: ordinal, agentName: nil, agentDisplayName: nil, model: nil, state: state,
            shutdownRecordedAfterStart: false, repeatedLifecycleRecords: false,
            startedAt: start.map { now.addingTimeInterval($0) }, endedAt: end.map { now.addingTimeInterval($0) },
            selfReportedDurationMs: nil, selfReportedTotalTokens: tokens,
            spawningToolStartObserved: false, agentDescription: .notCaptured,
            taskTitle: .notCaptured, assignment: .notCaptured, followUp: followUp
        )
    }
}
