import Foundation
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

/// Synthetic snapshots and UUID-scoped defaults only. No AppModel, app
/// launch, source discovery, session logs, network, or user preferences.
final class ReadFailedAgentsC1Tests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testIdentityUsesSessionAndInvocationNotMutableDisplayFields() throws {
        let original = try XCTUnwrap(ReadFailureIdentity(
            sessionKey: "synthetic-session", invocation: invocation("failed-a", .failed)
        ))
        let refreshed = invocation("failed-a", .failed, ordinal: 99, name: "Renamed synthetic worker")
        XCTAssertEqual(ReadFailureIdentity(sessionKey: "synthetic-session", invocation: refreshed), original)
        XCTAssertEqual(ReadFailureIdentity(
            sessionKey: "synthetic-session", invocation: invocation("failed-a", .unmatchedFailed)
        ), original, "Observing a previously missing start must not change acknowledgement identity")
        XCTAssertNotEqual(ReadFailureIdentity(
            sessionKey: "another-synthetic-session", invocation: refreshed
        ), original)
        XCTAssertNotEqual(ReadFailureIdentity(
            sessionKey: "synthetic-session", invocation: invocation("failed-b", .failed)
        ), original, "Repeated invocations with the same name and ordinal stay independent")
        XCTAssertNotEqual(
            ReadFailureIdentity(sessionKey: "a|b", invocation: invocation("c", .failed)),
            ReadFailureIdentity(sessionKey: "a", invocation: invocation("b|c", .failed)),
            "Identity fields must not collide through delimiter concatenation"
        )
    }

    func testOnlyInactiveFailedAndUnmatchedFailedAreEligible() {
        for state in InvocationState.allCases {
            let value = invocation("synthetic-\(state.rawValue)", state)
            XCTAssertEqual(ReadFailureIdentity(sessionKey: "synthetic-session", invocation: value) != nil,
                           state == .failed || state == .unmatchedFailed, state.rawValue)
            XCTAssertNil(ReadFailureIdentity(
                sessionKey: "synthetic-session",
                invocation: invocation(value.id, state, followUp: followUp)
            ), "An open or follow-up-active row must never offer acknowledgement: \(state)")
        }
        XCTAssertNil(ReadFailureIdentity(sessionKey: "", invocation: invocation("failed-a", .failed)))
        XCTAssertNil(ReadFailureIdentity(sessionKey: "synthetic-session", invocation: invocation("", .failed)))
    }

    func testAcknowledgingEitherFailureImmediatelyMovesOnlyThatInvocationAndPreservesHistory() throws {
        let resumed = InvocationState.allCases.filter { $0 != .open }.map {
            invocation("resumed-\($0.rawValue)", $0, followUp: followUp)
        }
        let value = session(invocations: [
            invocation("failed-a", .failed), invocation("conflict", .conflicting),
            invocation("open", .open), invocation("failed-b", .failed),
            invocation("unmatched-failed", .unmatchedFailed),
            invocation("done", .completed), invocation("unmatched-done", .unmatchedCompleted)
        ] + resumed)
        let originalIDs = value.invocations.map(\.id)
        let originalStates = value.invocations.map(\.state)
        let originalTokens = value.invocations.map(\.selfReportedTotalTokens)
        let problemIDs = ["failed-a", "conflict", "failed-b", "unmatched-failed"]
        XCTAssertEqual(partition(value, read: []).unread.map(\.id), problemIDs)
        XCTAssertTrue(partition(value, read: []).read.isEmpty)

        for selectedID in ["failed-a", "unmatched-failed"] {
            let selected = try XCTUnwrap(value.invocations.first { $0.id == selectedID })
            let identity = try XCTUnwrap(ReadFailureIdentity(sessionKey: value.key, invocation: selected))
            var read: Set<ReadFailureIdentity> = []
            XCTAssertTrue(read.insert(identity).inserted)
            XCTAssertFalse(read.insert(identity).inserted, "A repeated acknowledgement is idempotent")
            XCTAssertEqual(read.count, 1)
            let groups = partition(value, read: read)
            XCTAssertEqual(groups.unread.map(\.id), problemIDs.filter { $0 != selectedID })
            XCTAssertEqual(groups.read.map(\.id), [selectedID])
            XCTAssertEqual(groups.read.first?.state, selected.state)
            XCTAssertEqual(groups.read.first?.state.shortName, selected.state == .failed ? "Failed" : "Failed*")
            XCTAssertEqual(value.activeAgents.map(\.id), ["open"] + resumed.map(\.id))
            XCTAssertEqual(value.completedAgents.map(\.id), ["done", "unmatched-done"])
            XCTAssertEqual(value.openInvocations, 1)
            XCTAssertEqual(value.followUpActiveInvocations, 5)
            XCTAssertEqual(value.activeInvocations, 6)
            let displayed = value.activeAgents + groups.unread + groups.read + value.completedAgents
            XCTAssertEqual(displayed.count, value.invocations.count)
            XCTAssertEqual(Set(displayed.map(\.id)), Set(originalIDs))
            XCTAssertEqual(Set(displayed.map(\.id)).count, displayed.count, "No missing or duplicate row")
            XCTAssertEqual(value.invocations.map(\.id), originalIDs)
            XCTAssertEqual(value.invocations.map(\.state), originalStates)
            XCTAssertEqual(value.invocations.map(\.selfReportedTotalTokens), originalTokens)
            let otherSession = session(key: "another-synthetic-session", invocations: [selected])
            XCTAssertEqual(partition(otherSession, read: read).unread.map(\.id), [selectedID])
            XCTAssertTrue(partition(otherSession, read: read).read.isEmpty)
        }
    }

    func testSavedAcknowledgementCannotHideActiveFollowUpOrConflictingTerminalRecords() throws {
        for state in [InvocationState.failed, .unmatchedFailed] {
            let failed = invocation("failed-a", state)
            let value = session(invocations: [failed])
            let read: Set<ReadFailureIdentity> = [
                try XCTUnwrap(ReadFailureIdentity(sessionKey: value.key, invocation: failed))
            ]
            let active = session(invocations: [invocation(failed.id, state, followUp: followUp)])
            XCTAssertEqual(active.activeAgents.map(\.id), [failed.id])
            XCTAssertEqual(active.activeAgents.first?.state, state, "Follow-up is an overlay, not completion")
            XCTAssertTrue(partition(active, read: read).read.isEmpty)
            XCTAssertTrue(partition(active, read: read).unread.isEmpty)
            XCTAssertEqual(partition(value, read: read).read.map(\.id), [failed.id],
                           "An inactive failed row retains its acknowledgement")
            let conflict = session(invocations: [invocation(failed.id, .conflicting)])
            XCTAssertEqual(partition(conflict, read: read).unread.map(\.id), [failed.id])
            XCTAssertTrue(partition(conflict, read: read).read.isEmpty)
            let completed = session(invocations: [invocation(failed.id, .completed)])
            XCTAssertEqual(completed.completedAgents.map(\.id), [failed.id])
            XCTAssertTrue(partition(completed, read: read).read.isEmpty)
        }
    }

    func testIsolatedPreferencesReloadOnlyStableIdentitiesAndClearLocally() throws {
        try withIsolatedDefaults { defaults, suite in
            XCTAssertTrue(PresentationPreferences.loadReadFailures(defaults: defaults).isEmpty)
            XCTAssertNil(defaults.persistentDomain(forName: suite), "Loading must not persist anything")
            let read: Set<ReadFailureIdentity> = [
                try XCTUnwrap(ReadFailureIdentity(sessionKey: "synthetic-b", invocation: invocation("call-z", .failed))),
                try XCTUnwrap(ReadFailureIdentity(sessionKey: "synthetic-a", invocation: invocation("call-z", .failed))),
                try XCTUnwrap(ReadFailureIdentity(sessionKey: "synthetic-a", invocation: invocation("call-a", .unmatchedFailed)))
            ]
            PresentationPreferences.saveReadFailures(read, defaults: defaults)
            let restartedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            XCTAssertEqual(PresentationPreferences.loadReadFailures(defaults: restartedDefaults), read)
            let domain = try XCTUnwrap(restartedDefaults.persistentDomain(forName: suite))
            XCTAssertEqual(Set(domain.keys), [PresentationPreferences.readFailuresKey])
            let bytes = try XCTUnwrap(domain[PresentationPreferences.readFailuresKey] as? Data)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [[String: String]])
            XCTAssertEqual(payload.map { $0["sessionKey"] }, ["synthetic-a", "synthetic-a", "synthetic-b"])
            XCTAssertEqual(payload.map { $0["invocationID"] }, ["call-a", "call-z", "call-z"])
            for record in payload {
                XCTAssertEqual(Set(record.keys), ["sessionKey", "invocationID"], "No state, name, or session payload")
            }
            PresentationPreferences.saveReadFailures([], defaults: restartedDefaults)
            let clearedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            XCTAssertTrue(PresentationPreferences.loadReadFailures(defaults: clearedDefaults).isEmpty)
        }
    }

    func testMalformedPreferencesFailClosedAndEmptyOrDuplicateIdentitiesAreFiltered() throws {
        try withIsolatedDefaults { defaults, _ in
            defaults.set("wrong stored type", forKey: PresentationPreferences.readFailuresKey)
            XCTAssertTrue(PresentationPreferences.loadReadFailures(defaults: defaults).isEmpty)
            for json in ["not JSON", "{}", "null", #"[{"sessionKey":"synthetic-session"}]"#] {
                let bytes = Data(json.utf8)
                defaults.set(bytes, forKey: PresentationPreferences.readFailuresKey)
                XCTAssertTrue(PresentationPreferences.loadReadFailures(defaults: defaults).isEmpty, json)
                XCTAssertEqual(defaults.data(forKey: PresentationPreferences.readFailuresKey), bytes,
                               "Loading invalid preferences must not overwrite them")
            }
            defaults.set(Data("""
            [{"sessionKey":"","invocationID":"failed-a"},
             {"sessionKey":"synthetic-session","invocationID":""},
             {"sessionKey":"synthetic-session","invocationID":"failed-a"},
             {"sessionKey":"synthetic-session","invocationID":"failed-a"}]
            """.utf8), forKey: PresentationPreferences.readFailuresKey)
            let expected = try XCTUnwrap(ReadFailureIdentity(
                sessionKey: "synthetic-session", invocation: invocation("failed-a", .failed)
            ))
            XCTAssertEqual(PresentationPreferences.loadReadFailures(defaults: defaults), [expected])
        }
    }

    func testCompiledViewSourceWiresVisibleActionAndInitiallyCollapsedReadFailures() throws {
        // Structural guard only, not a claim of rendered visibility or a UI
        // click. Production SessionCard helpers are private; no GUI host is used.
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let app = package.appendingPathComponent("Sources/CopilotAgentsMonitoring")
        let views = try String(contentsOf: app.appendingPathComponent("Views/SessionViews.swift"), encoding: .utf8)
        for expected in [
            "readFailures: $model.readFailures",
            "@State private var showReadFailures = false",
            "invocationRows(session.activeAgents)",
            "invocationRows(session.problemAgents.filter { !isReadFailure($0) }, allowMarkAsRead: true)",
            "let read = session.problemAgents.filter { isReadFailure($0) }",
            "DisclosureGroup(isExpanded: $showReadFailures)",
            "invocationRows(read)",
            #"Text(verbatim: L("Read failures ({0})", read.count))"#,
            "return { _ = readFailures.insert(identity) }",
            "markAsRead: allowMarkAsRead ? markAsReadAction(invocation) : nil",
            #"Button(L("Mark as read"), action: markAsRead)"#,
            "Chip(text: LD(invocation.state.shortName), tint: Theme.color(for: invocation.state))"
        ] {
            XCTAssertTrue(views.contains(expected), "Read-failure UI wiring missing: \(expected)")
        }
        let model = try String(contentsOf: app.appendingPathComponent("AppModel.swift"), encoding: .utf8)
        XCTAssertTrue(model.contains(
            "@Published var readFailures: Set<ReadFailureIdentity> = PresentationPreferences.loadReadFailures()"
        ))
        XCTAssertTrue(model.contains("PresentationPreferences.saveReadFailures(readFailures)"))
    }

    private func invocation(
        _ id: String, _ state: InvocationState, ordinal: Int = 1,
        name: String = "Synthetic worker", followUp: SubagentFollowUp? = nil
    ) -> InvocationSnapshot {
        InvocationSnapshot(
            id: id, ordinal: ordinal, agentName: name, agentDisplayName: name, model: nil, state: state,
            shutdownRecordedAfterStart: false, repeatedLifecycleRecords: false,
            startedAt: now.addingTimeInterval(-10), endedAt: state == .open ? nil : now,
            selfReportedDurationMs: 10_000, selfReportedTotalTokens: 42,
            spawningToolStartObserved: false, agentDescription: .notCaptured,
            taskTitle: .notCaptured, assignment: .notCaptured, followUp: followUp
        )
    }

    private func session(
        key: String = "synthetic-session", invocations: [InvocationSnapshot]
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: key, firstEventAt: now, lastEventAt: now, records: 8,
            latestSelectedModel: nil, models: [], shutdownRecords: 0, lastShutdownAt: nil,
            invocations: invocations, perCallUsage: [], summaryUsage: [],
            subagentSelfReportedTotal: TokenStat(), readState: .caughtUp
        )
    }

    private var followUp: SubagentFollowUp {
        SubagentFollowUp(
            lastEvidenceAt: now, latestEvidence: .resume, resumedAt: now, lastActivityAt: nil,
            expiresAt: now.addingTimeInterval(300), timeout: 300
        )
    }

    private func partition(
        _ session: SessionSnapshot, read: Set<ReadFailureIdentity>
    ) -> (unread: [InvocationSnapshot], read: [InvocationSnapshot]) {
        // Exercise production identity eligibility and collector partitions.
        // The source guard above separately checks SessionCard uses this split.
        func isRead(_ invocation: InvocationSnapshot) -> Bool {
            guard let identity = ReadFailureIdentity(sessionKey: session.key, invocation: invocation) else { return false }
            return read.contains(identity)
        }
        return (session.problemAgents.filter { !isRead($0) }, session.problemAgents.filter(isRead))
    }

    private func withIsolatedDefaults(
        _ checks: (UserDefaults, String) throws -> Void
    ) throws {
        let suite = "ReadFailedAgentsC1Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try checks(defaults, suite)
    }
}
