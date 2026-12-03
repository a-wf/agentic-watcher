import Foundation

// App-local interface language (presentation only).
//
// The app's own fixed UI copy is written in English in the source and looked
// up, at display time, in a compiled-in table keyed by that English text
// (`SimplifiedChineseStrings`). Nothing here touches the process-wide
// `AppleLanguages` default, `Bundle.main` localizations or any SwiftPM
// resource bundle: the table is ordinary Swift data, so it works the same in
// `swift run`, the app-source test harnesses (which compile app sources
// against CAMCore's objects) and the packaged app, on the macOS 13 baseline,
// with no packaging change.
//
// Rules:
// - English is the default and the fallback: an English string without a
//   translation is shown unchanged, and English output is exactly the
//   original source text.
// - Only app-owned fixed copy is translated. Telemetry, model/provider
//   names, paths, session titles, prompts, IDs and the CSV/JSON exports are
//   data and are never passed through the table (exports keep building their
//   English text from CAMCore directly).
// - Domain values keep their English `label`/`text`/`title` properties
//   (rules, logs and exports depend on them); views translate them with `LD`.

/// The interface language picked in Settings → General.
public enum UILanguage: String, CaseIterable, Sendable, Equatable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"
}

/// Process-local, thread-safe current interface language.
public enum Localization {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var language: UILanguage = .english
        /// `LD` results for the current language (bounded).
        var cache: [String: String] = [:]
        /// Structured presentations registered by the app (bounded, oldest
        /// dropped first); see `registerPresentation(of:_:)`.
        var presentations: [String: @Sendable () -> String] = [:]
        var presentationOrder: [String] = []
    }

    /// Most structured presentations kept at once. Eviction is
    /// least-recently-registered: registering a text again (even with an
    /// equal key) makes it the newest. A pet import batch registers at most
    /// two lines per file (its status, then possibly its failure), so with
    /// up to 32 files the current report's ≤ 64 entries are always among
    /// the newest and can never be evicted while it is shown.
    public static let presentationCapacity = 256

    /// Registers how to show `text`, an English line the app assembled
    /// from data it still holds in structure (for example a file name next
    /// to a fixed reason). In another interface language `LD(text)` calls
    /// `render` (with nothing parsed from the text, so names are never
    /// split or translated); in English `LD` keeps returning `text`. The
    /// stored data and any export keep the English `text`. A later
    /// registration of the same text replaces the earlier one.
    public static func registerPresentation(of text: String, _ render: @escaping @Sendable () -> String) {
        state.lock.lock()
        defer { state.lock.unlock() }
        if state.presentations.updateValue(render, forKey: text) != nil,
           let index = state.presentationOrder.firstIndex(of: text) {
            // Already present: move it to the newest position (the latest
            // render replaces the earlier one).
            state.presentationOrder.remove(at: index)
        }
        state.presentationOrder.append(text)
        while state.presentationOrder.count > presentationCapacity {
            let dropped = state.presentationOrder.removeFirst()
            state.presentations[dropped] = nil
        }
        state.cache[text] = nil
    }

    private static func presentation(of text: String) -> (@Sendable () -> String)? {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.presentations[text]
    }

    private static let state = State()

    /// The active interface language (English unless the app sets another).
    public static var language: UILanguage {
        get {
            state.lock.lock()
            defer { state.lock.unlock() }
            return state.language
        }
        set {
            state.lock.lock()
            defer { state.lock.unlock() }
            guard state.language != newValue else { return }
            state.language = newValue
            state.cache.removeAll()
        }
    }

    public static var isEnglish: Bool { language == .english }

    /// Locale for numbers, dates and month names. English keeps the user's
    /// system formats exactly as before; Simplified Chinese uses Chinese
    /// formats (digits and separators stay the usual 1,234.5).
    public static var formatLocale: Locale {
        switch language {
        case .english: return .autoupdatingCurrent
        case .simplifiedChinese: return Locale(identifier: "zh-Hans")
        }
    }

    /// `calendar` unchanged in English; otherwise a copy whose month and
    /// weekday names follow the interface language (time zone, first
    /// weekday and day boundaries are unchanged).
    public static func displayCalendar(_ calendar: Calendar) -> Calendar {
        guard !isEnglish else { return calendar }
        var copy = calendar
        copy.locale = formatLocale
        // Setting a locale also resets week rules to the locale's defaults;
        // keep the caller's (only the rendered names may change).
        copy.firstWeekday = calendar.firstWeekday
        copy.minimumDaysInFirstWeek = calendar.minimumDaysInFirstWeek
        copy.timeZone = calendar.timeZone
        return copy
    }

    /// Prefix for amounts that are always US dollars. The amount and its
    /// meaning never change; Chinese text names the currency explicitly.
    public static var dollarPrefix: String { isEnglish ? "$" : "US$" }

    // MARK: Lookup

    static func translate(_ english: String) -> String? {
        switch language {
        case .english: return nil
        case .simplifiedChinese: return SimplifiedChineseStrings.table[english]
        }
    }

    /// Exact lookup, then the reverse-matched templates (parts translated in
    /// turn, bounded depth). Unknown text is returned unchanged.
    static func translateDynamic(_ text: String, depth: Int = 0) -> String {
        guard !isEnglish, !text.isEmpty else { return text }
        // Rendered outside the lock (it may call `L`/`LD` itself); never cached.
        if let render = presentation(of: text) { return render() }
        if let exact = translate(text) { return exact }
        // Deep enough for chained sentence templates (a finished import
        // summary nests up to four), still bounded.
        guard depth < 6 else { return text }
        if depth == 0 {
            state.lock.lock()
            let cached = state.cache[text]
            state.lock.unlock()
            if let cached { return cached }
        }
        var result = text
        if text.contains("\n") {
            // Multi-line details: each line on its own.
            result = text.components(separatedBy: "\n")
                .map { translateDynamic($0, depth: depth + 1) }
                .joined(separator: "\n")
        } else {
            var matched = false
            for template in TemplateMatcher.shared.templates {
                guard let captures = template.match(text) else { continue }
                result = template.render(captures) { translateDynamic($0, depth: depth + 1) }
                matched = true
                break
            }
            // Joined display text ("a · b"; inside a matched template also
            // a comma list such as "work, review"): each part on its own.
            // Parts that are data stay unchanged.
            if !matched {
                let separators = depth == 0 ? [" · "] : [" · ", ", "]
                for separator in separators where text.contains(separator) {
                    result = text.components(separatedBy: separator)
                        .map { translateDynamic($0, depth: depth + 1) }
                        .joined(separator: separator == ", " ? L(", ") : separator)
                    break
                }
            }
        }
        if depth == 0 {
            state.lock.lock()
            if state.cache.count > 4_000 { state.cache.removeAll() }
            state.cache[text] = result
            state.lock.unlock()
        }
        return result
    }

    /// Substitutes `{0}`, `{1}`… (and the raw form `{=0}`…) in `template`.
    static func fill(_ template: String, _ args: [String]) -> String {
        guard !args.isEmpty else { return template }
        return substitute(template) { index, _ in index < args.count ? args[index] : nil }
    }

    /// One left-to-right pass over `template`: each placeholder `{n}`,
    /// `{=n}` or `{#n}` (single digit) is replaced by `value(n, marker)`
    /// exactly once, and inserted text is never scanned again, so values
    /// containing placeholder-like text (`{1}`, `{=1}`) stay verbatim. A
    /// placeholder without a value (nil) and any other text are copied as
    /// they are.
    static func substitute(_ template: String, _ value: (Int, Character?) -> String?) -> String {
        let chars = Array(template)
        var out = ""
        out.reserveCapacity(template.utf8.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "{" {
                var j = i + 1
                var marker: Character?
                if j < chars.count, chars[j] == "=" || chars[j] == "#" {
                    marker = chars[j]
                    j += 1
                }
                if j + 1 < chars.count, let digit = chars[j].wholeNumberValue, chars[j].isASCII, chars[j + 1] == "}",
                   let replacement = value(digit, marker) {
                    out.append(replacement)
                    i = j + 2
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }
}

/// Fixed UI copy: the English source text, or its translation in the
/// current interface language (the English text when there is none).
public func L(_ english: String) -> String {
    Localization.translate(english) ?? english
}

/// A fixed UI template with `{0}`, `{1}`… placeholders filled with `args`
/// (each rendered with `String(describing:)`: pass formatted numbers or
/// already localized fragments). In English the result is the template with
/// the values, i.e. exactly the original interpolated text.
public func L(_ template: String, _ args: Any...) -> String {
    let values = args.map { String(describing: $0) }
    return Localization.fill(Localization.translate(template) ?? template, values)
}

/// Display text built by CAMCore (labels, reasons, statuses, log titles and
/// details): exact lookup, then the known templates matched in reverse with
/// their parts translated in turn. Anything unknown (data) is returned
/// unchanged; English is always returned unchanged.
public func LD(_ text: String) -> String {
    Localization.translateDynamic(text)
}

/// The reverse-matching templates: the curated
/// `SimplifiedChineseStrings.reverseTemplates` only (texts CAMCore builds),
/// never the forward-only `L(template, args)` keys, so short app templates
/// cannot rewrite unrelated data. Literal text must match exactly;
/// placeholders match lazily. Templates with more literal text are tried
/// first, so the most specific one wins.
/// In the English key, `{n}` matches any text and `{#n}` only a number
/// (digits with `,`/`.`). In a translation, `{n}` is the matched part
/// translated in turn, `{=n}` and `{#n}` the matched part unchanged (data
/// such as names, and numbers).
final class TemplateMatcher: @unchecked Sendable {
    struct Template {
        let regex: NSRegularExpression
        /// Capture group per placeholder index.
        let groupForIndex: [Int: Int]
        let target: String

        func match(_ text: String) -> [Int: String]? {
            let range = NSRange(text.startIndex..., in: text)
            guard let result = regex.firstMatch(in: text, options: [.anchored], range: range),
                  result.range.location == 0, result.range.length == range.length else { return nil }
            var captures: [Int: String] = [:]
            for (index, group) in groupForIndex {
                let r = result.range(at: group)
                if r.location != NSNotFound, let swiftRange = Range(r, in: text) {
                    captures[index] = String(text[swiftRange])
                } else {
                    captures[index] = ""
                }
            }
            return captures
        }

        /// Single pass (see `Localization.substitute`): raw parts (`{=n}`,
        /// `{#n}`) are inserted verbatim, `{n}` parts translated in turn;
        /// inserted text is never interpreted again.
        func render(_ captures: [Int: String], translate: (String) -> String) -> String {
            Localization.substitute(target) { index, marker in
                guard let value = captures[index] else { return nil }
                return marker == nil ? translate(value) : value
            }
        }
    }

    static let shared = TemplateMatcher()

    let templates: [Template]

    private init() {
        var built: [(literal: Int, template: Template)] = []
        guard let placeholder = try? NSRegularExpression(pattern: "\\{(#?)([0-9])\\}") else {
            templates = []
            return
        }
        for (english, chinese) in SimplifiedChineseStrings.reverseTemplates
        where english.contains("{0}") || english.contains("{#0}") {
            let ns = english as NSString
            let matches = placeholder.matches(in: english, range: NSRange(location: 0, length: ns.length))
            var pattern = "^"
            var cursor = 0
            var groups: [Int: Int] = [:]
            var literal = 0
            for (offset, match) in matches.enumerated() {
                let text = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                literal += text.count
                pattern += NSRegularExpression.escapedPattern(for: text)
                let numeric = match.range(at: 1).length > 0
                let index = Int(ns.substring(with: match.range(at: 2))) ?? 0
                if groups[index] == nil { groups[index] = offset + 1 }
                pattern += numeric ? "([0-9][0-9,.]*)" : "(.*?)"
                cursor = match.range.location + match.range.length
            }
            let tail = ns.substring(from: cursor)
            literal += tail.count
            pattern += NSRegularExpression.escapedPattern(for: tail) + "$"
            // A repeated placeholder would need a backreference; such keys
            // are only used forwards (`L(template, args)`), never matched.
            guard groups.count == matches.count, literal > 0,
                  let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
            else { continue }
            built.append((literal, Template(regex: regex, groupForIndex: groups, target: chinese)))
        }
        templates = built.sorted { $0.literal > $1.literal }.map(\.template)
    }
}
