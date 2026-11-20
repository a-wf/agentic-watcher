import CoreGraphics
import Foundation
import ImageIO

/// Why a pet package (or a stored spritesheet) was refused.
public enum PetPackageError: Error, Sendable, Equatable {
    case fileUnreadable
    case archive(PetArchiveError)
    case metadataMissing
    case metadataAmbiguous
    case metadataInvalid(String)
    case spritesheetMissing
    case imageUnsupported
    case imageAnimated
    case imageTooLarge
    case imageGeometry(width: Int, height: Int)
    case atlasVersionMismatch(declared: Int, detected: Int)
    case imageDecodeFailed

    public var message: String {
        switch self {
        case .fileUnreadable: return "The file could not be read. Choose a regular ZIP file (not a link or folder)."
        case .archive(let error): return error.message
        case .metadataMissing: return "The ZIP archive has no pet.json."
        case .metadataAmbiguous: return "The ZIP archive has more than one candidate pet.json."
        case .metadataInvalid(let what): return "pet.json is not valid: \(what)."
        case .spritesheetMissing: return "The spritesheet named in pet.json is not in the ZIP archive."
        case .imageUnsupported: return "The spritesheet must be a static PNG or WebP image."
        case .imageAnimated: return "Animated images are not supported as spritesheets."
        case .imageTooLarge: return "The spritesheet image is larger than allowed."
        case .imageGeometry(let width, let height):
            return "The spritesheet is \(width)x\(height); expected a Petdex atlas of 8 columns of 192x208 cells (1536x1872 or 1536x2288)."
        case .atlasVersionMismatch(let declared, let detected):
            return "The spritesheet is a version \(detected) atlas but version \(declared) was declared."
        case .imageDecodeFailed: return "The spritesheet image could not be decoded."
        }
    }
}

/// Optional attribution text exactly as found in `pet.json` (unverified).
public struct PetDeclaredText: Sendable, Equatable, Codable {
    /// The pet.json key the value came from.
    public let field: String
    public let value: String

    public init(field: String, value: String) {
        self.field = field
        self.value = value
    }
}

/// A fully validated, canonicalized pet ready to publish. Holds no path
/// or reference to the original file or URL.
public struct ValidatedPetPackage: Sendable, Equatable {
    public let displayName: String
    public let description: String?
    /// `pet.json` `id`, display only (the library uses its own IDs).
    public let packageIdentifier: String?
    /// `pet.json` `license`, if present: unverified, never treated as a grant.
    public let declaredLicense: PetDeclaredText?
    /// First of `pet.json` `author` / `creator` / `credit`, if present.
    public let declaredCredit: PetDeclaredText?
    public let atlasVersion: PetAtlasVersion
    /// Source image size before normalization.
    public let sourceWidth: Int
    public let sourceHeight: Int
    /// Canonical PNG (sRGB RGBA, `atlasVersion` canonical size) re-encoded
    /// by ImageIO; no source metadata is kept.
    public let canonicalPNG: Data
}

/// Validation of a pet ZIP: bounded archive structure (`PetZipArchive`),
/// bounded `pet.json`, and a static PNG/WebP spritesheet canonicalized via
/// ImageIO with a pixel cap checked before the full decode. Pure: reads
/// only the given bytes and writes nothing.
public enum PetPackageValidator {
    public static let metadataFileName = "pet.json"
    static let maxDisplayNameBytes = 120
    static let maxDescriptionBytes = 600
    static let maxIdentifierBytes = 128
    static let maxAttributionBytes = 160
    static let maxMetadataKeys = 64
    static let creditFields = ["author", "creator", "credit"]

