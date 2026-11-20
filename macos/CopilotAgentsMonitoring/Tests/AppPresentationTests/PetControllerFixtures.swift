import CoreGraphics
import Darwin
import Foundation
import ImageIO
import XCTest
import CAMCore

// Independent test-target support: two tiny generated files in a stored ZIP.
// No artwork, source logs, new target/dependency, or production fixture helper.
enum PetControllerFixtures {
    static let pageURL = URL(string: "https://petdex.dev/pets/synthetic-pet")!
    static let packageName = "Synthetic package name"
    static let manifestName = "Synthetic manifest name"
    static let generatedAt = "2026-11-20T12:00:00Z"

    static func temporaryRoot() throws -> URL {
        guard let physical = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { free(physical) }
        let root = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
            .appendingPathComponent("PetControllerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return root
    }

    static func manifest() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "v": 2, "generatedAt": generatedAt, "assetBase": "https://assets.petdex.dev",
            "fields": ["slug", "displayName", "kind", "submittedBy", "spritesheet", "petJson", "zip", "spriteVersionNumber"],
            "pets": [
                ["synthetic-pet", manifestName, "synthetic-kind", "Synthetic manifest submitter",
                 "unused.png", "unused.json", "pets/synthetic/synthetic.zip", 1],
                ["other-pet", "Other unselected pet", NSNull(), NSNull(),
                 "unused.png", "unused.json", "pets/other/unselected.zip", 1]
            ]
        ], options: [.sortedKeys])
    }

    static func zip() throws -> Data {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 96, height: 117, bitsPerComponent: 8, bytesPerRow: 96 * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: 96, height: 117))
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png as CFMutableData, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        guard CGImageDestinationFinalize(destination) else { throw PetPackageError.imageDecodeFailed }
        let metadata = try JSONSerialization.data(withJSONObject: [
            "id": "synthetic-pet-package", "displayName": packageName, "spritesheetPath": "sheet.png",
            "license": "Synthetic unverified license", "author": "Synthetic package author"
        ], options: [.sortedKeys])
        var local = Data(), central = Data()
        for (path, payload) in [("pet.json", metadata), ("sheet.png", png as Data)] {
            let offset = UInt32(local.count), name = Data(path.utf8), size = UInt32(payload.count)
            let crc = PetCRC32.checksum(payload)
            le(UInt32(0x0403_4B50), to: &local)
            for field in [UInt16(20), 0x0800, 0, 0, 0] { le(field, to: &local) }
            for field in [crc, size, size] { le(field, to: &local) }
            le(UInt16(name.count), to: &local); le(UInt16(0), to: &local)
            local.append(name); local.append(payload)

            le(UInt32(0x0201_4B50), to: &central)
            for field in [UInt16(20), 20, 0x0800, 0, 0, 0] { le(field, to: &central) }
            for field in [crc, size, size] { le(field, to: &central) }
            for field in [UInt16(name.count), 0, 0, 0, 0] { le(field, to: &central) }
            le(UInt32(0), to: &central); le(offset, to: &central); central.append(name)
        }
        let centralOffset = UInt32(local.count)
        local.append(central)
        le(UInt32(0x0605_4B50), to: &local)
        for field in [UInt16(0), 0, 2, 2] { le(field, to: &local) }
        le(UInt32(central.count), to: &local); le(centralOffset, to: &local); le(UInt16(0), to: &local)
        return local
    }

    private static func le<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}
