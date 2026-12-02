import Foundation

// Manual export of the bounded, memory-only pet activity history
// (`PetActivityLog`, at most 500 entries) as JSON or CSV. Only on an
// explicit user action, to a destination the user chose; nothing is written
// automatically, nothing is sent.
//
// Content: per entry only its log sequence, wall-clock time, surface,
// origin, stage, the fixed title and detail sentences, links to other
// entries' sequences and an unlinked count. These come from closed enums
// (categories, agent-type categories, rows, reasons, rounded durations,
// counts); they never contain prompts, messages, questions or answers,
// code, commands, arguments, results, names, paths, credentials or any
// session/agent/request/tool identifier. The collector's in-run live tokens
// are not exported either (they only link entries; `links` uses the log's
// own sequences). No host, user, app path or version is added.

/// JSON and CSV encodings of the current activity history.
public enum PetActivityLogExport {
    public static let format = "agentic-watcher-pet-activity-history"
    public static let version = 1

    /// The exported columns, in order (CSV header and JSON keys).
    public static let columns = [
        "sequence", "at", "surface", "origin", "stage", "title", "detail", "links", "unlinked_sources"
    ]

    /// Pretty-printed JSON with sorted keys: a small envelope and one object
    /// per entry, oldest first.
    public static func json(_ entries: [PetActivityLogEntry], exportedAt: Date) throws -> Data {
        let rows: [[String: Any]] = entries.map { entry in
            [
                "sequence": NSNumber(value: entry.sequence),
                "at": timestamp(entry.at),
                "surface": entry.surface.rawValue,
                "origin": entry.origin.rawValue,
                "stage": entry.stage.rawValue,
                "title": entry.event.title,
                "detail": entry.event.detail,
                "links": entry.links.map { NSNumber(value: $0) },
                "unlinked_sources": entry.unlinkedSources,
            ]
        }
        let envelope: [String: Any] = [
            "format": format,
            "version": version,
            "exported_at": timestamp(exportedAt),
            "capacity": PetActivityLog.capacity,
            "entry_count": entries.count,
            "entries": rows,
        ]
        return try JSONSerialization.data(withJSONObject: envelope, options: [.prettyPrinted, .sortedKeys])
    }

    /// RFC 4180 CSV (CRLF line ends, every text field quoted), oldest first.
    /// Text cells that a spreadsheet could read as a formula are prefixed
    /// with an apostrophe.
    public static func csv(_ entries: [PetActivityLogEntry]) -> String {
        var lines = [columns.joined(separator: ",")]
        for entry in entries {
            let cells: [String] = [
                String(entry.sequence),
                quoted(timestamp(entry.at)),
                quoted(entry.surface.rawValue),
                quoted(entry.origin.rawValue),
                quoted(entry.stage.rawValue),
                quoted(entry.event.title),
                quoted(entry.event.detail),
                quoted(entry.links.map(String.init).joined(separator: " ")),
                String(entry.unlinkedSources),
            ]
            lines.append(cells.joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// UTC ISO 8601 with milliseconds.
    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func quoted(_ text: String) -> String {
        var value = text
        if let first = value.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) {
            value = "'" + value
        }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
