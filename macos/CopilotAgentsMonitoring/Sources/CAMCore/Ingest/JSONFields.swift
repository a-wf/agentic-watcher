import Foundation

/// Defensive accessors over transient `JSONSerialization` objects. Nothing
/// here retains source objects; callers copy out only bounded scalars.
enum JSONFields {
    /// Parses one record. Valid top-level scalars/arrays are reported as
    /// non-objects; invalid JSON is malformed.
    enum Parsed {
        case object([String: Any])
        case nonObject
        case malformed
    }

    static func parse(_ data: Data) -> Parsed {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return .malformed
        }
        if let object = value as? [String: Any] { return .object(object) }
        return .nonObject
    }

    static func dictionary(_ value: Any?) -> [String: Any]? { value as? [String: Any] }

    static func string(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }

    /// Largest accepted count: 2^53, the documented ceiling.
    static let maxCount: Int64 = 9_007_199_254_740_992

    /// Non-negative integer token count. Accepts JSON integers and decimal
    /// integer strings (OTLP encodes 64-bit ints as strings). Booleans,
    /// fractions, negatives, and values above 2^53 are rejected as unknown —
    /// never coerced to zero.
    ///
    /// Integer-typed numbers are compared exactly in integer space, so a
    /// value such as 2^53 + 1 cannot pass by rounding through `Double`.
    /// Floating-point numbers are accepted only strictly below 2^53, where
    /// every integral double is exact (2^53 as a double may be a rounded
    /// 2^53 + 1).
    static func count(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber {
            // NSNumber also bridges JSON booleans; exclude them.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            if number is NSDecimalNumber { return exactDecimalCount(number.stringValue) }
            switch String(cString: number.objCType) {
            case "c", "s", "i", "l", "q":
                let integer = number.int64Value
                return (0...maxCount).contains(integer) ? integer : nil
            case "C", "S", "I", "L", "Q":
                let unsigned = number.uint64Value
                return unsigned <= UInt64(maxCount) ? Int64(unsigned) : nil
            default:
                let double = number.doubleValue
                guard double.isFinite, double >= 0, double < Double(maxCount), double.rounded() == double else {
                    return nil
                }
                return Int64(double)
            }
        }
        if let string = value as? String { return exactDecimalCount(string) }
        return nil
    }

    /// Plain ASCII decimal digits only (no sign, spaces, exponent, or point).
    private static func exactDecimalCount(_ string: String) -> Int64? {
        guard !string.isEmpty, string.utf8.count <= 19,
              string.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let parsed = Int64(string), parsed <= maxCount else { return nil }
        return parsed
    }

    /// Bounded, display-safe label (model IDs, agent names). Control
    /// characters are removed; length is capped. Empty results are `nil`.
    static func label(_ value: Any?, maxBytes: Int = 128) -> String? {
        guard let raw = string(value) else { return nil }
        let cleaned = TextSanitizer.singleLine(raw)
        let bounded = TextSanitizer.truncate(cleaned, maxBytes: maxBytes).text
        return bounded.isEmpty ? nil : bounded
    }

    /// Identifier usable as an in-memory join key. Never persisted raw.
    static func identifier(_ value: Any?, maxBytes: Int = 256) -> String? {
        guard let raw = value as? String else { return nil }
        let length = raw.utf8.count
        guard length > 0, length <= maxBytes else { return nil }
        return raw
    }

    /// Explicit session-like key that may be persisted and displayed:
    /// conservative character set only.
    static func sessionKey(_ value: Any?) -> String? {
        guard let raw = value as? String, raw.utf8.count <= 128, SecureFS.isSafeEntryName(raw) else { return nil }
        return raw
    }

    // MARK: Time

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let wholeSecondFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// RFC 3339 / ISO 8601 timestamp with an explicit offset. Other forms are
    /// unknown (never guessed).
    static func isoDate(_ value: Any?) -> Date? {
        guard let string = value as? String, string.utf8.count <= 64 else { return nil }
        return fractionalFormatter.date(from: string) ?? wholeSecondFormatter.date(from: string)
    }

    /// Explicit Unix-epoch nanoseconds (number or decimal string).
    static func unixNanos(_ value: Any?) -> Date? {
        if let string = value as? String, !string.isEmpty, string.utf8.count <= 20,
           string.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let nanos = UInt64(string) {
            return plausible(Date(timeIntervalSince1970: TimeInterval(nanos) / 1_000_000_000))
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let double = number.doubleValue
            guard double.isFinite, double > 0 else { return nil }
            return plausible(Date(timeIntervalSince1970: double / 1_000_000_000))
        }
        return nil
    }

    /// `[seconds, nanoseconds]` high-resolution time pair.
    static func hrTime(_ value: Any?) -> Date? {
        guard let pair = value as? [Any], pair.count == 2,
              let seconds = count(pair[0]), let nanos = count(pair[1]), nanos < 1_000_000_000 else { return nil }
        return plausible(Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanos) / 1_000_000_000))
    }

    /// Rejects values outside 2015…2100 so a unit mismatch is reported as
    /// undated instead of being bucketed into a wrong year.
    private static func plausible(_ date: Date) -> Date? {
        let seconds = date.timeIntervalSince1970
        return (seconds > 1_420_070_400 && seconds < 4_102_444_800) ? date : nil
    }
}

/// Display-safety for source text shown in the UI.
public enum TextSanitizer {
    /// Removes C0/C1 control characters (including ESC, so ANSI sequences are
    /// neutralized) and bidi overrides; keeps newlines and tabs.
    public static func multiline(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x09: scalars.append(scalar)
            case 0x00...0x1F, 0x7F...0x9F: continue
            case 0x202A...0x202E, 0x2066...0x2069: continue
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// As `multiline`, with newlines and tabs collapsed to spaces.
    public static func singleLine(_ text: String) -> String {
        multiline(text)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Truncates on a character boundary to at most `maxBytes` UTF-8 bytes.
    public static func truncate(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool, originalBytes: Int) {
        let original = text.utf8.count
        guard original > maxBytes else { return (text, false, original) }
        var used = 0
        var end = text.startIndex
        for index in text.indices {
            let size = text[index].utf8.count
            if used + size > maxBytes { break }
            used += size
            end = text.index(after: index)
        }
        return (String(text[..<end]), true, original)
    }

    /// Keep meaningful Unicode (including joiners inside names), but do not
    /// let invisible-only text become a blank header or accessibility label.
    /// Callers recheck after truncation so invisible prefixes cannot fill a
    /// bound.
    static func hasVisibleContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return false }
            switch scalar.properties.generalCategory {
            case .control, .format: return false
            default: break
            }
            switch scalar.value {
            case 0x034F, 0x115F...0x1160, 0x17B4...0x17B5,
                 0x180B...0x180D, 0x180F, 0x2800, 0x3164,
                 0xFE00...0xFE0F, 0xFFA0, 0xE0100...0xE01EF:
                return false
            default:
                return true
            }
        }
    }
}
