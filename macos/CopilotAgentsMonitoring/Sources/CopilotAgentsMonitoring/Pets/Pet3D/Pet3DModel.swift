import CoreGraphics
import Foundation
import QuartzCore

// Pure, Foundation/CoreGraphics-only pieces of the experimental 3D pet:
// lifecycle state, failure reasons, page-message validation, the silhouette
// hit test, placement clamping and the transparency verdict. No AppKit or
// WebKit, so each can be checked headlessly.

/// The only species identifiers the local page accepts from the app.
enum Pet3DSpecies: String, CaseIterable, Hashable, Sendable {
    case cat
    case dog
    case wolf
    case tiger
    case dragon
    case spider
    case owl

    var label: String {
        switch self {
        case .cat: return "Cat"
        case .dog: return "Dog"
        case .wolf: return "Wolf"
        case .tiger: return "Tiger"
        case .dragon: return "Dragon"
        case .spider: return "Spider"
        case .owl: return "Owl"
        }
    }

    /// Species with painted 2.5D assets use that renderer (and a wider
    /// panel to stroll in); the others use the procedural 3D renderer. Keep
    /// in sync with `PET25D_SPECIES` in `Resources/Pet3D/pet-boot.js`.
    var rendersPainted: Bool {
        self == .cat || self == .dog
    }
}

/// Why the 3D pet is not shown. Each case is isolated to the 3D pet: the
/// 2D pets, the collector and the rest of the app are unaffected.
enum Pet3DFailure: Error, Equatable, Sendable, CaseIterable {
    /// The app's bundled 3D resources were not found.
    case resourcesMissing
    /// A bundled resource is not a plain file, is too large or fails its pinned hash.
    case resourcesInvalid
    /// No ready page (and transparency check) within the load bound.
    case loadTimedOut
    /// The page reported a script or content-security error, or a navigation failed.
    case pageError
    /// WebGL is missing, has no alpha channel, or its context was lost.
    case renderingUnavailable
    /// The web content process ended.
    case contentProcessEnded
    /// The page rendered, but its background is not transparent (the window
    /// is never revealed in that case).
    case transparencyUnavailable
    /// The transparency check could not run, so the window stays hidden.
    case transparencyUnverified
    /// No display to place the window on.
    case noDisplay

    /// English source text; views translate it with `L`.
    var message: String {
        switch self {
        case .resourcesMissing:
            return "The 3D pet's files are missing from this copy of the app."
        case .resourcesInvalid:
            return "The 3D pet's files failed their integrity check."
        case .loadTimedOut:
            return "The 3D pet took too long to load."
        case .pageError:
            return "The 3D pet stopped after an internal page error."
        case .renderingUnavailable:
            return "3D drawing (WebGL with transparency) is not available."
        case .contentProcessEnded:
            return "The 3D pet's web process stopped."
        case .transparencyUnavailable:
            return "macOS did not give the 3D pet a transparent background, so it stayed hidden instead of covering the screen with a box."
        case .transparencyUnverified:
            return "The 3D pet's transparent background could not be checked, so it stayed hidden."
        case .noDisplay:
            return "No display is available for the 3D pet."
        }
    }
}

/// Session-only lifecycle of the one experimental 3D pet window.
enum Pet3DState: Equatable, Sendable {
    case hidden
    case loading
    case shown
    case failed(Pet3DFailure)

    /// True while the user wants it shown (loading or shown).
    var isRequested: Bool {
        switch self {
        case .loading, .shown: return true
        case .hidden, .failed: return false
        }
    }

    var failure: Pet3DFailure? {
        if case .failed(let failure) = self { return failure }
        return nil
    }
}

// MARK: - Page messages

/// One screen-space hit circle in web-view CSS points (page zoom 1),
/// origin top-left: the projection of one 3D collider sphere.
struct Pet3DHitCircle: Equatable, Sendable {
    let x: Double
    let y: Double
    let r: Double

    func contains(_ point: CGPoint) -> Bool {
        let dx = Double(point.x) - x
        let dy = Double(point.y) - y
        return dx * dx + dy * dy <= r * r
    }
}

/// Latest validated silhouette, stamped with the native receipt time so
/// stale geometry can be refused.
struct Pet3DHitGeometry: Equatable, Sendable {
    let sequence: Int
    let viewSize: CGSize
    let circles: [Pet3DHitCircle]
    let receivedAt: CFTimeInterval
}

struct Pet3DReadyInfo: Equatable, Sendable {
    let alpha: Bool
    let viewSize: CGSize
    let colliders: Int
}

/// The only page → native messages the host acts on.
enum Pet3DMessage: Equatable, Sendable {
    case ready(Pet3DReadyInfo)
    case hit(Pet3DHitGeometry)
    /// Script error, unhandled rejection or CSP violation (content ignored).
    case pageError
    case contextLost
}

