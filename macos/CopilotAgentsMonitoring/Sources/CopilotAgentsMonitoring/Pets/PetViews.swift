import AppKit
import CAMCore
import SwiftUI

/// Header button between Tokens and Pin: the selected pet, looping the
/// factual activity pose while Copilot activity lasts (Work, Review,
/// Plan/Test, Input requested) and otherwise at calm rest, with queued
/// finite Copilot reactions (and, above Discreet, an occasional
/// meaningless 3–10 s resting cue at rest), all checked on the header's existing
/// 1 s timeline and snapshot changes, or a paw symbol. It animates
/// only while the menu-bar popover is open and Reduce Motion is off; with
/// Reduce Motion the first frame of the row is shown. The optional floating
/// desktop pet (off by default, toggled in the pet panel with its size,
/// direct dragging and roaming controls) is a separate surface, see
/// `FloatingPetCoordinator`.
///
/// The controllers are injected as environment objects by the popover host
/// (`CopilotAgentsMonitoringApp.swift`); navigation uses `AppModel.panelTab`.
/// The rhythm and its activity-log reporting (surface "Header pet") live in
/// `PetHeaderRhythm`, driven from the existing checks below; the log is read
/// from the environment without observing it.
struct PetHeaderButton: View {
    @ObservedObject var model: AppModel
    @EnvironmentObject private var pets: PetController
    @EnvironmentObject private var expressions: PetExpressionController
    let now: Date
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.petActivityLog) private var activityLog
    @Environment(\.petAmbientIdleLease) private var idleLease
    @Environment(\.petQueueBoard) private var queueBoard
    @State private var rhythm = PetHeaderRhythm()

    static let size = CGSize(width: 22, height: 24)

    var body: some View {
        let presentation = Self.presentation(model: model, now: now)
        Button {
            model.panelTab = model.panelTab == .pets ? .agents : .pets
        } label: {
            PetSpriteView(
                sheet: pets.displaySheet, state: PetVisualRhythm.restState(for: presentation.state),
                animate: pets.popoverVisible && !reduceMotion,
                acknowledgment: rhythm.displayedCue,
                resuming: rhythm.resumingCue,
                isHealth: presentation.isHealth
            )
            .frame(width: Self.size.width, height: Self.size.height)
            .modifier(PetExpressionAccent(
                // A Focus paired with a desktop pose is the desktop pet's
                // only (the header plays no model pose).
                overlay: pets.displaySheet == nil ? nil : expressions.headerOverlay, reduceMotion: reduceMotion,
                symbolSize: 8, bobHeight: 2
            ))
            .overlay(alignment: .topTrailing) {
                if pets.needsAttention {
                    Circle().fill(Theme.warning).frame(width: 6, height: 6).accessibilityHidden(true)
                }
            }
            // One-letter source badge (C Copilot, P Pet, M Mouse, Y You,
            // L Model); the full source is in the help text and the
            // button's accessibility label. One setting hides every badge
            // (the source stays in both).
            .overlay(alignment: .bottomLeading) {
                let shown = rhythm.provenance(presentation: presentation, at: now)
                let badge = shown.compactBadge(showingOrigins: model.petShowsOriginBadges)
                if pets.displaySheet != nil, !badge.isEmpty {
                    PetProvenanceBadge(text: badge, accessibilityText: nil, fontSize: 6.5)
                }
            }
            .contentShape(Rectangle())
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(model.panelTab == .pets ? Theme.textSecondary : .clear, lineWidth: 1)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.borderless)
        .help(helpText(presentation) + (model.panelTab == .pets ? L("\nShow agents") : L("\nShow pets")))
        .accessibilityLabel(accessibilityText(presentation))
        .accessibilityValue(model.panelTab == .pets ? L("Selected") : L("Not selected"))
        .accessibilityHint(model.panelTab == .pets
                           ? L("Returns to the Agents page.")
                           : L("Opens Pets preferences, actions and library."))
        .onAppear { observeRhythm(canAnimate: false) }
        .onDisappear {
            rhythm.disappear(now: Date(), log: activityLog, idleLease: idleLease)
            queueBoard?.updateHeader(nil)
        }
        .onChange(of: model.snapshot?.generatedAt) { _ in observeRhythm(canAnimate: canAnimate) }
        .onChange(of: pets.popoverVisible) { _ in observeRhythm(canAnimate: false) }
        .onChange(of: pets.library.selectedID) { _ in observeRhythm(canAnimate: false) }
        .onChange(of: pets.displaySheet != nil) { _ in observeRhythm(canAnimate: false) }
        .onChange(of: pets.isBusy) { _ in observeRhythm(canAnimate: false) }
        .onChange(of: reduceMotion) { _ in observeRhythm(canAnimate: false) }
        .onChange(of: presentation.state) { _ in observeRhythm(canAnimate: canAnimate) }
        .onChange(of: model.petCompletionReactions) { _ in observeRhythm(canAnimate: canAnimate) }
        .onChange(of: model.petEvidenceWindow) { _ in observeRhythm(canAnimate: canAnimate) }
        // The existing 1 s header timeline only advances time (an unchanged
        // snapshot yields no events): it retires ended cues, hands a held
        // queued reaction over at ambient's cycle end and checks ambient. A frequency
        // change restarts the ambient wait.
        .onChange(of: now) { _ in observeRhythm(canAnimate: canAnimate) }
        .onChange(of: model.petReactionFrequency) { _ in observeRhythm(canAnimate: canAnimate) }
    }

    private var canAnimate: Bool {
        pets.popoverVisible && pets.displaySheet != nil && !reduceMotion && !pets.isBusy
    }

    private func observeRhythm(canAnimate: Bool) {
        // The header's periodic text date can precede an arriving snapshot.
        // Acceptance uses actual arrival time; animation still uses its timeline.
        let date = Date()
        let presentation = Self.presentation(model: model, now: date)
        let shown = pets.popoverVisible && pets.displaySheet != nil
        rhythm.observe(
            Self.rhythmSnapshot(model: model), factualState: presentation.state,
            statusIsHealth: presentation.isHealth,
            completionReactions: model.petCompletionReactions, canAnimate: canAnimate, now: date,
            minimumReactionDuration: model.petMinimumReactionDuration,
            ambientInterval: model.petReactionFrequency.ambientInterval,
            decorativeSpacing: model.petReactionFrequency.decorativeSpacing,
            log: activityLog, idleLease: idleLease,
            presentation: presentation, visible: shown
        )
        // The actual scheduler state for the Pets page (nil: not shown).
        queueBoard?.updateHeader(
            shown ? rhythm.rhythm.queueSnapshot(at: date) : nil,
            schedule: shown ? rhythm.schedule(presentation: presentation, at: date) : nil
        )
    }

    static func rhythmSnapshot(model: AppModel) -> PetExpressionSnapshot? {
        model.snapshot.map {
            PetExpressionSnapshot(
                frame: $0.petActivity, generatedAt: $0.generatedAt, backfillInProgress: $0.backfillInProgress
            )
        }
    }

    static func presentation(model: AppModel, now: Date) -> PetActivityPresentation {
        PetActivityResolver.resolve(
            frame: model.snapshot?.petActivity, generatedAt: model.snapshot?.generatedAt,
            pollIntervalSeconds: model.settings.pollIntervalSeconds, now: now,
            acknowledgesCompletions: model.petCompletionReactions,
            evidenceWindow: model.petEvidenceWindow.seconds
        )
    }

    private func helpText(_ presentation: PetActivityPresentation) -> String {
        guard let pet = pets.library.selected, pets.library.showsPet else {
            return L("Pets: {0}. Click to load or choose a pet.", LD(presentation.headline))
        }
        let shown = LD(rhythm.provenance(presentation: presentation, at: now).label)
        return L("{0}: {1} — {2}\nAnimation: {3}", pet.displayName, LD(presentation.headline), LD(presentation.detail), shown)
    }

    private func accessibilityText(_ presentation: PetActivityPresentation) -> String {
        let attention = pets.needsAttention ? L(", action needed") : ""
        guard let pet = pets.library.selected, pets.library.showsPet else {
            return L("Pets, no pet shown, watcher {0}{1}", LD(presentation.headline), attention)
        }
        let shown = LD(rhythm.provenance(presentation: presentation, at: now).label)
        return L("Pet {0}, watcher {1}{2}, animation: {3}. {4}", pet.displayName, LD(presentation.headline), attention, shown, LD(presentation.detail))
    }
}

