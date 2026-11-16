import Darwin
import Foundation

/// Bounded title read from `workspace.yaml`, with its provenance.
struct WorkspaceTitle: Sendable, Equatable {
    let title: BoundedText
    /// `.workspaceName` or `.workspaceSummary`.
    let source: SessionTitleSource

    var text: String { title.text }
    var truncated: Bool { title.truncated }
    var originalBytes: Int { title.originalBytes }
}

/// A separate, bounded metadata read. Never feeds event ingestion or storage.
///
/// Field choice mirrors the copilot-s toolkit's documented resolution after
/// its saved-name cache: root `name`, then root `summary`, each skipped when
/// empty or exactly lowercase `exit` or `q`. The toolkit's further fallback
/// (working-directory basename) is deliberately not implemented; no other
/// key's value is extracted.
enum SessionTitleReader {
    static let maxFileBytes = 16 * 1_024
    static let maxFilesPerPass = 64
    static let maxTitleBytes = 512

    /// Values the toolkit treats as "no name" for workspace fields (exact,
    /// case-sensitive, after the parser trims surrounding whitespace).
    static let toolkitSkippedValues: Set<String> = ["exit", "q"]

    static func read(sessionKey: String, root: FileDescriptor) -> WorkspaceTitle? {
        guard case .success(let directory) = SecureFS.openDirectory(in: root, name: sessionKey),
              case .success(let opened) = SecureFS.openRegularFile(in: directory, name: "workspace.yaml")
        else { return nil }
        let (file, before) = opened
        guard before.size > 0, before.size <= Int64(maxFileBytes) else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(before.size))
        let count = buffer.withUnsafeMutableBytes {
            pread(file.raw, $0.baseAddress, $0.count, 0)
        }
        // Short reads, concurrent rewrites and oversize files yield no title.
        var info = stat()
        guard count == buffer.count, fstat(file.raw, &info) == 0 else { return nil }
        let after = FileStat(info)
        guard after == before, after.isRegular, after.linkCount == 1,
              let text = String(bytes: buffer, encoding: .utf8)
        else { return nil }
        // First candidate in precedence order that stays visible after the
        // byte bound wins; an invisible bounded prefix falls through.
        for candidate in titleCandidates(text) {
            if let bounded = BoundedText(candidate.text, maxBytes: maxTitleBytes),
               TextSanitizer.hasVisibleContent(bounded.text) {
                return WorkspaceTitle(title: bounded, source: candidate.source)
            }
        }
        return nil
    }

    /// The root `name` value only (sanitized, unbounded), regardless of the
    /// toolkit skip values. `nil` when absent, blank/null or the document is
    /// declined.
    static func parseName(_ text: String) -> String? {
        parseFields(text)?.name
    }

    /// The title the reader would choose before the byte bound: root `name`,
    /// else root `summary`; empty values and toolkit skip values (`exit`,
    /// `q`) fall through.
    static func parseTitle(_ text: String) -> (text: String, source: SessionTitleSource)? {
        titleCandidates(text).first
    }

    private static func titleCandidates(_ text: String) -> [(text: String, source: SessionTitleSource)] {
        guard let fields = parseFields(text) else { return [] }
        var candidates: [(text: String, source: SessionTitleSource)] = []
        if let name = fields.name, !toolkitSkippedValues.contains(name) {
            candidates.append((name, .workspaceName))
        }
        if let summary = fields.summary, !toolkitSkippedValues.contains(summary) {
            candidates.append((summary, .workspaceSummary))
        }
        return candidates
    }

    /// Sanitized, visible root values. Both are transient.
    struct Fields: Equatable {
        var name: String?
        var summary: String?
    }

    private enum ScalarValue {
        case value(String)
        /// Empty, a comment only, `~` or `null`.
        case empty
        case unsupported
    }

    /// Deliberately not a general YAML parser. Only single-line scalar values
    /// of the root `name` and `summary` keys are recognized; other keys are
    /// checked for shape only and their values are never extracted.
    ///
    /// The whole document is declined (`nil`) for ambiguous structure and for
    /// any unsupported, duplicate or multiline `name`, as before. A blank or
    /// null `name` is simply absent, so `summary` may apply. An unsupported,
    /// duplicate or multiline `summary` only declines the summary.
    static func parseFields(_ text: String) -> Fields? {
        guard text.utf8.count <= maxFileBytes,
              !text.unicodeScalars.contains(where: {
                  ($0.value < 0x20 && $0.value != 0x09 && $0.value != 0x0A && $0.value != 0x0D)
                      || (0x7F...0x9F).contains($0.value)
              })
        else { return nil }
        // CRLF is one Swift Character, so normalize before Character-based
        // splitting. Lone CR is unsupported rather than treated as title text.
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard !normalized.unicodeScalars.contains(where: { $0.value == 0x0D }) else { return nil }
        var name: String?
        var foundName = false
        var nameMayContinue = false
        var summary: String?
        var foundSummary = false
        var summaryMayContinue = false
        var summaryDeclined = false
        var sawContent = false
        var ended = false
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indented = line.first == " " || line.first == "\t"
            if !indented, trimmed == "---" {
                guard !sawContent, !ended else { return nil }
                sawContent = true
                continue
            }
            if !indented, trimmed == "..." {
                guard !ended else { return nil }
                ended = true
                continue
            }
            guard !ended else { return nil }
            if indented {
                if nameMayContinue { return nil }
                // Continuation or nested content under `summary`: multiline
                // or structured, so the summary is declined (not guessed).
                if summaryMayContinue { summaryDeclined = true }
                continue
            }
            sawContent = true
            // A root mapping only; flow roots, directives, merges, explicit
            // keys and other document forms are outside this reader's scope.
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let key = line[..<colon]
            guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" })
            else { return nil }
            let valueStart = line.index(after: colon)
            guard valueStart == line.endIndex || line[valueStart] == " " || line[valueStart] == "\t"
            else { return nil }
            nameMayContinue = key == "name"
            summaryMayContinue = false
            if key == "name" {
                guard !foundName else { return nil }
                foundName = true
                switch scalar(String(line[valueStart...]).trimmingCharacters(in: .whitespaces)) {
                case .value(let value): name = value
                case .empty: name = nil
                case .unsupported: return nil
                }
            } else if key == "summary" {
                if foundSummary { summaryDeclined = true }
                foundSummary = true
                switch scalar(String(line[valueStart...]).trimmingCharacters(in: .whitespaces)) {
                case .value(let value):
                    summary = value
                    summaryMayContinue = true
                case .empty:
                    summaryMayContinue = true
                case .unsupported:
                    // Block scalars and collections: their indented lines are
                    // skipped above without being interpreted.
                    summaryDeclined = true
                }
            }
        }
        var fields = Fields()
        if let name {
            guard !name.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) }) else { return nil }
            let sanitized = TextSanitizer.singleLine(name)
            if TextSanitizer.hasVisibleContent(sanitized) { fields.name = sanitized }
        }
        if !summaryDeclined, let summary,
           !summary.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) }) {
            let sanitized = TextSanitizer.singleLine(summary)
            if TextSanitizer.hasVisibleContent(sanitized) { fields.summary = sanitized }
        }
        return fields
    }

    private static func scalar(_ value: String) -> ScalarValue {
        guard let first = value.first else { return .empty }
        if first == "'" || first == "\"" {
            return quotedScalar(value, quote: first).map(ScalarValue.value) ?? .unsupported
        }
        // The value is preceded by whitespace, so `#` starts a comment.
        if first == "#" { return .empty }
        // YAML indicators, collections, aliases, tags and block scalars are
        // unsupported. A colon followed by whitespace would start a mapping.
        guard !"-?:,[]{}&*!|>'\"%@`".contains(first) else { return .unsupported }
        var plain = value
        if let comment = plain.range(of: #"[ \t]+#"#, options: .regularExpression) {
            plain = String(plain[..<comment.lowerBound])
        }
        guard !plain.hasSuffix(":"),
              plain.range(of: #":[ \t]"#, options: .regularExpression) == nil
        else { return .unsupported }
        plain = plain.trimmingCharacters(in: .whitespaces)
        guard !plain.isEmpty, plain != "~", plain.lowercased() != "null" else { return .empty }
        return .value(plain)
    }

    private static func quotedScalar(_ value: String, quote: Character) -> String? {
        let characters = Array(value)
        var index = 1
        var result = ""
        while index < characters.count {
            let character = characters[index]
            index += 1
            if character == quote {
                if quote == "'", index < characters.count, characters[index] == "'" {
                    result.append("'")
                    index += 1
                    continue
                }
                let suffix = String(characters[index...])
                let tail = suffix.trimmingCharacters(in: .whitespaces)
                guard tail.isEmpty || (suffix.first?.isWhitespace == true && tail.hasPrefix("#")) else { return nil }
                return result
            }
            if quote == "\"", character == "\\" {
                guard index < characters.count else { return nil }
                let escape = characters[index]
                index += 1
                switch escape {
                case "0": result.append("\0")
                case "a": result.append("\u{07}")
                case "b": result.append("\u{08}")
                case "t", "\t": result.append("\t")
                case "n": result.append("\n")
                case "v": result.append("\u{0B}")
                case "f": result.append("\u{0C}")
                case "r": result.append("\r")
                case "e": result.append("\u{1B}")
                case " ", "\"", "/", "\\": result.append(escape)
                case "N": result.append("\u{85}")
                case "_": result.append("\u{A0}")
                case "L": result.append("\u{2028}")
                case "P": result.append("\u{2029}")
                case "x", "u", "U":
                    let digits = escape == "x" ? 2 : (escape == "u" ? 4 : 8)
                    guard index + digits <= characters.count else { return nil }
                    let hex = String(characters[index..<(index + digits)])
                    guard hex.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                          let number = UInt32(hex, radix: 16), let scalar = UnicodeScalar(number)
                    else { return nil }
                    result.unicodeScalars.append(scalar)
                    index += digits
                default: return nil
                }
            } else {
                result.append(character)
            }
        }
        return nil
    }
}
