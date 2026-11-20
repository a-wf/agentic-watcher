import CAMCore
import SwiftUI

struct SessionsSection: View {
    @ObservedObject var model: AppModel
    let snapshot: MonitorSnapshot
    @State private var showEarlier = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(
                text: "Sessions",
                trailing: sectionTrailing
            )
            if snapshot.sessions.isEmpty {
                Card {
                    Text(emptyText)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    let groups = SessionSnapshot.grouped(snapshot.sessions, now: context.date)
                    // Proven, current copilot-s RTK launch links only (empty
                    // unless the optional card is on and its latest refresh
                    // succeeded; expired/old publications are excluded).
                    let rtkLinks = model.copilotSRTKSessionLinks(now: context.date)
                    LazyVStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: "Open or recently updated", trailing: "\(groups.openOrRecent.count)")
                        Text("Open or follow-up-active sub-agents, or activity within 15 min. Menu count: main sessions without shutdown, or none since a recorded resume; not running.")
                            .font(.system(size: 10, design: .rounded))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        if groups.openOrRecent.isEmpty {
                            Text("No open or recently updated sessions.")
                                .font(.system(size: 11, design: .rounded))
                                .foregroundStyle(Theme.textSecondary)
                        }
                        sessionCards(groups.openOrRecent, now: context.date, rtkLinks: rtkLinks)
                        if !groups.earlier.isEmpty {
                            DisclosureGroup(isExpanded: $showEarlier) {
                                sessionCards(groups.earlier, now: context.date, rtkLinks: rtkLinks)
                                    .padding(.top, 6)
                            } label: {
                                Text(verbatim: "Earlier sessions (\(groups.earlier.count))")
                                    .font(.system(size: 11, weight: .medium, design: .rounded))
                            }
                        }
                    }
                }
            }
        }
    }

    private func sessionCards(
        _ sessions: [SessionSnapshot], now: Date, rtkLinks: [String: CopilotSRTKSessionLinks]
    ) -> some View {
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
                rtkLaunches: rtkLinks[session.key]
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
        var text = "\(snapshot.sessions.count) observed · \(Format.counted(snapshot.openInvocations, "open sub-agent"))"
        let followUp = snapshot.followUpActiveInvocations
        if followUp > 0 { text += " · \(followUp) active (follow-up)" }
        return text
    }

    private var emptyText: String {
        let events = snapshot.coverage.first { $0.kind == .sessionEvents }
        switch events?.rootStatus {
        case .available?:
            if (events?.filesExcludedByWindow ?? 0) > 0 {
                return "No session event logs modified within the \(snapshot.settings.backfillWindowDays)-day backfill window."
            }
            return "No session event logs found in ~/.copilot/session-state/."
        case let status?:
            return "Session root \(status.displayText)."
        case nil:
            return "No session data."
        }
    }
}