/// The header pet's cue rhythm and its activity-log reporting, as one
/// value the header keeps in `@State` (and tests can drive directly with
/// their own clock, snapshots, random source and shared store).
///
/// `observe` is the header's existing check: the event rhythm, then the
/// ambient check at the same `now` and factual state (the header resolves
/// it once per check; `PetActivityResolver` is a pure function of the model
/// and that date), then the decisions taken go to `log` as surface
/// `.header`. `disappear` is the header leaving: the event cue, a held event
/// and any ambient are cleared (reason "hidden"), then reported likewise.
/// Nothing here schedules, observes or requests anything; without a log the
/// reports are simply discarded.
///
/// With the shared `idleLease`, an interval Idle life waits (deferred, not
/// consumed) while the desktop pet's Idle life runs or is paused, and the
/// header's own Idle life is reported after every check and on `disappear`
/// (released), so the two surfaces' Idle lives never overlap. Event cues
/// are never affected.
struct PetHeaderRhythm {
    private(set) var rhythm = PetVisualRhythm(reportsTransitions: true)
    /// Presentation history of the header's ongoing Copilot pose.
    private(set) var tracker = PetPresentationTracker()

    var displayedCue: PetVisualAcknowledgment? { rhythm.displayedCue }
    var resumingCue: PetVisualAcknowledgment? { rhythm.resumingCue }

    /// What the header animates at `date`: a Copilot reaction, spontaneous
    /// resting life, the looping Copilot activity pose (with its source) or
    /// nothing.
    func provenance(presentation: PetActivityPresentation, at date: Date) -> PetShownProvenance {
        if presentation.isHealth { return .none }
        if let cover = overlay(at: date) { return cover }
        if presentation.isActivity, let source = presentation.source { return .copilot(source) }
        return .none
    }

    /// The source of a cue shown instead of the factual row (nil: none).
    private func overlay(at date: Date) -> PetShownProvenance? {
        if let event = rhythm.acknowledgment, event.state(at: date) != nil { return .copilot(.sessionLog) }
        if let ambient = rhythm.ambient, ambient.state(at: date) != nil { return .pet }
        return nil
    }

