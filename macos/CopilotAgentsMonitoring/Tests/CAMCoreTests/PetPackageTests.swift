import Darwin
import Foundation
import ImageIO
import XCTest
@testable import CAMCore

final class PetPackageTests: XCTestCase {
    func testRootAndSingleFolderMetadataCanonicalizeV1AndV2WithoutSourceMetadata() throws {
        for version in PetAtlasVersion.allCases {
            for folder in ["", "synthetic/"] {
                let source = try PetTestFixtures.png(
                    height: version == .v1 ? 117 : 143, description: "PRIVATE_SOURCE_METADATA_SENTINEL"
                )
                let original = try XCTUnwrap(CGImageSourceCreateWithData(source as CFData, nil))
                let sourceProperties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(original, 0, nil))
                XCTAssertTrue(String(describing: sourceProperties).contains("PRIVATE_SOURCE_METADATA_SENTINEL"))
                let package = try PetPackageValidator.validate(zipData: PetTestZip([
                    .init(folder + "pet.json", try PetTestFixtures.metadata()),
                    .init(folder + "sheet.png", source),
                    .init("__MACOSX/pet.json", Data("ignored resource fork".utf8))
                ]).data, declaredVersion: version)
                XCTAssertEqual(package.displayName, "Synthetic Pet")
                XCTAssertEqual(package.atlasVersion, version)
                XCTAssertEqual(package.sourceWidth, 96)
                XCTAssertEqual(package.sourceHeight, version == .v1 ? 117 : 143)
                XCTAssertEqual(package.declaredLicense?.field, "license")
                XCTAssertEqual(package.declaredCredit?.field, "author")
                let sheet = try PetSpriteCanonicalizer.loadCanonical(package.canonicalPNG)
                XCTAssertEqual(sheet.image.width, 1536)
                XCTAssertEqual(sheet.image.height, version.canonicalHeight)
                let canonical = try XCTUnwrap(CGImageSourceCreateWithData(package.canonicalPNG as CFData, nil))
                XCTAssertEqual(CGImageSourceGetCount(canonical), 1)
                XCTAssertFalse(String(describing: CGImageSourceCopyPropertiesAtIndex(canonical, 0, nil))
                    .contains("PRIVATE_SOURCE_METADATA_SENTINEL"))
            }
        }
    }

    func testMetadataMissingAmbiguousMalformedMissingSheetAndTraversalAreRejected() throws {
        let cases: [([PetTestZip.Entry], PetPackageError)] = [
            ([.init("other.json")], .metadataMissing),
            ([.init("a/pet.json"), .init("b/pet.json")], .metadataAmbiguous),
            ([.init("pet.json", Data("[]".utf8))], .metadataInvalid("not a JSON object")),
            ([.init("pet.json", try PetTestFixtures.json(["spritesheetPath": "sheet.png"]))],
             .metadataInvalid("displayName is missing")),
            ([.init("pet.json", try PetTestFixtures.metadata())], .spritesheetMissing),
            ([.init("pet.json", try PetTestFixtures.metadata(sheet: "../sheet.png"))],
             .metadataInvalid("spritesheetPath is not a safe relative path")),
            ([.init("pet.json", try PetTestFixtures.metadata(sheet: "sheet.gif"))], .imageUnsupported)
        ]
        for (entries, expected) in cases {
            petAssertError(expected) { try PetPackageValidator.validate(zipData: PetTestZip(entries).data) }
        }
        var tooMany: [String: Any] = Dictionary(uniqueKeysWithValues: (0..<65).map { ("field-\($0)", 0) })
        tooMany["displayName"] = "Synthetic"
        petAssertError(PetPackageError.metadataInvalid("too many fields")) {
            try PetPackageValidator.parseMetadata(PetTestFixtures.json(tooMany))
        }
        petAssertError(PetPackageError.metadataInvalid("displayName is not a string")) {
            try PetPackageValidator.parseMetadata(PetTestFixtures.json(["displayName": 1, "spritesheetPath": "a.png"]))
        }
        let clean = try PetPackageValidator.parseMetadata(PetTestFixtures.json([
            "id": " fallback-id ", "spritesheetPath": "a.png",
            "description": String(repeating: "é", count: 500),
            "creator": "first\n credit", "credit": "not selected"
        ]))
        XCTAssertEqual(clean.displayName, "fallback-id")
        XCTAssertLessThanOrEqual(try XCTUnwrap(clean.description).utf8.count, 600)
        XCTAssertEqual(clean.credit?.field, "creator")
        XCTAssertFalse(try XCTUnwrap(clean.credit?.value).contains("\n"))
    }

    func testMetadataAndImageEntryBoundsUseSmallInjectedLimits() throws {
        let metadata = try PetTestFixtures.metadata()
        let image = try PetTestFixtures.png()
        let zip = PetTestZip([.init("pet.json", metadata), .init("sheet.png", image)]).data
        var limits = PetArchiveLimits()
        limits.maxMetadataBytes = metadata.count - 1
        petAssertError(PetPackageError.archive(.entryTooLarge)) {
            try PetPackageValidator.validate(zipData: zip, limits: limits)
        }
        limits = .standard; limits.maxImageBytes = image.count - 1
        petAssertError(PetPackageError.archive(.entryTooLarge)) {
            try PetPackageValidator.validate(zipData: zip, limits: limits)
        }
    }

    func testImageMagicAnimationGeometryVersionAndCanonicalStorageBounds() throws {
        let png = try PetTestFixtures.png()
        for ext in ["webp", "jpg", "gif"] {
            petAssertError(PetPackageError.imageUnsupported) {
                try PetSpriteCanonicalizer.canonicalize(png, fileExtension: ext, declaredVersion: nil, maxEncodedBytes: 1 << 20)
            }
        }
        petAssertError(PetPackageError.imageUnsupported) {
            try PetSpriteCanonicalizer.canonicalize(
                Data("RIFF\u{0}\u{0}\u{0}\u{0}WEBP".utf8),
                fileExtension: "webp", declaredVersion: nil, maxEncodedBytes: 100
            )
        }
        petAssertError(PetPackageError.imageAnimated) {
            try PetSpriteCanonicalizer.canonicalize(
                PetTestFixtures.animatedPNG(), fileExtension: "png", declaredVersion: nil, maxEncodedBytes: 1 << 20
            )
        }
        for (width, height) in [(95, 117), (1537, 1), (96, 118)] {
            petAssertError(PetPackageError.imageGeometry(width: width, height: height)) {
                try PetSpriteCanonicalizer.canonicalize(
                    PetTestFixtures.png(width: width, height: height), fileExtension: "png",
                    declaredVersion: nil, maxEncodedBytes: 1 << 20
                )
            }
        }
        petAssertError(PetPackageError.atlasVersionMismatch(declared: 2, detected: 1)) {
            try PetSpriteCanonicalizer.canonicalize(png, fileExtension: "png", declaredVersion: .v2, maxEncodedBytes: 1 << 20)
        }
        petAssertError(PetPackageError.imageTooLarge) {
            try PetSpriteCanonicalizer.canonicalize(png, fileExtension: "png", declaredVersion: nil, maxEncodedBytes: png.count - 1)
        }
        petAssertError(PetPackageError.imageGeometry(width: 96, height: 117)) {
            try PetSpriteCanonicalizer.loadCanonical(png)
        }
        petAssertError(PetPackageError.imageTooLarge) { try PetSpriteCanonicalizer.loadCanonical(png, maxEncodedBytes: 1) }
        XCTAssertThrowsError(try PetSpriteCanonicalizer.loadCanonical(png.prefix(30)))
        // Giant dimensions declared in a tiny PNG; no giant pixel fixture or decode.
        var giant = png
        var header = png.subdata(in: 16..<29)
        var widthAndHeight = Data()
        widthAndHeight.appendBE32(100_000); widthAndHeight.appendBE32(100_000)
        header.replaceSubrange(0..<8, with: widthAndHeight)
        giant.replaceSubrange(8..<33, with: PetTestFixtures.pngChunk("IHDR", header))
        XCTAssertThrowsError(try PetSpriteCanonicalizer.loadCanonical(giant))
    }

    func testAtlasTablesLoopTimingAndFrameCropBounds() throws {
        let states: [PetAnimationState] = [.idle, .runningRight, .runningLeft, .waving, .jumping, .failed, .waiting, .running, .review]
        let counts = [6, 8, 8, 4, 5, 8, 6, 6, 6]
        let durations = [1100, 1060, 1060, 700, 840, 1220, 1010, 820, 1030]
        XCTAssertEqual(Set(PetAnimationState.allCases), Set(states))
        for (row, state) in states.enumerated() {
            XCTAssertEqual(state.row, row)
            XCTAssertEqual(state.frameCount, counts[row])
            XCTAssertEqual(state.loopMilliseconds, durations[row])
            for elapsed in [-1.0, 0, .infinity, .nan] { XCTAssertEqual(state.frameIndex(elapsed: elapsed), 0) }
            let loop = Double(durations[row]) / 1_000
            XCTAssertEqual(state.frameIndex(elapsed: loop - 0.00001), counts[row] - 1)
            XCTAssertEqual(state.frameIndex(elapsed: loop + 0.00001), 0)
            XCTAssertEqual(state.frameIndex(elapsed: loop / Double(counts[row]) * 1.5), 1)
        }
        for version in PetAtlasVersion.allCases {
            XCTAssertEqual(PetAtlas.detect(width: 1536, height: version.canonicalHeight), version)
            let sheet = try PetSpriteCanonicalizer.loadCanonical(PetTestFixtures.package(version: version).canonicalPNG)
            XCTAssertNil(sheet.frame(row: -1, column: 0))
            XCTAssertNil(sheet.frame(row: version.rows, column: 0))
            XCTAssertNil(sheet.frame(row: 0, column: 8))
            XCTAssertNil(sheet.frame(row: 0, column: -1))
            for state in states {
                XCTAssertLessThan(state.row, 9, "Version 2's unverified extra rows must never animate")
                for index in [-1, 0, 99] {
                    let frame = try XCTUnwrap(sheet.frame(state, index: index))
                    XCTAssertEqual(frame.width, 192)
                    XCTAssertEqual(frame.height, 208)
                }
            }
        }
        for dimensions in [(0, 0), (1537, 1872), (96, 116), (96, 118)] {
            XCTAssertNil(PetAtlas.detect(width: dimensions.0, height: dimensions.1))
        }
    }

    func testLocalReadRefusesSymlinkDirectoryNonFileAndOversizedFile() throws {
        let home = try SyntheticHome(createRoots: false)
        let bytes = PetTestZip([.init("pet.json", Data("{}".utf8))]).data
        let file = try home.write("synthetic.zip", bytes)
        XCTAssertEqual(try PetPackageValidator.readArchiveFile(at: file), bytes)
        let link = home.path("link.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        for url in [link, home.url, URL(string: "https://invalid.example/synthetic.zip")!] {
            petAssertError(PetPackageError.fileUnreadable) { try PetPackageValidator.readArchiveFile(at: url) }
        }
        var limits = PetArchiveLimits(); limits.maxArchiveBytes = bytes.count - 1
        petAssertError(PetPackageError.archive(.archiveTooLarge)) {
            try PetPackageValidator.readArchiveFile(at: file, limits: limits)
        }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testOptionalAuthorizedLocalArchiveNormalizesV1WebPToPNGInMemoryOnly() throws {
        guard let path = ProcessInfo.processInfo.environment["WATCHER_PET_TEST_ZIP"] else {
            throw XCTSkip("Optional read-only local validation not opted in; no artwork fixture is required")
        }
        let url = URL(fileURLWithPath: path)
        let before = try FileManager.default.attributesOfItem(atPath: url.path)
        let data = try PetPackageValidator.readArchiveFile(at: url)
        let archive = try PetZipArchive(data: data)
        XCTAssertTrue(archive.entries.allSatisfy { $0.method == 8 }, "Raw ZIP DEFLATE compatibility")
        for entry in archive.entries { _ = try archive.extract(entry, maxBytes: PetArchiveLimits.standard.maxImageBytes) }
        let package = try PetPackageValidator.validate(zipData: data, declaredVersion: .v1)
        XCTAssertEqual(package.atlasVersion, .v1)
        XCTAssertTrue(PetSpriteCanonicalizer.isPNG(package.canonicalPNG))
        let sheet = try PetSpriteCanonicalizer.loadCanonical(package.canonicalPNG)
        XCTAssertEqual(sheet.image.width, 1536)
        XCTAssertEqual(sheet.image.height, 1872)
        let after = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(before[.size] as? NSNumber, after[.size] as? NSNumber)
        XCTAssertEqual(before[.modificationDate] as? Date, after[.modificationDate] as? Date)
        print("Optional local atlas: \(package.sourceWidth)x\(package.sourceHeight) -> 1536x1872 v1 PNG; memory only")
        // Never publish/store/copy the input or canonical pixels.
    }

    func testInvisibleOnlyLocalNameFallsBackOrRejectsAndOptionalFieldsAreFiltered() throws {
        let invisibleNames = [
            "", " \n\t ", "\u{200B}", "\u{2060}\u{FEFF}\u{00AD}", "\u{3164}", "\u{2800}",
            "\u{FE0F}", String(repeating: "\u{2060}", count: 40) + "Visible only beyond the name bound"
        ]
        for name in invisibleNames {
            var object: [String: Any] = [
                "displayName": name, "id": "Synthetic fallback", "spritesheetPath": "sheet.png",
                "description": "\u{200B}", "license": "\u{FE0F}",
                "author": "\u{2060}", "creator": "Synthetic visible creator"
            ]
            let metadata = try PetPackageValidator.parseMetadata(PetTestFixtures.json(object))
            XCTAssertEqual(metadata.displayName, "Synthetic fallback")
            XCTAssertNil(metadata.description)
            XCTAssertNil(metadata.license)
            XCTAssertEqual(metadata.credit, PetDeclaredText(field: "creator", value: "Synthetic visible creator"))
            object.removeValue(forKey: "id")
            petAssertError(PetPackageError.metadataInvalid("displayName is missing")) {
                try PetPackageValidator.parseMetadata(PetTestFixtures.json(object))
            }
            object["id"] = "\u{200B}\u{2060}"
            petAssertError(PetPackageError.metadataInvalid("displayName is missing")) {
                try PetPackageValidator.parseMetadata(PetTestFixtures.json(object))
            }
        }
        let visibleJoinedName = "Synthetic 👩‍💻"
        let visible = try PetPackageValidator.parseMetadata(PetTestFixtures.json([
            "displayName": visibleJoinedName, "spritesheetPath": "sheet.png"
        ]))
        XCTAssertEqual(visible.displayName, visibleJoinedName, "Meaningful Unicode joiners must not be stripped")
    }

    func testIdentifierFallbackUsesNameByteBoundAndPublishesWithoutLosingIdentifier() async throws {
        let image = try PetTestFixtures.png()
        for (identifier, expectedName) in [(String(repeating: "x", count: 130), String(repeating: "x", count: 120)),
                                           (String(repeating: "é", count: 65), String(repeating: "é", count: 60))] {
            for name in [nil as String?, "\u{200B}"] {
                var object: [String: Any] = ["id": identifier, "spritesheetPath": "sheet.png"]
                if let name { object["displayName"] = name }
                let package = try PetPackageValidator.validate(zipData: PetTestZip([
                    .init("pet.json", try PetTestFixtures.json(object)), .init("sheet.png", image)
                ]).data)
                XCTAssertEqual(package.displayName, expectedName)
                XCTAssertEqual(package.displayName.utf8.count, 120)
                XCTAssertEqual(package.packageIdentifier?.utf8.count, 128)
                let store = PetLibraryStore(location: .inMemory)
                let record = try await store.publish(package, source: .localArchive, usageConfirmedAt: Date(), select: true)
                let snapshot = await store.snapshot
                XCTAssertEqual(snapshot.status, .memoryOnly)
                XCTAssertEqual(snapshot.selectedID, record.id)
                XCTAssertEqual(record.displayName, expectedName)
                XCTAssertEqual(record.packageIdentifier, package.packageIdentifier)
            }
        }
    }

    func testFallbackIsRejectedWhenOnlyIdentifierBytesBeyondNameBoundAreVisible() throws {
        let identifier = String(repeating: "\u{2060}", count: 40) + "Visible"
        XCTAssertEqual(identifier.utf8.count, 127)
        XCTAssertTrue(TextSanitizer.hasVisibleContent(identifier))
        XCTAssertFalse(PetText.clean(identifier, maxBytes: 128).isEmpty)
        XCTAssertEqual(PetText.clean(identifier, maxBytes: 120), "")
        for name in [NSNull() as Any, "\u{200B}"] {
            petAssertError(PetPackageError.metadataInvalid("displayName is missing")) {
                try PetPackageValidator.parseMetadata(PetTestFixtures.json([
                    "id": identifier, "displayName": name, "spritesheetPath": "sheet.png"
                ]))
            }
        }
    }
}
