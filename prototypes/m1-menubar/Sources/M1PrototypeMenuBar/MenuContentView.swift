import M1PrototypeCore
import SwiftUI

/// Popover content. Renders snapshot facts only; never reads sources.
/// States are conveyed by text and symbols, never by color alone.
struct MenuContentView: View {
    @ObservedObject var model: MonitorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            if let snapshot = model.snapshot {
                SnapshotView(snapshot: snapshot)
            } else {
                Text(model.isLoading ? "Loading…" : "No data loaded. Choose FIXTURE or select one live events.jsonl.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            controls
            Text("Prototype only · in memory · not M1 acceptance")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 360)
    }

    private var header: some View {
        HStack {
            Text("Copilot Agents Monitoring")
                .font(.headline)
            Spacer()
            if model.isLoading {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Loading")
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Load FIXTURE") { model.loadFixture() }
                Button("Select LIVE events.jsonl…") { model.selectLiveFile() }
            }
            HStack {
                Button("Reload") { model.reload() }
                    .disabled(!model.canReload || model.isLoading)
                    .keyboardShortcut("r")
                Button("Clear") { model.clear() }
                    .disabled(model.snapshot == nil && !model.isLoading)
                Spacer()
                Button("Quit") { model.quit() }
                    .keyboardShortcut("q")
            }
        }
    }
}

private struct SnapshotView: View {
    let snapshot: MonitorSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(snapshot.mode.rawValue)
                    .font(.caption.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary))
                    .accessibilityLabel("Mode \(snapshot.mode.rawValue)")
                Label(healthText, systemImage: healthSymbol)
                    .font(.caption)
                Spacer()
                Text(snapshot.loadedAt, style: .time)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Loaded at \(snapshot.loadedAt.formatted(date: .omitted, time: .standard))")
            }

            if case .rejected(let reason) = snapshot.sourceStatus {
                Label(reason.displayText, systemImage: "xmark.octagon")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Coverage: \(coverageText)")
                    .font(.caption)
                stateCounts
                recordCounts
                invocationList
                issueList
            }
        }
    }

    private var healthText: String {
        switch snapshot.health {
        case .ok: return "Health: OK"
        case .degraded: return "Health: degraded"
        case .unavailable: return "Health: unavailable"
        }
    }

    private var healthSymbol: String {
        switch snapshot.health {
        case .ok: return "checkmark.circle"
        case .degraded: return "exclamationmark.triangle"
        case .unavailable: return "xmark.octagon"
        }
    }

    private var coverageText: String {
        switch snapshot.coverage {
        case .complete: return "complete for this bounded read"
        case .partial: return "partial — some input not examined or ignored"
        case .none: return "none"
        }
    }

    private var stateCounts: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Invocations: \(snapshot.invocations.count)")
                .font(.subheadline.bold())
            ForEach(InvocationState.allCases, id: \.self) { state in
                let count = snapshot.count(of: state)
                if count > 0 {
                    Text("• \(state.displayName): \(count)")
                        .font(.caption)
                }
            }
            Text("No running state is inferred; open means no terminal record was observed.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var recordCounts: some View {
        let c = snapshot.counts
        return Text(
            "Records \(c.recordsExamined) · objects \(c.objectsParsed) · started \(c.subagentStarted) · completed \(c.subagentCompleted) · failed \(c.subagentFailed) · tool starts \(c.toolExecutionStart) · other types \(c.otherEventTypes) · \(c.bytesExamined) bytes"
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var invocationList: some View {
        if !snapshot.invocations.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(snapshot.invocations) { invocation in
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(invocation.label) — \(invocation.state.displayName)")
                                .font(.caption)
                            Text(detailText(invocation))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
        }
    }

    private func detailText(_ invocation: InvocationSummary) -> String {
        var text = "Spawning tool start: \(invocation.spawningToolStartObserved ? "observed" : "not observed")"
        if invocation.hasDuplicateLifecycleRecords { text += " · repeated records" }
        return text
    }

    @ViewBuilder
    private var issueList: some View {
        if !snapshot.issues.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Issues")
                    .font(.subheadline.bold())
                ForEach(snapshot.issues) { item in
                    Label("\(item.issue.displayText): \(item.count)", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                }
            }
        }
    }
}
