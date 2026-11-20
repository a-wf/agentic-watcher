import CAMCore
import CoreGraphics
import Foundation

/// Coarse, bounded opacity geometry for one animation row, used only when
/// click-through is off: the floating panel accepts the pointer only over
/// blocks where some frame of the shown row has a visible pixel, so clicks
/// on transparent pixels and background reach the app underneath.
///
/// The cell (192×208 atlas px) is split into 4×4 px blocks (48×52); a block
/// is opaque when any pixel of any frame of the row has alpha above
/// `alphaThreshold`. One mask is ~2.5k booleans; the coordinator caches at
/// most one per animated row for the current sheet only. AppKit-free.
struct FloatingPetOpacityMask: Equatable {
    static let blockSize = 4
    /// About 10% alpha: faint shadows and anti-aliasing do not capture.
    static let alphaThreshold: UInt8 = 26
    static let columns = PetAtlas.cellWidth / blockSize
    static let rows = PetAtlas.cellHeight / blockSize

    private let opaque: [Bool]

    init(opaque: [Bool]) {
        precondition(opaque.count == Self.columns * Self.rows)
        self.opaque = opaque
    }

    var opaqueBlockCount: Int { opaque.lazy.filter { $0 }.count }

    /// Union mask of `state`'s frames in `sheet`; nil if the row cannot be
    /// read (the caller then treats the pet as fully click-through).
    static func make(sheet: PetSpriteSheet, state: PetAnimationState) -> FloatingPetOpacityMask? {
        make(image: sheet.image, row: state.row, frameCount: state.frameCount, rows: sheet.version.rows)
    }

    static func make(image: CGImage, row: Int, frameCount: Int, rows atlasRows: Int) -> FloatingPetOpacityMask? {
        let cellWidth = PetAtlas.cellWidth, cellHeight = PetAtlas.cellHeight
        guard row >= 0, row < atlasRows, frameCount > 0, frameCount <= PetAtlas.columns,
              image.width == PetAtlas.columns * cellWidth, image.height == atlasRows * cellHeight,
              let strip = image.cropping(to: CGRect(
                  x: 0, y: row * cellHeight, width: frameCount * cellWidth, height: cellHeight
              )),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = frameCount * cellWidth
        let bytesPerRow = width * 4
        // Known RGBA layout regardless of the decoded sheet's format;
        // bitmap memory is top-down, matching atlas rows.
        guard let context = CGContext(
            data: nil, width: width, height: cellHeight, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: width, height: cellHeight))
        context.draw(strip, in: CGRect(x: 0, y: 0, width: width, height: cellHeight))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: bytesPerRow * cellHeight)
        var opaque = [Bool](repeating: false, count: columns * rows)
        for y in 0..<cellHeight {
            let rowStart = y * bytesPerRow
            let blockRow = (y / blockSize) * columns
            for x in 0..<width where pixels[rowStart + x * 4 + 3] > alphaThreshold {
                opaque[blockRow + (x % cellWidth) / blockSize] = true
            }
        }
        return FloatingPetOpacityMask(opaque: opaque)
    }

    /// Whether `point` (panel-local AppKit coordinates, origin bottom-left)
    /// lies on an opaque block of the cell drawn aspect-fit, centred, in a
    /// panel of `size` (as `PetSpriteView` draws it).
    func contains(_ point: CGPoint, in size: CGSize) -> Bool {
        guard point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return false }
        let cellWidth = CGFloat(PetAtlas.cellWidth), cellHeight = CGFloat(PetAtlas.cellHeight)
        let scale = min(size.width / cellWidth, size.height / cellHeight)
        guard scale > 0 else { return false }
        let drawn = CGSize(width: cellWidth * scale, height: cellHeight * scale)
        let origin = CGPoint(x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2)
        let localX = point.x - origin.x
        let localY = point.y - origin.y
        guard localX >= 0, localY >= 0, localX < drawn.width, localY < drawn.height else { return false }
        let atlasX = localX / scale
        let atlasY = (drawn.height - localY) / scale // top-down
        let column = min(max(Int(atlasX) / Self.blockSize, 0), Self.columns - 1)
        let row = min(max(Int(atlasY) / Self.blockSize, 0), Self.rows - 1)
        return opaque[row * Self.columns + column]
    }
}
