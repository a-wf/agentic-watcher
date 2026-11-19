import CAMCore
import Foundation

/// Pure, SwiftUI-free text for the optional RTK diagnostics card (compiled
/// by the app-source harness like `TokenFormat`). Dates are passed in
/// pre-formatted so output is deterministic.
///
/// Wording rules: global RTK scope (all projects/sessions, RTK's retained
/// history, not the Tokens period, not Copilot); "Commands tracked" (not
/// "reduced"); token figures are RTK estimates (≈ bytes/4), never billed
/// tokens or cost savings; the read time is not a report period; absent data
/// is "not reported", never zero; RTK is never described as read-only or
/// offline.
enum RTKDiagnosticsPresentation {
    struct Metric: Equatable {
        let label: String
        let value: String
    }

    static let title = "RTK diagnostics · global"
    /// Distinct from the Watcher's "Scan now" and the price card's "Refresh".
    static let refreshTitle = "Refresh RTK"
    static let approveTitle = "Run RTK once"

    static let scopeText = "Global RTK command history retained by RTK across all projects and sessions, not the selected Tokens period and not Copilot usage. Never added to, subtracted from or split across Copilot sessions, tokens or costs. RTK's default history only: copilot-s --rtk launches keep theirs in private per-launch databases, which are not included here."

    static let estimateNote = "Token figures are RTK's own estimates from output size (about bytes ÷ 4), not tokenizer counts, billed tokens or cost savings."

    static let perSessionNote = "Per-session RTK figures: not available in this global card (see the separate optional copilot-s per-launch card)."

    /// "Find RTK" help: the fixed candidates, home shown as `~`.
    static func locationsHelp(_ candidates: [String], homeDirectory: String?) -> String {
        candidates.map { path in
            guard let home = homeDirectory, home.count > 1, path.hasPrefix(home + "/") else { return path }
            return "~" + String(path.dropFirst(home.count))
        }.joined(separator: ", ")
    }

    static func metrics(_ summary: RTKGainSummary) -> [Metric] {
        var metrics = [
            Metric(label: "Commands tracked", value: TokenFormat.grouped(summary.commandsTracked)),
            Metric(label: "Est. input tokens (≈ bytes/4)", value: TokenFormat.grouped(summary.estimatedInputTokens)),
            Metric(label: "Est. output tokens (≈ bytes/4)", value: TokenFormat.grouped(summary.estimatedOutputTokens)),
            Metric(label: "Est. tokens saved (≈ bytes/4)", value: TokenFormat.grouped(summary.estimatedSavedTokens)),
            Metric(label: "Average savings (RTK-reported)", value: percent(summary.averageSavingsPercent))
        ]
        if let oversized = summary.oversizedExcluded {
            metrics.append(Metric(label: "Oversized outputs excluded", value: TokenFormat.grouped(oversized)))
        }
        return metrics
    }

    /// One decimal; `nil` (RTK reported null) is "not reported", not 0 %.
    static func percent(_ value: Double?) -> String {
        guard let value else { return "not reported" }
        return String(format: "%.1f%%", value)
    }

    /// When the values were read and from which file; explicitly not the
    /// period they cover.
    static func readLine(_ snapshot: RTKGainSnapshot, readAt: String) -> String {
        "Read successfully \(readAt) from \(snapshot.executable.resolvedPath). This is the time of the read, not a report period: the summary covers whatever history RTK currently retains (no activity dates are shown)."
    }

    /// Progress, "not read yet" or the failure (with the stale snapshot
    /// note when earlier values remain shown). `nil`: nothing to add.
    static func statusLine(
        hasSnapshot: Bool, error: RTKDiagnosticsError?, failedAt: String?, isRefreshing: Bool
    ) -> String? {
        if isRefreshing { return "Running RTK…" }
        if let error {
            let when = failedAt.map { " (\($0))" } ?? ""
            return hasSnapshot
                ? "Last refresh failed\(when): \(error.message) The values below are from the earlier read (stale)."
                : "Refresh failed\(when): \(error.message) No RTK data is shown."
        }
        return hasSnapshot ? nil : "Not read yet. RTK runs only when you press \(refreshTitle) (or \(approveTitle) after review)."
    }

    static func executableLine(_ lookup: RTKExecutableLookup?) -> String {
        guard let lookup else { return "Executable not checked yet." }
        switch lookup {
        case .found(let identity, let userSelected):
            let origin = userSelected ? "chosen by you" : "default location"
            let target = identity.isLinked ? " → \(identity.resolvedPath)" : ""
            return "Executable (\(origin)): \(identity.requestedPath)\(target)"
        case .rejected(let path, let reason, _):
            return "Refused \(path): \(reason.displayText). Nothing will run; choose another executable."
        case .notFound(let candidates):
            return "RTK not found at \(candidates.joined(separator: ", ")). Choose the executable to use; Agentic Watcher works without RTK."
        }
    }

    /// The exact command, shell-quoted for display only (it is never run
    /// through a shell).
    static func commandLine(_ identity: RTKExecutableIdentity) -> String {
        ([quoted(identity.resolvedPath)] + RTKDiagnosticsService.arguments).joined(separator: " ")
    }

    /// Shown before the first run of an identity (and in the card details).
    static func consentLines(_ identity: RTKExecutableIdentity) -> [String] {
        var lines = ["Runs exactly: \(commandLine(identity))"]
        if identity.isLinked {
            lines.append("\(identity.requestedPath) is a link; the resolved file above is what runs.")
        }
        let timeout = Int(BoundedProcessLimits().timeout)
        lines.append("Working directory /, environment HOME, PATH=\(RTKDiagnosticsService.searchPath) and LC_ALL=C only (no RTK_* variables are passed); stopped after \(timeout) s or on oversized output. Programs RTK itself starts are not contained.")
        lines.append("Not read-only: RTK may create, modify or migrate its own history database (by default ~/Library/Application Support/rtk/history.db; RTK's config file may select another location). Agentic Watcher cannot make an external program read-only or offline; it runs with your user permissions.")
        lines.append("Approval covers this exact file for this app session. If it changes or disappears, nothing runs until you approve again.")
        return lines
    }

    /// Display-only quoting of paths containing shell-significant characters.
    static func quoted(_ path: String) -> String {
        let plain = path.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "/._-+@".unicodeScalars.contains($0)
        }
        if plain { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
