import Combine
import Foundation
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

// Headless: fake snapshots/availability, private temporary defaults, a
// manually advanced clock and cancellable manually released sleeps.
// No AppModel, GUI, collector service, actual logs or model/network service.
final class PetExpressionControllerC1Tests: XCTestCase {
    @MainActor
    func testHeaderAmbientGateAppliesToShownAccentAndFocusFallbackButNotHiddenHeaderOrDesktopPair() async throws {
        for scenario in ["visibleAccent", "hiddenAccent", "pairedFocus", "visibleFallback", "hiddenFallback"] {
            let lease = PetAmbientIdleLease()
            let sink = ChoiceAnimationSink(acceptsAnimation: !scenario.hasSuffix("Fallback"))
            let choices = ControlledChoiceRequester()
            let h = ExpressionControllerHarness(
                choiceRequester: { query, prompt in await choices.request(query, prompt) },
                animationSink: sink, headerLease: lease
            )
            let origin = h.clock
            var header = PetHeaderRhythm()
            func frame(_ seconds: TimeInterval) {
                header.observe(nil, factualState: .idle, statusIsHealth: false, completionReactions: false,
                               canAnimate: true, now: origin.addingTimeInterval(seconds), ambientInterval: 20,
                               decorativeSpacing: 6, log: nil, idleLease: lease, random: { _ in 3 })
            }
            for time in [0.0, 5, 10, 15, 20] { frame(time) }
            let ambient = try XCTUnwrap(header.displayedCue)
            XCTAssertEqual(ambient.startedAt, origin.addingTimeInterval(20))
            XCTAssertEqual(ambient.row, .idle)
            h.headerVisible = !scenario.hasPrefix("hidden")
            h.publish()
            await drainExpressionTasks()
            h.advance(24)
            h.publish([.workStarted])
            await drainExpressionTasks()
            let focus = scenario == "pairedFocus" || scenario.hasSuffix("Fallback")
            choices.reply(0, .init(expression: focus ? .focus : .nod, animation: focus ? .work : .none))
            await drainExpressionTasks()
            switch scenario {
            case "visibleAccent", "visibleFallback":
                XCTAssertNil(h.controller.headerOverlay, scenario)
                XCTAssertNil(h.content.expression, scenario)
            case "pairedFocus":
                XCTAssertNotNil(sink.active, "the visible header cannot block a pose only the desktop shows")
                sink.start(at: h.clock)
                XCTAssertEqual(h.content.expression?.expression, .focus)
                XCTAssertNil(h.controller.headerOverlay)
            default:
                XCTAssertEqual(h.controller.headerOverlay?.expression, focus ? .focus : .nod)
            }
            XCTAssertEqual(lease.decorativeStart(of: .header), ambient.startedAt,
                           "blocked or desktop-only accents must not alter the header time")
            choices.replyAll()
            await h.finish()
        }
    }

