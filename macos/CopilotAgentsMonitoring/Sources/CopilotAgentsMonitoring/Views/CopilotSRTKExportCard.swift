import CAMCore
import SwiftUI

/// Optional "copilot-s — RTK per launch" card (Tokens › Home, only while
/// enabled in Settings). Renders `AppModel`'s in-memory snapshot of the
/// toolkit's automatic per-launch publications, kept current by the
/// isolated monitor (no read button, no manual export). Nothing is
/// executed. Values are per-launch RTK estimates, kept apart from the global
/// RTK card and from every Copilot figure on the tab, and never summed.
struct CopilotSRTKExportCard: View {
    @ObservedObject var model: AppModel
    @State private var isExpanded = false

    private typealias ExportText = CopilotSRTKExportPresentation

    var body: some View {
        Card {
            DisclosureGroup(isExpanded: $isExpanded) {
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: ExportText.scopeText)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let status = statusLine {
                            Label(status, systemImage: model.copilotSRTKExportError == nil ? "info.circle" : "exclamationmark.triangle")
                                .font(.system(size: 10.5, design: .rounded))
                                .foregroundStyle(model.copilotSRTKExportError == nil ? Theme.textSecondary : Theme.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let snapshot = model.copilotSRTKExport, !snapshot.publications.isEmpty {
                            publicationsSection(snapshot, now: context.date)
                        }
                        if let snapshot = model.copilotSRTKExport {
                            Text(verbatim: ExportText.footerLine(
                                checkedAt: snapshot.checkedAt.formatted(date: .omitted, time: .standard),
                                lastReadAt: snapshot.lastFileReadAt?.formatted(date: .omitted, time: .standard)
                            ))
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(verbatim: ExportText.updateText)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: ExportText.howItWorks)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Theme.textTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let url = URL(string: ExportText.toolkitURL) {
                                    Link("copilot-s toolkit (copilot-workbench)", destination: url)
                                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            Text("How it works")
                                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .padding(.top, 4)
                }
            } label: {
                SectionTitle(text: ExportText.title)
            }
        }
    }

    private var statusLine: String? {
        ExportText.statusLine(
            snapshot: model.copilotSRTKExport,
            error: model.copilotSRTKExportError,
            failedAt: model.copilotSRTKExportFailedAt?.formatted(date: .omitted, time: .shortened)
        )
    }

    // MARK: Publications

    private func publicationsSection(_ snapshot: CopilotSRTKExportSnapshot, now: Date) -> some View {
        let stale = model.copilotSRTKExportError != nil
        let listed = Array(snapshot.publications.prefix(ExportText.maxListedRuns))
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: ExportText.countLine(snapshot, now: now))
                .font(.system(size: 10.5, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
            ForEach(listed) { publication in
                runRow(publication, now: now)
            }
            if let omitted = ExportText.omittedLine(totalRuns: snapshot.publications.count) {
                Text(verbatim: omitted)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
            }
            Text(verbatim: ExportText.attributionNote)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: ExportText.estimateNote)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .opacity(stale ? 0.6 : 1)
    }

    private func runRow(_ publication: CopilotSRTKPublication, now: Date) -> some View {
        let run = publication.run
        let freshness = CopilotSRTKSessionBadges.freshness(publication, now: now)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: ExportText.runTitle(run))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .help(run.runID)
                Spacer(minLength: 4)
                Text(verbatim: ExportText.stateText(
                    publication, freshness: freshness,
                    publishedAt: publication.publishedAt.formatted(date: .abbreviated, time: .shortened)
                ))
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
            }
            Text(verbatim: ExportText.sessionText(run, sessionLabel: sessionLabel(run)))
                .font(.system(size: 10.5, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: ExportText.measurementText(
                run, measuredAt: run.rtk.measuredAt?.formatted(date: .abbreviated, time: .shortened)
            ))
            .font(.system(size: 10.5, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            if let stats = run.rtk.stats {
                ForEach(ExportText.metrics(stats), id: \.label) { metric in
                    HStack {
                        Text(verbatim: metric.label)
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text(verbatim: metric.value)
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Theme.textPrimary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surfaceRaised))
        .opacity(freshness == .current ? 1 : 0.7)
    }

    /// The observed session's displayed title when the linked session is
    /// listed (exact key match only); otherwise the ID from the export.
    private func sessionLabel(_ run: CopilotSRTKRun) -> String? {
        guard let id = run.session.confirmedSessionID,
              let session = model.snapshot?.sessions.first(where: { $0.key == id }) else { return nil }
        return session.resolvedTitle?.text ?? Format.shortKey(id)
    }
}
