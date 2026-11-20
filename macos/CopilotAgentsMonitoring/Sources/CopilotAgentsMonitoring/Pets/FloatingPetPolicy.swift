import CoreGraphics
import Foundation

// Pure, AppKit-free rules for the optional floating desktop pet: the stored
// preference, when it may be shown, which display it uses and where on it.
// `FloatingPetCoordinator` applies them; tests can call them directly.

/// One stored boolean, off by default. No position, display, pet or
/// activity data is stored.
enum FloatingPetPreference {
    static let enabledKey = "floatingPetEnabled.v1"

    /// `true` only for a stored boolean `true`; absent or any other value
    /// (numbers such as 1, strings, data) is off. Loading never persists.
    static func loadEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard let number = defaults.object(forKey: enabledKey) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func saveEnabled(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: enabledKey)
    }
}

enum FloatingPetPolicy {
    /// Shown while enabled and the selected pet's sheet is decoded,
    /// independent of the menu-bar popover (open or closed).
    static func isVisible(enabled: Bool, hasSheet: Bool) -> Bool {
        enabled && hasSheet
    }
}

/// A display as the placement rules see it (global AppKit coordinates).
struct FloatingPetDisplay: Equatable {
    /// `NSScreenNumber`; nil when the system does not report one.
    let id: CGDirectDisplayID?
    let frame: CGRect
    let visibleFrame: CGRect
}

struct FloatingPetTarget: Equatable {
    let displayID: CGDirectDisplayID?
    let frame: CGRect
}

/// Fixed bottom-right placement; the pet is never dragged or moved
/// by the user, only re-placed when displays change.
enum FloatingPetPlacement {
    /// Half of one 192×208 atlas cell.
    static let size = CGSize(width: 96, height: 104)
    static let inset: CGFloat = 24

    /// Bottom-right of `visibleFrame` with `inset` points to the right and
    /// bottom edges. When the area is narrower/shorter than size + inset the
    /// inset shrinks so the pet stays inside; nil when the pet does not fit
    /// at all, or the rect is null, infinite (`CGRect.infinite` uses finite
    /// sentinel coordinates, so it is rejected explicitly), non-finite or has
    /// a negative/zero size (negative origins of secondary displays are fine).
    static func frame(in visibleFrame: CGRect) -> CGRect? {
        let origin = visibleFrame.origin
        let extent = visibleFrame.size
        guard !visibleFrame.isNull, !visibleFrame.isInfinite,
              origin.x.isFinite, origin.y.isFinite, extent.width.isFinite, extent.height.isFinite,
              extent.width >= size.width, extent.height >= size.height else { return nil }
        let minX = origin.x, minY = origin.y
        let maxX = minX + extent.width, maxY = minY + extent.height
        let x = max(minX, maxX - inset - size.width)
        let y = min(minY + inset, maxY - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// Display choice, in order, among displays where the pet fits:
    /// 1. the retained display while it is still connected;
    /// 2. the display containing `pointer` (the coordinator passes it only
    ///    when choosing afresh after enabling, never after a disconnect);
    /// 3. the main display;
    /// 4. the first display in the given (system) order.
    /// Nil when no display can hold the pet.
    static func target(
        displays: [FloatingPetDisplay], retained: CGDirectDisplayID?,
        pointer: CGPoint?, main: CGDirectDisplayID?
    ) -> FloatingPetTarget? {
        func placed(_ display: FloatingPetDisplay) -> FloatingPetTarget? {
            frame(in: display.visibleFrame).map { FloatingPetTarget(displayID: display.id, frame: $0) }
        }
        if let retained, let display = displays.first(where: { $0.id == retained }), let target = placed(display) {
            return target
        }
        if let pointer, pointer.x.isFinite, pointer.y.isFinite,
           let display = displays.first(where: { contains($0.frame, pointer) }), let target = placed(display) {
            return target
        }
        if let main, let display = displays.first(where: { $0.id == main }), let target = placed(display) {
            return target
        }
        return displays.lazy.compactMap(placed).first
    }

    /// Closed on all edges (the pointer can sit on a display's top or right
    /// edge); the first display in order wins on shared edges. Null or
    /// infinite display frames contain nothing.
    private static func contains(_ frame: CGRect, _ point: CGPoint) -> Bool {
        let origin = frame.origin, extent = frame.size
        guard !frame.isNull, !frame.isInfinite,
              origin.x.isFinite, origin.y.isFinite, extent.width.isFinite, extent.height.isFinite,
              extent.width > 0, extent.height > 0 else { return false }
        return point.x >= origin.x && point.x <= origin.x + extent.width
            && point.y >= origin.y && point.y <= origin.y + extent.height
    }
}
