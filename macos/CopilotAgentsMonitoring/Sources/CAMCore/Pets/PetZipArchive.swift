import Compression
import Foundation

/// Hard bounds for one pet archive.
public struct PetArchiveLimits: Sendable, Equatable {
    /// Whole archive (local file or download).
    public var maxArchiveBytes = 32 << 20
    public var maxEntries = 128
    /// `pet.json` (uncompressed).
    public var maxMetadataBytes = 64 << 10
    /// Spritesheet (uncompressed).
    public var maxImageBytes = 16 << 20
    /// Sum of every entry's declared uncompressed size.
    public var maxTotalUncompressedBytes = 64 << 20
    /// Per-entry declared uncompressed : compressed bound.
    public var maxExpansionRatio = 200
    /// Whole entry name and each path component (UTF-8 bytes).
    public var maxNameBytes = 255
    public var maxPathDepth = 8

    public init() {}

    public static let standard = PetArchiveLimits()
}

/// Why an archive was refused. Messages are fixed and path-free.
public enum PetArchiveError: Error, Sendable, Equatable {
    case archiveTooLarge
    case notAZip
    case unsupported(String)
    case malformed(String)
    case unsafePath
    case duplicateEntry
    case symbolicLink
    case tooManyEntries
    /// Declared or actual expansion beyond the ratio/total bounds.
    case expansionLimit
    case entryTooLarge
    case checksumMismatch
    case sizeMismatch

    public var message: String {
        switch self {
        case .archiveTooLarge: return "The ZIP file is larger than 32 MiB."
        case .notAZip: return "The file is not a ZIP archive."
        case .unsupported(let what): return "Unsupported ZIP feature: \(what)."
        case .malformed(let what): return "The ZIP archive is damaged or inconsistent (\(what))."
        case .unsafePath: return "The ZIP archive contains an unsafe entry name."
        case .duplicateEntry: return "The ZIP archive contains duplicate or conflicting entry names."
        case .symbolicLink: return "The ZIP archive contains a symbolic link."
        case .tooManyEntries: return "The ZIP archive has too many entries."
        case .expansionLimit: return "The ZIP archive expands beyond the allowed size or ratio."
        case .entryTooLarge: return "A required file in the ZIP archive is too large."
        case .checksumMismatch: return "A file in the ZIP archive failed its CRC-32 check."
        case .sizeMismatch: return "A file in the ZIP archive does not match its declared size."
        }
    }
}

/// One validated archive entry (structure only; nothing extracted).
public struct PetArchiveEntry: Sendable, Equatable {
    /// Normalized relative path (`a/b.png`), no trailing slash.
    public let path: String
    public let components: [String]
    public let isDirectory: Bool
    public let compressedSize: Int
    public let uncompressedSize: Int
    let method: UInt16
    let crc32: UInt32
    let dataStart: Int
}

/// Narrow, read-only ZIP reader for pet packages.
///
/// The whole archive (≤ `maxArchiveBytes`) is held in memory; nothing is
/// written anywhere. `init` validates the complete structure of every entry
/// without decompressing anything:
/// - one end-of-central-directory record that ends exactly at end of data
///   (comment length must match); no ZIP64, multi-disk, encryption, patched
///   or reserved flags; methods stored (0) and deflate (8) only;
/// - central directory immediately before the EOCD record, entry counts and
///   size consistent; every local header matches its central record (flags,
///   method, name bytes, CRC/sizes or a data-descriptor that matches);
/// - local records + data (+ descriptor) are contiguous from offset 0 to
///   the central directory: no prepended data, gaps or overlaps;
/// - names: UTF-8 (flag 11) or ASCII, no control/bidi characters,
///   backslashes, colons, absolute paths, `.`/`..`/empty components, bounded
///   length and depth; Unicode-normalized, case-insensitive duplicates and
///   file/directory conflicts are refused; Unix symlinks and special files
///   are refused;
/// - declared sizes: per-entry ratio ≤ `maxExpansionRatio`, total ≤
///   `maxTotalUncompressedBytes`.
/// `extract` then decompresses one entry into a buffer of exactly its
/// declared size (+1 byte to detect overflow) and verifies size and CRC-32.
/// Deflate uses Apple's Compression framework (`COMPRESSION_ZLIB` decodes
/// raw RFC 1951 DEFLATE, as used by ZIP); no subprocess is run.
public struct PetZipArchive: Sendable {
    public let entries: [PetArchiveEntry]
    public let limits: PetArchiveLimits
    private let data: Data