    @MainActor
    func testActualVisibleHeaderAccentDefersAmbientUntilSpacingBoundary() async throws {
        let lease = PetAmbientIdleLease()
        let h = ExpressionControllerHarness(headerLease: lease)
        h.headerVisible = true
        let origin = h.clock
        var header = PetHeaderRhythm()
        func frame(_ seconds: TimeInterval) {
            header.observe(nil, factualState: .idle, statusIsHealth: false, completionReactions: false,
                           canAnimate: true, now: origin.addingTimeInterval(seconds), ambientInterval: 20,
                           decorativeSpacing: 6, log: nil, idleLease: lease, random: { _ in 3 })
        }
        for time in [0.0, 5, 10, 15] { frame(time) }
        h.publish()
        await drainExpressionTasks()
        h.advance(17)
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.requests.reply(0, .nod)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.headerOverlay?.expression, .nod)
        XCTAssertEqual(lease.decorativeStart(of: .header), h.clock)
        XCTAssertNil(lease.decorativeStart(of: .desktop), "the two surfaces have independent pacing")
        for seconds in [20.0, 22.999] {
            frame(seconds)
            XCTAssertNil(header.displayedCue, "model accent at +17 prevents earlier ambient start")
        }
        frame(23)
        XCTAssertEqual(try XCTUnwrap(header.displayedCue).startedAt, origin.addingTimeInterval(23))
        await h.finish()
    }

    @MainActor
    func testInjectedChoiceRequesterUsesSameAnonymousPromptAcrossProviderSelectionsAndRejectsInvalidAnimation() async {
        var prompts: [String] = []
        for provider in [PetExpressionProvider.appleIntelligence, .integratedQwen, .legacyOllama] {
            let choices = ControlledChoiceRequester()
            let sink = ChoiceAnimationSink()
            let log = PetActivityLogStore()
            let h = ExpressionControllerHarness(
                choiceRequester: { query, prompt in await choices.request(query, prompt) },
                animationSink: sink, activityLog: log
            )
            if provider != .legacyOllama { h.controller.setProvider(provider) }
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted, .subagentActive], agentRole: .review)
            await drainExpressionTasks()
            XCTAssertEqual(choices.calls.first?.query, .init(event: .subagentActive, agentRole: .review))
            if let prompt = choices.calls.first?.prompt { prompts.append(prompt) }
            choices.reply(0, .init(expression: .focus, animation: .work))
            await drainExpressionTasks()
            XCTAssertNil(h.controller.overlay, "A requested but unstarted animation has no paired target")
            sink.start(at: h.clock)
            XCTAssertEqual(h.controller.overlay?.expression, .focus)
            XCTAssertEqual(sink.requests.map(\.animation), [.work], "An explicit allowed choice beats the role fallback")
            XCTAssertEqual(sink.requests.first?.liveTokens, [1, 2])
            XCTAssertEqual(sink.requests.first?.freshness, 6)
            h.advance(11)
            h.publish([.workStarted])
            await drainExpressionTasks()
            // A test seam returning an invalid animation must be rejected just
            // like raw model text; no allowed accent may sneak through with it.
            choices.reply(1, .init(expression: .focus, animation: .review))
            await drainExpressionTasks()
            XCTAssertEqual(sink.requests.count, 1)
            XCTAssertNil(h.controller.overlay)
            XCTAssertEqual(log.log.entries.last?.event, .accentAnswered(.noValidAnswer))
            choices.replyAll()
            await h.finish()
        }
        XCTAssertEqual(prompts.count, 3)
        XCTAssertEqual(Set(prompts).count, 1, "One bounded category prompt for all provider selections")
        // This override deliberately bypasses provider routing. Real-center
        // availability/routing is covered in PetLocalModelCenterC1Tests.
    }

    @MainActor
    func testStandaloneFocusKeepsSampledLifetimeWithoutASinkOrWhenItsPoseIsUnsupported() async {
        for (lifetime, refusesPose) in [(15.0, false), (30.0, true)] {
            // All valid desktop atlases have the known rows. Simulate a sink
            // refusing the contextual row without constructing an invalid atlas.
            let sink = refusesPose ? ChoiceAnimationSink(acceptsAnimation: false) : nil
            var draws: [ClosedRange<Double>] = []
            let h = ExpressionControllerHarness(animationSink: sink, random: { range in
                draws.append(range)
                return draws.count == 1 ? lifetime : (45 - lifetime)
            })
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.subagentActive], agentRole: .planTest)
            await drainExpressionTasks()
            h.requests.reply(0, .focus)
            await drainExpressionTasks()

            let overlay = h.controller.overlay
            XCTAssertEqual(overlay?.expression, .focus)
            XCTAssertEqual(overlay?.symbolName, "scope")
            XCTAssertEqual(overlay?.bobs, false)
            XCTAssertEqual(overlay?.expiresAt, h.clock.addingTimeInterval(lifetime))
            XCTAssertEqual(h.content.expression, overlay)
            XCTAssertEqual(h.controller.headerOverlay, overlay, "Standalone Focus is also visible on the header")
            XCTAssertEqual(draws, [15...30], "Do not resample when a pose is refused")
            if let sink { XCTAssertEqual(sink.requests.map(\.animation), [.wait]) }
            XCTAssertTrue(h.delays.hasWait(lifetime))

            h.advance(lifetime - 0.125)
            XCTAssertEqual(h.content.expression, overlay, "The target is still present just before its deadline")
            h.advance(0.125)
            h.delays.wake(lifetime)
            await drainExpressionTasks()
            XCTAssertNil(h.controller.overlay)
            XCTAssertNil(h.controller.headerOverlay)
            XCTAssertNil(h.content.expression)
            XCTAssertEqual(h.controller.requestsStarted, 1)
            await h.finish()
        }
    }

    @MainActor
    func testOnlyAnAcceptedNewContextClearsStandaloneFocusEvenWhenItCannotRequest() async {
        for (accent, allowsNewRequest) in [(PetExpression.focus, true), (.focus, false), (.nod, true)] {
            let log = PetActivityLogStore()
            let h = ExpressionControllerHarness(activityLog: log)
            h.completions = false
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted])
            await drainExpressionTasks()
            h.requests.reply(0, accent)
            await drainExpressionTasks()
            let original = h.controller.headerOverlay
            let lifetime = accent == .focus ? 15.0 : 2.5
            XCTAssertEqual(original?.expression, accent)
            XCTAssertTrue(h.delays.hasWait(lifetime))

            h.publish() // Exact duplicate.
            h.advance(0.5)
            h.publish() // New snapshot, same observation tokens.
            h.advance(0.5)
            h.publish([.subagentCompleted]) // Dropped: completion reactions are off.
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.headerOverlay, original)
            XCTAssertTrue(h.delays.hasWait(lifetime))
            XCTAssertFalse(log.log.entries.contains { $0.event == .accentRemoved(.replaced) })

            // No gate-change notification yet: exercise the accepted snapshot
            // path, including replacement before its own presentation check.
            h.allowsAccent = allowsNewRequest
            h.advance(0.5)
            h.publish([.workAdded])
            await drainExpressionTasks()
            XCTAssertEqual(h.requests.calls.count, 1, "The new context is on cooldown or ineligible")
            if accent == .focus {
                XCTAssertNil(h.controller.headerOverlay)
                XCTAssertNil(h.content.expression)
                XCTAssertFalse(h.delays.hasWait(lifetime))
            } else {
                XCTAssertEqual(h.controller.headerOverlay, original)
                XCTAssertEqual(h.content.expression, original)
                XCTAssertTrue(h.delays.hasWait(lifetime))
            }
            let shared = log.log.entries.filter { $0.surface == .shared }.map(\.event)
            var expected: [PetActivityLogEvent] = [.accentRequested(.workStarted), .accentAnswered(.accent(accent)), .accentShown(accent)]
            if accent == .focus { expected.append(.accentRemoved(.replaced)) }
            if !allowsNewRequest { expected.append(.accentSkipped(.notPresentable)) }
            XCTAssertEqual(shared, expected)

            h.advance(lifetime)
            h.publish() // Same tokens at the original target deadline.
            h.delays.wake(lifetime)
            await drainExpressionTasks()
            XCTAssertNil(h.controller.headerOverlay)
            XCTAssertNil(h.content.expression)
            XCTAssertEqual(log.log.entries.filter { $0.event == .accentRemoved(.replaced) }.count, accent == .focus ? 1 : 0)
            XCTAssertEqual(h.requests.calls.count, 1)
            await h.finish()
        }
    }

    @MainActor
    func testNotPresentableStartCancelsOnlyItsOwnStillLivePose() async {
        for replaced in [false, true] {
            let choices = ControlledChoiceRequester()
            let sink = ChoiceAnimationSink()
            let log = PetActivityLogStore()
            let h = ExpressionControllerHarness(
                choiceRequester: { query, prompt in await choices.request(query, prompt) },
                animationSink: sink, activityLog: log
            )
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted])
            await drainExpressionTasks()
            choices.reply(0, .init(expression: .focus))
            await drainExpressionTasks()
            XCTAssertEqual(sink.active?.animation, .work)
            XCTAssertNil(h.controller.overlay)

            // The sink reports a rendered start, but the controller can no
            // longer present. No change notification has invalidated it yet.
            h.visible = false
            sink.start(at: h.clock)
            if replaced {
                // Same main-actor turn: the renderer has already ended this
                // pair and installed another pose by the deferred cancel.
                XCTAssertTrue(sink.playModelAnimation(.init(
                    animation: .review, detectedAt: h.clock, freshness: 6, liveTokens: []
                )))
            }
            await drainExpressionTasks()
            XCTAssertEqual(sink.active?.animation, replaced ? .review : nil)
            XCTAssertEqual(sink.interruptions, replaced ? [] : [.notPresentable])
            XCTAssertNil(h.controller.headerOverlay)
            XCTAssertNil(h.content.expression)
            XCTAssertFalse(h.delays.hasWait(15))
            XCTAssertEqual(log.log.entries.filter { $0.surface == .shared }.map(\.event), [
                .accentRequested(.workStarted), .accentAnswered(.accent(.focus)),
                .accentShown(.focus), .accentRemoved(.notPresentable)
            ])
            choices.replyAll()
            await h.finish()
        }
    }

    @MainActor
    func testModelPoseDoesNotApplyAfterNewAnonymousContextSupersedesInFlightQuery() async {
        // Also exercise the symbolic (focus) and bobbing (nod) accents:
        // neither half of an otherwise valid choice may answer old context.
        for expression in [PetExpression.none, .focus, .nod] {
            let choices = ControlledChoiceRequester()
            let sink = ChoiceAnimationSink()
            let log = PetActivityLogStore()
            let h = ExpressionControllerHarness(
                choiceRequester: { query, prompt in await choices.request(query, prompt) },
                animationSink: sink, activityLog: log
            )
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.subagentActive], agentRole: .review)
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.subagentActive], agentRole: .planTest)
            await drainExpressionTasks()
            choices.reply(0, .init(expression: expression, animation: .review))
            await drainExpressionTasks()
            XCTAssertTrue(sink.requests.isEmpty, "A fresh-in-time but superseded review context must not render late")
            XCTAssertNil(h.controller.overlay)
            XCTAssertNil(h.content.expression)
            XCTAssertNil(h.content.expression?.symbolName)
            XCTAssertFalse(h.content.expression?.bobs ?? false)
            XCTAssertFalse(h.delays.hasWait(2.5) || h.delays.hasWait(15),
                           "A replaced answer never schedules an accent lifetime")
            XCTAssertEqual(choices.calls.count, 1, "No concurrent replacement; existing cooldown/join protections remain")
            var expected: [PetActivityLogEvent] = [
                .accentRequested(.subagentActive), .accentAnswered(.animation(.review, expression: expression))
            ]
            if expression != .none { expected.append(.accentSkipped(.replaced)) }
            expected.append(.modelAnimationSkipped(.review, .replaced))
            let shared = log.log.entries.filter { $0.surface == .shared }
            XCTAssertEqual(shared.map(\.event), expected, "A valid but replaced answer is not an error or an applied pose")
            XCTAssertTrue(shared.allSatisfy { $0.links == [1] && $0.unlinkedSources == 0 },
                          "Replacement decisions refer to the original review observation")
            XCTAssertFalse(log.log.entries.contains { $0.event == .accentShown(expression) })
            let saved = log.log.entries
            h.advance(0.125)
            h.publish() // Unchanged tokens cannot replay the replaced answer.
            await drainExpressionTasks()
            XCTAssertEqual(log.log.entries, saved)
            XCTAssertTrue(sink.requests.isEmpty)
            XCTAssertNil(h.controller.overlay)
            XCTAssertEqual(choices.calls.count, 1)
            choices.replyAll()
            await h.finish()
        }
    }

    @MainActor
    func testAnimationAnswerExpiredOrReturnedAfterCancellationNeverReachesSink() async {
        for cancelled in [false, true] {
            let choices = ControlledChoiceRequester()
            let sink = ChoiceAnimationSink()
            let h = ExpressionControllerHarness(
                choiceRequester: { query, prompt in await choices.request(query, prompt) }, animationSink: sink
            )
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.subagentActive], agentRole: .planTest)
            await drainExpressionTasks()
            if cancelled { h.block(0) } else { h.advance(6.001) }
            await drainExpressionTasks()
            choices.reply(0, .init(expression: .focus, animation: .wait))
            await drainExpressionTasks()
            XCTAssertTrue(sink.requests.isEmpty)
            XCTAssertNil(h.controller.overlay)
            choices.replyAll()
            await h.finish()
        }
    }

    @MainActor
    func testDisabledDefaultStrictPreferenceAndOnlyExplicitProviderChoiceIsPersisted() async {
        let h = ExpressionControllerHarness(enabled: false)
        XCTAssertFalse(h.controller.isEnabled)
        XCTAssertNil(h.defaults.object(forKey: PresentationPreferences.petExpressionsKey))
        h.publish([.workStarted])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 0)
        h.controller.setProvider(.appleIntelligence)
        XCTAssertEqual(h.controller.provider, .appleIntelligence)
        XCTAssertEqual(h.defaults.string(forKey: PresentationPreferences.petExpressionProviderKey), "apple-intelligence")
        XCTAssertEqual(h.defaults.object(forKey: PresentationPreferences.petExpressionsKey) as? Bool, false)
        h.publish()
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 0, "Enabling takes a fresh baseline")
        h.controller.setProvider(.off)
        XCTAssertEqual(h.defaults.object(forKey: PresentationPreferences.petExpressionsKey) as? Bool, false)
        XCTAssertEqual(Set(h.defaults.persistentDomain(forName: h.suiteName)?.keys.map { $0 } ?? []),
                       [PresentationPreferences.petExpressionsKey, PresentationPreferences.petExpressionProviderKey])
        await h.finish()
        // Real defaults accept property-list values only. Absence is checked
        // above; attempting to persist NSNull is an invalid Foundation fixture.
        let invalid: [Any] = [1, 0, "true", ["enabled": true]]
        for value in invalid {
            let suite = "PetExpression-invalid-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.set(value, forKey: PresentationPreferences.petExpressionsKey)
            XCTAssertNotNil(defaults.object(forKey: PresentationPreferences.petExpressionsKey))
            XCTAssertFalse(PresentationPreferences.loadPetExpressions(defaults: defaults))
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @MainActor
    func testHiddenDraggingAndUnavailableStatusLaunchNothingAndRecoveryDoesNotReplay() async {
        for gate in 0..<3 {
            let h = ExpressionControllerHarness()
            h.publish()
            await drainExpressionTasks()
            h.block(gate)
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted, .subagentActive])
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.requestsStarted, 0, "gate=\(gate)")
            XCTAssertTrue(h.requests.calls.isEmpty)
            h.restore()
            h.advance(1)
            h.publish()
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.requestsStarted, 0, "Availability alone cannot replay an observed event")
            h.advance(1)
            h.publish([.workAdded])
            await drainExpressionTasks()
            XCTAssertEqual(h.requests.calls.map(\.event), [.workAdded])
            h.requests.reply(0, .spark)
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.overlay?.expression, .spark)
            await h.finish()
        }
    }

    @MainActor
    func testFakeClientNoneInvalidAndMismatchedRepliesKeepBaselineAndFactualFrameUnchanged() async {
        let transport = ControllerReplyTransport(bodies: [
            ControllerReplyTransport.reply("none"),
            Data("invalid synthetic reply".utf8),
            ControllerReplyTransport.reply("sparkle"), // Not allowed for work_started.
            ControllerReplyTransport.reply("focus")
        ])
        let client = OllamaExpressionClient(transport: .init { request, _ in await transport.send(request) })
        let h = ExpressionControllerHarness(requester: { event, prompt in
            await client.expression(for: event, prompt: prompt)
        })
        h.publish()
        await drainExpressionTasks()
        for index in 0..<4 {
            h.advance(index == 0 ? 1 : 11)
            h.publish([.workStarted])
            await drainExpressionTasks()
            if index < 3 { XCTAssertNil(h.controller.overlay) }
            else { XCTAssertEqual(h.controller.overlay?.expression, .focus) }
            XCTAssertEqual(h.controller.requestsStarted, index + 1)
            h.advance(0.1)
            h.publish()
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.requestsStarted, index + 1, "Bad/none results must not lose the consumed baseline")
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 4)
        XCTAssertTrue(requests.allSatisfy { $0.url == OllamaExpressionClient.endpoint })
        XCTAssertEqual(h.snapshots.first?.frame.sessions, h.snapshots.last?.frame.sessions,
                       "Meaningful live events work even when the factual activity marks never change")
        XCTAssertEqual(h.controller.timeline.sequence(now: h.clock), Array(repeating: .workStarted, count: 4))
        XCTAssertEqual(h.content.state, .idle, "The expression controller never replaces the factual animation row")
        XCTAssertEqual(h.content.expression, h.controller.overlay)
        await h.finish()
    }

    @MainActor
    func testCancelledRequestMustActuallyReturnBeforeReenabledGenerationStartsAnother() async {
        let h = ExpressionControllerHarness()
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        XCTAssertTrue(h.controller.hasRequestInFlight)
        h.controller.setProvider(.off)
        await drainExpressionTasks()
        XCTAssertTrue(h.controller.hasRequestInFlight, "Cancel is not completion of an uncooperative requester")
        XCTAssertEqual(h.controller.timeline.count, 0)
        h.advance(10)
        h.controller.setProvider(.appleIntelligence)
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workAdded])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 1)
        XCTAssertEqual(h.requests.active, 1)
        h.requests.reply(0, .focus) // Deliberately delivers a valid result despite cancellation.
        await drainExpressionTasks()
        XCTAssertNil(h.controller.overlay, "The previous generation cannot resurrect an accent")
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted, .workAdded])
        XCTAssertEqual(h.requests.maximumActive, 1)
        XCTAssertEqual(h.requests.cancelledAtReturn, [true])
        h.requests.reply(1, .spark)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .spark)
        XCTAssertEqual(h.controller.timeline.sequence(now: h.clock), [.workAdded])
        await h.finish()
    }

    @MainActor
    func testSupersedingWhileInFlightKeepsOnlyLatestCandidateInCollectorOrder() async {
        let h = ExpressionControllerHarness()
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.advance(8)
        h.publish([.sessionOpened])
        await drainExpressionTasks()
        h.advance(2)
        h.publish([.workAdded, .subagentActive])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 1)
        h.requests.reply(0, .focus)
        await drainExpressionTasks()
        XCTAssertNil(h.controller.overlay, "The old candidate is already stale")
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted, .workAdded], "Only the latest significant event drains")
        XCTAssertEqual(h.requests.maximumActive, 1)
        XCTAssertTrue(h.requests.calls.last?.prompt.contains(
            "oldest first): work_started > session_opened > work_added > subagent_active"
        ) ?? false)
        h.requests.reply(1, .spark)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .spark)
        await h.finish()
    }

    @MainActor
    func testCooldownDropsStalePendingWithoutRetryAndFreshLatestCanStartAtBoundary() async {
        let h = ExpressionControllerHarness()
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.requests.reply(0, PetExpression.none)
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.sessionOpened])
        await drainExpressionTasks()
        XCTAssertTrue(h.delays.hasWait(9))
        h.advance(1)
        h.publish([.subagentActive])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 1)
        h.advance(8)
        h.delays.wake(9)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 1, "Latest candidate aged past 6 s during cooldown is dropped")
        h.advance(1)
        h.publish([.workAdded])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 2)
        h.requests.reply(1, PetExpression.none)
        await drainExpressionTasks()
        h.advance(8)
        h.publish([.sessionOpened])
        await drainExpressionTasks()
        XCTAssertTrue(h.delays.hasWait(2))
        h.advance(1)
        h.publish([.subagentActive])
        await drainExpressionTasks()
        h.advance(1)
        h.delays.wake(2)
        await drainExpressionTasks()
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted, .workAdded, .subagentActive])
        XCTAssertEqual(h.requests.maximumActive, 1)
        h.requests.reply(2, .focus)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .focus)
        await h.finish()
    }

    @MainActor
    func testPauseBackfillAndCompletionPreferenceAdvanceBaselineWithoutRequests() async {
        let h = ExpressionControllerHarness()
        h.publish([.sessionOpened]) // The initial snapshot is baseline only.
        await drainExpressionTasks()
        h.advance(1)
        h.paused = true
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.advance(1)
        h.paused = false
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.backfill = true
        h.publish([.subagentActive])
        await drainExpressionTasks()
        h.advance(1)
        h.backfill = false
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.completions = false
        h.publish([.subagentCompleted])
        await drainExpressionTasks()
        h.advance(1)
        h.completions = true
        h.change()
        h.publish()
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 0)
        XCTAssertEqual(h.controller.timeline.count, 0)
        h.advance(1)
        h.publish([.subagentCompleted])
        await drainExpressionTasks()
        XCTAssertEqual(h.requests.calls.map(\.event), [.subagentCompleted])
        h.requests.reply(0, .sparkle)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .sparkle)
        await h.finish()
    }

    @MainActor
    func testLateResultsAndExistingAccentsAreDiscardedOnHideDragStaleDisableAndShutdown() async {
        for gate in 0..<5 {
            for replyBeforeBlocking in [false, true] {
                let h = ExpressionControllerHarness()
                h.publish()
                await drainExpressionTasks()
                h.advance(1)
                h.publish([.workStarted])
                await drainExpressionTasks()
                if replyBeforeBlocking {
                    h.requests.reply(0, .focus)
                    await drainExpressionTasks()
                    XCTAssertNotNil(h.controller.overlay)
                }
                h.block(gate)
                await drainExpressionTasks()
                XCTAssertNil(h.controller.overlay, "gate=\(gate)")
                XCTAssertNil(h.content.expression)
                if !replyBeforeBlocking {
                    XCTAssertTrue(h.controller.hasRequestInFlight)
                    h.requests.reply(0, .focus)
                    await drainExpressionTasks()
                    XCTAssertEqual(h.requests.cancelledAtReturn, [true])
                }
                h.restore()
                if gate == 3 { h.controller.setProvider(.appleIntelligence) }
                if gate == 4 {
                    h.controller.shutdown()
                    h.controller.setProvider(.appleIntelligence)
                    XCTAssertTrue(h.controller.isShutDown)
                    XCTAssertEqual(PresentationPreferences.loadPetExpressionProvider(defaults: h.defaults), .legacyOllama,
                                  "Shutdown preserves the saved choice")
                }
                h.advance(11)
                h.publish()
                h.delays.wakeAll()
                await drainExpressionTasks()
                XCTAssertNil(h.controller.overlay, "Late result/clear task/recovery cannot resurrect an accent")
                XCTAssertNil(h.content.expression)
                XCTAssertEqual(h.controller.requestsStarted, 1)
                await h.finish()
            }
        }
    }

    @MainActor
    func testApplyFreshnessBoundaryAndExplicitAccentExpiryWithoutTimerRequests() async {
        for age in [6.0, 6.001] {
            let h = ExpressionControllerHarness()
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted])
            await drainExpressionTasks()
            h.advance(age)
            h.requests.reply(0, .nod)
            await drainExpressionTasks()
            if age == 6 {
                XCTAssertEqual(h.controller.overlay?.expression, .nod)
                XCTAssertEqual(h.controller.overlay?.expiresAt, h.clock.addingTimeInterval(2.5))
                XCTAssertTrue(h.delays.hasWait(2.5))
                h.advance(2.5)
                h.delays.wake(2.5)
                await drainExpressionTasks()
                XCTAssertNil(h.controller.overlay)
                XCTAssertNil(h.content.expression)
            } else {
                XCTAssertNil(h.controller.overlay, "A result more than 6 s old is not shown")
            }
            h.advance(20)
            h.publish()
            h.delays.wakeAll()
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.requestsStarted, 1, "No timer/unchanged frame retries")
            await h.finish()
        }
    }

    @MainActor
    func testProviderSwitchCancelsAndJoinsOldRequestDropsPendingAndNeverReplays() async {
        let h = ExpressionControllerHarness()
        XCTAssertEqual(h.controller.provider, .legacyOllama)
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.sessionOpened]) // Pending work belonging to the old engine.
        await drainExpressionTasks()
        h.controller.setProvider(.appleIntelligence)
        XCTAssertEqual(h.controller.timeline.count, 0)
        h.publish([.subagentActive]) // Fresh baseline, not a request.
        await drainExpressionTasks()
        h.controller.setProvider(.integratedQwen)
        h.publish()
        await drainExpressionTasks()
        h.advance(10)
        h.publish([.workAdded])
        await drainExpressionTasks()
        XCTAssertTrue(h.controller.hasRequestInFlight)
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted])
        h.requests.reply(0, .focus)
        await drainExpressionTasks()
        XCTAssertNil(h.controller.overlay, "A cancelled engine's valid result is discarded")
        XCTAssertEqual(h.requests.cancelledAtReturn, [true])
        XCTAssertEqual(h.requests.calls.map(\.event), [.workStarted, .workAdded])
        XCTAssertEqual(h.requests.maximumActive, 1, "Switching must join, not merely cancel")
        h.requests.reply(1, nil)
        await drainExpressionTasks()
        h.advance(20)
        h.publish()
        h.delays.wakeAll()
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 2, "A failed selected provider never retries or falls back")
        XCTAssertEqual(h.controller.timeline.sequence(now: h.clock), [.workAdded])
        await h.finish()
    }

    @MainActor
    func testSameProviderAndForbiddenLegacyChoiceAreNoOpsAndShutdownIsFinal() async {
        let h = ExpressionControllerHarness()
        h.controller.setProvider(.integratedQwen)
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        let saved = h.defaults.persistentDomain(forName: h.suiteName)! as NSDictionary
        h.controller.setProvider(.integratedQwen)
        h.controller.setProvider(.legacyOllama)
        XCTAssertEqual(h.controller.provider, .integratedQwen)
        XCTAssertEqual(h.defaults.persistentDomain(forName: h.suiteName)! as NSDictionary, saved)
        XCTAssertEqual(h.controller.timeline.count, 1)
        h.requests.reply(0, .focus)
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.overlay?.expression, .focus, "No-op choices must not cancel")
        h.controller.shutdown()
        h.controller.shutdown()
        h.controller.setProvider(.off)
        h.advance(20)
        h.publish([.workAdded])
        h.delays.wakeAll()
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.provider, .integratedQwen)
        XCTAssertEqual(h.defaults.persistentDomain(forName: h.suiteName)! as NSDictionary, saved)
        XCTAssertEqual(h.controller.requestsStarted, 1)
        XCTAssertNil(h.controller.overlay)
        await h.finish()
    }

    @MainActor
    func testUnavailableSelectedProvidersCannotStartOrFallbackWithoutEngineCenter() async {
        for provider in [PetExpressionProvider.appleIntelligence, .integratedQwen] {
            let h = ExpressionControllerHarness(enabled: false, injectRequester: false)
            h.controller.setProvider(provider)
            h.publish()
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted])
            await drainExpressionTasks()
            h.change()
            h.advance(20)
            h.publish()
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.provider, provider)
            XCTAssertEqual(h.controller.requestsStarted, 0)
            XCTAssertFalse(h.controller.hasRequestInFlight)
            XCTAssertNil(h.controller.overlay)
            await h.finish()
        }
    }
}

