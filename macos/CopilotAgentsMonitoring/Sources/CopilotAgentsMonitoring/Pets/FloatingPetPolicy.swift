import CoreGraphics
import Foundation

// Pure, AppKit-free rules for the optional floating desktop pet: the stored
// preference, when it may be shown, which display it uses and where on it.
// `FloatingPetCoordinator` applies them; tests can call them directly.

/// Versioned, validated companion preferences. Every key is optional and
/// loading never persists or repairs: a missing or invalid value means the
/// default. Only the enable choice, size, roaming, the shortest walk, cursor
/// following and one dragged position (display ID + normalized anchor) are
/// stored; no pet, activity, pointer location or transient roaming/following
/// data.
enum FloatingPetPreference {
    static let enabledKey = "floatingPetEnabled.v1"
    static let sizeKey = "floatingPetSize.v1"
    static let roamsKey = "floatingPetRoams.v1"
    static let placementKey = "floatingPetPlacement.v1"
    static let minimumWalkDurationKey = "floatingPetMinimumWalkSeconds.v1"
    static let followsCursorKey = "floatingPetFollowsCursor.v1"

    /// Exact key set of the stored placement dictionary.
    static let placementDisplayField = "displayID"
    static let placementAnchorXField = "anchorX"
    static let placementAnchorYField = "anchorY"

    /// `true` only for a stored boolean `true`; absent or any other value
    /// (numbers such as 1, strings, data) is off. Loading never persists.
    static func loadEnabled(defaults: UserDefaults = .standard) -> Bool {
        loadBool(enabledKey, defaults: defaults) ?? false
    }

    static func saveEnabled(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: enabledKey)
    }

    /// A known size name; anything else is the default (96×104).
    static func loadSize(defaults: UserDefaults = .standard) -> FloatingPetSize {
        guard let raw = defaults.object(forKey: sizeKey) as? String,
              let size = FloatingPetSize(rawValue: raw) else { return .standard }
        return size
    }

    static func saveSize(_ size: FloatingPetSize, defaults: UserDefaults = .standard) {
        defaults.set(size.rawValue, forKey: sizeKey)
    }

    /// Roaming is opt-in: only a stored boolean `true` enables it.
    static func loadRoams(defaults: UserDefaults = .standard) -> Bool {
        loadBool(roamsKey, defaults: defaults) ?? false
    }

    static func saveRoams(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: roamsKey)
    }

    /// "Follow mouse cursor" is opt-in and independent of roaming: only a
    /// stored boolean `true` enables it; absent or any other value (numbers
    /// such as 1, strings, data) is off. Loading never persists.
    static func loadFollowsCursor(defaults: UserDefaults = .standard) -> Bool {
        loadBool(followsCursorKey, defaults: defaults) ?? false
    }

    static func saveFollowsCursor(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: followsCursorKey)
    }

    /// A finite, non-boolean number of seconds in
    /// `FloatingPetWalkDuration.range`; anything else (absent, out of range,
    /// strings, booleans) is the default, 3 s. Loading never persists.
    static func loadMinimumWalkDuration(defaults: UserDefaults = .standard) -> TimeInterval {
        guard let seconds = number(defaults.object(forKey: minimumWalkDurationKey)),
              FloatingPetWalkDuration.range.contains(seconds) else { return FloatingPetWalkDuration.standard }
        return seconds
    }

    static func saveMinimumWalkDuration(_ seconds: TimeInterval, defaults: UserDefaults = .standard) {
        defaults.set(clampedMinimumWalkDuration(seconds), forKey: minimumWalkDurationKey)
    }

    /// Into `FloatingPetWalkDuration.range` (non-finite: the default).
    static func clampedMinimumWalkDuration(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return FloatingPetWalkDuration.standard }
        let range = FloatingPetWalkDuration.range
        return min(max(seconds, range.lowerBound), range.upperBound)
    }

    /// A dictionary with exactly `displayID` (integral, 0...UInt32.max) and
    /// finite `anchorX`/`anchorY` in 0...1 (non-boolean numbers); anything
    /// else is no saved position (default bottom-right).
    static func loadPlacement(defaults: UserDefaults = .standard) -> FloatingPetSavedPlacement? {
        guard let stored = defaults.object(forKey: placementKey) as? [String: Any],
              Set(stored.keys) == [placementDisplayField, placementAnchorXField, placementAnchorYField],
              let display = number(stored[placementDisplayField]),
              display >= 0, display <= Double(UInt32.max), display.rounded() == display,
              let x = number(stored[placementAnchorXField]),
              let y = number(stored[placementAnchorYField]),
              let anchor = FloatingPetAnchor(x: CGFloat(x), y: CGFloat(y)) else { return nil }
        return FloatingPetSavedPlacement(displayID: CGDirectDisplayID(display), anchor: anchor)
    }

    /// Persists only a placement with a system display ID; nil removes it.
    static func savePlacement(_ placement: FloatingPetSavedPlacement?, defaults: UserDefaults = .standard) {
        guard let placement, let displayID = placement.displayID else {
            defaults.set(nil, forKey: placementKey)
            return
        }
        defaults.set([
            placementDisplayField: NSNumber(value: displayID),
            placementAnchorXField: NSNumber(value: Double(placement.anchor.x)),
            placementAnchorYField: NSNumber(value: Double(placement.anchor.y))
        ], forKey: placementKey)
    }

    private static func loadBool(_ key: String, defaults: UserDefaults) -> Bool? {
        guard let number = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// A finite, non-boolean number.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }
}

