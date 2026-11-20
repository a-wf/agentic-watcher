import Foundation
import XCTest
@testable import CAMCore

final class PetZipArchiveTests: XCTestCase {
    func testCRCStoredRawDeflateAndSignedOrUnsignedDescriptors() throws {
        XCTAssertEqual(PetCRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(PetCRC32.checksum(Data()), 0)
        for method in [UInt16(0), 8] {
            for descriptor in [false, true] {
                for signature in [false, true] {
                    var entry = PetTestZip.Entry("file.bin", PetTestFixtures.rawPayload)
                    entry.method = method
                    entry.compressed = method == 8 ? PetTestFixtures.rawDeflate : nil
                    entry.flags |= descriptor ? 8 : 0
                    entry.descriptorSignature = signature
                    let archive = try PetZipArchive(data: PetTestZip([entry]).data)
                    XCTAssertEqual(try archive.extract(XCTUnwrap(archive.file(at: "file.bin")), maxBytes: 100),
                                   entry.payload)
                }
            }
        }
    }

    func testRejectsUnsafePathsAndNormalizedCollisions() {
        for name in ["../x", "/x", "a/../x", "a/./x", "a//x", "C:x", "a\\x",
                     "a\u{0}x", "a\u{202E}x", "a\u{2066}x", String(repeating: "x", count: 256),
                     "a/b/c/d/e/f/g/h/i"] {
            petAssertError(PetArchiveError.unsafePath) { try PetZipArchive(data: PetTestZip([.init(name)]).data) }
        }
        for names in [["a", "A"], ["é", "e\u{301}"], ["a", "a/b"], ["a/", "A"]] {
            petAssertError(PetArchiveError.duplicateEntry) {
                try PetZipArchive(data: PetTestZip(names.map { .init($0) }).data)
            }
        }
    }

    func testEncryptionReservedFlagsMethodsZip64SymlinksAndSpecialFilesAreRefused() {
        for (flags, error) in [(UInt16(1), PetArchiveError.unsupported("encryption")),
                               (0x20, .unsupported("entry flags"))] {
            var entry = PetTestZip.Entry("a"); entry.flags = flags
            petAssertError(error) { try PetZipArchive(data: PetTestZip([entry]).data) }
        }
        var entry = PetTestZip.Entry("a")
        entry.method = 12
        petAssertError(PetArchiveError.unsupported("compression method")) { try PetZipArchive(data: PetTestZip([entry]).data) }
        entry.method = 0
        for (mode, error) in [(UInt32(0xA000), PetArchiveError.symbolicLink),
                              (0x1000, .unsupported("special file"))] {
            entry.external = mode << 16
            petAssertError(error) { try PetZipArchive(data: PetTestZip([entry]).data) }
        }
        entry.external = 0
        entry.extra = Data([1, 0, 0, 0])
        petAssertError(PetArchiveError.unsupported("ZIP64")) { try PetZipArchive(data: PetTestZip([entry]).data) }
        var zip = PetTestZip([.init("a")])
        zip.data.putLE16(0xFFFF, at: zip.eocd + 10)
        petAssertError(PetArchiveError.unsupported("ZIP64")) { try PetZipArchive(data: zip.data) }
        zip = PetTestZip([.init("a")])
        zip.data.putLE16(1, at: zip.eocd + 4)
        petAssertError(PetArchiveError.unsupported("multi-disk archive")) { try PetZipArchive(data: zip.data) }
    }

    func testWholeArchiveEntryCountExpansionAndExtractionBounds() throws {
        let zip = PetTestZip([.init("a", Data([1, 2, 3])), .init("b", Data([4, 5, 6]))])
        var limits = PetArchiveLimits()
        limits.maxArchiveBytes = zip.data.count - 1
        petAssertError(PetArchiveError.archiveTooLarge) { try PetZipArchive(data: zip.data, limits: limits) }
        limits = .standard; limits.maxEntries = 1
        petAssertError(PetArchiveError.tooManyEntries) { try PetZipArchive(data: zip.data, limits: limits) }
        limits = .standard; limits.maxTotalUncompressedBytes = 5
        petAssertError(PetArchiveError.expansionLimit) { try PetZipArchive(data: zip.data, limits: limits) }
        let archive = try PetZipArchive(data: zip.data)
        petAssertError(PetArchiveError.entryTooLarge) { try archive.extract(archive.entries[0], maxBytes: 2) }
        var expanded = PetTestZip.Entry("a", Data([1]))
        expanded.method = 8; expanded.size = 201
        petAssertError(PetArchiveError.expansionLimit) { try PetZipArchive(data: PetTestZip([expanded]).data) }
        limits = .standard; limits.maxNameBytes = 2
        petAssertError(PetArchiveError.unsafePath) { try PetZipArchive(data: PetTestZip([.init("abc")]).data, limits: limits) }
        limits = .standard; limits.maxPathDepth = 1
        petAssertError(PetArchiveError.unsafePath) { try PetZipArchive(data: PetTestZip([.init("a/b")]).data, limits: limits) }
    }

    func testCRCSizeAndInvalidDeflateFailuresAreDetectedOnExtraction() throws {
        var badCRC = PetTestZip.Entry("a", Data([1, 2, 3]))
        badCRC.checksum = 0
        let archive = try PetZipArchive(data: PetTestZip([badCRC]).data)
        petAssertError(PetArchiveError.checksumMismatch) { try archive.extract(archive.entries[0], maxBytes: 100) }
        for (size, expected) in [(UInt32(1), PetArchiveError.expansionLimit),
                                 (100, .sizeMismatch)] {
            var entry = PetTestZip.Entry("a", PetTestFixtures.rawPayload)
            entry.method = 8; entry.compressed = PetTestFixtures.rawDeflate; entry.size = size
            let archive = try PetZipArchive(data: PetTestZip([entry]).data)
            petAssertError(expected) { try archive.extract(archive.entries[0], maxBytes: 100) }
        }
        var entry = PetTestZip.Entry("a", Data([1, 2, 3]))
        entry.method = 8; entry.compressed = Data([0xFF])
        let invalid = try PetZipArchive(data: PetTestZip([entry]).data)
        petAssertError(PetArchiveError.malformed("invalid deflate data")) {
            try invalid.extract(invalid.entries[0], maxBytes: 100)
        }
    }

    func testLocalMismatchTrailingDataGapAndOverlapAreRefusedBeforeExtraction() {
        var zip = PetTestZip([.init("a", Data([1])), .init("b", Data([2]))])
        zip.data[30] = 0x7A
        petAssertError(PetArchiveError.malformed("local name")) { try PetZipArchive(data: zip.data) }
        zip = PetTestZip([.init("a", Data([1]))])
        zip.data.putLE32(42, at: 14)
        petAssertError(PetArchiveError.malformed("local sizes")) { try PetZipArchive(data: zip.data) }
        zip = PetTestZip([.init("a")])
        zip.data.append(1)
        petAssertError(PetArchiveError.notAZip) { try PetZipArchive(data: zip.data) }
        zip = PetTestZip([.init("a", Data([1]))])
        zip.data.insert(0, at: zip.centralStart)
        zip.data.putLE32(UInt32(zip.centralStart + 1), at: zip.eocd + 1 + 16)
        petAssertError(PetArchiveError.malformed("unaccounted data")) { try PetZipArchive(data: zip.data) }
        zip = PetTestZip([.init("a", Data([1])), .init("b", Data([2]))])
        let extendedSize = UInt32(zip.centralStart - zip.dataStarts[0])
        for at in [18, 22, zip.centralOffsets[0] + 20, zip.centralOffsets[0] + 24] {
            zip.data.putLE32(extendedSize, at: at)
        }
        petAssertError(PetArchiveError.malformed("overlapping entries")) { try PetZipArchive(data: zip.data) }
        var entry = PetTestZip.Entry("a", Data([1]))
        entry.flags |= 8
        zip = PetTestZip([entry])
        zip.data.putLE32(0, at: zip.dataStarts[0] + 1 + 4)
        petAssertError(PetArchiveError.malformed("data descriptor")) { try PetZipArchive(data: zip.data) }
    }

    func testDirectoriesSubdataAndValidUnicodeNames() throws {
        let fixture = PetTestZip([.init("folder/"), .init("folder/é", Data([7]))]).data
        let padded = Data([0xAA]) + fixture
        let archive = try PetZipArchive(data: padded.dropFirst())
        XCTAssertEqual(archive.entries.count, 2)
        XCTAssertTrue(archive.entries[0].isDirectory)
        XCTAssertEqual(try archive.extract(XCTUnwrap(archive.file(at: "folder/é")), maxBytes: 1), Data([7]))
        petAssertError(PetArchiveError.malformed("directory entry")) { try archive.extract(archive.entries[0], maxBytes: 1) }
    }
}