final class PetActivityLogControllerC1Tests: XCTestCase {
    @MainActor
    func testProviderSwitchAndDisableReportSettingChangedOnceForRequestOrShownAccent() async {
        for provider in [PetExpressionProvider.off, .integratedQwen] {
            for answered in [false, true] {
                let log = PetActivityLogStore()
                let h = ExpressionControllerHarness(activityLog: log)
                h.publish()
                await drainExpressionTasks()
                h.advance(1)
                h.publish([.workStarted])
                await drainExpressionTasks()
                let observation = log.log.entries.first?.sequence
                if answered {
                    h.requests.reply(0, .focus)
                    await drainExpressionTasks()
                    XCTAssertEqual(h.controller.overlay?.expression, .focus)
                    XCTAssertTrue(h.delays.hasWait(15))
                } else {
                    XCTAssertTrue(h.controller.hasRequestInFlight)
                }
                let activity = h.snapshots.last?.frame
                h.controller.setProvider(provider)
                await drainExpressionTasks()
                let expected: [PetActivityLogEvent] = answered
                    ? [.accentRequested(.workStarted), .accentAnswered(.accent(.focus)),
                       .accentShown(.focus), .accentRemoved(.settingChanged)]
                    : [.accentRequested(.workStarted), .accentCancelled(.settingChanged)]
                let shared = log.log.entries.filter { $0.surface == .shared }
                XCTAssertEqual(shared.map(\.event), expected, "\(provider), answered=\(answered)")
                XCTAssertEqual(shared.last?.links, answered ? [] : observation.map { [$0] })
                XCTAssertTrue(shared.allSatisfy { $0.unlinkedSources == 0 })
                XCTAssertNil(h.controller.overlay)
                XCTAssertNil(h.content.expression)
                XCTAssertEqual(h.content.state, .idle, "A provider switch cannot change the factual row")
                XCTAssertFalse(h.delays.hasWait(15))
                XCTAssertEqual(h.controller.timeline.count, 0)
                XCTAssertEqual(h.controller.provider, provider)
                XCTAssertEqual(PresentationPreferences.loadPetExpressionProvider(defaults: h.defaults), provider)
                let saved = log.log.entries
                h.controller.setProvider(provider) // Same choice is a no-op, not another cancellation.
                h.change()
                h.change()
                await drainExpressionTasks()
                if !answered {
                    XCTAssertTrue(h.controller.hasRequestInFlight, "Cancellation must still join the actual request")
                    h.requests.reply(0, .focus)
                    await drainExpressionTasks()
                    XCTAssertEqual(h.requests.cancelledAtReturn, [true])
                }
                h.publish() // Fresh baseline for a switched provider, never an event replay.
                h.advance(11)
                h.publish()
                h.delays.wakeAll()
                await drainExpressionTasks()
                XCTAssertEqual(log.log.entries, saved, "Late answers, repeated settings and unchanged snapshots add nothing")
                XCTAssertEqual(h.snapshots.last?.frame, activity)
                XCTAssertEqual(h.controller.requestsStarted, 1)
                XCTAssertEqual(h.requests.calls.count, 1)
                XCTAssertEqual(h.requests.maximumActive, 1)
                XCTAssertFalse(h.controller.hasRequestInFlight)
                await h.finish()
            }
        }
    }