    private static let eocdSignature: UInt32 = 0x0605_4B50
    private static let zip64LocatorSignature: UInt32 = 0x0706_4B50
    private static let centralSignature: UInt32 = 0x0201_4B50
    private static let localSignature: UInt32 = 0x0403_4B50
    private static let descriptorSignature: UInt32 = 0x0807_4B50
    /// Flags accepted: 1–2 (deflate options), 3 (data descriptor), 11 (UTF-8).
    private static let allowedFlags: UInt16 = 0x080E

    public init(data input: Data, limits: PetArchiveLimits = .standard) throws {
        guard input.count <= limits.maxArchiveBytes else { throw PetArchiveError.archiveTooLarge }
        let data = input.startIndex == 0 ? input : Data(input)
        self.data = data
        self.limits = limits
        let reader = ByteReader(data: data)
        let count = data.count
        guard count >= 22 else { throw PetArchiveError.notAZip }

        // End of central directory: the record whose comment ends exactly at
        // end of data, searched backwards over the maximum comment length.
        var eocd: Int?
        var position = count - 22
        let lowest = max(0, count - 22 - 0xFFFF)
        while position >= lowest {
            if reader.u32(position) == Self.eocdSignature, Int(reader.u16(position + 20)) == count - position - 22 {
                eocd = position
                break
            }
            position -= 1
        }
        guard let eocdOffset = eocd else { throw PetArchiveError.notAZip }
        if eocdOffset >= 20, reader.u32(eocdOffset - 20) == Self.zip64LocatorSignature {
            throw PetArchiveError.unsupported("ZIP64")
        }
        let diskNumber = reader.u16(eocdOffset + 4)
        let centralDisk = reader.u16(eocdOffset + 6)
        let entriesOnDisk = reader.u16(eocdOffset + 8)
        let totalEntries = reader.u16(eocdOffset + 10)
        let centralSize = reader.u32(eocdOffset + 12)
        let centralOffset = reader.u32(eocdOffset + 16)
        if totalEntries == 0xFFFF || centralSize == 0xFFFF_FFFF || centralOffset == 0xFFFF_FFFF {
            throw PetArchiveError.unsupported("ZIP64")
        }
        guard diskNumber == 0, centralDisk == 0 else { throw PetArchiveError.unsupported("multi-disk archive") }
        guard entriesOnDisk == totalEntries else { throw PetArchiveError.malformed("entry counts") }
        guard totalEntries > 0 else { throw PetArchiveError.malformed("empty archive") }
        guard Int(totalEntries) <= limits.maxEntries else { throw PetArchiveError.tooManyEntries }
        let centralStart = Int(centralOffset)
        guard centralStart + Int(centralSize) == eocdOffset else {
            throw PetArchiveError.malformed("central directory location")
        }

        var entries: [PetArchiveEntry] = []
        var spans: [(start: Int, end: Int)] = []
        var keys = Set<String>()
        var fileKeys = Set<String>()
        var totalUncompressed = 0
        var cursor = centralStart
        for _ in 0..<Int(totalEntries) {
            guard cursor + 46 <= eocdOffset, reader.u32(cursor) == Self.centralSignature else {
                throw PetArchiveError.malformed("central directory record")
            }
            let madeBy = reader.u16(cursor + 4)
            let flags = reader.u16(cursor + 8)
            let method = reader.u16(cursor + 10)
            let crc = reader.u32(cursor + 16)
            let compressed = reader.u32(cursor + 20)
            let uncompressed = reader.u32(cursor + 24)
            let nameLength = Int(reader.u16(cursor + 28))
            let extraLength = Int(reader.u16(cursor + 30))
            let commentLength = Int(reader.u16(cursor + 32))
            let diskStart = reader.u16(cursor + 34)
            let external = reader.u32(cursor + 38)
            let localOffset = reader.u32(cursor + 42)
            let nameStart = cursor + 46
            let recordEnd = nameStart + nameLength + extraLength + commentLength
            guard recordEnd <= eocdOffset else { throw PetArchiveError.malformed("central directory record") }

            if flags & 0x0001 != 0 || flags & 0x0040 != 0 || flags & 0x2000 != 0 {
                throw PetArchiveError.unsupported("encryption")
            }
            guard flags & ~Self.allowedFlags == 0 else { throw PetArchiveError.unsupported("entry flags") }
            guard method == 0 || method == 8 else { throw PetArchiveError.unsupported("compression method") }
            if compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                throw PetArchiveError.unsupported("ZIP64")
            }
            guard diskStart == 0 else { throw PetArchiveError.unsupported("multi-disk archive") }
            if method == 0, compressed != uncompressed { throw PetArchiveError.malformed("stored entry sizes") }
            try reader.validateExtra(from: nameStart + nameLength, length: extraLength)

            guard nameLength > 0, nameLength <= limits.maxNameBytes else { throw PetArchiveError.unsafePath }
            let nameBytes = data.subdata(in: nameStart..<(nameStart + nameLength))
            if flags & 0x0800 == 0, nameBytes.contains(where: { $0 >= 0x80 }) {
                throw PetArchiveError.unsupported("non-UTF-8 entry names")
            }
            guard let name = String(data: nameBytes, encoding: .utf8) else { throw PetArchiveError.unsafePath }
            let (components, isDirectory) = try Self.normalize(name, limits: limits)

            // Unix (3) / macOS (19) hosts carry st_mode in the high 16 bits.
            let host = madeBy >> 8
            if host == 3 || host == 19 {
                let type = (external >> 16) & 0xF000
                if type == 0xA000 { throw PetArchiveError.symbolicLink }
                if isDirectory {
                    guard type == 0 || type == 0x4000 else { throw PetArchiveError.unsupported("special file") }
                } else {
                    guard type == 0 || type == 0x8000 else { throw PetArchiveError.unsupported("special file") }
                }
            }
            if external & 0x10 != 0, !isDirectory { throw PetArchiveError.malformed("directory attribute") }
            if isDirectory, uncompressed != 0 { throw PetArchiveError.malformed("directory with content") }

            let key = Self.key(components)
            guard keys.insert(key).inserted else { throw PetArchiveError.duplicateEntry }
            if !isDirectory { fileKeys.insert(key) }

            let compressedSize = Int(compressed)
            let uncompressedSize = Int(uncompressed)
            guard uncompressedSize <= max(compressedSize, 1) * limits.maxExpansionRatio else {
                throw PetArchiveError.expansionLimit
            }
            totalUncompressed += uncompressedSize
            guard totalUncompressed <= limits.maxTotalUncompressedBytes else { throw PetArchiveError.expansionLimit }

            // Local header must agree with the central record.
            let local = Int(localOffset)
            guard local + 30 <= centralStart, reader.u32(local) == Self.localSignature else {
                throw PetArchiveError.malformed("local header")
            }
            let localFlags = reader.u16(local + 6)
            let localMethod = reader.u16(local + 8)
            let localCRC = reader.u32(local + 14)
            let localCompressed = reader.u32(local + 18)
            let localUncompressed = reader.u32(local + 22)
            let localNameLength = Int(reader.u16(local + 26))
            let localExtraLength = Int(reader.u16(local + 28))
            guard localFlags == flags, localMethod == method else { throw PetArchiveError.malformed("local header") }
            if localCompressed == 0xFFFF_FFFF || localUncompressed == 0xFFFF_FFFF {
                throw PetArchiveError.unsupported("ZIP64")
            }
            let hasDescriptor = flags & 0x0008 != 0
            if hasDescriptor {
                guard localCRC == 0 || localCRC == crc,
                      localCompressed == 0 || localCompressed == compressed,
                      localUncompressed == 0 || localUncompressed == uncompressed else {
                    throw PetArchiveError.malformed("local sizes")
                }
            } else {
                guard localCRC == crc, localCompressed == compressed, localUncompressed == uncompressed else {
                    throw PetArchiveError.malformed("local sizes")
                }
            }
            let localNameStart = local + 30
            guard localNameLength == nameLength,
                  localNameStart + localNameLength + localExtraLength <= centralStart,
                  data.subdata(in: localNameStart..<(localNameStart + localNameLength)) == nameBytes else {
                throw PetArchiveError.malformed("local name")
            }
            try reader.validateExtra(from: localNameStart + localNameLength, length: localExtraLength)
            let dataStart = localNameStart + localNameLength + localExtraLength
            let dataEnd = dataStart + compressedSize
            guard dataEnd <= centralStart else { throw PetArchiveError.malformed("entry data") }
            var spanEnd = dataEnd
            if hasDescriptor {
                var at = dataEnd
                if at + 4 <= centralStart, reader.u32(at) == Self.descriptorSignature { at += 4 }
                guard at + 12 <= centralStart,
                      reader.u32(at) == crc, reader.u32(at + 4) == compressed, reader.u32(at + 8) == uncompressed else {
                    throw PetArchiveError.malformed("data descriptor")
                }
                spanEnd = at + 12
            }
            spans.append((local, spanEnd))
            entries.append(PetArchiveEntry(
                path: components.joined(separator: "/"), components: components, isDirectory: isDirectory,
                compressedSize: compressedSize, uncompressedSize: uncompressedSize,
                method: method, crc32: crc, dataStart: dataStart
            ))
            cursor = recordEnd
        }
        guard cursor == eocdOffset else { throw PetArchiveError.malformed("central directory size") }

