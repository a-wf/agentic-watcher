import AppKit
import QuartzCore

// The experimental 3D pet's own window and pointer routing. Same focus
// contract as the 2D `FloatingPetPanel`: borderless, non-activating, never
// key or main. Input is captured only while the pointer is over the cat's
// fresh silhouette; everything else (empty pixels, stale or malformed
// geometry, hidden/paused page) is click-through.

@MainActor
protocol Pet3DPanelInteraction: AnyObject {
    /// Re-checks the silhouette at the moment of the press.
    func panelShouldAcceptPress(at screenPoint: NSPoint) -> Bool
    func panelDragBegan()
    func panelPressEnded(dragged: Bool, cancelled: Bool)
    /// Proposed panel origin during a drag → origin kept on a display.
    func panelClampedOrigin(_ proposed: NSPoint, pointer: NSPoint) -> NSPoint
}

@MainActor
final class Pet3DPanel: NSPanel {
    struct Press: Equatable {
        let startMouse: NSPoint
        let startOrigin: NSPoint
        var dragging: Bool
    }

    static let dragThreshold: CGFloat = 4
    weak var interaction: Pet3DPanelInteraction?
    /// Told when an accepted press begins (true) and when it ends or is
    /// cancelled (false): manual input outranks the 3D pet's reaction cues.
    var pressObserver: (@MainActor (Bool) -> Void)?
    private(set) var press: Press?
    /// A refused press: its drags and mouse-up are swallowed too.
    private var swallowingRefusedPress = false

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    var isPressActive: Bool { press != nil }

    static func make(frame: NSRect) -> Pet3DPanel {
        let panel = Pet3DPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        // Explicit from the start: never rely on the window server's
        // alpha-based hit testing (undefined for WebKit layers).
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .none
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.acceptsMouseMovedEvents = false
        panel.isRestorable = false
        panel.setAccessibilityElement(false)
        return panel
    }

    /// Left presses are handled natively (the web view never sees input):
    /// a release without moving `dragThreshold` is a click, otherwise the
    /// panel follows the pointer, clamped to a display.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let mouse = NSEvent.mouseLocation
            cancelPress()
            guard interaction?.panelShouldAcceptPress(at: mouse) ?? false else {
                swallowingRefusedPress = true
                return
            }
            swallowingRefusedPress = false
            press = Press(startMouse: mouse, startOrigin: frame.origin, dragging: false)
            pressObserver?(true)
        case .leftMouseDragged:
            guard !swallowingRefusedPress, var current = press else { return }
            let mouse = NSEvent.mouseLocation
            let dx = mouse.x - current.startMouse.x
            let dy = mouse.y - current.startMouse.y
            if !current.dragging, hypot(dx, dy) >= Self.dragThreshold {
                current.dragging = true
                press = current
                interaction?.panelDragBegan()
            }
            if current.dragging {
                let proposed = NSPoint(x: current.startOrigin.x + dx, y: current.startOrigin.y + dy)
                let origin = interaction?.panelClampedOrigin(proposed, pointer: mouse) ?? frame.origin
                if origin != frame.origin { setFrameOrigin(origin) }
            }
        case .leftMouseUp:
            swallowingRefusedPress = false
            if let finished = press {
                press = nil
                interaction?.panelPressEnded(dragged: finished.dragging, cancelled: false)
                pressObserver?(false)
            }
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel:
            // No context menu or other-button handling on the pet.
            return
        default:
            super.sendEvent(event)
        }
    }

    /// Ends a press without a delivered mouse-up (button observed up,
    /// pause, hide, teardown). Clears drag and held state.
    func cancelPress() {
        swallowingRefusedPress = false
        guard let finished = press else { return }
        press = nil
        interaction?.panelPressEnded(dragged: finished.dragging, cancelled: true)
        pressObserver?(false)
    }
}

/// Polls, only while the pet is shown and active, whether the panel may
/// receive mouse events, using the documented `NSEvent.mouseLocation` and
/// `pressedMouseButtons` class properties: no event monitors (local or
/// global), no Accessibility permission, no keys. Fail-safe: anything other
/// than a fresh, size-matched silhouette hit means click-through.
@MainActor
final class Pet3DPointerRouter {
    static let pollInterval: TimeInterval = 1.0 / 60.0

    weak var panel: Pet3DPanel?
    var geometry: Pet3DHitGeometry?
    private(set) var capturing = false
    private var timer: Timer?
    /// Injectable for headless checks.
    var mouseLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var pressedButtons: () -> Int = { NSEvent.pressedMouseButtons }
    var now: () -> CFTimeInterval = { CACurrentMediaTime() }

    var isRunning: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.004
        // .common so routing keeps working during menu tracking.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        geometry = nil
        apply(false)
    }

    /// Immediate click-through without waiting for a tick.
    func forcePass() {
        geometry = nil
        apply(false)
    }

    /// Drops the current silhouette after an invalid update: no new press
    /// can be accepted until a valid one arrives. Click-through applies at
    /// once unless a press that began on a valid hit is in progress, which
    /// stays latched until its mouse-up (or the button is observed up).
    func invalidateGeometry() {
        geometry = nil
        if panel?.isPressActive != true { apply(false) }
    }

    func decide(screenPoint: NSPoint) -> Pet3DHitDecision {
        guard isRunning, let panel, panel.isVisible, panel.alphaValue > 0, let content = panel.contentView
        else { return .unavailable }
        let point = Pet3DHitTester.cssPoint(screenPoint: screenPoint, panelFrame: panel.frame)
        return Pet3DHitTester.decide(point: point, viewSize: content.bounds.size, geometry: geometry, now: now())
    }

    func tick() {
        guard let panel, panel.isVisible else { return apply(false) }
        if panel.isPressActive {
            if pressedButtons() & 1 == 0 {
                panel.cancelPress()
            } else {
                // Latched for the whole press so a drag is not interrupted.
                return apply(true)
            }
        }
        let decision = decide(screenPoint: mouseLocation())
        // A press that started elsewhere (e.g. a file drag) is never grabbed
        // when it crosses the pet.
        if decision.isHit, !capturing, pressedButtons() != 0 { return apply(false) }
        apply(decision.isHit)
    }

    private func apply(_ capture: Bool) {
        capturing = capture
        guard let panel else { return }
        if panel.ignoresMouseEvents == capture { panel.ignoresMouseEvents = !capture }
    }
}
