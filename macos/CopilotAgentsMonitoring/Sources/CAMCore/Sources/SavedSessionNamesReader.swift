import Darwin
import Foundation

/// Bounded, read-only parser for the copilot-s toolkit's saved-name cache
/// `~/.copilot-sessions` (rows `session_id|name|timestamp|cwd`, LF-separated).
///
/// Only the first two fields are interpreted. Timestamps, working
/// directories and any further fields are never decoded beyond locating the
/// field separator, and never retained. Names are kept only for the exact
/// session IDs the caller asks for (the currently eligible session directory
/// keys); there is no approximate, prefix or working-directory matching. As
/// in the toolkit, the first matching row with a usable name wins.
///
/// Memory only: nothing here is persisted, logged or written back. The
/// result carries counts and fixed reasons, never row contents.
enum SavedSessionNamesReader {
    /// Files larger than this are not read at all (`.tooLarge`).
    static let maxFileBytes = 1 << 20
    /// Longer rows (excluding the LF) are skipped and counted.
    static let maxLineBytes = 8_192
    /// Maximum names retained per load.
    static let maxEntries = 4_096
    static let maxNameBytes = SessionTitleReader.maxTitleBytes

    struct LoadResult {
        var names: [String: BoundedText] = [:]
        var status: SavedNamesStatus
    }

    /// Reads the already guarded, opened file. The descriptor is re-checked
    /// after the read; a concurrent rewrite yields no names this pass.
    static func read(file: FileDescriptor, stat before: FileStat, wanted: Set<String>) -> LoadResult {
        guard before.size <= Int64(maxFileBytes) else { return LoadResult(status: .tooLarge) }
        guard before.size > 0 else {
            return LoadResult(status: .loaded(names: 0, skippedRows: 0, entryLimitReached: false))
        }
        var buffer = [UInt8](repeating: 0, count: Int(before.size))
        let count = buffer.withUnsafeMutableBytes {
            pread(file.raw, $0.baseAddress, $0.count, 0)
        }
        var info = stat()
        guard count == buffer.count, fstat(file.raw, &info) == 0 else {
            return LoadResult(status: .refused(.readFailed))
        }
        let after = FileStat(info)
        guard after == before, after.isRegular, after.linkCount == 1 else {
            return LoadResult(status: .refused(.identityChanged))
        }
        return parse(buffer, wanted: wanted)
    }

    /// Pure parser over the raw bytes (internal seam for synthetic tests).
    static func parse(_ bytes: [UInt8], wanted: Set<String>) -> LoadResult {
        var names: [String: BoundedText] = [:]
        var skipped = 0
        var limitReached = false
        guard !wanted.isEmpty else {
            return LoadResult(status: .loaded(names: 0, skippedRows: 0, entryLimitReached: false))
        }
        var lineStart = 0
        while lineStart < bytes.count {
            let newline = bytes[lineStart...].firstIndex(of: 0x0A) ?? bytes.count
            defer { lineStart = newline + 1 }
            var lineEnd = newline
            // Tolerate a CRLF row ending; a lone CR elsewhere stays in the row
            // and is removed by sanitizing.
            if lineEnd > lineStart, bytes[lineEnd - 1] == 0x0D { lineEnd -= 1 }
            if lineEnd == lineStart { continue }
            guard lineEnd - lineStart <= maxLineBytes else {
                skipped += 1
                continue
            }
            let row = bytes[lineStart..<lineEnd]
            // Field 1: session ID; field 2: name (up to the next `|` or the
            // row end). Remaining fields are never decoded.
            guard let firstBar = row.firstIndex(of: 0x7C) else {
                skipped += 1
                continue
            }
            let nameEnd = row[(firstBar + 1)...].firstIndex(of: 0x7C) ?? row.endIndex
            guard let sessionID = String(bytes: row[row.startIndex..<firstBar], encoding: .utf8),
                  SecureFS.isSafeEntryName(sessionID)
            else {
                skipped += 1
                continue
            }
            // Exact key match only; rows for other sessions are not decoded
            // further or retained.
            guard wanted.contains(sessionID), names[sessionID] == nil else { continue }
            guard let rawName = String(bytes: row[(firstBar + 1)..<nameEnd], encoding: .utf8) else {
                skipped += 1
                continue
            }
            let cleaned = TextSanitizer.singleLine(rawName)
            guard let bounded = BoundedText(cleaned, maxBytes: maxNameBytes),
                  TextSanitizer.hasVisibleContent(bounded.text)
            else {
                // Not usable; a later row for the same ID may still apply.
                continue
            }
            guard names.count < maxEntries else {
                limitReached = true
                continue
            }
            names[sessionID] = bounded
        }
        return LoadResult(
            names: names,
            status: .loaded(names: names.count, skippedRows: skipped, entryLimitReached: limitReached)
        )
    }
}