    @MainActor
    func testInjectedNoneNilAndAccentProduceDistinctTruthfulOutcomesWithoutExtraRequests() async {
        let answers: [PetExpression?] = [PetExpression.none, nil, .focus]
        for answer in answers {
            let log = PetActivityLogStore()
            let h = ExpressionControllerHarness(activityLog: log)
            h.publish()
            await drainExpressionTasks()
            XCTAssertTrue(log.log.entries.isEmpty)
            h.advance(1)
            h.publish([.workStarted])
            await drainExpressionTasks()
            XCTAssertEqual(log.log.entries.map(\.event), [.observed(.workStarted), .accentRequested(.workStarted)])
            h.requests.reply(0, answer)
            await drainExpressionTasks()
            let expected: [PetActivityLogEvent]
            switch answer {
            case nil: expected = [.accentRequested(.workStarted), .accentAnswered(.noValidAnswer)]
            case .some(PetExpression.none): expected = [.accentRequested(.workStarted), .accentAnswered(.noAccent)]
            default: expected = [.accentRequested(.workStarted), .accentAnswered(.accent(.focus)), .accentShown(.focus)]
            }
            let shared = log.log.entries.filter { $0.surface == .shared }
            XCTAssertEqual(shared.map(\.event), expected)
            XCTAssertTrue(shared.allSatisfy { $0.links == [1] && $0.unlinkedSources == 0 })
            XCTAssertEqual(h.controller.overlay?.expression, answer == .focus ? .focus : nil)
            XCTAssertEqual(h.content.state, .idle)
            let saved = log.log.entries
            for _ in 0..<100 { h.publish(); h.change() }
            await drainExpressionTasks()
            XCTAssertEqual(h.controller.requestsStarted, 1)
            XCTAssertEqual(h.requests.calls.count, 1)
            XCTAssertEqual(h.requests.maximumActive, 1)
            XCTAssertEqual(log.log.entries, saved)
            if answer == .focus {
                h.advance(15)
                h.delays.wake(15)
                await drainExpressionTasks()
                XCTAssertNil(h.controller.overlay)
                XCTAssertEqual(log.log.entries, saved, "Natural expiry does not fabricate an activity or early cancellation")
            }
            await h.finish()
        }
    }