    /// Reads a user-chosen ZIP: regular file only (the final component may
    /// not be a symbolic link), at most `maxArchiveBytes`, read with a hard
    /// bound regardless of the reported size. The path is used for this
    /// read only and never stored.
    public static func readArchiveFile(at url: URL, limits: PetArchiveLimits = .standard) throws -> Data {
        guard url.isFileURL else { throw PetPackageError.fileUnreadable }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw PetPackageError.fileUnreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            throw PetPackageError.fileUnreadable
        }
        guard info.st_size <= Int64(limits.maxArchiveBytes) else { throw PetPackageError.archive(.archiveTooLarge) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw PetPackageError.fileUnreadable
            }
            if count == 0 { break }
            guard data.count + count <= limits.maxArchiveBytes else { throw PetPackageError.archive(.archiveTooLarge) }
            data.append(buffer, count: count)
        }
        return data
    }

    public static func validate(
        zipData: Data, declaredVersion: PetAtlasVersion? = nil, limits: PetArchiveLimits = .standard
    ) throws -> ValidatedPetPackage {
        let archive: PetZipArchive
        do {
            archive = try PetZipArchive(data: zipData, limits: limits)
        } catch let error as PetArchiveError {
            throw PetPackageError.archive(error)
        }

        // pet.json at the root, else exactly one inside a single top-level
        // folder. macOS resource-fork folders are ignored.
        let candidates = archive.entries.filter {
            !$0.isDirectory && $0.components.last == metadataFileName && $0.components.first != "__MACOSX"
        }
        let metadataEntry: PetArchiveEntry
        if let root = candidates.first(where: { $0.components.count == 1 }) {
            metadataEntry = root
        } else {
            let nested = candidates.filter { $0.components.count == 2 }
            guard !nested.isEmpty else { throw PetPackageError.metadataMissing }
            guard nested.count == 1 else { throw PetPackageError.metadataAmbiguous }
            metadataEntry = nested[0]
        }
        let metadataData: Data
        do {
            metadataData = try archive.extract(metadataEntry, maxBytes: limits.maxMetadataBytes)
        } catch let error as PetArchiveError {
            throw PetPackageError.archive(error)
        }
        let metadata = try parseMetadata(metadataData, limits: limits)

        let base = Array(metadataEntry.components.dropLast())
        let sheetComponents: [String]
        do {
            let normalized = try PetZipArchive.normalize(metadata.spritesheetPath, limits: limits)
            guard !normalized.isDirectory else { throw PetArchiveError.unsafePath }
            sheetComponents = normalized.components
        } catch {
            throw PetPackageError.metadataInvalid("spritesheetPath is not a safe relative path")
        }
        let sheetPath = (base + sheetComponents).joined(separator: "/")
        guard let sheetEntry = archive.file(at: sheetPath) else { throw PetPackageError.spritesheetMissing }
        let imageData: Data
        do {
            imageData = try archive.extract(sheetEntry, maxBytes: limits.maxImageBytes)
        } catch let error as PetArchiveError {
            throw PetPackageError.archive(error)
        }
        let image = try PetSpriteCanonicalizer.canonicalize(
            imageData, fileExtension: sheetComponents.last.map { ($0 as NSString).pathExtension } ?? "",
            declaredVersion: declaredVersion, maxEncodedBytes: limits.maxImageBytes
        )
        return ValidatedPetPackage(
            displayName: metadata.displayName, description: metadata.description,
            packageIdentifier: metadata.identifier, declaredLicense: metadata.license,
            declaredCredit: metadata.credit, atlasVersion: image.version,
            sourceWidth: image.sourceWidth, sourceHeight: image.sourceHeight, canonicalPNG: image.png
        )
    }

    struct Metadata: Equatable {
        var displayName: String
        var description: String?
        var identifier: String?
        var spritesheetPath: String
        var license: PetDeclaredText?
        var credit: PetDeclaredText?
    }

    static func parseMetadata(_ data: Data, limits: PetArchiveLimits = .standard) throws -> Metadata {
        guard data.count <= limits.maxMetadataBytes else { throw PetPackageError.metadataInvalid("too large") }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw PetPackageError.metadataInvalid("not a JSON object")
        }
        guard object.count <= maxMetadataKeys else { throw PetPackageError.metadataInvalid("too many fields") }
        func text(_ key: String, maxBytes: Int) throws -> String? {
            guard let value = object[key], !(value is NSNull) else { return nil }
            guard let raw = value as? String else { throw PetPackageError.metadataInvalid("\(key) is not a string") }
            let cleaned = PetText.clean(raw, maxBytes: maxBytes)
            return cleaned.isEmpty ? nil : cleaned
        }
        let identifier = try text("id", maxBytes: maxIdentifierBytes)
        // Fallback: the `id`, cleaned to the same byte limit as a display
        // name and only if something visible remains; otherwise rejected.
        guard let displayName = try text("displayName", maxBytes: maxDisplayNameBytes)
            ?? text("id", maxBytes: maxDisplayNameBytes) else {
            // Same case as an absent name (no visible name is available).
            throw PetPackageError.metadataInvalid("displayName is missing")
        }
        guard let rawSheet = object["spritesheetPath"] as? String, !rawSheet.isEmpty,
              rawSheet.utf8.count <= limits.maxNameBytes else {
            throw PetPackageError.metadataInvalid("spritesheetPath is missing")
        }
        let ext = (rawSheet as NSString).pathExtension.lowercased()
        guard ext == "png" || ext == "webp" else { throw PetPackageError.imageUnsupported }
        let license = try text("license", maxBytes: maxAttributionBytes).map { PetDeclaredText(field: "license", value: $0) }
        var credit: PetDeclaredText?
        for field in creditFields {
            if let value = try text(field, maxBytes: maxAttributionBytes) {
                credit = PetDeclaredText(field: field, value: value)
                break
            }
        }
        return Metadata(
            displayName: displayName,
            description: try text("description", maxBytes: maxDescriptionBytes),
            identifier: identifier, spritesheetPath: rawSheet, license: license, credit: credit
        )
    }
}

