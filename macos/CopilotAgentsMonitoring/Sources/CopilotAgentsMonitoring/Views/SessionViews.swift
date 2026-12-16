import CAMCore
import SwiftUI

struct SessionsSection: View {
    @ObservedObject var model: AppModel
    let snapshot: MonitorSnapshot
    let visibleHeight: CGFloat
    @State private var showEarlier = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(
                text: L("Sessions"),
                trailing: sectionTrailing
            )
            .withAccessory {
                SessionMapButton(isShowing: $model.showsSessionMap)
            }
            if snapshot.sessions.isEmpty {
                Card {
                    Text(emptyText)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                if model.showsSessionMap {
                    SessionMapControls(dimension: $model.sessionMapDimension, color: $model.sessionMapColor)
                }
                // The usual 5 s cadence, plus a redraw just after each
                // observer overlay's own deadline, so no observer evidence
                // stays visible past its validity.
                TimelineView(ObserverDeadlineSchedule(
                    period: 5, deadlines: snapshot.sessions.compactMap { $0.observer?.validUntil }
                )) { context in
                    let groups = SessionSnapshot.grouped(snapshot.sessions, now: context.date)
                    LazyVStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: L("Open or recently updated"), trailing: "\(groups.openOrRecent.count)")
                        Text(L("Includes open or follow-up-active sub-agents, or activity in the last 15 min. The menu counts observed main sessions without a recorded shutdown since opening or resuming, not running processes."))
                            .font(.system(size: 10, design: .rounded))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        if groups.openOrRecent.isEmpty {
                            Text(L("No open or recently updated sessions."))
                                .font(.system(size: 11, design: .rounded))
                                .foregroundStyle(Theme.textSecondary)
                        }
                        sessionContent(groups.openOrRecent, now: context.date)
                        if !groups.earlier.isEmpty {
                            DisclosureGroup(isExpanded: $showEarlier) {
                                if showEarlier {
                                    sessionContent(groups.earlier, now: context.date)
                                        .padding(.top, 6)
                                }
                            } label: {
                                Text(verbatim: L("Earlier sessions ({0})", groups.earlier.count))
                                    .font(.system(size: 11, weight: .medium, design: .rounded))
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sessionContent(_ sessions: [SessionSnapshot], now: Date) -> some View {
        if model.showsSessionMap {
            if !sessions.isEmpty {
                SessionMapView(
                    sessions: sessions, now: now, generatedAt: snapshot.generatedAt,
                    visibleHeight: visibleHeight, backfilling: snapshot.backfillInProgress,
                    dimension: model.sessionMapDimension, color: model.sessionMapColor,
                    completedSort: model.completedSubagentSort, readFailures: model.readFailures,
                    observerFreshness: model.petEvidenceWindow.seconds
                )
            }
        } else {
            sessionCards(sessions, now: now)
        }
    }

    private func sessionCards(_ sessions: [SessionSnapshot], now: Date) -> some View {
        ForEach(sessions) { session in
            SessionCard(
                session: session,
                expanded: model.isExpanded(session),
                now: now,
                toggle: { model.toggle(session) },
                completedSort: $model.completedSubagentSort,
                readFailures: $model.readFailures,
                todayUsage: model.todayUsage(forSession: session.key, now: now),
                accountingState: accountingState(now: now),
                updatingBilling: model.displayedAccounting(now: now)?.lane.isUpdatingBilling ?? false,
                observerFreshness: model.petEvidenceWindow.seconds
            )
        }
    }

    /// Shared usage-record frame state for per-session Today lookups, with
    /// the same currentness filter as the header and Today card.
    private func accountingState(now: Date) -> SessionAccountingState {
        if model.displayedAccounting(now: now) != nil { return .available }
        return model.accountingUnavailable ? .unavailable : .loading
    }

    private var sectionTrailing: String {
        var text = L("{0} observed · {1}", snapshot.sessions.count, Format.counted(snapshot.openInvocations, "open sub-agent"))
        let followUp = snapshot.followUpActiveInvocations
        if followUp > 0 { text += L(" · {0} active (follow-up)", followUp) }
        return text
    }

    private var emptyText: String {
        guard let events = snapshot.coverage.first(where: { $0.kind == .sessionEvents }) else {
            return L("No session data from the latest pass. Check Sources & coverage below.")
        }
        switch events.rootStatus {
        case .available:
            if events.pendingBackfillBytes > 0 {
                return L("Session logs are still being read. More can appear as history is backfilled.")
            }
            if events.enumerationFailed || events.enumerationTruncated || !events.rejected.isEmpty {
                return L("No sessions observed yet. Some logs could not be listed or read. Check Sources & coverage below.")
            }
            if events.filesExcludedByWindow > 0 && events.filesExcludedByWindow == events.filesDiscovered {
                return L("The logs found are outside the {0}-day backfill window. See Sources & coverage below, or review Backfill window in Agents settings.", snapshot.settings.backfillWindowDays)
            }
            if events.filesDiscovered > 0 {
                return L("Session logs were found, but no sessions have been recognized. Check Sources & coverage below.")
            }
            return L("No session logs found in ~/.copilot/session-state/. Start a local Copilot session that writes there, then use Scan now.")
        case .missing:
            return L("Session log folder not found at ~/.copilot/session-state/. Start a local Copilot session that writes there, then use Scan now.")
        case let status:
            return L("Session root {0}. Check Sources & coverage below.", LD(status.displayText))
        }
    }
}

/// Same read qualifier on a list card and a map node. It describes the log
/// rather than the recorded session lifecycle or the observer feed.
struct SessionReadNote {
    let text: String
    let symbol: String
    let tint: Color
    var help: String?

    init?(_ state: SessionReadState) {
        switch state {
        case .caughtUp: return nil
        case .pendingTail:
            text = L("partial last record")
            symbol = "ellipsis"
            tint = Theme.textTertiary
            help = L("The file ends without a newline; that record is parsed once it is complete.")
        case .backfilling(let remaining):
            text = L("backfilling {0}", Format.bytes(remaining))
            symbol = "arrow.down.circle"
            tint = Theme.warning
        case .skippingOversizeRecord:
            text = L("skipping oversize record")
            symbol = "scissors"
            tint = Theme.warning
        case .unreadable(let reason):
            text = LD(reason.displayText)
            symbol = "exclamationmark.triangle"
            tint = Theme.failure
        case .sourceNotPresent:
            text = L("history only")
            symbol = "archivebox"
            tint = Theme.textTertiary
            help = L("The session's event log was not found in this scan; stored aggregates are shown.")
        case .notListedThisPass:
            text = L("not scanned (listing limit)")
            symbol = "list.bullet.indent"
            tint = Theme.warning
            help = L("The session directory listing was incomplete this scan; stored aggregates are shown and the read position is kept.")
        }
    }
}

struct SessionCard: View {
    let session: SessionSnapshot
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let expanded: Bool
    let now: Date
    let toggle: () -> Void
    /// Global completed sub-agent order (presentation preference).
    @Binding var completedSort: CompletedSubagentSort
    /// Session-scoped acknowledgements, independent of collector state.
    @Binding var readFailures: Set<ReadFailureIdentity>
    /// This session's Today usage records from the shared frame (exact key,
    /// uncapped); `nil` when none today or no frame (`accountingState`).
    let todayUsage: SessionTokenUsage?
    let accountingState: SessionAccountingState
    let updatingBilling: Bool
    /// Evidence window for the separate observer line (the pet's setting).
    var observerFreshness: TimeInterval? = nil
    @State private var showCompleted = false
    @State private var showReadFailures = false
    @State private var showDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) { header }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilitySummary)
                .accessibilityHint(expanded ? L("Collapse session") : L("Expand session"))

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    MainSessionRow(session: session, isLast: true, now: now, observerFreshness: observerFreshness)
                    if session.invocations.isEmpty {
                        Text(session.records > 0 ? L("No sub-agent lifecycle records observed in this session.") : L("No records read yet."))
                            .font(.system(size: 10.5, design: .rounded))
                            .foregroundStyle(Theme.textTertiary)
                    } else {
                        // Open and follow-up-active invocations share the
                        // active area, in observed order.
                        invocationRows(session.activeAgents)
                        invocationRows(session.problemAgents.filter { !isReadFailure($0) }, allowMarkAsRead: true)
                        let read = session.problemAgents.filter { isReadFailure($0) }
                        if !read.isEmpty {
                            DisclosureGroup(isExpanded: $showReadFailures) {
                                invocationRows(read)
                                    .padding(.top, 6)
                            } label: {
                                Text(verbatim: L("Read failures ({0})", read.count))
                                    .font(.system(size: 11, weight: .medium, design: .rounded))
                            }
                            .foregroundStyle(Theme.textSecondary)
                            .accessibilityHint(showReadFailures ? L("Collapse read failures") : L("Expand read failures"))
                        }
                        let completed = session.completedAgents
                        if !completed.isEmpty {
                            completedSection(completed)
                        }
                    }
                    DisclosureGroup(L("Details"), isExpanded: $showDetails) {
                        sessionDetails.padding(.top, 6)
                    }
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                }
                .padding(.top, 10)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).fill(Theme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
                .stroke(session.activeInvocations > 0 ? Theme.open.opacity(0.35) : Theme.stroke, lineWidth: 1)
        )
    }

    /// Completed disclosure with a separate sort menu: the chevron/title
    /// button only toggles disclosure; the menu only changes the order.
    private func completedSection(_ completed: [InvocationSnapshot]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    showCompleted.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: showCompleted ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .frame(width: 10)
                        Text(verbatim: L("Completed ({0})", completed.count))
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                    }
                    .foregroundStyle(Theme.textSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("Completed sub-agents, {0}", completed.count))
                .accessibilityHint(showCompleted ? L("Collapse completed sub-agents") : L("Expand completed sub-agents"))
                Spacer(minLength: 4)
                Menu {
                    Picker(L("Sort completed sub-agents"), selection: $completedSort) {
                        ForEach(CompletedSubagentSort.allCases, id: \.self) { option in
                            Text(LD(option.title)).tag(option)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L("Sort completed sub-agents: {0}", LD(completedSort.title)))
                .accessibilityLabel(L("Sort completed sub-agents"))
                .accessibilityValue(LD(completedSort.title))
            }
            if showCompleted {
                invocationRows(completedSort.sorted(completed))
                    .padding(.top, 6)
            }
        }
    }

    private func isReadFailure(_ invocation: InvocationSnapshot) -> Bool {
        guard let identity = ReadFailureIdentity(sessionKey: session.key, invocation: invocation) else { return false }
        return readFailures.contains(identity)
    }

    private func markAsReadAction(_ invocation: InvocationSnapshot) -> (() -> Void)? {
        guard let identity = ReadFailureIdentity(sessionKey: session.key, invocation: invocation) else { return nil }
        return { _ = readFailures.insert(identity) }
    }

    private func invocationRows(
        _ invocations: [InvocationSnapshot], allowMarkAsRead: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(invocations.enumerated()), id: \.element.id) { index, invocation in
                InvocationRow(
                    invocation: invocation, isLast: index == invocations.count - 1, now: now,
                    markAsRead: allowMarkAsRead ? markAsReadAction(invocation) : nil
                )
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 10)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: session.resolvedTitle?.text ?? Format.shortKey(session.key))
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(L("{0}\nName source: {1}", session.key, session.resolvedTitle.map { LD($0.source.displayName) } ?? L("session ID")))
                    Text(verbatim: Format.relative(session.lastEventAt, now: now))
                        .font(.system(size: 10.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                }
                HStack(spacing: 6) {
                    subagentSummary
                    readStateChip
                    observerChip
                    todayUsageSummary
                }
                HStack(spacing: 6) {
                    if let model = session.latestSelectedModel {
                        Chip(text: L("Selected model (observed): {0}", model), symbol: "cpu", tint: Theme.textSecondary)
                            .help(L("Observed from session.start or session.model_change selected-model records; this is not evidence of Fusion participation."))
                    }
                }
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var subagentSummary: some View {
        let total = session.invocations.count
        let open = session.openInvocations
        let followUp = session.followUpActiveInvocations
        if total == 0 {
            Text(L("no sub-agents observed"))
                .font(.system(size: 10.5, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        } else {
            HStack(spacing: 4) {
                Image(systemName: "arrow.turn.down.right").imageScale(.small)
                Text(verbatim: Format.counted(total, "sub-agent"))
                if open > 0 {
                    Text(verbatim: L("· {0} open", open)).foregroundStyle(Theme.open)
                }
                if followUp > 0 {
                    Text(verbatim: L("· {0} active (follow-up)", followUp)).foregroundStyle(Theme.open)
                }
            }
            .font(.system(size: 10.5, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
        }
    }

    /// Compact Today usage-record figures (same frame and formatters as the
    /// Tokens tab); nothing when the session has no usage records today.
    @ViewBuilder
    private var todayUsageSummary: some View {
        if let usage = todayUsage, usage.counts.calls > 0 {
            Text(verbatim: L("Today {0} tok · {1}", TokenFormat.compact(usage.counts.displayedTokens), TokenFormat.costShort(usage.cost)))
                .font(.system(size: 10.5, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Theme.measured)
                .lineLimit(1)
                .help(L("Today's usage records for this session: {0} tokens, {1}, {2}", TokenFormat.grouped(usage.counts.displayedTokens), TokenFormat.calls(usage.counts.calls), TokenFormat.cost(usage.cost)))
        }
    }

    /// Separate from the recorded status: a connected observer (fresh,
    /// exactly matched feed) is never shown as running, working or done.
    @ViewBuilder
    private var observerChip: some View {
        if let observer = session.observer, observer.isCurrent(now: now) {
            Chip(text: L("Observer connected"), symbol: "dot.radiowaves.left.and.right", tint: Theme.textSecondary)
                .help(ObserverOverlayText.connectionHelp(observer, now: now))
        }
    }

    @ViewBuilder
    private var readStateChip: some View {
        if let note = SessionReadNote(session.readState) {
            let chip = Chip(text: note.text, symbol: note.symbol, tint: note.tint)
            if let help = note.help { chip.help(help) } else { chip }
        }
    }

    private var sessionDetails: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: L("Session ID: {0}", session.key))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.textTertiary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            SessionTodayUsageView(usage: todayUsage, frameState: accountingState, updatingBilling: updatingBilling)
                .padding(.bottom, 2)
            if hasDiagnosticUsage {
                Text(L("Diagnostics · other sources (not in totals)"))
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .help(L("Per-call assistant.usage or OpenTelemetry records, the latest shutdown summary and sub-agent self-reports. Shown for comparison only; never added to usage-record totals."))
            }
            ForEach(session.perCallUsage) { line in
                ModelUsageRow(line: line)
            }
            ForEach(session.summaryUsage) { line in
                ModelUsageRow(line: line)
                    .help(L("Latest session.shutdown summary ({0}); replaced, never summed.", Format.counted(session.shutdownRecords, "shutdown record")))
            }
            if !session.subagentSelfReportedTotal.isUnknown {
                HStack(spacing: 6) {
                    Image(systemName: "person.2.wave.2").imageScale(.small).foregroundStyle(Theme.reported)
                    Text(verbatim: L("Sub-agent self-reports: {0} tokens from {1} of {2}", Format.tokens(session.subagentSelfReportedTotal.sum), session.subagentSelfReportedTotal.known, Format.counted(session.invocations.count, "agent run")))
                        .font(.system(size: 10.5, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            if !hasDiagnosticUsage && session.records > 0 {
                Text(L("No diagnostic usage from other sources in the records read."))
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
            }
            if !session.models.isEmpty {
                Text(verbatim: L("Models observed: ") + session.models.map { "\($0.model) (\(LD($0.evidence.displayName)))" }.joined(separator: ", "))
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: metaLine)
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Any non-usage-record (diagnostic) usage for this session.
    private var hasDiagnosticUsage: Bool {
        !session.perCallUsage.isEmpty || !session.summaryUsage.isEmpty || !session.subagentSelfReportedTotal.isUnknown
    }

    private var metaLine: String {
        var parts = [L("{0} read", Format.counted(session.records, "record")), L("first {0}", Format.dateTime(session.firstEventAt))]
        if session.shutdownRecords > 0 {
            parts.append(L("shutdown recorded {0}", Format.relative(session.lastShutdownAt, now: now)))
            if session.mainStatus == .reopenedNoShutdownSinceOpening {
                parts.append(L("resume/start recorded {0}", Format.relative(session.mainLifecycle.latestOpeningAt, now: now)))
            }
        }
        return parts.joined(separator: " · ")
    }

    private var accessibilitySummary: String {
        let summary = L("Session {0}, name from {1}, ID {2}, last event {3}, {4}, {5} open, {6} active by follow-up evidence", session.resolvedTitle?.text ?? session.key, session.resolvedTitle.map { LD($0.source.displayName) } ?? L("session ID"), session.key, Format.relative(session.lastEventAt, now: now), Format.counted(session.invocations.count, "sub-agent"), session.openInvocations, session.followUpActiveInvocations)
        var details: [String] = []
        if let model = session.latestSelectedModel {
            details.append(L("Selected model (observed): {0}", model))
        }
        if let observer = session.observer, observer.isCurrent(now: now) {
            details.append(ObserverOverlayText.line(observer.activity(now: now, freshness: observerFreshness)))
        }
        return details.isEmpty ? summary : summary + ", " + details.joined(separator: ", ")
    }
}

/// Tree connector shared by the main-session row and sub-agent rows.
struct TreeConnector: View {
    let isLast: Bool

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.tree).frame(width: 1, height: 9)
            Rectangle().fill(Theme.tree).frame(width: 8, height: 1).offset(x: 4)
            if !isLast {
                Rectangle().fill(Theme.tree).frame(width: 1).frame(maxHeight: .infinity)
            } else {
                Spacer(minLength: 0)
            }
        }
        .frame(width: 12, alignment: .leading)
        .padding(.leading, 4)
        .accessibilityHidden(true)
    }
}

/// The main session itself, shown first in an expanded session card and
/// styled like an `InvocationRow`. Uses only data already in the snapshot:
/// `mainStatus` (explicit shutdown records and root start/resume evidence
/// only, never freshness or generic later records),
/// `latestSelectedModel` (selected-model evidence only, never a sub-agent or
/// usage model), `resolvedTitle` (memory-only saved/workspace name or summary,
/// else the first-message excerpt), `mainTaskExcerpt` (memory-only, ≤ 50
/// scalars of the first eligible candidate `user.message`; never the full
/// prompt), `firstEventAt` (not necessarily the session start), and
/// `lastEventAt` (recorded activity, not a working-state signal), and,
/// only while a fresh feed matches the session exactly, the separate
/// `observer` overlay (its own line; never changes the status chip).
/// Labeled "Top-level session" (neutral: it can be a helper session that
/// Copilot started itself); the actual title stays in the card header.
/// No assignment or description text.
struct MainSessionRow: View {
    let session: SessionSnapshot
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let isLast: Bool
    let now: Date
    /// Evidence window for the separate observer line (the pet's setting).
    var observerFreshness: TimeInterval? = nil

    private var status: MainSessionStatus { session.mainStatus }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            TreeConnector(isLast: isLast)
            VStack(alignment: .leading, spacing: 4) {
                titleLine
                Text(verbatim: metaText)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                Text(verbatim: activityText)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                    .help(activityHelp)
                observerLine
                taskLine
                notes
            }
            .padding(.bottom, isLast ? 0 : 10)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    /// Current observer activity, only while a fresh feed matches this
    /// session exactly; a separate line that never changes the recorded
    /// status chip (nothing when stale, disconnected or absent).
    @ViewBuilder
    private var observerLine: some View {
        if let observer = currentObserver {
            let activity = observer.activity(now: now, freshness: observerFreshness)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .imageScale(.small)
                    .accessibilityHidden(true)
                Text(verbatim: ObserverOverlayText.line(activity))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 10.5, design: .rounded))
            .foregroundStyle(activity.isActive ? Theme.open : Theme.textSecondary)
            .help(ObserverOverlayText.activityHelp(observer, now: now))
        }
    }

    private var currentObserver: SessionObserverOverlay? {
        guard let observer = session.observer, observer.isCurrent(now: now) else { return nil }
        return observer
    }

    /// First-message excerpt, unless it is already the displayed title.
    @ViewBuilder
    private var taskLine: some View {
        if let excerpt = session.distinctTaskExcerpt {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(L("Task"))
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                Text(verbatim: excerpt.text)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(Theme.textPrimary.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .help(L("First line of the first user message read this run (at most 50 characters; memory only)"))
        } else if let unavailable = taskUnavailableText {
            Text(L("Task excerpt unavailable"))
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .help(unavailable + L(". Excerpt text is memory only and is never stored."))
                .accessibilityLabel(L("Task excerpt unavailable. {0}. Excerpt text is memory only and is never stored.", unavailable))
        }
    }

    /// `nil` when the excerpt is observed (shown as title or task line).
    private var taskUnavailableText: String? {
        switch session.mainTaskExcerpt {
        case .observed:
            return nil
        case .notCaptured:
            return session.records > 0
                ? L("First message: not present in the records read")
                : L("First message: no records read yet")
        case .notRetained:
            return L("First message: not retained (log start read before this app run; text is never stored)")
        case .droppedAtMemoryLimit:
            return L("First message: discarded at the in-memory limit")
        case .notRetainedOrDropped:
            return L("First message: unavailable (read before this run, or discarded at the in-memory limit)")
        }
    }

    private var titleLine: some View {
        HStack(spacing: 6) {
            Image(systemName: Theme.symbol(for: status))
                .foregroundStyle(Theme.color(for: status))
            Text(L("Top-level session"))
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .lineLimit(1)
            Spacer(minLength: 4)
            Chip(text: LD(status.shortName), tint: Theme.color(for: status))
                .help(statusHelp)
        }
    }

    private var modelText: String {
        guard let model = session.latestSelectedModel else { return L("selected model not observed") }
        return L("Selected model (observed): {0}", model)
    }

    private var firstEventText: String {
        guard let first = session.firstEventAt else { return L("first event time unknown") }
        return L("first event {0}", Format.relative(first, now: now))
    }

    private var metaText: String {
        [modelText, firstEventText].joined(separator: " · ")
    }

    private var activityText: String {
        guard let last = session.lastEventAt else { return L("Last recorded activity unknown") }
        return L("Last recorded activity {0}", Format.relative(last, now: now))
    }

    private var activityHelp: String {
        L("Event activity can include sub-agent, tool, and session events; it does not establish that the main agent is currently working or responding.")
    }

    private var statusHelp: String {
        switch status {
        case .notObserved:
            return L("No records have been read for this session yet.")
        case .openShutdownNotObserved:
            return L("Open · shutdown not observed: no session.shutdown record in the records read. This is not a running state; the session may have ended without a recorded shutdown.")
        case .shutdownObserved:
            return L("A session.shutdown record was read (latest {0}). This does not prove the Copilot process has exited.", Format.relative(session.lastShutdownAt, now: now))
        case .shutdownObservedWithLaterEvents:
            return L("A session.shutdown record was read (latest {0}), and records with later timestamps were also read. Later records alone (sub-agent, tool or usage events) do not reopen a session. This does not prove the Copilot process is running or has exited.", Format.relative(session.lastShutdownAt, now: now))
        case .reopenedNoShutdownSinceOpening:
            return L("Reopened · no shutdown since recorded resume/start: a main-session resume or start record ({0}) is dated after every recorded shutdown (latest {1}). Counted in the menu bar. This is not a running state; the session may have ended without a recorded shutdown.", Format.relative(session.mainLifecycle.latestOpeningAt, now: now), Format.relative(session.lastShutdownAt, now: now))
        }
    }

    @ViewBuilder
    private var notes: some View {
        let notes = noteLines
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle")
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    private var noteLines: [String] {
        var notes: [String] = []
        if status == .shutdownObservedWithLaterEvents {
            notes.append(L("Records with later timestamps follow the latest shutdown record"))
        }
        if status == .shutdownObserved || status == .shutdownObservedWithLaterEvents {
            switch session.mainLifecycle.reconstruction {
            case .complete:
                if session.mainLifecycle.shutdownTimestampUncertain {
                    notes.append(L("A shutdown record without a usable time (or an unreadable oversize record) prevents resume evidence from applying"))
                }
            case .pending:
                notes.append(L("Older records are still being re-read for resume evidence; status may change"))
            case .unavailable:
                notes.append(L("Resume evidence for records read by an earlier version is unavailable; the recorded shutdown is kept"))
            }
        }
        switch session.readState {
        case .caughtUp:
            break
        case .pendingTail, .backfilling, .skippingOversizeRecord:
            if session.records > 0 {
                notes.append(L("Event log not fully read; status reflects the records read so far"))
            }
        case .unreadable, .sourceNotPresent, .notListedThisPass:
            if session.records > 0 {
                notes.append(L("Event log not read this pass; status reflects stored history"))
            }
        }
        return notes
    }

    private var accessibilityText: String {
        var parts = [L("Top-level session")]
        if let title = session.resolvedTitle {
            parts.append(L("{0}, name from {1}", title.text, LD(title.source.displayName)))
        } else {
            parts.append(session.key)
        }
        parts.append(contentsOf: [LD(status.displayName), modelText, firstEventText, activityText, activityHelp])
        if let observer = currentObserver {
            parts.append(ObserverOverlayText.line(observer.activity(now: now, freshness: observerFreshness)))
        }
        if let excerpt = session.distinctTaskExcerpt {
            parts.append(L("task: {0}", excerpt.text))
        } else if let unavailable = taskUnavailableText {
            parts.append(L("Task excerpt unavailable. {0}. Excerpt text is memory only and is never stored.", unavailable))
        }
        parts.append(contentsOf: noteLines)
        return parts.joined(separator: ", ")
    }
}

/// One observed sub-agent invocation, nested under its session with a tree
/// connector. Detail text is shown only when observed this run (memory only).
struct InvocationRow: View {
    let invocation: InvocationSnapshot
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let isLast: Bool
    let now: Date
    var markAsRead: (() -> Void)? = nil
    @State private var showAssignment = false
    @State private var showDescription = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            TreeConnector(isLast: isLast)
            VStack(alignment: .leading, spacing: 4) {
                titleLine
                Chip(text: modelLabel, symbol: "cpu", tint: Theme.textSecondary)
                    .help(modelHelp)
                    .accessibilityHint(modelHelp)
                Text(verbatim: selectionOriginLabel)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(selectionOriginHelp)
                    .accessibilityHint(selectionOriginHelp)
                metaLine
                if case .observed(let title) = invocation.taskTitle {
                    Text(verbatim: title.text)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityLabel(L("Task title: {0}", title.text))
                }
                detailDisclosure(
                    label: L("Assignment"),
                    detail: invocation.assignment,
                    isOpen: $showAssignment
                )
                detailDisclosure(
                    label: L("Agent description"),
                    detail: invocation.agentDescription,
                    isOpen: $showDescription
                )
                flags
                if let markAsRead {
                    Button(L("Mark as read"), action: markAsRead)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .accessibilityLabel(L("Mark as read"))
                        .accessibilityHint(L("Move this failed sub-agent to Read failures in this session"))
                }
            }
            .padding(.bottom, isLast ? 0 : 10)
        }
    }

    private var titleLine: some View {
        HStack(spacing: 6) {
            Image(systemName: invocation.isFollowUpActive ? Theme.followUpSymbol : Theme.symbol(for: invocation.state))
                .foregroundStyle(invocation.isFollowUpActive ? Theme.open : Theme.color(for: invocation.state))
                .accessibilityHidden(true)
            Text(verbatim: invocation.agentDisplayName ?? invocation.agentName ?? L("Agent {0} · name not reported", invocation.ordinal))
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .lineLimit(1)
            if let name = invocation.agentName, name != invocation.agentDisplayName, invocation.agentDisplayName != nil {
                Text(verbatim: name)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if invocation.isFollowUpActive {
                Chip(text: Self.followUpLabel, tint: Theme.open)
                    .help(followUpHelp)
            } else {
                Chip(text: LD(invocation.state.shortName), tint: Theme.color(for: invocation.state))
                    .help(LD(invocation.state.displayName))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(titleAccessibility)
    }

    static var followUpLabel: String { L("Active (follow-up)") }

    private var titleAccessibility: String {
        let name = invocation.agentDisplayName ?? invocation.agentName ?? L("Unnamed agent")
        guard invocation.isFollowUpActive else { return "\(name), \(LD(invocation.state.displayName))" }
        return "\(name), \(Self.followUpLabel). \(followUpHelp)"
    }

    /// Evidence and timeout explanation; never claims the agent is running.
    private var followUpHelp: String {
        guard let followUp = invocation.followUp else { return LD(invocation.state.displayName) }
        let minutes = Int((followUp.timeout / 60).rounded())
        let evidence: String
        switch followUp.latestEvidence {
        case .resume:
            evidence = L("resumed with write_agent {0}", Format.relative(followUp.lastEvidenceAt, now: now))
        case .activity:
            evidence = L("recorded activity {0}", Format.relative(followUp.lastEvidenceAt, now: now))
        }
        return L("Background sub-agent {0}, after its completion record, and no idle or completed notification has been read since. Shown for up to {1} min after the latest evidence, until a notification closes it, or until a session shutdown is recorded; this is record evidence, not proof it is still running. Original lifecycle: {2}.", evidence, minutes, LD(invocation.state.displayName))
    }

    private var modelLabel: String {
        guard let model = invocation.model.map({ TextSanitizer.singleLine($0) }), !model.isEmpty else {
            return L("model not reported")
        }
        return L("Observed model: {0}", model)
    }

    private var modelHelp: String {
        return L("Reported by sub-agent events: the latest observed terminal model takes precedence over a start model. Auto alone does not identify a concrete model. Historical configuration match is unavailable.")
    }

    private var selectionOriginLabel: String {
        guard invocation.startMetadataObserved else {
            return L("Start-event details not observed · selection origin unknown")
        }
        let origin: String
        switch invocation.startSelectionOrigin {
        case .sessionInheritance: origin = L("Session inheritance")
        case .explicitOverride: origin = L("Explicit override")
        case .configuredRequired: origin = L("Configured requirement")
        case .configuredPreference: origin = L("Configured preference")
        case .agentDefinitionDefault: origin = L("Agent definition default")
        case .unknown: origin = L("Unknown")
        case nil: origin = L("Not recorded")
        }
        if let model = invocation.startRecordModel.map({ TextSanitizer.singleLine($0) }), !model.isEmpty {
            return L("Start event observed · selection origin for {0}: {1}", model, origin)
        }
        return L("Start event observed · selection origin: {0}", origin)
    }

    private var selectionOriginHelp: String {
        if !invocation.startMetadataObserved {
            return L("Start-event selection details were not captured; this does not establish whether a start event occurred.")
        }
        return L("The start event was observed. Any selection origin applies only to its start model; a different terminal model may be shown above. This does not prove the historical configuration or Fusion participation.")
    }

    private var metaLine: some View {
        var parts: [String] = []
        if let tokens = invocation.selfReportedTotalTokens { parts.append(L("{0} tok (self-report)", Format.tokens(tokens))) }
        if let duration = invocation.selfReportedDurationMs { parts.append(L("{0} (self-report)", Format.duration(milliseconds: duration))) }
        if invocation.state == .open {
            parts.append(L("started {0}", Format.relative(invocation.startedAt, now: now)))
        } else if let followUp = invocation.followUp, invocation.isFollowUpActive {
            let when = Format.relative(followUp.lastEvidenceAt, now: now)
            parts.append(followUp.latestEvidence == .resume ? L("resumed {0}", when) : L("activity {0}", when))
        } else if let ended = invocation.endedAt {
            parts.append(L("ended {0}", Format.relative(ended, now: now)))
        }
        let report = parts.isEmpty ? L("No usage reported") : parts.joined(separator: " · ")
        return Text(verbatim: report + " · " + L("Cost unavailable · unattributed"))
            .font(.system(size: 10.5, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(2)
            .help(L("Watcher cannot attribute cost to this sub-agent because no proven usage-call-to-invocation association is available."))
    }

    @ViewBuilder
    private func detailDisclosure(label: String, detail: DetailText, isOpen: Binding<Bool>) -> some View {
        switch detail {
        case .observed(let text):
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    isOpen.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isOpen.wrappedValue ? "chevron.down" : "chevron.right").imageScale(.small)
                        Text(label)
                        if text.truncated {
                            Text(verbatim: L("· truncated from {0}", Format.bytes(Int64(text.originalBytes))))
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityHint(isOpen.wrappedValue ? L("Hide {0}", label.lowercased()) : L("Show {0}", label.lowercased()))
                if isOpen.wrappedValue {
                    ScrollView {
                        Text(verbatim: text.text)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(8)
                    }
                    .frame(maxHeight: 160)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.25)))
                }
            }
        case .notCaptured:
            Text(verbatim: L("{0}: not present in the records read", label))
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        case .notRetained:
            Text(verbatim: L("{0}: not retained (read before this app run; text is never stored)", label))
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        case .droppedAtMemoryLimit:
            Text(verbatim: L("{0}: read this run but discarded at the in-memory limit", label))
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        case .notRetainedOrDropped:
            Text(verbatim: L("{0}: unavailable (read before this run, or discarded at the in-memory limit)", label))
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        }
    }

    @ViewBuilder
    private var flags: some View {
        let notes = flagNotes
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle")
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    private var flagNotes: [String] {
        var notes: [String] = []
        if invocation.shutdownRecordedAfterStart {
            notes.append(L("Session shutdown recorded after start; completion still not observed"))
        }
        if invocation.repeatedLifecycleRecords { notes.append(L("Repeated lifecycle records for this invocation")) }
        if invocation.state == .conflicting { notes.append(L("Both completed and failed records observed")) }
        return notes
    }
}

/// Fixed copy for the separate native observer overlay (Sessions list).
/// Heartbeat means only that an observer is connected: never process
/// liveness, work or success.
enum ObserverOverlayText {
    static func line(_ activity: SessionObserverActivity) -> String {
        L("Observer now: {0}", LD(activity.label))
    }

    static func connectionHelp(_ observer: SessionObserverOverlay, now: Date) -> String {
        L("A Copilot CLI observer is writing a fresh feed for this exact session (last heartbeat {0}). This only means an observer is connected: it does not prove that Copilot is running, working or succeeded. The recorded status comes from session logs only.", Format.relative(observer.heartbeatAt, now: now))
    }

    static func activityHelp(_ observer: SessionObserverOverlay, now: Date) -> String {
        L("Current activity from the connected observer together with newly read session-log records (as the pet shows it); separate from the recorded status, which it never changes. Main-agent idle does not mean sub-agents are quiet. Events before the observer connected or while it was disconnected are not seen. Last heartbeat {0}.", Format.relative(observer.heartbeatAt, now: now))
    }
}

/// A periodic timeline (`period` seconds from the start) that also fires
/// just after each deadline (`ObserverDeadlineSchedule.margin` later), so a
/// view rechecks observer freshness exactly when it expires instead of up
/// to one period later. Deadlines in the past are ignored; the sequence is
/// lazy and the deadline list is bounded by the matched feeds.
struct ObserverDeadlineSchedule: TimelineSchedule {
    /// After the deadline, so the freshness check is already false.
    static let margin: TimeInterval = 0.05

    let period: TimeInterval
    let deadlines: [Date]

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        let upcoming = Set(deadlines.map { $0.addingTimeInterval(Self.margin) }).filter { $0 > startDate }.sorted()
        return Entries(periodic: startDate, period: max(period, 0.5), deadlines: upcoming)
    }

    struct Entries: Sequence, IteratorProtocol {
        var periodic: Date
        let period: TimeInterval
        let deadlines: [Date]
        var index = 0

        mutating func next() -> Date? {
            if index < deadlines.count, deadlines[index] < periodic {
                defer { index += 1 }
                return deadlines[index]
            }
            if index < deadlines.count, deadlines[index] == periodic { index += 1 }
            defer { periodic = periodic.addingTimeInterval(period) }
            return periodic
        }
    }
}
