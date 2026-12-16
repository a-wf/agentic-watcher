import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

/// Synthetic snapshots only. No AppModel, app launch, collector, or app defaults.
final class SessionMapTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    func testSameTitlesAndCallIDsKeepNetworksAndDetailsIsolatedAcrossRegrouping() throws {
        let worker = invocation("shared-call", .failed, end: -5)
        let a = session("a", agents: [worker])
        let b = session("b", agents: [worker])
        let sessions = [a, b, session("c"), session("d"), session("e")]
        XCTAssertEqual(Set(sessions.compactMap { $0.resolvedTitle?.text }).count, 1)
        let read = try XCTUnwrap(ReadFailureIdentity(sessionKey: b.key, invocation: worker))
        let nodeA = SessionMapNode(sessionID: a.key, agentID: worker.id)
        let nodeB = SessionMapNode(sessionID: b.key, agentID: worker.id)

        var selection = SessionMapSelection()
        selection.inspect(nodeB)
        let first = try project(sessions, selection, read: [read])
        let reordered = try project(Array(sessions.reversed()), first.selection, read: [read])
        XCTAssertEqual(reordered.focused.id, b.key)
        XCTAssertEqual(reordered.networks.map(\.id), sessions.map(\.key))
        XCTAssertEqual(reordered.selection.detailID, worker.id)
        XCTAssertEqual(reordered.networks.map(\.issueCount), [1, 0, 0, 0, 0])
        let layout = fittedLayout(reordered)
        XCTAssertEqual(layout.clusters.flatMap(\.agents).map(\.id), [nodeA, nodeB])

        selection = reordered.selection
        selection.inspect(nodeA)
        let otherDetail = try project(sessions, selection, read: [read])
        XCTAssertEqual(otherDetail.focused.id, a.key)
        XCTAssertEqual(otherDetail.selection.detailID, worker.id, "The same call ID in a different network opens its details")
        XCTAssertEqual(otherDetail.focused.issueCount, 1)
        selection.inspect(nodeA)
        XCTAssertNil(selection.detailID, "Clicking the same node again closes the details")