/// Why a page message was dropped (never logged with page content).
enum Pet3DMessageRejection: Error, Equatable, Sendable {
    case notADictionary
    case tooManyKeys
    case unknownType
    case malformed(String)
}

/// Validates untrusted script-message bodies. Bounded: small dictionaries,
/// a fixed type allowlist, finite numbers in range, at most `maxCircles`
/// circles. Anything else is rejected (fail closed: click-through).
enum Pet3DMessageParser {
    static let maxKeys = 8
    static let maxCircles = 64
    static let maxDimension = 4096.0
    static let maxSequence = 1_000_000_000

    static func parse(_ body: Any, now: CFTimeInterval) -> Result<Pet3DMessage, Pet3DMessageRejection> {
        guard let dictionary = body as? [String: Any] else { return .failure(.notADictionary) }
        guard dictionary.count <= maxKeys else { return .failure(.tooManyKeys) }
        guard let type = dictionary["type"] as? String, type.utf8.count <= 16 else { return .failure(.unknownType) }
        switch type {
        case "hit": return parseHit(dictionary, now: now).map(Pet3DMessage.hit)
        case "ready": return parseReady(dictionary).map(Pet3DMessage.ready)
        case "error", "csp": return .success(.pageError)
        case "context":
            guard let value = dictionary["state"] as? String, value == "lost" else { return .failure(.malformed("context")) }
            return .success(.contextLost)
        default: return .failure(.unknownType)
        }
    }

    private static func parseReady(_ body: [String: Any]) -> Result<Pet3DReadyInfo, Pet3DMessageRejection> {
        guard let alpha = boolean(body["alpha"]) else { return .failure(.malformed("alpha")) }
        guard let w = number(body["w"]), let h = number(body["h"]), w > 0, h > 0, w <= maxDimension, h <= maxDimension
        else { return .failure(.malformed("viewport")) }
        guard let colliders = number(body["colliders"]), colliders >= 1, colliders <= Double(maxCircles),
              colliders == colliders.rounded()
        else { return .failure(.malformed("colliders")) }
        return .success(Pet3DReadyInfo(alpha: alpha, viewSize: CGSize(width: w, height: h), colliders: Int(colliders)))
    }

    private static func parseHit(_ body: [String: Any], now: CFTimeInterval) -> Result<Pet3DHitGeometry, Pet3DMessageRejection> {
        guard let seq = number(body["seq"]), seq >= 0, seq <= Double(maxSequence), seq == seq.rounded()
        else { return .failure(.malformed("seq")) }
        guard let w = number(body["w"]), let h = number(body["h"]), w > 0, h > 0, w <= maxDimension, h <= maxDimension
        else { return .failure(.malformed("viewport")) }
        guard let raw = body["c"] as? [Any], raw.count % 3 == 0, raw.count / 3 <= maxCircles
        else { return .failure(.malformed("circles")) }
        var circles: [Pet3DHitCircle] = []
        circles.reserveCapacity(raw.count / 3)
        var index = 0
        while index < raw.count {
            guard let x = number(raw[index]), let y = number(raw[index + 1]), let r = number(raw[index + 2]),
                  r > 0, r <= maxDimension, abs(x) <= maxDimension * 2, abs(y) <= maxDimension * 2
            else { return .failure(.malformed("circle")) }
            circles.append(Pet3DHitCircle(x: x, y: y, r: r))
            index += 3
        }
        return .success(Pet3DHitGeometry(
            sequence: Int(seq), viewSize: CGSize(width: w, height: h), circles: circles, receivedAt: now
        ))
    }

    /// A finite JS number (never a boolean bridged to NSNumber).
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    /// A JS boolean only (never a number).
    static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

// MARK: - Hit test

/// Why a point is (not) routed to the pet. Only `.hit` captures input.
enum Pet3DHitDecision: Equatable, Sendable {
    case hit
    case miss
    case outsideView
    case noGeometry
    case stale
    case sizeMismatch
    case unavailable

    var isHit: Bool { self == .hit }
}

enum Pet3DHitTester {
    /// Geometry older than this is refused (page hung or paused).
    static let maxGeometryAge: CFTimeInterval = 0.25

    /// Screen point (AppKit global, bottom-left origin) → web CSS point
    /// (top-left origin) for a web view filling a panel at `panelFrame`.
    static func cssPoint(screenPoint: CGPoint, panelFrame: CGRect) -> CGPoint {
        CGPoint(x: screenPoint.x - panelFrame.minX, y: panelFrame.maxY - screenPoint.y)
    }

