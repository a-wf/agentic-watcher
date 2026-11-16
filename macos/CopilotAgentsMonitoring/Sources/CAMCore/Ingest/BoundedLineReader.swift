import CryptoKit
import Darwin
import Foundation

/// Minimal persisted read position for one source file. Contains no content:
/// identity, offset, a short digest of the file head (to detect replacement
/// when an inode is reused), and diagnostic counters.
struct SourceCursor: Sendable, Equatable {
    var generation: Int
    var identity: FileIdentity
    /// Byte offset just past the last fully consumed record.
    var offset: Int64
    var sizeAtCommit: Int64
    var headLength: Int
    var headDigest: String
    /// The bytes at `offset` continue a record already known to be oversize;
    /// they are skipped through the next newline without being buffered.
    var inOversizeRecord: Bool
    var counters: SourceCounters
    var generationResets: Int
    /// `FileStat.changeTimeNanos` when last examined (0 = unknown).
    var changeTimeNanos: Int64 = 0
    /// Offset just past the last newline-terminated record. Equals `offset`
    /// except while skipping an oversize record. Head and tail digests cover
    /// only bytes before this boundary, never unterminated trailing bytes.
    var recordBoundary: Int64 = 0
    /// Length and digest of the bytes immediately before `recordBoundary`,
    /// used with the head digest to detect an in-place rewrite of
    /// already-read data.
    var tailLength: Int = 0
    var tailDigest: String = ""
}

/// Cumulative, content-free diagnostics for one file (current generation).
public struct SourceCounters: Sendable, Equatable {
    public var records = 0
    public var recognized = 0
    public var blank = 0
    public var malformed = 0
    public var nonObject = 0
    public var oversize = 0
    /// Valid JSON objects whose shape the candidate adapter does not recognize.
    public var unrecognized = 0
    /// Recognized sub-agent lifecycle records (start/completed/failed).
    public var lifecycle = 0
    /// Usage facts accepted (per-call usage or session summaries).
    public var usageFacts = 0
    /// Recognized records lacking a required identifier (e.g. `toolCallId`).
    public var missingIdentifier = 0
    /// OTel spans carrying usage but not identified as chat spans; ignored so
    /// aggregate spans cannot double count their children.
    public var nonChatUsageIgnored = 0
    /// OTel spans whose (trace, span) identity was already counted this run.
    public var duplicates = 0
    /// Telemetry records of other kinds (metrics, logs) deliberately ignored.
    public var ignoredTelemetry = 0
    /// Occurrences where a per-record bound (spans per OTLP envelope, attributes
    /// per span, models per session summary) was hit and the excess skipped.
    /// One envelope can contribute multiple occurrences.
    public var cappedRecords = 0

    public init() {}

    public static func + (lhs: SourceCounters, rhs: SourceCounters) -> SourceCounters {
        var out = lhs
        out.records += rhs.records
        out.recognized += rhs.recognized
        out.blank += rhs.blank
        out.malformed += rhs.malformed
        out.nonObject += rhs.nonObject
        out.oversize += rhs.oversize
        out.unrecognized += rhs.unrecognized
        out.lifecycle += rhs.lifecycle
        out.usageFacts += rhs.usageFacts
        out.missingIdentifier += rhs.missingIdentifier
        out.nonChatUsageIgnored += rhs.nonChatUsageIgnored
        out.duplicates += rhs.duplicates
        out.ignoredTelemetry += rhs.ignoredTelemetry
        out.cappedRecords += rhs.cappedRecords
        return out
    }

    /// Records that were read but could not contribute (coverage loss).
    public var degradedRecords: Int {
        malformed + nonObject + oversize + unrecognized + missingIdentifier + cappedRecords
    }
}

struct ReadOutcome {
    var committedOffset: Int64
    var inOversizeRecord: Bool
    /// Offset just past the last newline seen (or the start offset when the
    /// read did not begin inside an oversize record); `nil` when no record
    /// boundary is known from this read.
    var recordBoundary: Int64?
    var bytesRead: Int64 = 0
    var completeRecords = 0
    var blankRecords = 0
    var oversizeRecords = 0
    /// Unterminated bytes after the last newline that were not parsed and will
    /// be re-read next time (partial EOF, or a budget stop mid-record).
    var pendingTailBytes: Int64 = 0
    var reachedEndOfFile = false
    var readFailed = false
}

/// Streams newline-terminated records from an open descriptor with bounded
/// memory: one read chunk plus at most `maxRecordBytes` of record buffer.
///
/// - Only complete `\n`-terminated records are delivered; a trailing CR is
///   dropped. Trailing bytes without a terminator are never parsed and the
///   committed offset is not advanced past them.
/// - A record longer than `maxRecordBytes` is never buffered beyond the cap:
///   its bytes are skipped through the next newline and it is counted as
///   oversize. If the skip reaches the end of available data, the skip state
///   is persisted so the oversize prefix is never re-read.
/// - Reads stop at `fileSize` observed at open time; later growth waits for
///   the next pass.
enum BoundedLineReader {
    /// Bytes of an oversize record's start passed to `onOversizeRecord`
    /// (classification only, e.g. the leading `"type"` key).
    static let oversizePrefixBytes = 256