        // Contiguous local records from offset 0 to the central directory.
        spans.sort { $0.start < $1.start }
        var expected = 0
        for span in spans {
            guard span.start == expected else {
                throw PetArchiveError.malformed(span.start < expected ? "overlapping entries" : "unaccounted data")
            }
            expected = span.end
        }
        guard expected == centralStart else { throw PetArchiveError.malformed("unaccounted data") }

        // A file may not also be a parent directory of another entry.
        for entry in entries {
            for depth in 1..<max(entry.components.count, 1) where fileKeys.contains(Self.key(Array(entry.components.prefix(depth)))) {
                throw PetArchiveError.duplicateEntry
            }
        }
        self.entries = entries
    }

    /// File entry with exactly this normalized path.
    public func file(at path: String) -> PetArchiveEntry? {
        entries.first { !$0.isDirectory && $0.path == path }
    }

    /// Decompresses one file entry (declared size ≤ `maxBytes`) and verifies
    /// its size and CRC-32.
    public func extract(_ entry: PetArchiveEntry, maxBytes: Int) throws -> Data {
        guard !entry.isDirectory else { throw PetArchiveError.malformed("directory entry") }
        guard entry.uncompressedSize <= maxBytes else { throw PetArchiveError.entryTooLarge }
        let range = entry.dataStart..<(entry.dataStart + entry.compressedSize)
        guard range.upperBound <= data.count else { throw PetArchiveError.malformed("entry data") }
        let output: Data
        switch entry.method {
        case 0:
            output = data.subdata(in: range)
        case 8:
            output = try data.withUnsafeBytes { raw in
                try Self.inflate(UnsafeRawBufferPointer(rebasing: raw[range]), expectedSize: entry.uncompressedSize)
            }
        default:
            throw PetArchiveError.unsupported("compression method")
        }
        guard output.count == entry.uncompressedSize else { throw PetArchiveError.sizeMismatch }
        guard PetCRC32.checksum(output) == entry.crc32 else { throw PetArchiveError.checksumMismatch }
        return output
    }

    // MARK: - Names

    static func normalize(_ name: String, limits: PetArchiveLimits) throws -> (components: [String], isDirectory: Bool) {
        for scalar in name.unicodeScalars {
            switch scalar.value {
            case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069:
                throw PetArchiveError.unsafePath
            case 0x5C, 0x3A: // backslash, colon (drive letters, HFS separators)
                throw PetArchiveError.unsafePath
            default:
                continue
            }
        }
        guard !name.hasPrefix("/") else { throw PetArchiveError.unsafePath }
        let isDirectory = name.hasSuffix("/")
        let trimmed = isDirectory ? String(name.dropLast()) : name
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty, components.count <= limits.maxPathDepth else { throw PetArchiveError.unsafePath }
        for component in components {
            guard !component.isEmpty, component != ".", component != "..",
                  component.utf8.count <= limits.maxNameBytes else { throw PetArchiveError.unsafePath }
        }
        return (components, isDirectory)
    }

    /// Collision key: canonical composition + case folding.
    static func key(_ components: [String]) -> String {
        components.joined(separator: "/").precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: nil)
    }

    // MARK: - Deflate

    /// Raw DEFLATE → exactly `expectedSize` bytes. More output than
    /// declared stops at `expectedSize + 1` bytes and fails.
    static func inflate(_ source: UnsafeRawBufferPointer, expectedSize: Int) throws -> Data {
        guard expectedSize >= 0 else { throw PetArchiveError.sizeMismatch }
        guard source.count > 0 else {
            guard expectedSize == 0 else { throw PetArchiveError.malformed("empty deflate data") }
            return Data()
        }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw PetArchiveError.malformed("decoder unavailable")
        }
        defer { compression_stream_destroy(stream) }
        let capacity = expectedSize + 1
        var output = Data(count: capacity)
        var produced = 0
        let finalize = Int32(bitPattern: COMPRESSION_STREAM_FINALIZE.rawValue)
        let status: compression_status = output.withUnsafeMutableBytes { outRaw in
            guard let outBase = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                  let inBase = source.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return COMPRESSION_STATUS_ERROR
            }
            stream.pointee.src_ptr = inBase
            stream.pointee.src_size = source.count
            stream.pointee.dst_ptr = outBase
            stream.pointee.dst_size = capacity
            var status = COMPRESSION_STATUS_OK
            var stalls = 0
            while true {
                let sourceBefore = stream.pointee.src_size
                let spaceBefore = stream.pointee.dst_size
                status = compression_stream_process(stream, finalize)
                if status != COMPRESSION_STATUS_OK || stream.pointee.dst_size == 0 { break }
                if stream.pointee.src_size == sourceBefore, stream.pointee.dst_size == spaceBefore {
                    stalls += 1
                    if stalls > 2 {
                        status = COMPRESSION_STATUS_ERROR
                        break
                    }
                } else {
                    stalls = 0
                }
            }
            produced = capacity - stream.pointee.dst_size
            return status
        }
        guard produced <= expectedSize else { throw PetArchiveError.expansionLimit }
        guard status == COMPRESSION_STATUS_END else { throw PetArchiveError.malformed("invalid deflate data") }
        guard produced == expectedSize else { throw PetArchiveError.sizeMismatch }
        output.count = produced
        return output
    }
}