        // The focused session ages out; the others were refreshed. Its old
        // selection must not be assigned to the identically named fallback,
        // even though the same call ID exists in that other session.
        let refreshed = sessions.filter { $0.key != b.key }.map {
            session($0.key, last: 901, agents: $0.invocations)
        }
        let groups = SessionSnapshot.grouped([b] + refreshed, now: date(901))
        let remaining = try project(groups.openOrRecent, reordered.selection, at: 901)
        XCTAssertEqual(remaining.focused.id, a.key)
        XCTAssertEqual(Set(remaining.networks.map(\.id)), Set(refreshed.map(\.key)))
        XCTAssertEqual(remaining.focused.agents.map(\.id), [worker.id])
        XCTAssertNil(remaining.selection.detailID)
        let earlier = try project(groups.earlier, SessionMapSelection(), at: 901)
        XCTAssertEqual(earlier.networks.map(\.id), [b.key])
        XCTAssertNil(earlier.selection.detailID, "The other group's projection starts with its own selection")
        XCTAssertNil(SessionMapContent(sessions: [], selection: earlier.selection,
                                       completedSort: .newestFirst, readFailures: [], now: date(901)))
    }

    func testMapHidesOnlyReliablyEndedInactiveAgentsStrictlyPastOneHour() throws {
        let hour: TimeInterval = 3_600
        let boundaryFailure = invocation("shared-failure", .failed, start: -hour - 120, end: -hour)
        let boundaryCompletion = invocation("boundary-completed", .completed, start: -hour - 60, end: -hour)
        let olderFailure = invocation("already-old-failure", .unmatchedFailed, end: -hour - 1)
        let undated = invocation("no-end", .completed, start: -hour - 120)
        let contradictory = invocation("end-before-start", .failed, start: -hour - 5, end: -hour - 10)
        let open = invocation("long-open", .open, start: -hour - 240)
        let newerFailure = invocation(boundaryFailure.id, .failed, start: -60, end: -10)
        let boundaryUnmatched = invocation("boundary-unmatched", .unmatchedCompleted, end: -hour)
        let resumed = invocation("old-follow-up", .failed, start: -hour - 180, end: -hour - 60,
                                 followUp: followUp(resume: -10))
        let sessions = [
            session("a", first: -2 * hour, agents: [boundaryFailure, boundaryCompletion, olderFailure, undated,
                                                   contradictory, open]),
            session("b", first: -2 * hour, agents: [newerFailure, boundaryUnmatched, resumed])
        ]
        let inspected = SessionMapNode(sessionID: sessions[0].key, agentID: boundaryFailure.id)
        var selection = SessionMapSelection()
        selection.inspect(inspected)
        let exact = try project(sessions, selection, at: 0)
        XCTAssertEqual(exact.focused.id, inspected.sessionID)
        XCTAssertEqual(exact.selection.detailID, boundaryFailure.id, "At 3600 seconds the map still shows the record")
        XCTAssertEqual(exact.networks.map(\.issueCount), [2, 1], "Already-hidden failures and active follow-ups are not issues")
        XCTAssertEqual(exact.networks.map { Set($0.agents.map(\.id)) }, [
            Set([boundaryFailure, boundaryCompletion, undated, contradictory, open].map(\.id)),
            Set([newerFailure, boundaryUnmatched, resumed].map(\.id))
        ])

        let expired = try project(sessions, exact.selection, at: 1)
        XCTAssertEqual(expired.focused.id, inspected.sessionID, "Expiring a child must not remove focus from its network")
        XCTAssertNil(expired.selection.detailID, "A hidden invocation no longer has map details")
        XCTAssertEqual(expired.networks.map(\.issueCount), [1, 1])
        let survivingIDs = [Set([undated.id, contradictory.id, open.id]), Set([newerFailure.id, resumed.id])]
        XCTAssertEqual(expired.networks.map { Set($0.agents.map(\.id)) }, survivingIDs,
                       "At 3601 seconds both completed and failed records with reliable finish times leave the map")
        XCTAssertEqual(expired.networks.map { Set(expired.selection.agentSlots[$0.id] ?? []) }, survivingIDs)
        let layout = fittedLayout(expired)
        XCTAssertEqual(layout.clusters.map(\.id), sessions.map(\.key))
        XCTAssertEqual(layout.clusters.map { Set($0.agents.compactMap(\.id.agentID)) }, survivingIDs)

        let shownFollowUp = try XCTUnwrap(expired.networks[1].agents.first { $0.id == resumed.id })
        XCTAssertTrue(shownFollowUp.isFollowUpActive)
        XCTAssertEqual(shownFollowUp.state, .failed, "A visible follow-up does not rewrite the old terminal record")
        XCTAssertEqual(shownFollowUp.endedAt, resumed.endedAt)
        for (original, network) in zip(sessions, expired.networks) {
            XCTAssertEqual(network.session.invocations.map(\.id), original.invocations.map(\.id))
            XCTAssertEqual(network.session.invocations.map(\.state), original.invocations.map(\.state))
            XCTAssertEqual(network.session.invocations.map(\.startedAt), original.invocations.map(\.startedAt))
            XCTAssertEqual(network.session.invocations.map(\.endedAt), original.invocations.map(\.endedAt))
            XCTAssertEqual(network.session.problemAgents.map(\.id), original.problemAgents.map(\.id))
            XCTAssertEqual(network.session.completedAgents.map(\.id), original.completedAgents.map(\.id))
        }
    }

    func testChangingFocusKeepsTheSameNetworksAgentsAndTargetsWithoutRestartingLiveLinks() throws {
        let sessions = overviewSessions([0, 7, 42, 3, 5])
        var selection = SessionMapSelection()
        selection.focus(sessions[2].key)
        let before = try project(sessions, selection)
        let original = fittedLayout(before)
        let originalNodes = original.clusters.flatMap { [$0.hub] + $0.agents }
        var signals = Dictionary(uniqueKeysWithValues: before.networks.map { network in
            var state = SessionMapSignals()
            state.observe(network.agents, pass: date(0), now: date(0))
            return (network.id, state)
        })
        let baseline = signals.mapValues(\.pulses)
        XCTAssertEqual(baseline[before.focused.id]?.count, 42)
        for (step, target) in before.networks.filter({ $0.id != before.focused.id }).enumerated() {
            var selection = before.selection
            selection.focus(target.id)
            let after = try project(Array(sessions.reversed()), selection)
            let layout = fittedLayout(after)
            let nodes = layout.clusters.flatMap { [$0.hub] + $0.agents }
            XCTAssertEqual(after.focused.id, target.id)
            XCTAssertEqual(layout.clusters.map(\.id), original.clusters.map(\.id))
            XCTAssertEqual(nodes.map(\.id), originalNodes.map(\.id))
            XCTAssertEqual(nodes.map(\.center), originalNodes.map(\.center))
            XCTAssertEqual(nodes.map(\.hit), originalNodes.map(\.hit))
            XCTAssertEqual(nodes.map(\.label), originalNodes.map(\.label))
            let pass = date(Double(step + 1))
            for network in after.networks {
                signals[network.id]?.observe(network.agents, pass: pass, now: pass)
            }
            XCTAssertEqual(signals.mapValues(\.pulses), baseline, "Selection does not add or restart a beam")
        }
    }

    func testIsolatingAMainSessionAndReturningRestoresOverviewTargetsAndKeepsItsDetail() throws {
        let sessions = overviewSessions([2, 2, 2])
        let other = SessionMapNode(sessionID: sessions[0].key, agentID: "call-0")
        let hub = SessionMapNode(sessionID: sessions[2].key)
        let agent = SessionMapNode(sessionID: hub.sessionID, agentID: "call-0")
        var selection = SessionMapSelection()
        selection.inspect(other)
        let overview = try project(sessions, selection)
        let before = fittedLayout(overview)
        XCTAssertEqual(overview.selection.detailID, other.agentID)
        XCTAssertEqual(before.node(at: try slot(other, in: before).center)?.id, other)

        selection = overview.selection
        selection.isolate(hub.sessionID)
        let isolated = try project(Array(sessions.reversed()), selection)
        XCTAssertEqual(isolated.focused.id, hub.sessionID)
        XCTAssertNil(isolated.selection.detailID, "A shared call ID must not carry over from another network")
        let layout = fittedLayout(isolated)
        let cluster = try XCTUnwrap(layout.clusters.first)
        XCTAssertEqual(layout.clusters.map(\.id), [hub.sessionID])
        XCTAssertEqual(cluster.hub.index, isolated.networks.firstIndex { $0.id == hub.sessionID })
        XCTAssertEqual(cluster.hub.index, try slot(hub, in: before).index, "Keep the original network index")
        XCTAssertGreaterThan(cluster.hub.size, try slot(hub, in: before).size)
        XCTAssertEqual(cluster.agents.map(\.id), [agent, SessionMapNode(sessionID: hub.sessionID, agentID: "call-1")])
        XCTAssertNil(layout.slot(other))
        XCTAssertNotEqual(layout.node(at: try slot(other, in: before).center)?.id, other)
        XCTAssertEqual(layout.node(at: cluster.hub.center)?.id, hub)
        XCTAssertEqual(layout.node(at: try slot(agent, in: layout).center)?.id, agent)

        selection = isolated.selection
        selection.inspect(hub)
        XCTAssertEqual(try project(sessions, selection).selection.detailID, hub.sessionID)
        selection.inspect(hub)
        XCTAssertNil(try project(sessions, selection).selection.detailID)
        selection.inspect(agent)
        selection.showAll()
        let returned = try project(Array(sessions.reversed()), selection)
        XCTAssertFalse(returned.isIsolated)
        XCTAssertEqual(returned.focused.id, hub.sessionID)
        XCTAssertEqual(returned.selection.detailID, agent.agentID)
        let restored = fittedLayout(returned)
        XCTAssertEqual(restored.clusters.map(\.id), before.clusters.map(\.id))
        let originalSlots = before.clusters.flatMap { [$0.hub] + $0.agents }
        let restoredSlots = restored.clusters.flatMap { [$0.hub] + $0.agents }
        XCTAssertEqual(restoredSlots.map(\.id), originalSlots.map(\.id))
        XCTAssertEqual(restoredSlots.map(\.hit), originalSlots.map(\.hit))
        XCTAssertEqual(restoredSlots.map(\.label), originalSlots.map(\.label))
    }

    func testIsolationFollowsTheSessionAcrossSlotChangesAndEndsWhenItLeaves() throws {
        let sessions = overviewSessions([1, 1, 1])
        let target = sessions[2]
        let agent = SessionMapNode(sessionID: target.key, agentID: "call-0")
        var selection = try project(sessions).selection
        selection.isolate(target.key)
        selection.inspect(agent)
        let original = try project(sessions, selection)
        let shifted = try project([target, sessions[0]], original.selection)
        XCTAssertNotEqual(shifted.isolatedIndex, original.isolatedIndex, "Removing a preceding network moves the slot")
        XCTAssertEqual(fittedLayout(shifted).clusters.map(\.id), [target.key])
        XCTAssertEqual(shifted.selection.detailID, agent.agentID)

        let remaining = Array(sessions.prefix(2))
        let fallback = try project(remaining, shifted.selection)
        XCTAssertFalse(fallback.isIsolated)
        XCTAssertEqual(fittedLayout(fallback).clusters.map(\.id), remaining.map(\.key))
        XCTAssertTrue(fallback.focused.agents.contains { $0.id == agent.agentID })
        XCTAssertNil(fallback.selection.detailID, "The fallback must not inspect its similarly named child")
        let reappeared = try project(sessions, fallback.selection)
        XCTAssertFalse(reappeared.isIsolated, "An old isolation must not resume automatically")
        XCTAssertEqual(fittedLayout(reappeared).clusters.count, sessions.count)
    }

    func testReturningBeamIsScopedToItsNetworkEvenWhenAnotherNetworkIsSelected() throws {
        let existing = invocation("shared-call", .open, start: -1)
        let a = session("a", agents: [existing])
        let b = session("b", agents: [existing])
        let before = try project([a, b])
        var sourceSignals = SessionMapSignals()
        var targetSignals = SessionMapSignals()
        sourceSignals.observe(before.networks[0].agents, pass: date(0), now: date(0))
        targetSignals.observe(before.networks[1].agents, pass: date(0), now: date(0))
        let targetBaseline = targetSignals.pulses
        var selection = before.selection
        selection.inspect(SessionMapNode(sessionID: a.key, agentID: existing.id))
        selection.focus(b.key)
        let after = try project([a, b], selection, at: 0.2)
        XCTAssertNil(after.selection.detailID, "Selecting another network clears the old detail")
        sourceSignals.observe(after.networks[0].agents, pass: date(0.2), now: date(0.2))
        targetSignals.observe(after.networks[1].agents, pass: date(0.2), now: date(0.2))

        let failed = invocation(existing.id, .failed, start: -1, end: 0.25)
        let refreshed = try project([b, session(a.key, last: 0.5, agents: [failed])], after.selection, at: 0.5)
        XCTAssertEqual(refreshed.focused.id, b.key)
        sourceSignals.observe(refreshed.networks[0].agents, pass: date(0.5), now: date(0.5))
        targetSignals.observe(refreshed.focused.agents, pass: date(0.5), now: date(0.5))
        XCTAssertEqual(targetSignals.pulses, targetBaseline, "The duplicate call ID in another network is still open")
        XCTAssertEqual(Set(sourceSignals.pulses.keys), [failed.id])
        let pulse = try XCTUnwrap(sourceSignals.pulses[failed.id])
        XCTAssertEqual(pulse.direction, .returning)
        XCTAssertNotNil(pulse.position(at: date(1)), "Recorded events do not require a focused network")
    }

    func testInspectedFailureStaysInItsSlotThroughFollowUpExpiryAndReadChanges() throws {
        let target = invocation("target", .failed, end: -25)
        let active = (1...3).map { invocation("open-\($0)", .open, start: -10, ordinal: $0) }
        let unread = invocation("unread", .failed, end: -20)
        let conflict = invocation("conflicting", .conflicting, end: -20)
        let newest = invocation("newest", .completed, end: -5)
        let middle = invocation("middle", .unmatchedCompleted, end: -10)
        let oldest = invocation("oldest", .completed, end: -15)
        let rest = [oldest] + active + [unread, middle, conflict, newest]
        let group = session("crowded", agents: [target] + rest)
        let read = try XCTUnwrap(ReadFailureIdentity(sessionKey: group.key, invocation: target))

        let first = try project([group], read: [read])
        let order = active.map(\.id) + [unread.id, conflict.id, newest.id, middle.id, oldest.id, target.id]
        XCTAssertEqual(first.focused.agents.map(\.id), order)
        XCTAssertEqual(first.focused.issueCount, 2)
        let swapped = session(group.key, agents: [target, oldest] + Array(active.reversed()) + [unread, middle, conflict, newest])
        XCTAssertEqual(try project([swapped], first.selection, read: [read]).focused.agents.map(\.id), order)
        XCTAssertTrue(SessionMapContent.isRead(target, in: group, readFailures: [read]))

        var selection = first.selection
        selection.inspect(SessionMapNode(sessionID: group.key, agentID: target.id))
        var resumed = target
        resumed.followUp = followUp(resume: 1)
        let resumedGroup = session(group.key, agents: [resumed] + rest)
        let promoted = try project([resumedGroup], selection, read: [read], at: 1)
        XCTAssertEqual(promoted.focused.agents.map(\.id), order)
        XCTAssertEqual(promoted.focused.issueCount, 2)
        XCTAssertEqual(promoted.selection.detailID, target.id)
        let stillFailed = try XCTUnwrap(promoted.focused.agents.last)
        XCTAssertEqual(stillFailed.state, .failed, "Follow-up does not rewrite the terminal record")
        XCTAssertTrue(stillFailed.isFollowUpActive)
        XCTAssertEqual(SessionMapCubeStyle(for: stillFailed, dimension: .spatial), .normal)
        XCTAssertFalse(SessionMapContent.isRead(resumed, in: resumedGroup, readFailures: [read]))

        let expired = try project([group], promoted.selection, read: [read], at: 301)
        XCTAssertEqual(expired.focused.agents.map(\.id), order)
        XCTAssertEqual(expired.selection.detailID, target.id)
        XCTAssertEqual(try project([group], expired.selection, at: 301).focused.issueCount, 3)
        let removed = try project([session(group.key, agents: rest)], expired.selection, read: [read], at: 301)
        XCTAssertEqual(removed.focused.agents.map(\.id), Array(order.dropLast()))
        XCTAssertNil(removed.selection.detailID)
    }

    func testOpenAndFollowUpRepeatFromFirstBaselineWithoutRestartingOnPolls() throws {
        let open = invocation("untimed-open", .open)
        var resumed = invocation("resumed", .completed, end: -40, followUp: followUp(resume: -1))
        let historical = invocation("historical", .failed, end: -0.1)
        var signals = SessionMapSignals()
        signals.observe([open, resumed, historical], pass: date(0), now: date(0))
        let first = signals.pulses
        XCTAssertEqual(Set(first.keys), [open.id, resumed.id], "Baseline seeds current state, not an old return")
        for id in [open.id, resumed.id] {
            let pulse = try XCTUnwrap(signals.pulses[id])
            XCTAssertEqual(pulse.direction, .outbound)
            let early = pulse.beganAt.addingTimeInterval(0.25)
            let late = pulse.beganAt.addingTimeInterval(0.75)
            let a = try XCTUnwrap(pulse.position(at: early))
            let b = try XCTUnwrap(pulse.position(at: late))
            XCTAssertGreaterThan(b, a, "\(id): movement must be toward the child")
            for elapsed in [1.25, 2.5, 12.5] {
                XCTAssertEqual(try XCTUnwrap(pulse.position(at: early.addingTimeInterval(elapsed))), a, accuracy: 0.001)
                XCTAssertEqual(try XCTUnwrap(pulse.position(at: late.addingTimeInterval(elapsed))), b, accuracy: 0.001)
            }
        }
        signals.observe([open, resumed, historical], pass: date(0), now: date(0.5))
        XCTAssertEqual(signals.pulses, first, "A duplicate pass never resets the phase")
        resumed.followUp = followUp(resume: -1, activity: 1)
        signals.observe([resumed, historical, open], pass: date(2), now: date(2))
        XCTAssertEqual(signals.pulses, first, "Repeated evidence and reordered records do not add beams")
    }

    func testFreshCompletionAndFailureReturnOnceAndFollowUpExpiryDoesNot() throws {
        let completed = invocation("completed", .unmatchedCompleted, end: 301.25)
        let failed = invocation("failed", .failed, end: 301.5)
        let expired = invocation("resumed", .completed, end: -40)
        var resumed = expired
        resumed.followUp = followUp(resume: 1)
        let active = [invocation(completed.id, .open), invocation(failed.id, .open), resumed]
        var signals = SessionMapSignals()
        signals.observe(active, pass: date(300), now: date(300))
        XCTAssertEqual(signals.pulses[resumed.id]?.direction, .outbound)
        let results = [completed, failed, expired,
                       invocation("unknown-end", .completed), invocation("conflicting", .conflicting, end: 301.5),
                       invocation("end-not-in-pass", .completed, end: 304)]
        signals.observe(results, pass: date(302), now: date(302))
        let returning = signals.pulses
        XCTAssertEqual(Set(returning.keys), [completed.id, failed.id], "No invented return for timeout or unreliable evidence")
        for id in [completed.id, failed.id] {
            let pulse = try XCTUnwrap(returning[id])
            XCTAssertEqual(pulse.direction, .returning)
            let early = try XCTUnwrap(pulse.position(at: date(302.25)))
            let late = try XCTUnwrap(pulse.position(at: date(303)))
            XCTAssertGreaterThan(early, late, "\(id) must move back toward its session")
            XCTAssertNil(pulse.position(at: date(304)), "\(id) must not start a second sweep")
        }
        signals.observe(results, pass: date(302), now: date(302.5))
        XCTAssertEqual(signals.pulses, returning)
        signals.observe(results, pass: date(303), now: date(303))
        XCTAssertEqual(signals.pulses, returning, "Polling keeps the original return phase")
        signals.observe(results, pass: date(305), now: date(305))
        XCTAssertTrue(signals.pulses.isEmpty, "A completed or failed link goes still")
        signals.observe(results, pass: date(306), now: date(306))
        XCTAssertTrue(signals.pulses.isEmpty, "A later poll must not replay the same return")
    }

    func testStartingOrResumingLiveObservationDoesNotReplayRecentOrLateHistory() {
        let startup = invocation("startup", .open, start: -1)
        let offscreen = invocation("offscreen", .unmatchedFailed, end: 4.5)
        var signals = SessionMapSignals()
        let finished = invocation("just-finished", .failed, end: 1)
        signals.observe([startup, invocation(finished.id, .open)], pass: date(0), now: date(0))
        signals.observe([startup, finished], pass: date(2), now: date(2))
        XCTAssertEqual(signals.pulses[finished.id]?.direction, .returning)
        signals.observe([startup, offscreen, finished], pass: nil, now: date(2.25))
        XCTAssertTrue(signals.pulses.isEmpty, "Suppressing motion cancels an already active return and outbound")
        signals.observe([startup, finished], pass: date(4), now: date(5))
        XCTAssertEqual(Set(signals.pulses.keys), [startup.id], "Only current active state can start on resume")
        let late = invocation("late-while-hidden", .failed, end: 4.75)
        let newClose = invocation("new-close", .unmatchedFailed, end: 5.5)
        signals.observe([offscreen, late, newClose], pass: date(6), now: date(6))
        XCTAssertEqual(Set(signals.pulses.keys), [newClose.id], "A late hidden event must not flash")
        XCTAssertEqual(signals.pulses[newClose.id]?.direction, .returning)
        let staleEnd = invocation("old-during-stall", .failed, end: 7)
        signals.observe([newClose, staleEnd], pass: date(60), now: date(60))
        XCTAssertTrue(signals.pulses.isEmpty, "A long pass gap must not play stale endings")
    }

    @MainActor
    func testRecordedShutdownAndHistoryOnlyEvidenceSurviveObserverExpiry() {
        let previous = Localization.language
        defer { Localization.language = previous }
        let feed = questionObserver(heartbeat: 0, oldestHeartbeat: -20)
        let deadline = feed.validUntil
        let archived = session("archived", last: -5, readState: .sourceNotPresent, shutdown: -10, observer: feed)
        let languages: [(UILanguage, [String], String)] = [
            (.english, [
                "Shutdown observed · later events recorded",
                "history only",
                "The session's event log was not found in this scan; stored aggregates are shown."
            ], "Observer now: Waiting for your answer"),
            (.simplifiedChinese, [
                "已观察到关闭 · 之后还有事件记录",
                "仅历史",
                "本次扫描未找到该会话的事件日志；显示已存储的聚合数据。"
            ], "观察器当前：等待你的回答")
        ]
        for (locale, recorded, liveLine) in languages {
            Localization.language = locale
            let current = SessionMapEvidence(session: archived, now: deadline, freshness: 30)
            XCTAssertEqual(current.status, .shutdownObservedWithLaterEvents)
            XCTAssertEqual(current.observer, .inputRequested)
            XCTAssertEqual(current.description.components(separatedBy: "\n"), recorded + [liveLine])

            // The newest merged heartbeat is still fresh here. Expiry is
            // driven by the oldest contributing feed, not the pet window.
            let stale = SessionMapEvidence(session: archived, now: deadline.addingTimeInterval(0.05), freshness: 60)
            XCTAssertEqual(stale.status, current.status)
            XCTAssertNil(stale.observer)
            XCTAssertEqual(stale.description.components(separatedBy: "\n"), recorded)
        }
    }

    @MainActor
    func testReadReasonsQualifyButDoNotReplaceRecordedLifecycleWithoutAnObserver() {
        let previous = Localization.language
        Localization.language = .english
        defer { Localization.language = previous }
        let cases: [(SessionReadState, [String])] = [
            (.caughtUp, []),
            (.pendingTail(bytes: 10), [
                "partial last record", "The file ends without a newline; that record is parsed once it is complete."
            ]),
            (.backfilling(remainingBytes: 2_048), ["backfilling \(Format.bytes(2_048))"]),
            (.skippingOversizeRecord, ["skipping oversize record"]),
            (.unreadable(.permissionDenied), ["permission denied"]),
            (.sourceNotPresent, [
                "history only", "The session's event log was not found in this scan; stored aggregates are shown."
            ]),
            (.notListedThisPass, [
                "not scanned (listing limit)",
                "The session directory listing was incomplete this scan; stored aggregates are shown and the read position is kept."
            ])
        ]
        for (readState, explanation) in cases {
            let value = session("read-reason", readState: readState)
            let evidence = SessionMapEvidence(session: value, now: date(0), freshness: 30)
            XCTAssertEqual(evidence.status, .openShutdownNotObserved, "\(readState)")
            XCTAssertNil(evidence.observer, "\(readState)")
            XCTAssertEqual(evidence.readNote?.text, explanation.first, "\(readState)")
            XCTAssertEqual(evidence.description.components(separatedBy: "\n"),
                           ["Open · shutdown not observed"] + explanation, "\(readState)")
        }
    }

    func testFittedOverviewContainsEveryNetworkAndInvocationWithSeparateTargets() throws {
        let crowded = [7, 42, 3, 0]
        for networkCount in [1, 2, 5, 16, 64] {
            let sessions = overviewSessions((0..<networkCount).map { crowded[$0 % crowded.count] })
            let map = try project(sessions)
            XCTAssertEqual(map.networks.map(\.id), sessions.map(\.key))
            for (network, session) in zip(map.networks, sessions) {
                XCTAssertEqual(network.agents.count, session.invocations.count)
                XCTAssertEqual(Set(network.agents.map(\.id)), Set(session.invocations.map(\.id)))
            }

            for width in [CGFloat(330), 440, 620] {
                let layout = fittedLayout(map, width: width)
                XCTAssertEqual(layout.clusters.map(\.id), sessions.map(\.key))
                var extents: [CGRect] = []
                for cluster in layout.clusters {
                    let network = map.networks[cluster.hub.index]
                    let scenario = "\(networkCount) networks at \(width) pt, network \(network.id)"
                    XCTAssertEqual(cluster.agents.map(\.id), network.agents.map {
                        SessionMapNode(sessionID: network.id, agentID: $0.id)
                    }, scenario)
                    var occupied: [CGRect] = []
                    for slot in [cluster.hub] + cluster.agents {
                        XCTAssertTrue(layout.bounds.contains(slot.hit) && slot.hit.contains(slot.center),
                                      "\(scenario): clipped or detached target \(slot.id)")
                        XCTAssertGreaterThan(slot.size, 0, scenario)
                        XCTAssertFalse(occupied.contains { $0.intersects(slot.hit) },
                                       "\(scenario): overlapping target \(slot.id)")
                        occupied.append(slot.hit)
                    }
                    for label in ([cluster.hub] + cluster.agents).compactMap(\.label) {
                        XCTAssertTrue(layout.bounds.contains(label), "\(scenario): clipped label \(label)")
                        XCTAssertFalse(occupied.contains { $0.intersects(label) },
                                       "\(scenario): overlapping label \(label)")
                        occupied.append(label)
                    }
                    let extent = occupied.reduce(CGRect.null) { $0.union($1) }
                    XCTAssertFalse(extents.contains { $0.intersects(extent) }, "\(scenario): networks overlap")
                    extents.append(extent)
                }
            }
        }

        let uniform = fittedLayout(try project(overviewSessions([7, 7, 7, 7])))
        XCTAssertEqual(Set(uniform.clusters.map(\.hub.size)).count, 1, "The focused network is not enlarged")
        XCTAssertEqual(Set(uniform.clusters.map { $0.agents[0].size }).count, 1)
    }

    func testOrganicPlacementIsStableAndProjectsFromTheSameOverviewAtZoom() throws {
        for count in [7, 15, 49] {
            let sessions = overviewSessions([count])
            let map = try project(sessions)
            let fit = fittedLayout(map)
            let cluster = try XCTUnwrap(fit.clusters.first)
            XCTAssertEqual(cluster.agents.count, count)
            let rebuilt = try project(sessions, map.selection, at: 20)
            XCTAssertEqual(fittedLayout(rebuilt).clusters.first?.agents.map(\.center), cluster.agents.map(\.center))

            let other = session("another-network", agents: sessions[0].invocations)
            let otherFit = try XCTUnwrap(fittedLayout(project([other])).clusters.first)
            let differing = zip(cluster.agents, otherFit.agents).filter {
                hypot($0.center.x - $1.center.x, $0.center.y - $1.center.y) > 0.75
            }
            XCTAssertGreaterThan(differing.count, 1, "\(count) children must not repeat a fixed ring stencil")

            let anchor = try XCTUnwrap(cluster.agents.first).center
            let camera = SessionMapViewport().zoomed(by: 1.65, around: anchor, in: fit.bounds.size, limit: 6)
            let zoom = SessionMapLayout(map: map, size: fit.bounds.size, viewport: camera)
            var occupied = [cluster.hub.hit]
            for agent in cluster.agents {
                XCTAssertTrue(fit.bounds.contains(agent.hit))
                XCTAssertFalse(occupied.contains { $0.intersects(agent.hit) }, "\(count) fit: overlapping \(agent.id)")
                occupied.append(agent.hit)
                XCTAssertEqual(fit.node(at: agent.center)?.id, agent.id)
                let enlarged = try XCTUnwrap(zoom.slot(agent.id))
                let expected = CGPoint(x: anchor.x + (agent.center.x - anchor.x) * camera.scale,
                                       y: anchor.y + (agent.center.y - anchor.y) * camera.scale)
                assertSamePoint(enlarged.center, expected, "\(count): same organic placement after zoom")
                if zoom.bounds.contains(expected) {
                    XCTAssertEqual(zoom.node(at: expected)?.id, agent.id, "\(agent.id) has a detached hit target")
                }
            }
        }
    }

    func testProjectedGrabChoosesTheFrontmostTargetAtItsStart() throws {
        let map = try project(overviewSessions([7]))
        let fit = fittedLayout(map)
        let size = fit.bounds.size
        let camera = SessionMapViewport().panned(by: CGSize(width: 8, height: -4), in: size, depth: true)
        let start = SessionMapLayout(map: map, size: size, viewport: camera, depth: true)
        let agents = try XCTUnwrap(start.clusters.first).agents
        let back = try XCTUnwrap(agents.min { $0.depth < $1.depth })
        let front = try XCTUnwrap(agents.max { $0.depth < $1.depth })
        XCTAssertGreaterThan(front.depth, back.depth)
        let behind = try XCTUnwrap(fit.slot(back.id))
        let ahead = try XCTUnwrap(fit.slot(front.id))
        // Model the transient overlap of the back child while a node is being moved.
        let shift = CGSize(width: ahead.center.x - behind.center.x, height: ahead.center.y - behind.center.y)
        let overlap = SessionMapLayout(map: map, size: size, viewport: camera, depth: true, moved: [back.id: shift])
        let point = try XCTUnwrap(overlap.slot(front.id)).center
        XCTAssertTrue(try XCTUnwrap(overlap.slot(back.id)).hit.contains(point), "Exercise two real targets at the start")
        XCTAssertEqual(overlap.node(at: point)?.id, front.id, "The nearer target wins, not the most recently moved")
        XCTAssertNil(overlap.node(at: CGPoint(x: 2, y: size.height - 2)), "The bare board does not grab a node")
    }

    func testHubAndChildDragFollowThePointerAtZoomAndSettleWithWholeTargetsInsideFit() throws {
        let map = try project(overviewSessions([15]))
        let fit = fittedLayout(map)
        let size = fit.bounds.size
        let cluster = try XCTUnwrap(fit.clusters.first)
        let child = try XCTUnwrap(cluster.agents.first)
        let camera = SessionMapViewport().zoomed(by: 1.8, around: cluster.hub.center, in: size, limit: 6)
        let previouslyMoved = CGSize(width: 3, height: -2)
        for node in [cluster.hub, child] {
            let initial = SessionMapLayout(map: map, size: size, viewport: camera, moved: [node.id: previouslyMoved])
            let grabbed = try XCTUnwrap(initial.slot(node.id))
            XCTAssertEqual(initial.node(at: grabbed.center)?.id, node.id)
            let drag = SessionMapNodeDrag(node: node.id, start: previouslyMoved, rest: node.center,
                                          gain: CGSize(width: camera.scale, height: camera.scale), target: node.hit.size)
            let translation = CGSize(width: 21, height: -12)
            let offset = drag.offset(for: translation, in: size)
            let moving = SessionMapLayout(map: map, size: size, viewport: camera, moved: [node.id: offset])
            let followed = try XCTUnwrap(moving.slot(node.id))
            assertSamePoint(followed.center,
                            CGPoint(x: grabbed.center.x + translation.width, y: grabbed.center.y + translation.height),
                            "Dragging \(node.id) must not jump or double the pointer's movement")
            XCTAssertTrue(followed.hit.contains(followed.center))
            let neighbor = node.id == child.id ? cluster.hub : child
            assertSamePoint(try XCTUnwrap(moving.slot(neighbor.id)).center,
                            try XCTUnwrap(initial.slot(neighbor.id)).center, "A committed offset moves only its own node")
            let lean = drag.lean(for: offset)
            XCTAssertGreaterThan(lean.width, 0)
            XCTAssertLessThan(lean.height, 0)
            XCTAssertLessThan(hypot(lean.width, lean.height),
                              hypot(offset.width - previouslyMoved.width, offset.height - previouslyMoved.height))

            let overshot = drag.offset(for: CGSize(width: 2_000, height: 2_000), in: size)
            XCTAssertGreaterThan(node.center.x + overshot.width, drag.area(in: size).maxX,
                                 "The live drag should give a little before settling")
            XCTAssertEqual(overshot, drag.offset(for: CGSize(width: 20_000, height: 20_000), in: size),
                           "An arbitrarily distant pointer cannot pull the node arbitrarily far")
            let released = drag.settled(overshot, in: size)
            let atFit = SessionMapLayout(map: map, size: size, viewport: SessionMapViewport(), moved: [node.id: released])
            let target = try XCTUnwrap(atFit.slot(node.id))
            XCTAssertTrue(atFit.bounds.contains(target.hit), "The whole fit hit area of \(node.id) must remain reachable")
            XCTAssertLessThan(atFit.bounds.maxX - target.hit.maxX, 5, "A release should settle near the edge it reached")
            XCTAssertLessThan(atFit.bounds.maxY - target.hit.maxY, 5)
            XCTAssertTrue(atFit.isClear(node.id, captionsFrom: fit))
            XCTAssertEqual(atFit.node(at: target.center)?.id, node.id)
        }
    }

    func testDropRejectsOtherTargetsAndCaptionsEvenIfTheDropWouldHideTheCaption() throws {
        let map = try project(overviewSessions([7, 15]))
        let fit = fittedLayout(map)
        let mover = try XCTUnwrap(fit.clusters.first?.agents.first)
        let otherHub = try XCTUnwrap(fit.clusters.last?.hub)
        let caption = try XCTUnwrap(otherHub.label)
        let size = fit.bounds.size
        func dropping(at point: CGPoint) -> SessionMapLayout {
            let shift = CGSize(width: point.x - mover.center.x, height: point.y - mover.center.y)
            return SessionMapLayout(map: map, size: size, viewport: SessionMapViewport(), moved: [mover.id: shift])
        }
        XCTAssertTrue(fit.isClear(mover.id, captionsFrom: fit), "The original location is valid")
        XCTAssertFalse(dropping(at: otherHub.center).isClear(mover.id, captionsFrom: fit), "Reject a covered target")
        let overCaption = dropping(at: CGPoint(x: caption.midX, y: caption.midY))
        XCTAssertNil(overCaption.slot(otherHub.id)?.label, "The new layout alone would silently hide the caption")
        XCTAssertTrue(overCaption.isClear(mover.id), "No hit areas overlap in this caption-only case")
        XCTAssertFalse(overCaption.isClear(mover.id, captionsFrom: fit), "The previous caption remains protected")
    }

    func testDropStaysAtTheSameFitPointWhenAnAgentArrivesAndExpires() throws {
        let sessionWithEight = overviewSessions([8])[0]
        let agents = sessionWithEight.invocations
        let expiring = invocation("terminal", .completed, start: -3_620, end: -3_600)
        let expandedSession = session(sessionWithEight.key, first: -3_700, agents: agents + [expiring])
        let original = try project([sessionWithEight])
        let expanded = try project([expandedSession], original.selection)
        let expired = try project([expandedSession], expanded.selection, at: 1)
        let fits = [original, expanded, expired].map { fittedLayout($0) }
        XCTAssertEqual(fits.map { $0.clusters.first?.agents.count }, [8, 9, 8])
        let agent = try XCTUnwrap(fits[0].clusters.first?.agents.first)
        let added = SessionMapNode(sessionID: expandedSession.key, agentID: expiring.id)
        let size = fits[0].bounds.size
        let newRest = try XCTUnwrap(fits[1].slot(agent.id)).center
        XCTAssertGreaterThan(hypot(newRest.x - agent.center.x, newRest.y - agent.center.y), 10,
                             "This count change must exercise a real change of resting position")

        // Derive interior drop points from the untouched geometry, not from
        // the offsets that reconciliation is meant to compute.
        let candidates = stride(from: 40, through: Int(size.width) - 40, by: 20).flatMap { x in
            stride(from: 40, through: Int(size.height) - 24, by: 16).map { y in CGPoint(x: x, y: y) }
        }
        func target(for id: SessionMapNode, at point: CGPoint, in fit: SessionMapLayout) -> CGRect? {
            fit.slot(id).map { $0.hit.offsetBy(dx: point.x - $0.center.x, dy: point.y - $0.center.y) }
        }
        func isSafe(_ id: SessionMapNode, at point: CGPoint, in fit: SessionMapLayout) -> Bool {
            guard let resting = fit.slot(id), let hit = target(for: id, at: point, in: fit),
                  hypot(point.x - resting.center.x, point.y - resting.center.y) > 20,
                  fit.bounds.insetBy(dx: 6, dy: 6).contains(hit) else { return false }
            let otherSlots = fit.clusters.flatMap { [$0.hub] + $0.agents }.filter { $0.id != id }
            return !otherSlots.contains { $0.hit.intersects(hit) || $0.label?.intersects(hit) == true }
        }
        let droppedPoint = try XCTUnwrap(candidates.first { point in
            fits.allSatisfy { isSafe(agent.id, at: point, in: $0) }
        }, "Find a nonzero drop clear of every target and caption in all three fits")
        let savedHit = try XCTUnwrap(target(for: agent.id, at: droppedPoint, in: fits[1]))
        let secondPoint = try XCTUnwrap(candidates.first { point in
            guard isSafe(added, at: point, in: fits[1]), let hit = target(for: added, at: point, in: fits[1]) else {
                return false
            }
            return !savedHit.intersects(hit)
        }, "Find a separate valid drop for the agent that will expire")

        var placements = SessionMapPlacements()
        func recordDrop(_ id: SessionMapNode, at point: CGPoint, in map: SessionMapContent, fit: SessionMapLayout) throws {
            let resting = try XCTUnwrap(fit.slot(id)).center
            let offset = CGSize(width: point.x - resting.x, height: point.y - resting.y)
            var moved = placements.offsets
            moved[id] = offset
            let drop = SessionMapLayout(map: map, size: size, viewport: SessionMapViewport(), moved: moved)
            let landed = try XCTUnwrap(drop.slot(id))
            _ = try XCTUnwrap(drop.bounds.contains(landed.hit) && drop.isClear(id, captionsFrom: fit) ? landed : nil,
                              "The chosen drop for \(id) must be valid before recording it")
            placements.record(landed, offset: offset)
        }
        try recordDrop(agent.id, at: droppedPoint, in: original, fit: fits[0])
        let originalOffset = try XCTUnwrap(placements.offsets[agent.id])
        XCTAssertGreaterThan(hypot(originalOffset.width, originalOffset.height), 20)
        placements.reconcile(in: fits[1])
        let withNine = SessionMapLayout(map: expanded, size: size, viewport: SessionMapViewport(), moved: placements.offsets)
        assertSamePoint(try XCTUnwrap(withNine.slot(agent.id)).center, droppedPoint, "A valid drop must not jump at 8→9")
        try recordDrop(added, at: secondPoint, in: expanded, fit: fits[1])
        XCTAssertNotNil(placements.offsets[added], "The later expiry must prune a saved drop")
        placements.reconcile(in: fits[2])
        XCTAssertNil(placements.offsets[added], "Remove the saved placement with the expired agent")
        let withEight = SessionMapLayout(map: expired, size: size, viewport: SessionMapViewport(), moved: placements.offsets)
        assertSamePoint(try XCTUnwrap(withEight.slot(agent.id)).center, droppedPoint, "Sibling expiry must not move a valid drop")
        XCTAssertEqual(withEight.node(at: droppedPoint)?.id, agent.id)
        XCTAssertNil(withEight.slot(added), "The expired agent is no longer visible or draggable")
    }

    func testReconciliationRestoresNaturalPlacementIfDropIsNowOccupiedOrOutside() throws {
        let existing = overviewSessions([8])[0]
        let next = session(existing.key, agents: existing.invocations + [invocation("new", .open, ordinal: 9)])
        let before = try project([existing])
        let after = try project([next], before.selection)
        let fit = fittedLayout(before)
        let reflowed = fittedLayout(after)
        let size = fit.bounds.size
        let agent = try XCTUnwrap(fit.clusters.first?.agents.first)
        let neighbors = try XCTUnwrap(reflowed.clusters.first).agents.filter { $0.id != agent.id }

        func initialDrop(at point: CGPoint) throws -> (layout: SessionMapLayout, offset: CGSize, slot: SessionMapLayout.Slot) {
            let offset = CGSize(width: point.x - agent.center.x, height: point.y - agent.center.y)
            let layout = SessionMapLayout(map: before, size: size, viewport: SessionMapViewport(), moved: [agent.id: offset])
            return (layout, offset, try XCTUnwrap(layout.slot(agent.id)))
        }
        let obstructed = try XCTUnwrap(neighbors.map { try initialDrop(at: $0.center) }.first {
            $0.layout.bounds.contains($0.slot.hit) && $0.layout.isClear(agent.id, captionsFrom: fit)
        }, "Find a point that was clear before but has a resting neighbor after reflow")
        var placements = SessionMapPlacements()
        placements.record(obstructed.slot, offset: obstructed.offset)
        placements.reconcile(in: reflowed)
        XCTAssertNil(placements.offsets[agent.id], "Do not retain a drop that now covers a neighbor")
        let natural = SessionMapLayout(map: after, size: size, viewport: SessionMapViewport(), moved: placements.offsets)
        assertSamePoint(try XCTUnwrap(natural.slot(agent.id)).center, try XCTUnwrap(reflowed.slot(agent.id)).center,
                        "An obstructed node falls back to its new fit position")

        let edge = try initialDrop(at: CGPoint(x: size.width - 20, y: size.height - 25))
        XCTAssertTrue(fit.bounds.contains(edge.slot.hit))
        XCTAssertTrue(edge.layout.isClear(agent.id, captionsFrom: fit))
        placements.record(edge.slot, offset: edge.offset)
        let narrower = fittedLayout(before, width: 330)
        XCTAssertFalse(narrower.bounds.contains(edge.slot.hit))
        placements.reconcile(in: narrower)
        XCTAssertNil(placements.offsets[agent.id], "Do not strand any part of a dropped target outside the fit")
        XCTAssertEqual(narrower.node(at: try XCTUnwrap(narrower.slot(agent.id)).center)?.id, agent.id)
    }

    func testReturningToOverviewReconcilesSavedDropsAfterAHiddenAgentArrives() throws {
        let shown = session("shown")
        let hidden = session("hidden")
        let arrival = invocation("arrival", .open, start: 1)
        let refreshed = [shown, session(hidden.key, last: 1, agents: [arrival])]
        let shownHub = SessionMapNode(sessionID: shown.key)
        let hiddenHub = SessionMapNode(sessionID: hidden.key)
        let newAgent = SessionMapNode(sessionID: hidden.key, agentID: arrival.id)

        let overview = try project([shown, hidden])
        let fit = fittedLayout(overview)
        let size = fit.bounds.size
        var selection = overview.selection
        selection.isolate(shown.key)
        let isolated = try project([shown, hidden], selection)
        let updated = try project(refreshed, isolated.selection, at: 1)
        XCTAssertEqual(fittedLayout(updated).clusters.map(\.id), [shown.key])
        XCTAssertNotEqual(updated.selection.agentSlots, isolated.selection.agentSlots)
        selection = updated.selection
        selection.showAll()
        let returned = try project(refreshed, selection, at: 1)
        XCTAssertEqual(returned.selection.sessionSlots, overview.selection.sessionSlots)
        XCTAssertEqual(returned.selection.agentSlots, updated.selection.agentSlots,
                       "Returning need not trigger another agent-slot update")

        let returnedFit = fittedLayout(returned)
        let obstruction = try slot(newAgent, in: returnedFit).center
        let hiddenRest = try slot(hiddenHub, in: fit).center
        let unaffected = CGSize(width: 12, height: 14)
        let initialOffsets = [
            hiddenHub: CGSize(width: obstruction.x - hiddenRest.x, height: obstruction.y - hiddenRest.y),
            shownHub: unaffected
        ]
        let edited = SessionMapLayout(map: overview, size: size, viewport: SessionMapViewport(), moved: initialOffsets)
        var saved = SessionMapPlacements()
        for (id, offset) in initialOffsets {
            let drop = try slot(id, in: edited)
            XCTAssertTrue(fit.bounds.contains(drop.hit) && edited.isClear(id, captionsFrom: fit))
            saved.record(drop, offset: offset)
        }
        let stale = SessionMapLayout(map: returned, size: size, viewport: SessionMapViewport(), moved: saved.offsets)
        XCTAssertFalse(stale.isClear(hiddenHub), "Direct replay would overlap the new agent's target")

        // Exercise the placement replay without depending on SwiftUI callback ordering.
        saved.reconcile(in: returnedFit)
        XCTAssertEqual(saved.offsets, [shownHub: unaffected], "Only the obstructed drop should be discarded")
        let restored = SessionMapLayout(map: returned, size: size, viewport: SessionMapViewport(), moved: saved.offsets)
        assertSamePoint(try slot(shownHub, in: restored).center, try slot(shownHub, in: edited).center,
                        "A clear overview drop stays where the user left it")
        assertSamePoint(try slot(hiddenHub, in: restored).center, try slot(hiddenHub, in: returnedFit).center,
                        "The obstructed hub returns to its natural placement")
        XCTAssertEqual(restored.node(at: obstruction)?.id, newAgent)
    }

    func testOrbitRebasesOntoTheDraggedHubAtReleaseWithoutMovingTheScene() throws {
        let map = try project(overviewSessions([7]))
        let fit = fittedLayout(map)
        let cluster = try XCTUnwrap(fit.clusters.first)
        let size = fit.bounds.size
        let camera = SessionMapViewport().zoomed(by: 1.25, around: cluster.hub.center, in: size, limit: 6)
            .panned(by: CGSize(width: 12, height: -8), in: size, depth: true).rotated(by: 0.3)
        let before = SessionMapLayout(map: map, size: size, viewport: camera, depth: true)
        let hub = try XCTUnwrap(before.slot(cluster.hub.id))
        let drag = SessionMapNodeDrag(node: hub.id, start: .zero, rest: cluster.hub.center,
                                      gain: CGSize(width: camera.scale * hub.gain.width,
                                                   height: camera.scale * hub.gain.height),
                                      target: cluster.hub.hit.size)
        let offset = drag.settled(drag.offset(for: CGSize(width: 18, height: -9), in: size), in: size)
        let moved = [hub.id: offset]
        let drop = SessionMapLayout(map: map, size: size, viewport: camera, depth: true, moved: moved)
        let dropped = try XCTUnwrap(drop.slot(hub.id))
        XCTAssertEqual(dropped.center.x - hub.center.x, 18, accuracy: 1, "Orbiting does not detach the hub from the drag")
        XCTAssertEqual(dropped.center.y - hub.center.y, -9, accuracy: 1)
        let from = try XCTUnwrap(SessionMapLayout.hubPoint(0, count: 1, size: size, viewport: camera))
        let to = try XCTUnwrap(SessionMapLayout.hubPoint(0, count: 1, size: size, viewport: camera, moved: offset))
        let rebased = camera.rebased(pivot: 0, offset: offset, from: from, to: to)
        let released = SessionMapLayout(map: map, size: size, viewport: rebased, depth: true, moved: moved)
        let next = SessionMapLayout(map: map, size: size, viewport: rebased.rotated(by: -0.3), depth: true, moved: moved)
        for node in [cluster.hub] + cluster.agents {
            let prior = try XCTUnwrap(drop.slot(node.id))
            let updated = try XCTUnwrap(released.slot(node.id))
            assertSamePoint(updated.center, prior.center, "Releasing the hub must not jump \(node.id)")
            XCTAssertEqual(updated.size, prior.size, accuracy: 0.001)
        }
        assertSamePoint(try XCTUnwrap(next.slot(hub.id)).center, dropped.center, "Next orbit holds the moved hub fixed")
        let travel = try cluster.agents.map { child in
            let a = try XCTUnwrap(released.slot(child.id)).center
            let b = try XCTUnwrap(next.slot(child.id)).center
            return hypot(b.x - a.x, b.y - a.y)
        }
        XCTAssertGreaterThan(try XCTUnwrap(travel.max()), 2, "The rest of the scene must actually orbit")
    }

    func testScrollRoutesOnlyPreciseGesturesThatBeginOnTheBoard() {
        var router = SessionMapInputRouter()
        for phase in [NSEvent.Phase.mayBegin, .began] {
            XCTAssertEqual(router.scroll(precise: true, phase: phase, momentum: [], inside: false), .pass)
        }
        for phase in [NSEvent.Phase.changed, .ended] {
            XCTAssertEqual(router.scroll(precise: true, phase: phase, momentum: [], inside: true), .pass,
                           "Crossing into the board must not steal an active panel scroll")
        }
        for phase in [NSEvent.Phase.began, .changed, .ended] {
            XCTAssertEqual(router.scroll(precise: true, phase: [], momentum: phase, inside: true), .pass,
                           "The panel's momentum must not move the board")
        }
        XCTAssertEqual(router.scroll(precise: false, phase: .began, momentum: [], inside: true), .pass,
                       "A mouse wheel still scrolls the panel over the map")
        XCTAssertEqual(router.scroll(precise: true, phase: [], momentum: [], inside: true), .pass,
                       "Unphased devices must not be captured")
    }

    func testScrollKeepsTheOriginalTargetUntilMomentumEndsOrIsCancelled() {
        for finish in [NSEvent.Phase.ended, .cancelled] {
            var router = SessionMapInputRouter()
            XCTAssertEqual(router.scroll(precise: true, phase: .began, momentum: [], inside: true), .direct)
            for phase in [NSEvent.Phase.changed, .ended] {
                XCTAssertEqual(router.scroll(precise: true, phase: phase, momentum: [], inside: false), .direct,
                               "Keep the gesture even after the pointer crosses the edge")
            }
            for phase in [NSEvent.Phase.began, .changed, finish] {
                XCTAssertEqual(router.scroll(precise: true, phase: [], momentum: phase, inside: false), .momentum)
            }
            XCTAssertEqual(router.scroll(precise: true, phase: [], momentum: .changed, inside: true), .pass)
            XCTAssertEqual(router.scroll(precise: true, phase: .began, momentum: [], inside: true), .direct)
            XCTAssertEqual(router.scroll(precise: true, phase: .cancelled, momentum: [], inside: true), .direct)
            XCTAssertEqual(router.scroll(precise: true, phase: [], momentum: .began, inside: true), .pass,
                           "A cancelled finger sequence cannot start a coast")
        }
    }

    func testRotationTracksItsOwnSequenceAndReleaseDropsBothInputs() {
        var router = SessionMapInputRouter()
        // `inside: false` is also how the bridge represents orbit being unavailable.
        XCTAssertEqual(router.rotate(phase: .began, inside: false), .pass)
        XCTAssertEqual(router.rotate(phase: .changed, inside: true), .pass)
        XCTAssertEqual(router.rotate(phase: [], inside: true), .pass)
        XCTAssertEqual(router.scroll(precise: true, phase: .began, momentum: [], inside: true), .direct)
        XCTAssertEqual(router.rotate(phase: .began, inside: true), .direct)
        XCTAssertEqual(router.rotate(phase: .changed, inside: false), .direct)
        XCTAssertEqual(router.rotate(phase: .ended, inside: false), .direct)
        XCTAssertEqual(router.rotate(phase: .changed, inside: true), .pass)
        XCTAssertEqual(router.scroll(precise: true, phase: .changed, momentum: [], inside: false), .direct,
                       "Ending a twist does not end an independent slide")
        XCTAssertEqual(router.rotate(phase: .began, inside: true), .direct)
        XCTAssertEqual(router.rotate(phase: .cancelled, inside: true), .direct)
        XCTAssertEqual(router.rotate(phase: .changed, inside: true), .pass)

        XCTAssertEqual(router.rotate(phase: .began, inside: true), .direct)
        XCTAssertEqual(router.scroll(precise: true, phase: .ended, momentum: [], inside: true), .direct)
        XCTAssertEqual(router.scroll(precise: true, phase: [], momentum: .began, inside: true), .momentum)
        router.reset() // Click, hide, or teardown during the two sequences.
        XCTAssertEqual(router.rotate(phase: .changed, inside: true), .pass)
        XCTAssertEqual(router.scroll(precise: true, phase: [], momentum: .changed, inside: true), .pass)
        XCTAssertEqual(router.rotate(phase: .began, inside: true), .direct, "A new gesture can be captured")
    }

    func testViewportPreservesFocalPointPansInPanelPointsAndReturnsToFit() throws {
        for networkCount in [2, 5, 64] {
            let map = try project(overviewSessions(Array(repeating: 7, count: networkCount)))
            let fitted = fittedLayout(map)
            let size = fitted.bounds.size
            let limit = SessionMapLayout.zoomLimit(for: networkCount)
            let fit = SessionMapViewport()
            let anchor = try XCTUnwrap(fitted.clusters.first).hub.center
            let zoom = fit.zoomed(by: 1.6, around: anchor, in: size, limit: limit)
            XCTAssertEqual(zoom.scale, 1.6, accuracy: 0.001)
            let delta = CGSize(width: -18, height: 10)
            let pan = zoom.panned(by: delta, in: size)
            let movedAnchor = CGPoint(x: anchor.x + delta.width, y: anchor.y + delta.height)
            let again = pan.zoomed(by: 1.4, around: movedAnchor, in: size, limit: limit)
            for (camera, expected) in [(zoom, anchor), (pan, movedAnchor), (again, movedAnchor)] {
                let layout = SessionMapLayout(map: map, size: size, viewport: camera)
                let hub = try XCTUnwrap(layout.clusters.first { $0.id == map.networks[0].id }).hub
                XCTAssertEqual(hub.center.x, expected.x, accuracy: 0.001, "\(networkCount) networks")
                XCTAssertEqual(hub.center.y, expected.y, accuracy: 0.001, "\(networkCount) networks")
            }

            let maxZoom = again.zoomed(by: 10_000, around: movedAnchor, in: size, limit: limit)
            XCTAssertEqual(maxZoom.scale, limit)
            let edge = maxZoom.panned(by: CGSize(width: 1_000_000, height: -1_000_000), in: size)
            XCTAssertEqual(edge.offset.width, size.width * ((limit - 1) / 2 + 0.2), accuracy: 0.001)
            XCTAssertEqual(edge.offset.height, -size.height * ((limit - 1) / 2 + 0.2), accuracy: 0.001)
            XCTAssertEqual(edge.panned(by: CGSize(width: CGFloat.infinity, height: 0), in: size), edge)
            XCTAssertEqual(edge.zoomed(by: .nan, around: anchor, in: size, limit: limit), edge)

            let zoomedOut = edge.zoomed(by: 0.0001, around: anchor, in: size, limit: limit)
            XCTAssertEqual(zoomedOut, fit, "At minimum zoom the pan offset must be reset")
            let restored = SessionMapLayout(map: map, size: size, viewport: zoomedOut)
            XCTAssertEqual(restored.clusters.map(\.id), fitted.clusters.map(\.id))
            XCTAssertEqual(restored.clusters.flatMap(\.agents).map(\.center),
                           fitted.clusters.flatMap(\.agents).map(\.center))
        }
    }

    func testViewportCanPanAtFitAndReturnWithoutAccumulatingBlockedMovement() {
        let fit = SessionMapViewport()
        let size = CGSize(width: 440, height: 320)
        let center = CGPoint(x: 220, y: 160)
        let move = CGSize(width: 500, height: -500)
        for depth in [false, true] {
            let edge = fit.panned(by: move, in: size, depth: depth)
            XCTAssertEqual(edge.scale, 1)
            XCTAssertEqual(edge.offset, CGSize(width: 88, height: -64), "Limit overscroll to 20% per axis")
            XCTAssertFalse(edge.isFitted, "Fit must be available after moving at 1×")
            XCTAssertEqual(edge.panned(by: move, in: size, depth: depth), edge,
                           "Pushing against the edge must not keep moving the depth layers")
            let back = edge.panned(by: CGSize(width: -88, height: 64), in: size, depth: depth)
            XCTAssertEqual(back, fit, "Reversing the visible move should restore the overview")
            let easing = edge.zoomed(by: 0.9, around: center, in: size, limit: 6)
            XCTAssertEqual(easing.scale, 1)
            XCTAssertGreaterThan(easing.offset.width, 0)
            XCTAssertLessThan(easing.offset.width, edge.offset.width, "A small squeeze eases back instead of snapping")
            XCTAssertEqual(edge.zoomed(by: 0.7, around: center, in: size, limit: 6), fit)
        }

        let turned = fit.rotated(by: 0.25)
        XCTAssertFalse(turned.isFitted, "Fit must also be available after orbiting in place")
        XCTAssertEqual(turned.rotated(by: -.infinity), turned)
        XCTAssertEqual(turned.rotated(by: .nan), turned)
        XCTAssertEqual(turned.rotated(by: 20), turned.rotated(by: 200), "Orbit remains bounded")
        XCTAssertEqual(turned.rotated(by: -20), turned.rotated(by: -200))
        XCTAssertEqual(turned.zoomed(by: 0, around: center, in: size, limit: 6), turned)
        XCTAssertEqual(turned.zoomed(by: 2, around: CGPoint(x: CGFloat.infinity, y: 0), in: size, limit: 6), turned)
        XCTAssertEqual(turned.panned(by: CGSize(width: 5, height: CGFloat.nan), in: size, depth: true), turned)
        XCTAssertEqual(turned.zoomed(by: 0.7, around: center, in: size, limit: 6), fit)
    }

    func testSpatialPanAddsDepthAndKeepsTheProjectedNodeUnderTheZoomPointer() throws {
        let map = try project(overviewSessions([7]))
        let fitted = fittedLayout(map)
        let size = fitted.bounds.size
        let fit = SessionMapViewport()
        let slide = CGSize(width: 32, height: -18)
        let camera = fit.panned(by: slide, in: size, depth: true)
        let spatial = SessionMapLayout(map: map, size: size, viewport: camera, depth: true)
        let plane = SessionMapLayout(map: map, size: size, viewport: camera)
        let neutral = try XCTUnwrap(fitted.clusters.first)
        let near = try XCTUnwrap(neutral.agents.max { $0.center.y < $1.center.y })
        let far = try XCTUnwrap(neutral.agents.min { $0.center.y < $1.center.y })
        let nearMoved = try slot(near.id, in: spatial)
        let farMoved = try slot(far.id, in: spatial)
        for node in [near, far] {
            let planar = try slot(node.id, in: plane)
            XCTAssertEqual(planar.center.x - node.center.x, slide.width, accuracy: 0.001)
            XCTAssertEqual(planar.center.y - node.center.y, slide.height, accuracy: 0.001)
        }
        XCTAssertGreaterThan(nearMoved.depth, farMoved.depth)
        XCTAssertGreaterThan(nearMoved.center.x - near.center.x, slide.width + 0.5)
        XCTAssertLessThan(farMoved.center.x - far.center.x, slide.width - 0.5)
        XCTAssertLessThan(nearMoved.center.y - near.center.y, slide.height - 0.5)
        XCTAssertGreaterThan(farMoved.center.y - far.center.y, slide.height + 0.5)

        let zoom = camera.zoomed(by: 1.4, around: nearMoved.center, in: size, limit: 6)
        let enlarged = try slot(near.id, in: SessionMapLayout(map: map, size: size, viewport: zoom, depth: true))
        assertSamePoint(enlarged.center, nearMoved.center, "Pinch must anchor to the already-projected cube")
        XCTAssertGreaterThan(enlarged.size, nearMoved.size)
        XCTAssertTrue(enlarged.hit.contains(nearMoved.center))
    }

    func testOrbitHoldsSelectedHubAndRebasesWithoutAJumpEvenAfterPanAndZoom() throws {
        let sessions = overviewSessions([5, 7, 3, 5])
        var selection = SessionMapSelection()
        selection.focus(sessions[1].key)
        let before = try project(sessions, selection)
        selection.focus(sessions[2].key)
        let after = try project(sessions, selection)
        let size = fittedLayout(before).bounds.size
        let fit = SessionMapViewport()
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let moved = fit.zoomed(by: 1.25, around: center, in: size, limit: 6)
            .panned(by: CGSize(width: 18, height: -12), in: size, depth: true)
        let oldHub = SessionMapNode(sessionID: before.focused.id)
        let newHub = SessionMapNode(sessionID: after.focused.id)
        XCTAssertNotEqual(oldHub, newHub)

        for camera in [fit, moved] {
            let posed = camera.rotated(by: 0.28)
            let straight = SessionMapLayout(map: before, size: size, viewport: camera, depth: true)
            let orbited = SessionMapLayout(map: before, size: size, viewport: posed, depth: true)
            assertSamePoint(try slot(oldHub, in: orbited).center, try slot(oldHub, in: straight).center,
                            "Twist should pivot on the selected network")
            XCTAssertGreaterThan(abs(try slot(newHub, in: orbited).center.x - slot(newHub, in: straight).center.x), 2)

            let old = try XCTUnwrap(SessionMapLayout.hubPoint(before.focusedIndex, count: sessions.count,
                                                             size: size, viewport: posed))
            let new = try XCTUnwrap(SessionMapLayout.hubPoint(after.focusedIndex, count: sessions.count,
                                                             size: size, viewport: posed))
            let rebased = posed.rebased(pivot: after.focusedIndex, from: old, to: new)
            let refocused = SessionMapLayout(map: after, size: size, viewport: rebased, depth: true)
            let nodes = orbited.clusters.flatMap { [$0.hub] + $0.agents }
            XCTAssertEqual(Set(nodes.map(\.id)), Set(refocused.clusters.flatMap { [$0.hub] + $0.agents }.map(\.id)))
            for node in nodes {
                let updated = try slot(node.id, in: refocused)
                assertSamePoint(updated.center, node.center, "Refocusing must not move \(node.id)")
                XCTAssertEqual(updated.size, node.size, accuracy: 0.001)
                XCTAssertEqual(updated.depth, node.depth, accuracy: 0.001)
            }

            let nextTwist = SessionMapLayout(map: after, size: size, viewport: rebased.rotated(by: -0.15), depth: true)
            assertSamePoint(try slot(newHub, in: nextTwist).center, try slot(newHub, in: refocused).center,
                            "The next twist must orbit around the new network")
            XCTAssertGreaterThan(abs(try slot(oldHub, in: nextTwist).center.x - slot(oldHub, in: refocused).center.x), 2)
            XCTAssertEqual(rebased.zoomed(by: 0.1, around: center, in: size, limit: 6), fit,
                           "Fit clears the rebase as well as slide and orbit")

            let planar = SessionMapLayout(map: after, size: size, viewport: camera)
            let flattened = rebased.flattened()
            XCTAssertEqual(flattened.scale, camera.scale)
            XCTAssertEqual(flattened.offset, camera.offset)
            XCTAssertEqual(flattened.isFitted, camera.isFitted)
            for layout in [SessionMapLayout(map: after, size: size, viewport: rebased),
                           SessionMapLayout(map: after, size: size, viewport: flattened, depth: true)] {
                let expected = planar.clusters.flatMap { [$0.hub] + $0.agents }
                let actual = layout.clusters.flatMap { [$0.hub] + $0.agents }
                XCTAssertEqual(actual.map(\.id), expected.map(\.id))
                XCTAssertEqual(actual.map(\.center), expected.map(\.center))
                XCTAssertEqual(actual.map(\.hit), expected.map(\.hit))
                XCTAssertEqual(actual.map(\.label), expected.map(\.label))
                XCTAssertEqual(actual.map(\.size), expected.map(\.size))
            }
        }
    }

    func testAnIsolatedNonFirstNetworkUsesSingleNetworkGeometryForSpatialOrbit() throws {
        let sessions = overviewSessions([1, 2, 4])
        let target = sessions[2]
        var selection = try project(sessions).selection
        selection.isolate(target.key)
        let isolated = try project(sessions, selection)
        let only = try project([target])
        let size = fittedLayout(isolated).bounds.size
        let hub = SessionMapNode(sessionID: target.key)
        let agent = SessionMapNode(sessionID: target.key, agentID: "call-0")
        let activeOffset = CGSize(width: 5, height: -7)
        let moved = [hub: activeOffset, agent: CGSize(width: 8, height: 4)]
        let fit = SessionMapViewport()
        let anchor = try slot(hub, in: fittedLayout(isolated)).center
        let camera = fit.zoomed(by: 1.2, around: anchor, in: size, limit: 6)
            .panned(by: CGSize(width: 24, height: -14), in: size, depth: true)
        let pivot = try XCTUnwrap(SessionMapLayout.hubPoint(network: isolated.focusedIndex, in: isolated,
                                                           size: size, viewport: camera, moved: activeOffset))
        let onlyPivot = try XCTUnwrap(SessionMapLayout.hubPoint(network: only.focusedIndex, in: only,
                                                               size: size, viewport: camera, moved: activeOffset))
        XCTAssertEqual(pivot, onlyPivot)
        XCTAssertNil(SessionMapLayout.hubPoint(network: 0, in: isolated, size: size, viewport: camera))

        let base = camera.rebased(pivot: isolated.focusedIndex, offset: activeOffset, from: pivot, to: pivot)
        let before = SessionMapLayout(map: isolated, size: size, viewport: base, depth: true, moved: moved)
        let turned = SessionMapLayout(map: isolated, size: size, viewport: base.rotated(by: 0.35),
                                      depth: true, moved: moved)
        let onlyTurned = camera.rebased(pivot: only.focusedIndex, offset: activeOffset, from: onlyPivot, to: onlyPivot)
            .rotated(by: 0.35)
        let expected = SessionMapLayout(map: only, size: size, viewport: onlyTurned, depth: true, moved: moved)
        XCTAssertEqual(turned.clusters.map(\.id), [target.key])
        assertSamePoint(try slot(hub, in: turned).center, try slot(hub, in: before).center,
                        "Orbit stays anchored to the dragged hub at the nonzero network index")
        XCTAssertNotEqual(try slot(agent, in: turned).center, try slot(agent, in: before).center)
        for id in [hub] + target.invocations.map({ SessionMapNode(sessionID: target.key, agentID: $0.id) }) {
            let actualSlot = try slot(id, in: turned)
            let singleSlot = try slot(id, in: expected)
            assertSamePoint(actualSlot.center, singleSlot.center, "Isolation must use the whole board for \(id)")
            XCTAssertEqual(actualSlot.depth, singleSlot.depth, accuracy: 0.001)
        }
    }

    func testProjectingBeforeCullingCanBringAnOffscreenNetworkIntoView() throws {
        let map = try project(overviewSessions([7, 7, 7, 7]))
        let fit = fittedLayout(map)
        let size = fit.bounds.size
        let anchor = try slot(SessionMapNode(sessionID: map.focused.id), in: fit).center
        let camera = SessionMapViewport().zoomed(by: 3, around: anchor, in: size, limit: 6)
            .panned(by: CGSize(width: 8, height: 0), in: size, depth: true)
            .rotated(by: 0.58)
        let plane = SessionMapLayout(map: map, size: size, viewport: camera)
        let spatial = SessionMapLayout(map: map, size: size, viewport: camera, depth: true)
        let entering = map.networks[1]
        XCTAssertFalse(plane.clusters.contains { $0.id == entering.id }, "The whole planar cell starts offscreen")
        let appeared = try XCTUnwrap(spatial.clusters.first { $0.id == entering.id })
        XCTAssertFalse(spatial.bounds.intersects(appeared.hub.hit), "Only part of this network comes into view")
        XCTAssertTrue(appeared.agents.contains { spatial.bounds.intersects($0.hit) })
        XCTAssertLessThan(spatial.clusters.count, map.networks.count, "Fully offscreen networks are culled")
        XCTAssertEqual(spatial.clusters.map(\.hub.depth), spatial.clusters.map(\.hub.depth).sorted())
        XCTAssertNotEqual(spatial.clusters.map(\.hub.index), spatial.clusters.map(\.hub.index).sorted(),
                          "Depth ordering must be independent of data ordering in this scene")
        for cluster in spatial.clusters {
            let network = map.networks[cluster.hub.index]
            XCTAssertEqual(cluster.id, network.id)
            XCTAssertEqual(Set(cluster.agents.map(\.id)), Set(network.agents.map {
                SessionMapNode(sessionID: network.id, agentID: $0.id)
            }))
            XCTAssertEqual(cluster.agents.map(\.depth), cluster.agents.map(\.depth).sorted())
            for agent in cluster.agents {
                XCTAssertEqual(agent.id, SessionMapNode(sessionID: network.id, agentID: network.agents[agent.index].id))
            }
            for node in [cluster.hub] + cluster.agents {
                XCTAssertTrue(node.hit.contains(node.center), "Drawing and hit target stay together for \(node.id)")
                XCTAssertGreaterThan(node.size, 0)
            }
        }
    }

    func testZoomRevealsCaptionsWhereThereIsRoomAndPreservesCrowdedNetworkData() throws {
        let sparseMap = try project(overviewSessions([3, 7, 42, 3]))
        let sparseFit = fittedLayout(sparseMap)
        let sparse = try XCTUnwrap(sparseFit.clusters.first)
        XCTAssertTrue(sparse.agents.allSatisfy { $0.label == nil })
        let sparseSize = sparseFit.bounds.size
        let sparseCamera = SessionMapViewport().zoomed(by: 2, around: sparse.hub.center, in: sparseSize,
                                                        limit: SessionMapLayout.zoomLimit(for: sparseMap.networks.count))
        let sparseZoom = SessionMapLayout(map: sparseMap, size: sparseSize, viewport: sparseCamera)
        let zoomedSparse = try XCTUnwrap(sparseZoom.clusters.first { $0.id == sparse.id })
        XCTAssertEqual(zoomedSparse.agents.map(\.id), sparse.agents.map(\.id))
        XCTAssertTrue(zoomedSparse.agents.contains { $0.label != nil }, "Zoom reveals captions where they fit")

        let denseMap = try project(overviewSessions([7, 42]))
        let denseFit = fittedLayout(denseMap, width: 440)
        let dense = try XCTUnwrap(denseFit.clusters.last)
        XCTAssertEqual(dense.agents.count, 42)
        XCTAssertTrue(dense.agents.allSatisfy { $0.label == nil }, "Fit draws every child without unreadable captions")

        // Zoom where a caption can fit above the outer ring, rather than at
        // the crowded hub, where even a zoomed-in caption may hit neighbors.
        let outer = try XCTUnwrap(dense.agents.min { $0.center.y < $1.center.y })
        let denseSize = denseFit.bounds.size
        let limit = SessionMapLayout.zoomLimit(for: denseMap.networks.count)
        let denseCamera = SessionMapViewport().zoomed(by: limit, around: outer.center, in: denseSize, limit: limit)
        XCTAssertEqual(denseCamera.scale, limit)
        let denseZoom = SessionMapLayout(map: denseMap, size: denseSize, viewport: denseCamera)
        let zoomedDense = try XCTUnwrap(denseZoom.clusters.first { $0.id == dense.id })
        XCTAssertEqual(zoomedDense.agents.map(\.id), dense.agents.map(\.id), "Zoom crops the viewport, not the network data")
        XCTAssertLessThan(zoomedDense.agents.filter { $0.hit.intersects(denseZoom.bounds) }.count, dense.agents.count)
        let zoomedOuter = try XCTUnwrap(zoomedDense.agents.first { $0.id == outer.id })
        XCTAssertEqual(zoomedOuter.center.x, outer.center.x, accuracy: 0.001)
        XCTAssertEqual(zoomedOuter.center.y, outer.center.y, accuracy: 0.001)
        XCTAssertTrue(denseZoom.bounds.contains(zoomedOuter.hit))
        let underPointer = denseZoom.clusters.flatMap { [$0.hub] + $0.agents }.filter { $0.hit.contains(outer.center) }
        XCTAssertEqual(underPointer.map(\.id), [outer.id], "The magnified node and its hit target must share the focal point")
        let caption = try XCTUnwrap(zoomedOuter.label, "The busy network should reveal the outer caption with room to spare")
        XCTAssertEqual(caption.midX, zoomedOuter.center.x, accuracy: 0.001)

        for layout in [sparseZoom, denseZoom] {
            var occupied = layout.clusters.flatMap { [$0.hub.hit] + $0.agents.map(\.hit) }
            for slot in layout.clusters.flatMap(\.agents) {
                guard let label = slot.label else { continue }
                XCTAssertTrue(layout.bounds.contains(label))
                XCTAssertTrue(layout.bounds.intersects(slot.hit))
                XCTAssertTrue(slot.hit.contains(slot.center), "\(slot.id) visible target is detached from its node")
                XCTAssertFalse(occupied.contains { $0.intersects(label) }, "\(slot.id) caption covers another target")
                occupied.append(label)
            }
        }
    }

    func testCubeStyleOnlyOverridesSpatialTerminalAgentsWithoutFollowUp() {
        let cases: [(InvocationState, SessionMapCubeStyle)] = [
            (.open, .normal), (.conflicting, .normal),
            (.completed, .completed), (.unmatchedCompleted, .completed),
            (.failed, .failed), (.unmatchedFailed, .failed)
        ]
        for (state, expected) in cases {
            let agent = invocation("worker", state, end: -5, name: "coder")
            XCTAssertEqual(SessionMapCubeStyle(for: agent, dimension: .spatial), expected, state.rawValue)
            XCTAssertEqual(SessionMapCubeStyle(for: agent, dimension: .flat), .normal, state.rawValue)
            if expected != .normal {
                var resumed = agent
                resumed.followUp = followUp(resume: -2)
                XCTAssertTrue(resumed.isFollowUpActive, state.rawValue)
                XCTAssertEqual(SessionMapCubeStyle(for: resumed, dimension: .spatial), .normal, state.rawValue)
                XCTAssertEqual(SessionMapCubeStyle(for: resumed, dimension: .flat), .normal, state.rawValue)
            }
        }
    }

    func testLinkBendIsIsolatedToConnectionsOfThePulledNode() {
        let hub = SessionMapNode(sessionID: "map-a")
        let child = SessionMapNode(sessionID: hub.sessionID, agentID: "worker")
        let sibling = SessionMapNode(sessionID: hub.sessionID, agentID: "tester")
        let otherHub = SessionMapNode(sessionID: "map-b")
        let otherChild = SessionMapNode(sessionID: otherHub.sessionID, agentID: "worker")
        let pull = CGSize(width: 30, height: -18)
        let childDrag = SessionMapTension(node: child, pull: pull)
        let bend = childDrag.bend(hub: hub, child: child)
        XCTAssertGreaterThan(bend.width, 0)
        XCTAssertLessThan(bend.height, 0)
        XCTAssertLessThan(hypot(bend.width, bend.height), hypot(pull.width, pull.height))
        XCTAssertEqual(childDrag.bend(hub: hub, child: sibling), .zero)
        XCTAssertEqual(childDrag.bend(hub: otherHub, child: otherChild), .zero)

        let hubDrag = SessionMapTension(node: hub, pull: pull)
        XCTAssertEqual(hubDrag.bend(hub: hub, child: child), bend)
        XCTAssertEqual(hubDrag.bend(hub: hub, child: sibling), bend)
        XCTAssertEqual(hubDrag.bend(hub: otherHub, child: otherChild), .zero)
        let far = SessionMapTension(node: hub, pull: CGSize(width: 5_000, height: -5_000))
        let farther = SessionMapTension(node: hub, pull: CGSize(width: 50_000, height: -50_000))
        XCTAssertEqual(far.bend(hub: hub, child: child), farther.bend(hub: hub, child: child), "Bound the bend")
    }

    @MainActor
    func testTimedCanvasDrawsOneVioletHeadAndTrailInEachDirectionAlongBentBonds() throws {
        let open = invocation("open", .open, name: "coder")
        let working = invocation("close", .open, ordinal: 2, name: "tester")
        let closed = invocation(working.id, .failed, start: -1, end: 2, ordinal: 2, name: "tester")
        // Use a violet session key now that color is not set by the first slot.
        let network = session("beam-study-1", agents: [open, closed])
        let map = try project([network], at: 2.5)
        let fit = fittedLayout(map)
        let size = fit.bounds.size
        let cluster = try XCTUnwrap(fit.clusters.first)
        let hub = cluster.hub
        let outgoing = SessionMapNode(sessionID: network.key, agentID: open.id)
        let returning = SessionMapNode(sessionID: network.key, agentID: closed.id)
        var offsets = [SessionMapNode: CGSize]()
        for (node, dx) in [(outgoing, -128.0), (returning, 128.0)] {
            let resting = try XCTUnwrap(fit.slot(node)).center
            offsets[node] = CGSize(width: hub.center.x + dx - resting.x, height: hub.center.y - resting.y)
        }
        let layout = SessionMapLayout(map: map, size: size, viewport: SessionMapViewport(), moved: offsets)
        var state = SessionMapSignals()
        state.observe([open, working], pass: date(0), now: date(0))
        state.observe(map.focused.agents, pass: date(2.5), now: date(2.5))
        let signals = [network.key: state]
        let tension = SessionMapTension(node: hub.id, pull: CGSize(width: 0, height: 100))
        let early = date(2.875)
        let late = date(3.375)
        let repeated = date(4.125)

        for dimension in SessionMapDimension.allCases {
            let drawing = SessionMapDrawing(map: map, layout: layout, dimension: dimension, color: .role,
                                            hover: nil, animate: true, livePass: date(2.5), tension: tension)
            func frame(_ time: Date, activity: [String: SessionMapSignals]) throws -> CGImage {
                try render(drawing.canvas(at: time, signals: activity)
                    .frame(width: size.width, height: size.height).background(Theme.background))
            }
            func beam(_ id: SessionMapNode, at time: Date) throws -> (SessionMapBeam, CGPoint) {
                let slot = try XCTUnwrap(layout.slot(id))
                let call = try XCTUnwrap(id.agentID)
                let pulse = try XCTUnwrap(state.pulses[call])
                let tick = CGFloat(time.timeIntervalSinceReferenceDate)
                let start = drawing.mark(hub, time: tick).center
                let end = drawing.mark(slot, time: tick).center
                let bend = tension.bend(hub: hub.id, child: id)
                let control = CGPoint(x: (start.x + end.x) / 2 - bend.width, y: (start.y + end.y) / 2 - bend.height)
                let path = try XCTUnwrap(SessionMapBeam(from: start, control: control, to: end, hubSize: hub.size,
                                                       agentSize: slot.size, pulse: pulse, at: time))
                let u = (path.head.x - start.x) / (end.x - start.x)
                let chordY = start.y + u * (end.y - start.y)
                XCTAssertLessThan(path.head.y, chordY - 2, "The head follows the bent bond, not its straight chord")
                let along = pulse.direction == .outbound ? 0.35 : 0.65
                let trail = try XCTUnwrap(path.trail.trimmedPath(from: 0, to: along).currentPoint)
                XCTAssertLessThan(trail.y, chordY - 2)
                return (path, trail)
            }
            let first = try frame(early, activity: signals)
            let second = try frame(late, activity: signals)
            let idle = try frame(early, activity: [:])
            let firstOut = try beam(outgoing, at: early)
            let lastOut = try beam(outgoing, at: late)
            let firstBack = try beam(returning, at: early)
            let lastBack = try beam(returning, at: late)
            XCTAssertLessThan(lastOut.0.head.x, firstOut.0.head.x - 25, "Left beam moves out toward the child")
            XCTAssertLessThan(lastBack.0.head.x, firstBack.0.head.x - 25, "Right beam moves back toward the hub")
            XCTAssertLessThan(firstOut.0.head.x, firstOut.0.tail.x, "Outbound tail is hubward")
            XCTAssertLessThan(firstBack.0.head.x, firstBack.0.tail.x, "Return tail is childward")
            for (image, sample) in [(first, firstOut), (second, lastOut), (first, firstBack), (second, lastBack)] {
                let head = try patchRGB(image, at: sample.0.head)
                let base = try patchRGB(idle, at: sample.0.head)
                let trail = try patchRGB(image, at: sample.1)
                let baseTrail = try patchRGB(idle, at: sample.1)
                XCTAssertGreaterThan(head[2], base[2] + 75, "\(dimension): head \(head), idle \(base)")
                XCTAssertGreaterThan(head[2], head[1] + 25, "\(dimension): the beam stays violet, even for a failure")
                XCTAssertGreaterThan(head[0], head[1] + 12)
                XCTAssertGreaterThan(trail[2], baseTrail[2] + 18, "\(dimension): visible trailing light \(trail)")
                XCTAssertLessThan(trail.reduce(0, +), head.reduce(0, +), "\(dimension): trail is dimmer than its head")
            }
            XCTAssertLessThan(try patchRGB(first, at: lastOut.0.head)[2] + 70,
                              try patchRGB(second, at: lastOut.0.head)[2], "There is no second outbound head further ahead")
            XCTAssertLessThan(try patchRGB(first, at: lastBack.0.head)[2] + 70,
                              try patchRGB(second, at: lastBack.0.head)[2], "There is no second return head further ahead")

            let again = try frame(repeated, activity: signals)
            let nextOut = try beam(outgoing, at: repeated).0.head
            XCTAssertGreaterThan(try patchRGB(again, at: nextOut)[2], try patchRGB(idle, at: nextOut)[2] + 75)
            XCTAssertLessThan(try patchRGB(again, at: firstBack.0.head)[2],
                              try patchRGB(first, at: firstBack.0.head)[2] - 75, "The returning link goes still")
        }
    }

    @MainActor
    func testCanvasSuppressesLinkLightWithoutMotionWithoutLivePassOrBeforeCatchUp() throws {
        let worker = invocation("worker", .open)
        let live = session("beam-study-1", agents: [worker])
        let map = try project([live])
        let fit = fittedLayout(map)
        let cluster = try XCTUnwrap(fit.clusters.first)
        let child = try XCTUnwrap(cluster.agents.first)
        let size = fit.bounds.size
        let hub = cluster.hub
        let offsets = [child.id: CGSize(width: 130 + hub.center.x - child.center.x, height: hub.center.y - child.center.y)]
        let layout = SessionMapLayout(map: map, size: size, viewport: SessionMapViewport(), moved: offsets)
        let pending = try project([session(live.key, agents: [worker], readState: .backfilling(remainingBytes: 50))],
                                  map.selection)
        var state = SessionMapSignals()
        state.observe([worker], pass: date(0), now: date(0))
        let sample = date(0.625)
        let signals = [live.key: state]
        for dimension in SessionMapDimension.allCases {
            func sampleLight(_ map: SessionMapContent, animate: Bool, pass: Date?,
                             activity: [String: SessionMapSignals]) throws -> Double {
                let view = SessionMapDrawing(map: map, layout: layout, dimension: dimension, color: .role,
                                             hover: nil, animate: animate, livePass: pass)
                let image = try render(view.canvas(at: sample, signals: activity)
                    .frame(width: size.width, height: size.height).background(Theme.background))
                let samples = try [64, 68, 72, 76].map { x in
                    try patchRGB(image, at: CGPoint(x: hub.center.x + CGFloat(x), y: hub.center.y), radius: 4)[2]
                }
                return try XCTUnwrap(samples.max())
            }
            let idle = try sampleLight(map, animate: true, pass: date(0), activity: [:])
            let active = try sampleLight(map, animate: true, pass: date(0), activity: signals)
            XCTAssertGreaterThan(active, idle + 30, "Positive control: an active caught-up link is lit")
            XCTAssertLessThan(try sampleLight(map, animate: false, pass: date(0), activity: signals), idle + 15,
                              "Hidden or Reduce Motion draws no beam even with state present")
            XCTAssertEqual(try sampleLight(map, animate: true, pass: nil, activity: signals), idle, accuracy: 1,
                           "Backfill has no live pass and cannot draw light")
            XCTAssertEqual(try sampleLight(pending, animate: true, pass: date(0), activity: signals), idle, accuracy: 1,
                           "A network that's still catching up cannot draw a beam")
        }
    }

    @MainActor
    func testSelectingAnotherMainSessionDoesNotLightTheSpaceBetweenHubs() throws {
        let sessions = overviewSessions([0, 0])
        let before = try project(sessions)
        var selection = before.selection
        selection.focus(sessions[1].key)
        let after = try project(sessions, selection)
        XCTAssertEqual(after.focused.id, sessions[1].key)
        let layout = fittedLayout(after)
        let left = layout.clusters[0].hub.center
        let right = layout.clusters[1].hub.center
        let center = CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
        for dimension in SessionMapDimension.allCases {
            let drawing = SessionMapDrawing(map: after, layout: layout, dimension: dimension, color: .role,
                                            hover: nil, animate: true, livePass: date(0))
            for time in [0.25, 0.5, 0.75] {
                let image = try render(drawing.canvas(at: date(time), signals: [:])
                    .frame(width: layout.bounds.width, height: layout.bounds.height))
                let mask = try silhouette(image)
                for row in Int((center.y - 40) * 2)..<Int((center.y + 40) * 2) {
                    let middle = row * image.width + Int(center.x * 2)
                    if mask[(middle - 80)..<(middle + 80)].contains(1) {
                        XCTFail("\(dimension) at \(time): selecting another session drew a connection between the hubs")
                        break
                    }
                }
            }
        }
    }

    @MainActor
    func testNodeMotionMarksStayExactWhenStationaryAndFreezeHighlightedNodesWhenLive() throws {
        let sessions = overviewSessions([7, 42, 3, 2])
        let source = try project(sessions)
        let target = sessions[2].key
        var selection = source.selection
        selection.focus(target)
        let focused = try project(sessions, selection)

        let layout = fittedLayout(focused)
        let slots = layout.clusters.flatMap { [$0.hub] + $0.agents }
        XCTAssertEqual(slots.count, 58, "Exercise every hub and invocation")
        let hovered = SessionMapNode(sessionID: sessions[0].key)
        let worker = try XCTUnwrap(focused.focused.agents.first)
        let inspected = SessionMapNode(sessionID: target, agentID: worker.id)
        selection = focused.selection
        selection.inspect(inspected)
        let withDetails = try project(sessions, selection)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(slots.first { $0.id == hovered }).size, 9)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(slots.first { $0.id == inspected }).size, 9)
        XCTAssertTrue(slots.contains { $0.id.agentID != nil && $0.size < 9 }, "Also exercise nodes too small to animate")

        let samples: [CGFloat] = [0, 0.75, 31_536_000]
        for dimension in SessionMapDimension.allCases {
            let stationary = SessionMapDrawing(map: focused, layout: layout, dimension: dimension, color: .role,
                                               hover: hovered, animate: false, livePass: date(0))
            let live = SessionMapDrawing(map: withDetails, layout: layout, dimension: dimension, color: .role,
                                         hover: hovered, animate: true, livePass: date(0))
            for slot in slots {
                let scenario = "\(dimension.rawValue) \(slot.id)"
                let still = stationary.mark(slot, time: 0)
                XCTAssertEqual(still.center, slot.center, scenario)
                XCTAssertEqual(still.highlighted, slot.id == hovered, scenario)
                for time in samples.dropFirst() {
                    XCTAssertEqual(stationary.mark(slot, time: time), still, "\(scenario) at \(time)")
                }

                let early = live.mark(slot, time: samples[0])
                let late = live.mark(slot, time: samples[1])
                let highlighted = slot.id == hovered || slot.id == inspected
                XCTAssertEqual(early.highlighted, highlighted, scenario)
                XCTAssertEqual(late.highlighted, highlighted, scenario)
                if highlighted || slot.size < 9 {
                    XCTAssertEqual(early.center, slot.center, scenario)
                    for time in samples.dropFirst() {
                        XCTAssertEqual(live.mark(slot, time: time), early, "\(scenario) must freeze at \(time)")
                    }
                } else {
                    XCTAssertNotEqual(early.center, late.center, "\(scenario) must drift with live motion")
                    XCTAssertNotEqual(early.phase, late.phase, "\(scenario) must advance the orientation phase")
                }
            }
        }
    }

    @MainActor
    func testStationaryRasterSilhouettesAreExactAndDetectOnePhysicalPixelOfMovement() throws {
        let sessions = overviewSessions([5, 3, 4, 2])
        let before = try project(sessions)
        let target = sessions[2].key
        var selection = before.selection
        selection.focus(target)
        let map = try project(sessions, selection)
        let width: CGFloat = 440

        for dimension in SessionMapDimension.allCases {
            _ = try stationaryDrawing(map, dimension, .role, width: width, colorMode: .nonLinear)
            let first = try stationaryDrawing(map, dimension, .role, width: width, colorMode: .nonLinear)
            let second = try stationaryDrawing(map, dimension, .role, width: width, colorMode: .nonLinear)
            let shifted = try stationaryDrawing(map, dimension, .role, width: width, shift: 0.5, colorMode: .nonLinear)
            XCTAssertEqual(first.width, 880)
            XCTAssertEqual(second.width, first.width)
            XCTAssertEqual(second.height, first.height)
            XCTAssertEqual(shifted.width, first.width)
            XCTAssertEqual(shifted.height, first.height)

            let mask = try silhouette(first)
            let repeatMask = try silhouette(second)
            let shiftedMask = try silhouette(shifted)
            XCTAssertTrue(mask.contains(0), "The canvas has a transparent background")
            XCTAssertTrue(mask.contains(1), "The canvas contains visible geometry")
            let differences = zip(mask, repeatMask).lazy.filter { $0.0 != $0.1 }.count
            XCTAssertEqual(differences, 0, "\(dimension.rawValue) stationary silhouette pixels changed")
            XCTAssertNotEqual(mask, shiftedMask, "\(dimension.rawValue) missed a one-pixel shift")
            func leftEdge(_ mask: Data) throws -> Int {
                try XCTUnwrap(mask.indices.lazy.filter { mask[$0] != 0 }.map { $0 % first.width }.min())
            }
            XCTAssertEqual(try leftEdge(shiftedMask), try leftEdge(mask) + 1,
                           "\(dimension.rawValue) visible geometry should move right by exactly one physical pixel")
        }
    }

    @MainActor
    func testStationarySpatialDrawingChangesWithSlideAndTwistButDoesNotDrift() throws {
        let map = try project(overviewSessions([5, 3, 4, 2]))
        let size = fittedLayout(map).bounds.size
        let moved = SessionMapViewport().panned(by: CGSize(width: 44, height: -19), in: size, depth: true)
            .rotated(by: 0.4)
        func draw(_ viewport: SessionMapViewport) throws -> CGImage {
            try stationaryDrawing(map, .spatial, .session, width: size.width, colorMode: .nonLinear, viewport: viewport)
        }
        let neutral = try silhouette(draw(SessionMapViewport()))
        let first = try silhouette(draw(moved))
        let second = try silhouette(draw(moved))
        XCTAssertEqual(neutral.count, first.count)
        XCTAssertTrue(first.contains(1), "The moved scene must not go blank")
        XCTAssertNotEqual(first, neutral, "The camera change must reach the drawing")
        XCTAssertEqual(zip(first, second).lazy.filter { $0.0 != $0.1 }.count, 0,
                       "The projected silhouette must be exact at rest")
    }

    @MainActor
    func testRenderedHubColorsFollowSessionIdentityAcrossIsolationReorderAndReopen() throws {
        let a = session("synthetic-colored-a")
        let b = session("synthetic-colored-b")
        let newcomer = session("synthetic-colored-new")
        let original = try project([a, b])
        let reordered = try project([b, a])
        var selection = original.selection
        selection.isolate(b.key)
        let isolated = try project([a, b], selection)
        selection.showAll()
        let returned = try project([b, newcomer, a], selection)
        let reopenedB = session(b.key, title: "Renamed after reopening", last: 4, shutdown: 1, reopenedAt: 3)
        let reopened = try project([newcomer, a, reopenedB], at: 4)
        XCTAssertEqual([original, reordered, isolated, returned, reopened].map { map in
            map.networks.firstIndex { $0.id == b.key }
        }, [1, 0, 1, 1, 2], "The color comparison must actually cross different indices")

        func hubColors(_ map: SessionMapContent) throws -> [String: [Double]] {
            let layout = fittedLayout(map)
            let image = try stationaryDrawing(map, .flat, .session, width: layout.bounds.width, colorMode: .nonLinear)
            return try Dictionary(uniqueKeysWithValues: layout.clusters.map {
                ($0.id, try patchRGB(image, at: $0.hub.center, radius: 2))
            })
        }
        let baseline = try hubColors(original)
        let initialA = try XCTUnwrap(baseline[a.key])
        let initialB = try XCTUnwrap(baseline[b.key])
        XCTAssertGreaterThan(initialA.max() ?? 0, 128, "Sample the drawn core, not an empty area")
        XCTAssertGreaterThan(initialB.max() ?? 0, 128)
        XCTAssertNotEqual(initialA, initialB, "Distinct palette entries must not all render the same color")
        for map in [reordered, isolated, returned, reopened] {
            let actual = try hubColors(map)
            XCTAssertEqual(actual[b.key], initialB)
            XCTAssertEqual(actual[a.key], map.isIsolated ? nil : initialA)
        }
    }

    func testSessionPaletteAgreesInFreshProcess() throws {
        let probe = "AW_TEST_EXPECTED_SESSION_PALETTE"
        let environment = ProcessInfo.processInfo.environment
        let keys = (0..<32).map { "synthetic-palette-\($0)" } + ["synthetic-会话"]
        let colors = keys.map { String(SessionMapDrawing.paletteIndex(for: $0)) }.joined(separator: ",")
        let verified = "Verified synthetic session palette in fresh process"
        if let expected = environment[probe] {
            XCTAssertEqual(colors, expected, "The same session keys must keep their palette entries across processes")
            print(verified)
            return
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "\(NSStringFromClass(Self.self))/\(String(#function).dropLast(2))",
                           Bundle(for: Self.self).bundleURL.path]
        // Pass no credentials, app settings, or deterministic hash seed to the child.
        var childEnvironment = [probe: colors, "PATH": "/usr/bin:/bin"]
        childEnvironment["DEVELOPER_DIR"] = environment["DEVELOPER_DIR"]
        child.environment = childEnvironment
        let output = Pipe()
        child.standardOutput = output
        child.standardError = output
        try child.run()
        let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0, log)
        XCTAssertTrue(log.contains(verified), "The child must run the selected palette check:\n\(log)")
    }

    @MainActor
    func testTerminalCubeColorsRenderInBothSpatialPalettesButLeaveFlatArtworkUnchanged() throws {
        let width: CGFloat = 440
        let focused = session("focused")
        // The positive control needs a green shell as well as a green coder core.
        let activeNetwork = "session-1"
        let original = try project([focused, session(activeNetwork, agents: [invocation("worker", .open, name: "coder")])])
        let slot = try XCTUnwrap(fittedLayout(original, width: width).clusters.last?.agents.first)
        let center = slot.center
        // A 16×16 pixel interior patch at 2×, away from the outer halo and bond.
        let core = CGRect(x: (center.x * 2).rounded() - 8, y: (center.y * 2).rounded() - 8, width: 16, height: 16)
        // The 2D core corner avoids the central role glyph. Sample the
        // straight side of the colored shell separately, away from the bond.
        let coreOffset = slot.size * 0.18
        let flatSamples: [(name: String, rect: CGRect)] = [
            ("core", CGRect(x: ((center.x - coreOffset) * 2).rounded() - 2,
                            y: ((center.y + coreOffset) * 2).rounded() - 2, width: 4, height: 4)),
            ("rim", CGRect(x: ((center.x + slot.size * 0.39) * 2).rounded() - 1,
                           y: (center.y * 2).rounded() - 4, width: 2, height: 8))
        ]
        func drawing(_ state: InvocationState, _ dimension: SessionMapDimension, _ color: SessionMapColor,
                     following: Bool = false) throws -> CGImage {
            let agent = invocation("worker", state, start: -10, end: state == .open ? nil : -5, name: "coder",
                                   followUp: following ? followUp(resume: -2) : nil)
            let map = try project([focused, session(activeNetwork, agents: [agent])])
            XCTAssertEqual(map.networks.last?.agents.map(\.id), [agent.id])
            return try stationaryDrawing(map, dimension, color, width: width,
                                         colorMode: dimension == .flat ? .nonLinear : .extendedLinear)
        }

        for color in SessionMapColor.allCases {
            let active = try meanRGB(drawing(.open, .spatial, color), in: core)
            for state in [InvocationState.completed, .unmatchedCompleted] {
                let grey = try meanRGB(drawing(state, .spatial, color), in: core)
                let peak = grey.max() ?? 0
                XCTAssertLessThan(peak - (grey.min() ?? 0), 8, "\(color)/\(state): grey RGB \(grey)")
                XCTAssertLessThan(peak + 12, active.max() ?? 0, "\(color)/\(state): \(grey) should be dimmer than \(active)")
            }
            for state in [InvocationState.failed, .unmatchedFailed] {
                let red = try meanRGB(drawing(state, .spatial, color), in: core)
                XCTAssertGreaterThan(red[0], max(red[1], red[2]) + 30, "\(color)/\(state): red RGB \(red)")
            }
            let resumed = try meanRGB(drawing(.failed, .spatial, color, following: true), in: core)
            for (resumedChannel, activeChannel) in zip(resumed, active) {
                XCTAssertEqual(resumedChannel, activeChannel, accuracy: 1, "\(color): follow-up uses the active cube palette")
            }

            let flat = try drawing(.open, .flat, color)
            let baseline = try flatSamples.map { try meanRGB(flat, in: $0.rect) }
            for (sample, rgb) in zip(flatSamples, baseline) {
                // Both active palettes are bright green at these samples:
                // blank, disabled grey, or failure red would not pass.
                XCTAssertGreaterThan(rgb[1], 128, "\(color)/\(sample.name): active artwork \(rgb)")
                XCTAssertGreaterThan(rgb[1], rgb[0] + 35, "\(color)/\(sample.name): active palette \(rgb)")
            }
            for state in [InvocationState.completed, .unmatchedCompleted, .failed, .unmatchedFailed] {
                let terminal = try drawing(state, .flat, color)
                for (sample, expected) in zip(flatSamples, baseline) {
                    let actual = try meanRGB(terminal, in: sample.rect)
                    for (channel, (actualChannel, expectedChannel)) in zip(actual, expected).enumerated() {
                        XCTAssertEqual(actualChannel, expectedChannel, accuracy: 1,
                                       "\(color)/\(state)/\(sample.name) channel \(channel): \(actual) versus \(expected)")
                    }
                }
            }
        }
    }

    @MainActor
    func testRendersBothStaticProjectionsAt440PointsWithLocalizedEvidenceAndModelBadges() throws {
        let language = InterfaceLanguage.shared
        let previous = language.language
        let previousLookup = Localization.language
        defer { language.apply(previous); Localization.language = previousLookup }
        let agents = [
            invocation("coding", .open, start: -3, name: "coder", model: "claude-sonnet-4.6"),
            invocation("testing", .completed, end: -9, ordinal: 2, name: "tester", model: "auto",
                       followUp: followUp(resume: -2)),
            invocation("checking", .failed, end: -3, ordinal: 3, name: "reviewer", model: "gpt-5.3-codex"),
            invocation("exploring", .completed, end: -8, ordinal: 4, name: "explore"),
            invocation("planning", .completed, end: -25, ordinal: 5, name: "planner", model: "gemini-3-pro")
        ]
        let focus = session("synthetic-main", title: "Prototype packaging study", model: "gpt-5.3-codex",
                            agents: agents, readState: .notListedThisPass, shutdown: -50, reopenedAt: -30,
                            observer: questionObserver(heartbeat: 0))
        let otherNetworks = [
            session("synthetic-b", title: "Archived import estimates", last: -25, agents: Array(agents.suffix(3)),
                    readState: .sourceNotPresent, shutdown: -25, observer: questionObserver(heartbeat: -120)),
            session("synthetic-c", title: "Snapshot backlog", agents: Array(agents.prefix(4)),
                    readState: .unreadable(.permissionDenied),
                    observer: SessionObserverOverlay(
                        heartbeatAt: date(0),
                        marks: PetSessionActivityMarks(rootTurnEnd: date(-2), idleAborted: true,
                                                       nativeLive: true, nativeObservedRoot: true),
                        usage: nil
                    )),
            session("synthetic-d", title: "Other synthetic session", agents: Array(agents.prefix(2)))
        ]
        let sessions = [focus] + otherNetworks
        var staleFocus = focus
        staleFocus.observer = questionObserver(heartbeat: -120)
        let width: CGFloat = 440
        var previousFlat: Data?
        var previousUnreported: Data?
        var previousAuto: Data?
        for locale in [UILanguage.english, .simplifiedChinese] {
            language.apply(locale)
            let flat = try nativePreview(.flat, sessions: sessions, width: width)
            let spatial = try nativePreview(.spatial, sessions: sessions, width: width)
            let flatPixels = try pixels(flat)
            XCTAssertEqual(flat.width, Int(width * 2))
            XCTAssertGreaterThan(CGFloat(flat.height) / 2, SessionMapLayout.height(for: sessions.count))
            XCTAssertLessThan(flat.height / 2, 380)
            XCTAssertEqual(spatial.width, flat.width)
            XCTAssertEqual(spatial.height, flat.height, "The projection must not move or resize controls")
            XCTAssertNotEqual(flatPixels, try pixels(spatial), "The two projections must draw different artwork")
            let stale = try nativePreview(.flat, sessions: [staleFocus] + otherNetworks, width: width)
            XCTAssertEqual(stale.height, flat.height, "Observer expiry must not resize the map")
            XCTAssertNotEqual(flatPixels, try pixels(stale), "Expiry must visibly remove the observer line")

            let missing = try pixels(render(SessionMapModelBadge(model: nil)))
            let auto = try pixels(render(SessionMapModelBadge(model: "auto")))
            XCTAssertNotEqual(missing, auto, "A reported auto ID is not a missing or inferred model")
            if let previousFlat, let previousUnreported, let previousAuto {
                XCTAssertNotEqual(flatPixels, previousFlat, "The real map should render localized labels")
                XCTAssertNotEqual(missing, previousUnreported, "The no-model badge should render localized copy")
                XCTAssertEqual(auto, previousAuto, "An observed model ID must not be translated")
            }
            (previousFlat, previousUnreported, previousAuto) = (flatPixels, missing, auto)
            print("SESSION_MAP_PREVIEW \(locale.rawValue): \(flat.width / 2)×\(flat.height / 2) pt, both projections")
        }
        XCTAssertEqual(SessionMapModelBadge.familyLabel(for: "claude-sonnet-4.6"), "Claude")
        XCTAssertEqual(SessionMapModelBadge.familyLabel(for: "gpt-5.3-codex"), "GPT")
        XCTAssertNil(SessionMapModelBadge.familyLabel(for: "auto"))
        XCTAssertNil(SessionMapModelBadge.familyLabel(for: "custom-observed-model"))
    }

    @MainActor
    func testNativeSpatialOverviewFitsTwoNetworksWithSevenAndFortyTwoAgents() throws {
        let roles = ["coder", "tester", "reviewer", "discovery", "planner"]
        func variedAgents(_ count: Int) -> [InvocationSnapshot] {
            (0..<count).map { index in
                let state: InvocationState
                switch index % 7 {
                case 0, 4: state = .open
                case 2, 6: state = .failed
                default: state = .completed
                }
                return invocation("call-\(index)", state, start: -60, end: state == .open ? nil : -20,
                                  ordinal: index + 1, name: roles[index % roles.count], model: "claude-sonnet-4.6",
                                  followUp: index % 7 == 3 ? followUp(resume: -2) : nil)
            }
        }
        let sessions = [
            session("sparse", title: "Prototype packaging study", model: "gpt-5.3-codex", agents: variedAgents(7)),
            session("dense", title: "Snapshot backlog", agents: variedAgents(42))
        ]
        let width: CGFloat = 440
        let image = try nativePreview(.spatial, sessions: sessions, width: width)
        XCTAssertEqual(image.width, Int(width * 2))
        XCTAssertGreaterThan(CGFloat(image.height) / 2, SessionMapLayout.height(for: sessions.count))
        XCTAssertLessThan(image.height / 2, 380, "The crowded overview should not grow with agent count")
    }

    @MainActor
    private func nativePreview(_ dimension: SessionMapDimension, sessions: [SessionSnapshot], width: CGFloat) throws -> CGImage {
        // A hidden viewport takes the stationary drawing path without
        // changing system accessibility settings or app preferences.
        try render(SessionMapView(
            sessions: sessions, now: date(0), generatedAt: date(0), visibleHeight: 0, backfilling: false,
            dimension: dimension, color: .role, completedSort: .newestFirst, readFailures: [], observerFreshness: 30
        )
        .frame(width: width)
        .background(Theme.background)
        .coordinateSpace(name: PanelView.agentsViewport))
    }

    @MainActor
    private func stationaryDrawing(_ map: SessionMapContent, _ dimension: SessionMapDimension,
                                   _ color: SessionMapColor, width: CGFloat, shift: CGFloat = 0,
                                   colorMode: ColorRenderingMode = .extendedLinear,
                                   viewport: SessionMapViewport = SessionMapViewport()) throws -> CGImage {
        let size = CGSize(width: width, height: SessionMapLayout.height(for: map.networks.count))
        let layout = SessionMapLayout(map: map, size: size, viewport: viewport, depth: dimension == .spatial)
        return try render(SessionMapDrawing(map: map, layout: layout, dimension: dimension, color: color,
                                            hover: nil, animate: false, livePass: nil)
            .frame(width: width, height: layout.bounds.height)
            .offset(x: shift), colorMode: colorMode)
    }

    @MainActor
    private func render(_ view: some View, colorMode: ColorRenderingMode = .nonLinear) throws -> CGImage {
        let renderer = ImageRenderer(content: view
            .environment(\.locale, Localization.formatLocale)
            .environment(\.colorScheme, .dark))
        renderer.scale = 2
        renderer.colorMode = colorMode
        return try XCTUnwrap(renderer.cgImage, "SwiftUI did not render the synthetic preview")
    }

    private func pixels(_ image: CGImage) throws -> Data {
        try XCTUnwrap(image.dataProvider?.data) as Data
    }

    /// Compare exact occupancy of the visible outline, not RGB gradient or
    /// premultiplication round-off. At least half-opaque pixels define the
    /// silhouette; the soft glow and faint antialias fringe are not geometry.
    private func silhouette(_ image: CGImage) throws -> Data {
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var rgba = Data(count: image.width * image.height * 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                                                  bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                                  space: sRGB, bitmapInfo: info))
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return Data(stride(from: 3, to: rgba.count, by: 4).map { rgba[$0] >= 128 ? 1 : 0 })
    }

    private func meanRGB(_ image: CGImage, in rect: CGRect) throws -> [Double] {
        let patch = try XCTUnwrap(image.cropping(to: rect))
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let count = patch.width * patch.height
        var rgba = [UInt8](repeating: 0, count: count * 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: patch.width, height: patch.height,
                                                  bitsPerComponent: 8, bytesPerRow: patch.width * 4,
                                                  space: sRGB, bitmapInfo: info))
            context.draw(patch, in: CGRect(x: 0, y: 0, width: patch.width, height: patch.height))
        }
        return (0..<3).map { channel in
            Double(stride(from: channel, to: rgba.count, by: 4).reduce(0) { $0 + Int(rgba[$1]) }) / Double(count)
        }
    }

    private func patchRGB(_ image: CGImage, at point: CGPoint, radius: Int = 1) throws -> [Double] {
        let x = Int((point.x * 2).rounded()) - radius
        let y = Int((point.y * 2).rounded()) - radius
        return try meanRGB(image, in: CGRect(x: x, y: y, width: 2 * radius, height: 2 * radius))
    }

    private func fittedLayout(_ map: SessionMapContent, width: CGFloat = 440) -> SessionMapLayout {
        let size = CGSize(width: width, height: SessionMapLayout.height(for: map.networks.count))
        return SessionMapLayout(map: map, size: size, viewport: SessionMapViewport())
    }

    private func slot(_ id: SessionMapNode, in layout: SessionMapLayout) throws -> SessionMapLayout.Slot {
        try XCTUnwrap(layout.clusters.flatMap { [$0.hub] + $0.agents }.first { $0.id == id }, "Missing \(id)")
    }

    private func assertSamePoint(_ actual: CGPoint, _ expected: CGPoint, _ scenario: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(hypot(actual.x - expected.x, actual.y - expected.y), 0, accuracy: 0.001,
                       scenario, file: file, line: line)
    }

    private func overviewSessions(_ counts: [Int]) -> [SessionSnapshot] {
        counts.enumerated().map { index, count in
            let agents = (0..<count).map { invocation("call-\($0)", .open, start: -10, ordinal: $0 + 1) }
            return session("session-\(index)", agents: agents)
        }
    }

    private func project(
        _ sessions: [SessionSnapshot], _ selection: SessionMapSelection = SessionMapSelection(),
        read: Set<ReadFailureIdentity> = [], at time: TimeInterval = 0
    ) throws -> SessionMapContent {
        try XCTUnwrap(SessionMapContent(sessions: sessions, selection: selection, completedSort: .newestFirst,
                                        readFailures: read, now: date(time)))
    }

    private func date(_ seconds: TimeInterval) -> Date { epoch.addingTimeInterval(seconds) }

    private func session(
        _ key: String, title: String = "Same synthetic title", model: String? = nil,
        first: TimeInterval = -100, last: TimeInterval = 0,
        agents: [InvocationSnapshot] = [], readState: SessionReadState = .caughtUp,
        shutdown: TimeInterval? = nil, reopenedAt: TimeInterval? = nil, observer: SessionObserverOverlay? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(key: key, observedTitle: BoundedText(title), titleSource: .workspaceName,
                        firstEventAt: date(first), lastEventAt: date(last), records: 10, latestSelectedModel: model,
                        models: [], shutdownRecords: shutdown == nil ? 0 : 1, lastShutdownAt: shutdown.map(date),
                        invocations: agents, perCallUsage: [], summaryUsage: [], subagentSelfReportedTotal: TokenStat(),
                        readState: readState,
                        mainLifecycle: MainSessionLifecycle(latestOpeningAt: reopenedAt.map(date),
                                                            latestShutdownAt: shutdown.map(date),
                                                            shutdownObserved: shutdown != nil, reconstruction: .complete),
                        observer: observer)
    }

    private func questionObserver(heartbeat: TimeInterval, oldestHeartbeat: TimeInterval? = nil) -> SessionObserverOverlay {
        SessionObserverOverlay(heartbeatAt: date(heartbeat),
                               marks: PetSessionActivityMarks(inputRequested: date(heartbeat - 2), nativeLive: true),
                               usage: nil, oldestHeartbeatAt: oldestHeartbeat.map(date))
    }

    private func invocation(
        _ id: String, _ state: InvocationState, start: TimeInterval? = nil, end: TimeInterval? = nil, ordinal: Int = 1,
        name: String = "Synthetic worker", model: String? = nil, followUp: SubagentFollowUp? = nil
    ) -> InvocationSnapshot {
        InvocationSnapshot(id: id, ordinal: ordinal, agentName: name, agentDisplayName: name, model: model,
                           state: state, shutdownRecordedAfterStart: false, repeatedLifecycleRecords: false,
                           startedAt: start.map(date), endedAt: end.map(date), selfReportedDurationMs: nil,
                           selfReportedTotalTokens: nil, spawningToolStartObserved: false,
                           agentDescription: .notCaptured, taskTitle: .notCaptured, assignment: .notCaptured,
                           followUp: followUp)
    }

    private func followUp(resume: TimeInterval, activity: TimeInterval? = nil) -> SubagentFollowUp {
        let latest = max(resume, activity ?? resume)
        return SubagentFollowUp(lastEvidenceAt: date(latest), latestEvidence: latest > resume ? .activity : .resume,
                                resumedAt: date(resume), lastActivityAt: activity.map(date),
                                expiresAt: date(latest + 300), timeout: 300)
    }
}