    @MainActor
    func testRealValidatorLogsOnlyValidatedEnumNotRawOutputOrCandidatePrompt() async throws {
        let secret = "SYNTHETIC_RAW_MODEL_OUTPUT_AND_CODE_PATH"
        let transport = ControllerReplyTransport(bodies: [
            ControllerReplyTransport.reply("focus"), ControllerReplyTransport.reply("none"),
            ControllerReplyTransport.reply(secret)
        ])
        let client = OllamaExpressionClient(transport: .init { request, _ in await transport.send(request) })
        let log = PetActivityLogStore()
        let h = ExpressionControllerHarness(
            requester: { event, prompt in await client.expression(for: event, prompt: prompt) }, activityLog: log
        )
        // Ensure synthetic requests and sleeps are released even if the
        // real async validator does not settle within the bounded wait.
        defer {
            h.controller.shutdown()
            h.requests.replyAll()
            h.delays.wakeAll()
            h.defaults.removePersistentDomain(forName: h.suiteName)
        }
        h.publish()
        await drainExpressionTasks()
        for index in 0..<3 {
            h.advance(index == 0 ? 1 : 11)
            h.publish([.workStarted])
            await drainExpressionTasks()
            // Main-queue barriers drain Combine; they do not guarantee that
            // an independent async validator has finished. Keep policy time
            // fixed until this actual request returns, rather than ageing
            // its valid answer by advancing to the next synthetic event.
            var finished = false
            for _ in 0..<300 {
                if h.controller.requestsStarted == index + 1 && !h.controller.hasRequestInFlight {
                    finished = true
                    break
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(finished, "Injected real validator request \(index) did not settle")
            guard finished else { return }
            if index == 0 {
                h.advance(15)
                h.delays.wake(15)
                await drainExpressionTasks()
            }
        }
        let shared = log.log.entries.filter { $0.surface == .shared }
        XCTAssertEqual(shared.map(\.event), [
            .accentRequested(.workStarted), .accentAnswered(.accent(.focus)), .accentShown(.focus),
            .accentRequested(.workStarted), .accentAnswered(.noAccent),
            .accentRequested(.workStarted), .accentAnswered(.noValidAnswer)
        ])
        XCTAssertEqual(h.controller.requestsStarted, 3)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        let text = shared.map { $0.event.title + $0.event.detail }.joined()
        XCTAssertFalse(text.contains(secret))
        XCTAssertFalse(String(describing: log.log).contains(secret))
        XCTAssertFalse(text.contains("oldest first"))
        XCTAssertFalse(text.contains("work_started"))
        await h.finish()
    }

    @MainActor
    func testCancelledLateAnswerIsLoggedOnceAndClearKeepsRequestBaselineWithoutReplay() async {
        let log = PetActivityLogStore()
        let h = ExpressionControllerHarness(activityLog: log)
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.visible = false
        h.change()
        h.change()
        await drainExpressionTasks()
        XCTAssertEqual(log.log.entries.filter { $0.surface == .shared }.map(\.event), [
            .accentRequested(.workStarted), .accentCancelled(.notPresentable)
        ])
        XCTAssertEqual(log.log.entries.last?.links, [1])
        let cancelled = log.log.entries
        h.requests.reply(0, .focus)
        await drainExpressionTasks()
        XCTAssertEqual(log.log.entries, cancelled, "Cancelled late output is neither logged as an answer nor shown")
        XCTAssertNil(h.controller.overlay)
        XCTAssertEqual(h.requests.cancelledAtReturn, [true])
        h.restore()
        h.advance(11)
        h.publish([.workAdded])
        await drainExpressionTasks()
        XCTAssertEqual(h.controller.requestsStarted, 2)
        let provider = h.controller.provider
        let timeline = h.controller.timeline.sequence(now: h.clock)
        let preferences = h.defaults.persistentDomain(forName: h.suiteName)! as NSDictionary
        log.clearEntries()
        XCTAssertTrue(h.controller.hasRequestInFlight)
        XCTAssertEqual(h.controller.provider, provider)
        XCTAssertEqual(h.controller.timeline.sequence(now: h.clock), timeline)
        XCTAssertEqual(h.defaults.persistentDomain(forName: h.suiteName)! as NSDictionary, preferences)
        h.publish()
        await drainExpressionTasks()
        XCTAssertTrue(log.log.entries.isEmpty)
        h.requests.reply(1, .spark)
        await drainExpressionTasks()
        XCTAssertEqual(log.log.entries.map(\.event), [.accentAnswered(.accent(.spark)), .accentShown(.spark)])
        XCTAssertTrue(log.log.entries.allSatisfy { $0.links.isEmpty && $0.unlinkedSources == 1 })
        XCTAssertEqual(h.controller.overlay?.expression, .spark)
        XCTAssertEqual(h.controller.requestsStarted, 2)
        XCTAssertEqual(h.requests.maximumActive, 1)
        await h.finish()
    }

    @MainActor
    func testUnavailableOffAndNotPresentableGatesLaunchNothingAndDoNotInventModelAnswers() async {
        for gate in 0..<3 {
            let log = PetActivityLogStore()
            let h = ExpressionControllerHarness(activityLog: log)
            h.publish()
            await drainExpressionTasks()
            h.block(gate)
            await drainExpressionTasks()
            h.advance(1)
            h.publish([.workStarted])
            await drainExpressionTasks()
            XCTAssertEqual(log.log.entries.map(\.event), [.observed(.workStarted), .accentSkipped(.notPresentable)])
            XCTAssertEqual(h.controller.requestsStarted, 0)
            XCTAssertTrue(h.requests.calls.isEmpty)
            h.restore()
            h.advance(1)
            h.publish()
            await drainExpressionTasks()
            XCTAssertEqual(log.log.entries.count, 2, "Gate recovery cannot retry the event")
            await h.finish()
        }
        let log = PetActivityLogStore()
        let h = ExpressionControllerHarness(enabled: false, injectRequester: false, activityLog: log)
        h.publish([.workStarted])
        await drainExpressionTasks()
        XCTAssertEqual(log.log.entries.map(\.event), [.observed(.workStarted)])
        h.controller.setProvider(.appleIntelligence)
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workAdded])
        await drainExpressionTasks()
        XCTAssertEqual(log.log.entries.last?.event, .accentSkipped(.modelUnavailable))
        XCTAssertEqual(h.controller.requestsStarted, 0)
        XCTAssertFalse(h.controller.hasRequestInFlight)
        await h.finish()
    }

