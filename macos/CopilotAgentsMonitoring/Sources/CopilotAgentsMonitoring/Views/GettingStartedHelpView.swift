import CAMCore
import SwiftUI

/// The native Settings scene's content: a localized, scrollable Getting
/// Started & Help guide. It is a guide, not a second copy of the app: live
/// data and every setting stay in the menu-bar panel (one `AppModel`, one
/// collector). The only live parts are the shared observer setup checklist
/// (`ObserverSupportSetupView`, the same one as on the Pets page, reading the
/// shared `CopilotObserverDeploymentController`), whose live-feed step points
/// to the Pets page instead of showing a stale or invented status.
/// Follows the interface language live (`InterfaceLanguage.shared`).
struct GettingStartedHelpView: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared

    static let repositoryURL = URL(string: "https://github.com/a-wf/agentic-watcher")

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                observerCard
                section(L("Using the panel"), [
                    L("Click the Agentic Watcher icon in the menu bar to open the panel. It has three pages: Agents (the default), Tokens (chart button in the header) and Pets (pet button in the header). The pin button keeps the panel open when you click elsewhere."),
                    L("Agentic Watcher is a menu-bar app: no Dock icon or main window is expected."),
                    L("Scan now requests one collection pass. The scan status tells you when that pass finishes, not whether all logs were read. Check Sources & coverage on the Agents page for limits and skipped data.")
                ])
                section(L("What is watched"), [
                    L("Local Copilot logs on this Mac: ~/.copilot/session-state/ and ~/.copilot/otel/. Copilot Desktop's local sessions appear when they write the same logs; cloud, remote or other-provider sessions are not guaranteed to appear."),
                    L("To see something, start a local Copilot session, then press Scan now. Older logs are read back only within the backfill window; sources that could not be read completely are listed under Sources & coverage on the Agents page.")
                ])
                section(L("Reading sessions"), [
                    L("Click the connected squares beside Sessions to see all recent networks together. Click a session to show only its network, then All sessions to return to the overview. Slide two fingers or drag the background to pan, pinch to zoom, and twist two fingers in 3D to orbit the selected network. Hover over a node to identify it, click for details, or drag to move it. Fit all networks resets the view and node positions."),
                    L("Light travels from a session to each open or follow-up-active sub-agent in the color of its line. A newly recorded completion or failure sends one pulse back. The animation shows status, not individual messages. Selecting a session never sends a pulse."),
                    L("Only the map hides sub-agents that finished more than 1 hour ago, including failures. Open agents, active follow-ups and agents without a reliable end time stay visible. The list keeps the full history."),
                    L("Each observed log has one \"Top-level session\" row (the first row of an expanded session). It can be an auxiliary helper session started by Copilot itself, so two of them are not necessarily two of your tasks or two charges, and sessions are never grouped by title or time."),
                    L("Sub-agent rows appear only where their lifecycle was observed in the logs. Activity and log state are not proof that a process is still running, and idle or completed does not mean the work succeeded."),
                    L("A sub-agent's selection origin is reported by its start event, not proof of historical configuration or Fusion participation. Auto alone does not identify a concrete model; configuration match is unavailable."),
                    L("While the native observer is connected to a session, its card also shows \"Observer now\": the current activity it reports, separate from the recorded status. A connected observer does not prove that Copilot is running, working or succeeded.")
                ])
                section(L("Tokens and cost"), [
                    L("Today, month and history show the billed amounts Copilot logged, and fallback estimates (bundled or refreshed list prices) where no billed amount was logged; each is labelled."),
                    L("Watcher uses session.usage_record billing (nano-AIU; 1 billion = $0.01) and estimates unbilled calls at API list prices. The CLI toolkit report instead estimates from OpenTelemetry chat spans, recorded per-token prices and checkpoints; coverage can differ."),
                    L("Usage that is not logged locally (for example some image, tool or background usage) can be missing. This is not an invoice and not your current account quota."),
                    L("The native observer uses no model and no tokens: it only receives Copilot events and writes small metadata files. The pets' optional local expression accents are decorative."),
                    L("The Tokens tab can also show a separate live observer preview: only the model calls an observer saw for a session since it connected (partial; never part of totals or billing, and no cost).")
                ])
                section(L("Settings"), [
                    L("Use the gear at the bottom of Agents or Tokens to open Agents settings: language, menu bar display, read limits and history. For pet preferences, use the pet button in the panel header. This window is a guide, not the panel's settings."),
                    L("Reset stored history clears only Agentic Watcher's own aggregates and read positions, never Copilot's logs, so logs still on disk can be read back again.")
                ])
                section(L("Pets"), [
                    L("A pet can appear in the panel header and, optionally, on the desktop (off by default). Load a Pet adds a local ZIP you choose, or a Petdex pet only after you press Look Up and then Download & Add; one setting shows or hides all origin badges."),
                    L("Local expression accents are off by default. Apple Intelligence works on eligible Macs with macOS 26 or later; the integrated Qwen model needs your confirmed download of a pinned model and an app build that includes its runtime; the local Ollama server remains only for existing users. Focus is a decorative preference for eligible work, not a promise of a schedule, a model result or a provider's availability.")
                ])
                section(L("Privacy"), [
                    L("Display excerpts are kept in memory only and bounded. History stores identifiers, names, aggregates and read positions, not prompts; it is neither encrypted nor anonymous: ~/Library/Application Support/CopilotAgentsMonitoring/history.sqlite."),
                    L("No telemetry is uploaded. The app uses the network only when you ask it to: refreshing prices, checking for updates, looking up or downloading a pet, or downloading a model. Pages you open in your browser follow your browser's privacy. The legacy Ollama engine talks only to the local loopback address.")
                ])
                section(L("Updates"), [
                    L("In the panel's Settings, Version & Updates → Check for Updates looks up the release list only when you press it and links to the release on GitHub; nothing is downloaded or installed automatically. To update, quit Agentic Watcher, extract the new ZIP and replace the app in Applications; preferences and stored data stay."),
                    L("This beta is not notarized. Install only releases you trust, from the project's own release page.")
                ])
                troubleshootingCard
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 520, idealWidth: 580, minHeight: 480, idealHeight: 680)
        .background(Theme.background)
        .foregroundStyle(Theme.textPrimary)
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Getting Started & Help"))
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            Text(L("Agentic Watcher is an independent, local-first menu-bar app that shows your local Copilot sessions, sub-agents and token usage. It is not made by GitHub."))
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var observerCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: L("Observer setup"))
                paragraph(L("The optional native observer lets the pet follow local Copilot sessions more precisely (idle, open questions). It is an extension that starts with a session, registers no tools, hooks or permission answers, and writes only private, bounded, hashed metadata. Like any extension it receives Copilot's event data in memory. Some organizations disable extensions; nothing here bypasses that."))
                paragraph(L("Each step below is separate: installed files are not enabled settings, enabled settings are not a loaded extension, and only a live feed shows a connection. The same checklist is on the Pets page."))
                ObserverSupportSetupView(liveStatus: nil, showsPlacement: true)
                paragraph(L("The packaged app attempts to place the observer files automatically. See the Pets page for placement status, warnings and kept copies. Installed files and the automatic update setting do not prove that a feed is connected or that writes have stopped."))
                paragraph(L("Enable Observer Support… is global for that Copilot folder: it turns on experimental features and extensions, so other installed extensions become eligible too (still subject to Copilot's own approval and your organization's policies). Individually disabled extensions stay disabled; if the observer is one of them, turn it on again in Copilot's extension list."))
                paragraph(L("The Copilot CLI is optional. If you use it, the observer guide describes the CLI way of enabling extensions."))
                if let url = PetObserverSection.guideURL {
                    Link(L("Open the setup guide (GitHub)"), destination: url)
                        .font(.system(size: 11))
                        .accessibilityHint(L("Opens the observer's README in your browser."))
                }
            }
        }
    }

    private var troubleshootingCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                SectionTitle(text: L("Troubleshooting"))
                bullet(L("No menu bar icon, or nothing happens on click: make sure Agentic Watcher is running (open it again from Applications); a crowded menu bar can hide icons."))
                bullet(L("No sessions or missing data: Copilot must write its logs under the same ~/.copilot folder on this Mac. Start a local session, press Scan now, and check Sources & coverage on the Agents page."))
                bullet(L("Observer installed but not connected: check that experimental features and extensions are on (Observer setup above), that Copilot was reopened, that any extension prompt was approved, and that a new local session was started."))
                bullet(L("Prefer the terminal? The Copilot CLI route in the setup guide is an optional alternative, not a requirement."))
                if let url = Self.repositoryURL {
                    Link(L("Agentic Watcher on GitHub"), destination: url)
                        .font(.system(size: 11))
                        .accessibilityHint(L("Opens the project page in your browser."))
                }
            }
        }
    }

    private func section(_ title: String, _ paragraphs: [String]) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                SectionTitle(text: title)
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, text in
                    paragraph(text)
                }
            }
        }
    }

    private func paragraph(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "•")
                .foregroundStyle(Theme.textTertiary)
                .accessibilityHidden(true)
            paragraph(text)
        }
    }
}