    /// The header's actual animation schedule at `date` (Pets page): the
    /// Copilot reaction or resting life playing, else the looping Copilot
    /// pose, the reactions waiting and a resting life paused behind one.
    /// The header has no walks, mouse cues, Actions or model poses.
    func schedule(presentation: PetActivityPresentation, at date: Date) -> PetAnimationSchedule {
        if presentation.isHealth {
            return PetAnimationSchedule(
                current: nil, note: L("{0}: a status row shows; no animation plays.", LD(presentation.headline))
            )
        }
        let queue = rhythm.queueSnapshot(at: date)
        let pending = queue.pending.map {
            PetAnimationSchedule.Pending(
                row: $0.row, source: .copilot(.sessionLog),
                title: PetAnimationSchedule.reactionTitle($0.event, row: $0.row),
                queuedAt: $0.queuedAt, notBefore: $0.notBefore, expiresAt: $0.expiresAt
            )
        }
        let continuous = PetAnimationSchedule.continuous(presentation, since: tracker.shownSince)
        var current: PetAnimationSchedule.Entry?
        if let playing = queue.playing {
            current = .init(
                row: playing.row, source: .copilot(.sessionLog),
                title: PetAnimationSchedule.reactionTitle(playing.event, row: playing.row), kind: .finite,
                startedAt: playing.startedAt, endsAt: playing.endsAt
            )
        } else if let ambient = rhythm.ambient, ambient.state(at: date) != nil {
            current = .init(
                row: ambient.row, source: .pet, title: Self.ambientTitle(ambient.row), kind: .finite,
                startedAt: ambient.startedAt,
                endsAt: rhythm.ambientEffectiveEnd(at: date) ?? ambient.startedAt.addingTimeInterval(ambient.duration)
            )
        } else {
            current = continuous
        }
        var paused: [PetAnimationSchedule.Paused] = []
        if let resuming = rhythm.resumingCue, let playing = queue.playing {
            let remaining = resuming.startedAt.addingTimeInterval(resuming.duration).timeIntervalSince(playing.endsAt)
            paused.append(.init(
                row: resuming.row, source: .pet, title: Self.ambientTitle(resuming.row),
                note: L("continues for about {0} s after the Copilot reaction", Int(max(0, remaining).rounded()))
            ))
        }
        return PetAnimationSchedule(
            current: current, underlying: current?.kind == .finite ? continuous : nil,
            pending: pending, paused: paused,
            note: current == nil ? L("At rest: {0}.", LD(presentation.headline)) : nil
        )
    }

    /// Name of a free pet life cue.
    static func ambientTitle(_ row: PetAnimationState) -> String {
        switch row {
        case .idle: return L("Resting animation")
        case .jumping: return L("Spontaneous hop")
        case .waving: return L("Spontaneous wave")
        default: return L("Spontaneous {0}", LD(row.displayName).lowercased())
        }
    }

    @MainActor
    mutating func observe(
        _ snapshot: PetExpressionSnapshot?, factualState: PetAnimationState, statusIsHealth: Bool,
        completionReactions: Bool, canAnimate: Bool, now: Date,
        minimumReactionDuration: TimeInterval = PetReactionDuration.standard,
        ambientInterval: TimeInterval?,
        decorativeSpacing: TimeInterval = 0,
        log: PetActivityLogStore?,
        idleLease: PetAmbientIdleLease? = nil,
        random: (ClosedRange<Double>) -> Double = { Double.random(in: $0) },
        presentation: PetActivityPresentation? = nil,
        visible: Bool = true
    ) {
        // One decorative clock for the header: a local-model accent drawn
        // here since the last check (charged to the lease) counts too.
        if let start = idleLease?.decorativeStart(of: .header) { rhythm.noteDecorativeStart(at: start) }
        rhythm.observe(
            snapshot, factualState: factualState, statusIsHealth: statusIsHealth,
            completionReactions: completionReactions, canAnimate: canAnimate, now: now,
            minimumReactionDuration: minimumReactionDuration
        )
        rhythm.observeAmbient(
            interval: ambientInterval, factualState: factualState, canAnimate: canAnimate, now: now,
            idleAllowed: idleLease?.allowsIdle(for: .header, at: now) ?? true,
            minimumDecorativeSpacing: decorativeSpacing,
            random: random
        )
        idleLease?.update(.header, rhythm: rhythm, at: now)
        record(to: log)
        if let presentation { track(presentation, visible: visible, now: now, log: log) }
    }

    /// Logs the header's ongoing Copilot pose transitions (shown,
    /// interrupted, shown again, replaced, ended, hidden) after a check.
    @MainActor
    private mutating func track(
        _ presentation: PetActivityPresentation, visible: Bool, now: Date, log: PetActivityLogStore?
    ) {
        let active = presentation.isActivity && !presentation.isHealth ? presentation.state : nil
        let events = tracker.observe(
            activeRow: active, source: presentation.source, coveredBy: overlay(at: now),
            visible: visible, endReason: presentation.restReason, now: now
        )
        for event in events { log?.record(event, surface: .header, at: now) }
    }

    @MainActor
    mutating func disappear(now: Date, log: PetActivityLogStore?, idleLease: PetAmbientIdleLease? = nil) {
        rhythm.suspend(at: now, reason: .hidden)
        rhythm.resetAmbient(at: now, reason: .hidden)
        idleLease?.release(.header)
        record(to: log)
        let events = tracker.observe(
            activeRow: nil, source: nil, coveredBy: nil, visible: false, endReason: .hidden, now: now
        )
        for event in events { log?.record(event, surface: .header, at: now) }
    }

    @MainActor
    private mutating func record(to log: PetActivityLogStore?) {
        let reports = rhythm.takeReports()
        log?.record(reports, surface: .header)
    }
}