    @MainActor
    func testPendingReplacementAndExpiryLogTheirOwnSourcesWithoutCooldownRetry() async {
        let log = PetActivityLogStore()
        let h = ExpressionControllerHarness(activityLog: log)
        h.publish()
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.workStarted])
        await drainExpressionTasks()
        h.requests.reply(0, PetExpression.none)
        await drainExpressionTasks()
        h.advance(1)
        h.publish([.sessionOpened])
        await drainExpressionTasks()
        let openingSequence = log.log.entries.last?.sequence
        XCTAssertTrue(h.delays.hasWait(9))
        h.advance(1)
        h.publish([.subagentActive])
        await drainExpressionTasks()
        XCTAssertEqual(log.log.entries.last?.event, .accentSkipped(.replaced))
        XCTAssertEqual(log.log.entries.last?.links, openingSequence.map { [$0] })
        let activeSequence = log.log.entries.first { $0.event == .observedSubagent(.other) }?.sequence
        h.advance(8)
        h.delays.wake(9)
        await drainExpressionTasks()
        XCTAssertEqual(log.log.entries.last?.event, .accentSkipped(.expired))
        XCTAssertEqual(log.log.entries.last?.links, activeSequence.map { [$0] })
        XCTAssertEqual(h.controller.requestsStarted, 1)
        let saved = log.log.entries
        h.publish()
        h.delays.wakeAll()
        await drainExpressionTasks()
        XCTAssertEqual(log.log.entries, saved)
        await h.finish()
    }
}