    /// Fresh, size-matched geometry is required for a hit.
    static func decide(
        point: CGPoint, viewSize: CGSize, geometry: Pet3DHitGeometry?, now: CFTimeInterval,
        maxAge: CFTimeInterval = maxGeometryAge
    ) -> Pet3DHitDecision {
        guard point.x >= 0, point.y >= 0, point.x < viewSize.width, point.y < viewSize.height else { return .outsideView }
        guard let geometry else { return .noGeometry }
        let age = now - geometry.receivedAt
        guard age >= 0, age <= maxAge else { return .stale }
        guard abs(geometry.viewSize.width - viewSize.width) <= 1, abs(geometry.viewSize.height - viewSize.height) <= 1
        else { return .sizeMismatch }
        return geometry.circles.contains { $0.contains(point) } ? .hit : .miss
    }
}

// MARK: - Placement

enum Pet3DPlacement {
    /// Fixed panel size (points) of a procedural 3D pet; the pet is drawn inside it.
    static let panelSize = CGSize(width: 240, height: 200)
    /// Wider panel of a painted 2.5D pet, which strolls inside it.
    static let paintedPanelSize = CGSize(width: 420, height: 220)
    static let margin: CGFloat = 24

    static func panelSize(for species: Pet3DSpecies) -> CGSize {
        species.rendersPainted ? paintedPanelSize : panelSize
    }

    /// Bottom-left of the visible frame (the 2D desktop pet defaults to the
    /// bottom-right, so the two do not start on top of each other).
    static func defaultOrigin(size: CGSize = panelSize, visibleFrame: CGRect) -> CGPoint {
        clampedOrigin(
            CGPoint(x: visibleFrame.minX + margin, y: visibleFrame.minY + margin),
            size: size, visibleFrame: visibleFrame
        )
    }

    /// Keeps the whole panel inside `visibleFrame`. A frame smaller than the
    /// panel pins it to the frame's left/top edge. Non-finite input → top-left.
    static func clampedOrigin(_ proposed: CGPoint, size: CGSize, visibleFrame: CGRect) -> CGPoint {
        let topY = visibleFrame.maxY - size.height
        guard proposed.x.isFinite, proposed.y.isFinite else { return CGPoint(x: visibleFrame.minX, y: topY) }
        let maxX = max(visibleFrame.minX, visibleFrame.maxX - size.width)
        let minY = min(visibleFrame.minY, topY)
        return CGPoint(
            x: min(max(proposed.x, visibleFrame.minX), maxX),
            y: min(max(proposed.y, minY), topY)
        )
    }

    /// The visible frame of the display that should hold a panel at `frame`:
    /// the one containing its centre, else the one containing
    /// `fallbackPoint`, else the first one. Nil only without displays.
    static func visibleFrame(
        for frame: CGRect, displays: [(frame: CGRect, visibleFrame: CGRect)], fallbackPoint: CGPoint? = nil
    ) -> CGRect? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let display = displays.first(where: { $0.frame.contains(center) }) { return display.visibleFrame }
        if let fallbackPoint, let display = displays.first(where: { $0.frame.contains(fallbackPoint) }) {
            return display.visibleFrame
        }
        return displays.first?.visibleFrame
    }
}

// MARK: - Transparency verdict

/// Decides from a rendered snapshot whether the web view's background is
/// actually transparent. The window is revealed only on `.transparent`.
enum Pet3DTransparencyProbe {
    enum Verdict: Equatable, Sendable {
        case transparent
        case opaque
        case unknown
    }

    /// Alpha at or below this counts as transparent (premultiplied RGBA8).
    static let maxTransparentAlpha: UInt8 = 8
    /// Corner inset in pixels (the pet and its shadow are drawn far from the corners).
    static let cornerInset = 4

    /// Four corner sample points, or none for an image too small to sample.
    static func samplePoints(width: Int, height: Int) -> [(x: Int, y: Int)] {
        guard width > cornerInset * 2, height > cornerInset * 2 else { return [] }
        let left = cornerInset, right = width - 1 - cornerInset
        let top = cornerInset, bottom = height - 1 - cornerInset
        return [(left, top), (right, top), (left, bottom), (right, bottom)]
    }

    static func verdict(alphas: [UInt8]) -> Verdict {
        guard !alphas.isEmpty else { return .unknown }
        return alphas.allSatisfy { $0 <= maxTransparentAlpha } ? .transparent : .opaque
    }

    /// Alpha values at the sample points, read by redrawing `image` into a
    /// premultiplied RGBA8 bitmap of the same pixel size. Nil if that fails.
    static func alphas(of image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        let points = samplePoints(width: width, height: height)
        guard !points.isEmpty, width <= 16384, height <= 16384 else { return nil }
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        // The four corners are symmetric, so the bitmap's row order does not matter.
        return points.map { pixels[$0.y * bytesPerRow + $0.x * 4 + 3] }
    }
}