/// Small, unobtrusive text badge naming what a pet animates now (Copilot,
/// Pet, Mouse, …): text on a neutral capsule, never colour alone. With
/// `accessibilityText` it is its own accessibility element; nil hides it
/// (the surrounding control already says the same).
struct PetProvenanceBadge: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let text: String
    let accessibilityText: String?
    let fontSize: CGFloat

    var body: some View {
        let badge = Text(verbatim: text)
            .font(.system(size: fontSize, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .foregroundStyle(Color.white)
            .padding(.horizontal, fontSize * 0.45)
            .padding(.vertical, fontSize * 0.1)
            .background(Capsule().fill(Color.black.opacity(0.55)))
        if let accessibilityText {
            badge
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityText)
        } else {
            badge.accessibilityHidden(true)
        }
    }
}

/// Calm Idle is a static first frame, not a fake sleep row. Continuous
/// activity rows (and health/locomotion rows) loop on the wall-clock phase,
/// so fresh evidence of the same activity never restarts them. Finite cues
/// and the optional ambient Idle cue loop their row from their own
/// (virtual) start for their whole-cycle duration (the timeline runs only
/// while a cue or a non-Idle row is set); a paused ambient cue (`resuming`)
/// takes over exactly when the reaction ends. A health row (`isHealth`)
/// hides every cue.
struct PetSpriteView: View {
    let sheet: PetSpriteSheet?
    let state: PetAnimationState
    let animate: Bool
    var acknowledgment: PetVisualAcknowledgment? = nil
    var resuming: PetVisualAcknowledgment? = nil
    var isHealth: Bool = false

    var body: some View {
        if let sheet {
            if animate && (state != .idle || acknowledgment != nil || resuming != nil) {
                TimelineView(.animation(minimumInterval: 1.0 / 20, paused: false)) { context in
                    if !isHealth,
                       let cue = [acknowledgment, resuming].compactMap({ $0 })
                           .first(where: { $0.state(at: context.date) != nil }) {
                        frame(sheet, state: cue.row, index: cue.frameIndex(at: context.date))
                    } else {
                        frame(sheet, state: state, index: state == .idle ? 0
                              : state.frameIndex(elapsed: context.date.timeIntervalSinceReferenceDate))
                    }
                }
            } else {
                frame(sheet, state: state, index: 0)
            }
        } else {
            Image(systemName: "pawprint")
                .resizable()
                .scaledToFit()
                .padding(3)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    @ViewBuilder
    private func frame(_ sheet: PetSpriteSheet, state: PetAnimationState, index: Int) -> some View {
        if let image = sheet.frame(state, index: index) {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .aspectRatio(CGFloat(PetAtlas.cellWidth) / CGFloat(PetAtlas.cellHeight), contentMode: .fit)
        } else {
            Image(systemName: "pawprint").resizable().scaledToFit().padding(3)
        }
    }
}

/// Inline page below the shared panel header, with activity refreshed on
/// the same one-second cadence as the header.
struct PetPageView: View {
    @ObservedObject var model: AppModel
    @EnvironmentObject private var pets: PetController
    @EnvironmentObject private var floatingPet: FloatingPetCoordinator
    @EnvironmentObject private var expressions: PetExpressionController
    /// Passed on unobserved; only the log section observes it.
    @Environment(\.petActivityLog) private var activityLog
    /// Unobserved; read on this page's one-second refresh.
    @Environment(\.petQueueBoard) private var queueBoard
    /// Optional experimental 3D pet (its section observes it).
    @Environment(\.pet3DCoordinator) private var pet3D

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            PetManagerView(
                model: model, pets: pets, floatingPet: floatingPet, expressions: expressions,
                presentation: PetHeaderButton.presentation(model: model, now: context.date),
                activityLog: activityLog,
                queue: .init(
                    desktop: floatingPet.animationSchedule(at: context.date),
                    header: queueBoard?.headerSchedule, now: context.date
                ),
                pet3D: pet3D
            )
        }
    }
}