@MainActor
private final class ExpressionControllerHarness {
    let suiteName = "PetExpression-controller-\(UUID().uuidString)"
    let defaults: UserDefaults
    let subject = PassthroughSubject<PetExpressionSnapshot, Never>()
    let changes = PassthroughSubject<Void, Never>()
    let requests = ControlledExpressionRequester()
    let delays = ManualExpressionDelays()
    let content = FloatingPetContent()
    var controller: PetExpressionController!
    private let origin = Date(timeIntervalSince1970: 1_794_312_000)
    var clock = Date(timeIntervalSince1970: 1_794_312_000)
    var visible = true
    var headerVisible = false
    var dragging = false
    var allowsAccent = true
    var completions = true
    var paused = false
    var backfill = false
    private var token: UInt64 = 0
    private var events: [PetLiveEvent] = []
    private(set) var snapshots: [PetExpressionSnapshot] = []

    init(
        enabled: Bool = true, requester external: PetExpressionRequester? = nil, injectRequester: Bool = true,
        choiceRequester: PetExpressionChoiceRequester? = nil, animationSink: PetModelAnimationSink? = nil,
        activityLog: PetActivityLogStore? = nil, headerLease: PetAmbientIdleLease? = nil,
        random: @escaping (ClosedRange<Double>) -> Double = { $0.lowerBound }
    ) {
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        if enabled { PresentationPreferences.savePetExpressions(true, defaults: defaults) }
        activityLog?.observeLiveEvents(from: subject.map { $0.frame.liveEvents }.eraseToAnyPublisher())
        let requests = self.requests
        let delays = self.delays
        controller = PetExpressionController(
            inputs: .init(
                snapshots: subject.eraseToAnyPublisher(),
                completionReactions: { [weak self] in self?.completions ?? false },
                surfaceVisible: { [weak self] in self?.visible ?? false },
                dragging: { [weak self] in self?.dragging ?? true },
                statusAllowsAccent: { [weak self] _ in self?.allowsAccent ?? false },
                changes: changes.eraseToAnyPublisher(),
                headerAllowsDecorativeStart: { [weak self] now in
                    guard self?.headerVisible == true, let headerLease else { return true }
                    return headerLease.allowsDecorativeStart(.header, at: now, spacing: 6)
                },
                noteHeaderDecorativeStart: { [weak self] now in
                    if self?.headerVisible == true { headerLease?.noteDecorativeStart(.header, at: now) }
                }
            ),
            floatingContent: content,
            requester: injectRequester ? (external ?? { event, prompt in await requests.request(event, prompt) }) : nil,
            choiceRequester: choiceRequester, animationSink: animationSink,
            sleeper: { seconds in await delays.sleep(seconds) },
            defaults: defaults, now: { [weak self] in self?.clock ?? .distantPast }, activityLog: activityLog,
            random: random
        )
    }