/// Little-endian field access. Callers bound-check offsets first.
private struct ByteReader {
    let data: Data

    func u16(_ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= data.count else { return 0 }
        return UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
    }

    func u32(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        return UInt32(data[offset]) | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }

    /// Well-formed (id, length, value) records; ZIP64/AES extras refused.
    /// Up to 3 trailing zero bytes (alignment padding) are tolerated.
    func validateExtra(from start: Int, length: Int) throws {
        let end = start + length
        guard start >= 0, end <= data.count else { throw PetArchiveError.malformed("extra field") }
        var index = start
        while index < end {
            if end - index < 4 {
                guard data[index..<end].allSatisfy({ $0 == 0 }) else { throw PetArchiveError.malformed("extra field") }
                return
            }
            let id = u16(index)
            let size = Int(u16(index + 2))
            guard index + 4 + size <= end else { throw PetArchiveError.malformed("extra field") }
            if id == 0x0001 { throw PetArchiveError.unsupported("ZIP64") }
            if id == 0x9901 { throw PetArchiveError.unsupported("encryption") }
            index += 4 + size
        }
    }
}

/// CRC-32 (IEEE 802.3, reflected, polynomial 0xEDB88320) as used by ZIP.
public enum PetCRC32 {
    private static let table: [UInt32] = (0..<256).map { value -> UInt32 in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = crc & 1 != 0 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
        return crc
    }

    public static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        table.withUnsafeBufferPointer { table in
            data.withUnsafeBytes { raw in
                for byte in raw {
                    crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
                }
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