/// Bounded, aspect-preserving pet sizes (the 192:208 atlas cell, 12:13).
/// `medium` is the original 96×104 (half a cell); the largest is 3/4 cell.
enum FloatingPetSize: String, CaseIterable, Identifiable {
    case small
    case medium
    case large
    case extraLarge = "extra-large"

    static let standard = FloatingPetSize.medium

    var id: String { rawValue }

    var points: CGSize {
        switch self {
        case .small: return CGSize(width: 72, height: 78)
        case .medium: return CGSize(width: 96, height: 104)
        case .large: return CGSize(width: 120, height: 130)
        case .extraLarge: return CGSize(width: 144, height: 156)
        }
    }

    var label: String {
        switch self {
        case .small: return "S"
        case .medium: return "M"
        case .large: return "L"
        case .extraLarge: return "XL"
        }
    }

    var accessibilityName: String {
        switch self {
        case .small: return "Small"
        case .medium: return "Medium"
        case .large: return "Large"
        case .extraLarge: return "Extra large"
        }
    }
}

/// Normalized position of the pet inside a display's visible area: 0 is the
/// left/bottom limit and 1 the right/top limit of where the pet can sit
/// (AppKit coordinates), so it stays valid for any display or pet size.
struct FloatingPetAnchor: Equatable {
    let x: CGFloat
    let y: CGFloat

    /// Nil unless both values are finite and within 0...1.
    init?(x: CGFloat, y: CGFloat) {
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { return nil }
        self.x = x
        self.y = y
    }
}

/// The one dragged position. `displayID` is nil only for a display the
/// system reports without a number; such a placement is kept for the
/// session but never persisted.
struct FloatingPetSavedPlacement: Equatable {
    let displayID: CGDirectDisplayID?
    let anchor: FloatingPetAnchor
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
    /// The chosen display's visible area (anchors, drag and roam bounds).
    let visibleFrame: CGRect
}

/// Placement rules: the default bottom-right corner, a saved normalized
/// anchor, drag clamping and display choice. Display changes only re-place;
/// the user moves the pet by dragging it.
enum FloatingPetPlacement {
    /// Default size: half of one 192×208 atlas cell.
    static let size = FloatingPetSize.standard.points
    static let inset: CGFloat = 24

    /// Bottom-right of `visibleFrame` with `inset` points to the right and
    /// bottom edges. When the area is narrower/shorter than size + inset the
    /// inset shrinks so the pet stays inside; nil when the pet does not fit
    /// at all, or the rect is null, infinite (`CGRect.infinite` uses finite
    /// sentinel coordinates, so it is rejected explicitly), non-finite or has
    /// a negative/zero size (negative origins of secondary displays are fine).
    static func frame(in visibleFrame: CGRect) -> CGRect? {
        frame(in: visibleFrame, size: size)
    }

    /// `frame(in:)` for any pet size; with an `anchor`, the normalized
    /// position inside the area instead of the default corner. Nil for an
    /// unusable area or size, or one the pet does not fit.
    static func frame(in visibleFrame: CGRect, size: CGSize, anchor: FloatingPetAnchor? = nil) -> CGRect? {
        guard fits(size, in: visibleFrame) else { return nil }
        let minX = visibleFrame.minX, minY = visibleFrame.minY
        let maxX = visibleFrame.maxX, maxY = visibleFrame.maxY
        let x: CGFloat, y: CGFloat
        if let anchor {
            x = min(max(minX + anchor.x * (visibleFrame.width - size.width), minX), maxX - size.width)
            y = min(max(minY + anchor.y * (visibleFrame.height - size.height), minY), maxY - size.height)
        } else {
            x = max(minX, maxX - inset - size.width)
            y = min(minY + inset, maxY - size.height)
        }
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// Normalized anchor of `frame` inside `visibleFrame` (clamped; 0.5 on
    /// an axis with no room to move). Nil for unusable geometry.
    static func anchor(of frame: CGRect, in visibleFrame: CGRect) -> FloatingPetAnchor? {
        guard isUsable(frame), fits(frame.size, in: visibleFrame) else { return nil }
        func normalized(_ value: CGFloat, _ lower: CGFloat, _ travel: CGFloat) -> CGFloat {
            travel > 0 ? min(max((value - lower) / travel, 0), 1) : 0.5
        }
        return FloatingPetAnchor(
            x: normalized(frame.minX, visibleFrame.minX, visibleFrame.width - frame.width),
            y: normalized(frame.minY, visibleFrame.minY, visibleFrame.height - frame.height)
        )
    }

    /// `frame` moved (never resized) to lie inside `visibleFrame`; nil when
    /// it cannot fit or either rect is unusable.
    static func clamp(_ frame: CGRect, into visibleFrame: CGRect) -> CGRect? {
        guard isUsable(frame), fits(frame.size, in: visibleFrame) else { return nil }
        let x = min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - frame.width)
        let y = min(max(frame.minY, visibleFrame.minY), visibleFrame.maxY - frame.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: frame.size)
    }