    func advance(_ seconds: TimeInterval) { clock = clock.addingTimeInterval(seconds) }
    func change() { changes.send(()) }

    func publish(_ kinds: [PetExpressionEvent] = [], agentRole: PetAgentRole? = nil) {
        for kind in kinds {
            token += 1
            events.append(.init(kind: kind, at: clock, token: token, agentRole: agentRole))
        }
        let snapshot = PetExpressionSnapshot(
            frame: .init(
                sessions: [.init(rootOpening: origin.addingTimeInterval(-1), rootWork: origin, latestEvent: origin)],
                ingestionPaused: paused, liveEvents: events
            ), generatedAt: clock, backfillInProgress: backfill
        )
        snapshots.append(snapshot)
        subject.send(snapshot)
    }

    func block(_ gate: Int) {
        switch gate {
        case 0: visible = false
        case 1: dragging = true
        case 2: allowsAccent = false
        case 3: controller.setProvider(.off)
        default: controller.shutdown()
        }
        change()
    }

    func restore() { visible = true; dragging = false; allowsAccent = true; change() }

    func finish() async {
        controller.shutdown()
        requests.replyAll()
        delays.wakeAll()
        await drainExpressionTasks()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

@MainActor
private final class ChoiceAnimationSink: PetModelAnimationSink {
    private(set) var requests: [PetModelAnimationRequest] = []
    private(set) var active: PetModelAnimationRequest?
    private(set) var interruptions: [PetActivityLogReason] = []
    private let acceptsAnimation: Bool

    init(acceptsAnimation: Bool = true) { self.acceptsAnimation = acceptsAnimation }

    func playModelAnimation(_ request: PetModelAnimationRequest) -> Bool {
        requests.append(request)
        guard acceptsAnimation else { return false }
        active?.pairing?.ended(reason: .replaced)
        active = request
        return true
    }

    func start(at date: Date) { active?.pairing?.started(at: date) }

    func cancelModelAnimation(reason: PetActivityLogReason) {
        guard let pose = active else { return }
        interruptions.append(reason)
        active = nil
        pose.pairing?.ended(reason: reason)
    }
}

@MainActor
private final class ControlledChoiceRequester {
    struct Call { let query: PetExpressionQuery; let prompt: String }
    private(set) var calls: [Call] = []
    private var continuations: [Int: CheckedContinuation<PetExpressionChoice?, Never>] = [:]
    func request(_ query: PetExpressionQuery, _ prompt: String) async -> PetExpressionChoice? {
        let index = calls.count
        calls.append(.init(query: query, prompt: prompt))
        return await withCheckedContinuation { continuations[index] = $0 }
    }
    func reply(_ index: Int, _ choice: PetExpressionChoice?) {
        guard let continuation = continuations.removeValue(forKey: index) else {
            return XCTFail("Expected held choice request \(index), observed \(calls.count) calls")
        }
        continuation.resume(returning: choice)
    }
    func replyAll() {
        let held = Array(continuations.values)
        continuations.removeAll()
        held.forEach { $0.resume(returning: nil) }
    }
}

// Intentionally ignores cancellation until explicitly released: verifies that
// controller cancellation does not allow concurrent requesters/late accents.
@MainActor
private final class ControlledExpressionRequester {
    struct Call { let event: PetExpressionEvent; let prompt: String }
    private(set) var calls: [Call] = []
    private(set) var active = 0
    private(set) var maximumActive = 0
    private(set) var cancelledAtReturn: [Bool] = []
    private var continuations: [Int: CheckedContinuation<PetExpression?, Never>] = [:]

    func request(_ event: PetExpressionEvent, _ prompt: String) async -> PetExpression? {
        let index = calls.count
        calls.append(.init(event: event, prompt: prompt))
        active += 1
        maximumActive = max(maximumActive, active)
        let result: PetExpression? = await withCheckedContinuation { continuations[index] = $0 }
        active -= 1
        cancelledAtReturn.append(Task.isCancelled)
        return result
    }

    func reply(_ index: Int, _ expression: PetExpression?) {
        guard let continuation = continuations.removeValue(forKey: index) else {
            XCTFail("Expected held fake request \(index), observed \(calls.count) calls")
            return
        }
        continuation.resume(returning: expression)
    }

    func replyAll() {
        let held = Array(continuations.values)
        continuations.removeAll()
        held.forEach { $0.resume(returning: nil) }
    }
}

@MainActor
final class ManualExpressionDelays {
    private struct Wait { let seconds: TimeInterval; let continuation: CheckedContinuation<Void, Never> }
    private var nextID = 0
    private var waits: [Int: Wait] = [:]

    func sleep(_ seconds: TimeInterval) async {
        let id = nextID
        nextID += 1
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(); return }
                waits[id] = Wait(seconds: seconds, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in self.resume(id) }
        }
    }

    func hasWait(_ seconds: TimeInterval) -> Bool {
        waits.values.contains { abs($0.seconds - seconds) < 0.000_001 }
    }

    func wake(_ seconds: TimeInterval) {
        let ids = waits.filter { abs($0.value.seconds - seconds) < 0.000_001 }.map(\.key)
        ids.forEach { resume($0) }
    }

    private func resume(_ id: Int) { waits.removeValue(forKey: id)?.continuation.resume() }
    func wakeAll() { Array(waits.keys).forEach { resume($0) } }
}

private actor ControllerReplyTransport {
    var bodies: [Data]
    private(set) var requests: [URLRequest] = []

    init(bodies: [Data]) { self.bodies = bodies }
    func send(_ request: URLRequest) -> Data {
        requests.append(request)
        return bodies.isEmpty ? Data() : bodies.removeFirst()
    }

    nonisolated static func reply(_ expression: String) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "done": true, "model": OllamaExpressionClient.model,
            "response": "{\"expression\":\"\(expression)\"}"
        ])
    }
}

// Drain queued Combine/MainActor work, not time. All policy time and sleeps
// are controlled by the harness; barriers do not advance its clock.
@MainActor
private func drainExpressionTasks() async {
    for _ in 0..<16 {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        await Task.yield()
    }
}
