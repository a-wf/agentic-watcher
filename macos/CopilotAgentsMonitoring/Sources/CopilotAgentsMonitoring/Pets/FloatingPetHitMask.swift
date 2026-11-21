import CAMCore
import CoreGraphics
import Foundation

/// Coarse, bounded opacity geometry for one animation row:
/// the floating panel accepts the pointer only over
/// blocks where some frame of the shown row has a visible pixel, so clicks
/// on transparent pixels and background reach the app underneath.
///
/// The cell (192×208 atlas px) is split into 4×4 px blocks (48×52); a block
/// is opaque when any pixel of any frame of the row has alpha above
/// `alphaThreshold`. One mask is ~2.5k booleans; the coordinator caches at
/// most one per animated row for the current sheet only. AppKit-free.
///
/// Separately (never used for hits), `visibleCellBounds` records where any
/// frame of the row draws at all (alpha above zero, so faint shadows and
/// anti-aliasing count), for the drag motion's containment.
struct FloatingPetOpacityMask: Equatable {
    static let blockSize = 4
    /// About 10% alpha: faint shadows and anti-aliasing do not capture.
    static let alphaThreshold: UInt8 = 26
    static let columns = PetAtlas.cellWidth / blockSize
    static let rows = PetAtlas.cellHeight / blockSize

    private let opaque: [Bool]
    /// Atlas-pixel cell rect (top-down) of every pixel with alpha above
    /// zero in any frame of the row, plus `visibleMargin`, clamped to the
    /// cell; nil when unknown or nothing is drawn (callers then keep the
    /// whole cell). Purely visual: hit testing uses `opaque` only.
    let visibleCellBounds: CGRect?

    /// Atlas pixels added around the visible pixels: high-quality
    /// resampling can spread a pixel slightly beyond its own square.
    static let visibleMargin = 1

    init(opaque: [Bool], visibleCellBounds: CGRect? = nil) {
        precondition(opaque.count == Self.columns * Self.rows)
        self.opaque = opaque
        self.visibleCellBounds = visibleCellBounds
    }

    var opaqueBlockCount: Int { opaque.lazy.filter { $0 }.count }

    /// Bounds of the opaque blocks in panel-local coordinates (origin
    /// bottom-left) for the cell drawn aspect-fit, centred, in `size`; nil
    /// when nothing is opaque. Pointer geometry only; the drag motion's
    /// containment uses `visibleBounds(in:)` (faint pixels included).
    func opaqueBounds(in size: CGSize) -> CGRect? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        var minColumn = Self.columns, maxColumn = -1, minRow = Self.rows, maxRow = -1
        for index in opaque.indices where opaque[index] {
            let column = index % Self.columns, row = index / Self.columns
            minColumn = min(minColumn, column)
            maxColumn = max(maxColumn, column)
            minRow = min(minRow, row)
            maxRow = max(maxRow, row)
        }
        guard maxColumn >= minColumn, maxRow >= minRow else { return nil }
        let cellWidth = CGFloat(PetAtlas.cellWidth), cellHeight = CGFloat(PetAtlas.cellHeight)
        let scale = min(size.width / cellWidth, size.height / cellHeight)
        guard scale > 0 else { return nil }
        let block = CGFloat(Self.blockSize)
        let origin = CGPoint(x: (size.width - cellWidth * scale) / 2, y: (size.height - cellHeight * scale) / 2)
        let top = CGFloat(minRow) * block, bottom = CGFloat(maxRow + 1) * block // atlas, top-down
        return CGRect(
            x: origin.x + CGFloat(minColumn) * block * scale,
            y: origin.y + (cellHeight - bottom) * scale,
            width: CGFloat(maxColumn + 1 - minColumn) * block * scale,
            height: (bottom - top) * scale
        )
    }

    /// Panel-local bounds (origin bottom-left) of everything the row draws
    /// (`visibleCellBounds`) for the cell drawn aspect-fit, centred, in
    /// `size`; nil when unknown (callers then keep the whole cell inside).
    /// Covers faint pixels that never capture the pointer.
    func visibleBounds(in size: CGSize) -> CGRect? {
        guard let cell = visibleCellBounds, !cell.isNull, !cell.isEmpty,
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let cellWidth = CGFloat(PetAtlas.cellWidth), cellHeight = CGFloat(PetAtlas.cellHeight)
        let scale = min(size.width / cellWidth, size.height / cellHeight)
        guard scale > 0 else { return nil }
        let origin = CGPoint(x: (size.width - cellWidth * scale) / 2, y: (size.height - cellHeight * scale) / 2)
        return CGRect(
            x: origin.x + cell.minX * scale,
            y: origin.y + (cellHeight - cell.maxY) * scale,
            width: cell.width * scale,
            height: cell.height * scale
        )
    }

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
        // Any visible pixel (alpha > 0), cell coordinates, for containment only.
        var minX = cellWidth, maxX = -1, minY = cellHeight, maxY = -1
        for y in 0..<cellHeight {
            let rowStart = y * bytesPerRow
            let blockRow = (y / blockSize) * columns
            for x in 0..<width {
                let alpha = pixels[rowStart + x * 4 + 3]
                guard alpha > 0 else { continue }
                let cellX = x % cellWidth
                minX = min(minX, cellX)
                maxX = max(maxX, cellX)
                minY = min(minY, y)
                maxY = max(maxY, y)
                if alpha > alphaThreshold { opaque[blockRow + cellX / blockSize] = true }
            }
        }
        var visible: CGRect?
        if maxX >= minX, maxY >= minY {
            let left = max(minX - visibleMargin, 0), top = max(minY - visibleMargin, 0)
            let right = min(maxX + 1 + visibleMargin, cellWidth), bottom = min(maxY + 1 + visibleMargin, cellHeight)
            visible = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        return FloatingPetOpacityMask(opaque: opaque, visibleCellBounds: visible)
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