struct SessionCard: View {
    let session: SessionSnapshot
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
    /// copilot-s RTK launches whose current publications prove a link to
    /// this exact session key; `nil` (no RTK mention at all) otherwise.
    /// Applies to the session header only: sub-agent rows never get an RTK
    /// mention (publications carry no sub-agent → launch proof; nothing is
    /// inherited). A linked launch does not prove any process is running.
    var rtkLaunches: CopilotSRTKSessionLinks? = nil
    @State private var showCompleted = false
    @State private var showReadFailures = false
    @State private var showDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) { header }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilitySummary)
                .accessibilityHint(expanded ? "Collapse session" : "Expand session")

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    MainSessionRow(session: session, isLast: true, now: now)
                    if session.invocations.isEmpty {
                        Text(session.records > 0 ? "No sub-agent lifecycle records observed in this session." : "No records read yet.")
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
                                Text(verbatim: "Read failures (\(read.count))")
                                    .font(.system(size: 11, weight: .medium, design: .rounded))
                            }
                            .foregroundStyle(Theme.textSecondary)
                            .accessibilityHint(showReadFailures ? "Collapse read failures" : "Expand read failures")
                        }
                        let completed = session.completedAgents
                        if !completed.isEmpty {
                            completedSection(completed)
                        }
                    }
                    DisclosureGroup("Details", isExpanded: $showDetails) {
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
                        Text(verbatim: "Completed (\(completed.count))")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                    }
                    .foregroundStyle(Theme.textSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Completed sub-agents, \(completed.count)")
                .accessibilityHint(showCompleted ? "Collapse completed sub-agents" : "Expand completed sub-agents")
                Spacer(minLength: 4)
                Menu {
                    Picker("Sort completed sub-agents", selection: $completedSort) {
                        ForEach(CompletedSubagentSort.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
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
                .help("Sort completed sub-agents: \(completedSort.title)")
                .accessibilityLabel("Sort completed sub-agents")
                .accessibilityValue(completedSort.title)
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
                        .help("\(session.key)\nName source: \(session.resolvedTitle?.source.displayName ?? "session ID")")
                    Text(verbatim: Format.relative(session.lastEventAt, now: now))
                        .font(.system(size: 10.5, design: .rounded))
                        .foregroundStyle(Theme.textTertiary)
                }
                HStack(spacing: 6) {
                    subagentSummary
                    readStateChip
                    todayUsageSummary
                    rtkLaunchBadge
                }
                if let model = session.latestSelectedModel ?? session.models.first?.model {
                    Chip(text: model, symbol: "cpu", tint: Theme.textSecondary)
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
            Text("no sub-agents observed")
                .font(.system(size: 10.5, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        } else {
            HStack(spacing: 4) {
                Image(systemName: "arrow.turn.down.right").imageScale(.small)
                Text(verbatim: "\(total) sub-agent\(total == 1 ? "" : "s")")
                if open > 0 {
                    Text(verbatim: "· \(open) open").foregroundStyle(Theme.open)
                }
                if followUp > 0 {
                    Text(verbatim: "· \(followUp) active (follow-up)").foregroundStyle(Theme.open)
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
            Text(verbatim: "Today \(TokenFormat.compact(usage.counts.displayedTokens)) tok · \(TokenFormat.costShort(usage.cost))")
                .font(.system(size: 10.5, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Theme.measured)
                .lineLimit(1)
                .help("Today's usage records for this session: \(TokenFormat.grouped(usage.counts.displayedTokens)) tokens, \(TokenFormat.calls(usage.counts.calls)), \(TokenFormat.cost(usage.cost))")
        }
    }

    /// Compact badge only for proven copilot-s RTK launch links; renders
    /// nothing otherwise (no "unknown" or placeholder text).
    @ViewBuilder
    private var rtkLaunchBadge: some View {
        if let links = rtkLaunches, !links.runs.isEmpty {
            Chip(text: CopilotSRTKExportPresentation.badgeText(links), symbol: "bolt.horizontal", tint: Theme.measured)
                .help(CopilotSRTKExportPresentation.badgeHelp(
                    links,
                    checkedAt: links.checkedAt.formatted(date: .abbreviated, time: .shortened)
                ))
                .accessibilityLabel(CopilotSRTKExportPresentation.badgeText(links))
        }
    }

    @ViewBuilder
    private var readStateChip: some View {
        switch session.readState {
        case .caughtUp:
            EmptyView()
        case .pendingTail:
            Chip(text: "partial last record", symbol: "ellipsis", tint: Theme.textTertiary)
                .help("The file ends without a newline; that record is parsed once it is complete.")
        case .backfilling(let remaining):
            Chip(text: "backfilling \(Format.bytes(remaining))", symbol: "arrow.down.circle", tint: Theme.warning)
        case .skippingOversizeRecord:
            Chip(text: "skipping oversize record", symbol: "scissors", tint: Theme.warning)
        case .unreadable(let reason):
            Chip(text: reason.displayText, symbol: "exclamationmark.triangle", tint: Theme.failure)
        case .sourceNotPresent:
            Chip(text: "history only", symbol: "archivebox", tint: Theme.textTertiary)
                .help("The session's event log was not found in this scan; stored aggregates are shown.")
        case .notListedThisPass:
            Chip(text: "not scanned (listing limit)", symbol: "list.bullet.indent", tint: Theme.warning)
                .help("The session directory listing was incomplete this scan; stored aggregates are shown and the read position is kept.")
        }
    }

    private var sessionDetails: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "Session ID: \(session.key)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.textTertiary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            SessionTodayUsageView(usage: todayUsage, frameState: accountingState, updatingBilling: updatingBilling)
                .padding(.bottom, 2)
            if hasDiagnosticUsage {
                Text("Diagnostics · other sources (not in totals)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                    .help("Per-call assistant.usage or OpenTelemetry records, the latest shutdown summary and sub-agent self-reports. Shown for comparison only; never added to usage-record totals.")
            }
            ForEach(session.perCallUsage) { line in
                ModelUsageRow(line: line)
            }
            ForEach(session.summaryUsage) { line in
                ModelUsageRow(line: line)
                    .help("Latest session.shutdown summary (\(Format.counted(session.shutdownRecords, "shutdown record"))); replaced, never summed.")
            }
            if !session.subagentSelfReportedTotal.isUnknown {
                HStack(spacing: 6) {
                    Image(systemName: "person.2.wave.2").imageScale(.small).foregroundStyle(Theme.reported)
                    Text(verbatim: "Sub-agent self-reports: \(Format.tokens(session.subagentSelfReportedTotal.sum)) tokens from \(session.subagentSelfReportedTotal.known) of \(Format.counted(session.invocations.count, "agent run"))")
                        .font(.system(size: 10.5, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            if !hasDiagnosticUsage && session.records > 0 {
                Text("No diagnostic usage from other sources in the records read.")
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
            }
            if !session.models.isEmpty {
                Text(verbatim: "Models observed: " + session.models.map { "\($0.model) (\($0.evidence.displayName))" }.joined(separator: ", "))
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
        var parts = ["\(Format.counted(session.records, "record")) read", "first \(Format.dateTime(session.firstEventAt))"]
        if session.shutdownRecords > 0 {
            parts.append("shutdown recorded \(Format.relative(session.lastShutdownAt, now: now))")
            if session.mainStatus == .reopenedNoShutdownSinceOpening {
                parts.append("resume/start recorded \(Format.relative(session.mainLifecycle.latestOpeningAt, now: now))")
            }
        }
        return parts.joined(separator: " · ")
    }

    private var accessibilitySummary: String {
        var text = "Session \(session.resolvedTitle?.text ?? session.key), name from \(session.resolvedTitle?.source.displayName ?? "session ID"), ID \(session.key), last event \(Format.relative(session.lastEventAt, now: now)), \(Format.counted(session.invocations.count, "sub-agent")), \(session.openInvocations) open, \(session.followUpActiveInvocations) active by follow-up evidence"
        // Only for a proven link; otherwise nothing RTK-related is said.
        if let links = rtkLaunches, !links.runs.isEmpty {
            text += ", \(CopilotSRTKExportPresentation.badgeText(links)) (copilot-s publication; the linked launches only, not the whole session or its sub-agents)"
        }
        return text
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
/// `lastEventAt` (recorded activity, not a working-state signal).
/// No assignment or description text.
struct MainSessionRow: View {
    let session: SessionSnapshot
    let isLast: Bool
    let now: Date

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
                taskLine
                notes
            }
            .padding(.bottom, isLast ? 0 : 10)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    /// First-message excerpt, unless it is already the displayed title.
    @ViewBuilder
    private var taskLine: some View {
        if let excerpt = session.distinctTaskExcerpt {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("Task")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                Text(verbatim: excerpt.text)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(Theme.textPrimary.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .help("First line of the first user message read this run (at most 50 characters; memory only)")
        } else if let unavailable = taskUnavailableText {
            Text("Task excerpt unavailable")
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .help(unavailable + ". Excerpt text is memory only and is never stored.")
                .accessibilityLabel("Task excerpt unavailable. \(unavailable). Excerpt text is memory only and is never stored.")
        }
    }

    /// `nil` when the excerpt is observed (shown as title or task line).
    private var taskUnavailableText: String? {
        switch session.mainTaskExcerpt {
        case .observed:
            return nil
        case .notCaptured:
            return session.records > 0
                ? "First message: not present in the records read"
                : "First message: no records read yet"
        case .notRetained:
            return "First message: not retained (log start read before this app run; text is never stored)"
        case .droppedAtMemoryLimit:
            return "First message: discarded at the in-memory limit"
        case .notRetainedOrDropped:
            return "First message: unavailable (read before this run, or discarded at the in-memory limit)"
        }
    }

    private var titleLine: some View {
        HStack(spacing: 6) {
            Image(systemName: Theme.symbol(for: status))
                .foregroundStyle(Theme.color(for: status))
            Text("Main session")
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .lineLimit(1)
            Spacer(minLength: 4)
            Chip(text: status.shortName, tint: Theme.color(for: status))
                .help(statusHelp)
        }
    }

    private var modelText: String {
        session.latestSelectedModel ?? "selected model not observed"
    }

    private var firstEventText: String {
        guard let first = session.firstEventAt else { return "first event time unknown" }
        return "first event \(Format.relative(first, now: now))"
    }

    private var metaText: String {
        [modelText, firstEventText].joined(separator: " · ")
    }

    private var activityText: String {
        guard let last = session.lastEventAt else { return "Last recorded activity unknown" }
        return "Last recorded activity \(Format.relative(last, now: now))"
    }

    private var activityHelp: String {
        "Event activity can include sub-agent, tool, and session events; it does not establish that the main agent is currently working or responding."
    }

    private var statusHelp: String {
        switch status {
        case .notObserved:
            return "No records have been read for this session yet."
        case .openShutdownNotObserved:
            return "Open · shutdown not observed: no session.shutdown record in the records read. This is not a running state; the session may have ended without a recorded shutdown."
        case .shutdownObserved:
            return "A session.shutdown record was read (latest \(Format.relative(session.lastShutdownAt, now: now))). This does not prove the Copilot process has exited."
        case .shutdownObservedWithLaterEvents:
            return "A session.shutdown record was read (latest \(Format.relative(session.lastShutdownAt, now: now))), and records with later timestamps were also read. Later records alone (sub-agent, tool or usage events) do not reopen a session. This does not prove the Copilot process is running or has exited."
        case .reopenedNoShutdownSinceOpening:
            return "Reopened · no shutdown since recorded resume/start: a main-session resume or start record (\(Format.relative(session.mainLifecycle.latestOpeningAt, now: now))) is dated after every recorded shutdown (latest \(Format.relative(session.lastShutdownAt, now: now))). Counted in the menu bar. This is not a running state; the session may have ended without a recorded shutdown."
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
            notes.append("Records with later timestamps follow the latest shutdown record")
        }
        if status == .shutdownObserved || status == .shutdownObservedWithLaterEvents {
            switch session.mainLifecycle.reconstruction {
            case .complete:
                if session.mainLifecycle.shutdownTimestampUncertain {
                    notes.append("A shutdown record without a usable time (or an unreadable oversize record) prevents resume evidence from applying")
                }
            case .pending:
                notes.append("Older records are still being re-read for resume evidence; status may change")
            case .unavailable:
                notes.append("Resume evidence for records read by an earlier version is unavailable; the recorded shutdown is kept")
            }
        }
        switch session.readState {
        case .caughtUp:
            break
        case .pendingTail, .backfilling, .skippingOversizeRecord:
            if session.records > 0 {
                notes.append("Event log not fully read; status reflects the records read so far")
            }
        case .unreadable, .sourceNotPresent, .notListedThisPass:
            if session.records > 0 {
                notes.append("Event log not read this pass; status reflects stored history")
            }
        }
        return notes
    }

    private var accessibilityText: String {
        var parts = ["Main session"]
        if let title = session.resolvedTitle {
            parts.append("\(title.text), name from \(title.source.displayName)")
        } else {
            parts.append(session.key)
        }
        parts.append(contentsOf: [status.displayName, modelText, firstEventText, activityText, activityHelp])
        if let excerpt = session.distinctTaskExcerpt {
            parts.append("task: \(excerpt.text)")
        } else if let unavailable = taskUnavailableText {
            parts.append("Task excerpt unavailable. \(unavailable). Excerpt text is memory only and is never stored.")
        }
        parts.append(contentsOf: noteLines)
        return parts.joined(separator: ", ")
    }
}

/// One observed sub-agent invocation, nested under its session with a tree
/// connector. Detail text is shown only when observed this run (memory only).
struct InvocationRow: View {
    let invocation: InvocationSnapshot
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
                metaLine
                if case .observed(let title) = invocation.taskTitle {
                    Text(verbatim: title.text)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityLabel("Task title: \(title.text)")
                }
                detailDisclosure(
                    label: "Assignment",
                    detail: invocation.assignment,
                    isOpen: $showAssignment
                )
                detailDisclosure(
                    label: "Agent description",
                    detail: invocation.agentDescription,
                    isOpen: $showDescription
                )
                flags
                if let markAsRead {
                    Button("Mark as read", action: markAsRead)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .accessibilityLabel("Mark as read")
                        .accessibilityHint("Move this failed sub-agent to Read failures in this session")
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
            Text(verbatim: invocation.agentDisplayName ?? invocation.agentName ?? "Agent \(invocation.ordinal) · name not reported")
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
                Chip(text: invocation.state.shortName, tint: Theme.color(for: invocation.state))
                    .help(invocation.state.displayName)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(titleAccessibility)
    }

    static let followUpLabel = "Active (follow-up)"

    private var titleAccessibility: String {
        let name = invocation.agentDisplayName ?? invocation.agentName ?? "Unnamed agent"
        guard invocation.isFollowUpActive else { return "\(name), \(invocation.state.displayName)" }
        return "\(name), \(Self.followUpLabel). \(followUpHelp)"
    }

    /// Evidence and timeout explanation; never claims the agent is running.
    private var followUpHelp: String {
        guard let followUp = invocation.followUp else { return invocation.state.displayName }
        let minutes = Int((followUp.timeout / 60).rounded())
        let evidence: String
        switch followUp.latestEvidence {
        case .resume:
            evidence = "resumed with write_agent \(Format.relative(followUp.lastEvidenceAt, now: now))"
        case .activity:
            evidence = "recorded activity \(Format.relative(followUp.lastEvidenceAt, now: now))"
        }
        return "Background sub-agent \(evidence), after its completion record, and no idle or completed notification has been read since. Shown for up to \(minutes) min after the latest evidence, until a notification closes it, or until a session shutdown is recorded; this is record evidence, not proof it is still running. Original lifecycle: \(invocation.state.displayName)."
    }

    private var modelLabel: String {
        guard let model = invocation.model.map({ TextSanitizer.singleLine($0) }), !model.isEmpty else {
            return "model not reported"
        }
        return model
    }

    private var metaLine: some View {
        var parts: [String] = []
        if let tokens = invocation.selfReportedTotalTokens { parts.append("\(Format.tokens(tokens)) tok (self-report)") }
        if let duration = invocation.selfReportedDurationMs { parts.append("\(Format.duration(milliseconds: duration)) (self-report)") }
        if invocation.state == .open {
            parts.append("started \(Format.relative(invocation.startedAt, now: now))")
        } else if let followUp = invocation.followUp, invocation.isFollowUpActive {
            let verb = followUp.latestEvidence == .resume ? "resumed" : "activity"
            parts.append("\(verb) \(Format.relative(followUp.lastEvidenceAt, now: now))")
        } else if let ended = invocation.endedAt {
            parts.append("ended \(Format.relative(ended, now: now))")
        }
        return Text(verbatim: parts.isEmpty ? "No usage reported" : parts.joined(separator: " · "))
            .font(.system(size: 10.5, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(2)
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
                            Text(verbatim: "· truncated from \(Format.bytes(Int64(text.originalBytes)))")
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityHint(isOpen.wrappedValue ? "Hide \(label.lowercased())" : "Show \(label.lowercased())")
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
            Text(verbatim: "\(label): not present in the records read")
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        case .notRetained:
            Text(verbatim: "\(label): not retained (read before this app run; text is never stored)")
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        case .droppedAtMemoryLimit:
            Text(verbatim: "\(label): read this run but discarded at the in-memory limit")
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
        case .notRetainedOrDropped:
            Text(verbatim: "\(label): unavailable (read before this run, or discarded at the in-memory limit)")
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
            notes.append("Session shutdown recorded after start; completion still not observed")
        }
        if invocation.repeatedLifecycleRecords { notes.append("Repeated lifecycle records for this invocation") }
        if invocation.state == .conflicting { notes.append("Both completed and failed records observed") }
        return notes
    }
}
