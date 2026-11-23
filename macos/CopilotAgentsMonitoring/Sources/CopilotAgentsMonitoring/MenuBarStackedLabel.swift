import AppKit

/// Two-line (stacked) status-item text beside the icon, drawn into one
/// template image: AppKit tints it for the menu bar appearance and the
/// pressed highlight, and the status button keeps its native click, hover
/// and tooltip handling (no subviews, no custom hit testing). The status
/// bar has a fixed thickness, so the lines use a small fixed font; text in
/// the image is not read by VoiceOver (the button's accessibility label
/// carries it).
enum MenuBarStackedLabel {
    /// Monospaced digits so values do not jitter as they change.
    static let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
    /// Space between the icon and the text block.
    static let iconGap: CGFloat = 3

    struct Layout: Equatable {
        let size: NSSize
        let iconRect: NSRect
        /// Drawing origins (bottom-left of each line box), top line first,
        /// in unflipped image coordinates.
        let lineOrigins: [NSPoint]
    }

    /// Deterministic geometry for `lines` beside an icon of `iconSize` in a
    /// status bar of `height` points: the icon is vertically centered at the
    /// left, the lines are left-aligned after it and the block is vertically
    /// centered (lines overlap slightly rather than clip if `height` is
    /// smaller than their natural height).
    static func layout(lines: [String], iconSize: NSSize, height: CGFloat) -> Layout {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let textWidth = lines.map { ceil(($0 as NSString).size(withAttributes: attributes).width) }.max() ?? 0
        let lineHeight = ceil(font.ascender - font.descender)
        let count = CGFloat(max(lines.count, 1))
        let step = min(lineHeight, height / count)
        let blockHeight = step * count
        let top = (height + blockHeight) / 2
        let textX = iconSize.width > 0 ? iconSize.width + iconGap : 0
        let origins = lines.indices.map { index in
            // Bottom-left of the line box for unflipped NSString drawing.
            NSPoint(x: textX, y: (top - step * CGFloat(index + 1)).rounded())
        }
        let iconRect = NSRect(
            x: 0, y: ((height - iconSize.height) / 2).rounded(),
            width: iconSize.width, height: iconSize.height
        )
        return Layout(
            size: NSSize(width: ceil(textX + textWidth), height: height),
            iconRect: iconRect,
            lineOrigins: origins
        )
    }

    /// Template image with `icon` (drawn as-is, normally a template symbol)
    /// and the stacked `lines`. Redrawn by AppKit at each display scale.
    static func image(icon: NSImage?, lines: [String], height: CGFloat) -> NSImage {
        let iconSize = icon?.size ?? .zero
        let geometry = layout(lines: lines, iconSize: iconSize, height: height)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let image = NSImage(size: geometry.size, flipped: false) { _ in
            icon?.draw(in: geometry.iconRect)
            for (line, origin) in zip(lines, geometry.lineOrigins) {
                (line as NSString).draw(at: origin, withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = nil
        return image
    }
}