/// Pet page content: current pet + attribution, local library (select, hide,
/// remove), and the single "Load a Pet" entry point (ZIP file or Petdex
/// page address). No store browsing.
struct PetManagerView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var pets: PetController
    @ObservedObject var floatingPet: FloatingPetCoordinator
    @ObservedObject var expressions: PetExpressionController
    let presentation: PetActivityPresentation
    /// The shared activity log shown under Actions (nil: section omitted).
    var activityLog: PetActivityLogStore? = nil
    /// Actual scheduler states for the read-only queue view (nil: omitted).
    var queue: QueueState? = nil
    /// The experimental 3D pet (nil: section omitted).
    var pet3D: Pet3DCoordinator? = nil

    struct QueueState {
        let desktop: PetAnimationSchedule?
        let header: PetAnimationSchedule?
        let now: Date
    }
    @State private var pendingRemoval: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(L("Pets"))
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                current
                if let pet3D {
                    Divider().overlay(Theme.stroke)
                    Pet3DSection(coordinator: pet3D)
                }
                Divider().overlay(Theme.stroke)
                PetActionsSection(floatingPet: floatingPet)
                if let queue {
                    Divider().overlay(Theme.stroke)
                    PetAnimationScheduleSection(desktop: queue.desktop, header: queue.header, now: queue.now)
                }
                if let activityLog {
                    Divider().overlay(Theme.stroke)
                    PetActivityLogSection(store: activityLog)
                }
                Divider().overlay(Theme.stroke)
                libraryList
                    .disabled(pets.isBusy)
                Divider().overlay(Theme.stroke)
                importSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .foregroundStyle(Theme.textPrimary)
        .environment(\.colorScheme, .dark)
    }

    // MARK: Current pet

    private var current: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                PetSpriteView(
                    sheet: pets.displaySheet, state: PetVisualRhythm.restState(for: presentation.state), animate: false,
                    isHealth: presentation.isHealth
                )
                    .frame(width: 48, height: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: pets.library.selected?.displayName ?? L("No pet selected"))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                    Text(verbatim: L("Watcher status: {0}", LD(presentation.headline)))
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                    Text(verbatim: LD(presentation.detail))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    // Provenance as text (never colour alone): the status
                    // source and what the desktop pet animates now. Always
                    // here, also when the on-pet Copilot label is hidden.
                    Text(verbatim: L("Status source: {0}", presentation.source.map { LD($0.label) } ?? L("none")))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: L("Status pose: {0} · Desktop animation source: {1}", LD(presentation.state.displayName),
                                     floatingPet.isShowing ? LD(floatingPet.shownProvenance(at: Date()).label) : L("not shown")))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: LD((model.snapshot?.petActivity.native ?? .absent).summaryText))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            note(L("Poses and effects can be decorative. Use the status text to read activity. For less motion, turn on Reduce Motion in macOS Accessibility → Display for a still header pet, or hide either pet here; the status text remains."))
            Toggle(L("Show pet in the header"), isOn: Binding(
                get: { pets.library.showsPet },
                set: { pets.setShowsPet($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .disabled(pets.isBusy)
            Toggle(L("Show origin badges on the pets"), isOn: $model.petShowsOriginBadges)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .help(L("The small label under the desktop pet (Copilot · Live, Copilot · Log, Pet, Mouse, You, Model) and the letter on the header pet (C, P, M, Y, L) naming what each animation comes from. One setting for all of them, on both pets."))
                .accessibilityHint(L("Off hides every origin badge drawn on the desktop and header pets. The source is still listed on this page, in the activity history, in the header pet's help text and for VoiceOver."))
            if !model.petShowsOriginBadges {
                note(L("Origin badges are hidden. Look for animation sources here, in Animation schedule and Activity history, or in the header pet's help and VoiceOver text."))
            }
            evidenceWindowControl
            PetObserverSection(model: model)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Resting life frequency")).font(.system(size: 11))
                HStack(spacing: 8) {
                    Text(L("Discreet")).font(.system(size: 10.5))
                        .accessibilityHidden(true)
                    Slider(value: Binding(
                        get: { model.petReactionFrequency.level },
                        set: { model.petReactionFrequency = PetReactionFrequency(level: $0) }
                    ), in: 0...2, step: 1)
                    .accessibilityLabel(L("Pet resting life frequency"))
                    .accessibilityValue(LD(model.petReactionFrequency.accessibilityValue))
                    .accessibilityHint(L("Adjusts only the pet's decorative life: decorative animations start at least 15, 8 or 6 seconds apart, and above Discreet it stirs at rest now and then; that resting animation is not activity. Copilot activity and reactions are never throttled by it. It does not change status, create activity or affect how often the watcher scans."))
                    Text(L("Frequent")).font(.system(size: 10.5))
                        .accessibilityHidden(true)
                }
                .help(L("Decorative life only: decorative animations (resting animation, spontaneous gestures, local-model touches) start at least 15 seconds (Discreet), 8 seconds (Moderate) or 6 seconds (Frequent) apart. Resting animation: none at Discreet; 3 to 10 seconds at most about every 45 seconds (Moderate) or 20 seconds (Frequent), only while the pet is visible and Copilot shows no ongoing activity. At Frequent with \"Let the pet wander\" on, the desktop pet instead comes alive every 6 to 10 seconds, about half the time with a short walk. Copilot activity loops for as long as it lasts and Copilot reactions wait in order; neither is throttled by this setting. Polling fallback in Settings is separate."))
                note(L("Ongoing Copilot work, review and plan/test loop while they last. Reactions (a sub-agent finishing, when on) wait in order, up to 50 for at most 60 s each, so not all may play; hidden surfaces and history never replay. Decorative animations start at least 15/8/6 s apart; Moderate and Frequent add a 3–10 second resting animation at rest only. Discreet keeps rest still. Nothing is cut midway except for safety (hidden, Reduce Motion, dragging, a status problem)."))
            }
            Stepper(
                value: Binding(
                    get: { model.petMinimumReactionDuration },
                    set: { model.setPetMinimumReactionDuration($0) }
                ),
                in: PetReactionDuration.range,
                step: PetReactionDuration.step
            ) {
                Text(verbatim: L("Shortest reaction: {0} s", Int(model.petMinimumReactionDuration.rounded())))
                    .font(.system(size: 11))
            }
            .accessibilityLabel(L("Shortest reaction"))
            .accessibilityValue(L("{0} seconds", Int(model.petMinimumReactionDuration.rounded())))
            .accessibilityHint(L("Sets the minimum length of each Copilot reaction in the header and on the desktop; it then finishes its current animation cycle."))
            note(L("Minimum length of each Copilot reaction in the header and on the desktop (3–30 s), completed to a whole animation cycle (e.g. 5 s of jumps → 5.04 s). Ongoing activity has no limit. Does not change resting animations or Actions previews."))
            Toggle(L("React when a sub-agent finishes"), isOn: $model.petCompletionReactions)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .help(L("The pet jumps for each fresh verified sub-agent completion, in order. Working status stays unchanged."))
                .accessibilityHint(L("Briefly acknowledges a verified sub-agent completion seen while the watcher is running. It never means a session is done."))
            if model.petCompletionReactions {
                note(L("Only fresh completions logged while the watcher is running and caught up count (never history, restarts or re-reads). Each one queues one reaction (up to 50 waiting, at most 60 s each, so not all may play) that acknowledges that sub-agent, not overall success; Working text stays factual. Hidden surfaces do not replay."))
            }
            if let localModels = expressions.localModels {
                PetExpressionSettingsView(expressions: expressions, localModels: localModels)
            }
            Toggle(L("Show pet on the desktop"), isOn: Binding(
                get: { floatingPet.isEnabled },
                set: { floatingPet.setEnabled($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .help(L("Shows the selected pet on the screen, above app windows."))
            .accessibilityHint(L("Shows the selected pet on the desktop. It never takes focus."))
            if floatingPet.isEnabled {
                note(pets.library.selected == nil
                     ? L("Select a pet to show it on the desktop.")
                     : L("Shown above app windows (not over full-screen apps or system menus); it never takes focus."))
                desktopControls
            }
            if let error = pets.sheetError, pets.library.showsPet || floatingPet.isEnabled {
                warning(error)
            }
            if let error = pets.libraryError {
                warning(error)
            }
            switch pets.library.status {
            case .ready: EmptyView()
            case .memoryOnly: note(L("Pets are kept in memory only on this Mac (no storage folder)."))
            case .unreadable: warning(L("The saved pet list could not be read or is missing. Earlier pet data stays on this Mac and is not deleted; your next change starts a new list and keeps any unreadable list aside."))
            case .unavailable: warning(L("The pet storage folder is unavailable; pets cannot be saved."))
            }
            if let pet = pets.library.selected {
                PetAttributionView(record: pet)
            }
        }
    }

    // MARK: Evidence window

    private var evidenceWindowControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(L("Copilot evidence window")).font(.system(size: 11))
                Picker(L("Copilot evidence window"), selection: $model.petEvidenceWindow) {
                    ForEach(PetEvidenceWindow.allCases) { window in
                        Text(verbatim: L("{0} min", window.minutes))
                            .accessibilityLabel(window.minutes == 1 ? L("1 minute") : L("{0} minutes", window.minutes))
                            .tag(window)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(L("Copilot evidence window"))
                .accessibilityValue(model.petEvidenceWindow.minutes == 1
                                    ? L("1 minute") : L("{0} minutes", model.petEvidenceWindow.minutes))
            }
            note(L("A Copilot animation (Work, Review, Plan/Test) keeps looping only while its session or helper produced a new turn or tool start within this window (default 3 min). After that the pet rests and the status says “Activity unconfirmed” — never idle: no idle was reported, and a long silent task may still be running. Any new activity starts it again at once, and an idle reported by the native observer ends that session's work at once (other sessions keep their own state). This is a freshness limit checked every second (header) and every 5 s (desktop) and on each watcher pass, not a scan interval. An open question (Input requested) stays while the observer reports it open."))
        }
    }

    // MARK: Desktop pet

    private var desktopControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L("Size")).font(.system(size: 11))
                Picker(L("Size"), selection: Binding(
                    get: { floatingPet.size },
                    set: { floatingPet.setSize($0) }
                )) {
                    ForEach(FloatingPetSize.allCases) { size in
                        Text(verbatim: L(size.label))
                            .accessibilityLabel(L(size.accessibilityName))
                            .tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(L("Desktop pet size"))
            }
            note(L("To drag the pet, rest the pointer on it for a moment, then press and drag; the position is saved for that display. A click made the instant the pointer arrives may still reach the app behind, as do clicks on transparent areas."))
            note(L("Move the pointer onto the pet and it waves once (it waves again the next time the pointer moves onto it from an empty spot). Double-click it and it jumps in place; four quick clicks play Oops instead. Just for fun: nothing is saved and none of these means anything about Copilot."))
            if floatingPet.savedPlacement != nil {
                Button(L("Reset Position")) { floatingPet.resetPosition() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .accessibilityHint(L("Moves the desktop pet back to the bottom-right corner."))
            }
            Toggle(L("Let the pet wander"), isOn: Binding(
                get: { floatingPet.roams },
                set: { floatingPet.setRoams($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .accessibilityHint(model.petReactionFrequency.wandersOften
                ? L("At Frequent, the desktop pet comes alive every 6 to 10 seconds: about half the time a short walk left or right near its spot, otherwise its resting animation, also while Copilot works.")
                : L("The desktop pet slowly walks a short way left and right while no Copilot activity is shown (idle, or activity unconfirmed within the evidence window)."))
            if floatingPet.roams {
                note(model.petReactionFrequency.wandersOften
                     ? L("At Frequent it comes alive every 6–10 seconds: about half the time a short walk near its spot, otherwise its resting animation, also while Copilot works. This is not activity; reactions to fresh activity come first. Pauses while the watcher is starting, stale or paused, during imports, while you point at or drag it, while hidden, and with Reduce Motion.")
                     : L("Walks a short way while no Copilot activity is shown (idle, or unconfirmed within the evidence window — which is not idle). Pauses during activity, imports, while you point at or drag it, while hidden, and with Reduce Motion."))
                Stepper(
                    value: Binding(
                        get: { floatingPet.minimumWalkDuration },
                        set: { floatingPet.setMinimumWalkDuration($0) }
                    ),
                    in: FloatingPetWalkDuration.range,
                    step: FloatingPetWalkDuration.step
                ) {
                    Text(verbatim: L("Shortest walk: {0} s", Int(floatingPet.minimumWalkDuration.rounded())))
                        .font(.system(size: 11))
                }
                .accessibilityLabel(L("Shortest walk"))
                .accessibilityValue(L("{0} seconds", Int(floatingPet.minimumWalkDuration.rounded())))
                .accessibilityHint(L("Each walk lasts at least this long; the pet walks at normal, 1.5× or double speed, so faster walks go farther. Applies from the next walk."))
                note(L("Each walk lasts at least this long (2–10 s) and goes at normal, 1.5× or double speed, so faster walks cover more ground. Where the screen leaves no room for a walk that long, the pet skips that walk."))
            }
            Toggle(L("Follow mouse cursor"), isOn: Binding(
                get: { floatingPet.followsCursor },
                set: { floatingPet.setFollowsCursor($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .help(L("When you move the mouse, the desktop pet runs after the pointer on its current screen and stops a short way from it."))
            .accessibilityHint(L("When you move the mouse, the desktop pet runs after the pointer on its current screen and stops a short way from it. Separate from wandering."))
            if floatingPet.followsCursor {
                note(L("When you move the mouse away from it, the pet runs after the pointer on its current screen and stops a short way off, so it never runs under the pointer. It stays on screen and never crosses to another display. Pauses while you point at, click or drag it, while a mouse button is held, during reactions, Actions, imports, a starting, stale or paused status, while hidden, and with Reduce Motion; it continues only once you move the mouse again. Where it stops is not saved (only dragging saves a position); turning this off leaves it where it is. With wandering on, wandering waits while it runs and starts again from where it stopped."))
            }
        }
        .padding(.leading, 18)
    }

    // MARK: Library

    private var libraryList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: L("Your pets ({0} of {1})", pets.library.pets.count, PetLibraryStore.maxPets))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
            if pets.library.pets.isEmpty {
                note(pets.libraryLoaded ? L("No pets yet. Use Load a Pet to add one.") : L("Loading…"))
            }
            ForEach(pets.library.pets) { pet in
                row(pet)
            }
        }
    }

    private func row(_ pet: PetRecord) -> some View {
        let selected = pets.library.selectedID == pet.id
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Button {
                    pets.select(selected ? nil : pet.id)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                        Text(verbatim: pet.displayName).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(verbatim: pet.source.kind == .petdex ? L("Petdex") : L("Local ZIP"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(Theme.textTertiary)
                        Label(L("License unknown"), systemImage: "exclamationmark.triangle")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(Theme.warning)
                            .help(L("License unknown"))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("{0}, {1}, license unknown{2}", pet.displayName, pet.source.kind == .petdex ? L("from Petdex") : L("from a local ZIP"), selected ? L(", selected") : ""))
                .accessibilityHint(selected ? L("Deselects this pet") : L("Shows this pet in the header"))
                Button {
                    pendingRemoval = pendingRemoval == pet.id ? nil : pet.id
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help(L("Remove {0}", pet.displayName))
                .accessibilityLabel(L("Remove {0}", pet.displayName))
            }
            .font(.system(size: 11.5))
            if pendingRemoval == pet.id {
                HStack(spacing: 8) {
                    Text(L("Remove this pet and its stored image?"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button(L("Cancel")) { pendingRemoval = nil }
                    Button(L("Remove"), role: .destructive) {
                        pendingRemoval = nil
                        pets.remove(pet.id)
                    }
                }
                .font(.system(size: 10.5))
                .buttonStyle(.borderless)
            }
        }
    }

    // MARK: Import

    @ViewBuilder
    private var importSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch pets.phase {
            case .idle:
                EmptyView()
            case .enteringURL:
                urlEntry
            case .working(let status):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: LD(status)).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    if !pets.isPublishing {
                        Button(L("Cancel")) { pets.dismissImport() }.buttonStyle(.borderless)
                    }
                }
                .accessibilityElement(children: .combine)
            case .reviewLocal(let package):
                reviewLocal(package)
            case .reviewLocalBatch(let urls):
                reviewLocalBatch(urls)
            case .reviewPetdex(let listing):
                reviewPetdex(listing)
            case .failed(let message):
                warning(message)
                Button(L("Dismiss")) { pets.dismissImport() }.buttonStyle(.borderless).font(.system(size: 11))
            case .added(let name):
                Label(L("Added “{0}” and selected it.", name), systemImage: "checkmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.success)
            case .batchFinished(let summary, let failures):
                note(LD(summary))
                ForEach(Array(failures.enumerated()), id: \.offset) { _, message in
                    warning(message)
                }
                Button(L("Done")) { pets.dismissImport() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
            if pets.library.isFull {
                note(L("The library holds {0} pets. Remove one to load another.", PetLibraryStore.maxPets))
            }
            Menu {
                Button(L("From ZIP File…")) { pets.chooseZipFile() }
                Button(L("From Petdex Page Address…")) { pets.beginURLEntry() }
            } label: {
                Label(L("Load a Pet…"), systemImage: "plus.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!pets.canStartImport)
            .accessibilityLabel(L("Load a Pet"))
            .accessibilityHint(L("Choose one or several pet ZIP files on this Mac, or enter a Petdex pet page address. Nothing is downloaded until you approve it."))
        }
    }

    private var urlEntry: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Petdex pet page address"))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
            TextField("https://petdex.dev/pets/…", text: $pets.urlText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
                .onSubmit { pets.lookUp() }
                .accessibilityLabel(L("Petdex pet page address"))
            if let error = pets.urlError {
                warning(error)
            }
            note(L("Look Up reads the public Petdex manifest once (petdex.dev, redirected only to assets.petdex.dev). Nothing else is sent."))
            HStack {
                Button(L("Cancel")) { pets.dismissImport() }
                Spacer()
                Button(L("Look Up")) { pets.lookUp() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(pets.urlText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .font(.system(size: 11))
        }
    }

    private func reviewLocal(_ package: ValidatedPetPackage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: L("Add “{0}”?", package.displayName))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
            detail(L("Source"), L("Local ZIP file (its location is not stored)"))
            detail(L("Atlas"), L("Version {0}, {1}×{2} px", package.atlasVersion.rawValue, package.sourceWidth, package.sourceHeight))
            if let id = package.packageIdentifier { detail(L("pet.json “id”"), id) }
            if let description = package.description { detail(L("pet.json “description”"), description) }
            if let credit = package.declaredCredit { detail(L("pet.json “{0}” (self-declared, unverified)", credit.field), credit.value) }
            if let license = package.declaredLicense { detail(L("pet.json “license” (self-declared, unverified)"), license.value) }
            licenseNotice
            confirmButtons(action: L("Add Pet")) { pets.confirmLocal() }
        }
    }

    private func reviewLocalBatch(_ urls: [URL]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: L("Add pets from {0} ZIP files?", urls.count))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
            detail(L("Source"), L("Local ZIP files (names and locations are not stored)"))
            ForEach(Array(urls.enumerated()), id: \.offset) { index, url in
                Text(verbatim: "\(index + 1). \(PetController.localFileDisplayLabel(url))")
                    .font(.system(size: 10.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            note(L("Each ZIP is checked and saved separately after Add. Invalid ZIPs are skipped and reported. There is room for {0} more pets; only the first successfully added pet is selected.", PetLibraryStore.maxPets - pets.library.pets.count))
            note(L("Cancel stops the remaining ZIPs, but keeps pets already saved. Cancel is unavailable during each atomic save."))
            batchLicenseNotice
            confirmButtons(action: L("Add Pets")) { pets.confirmLocalBatch() }
        }
    }

    private func reviewPetdex(_ listing: PetdexListing) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: L("Download “{0}” from Petdex?", listing.displayName))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
            detail(L("Page"), PetdexURLPolicy.pageURL(slug: listing.slug)?.absoluteString ?? listing.slug)
            detail(L("Manifest “submittedBy”"), listing.submittedBy ?? L("not provided"))
            note(L("“submittedBy” is the submitter name from the Petdex manifest. The Petdex page may show different attribution. Neither is a license."))
            if let kind = listing.kind { detail(L("Manifest “kind”"), kind) }
            detail(L("ZIP"), listing.archiveURL.absoluteString)
            licenseNotice
            confirmButtons(action: L("Download & Add")) { pets.approveDownload() }
        }
    }

    private var licenseNotice: some View {
        usageNotice(
            notice: L("No license is provided for this artwork. It will be stored privately on this Mac and shown only in this app; it is never shared or redistributed."),
            acknowledgment: L("I have permission to use this pet locally, or will use it only for my own local display.")
        )
    }

    private var batchLicenseNotice: some View {
        usageNotice(
            notice: L("No verified license is provided for the artwork in these ZIPs. It will be stored privately on this Mac and shown only in this app; it is never shared or redistributed."),
            acknowledgment: L("For every selected pet, I have permission to use it locally, or will use it only for my own local display.")
        )
    }

    private func usageNotice(notice: String, acknowledgment: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(L("License: unknown"), systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.warning)
            Text(verbatim: notice)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(acknowledgment, isOn: $pets.acknowledgesUnknownLicense)
                .toggleStyle(.checkbox)
                .font(.system(size: 10.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
    }

    private func confirmButtons(action: String, perform: @escaping () -> Void) -> some View {
        HStack {
            Button(L("Cancel")) { pets.dismissImport() }
            Spacer()
            Button(action, action: perform)
                .keyboardShortcut(.defaultAction)
                .disabled(!pets.acknowledgesUnknownLicense || !pets.canStartImport)
        }
        .font(.system(size: 11))
    }

    // MARK: Helpers

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: label).font(.system(size: 9.5, weight: .medium)).foregroundStyle(Theme.textTertiary)
            Text(verbatim: value).font(.system(size: 10.5)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// App and validation messages (fixed copy, translated for display;
    /// file names and other data in them stay as they are).
    private func warning(_ text: String) -> some View {
        Label {
            Text(verbatim: LD(text)).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .font(.system(size: 10.5))
        .foregroundStyle(Theme.warning)
    }
}

/// Stored attribution for the selected pet, labelled by origin.
struct PetAttributionView: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let record: PetRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(L("License: unknown"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(Theme.warning)
            line(L("Local use confirmed {0}; stored privately on this Mac.", Format.dateTime(record.usageConfirmedAt)))
            if let license = record.declaredLicense {
                line(L("pet.json “license” (self-declared, unverified): {0}", license.value))
            }
            if let credit = record.declaredCredit {
                line(L("pet.json “{0}” (self-declared, unverified): {1}", credit.field, credit.value))
            }
            if let id = record.packageIdentifier {
                line(L("pet.json “id”: {0}", id))
            }
            switch record.source.kind {
            case .localArchive:
                line(L("Source: local ZIP file, added {0} (location not stored).", Format.dateTime(record.importedAt)))
            case .petdex:
                if let petdex = record.source.petdex {
                    line(L("Source: Petdex {0}, downloaded {1}.", petdex.pageURL, Format.dateTime(petdex.downloadedAt)))
                    line(L("Petdex manifest “submittedBy”: {0} (submitter name; the Petdex page may show different attribution; not a license).", petdex.submittedBy ?? L("not provided")))
                    line(L("Petdex manifest “displayName”: {0}", petdex.manifestDisplayName))
                }
            }
        }
        .font(.system(size: 10.5))
        .textSelection(.enabled)
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
