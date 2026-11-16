import Foundation

/// Derives the short main-session task excerpt from the content of a
/// candidate `user.message` record, mirroring the copilot-s toolkit's
/// first-message fallback:
///
/// 1. Surrounding whitespace is stripped from the whole content.
/// 2. Empty content and exit commands (`exit`, `quit`, `q`, `/exit`,
///    `/quit`, case-insensitive, whole stripped content) are not eligible.
/// 3. The first line (up to the first LF) is taken, display-sanitized
///    (controls and bidi overrides removed, tabs as spaces), and limited to
///    50 Unicode scalar values; a line of 50 or more becomes its first 47
///    scalars followed by `...` (Python-equivalent `line[:50]` /
///    `name[:47] + "..."` slicing, which may split a grapheme cluster).
///
/// Only the result (≤ 50 scalars, ≤ 512 UTF-8 bytes) leaves this function;
/// the full content is never copied beyond the transient JSON object and
/// this function's locals.
enum MainTaskExcerpt {
    static let maxScalars = 50
    static let truncatedPrefixScalars = 47
    static let ellipsis = "..."
    static let maxBytes = 512
    static let exitCommands: Set<String> = ["exit", "quit", "q", "/exit", "/quit"]

    static func derive(from content: String) -> BoundedText? {
        let stripped = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }
        // Exit commands are at most five scalars, so only short content needs
        // lowercasing (avoids copying large prompts).
        if stripped.utf8.count <= 16, exitCommands.contains(stripped.lowercased()) { return nil }

        var kept = String.UnicodeScalarView()
        var count = 0
        for scalar in stripped.unicodeScalars {
            if scalar == "\n" { break }
            switch scalar.value {
            case 0x09:
                kept.append(" ")
            case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069:
                continue
            default:
                kept.append(scalar)
            }
            count += 1
            if count >= maxScalars { break }
        }
        let body: String
        let excerpt: String
        if count >= maxScalars {
            body = String(String.UnicodeScalarView(kept.prefix(truncatedPrefixScalars)))
            excerpt = body + ellipsis
        } else {
            body = String(kept).trimmingCharacters(in: .whitespaces)
            excerpt = body
        }
        // Visibility is judged without the ellipsis so an invisible prefix
        // cannot become a "..." title.
        guard TextSanitizer.hasVisibleContent(body) else { return nil }
        return BoundedText(excerpt, maxBytes: maxBytes)
    }
}
