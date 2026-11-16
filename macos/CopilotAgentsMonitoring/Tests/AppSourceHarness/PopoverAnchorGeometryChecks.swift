import AppKit

@main
enum PopoverAnchorGeometryChecks {
    private static let content = NSSize(width: 640, height: 600)

    static func main() {
        switch CommandLine.arguments.dropFirst().first {
        case "resizing": resizing()
        case "origin-and-fallback": originAndFallback()
        case "clamping": clamping()
        default: fatalError("Unknown geometry check group")
        }
        print("PASS popover-anchor-geometry \(CommandLine.arguments[1])")
    }

    private static func resizing() {
        let previous = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let larger = NSRect(x: 0, y: 0, width: 3840, height: 2160)
        // A nonzero top inset makes preservation distinguishable from simply
        // snapping to the top or retaining a bottom-relative global Y.
        let anchor = NSRect(x: 600, y: 1000, width: 40, height: 22)
        let grown = PopoverAnchorGeometry.adjustedRect(
            anchor, previousScreenFrame: previous, screenFrame: larger,
            visibleFrame: NSRect(x: 0, y: 40, width: 3840, height: 2098),
            contentSize: content, sameDisplay: true
        )
        assert(grown == NSRect(x: 600, y: 2080, width: 40, height: 22),
               "Resolution growth must preserve the 80-point top inset and 600-point left offset")
        let shrunk = PopoverAnchorGeometry.adjustedRect(
            grown, previousScreenFrame: larger, screenFrame: previous,
            visibleFrame: NSRect(x: 0, y: 40, width: 1920, height: 1018),
            contentSize: content, sameDisplay: true
        )
        assert(shrunk == anchor, "A resize round trip must not accumulate anchor drift")
    }

    private static func originAndFallback() {
        let previous = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let movedFrame = NSRect(x: -1920, y: 400, width: 1920, height: 1080)
        let moved = PopoverAnchorGeometry.adjustedRect(
            NSRect(x: 600, y: 1058, width: 40, height: 22),
            previousScreenFrame: previous, screenFrame: movedFrame,
            visibleFrame: NSRect(x: -1920, y: 440, width: 1920, height: 1018),
            contentSize: content, sameDisplay: true
        )
        assert(moved == NSRect(x: -1320, y: 1458, width: 40, height: 22),
               "Rearrangement must retain display-local X and distance from the top")

        let fallback = PopoverAnchorGeometry.adjustedRect(
            NSRect(x: 2520, y: 518, width: 40, height: 22),
            previousScreenFrame: NSRect(x: 1920, y: -900, width: 2560, height: 1440),
            screenFrame: previous,
            visibleFrame: NSRect(x: 0, y: 40, width: 1920, height: 1018),
            contentSize: content, sameDisplay: false
        )
        assert(fallback == NSRect(x: 600, y: 1058, width: 40, height: 22),
               "A removed display must use a fresh destination-top anchor, never its old global Y")
    }

    private static func clamping() {
        let previous = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let destination = NSRect(x: -1600, y: 200, width: 1600, height: 900)
        let visible = NSRect(x: -1560, y: 240, width: 1520, height: 838)
        for (x, expectedX) in [(0.0, -1248.0), (1800.0, -392.0)] {
            let adjusted = PopoverAnchorGeometry.adjustedRect(
                NSRect(x: x, y: 1058, width: 40, height: 22),
                previousScreenFrame: previous, screenFrame: destination, visibleFrame: visible,
                contentSize: content, sameDisplay: false
            )
            assert(adjusted == NSRect(x: expectedX, y: 1078, width: 40, height: 22),
                   "Both edges must reserve popup width on the destination visible frame")
            let repeated = PopoverAnchorGeometry.adjustedRect(
                adjusted, previousScreenFrame: destination, screenFrame: destination, visibleFrame: visible,
                contentSize: content, sameDisplay: true
            )
            assert(repeated == adjusted, "Repeated screen notifications must not move an already clamped anchor")
        }

        let tiny = PopoverAnchorGeometry.adjustedRect(
            NSRect(x: 1800, y: 1058, width: 40, height: 22),
            previousScreenFrame: previous,
            screenFrame: NSRect(x: 100, y: -300, width: 300, height: 200),
            visibleFrame: NSRect(x: 110, y: -290, width: 280, height: 178),
            contentSize: content, sameDisplay: false
        )
        assert(tiny == NSRect(x: 230, y: -122, width: 40, height: 22),
               "An undersized display must center horizontally and retain a reachable top anchor")
    }
}