    /// One drag step: `startFrame` translated by the pointer movement, on
    /// the display under `pointer` where the pet fits (first on shared
    /// edges), else on `current`, clamped to that display's visible area.
    /// Nil when neither can hold the pet or the input is not finite.
    static func dragged(
        startFrame: CGRect, startPointer: CGPoint, pointer: CGPoint,
        displays: [FloatingPetDisplay], current: FloatingPetDisplay
    ) -> (display: FloatingPetDisplay, frame: CGRect)? {
        guard startPointer.x.isFinite, startPointer.y.isFinite, pointer.x.isFinite, pointer.y.isFinite else { return nil }
        let proposed = startFrame.offsetBy(dx: pointer.x - startPointer.x, dy: pointer.y - startPointer.y)
        let size = startFrame.size
        let display = displays.first { contains($0.frame, pointer) && fits(size, in: $0.visibleFrame) }
            ?? (fits(size, in: current.visibleFrame) ? current : nil)
        guard let display, let frame = clamp(proposed, into: display.visibleFrame) else { return nil }
        return (display, frame)
    }

    /// Display choice, in order, among displays where the pet fits:
    /// 1. the retained display while it is still connected;
    /// 2. the display containing `pointer` (the coordinator passes it only
    ///    when choosing afresh after enabling, never after a disconnect);
    /// 3. the main display;
    /// 4. the first display in the given (system) order.
    /// Nil when no display can hold the pet.
    /// Default (corner) placement at `size` on the chosen display.
    static func target(
        displays: [FloatingPetDisplay], retained: CGDirectDisplayID?,
        pointer: CGPoint?, main: CGDirectDisplayID?, size: CGSize = size
    ) -> FloatingPetTarget? {
        func placed(_ display: FloatingPetDisplay) -> FloatingPetTarget? {
            frame(in: display.visibleFrame, size: size).map {
                FloatingPetTarget(displayID: display.id, frame: $0, visibleFrame: display.visibleFrame)
            }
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

    /// The saved display when connected and able to hold the pet, at the
    /// saved anchor; otherwise nil (the caller falls back to `target`,
    /// keeping the saved placement for when the display returns).
    static func savedTarget(
        displays: [FloatingPetDisplay], saved: FloatingPetSavedPlacement?, size: CGSize
    ) -> FloatingPetTarget? {
        guard let saved, let display = displays.first(where: { $0.id == saved.displayID }),
              let frame = frame(in: display.visibleFrame, size: size, anchor: saved.anchor) else { return nil }
        return FloatingPetTarget(displayID: display.id, frame: frame, visibleFrame: display.visibleFrame)
    }

    /// Closed on all edges (the pointer can sit on a display's top or right
    /// edge); the first display in order wins on shared edges. Null or
    /// infinite display frames contain nothing.
    static func contains(_ frame: CGRect, _ point: CGPoint) -> Bool {
        // Raw size: `CGRect.width` would standardize a negative width.
        guard isUsable(frame), frame.size.width > 0, frame.size.height > 0,
              point.x.isFinite, point.y.isFinite else { return false }
        return point.x >= frame.minX && point.x <= frame.maxX
            && point.y >= frame.minY && point.y <= frame.maxY
    }

    /// Not null or infinite (`CGRect.infinite` uses finite sentinel
    /// coordinates, so it is rejected explicitly), with finite components.
    static func isUsable(_ rect: CGRect) -> Bool {
        let origin = rect.origin, extent = rect.size
        return !rect.isNull && !rect.isInfinite
            && origin.x.isFinite && origin.y.isFinite && extent.width.isFinite && extent.height.isFinite
    }

    /// A positive finite `size` fits inside the usable `area` (negative
    /// origins of secondary displays are fine). Raw (unstandardized) sizes:
    /// a negative-size area never fits, so callers' min/max/width are exact.
    static func fits(_ size: CGSize, in area: CGRect) -> Bool {
        isUsable(area) && size.width.isFinite && size.height.isFinite
            && size.width > 0 && size.height > 0
            && area.size.width >= size.width && area.size.height >= size.height
    }
}
