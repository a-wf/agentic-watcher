import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import CAMCore

// Tiny, generated fixtures only. No reference-repo files, artwork, or real logs.
enum PetTestFixtures {
    static let rawPayload = Data("synthetic raw deflate payload\n".utf8)
    // Python zlib.compressobj(wbits: -15), RFC 1951, no zlib wrapper.
    static let rawDeflate = Data([
        43, 174, 204, 43, 201, 72, 45, 201, 76, 86, 40, 74, 44, 87, 72, 73,
        77, 203, 73, 44, 73, 85, 40, 72, 172, 204, 201, 79, 76, 225, 2, 0
    ])

    static func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func metadata(sheet: String = "sheet.png") throws -> Data {
        try json([
            "id": "synthetic-pet", "displayName": "Synthetic Pet",
            "description": "Generated test pixels", "spritesheetPath": sheet,
            "license": "Unverified synthetic declaration", "author": "Synthetic author"
        ])
    }

    static func png(width: Int = 96, height: Int = 117, description: String? = nil) throws -> Data {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.4, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            output as CFMutableData, "public.png" as CFString, 1, nil
        ))
        let properties: [CFString: Any] = description.map {
            [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: $0]]
        } ?? [:]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    static func package(version: PetAtlasVersion = .v1) throws -> ValidatedPetPackage {
        let bytes = PetTestZip([
            .init("pet.json", try metadata()),
            .init("sheet.png", try png(height: version == .v1 ? 117 : 143))
        ]).data
        return try PetPackageValidator.validate(zipData: bytes, declaredVersion: version)
    }

    // Independent bitwise CRC, so generated ZIP/chunk checksums are not based
    // on the implementation under test.
    static func crc(_ data: Data) -> UInt32 {
        var result = UInt32.max
        for byte in data {
            result ^= UInt32(byte)
            for _ in 0..<8 { result = result & 1 == 0 ? result >> 1 : (result >> 1) ^ 0xEDB8_8320 }
        }
        return result ^ UInt32.max
    }

    static func pngChunk(_ type: String, _ payload: Data) -> Data {
        var result = Data()
        result.appendBE32(UInt32(payload.count))
        let body = Data(type.utf8) + payload
        result.append(body)
        result.appendBE32(crc(body))
        return result
    }

    static func animatedPNG() throws -> Data {
        let original = try png()
        var chunks: [(String, Data)] = []
        var at = 8
        while at + 12 <= original.count {
            let size = Int(original.be32(at))
            let type = String(decoding: original[(at + 4)..<(at + 8)], as: UTF8.self)
            chunks.append((type, original.subdata(in: (at + 8)..<(at + 8 + size))))
            at += size + 12
        }
        var result = original.prefix(8)
        result.append(pngChunk("IHDR", try XCTUnwrap(chunks.first { $0.0 == "IHDR" }?.1)))
        var animation = Data()
        animation.appendBE32(2)
        animation.appendBE32(0)
        result.append(pngChunk("acTL", animation))
        func control(_ sequence: UInt32) -> Data {
            var data = Data()
            for value in [sequence, 96, 117, 0, 0] { data.appendBE32(value) }
            data.append(contentsOf: [0, 1, 0, 10, 0, 0])
            return data
        }
        result.append(pngChunk("fcTL", control(0)))
        let imageData = chunks.filter { $0.0 == "IDAT" }.reduce(Data()) { $0 + $1.1 }
        result.append(pngChunk("IDAT", imageData))
        result.append(pngChunk("fcTL", control(1)))
        var second = Data()
        second.appendBE32(2)
        second.append(imageData)
        result.append(pngChunk("fdAT", second))
        result.append(pngChunk("IEND", Data()))
        return Data(result)
    }
}

struct PetTestZip {
    struct Entry {
        var name: String
        var payload: Data
        var compressed: Data?
        var method: UInt16 = 0
        var flags: UInt16 = 0x0800
        var size: UInt32?
        var checksum: UInt32?
        var external: UInt32 = 0
        var extra = Data()
        var descriptorSignature = true

        init(_ name: String, _ payload: Data = Data()) {
            self.name = name
            self.payload = payload
        }
    }