    static func read(
        fd: Int32,
        from offset: Int64,
        fileSize: Int64,
        inOversizeRecord: Bool,
        maxRecordBytes: Int,
        byteBudget: Int64,
        chunkBytes: Int = MonitorSettings.readChunkBytes,
        onOversizeRecord: (Data) -> Void = { _ in },
        onRecord: (Data) -> Void
    ) -> ReadOutcome {
        var outcome = ReadOutcome(
            committedOffset: offset,
            inOversizeRecord: inOversizeRecord,
            recordBoundary: inOversizeRecord ? nil : offset
        )
        guard fileSize > offset else {
            outcome.reachedEndOfFile = true
            return outcome
        }
        // Always allow one maximal record past the budget so progress is possible.
        let allowance = max(byteBudget, Int64(maxRecordBytes) + 1)
        let end = min(fileSize, offset + allowance)
        var position = offset
        var skipping = inOversizeRecord
        var line = Data()
        line.reserveCapacity(min(maxRecordBytes, 64 << 10))
        var chunk = [UInt8](repeating: 0, count: max(chunkBytes, 1))

        while position < end {
            let want = Int(min(Int64(chunk.count), end - position))
            let count = chunk.withUnsafeMutableBytes { raw in
                pread(fd, raw.baseAddress, want, off_t(position))
            }
            if count < 0 {
                if errno == EINTR { continue }
                outcome.readFailed = true
                break
            }
            if count == 0 { break } // Shrank since fstat; next pass re-validates.

            chunk.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                var index = 0
                while index < count {
                    let found = memchr(base + index, 0x0A, count - index)
                    let stop = found.map { UnsafePointer<UInt8>($0.assumingMemoryBound(to: UInt8.self)) - base } ?? count
                    let segment = stop - index
                    if !skipping {
                        if line.count + segment > maxRecordBytes {
                            skipping = true
                            // First bytes of the record (never more than
                            // `oversizePrefixBytes`), handed out once when
                            // the skip starts; not retained.
                            var prefix = Data(line.prefix(oversizePrefixBytes))
                            if prefix.count < oversizePrefixBytes, segment > 0 {
                                prefix.append(base + index, count: min(segment, oversizePrefixBytes - prefix.count))
                            }
                            onOversizeRecord(prefix)
                            line.removeAll(keepingCapacity: true)
                        } else if segment > 0 {
                            line.append(base + index, count: segment)
                        }
                    }
                    guard stop < count else { break }
                    // Newline at `stop`.
                    if skipping {
                        outcome.oversizeRecords += 1
                        skipping = false
                    } else {
                        if line.last == 0x0D { line.removeLast() }
                        if isBlank(line) {
                            outcome.blankRecords += 1
                        } else {
                            outcome.completeRecords += 1
                            onRecord(line)
                        }
                    }
                    line.removeAll(keepingCapacity: true)
                    outcome.committedOffset = position + Int64(stop + 1)
                    outcome.recordBoundary = outcome.committedOffset
                    index = stop + 1
                }
            }
            position += Int64(count)
            outcome.bytesRead += Int64(count)
        }

        if skipping {
            // Everything consumed so far belongs to a record already counted
            // as oversize once its newline is found; never re-read it.
            outcome.committedOffset = position
            outcome.inOversizeRecord = true
        } else {
            outcome.inOversizeRecord = false
            outcome.pendingTailBytes = position - outcome.committedOffset
        }
        outcome.reachedEndOfFile = position >= fileSize
        return outcome
    }

    private static func isBlank(_ data: Data) -> Bool {
        data.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
    }
}

/// Short digest of a bounded byte range (file head, or the bytes just before
/// the committed offset), used only to detect that already-read data was
/// replaced or rewritten. Only the digest is persisted, never content.
enum HeadDigest {
    static let maxLength = 4_096

    static func compute(fd: Int32, length: Int) -> String? {
        compute(fd: fd, offset: 0, length: length)
    }

    /// Digest of `length` bytes starting at `offset`; `nil` on a short or
    /// failed read.
    static func compute(fd: Int32, offset: Int64, length: Int) -> String? {
        guard length > 0 else { return "" }
        guard offset >= 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        var total = 0
        while total < length {
            let count = buffer.withUnsafeMutableBytes { raw in
                pread(fd, raw.baseAddress! + total, length - total, off_t(offset + Int64(total)))
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { return nil }
            total += count
        }
        let digest = SHA256.hash(data: buffer)
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