/// Single-line, control/bidi-free, byte-bounded display text. Empty when
/// nothing visible remains after truncation (callers then use a visible
/// fallback or reject).
enum PetText {
    static func clean(_ raw: String, maxBytes: Int) -> String {
        let single = TextSanitizer.singleLine(raw)
        let collapsed = single.split(whereSeparator: { $0 == " " }).joined(separator: " ")
        let bounded = TextSanitizer.truncate(collapsed, maxBytes: maxBytes).text
        return TextSanitizer.hasVisibleContent(bounded) ? bounded : ""
    }
}

/// Decoded canonical atlas. `CGImage` is immutable and thread-safe.
public struct PetSpriteSheet: @unchecked Sendable {
    public let image: CGImage
    public let version: PetAtlasVersion

    /// One canonical cell (shares the sheet's backing store). `nil` for
    /// an out-of-range row/column.
    public func frame(row: Int, column: Int) -> CGImage? {
        guard row >= 0, row < version.rows, column >= 0, column < PetAtlas.columns else { return nil }
        return image.cropping(to: CGRect(
            x: column * PetAtlas.cellWidth, y: row * PetAtlas.cellHeight,
            width: PetAtlas.cellWidth, height: PetAtlas.cellHeight
        ))
    }

    public func frame(_ state: PetAnimationState, index: Int) -> CGImage? {
        frame(row: state.row, column: min(max(index, 0), state.frameCount - 1))
    }
}

/// ImageIO canonicalization of an untrusted PNG/WebP spritesheet.
public enum PetSpriteCanonicalizer {
    static let pngType = "public.png"
    static let webpType = "org.webmproject.webp"

    struct Result {
        let png: Data
        let version: PetAtlasVersion
        let sourceWidth: Int
        let sourceHeight: Int
    }

    /// Magic bytes must match the extension and the ImageIO type; exactly
    /// one image (no animation); pixel size from properties (no decode)
    /// must be a Petdex atlas within `PetAtlas.maxSourcePixels`; only then
    /// is it decoded, drawn into a canonical sRGB RGBA context (nearest
    /// neighbour when downscaled sources are normalized) and re-encoded as
    /// PNG.
    static func canonicalize(
        _ data: Data, fileExtension: String, declaredVersion: PetAtlasVersion?, maxEncodedBytes: Int
    ) throws -> Result {
        guard data.count <= maxEncodedBytes else { throw PetPackageError.imageTooLarge }
        let ext = fileExtension.lowercased()
        let expectedType: String
        if ext == "png", isPNG(data) {
            expectedType = pngType
        } else if ext == "webp", isWebP(data) {
            expectedType = webpType
        } else {
            throw PetPackageError.imageUnsupported
        }
        let decoded = try decode(data, expectedType: expectedType, declaredVersion: declaredVersion)
        let png = try encodePNG(decoded.image)
        guard png.count <= maxEncodedBytes else { throw PetPackageError.imageTooLarge }
        return Result(png: png, version: decoded.version, sourceWidth: decoded.sourceWidth, sourceHeight: decoded.sourceHeight)
    }