    var data = Data()
    let localOffsets: [Int]
    let dataStarts: [Int]
    let centralOffsets: [Int]
    let centralStart: Int
    let eocd: Int

    init(_ entries: [Entry]) {
        var bytes = Data()
        var locals: [Int] = []
        var starts: [Int] = []
        for entry in entries {
            locals.append(bytes.count)
            let name = Data(entry.name.utf8)
            let compressed = entry.compressed ?? entry.payload
            let crc = entry.checksum ?? PetTestFixtures.crc(entry.payload)
            let size = entry.size ?? UInt32(entry.payload.count)
            let descriptor = entry.flags & 8 != 0
            bytes.appendLE32(0x0403_4B50)
            for value in [UInt16(20), entry.flags, entry.method, 0, 0] { bytes.appendLE16(value) }
            for value in [descriptor ? 0 : crc, descriptor ? 0 : UInt32(compressed.count), descriptor ? 0 : size] {
                bytes.appendLE32(value)
            }
            bytes.appendLE16(UInt16(name.count))
            bytes.appendLE16(UInt16(entry.extra.count))
            bytes.append(name)
            bytes.append(entry.extra)
            starts.append(bytes.count)
            bytes.append(compressed)
            if descriptor {
                if entry.descriptorSignature { bytes.appendLE32(0x0807_4B50) }
                for value in [crc, UInt32(compressed.count), size] { bytes.appendLE32(value) }
            }
        }
        centralStart = bytes.count
        var centrals: [Int] = []
        for (index, entry) in entries.enumerated() {
            centrals.append(bytes.count)
            let name = Data(entry.name.utf8)
            bytes.appendLE32(0x0201_4B50)
            for value in [UInt16(0x0314), 20, entry.flags, entry.method, 0, 0] { bytes.appendLE16(value) }
            for value in [entry.checksum ?? PetTestFixtures.crc(entry.payload),
                          UInt32((entry.compressed ?? entry.payload).count), entry.size ?? UInt32(entry.payload.count)] {
                bytes.appendLE32(value)
            }
            for value in [UInt16(name.count), UInt16(entry.extra.count), 0, 0, 0] { bytes.appendLE16(value) }
            bytes.appendLE32(entry.external)
            bytes.appendLE32(UInt32(locals[index]))
            bytes.append(name)
            bytes.append(entry.extra)
        }
        eocd = bytes.count
        bytes.appendLE32(0x0605_4B50)
        for value in [UInt16(0), 0, UInt16(entries.count), UInt16(entries.count)] { bytes.appendLE16(value) }
        bytes.appendLE32(UInt32(eocd - centralStart))
        bytes.appendLE32(UInt32(centralStart))
        bytes.appendLE16(0)
        data = bytes
        localOffsets = locals
        dataStarts = starts
        centralOffsets = centrals
    }
}

extension Data {
    mutating func appendLE16(_ value: UInt16) {
        append(contentsOf: [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)])
    }
    mutating func appendLE32(_ value: UInt32) {
        for shift in stride(from: 0, through: 24, by: 8) { append(UInt8(truncatingIfNeeded: value >> shift)) }
    }
    mutating func appendBE32(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { append(UInt8(truncatingIfNeeded: value >> shift)) }
    }
    mutating func putLE16(_ value: UInt16, at: Int) {
        var bytes = Data(); bytes.appendLE16(value); replaceSubrange(at..<(at + 2), with: bytes)
    }
    mutating func putLE32(_ value: UInt32, at: Int) {
        var bytes = Data(); bytes.appendLE32(value); replaceSubrange(at..<(at + 4), with: bytes)
    }
    func be32(_ at: Int) -> UInt32 {
        (0..<4).reduce(0) { ($0 << 8) | UInt32(self[at + $1]) }
    }
}

func petAssertError<E: Error & Equatable, T>(
    _ expected: E, file: StaticString = #filePath, line: UInt = #line, _ action: () throws -> T
) {
    XCTAssertThrowsError(try action(), file: file, line: line) {
        XCTAssertEqual($0 as? E, expected, file: file, line: line)
    }
}