    /// Stored library sheet: our own canonical PNG, exact canonical size.
    public static func loadCanonical(_ data: Data, maxEncodedBytes: Int = PetArchiveLimits.standard.maxImageBytes) throws -> PetSpriteSheet {
        guard data.count <= maxEncodedBytes else { throw PetPackageError.imageTooLarge }
        guard isPNG(data) else { throw PetPackageError.imageUnsupported }
        let decoded = try decode(data, expectedType: pngType, declaredVersion: nil)
        guard decoded.sourceWidth == decoded.version.canonicalWidth,
              decoded.sourceHeight == decoded.version.canonicalHeight else {
            throw PetPackageError.imageGeometry(width: decoded.sourceWidth, height: decoded.sourceHeight)
        }
        return PetSpriteSheet(image: decoded.image, version: decoded.version)
    }

    private struct Decoded {
        let image: CGImage
        let version: PetAtlasVersion
        let sourceWidth: Int
        let sourceHeight: Int
    }

    private static func decode(_ data: Data, expectedType: String, declaredVersion: PetAtlasVersion?) throws -> Decoded {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceTypeIdentifierHint: expectedType as CFString
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source).map({ $0 as String }), type == expectedType else {
            throw PetPackageError.imageUnsupported
        }
        let count = CGImageSourceGetCount(source)
        guard count >= 1 else { throw PetPackageError.imageDecodeFailed }
        guard count == 1 else { throw PetPackageError.imageAnimated }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else {
            throw PetPackageError.imageDecodeFailed
        }
        guard width <= PetAtlas.columns * PetAtlas.cellWidth, height <= PetAtlasVersion.v2.canonicalHeight,
              width * height <= PetAtlas.maxSourcePixels else {
            throw PetPackageError.imageGeometry(width: width, height: height)
        }
        guard let version = PetAtlas.detect(width: width, height: height) else {
            throw PetPackageError.imageGeometry(width: width, height: height)
        }
        if let declaredVersion, declaredVersion != version {
            throw PetPackageError.atlasVersionMismatch(declared: declaredVersion.rawValue, detected: version.rawValue)
        }
        let decodeOptions: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let raw = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary),
              raw.width == width, raw.height == height else {
            throw PetPackageError.imageDecodeFailed
        }
        let canonicalWidth = version.canonicalWidth
        let canonicalHeight = version.canonicalHeight
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: canonicalWidth, height: canonicalHeight, bitsPerComponent: 8,
                  bytesPerRow: canonicalWidth * 4, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw PetPackageError.imageDecodeFailed
        }
        context.interpolationQuality = .none
        context.clear(CGRect(x: 0, y: 0, width: canonicalWidth, height: canonicalHeight))
        context.draw(raw, in: CGRect(x: 0, y: 0, width: canonicalWidth, height: canonicalHeight))
        guard let image = context.makeImage() else { throw PetPackageError.imageDecodeFailed }
        return Decoded(image: image, version: version, sourceWidth: width, sourceHeight: height)
    }

    private static func encodePNG(_ image: CGImage) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, pngType as CFString, 1, nil) else {
            throw PetPackageError.imageDecodeFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw PetPackageError.imageDecodeFailed }
        return output as Data
    }

    static func isPNG(_ data: Data) -> Bool {
        data.count >= 8 && data.prefix(8).elementsEqual([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }

    static func isWebP(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let bytes = [UInt8](data.prefix(12))
        return bytes[0..<4].elementsEqual(Array("RIFF".utf8)) && bytes[8..<12].elementsEqual(Array("WEBP".utf8))
    }
}
