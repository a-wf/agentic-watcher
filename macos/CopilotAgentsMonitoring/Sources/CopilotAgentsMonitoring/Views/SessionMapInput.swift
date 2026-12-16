import AppKit
import SwiftUI

/// Decides which trackpad events belong to one Session Map board. A
/// gesture belongs to the board only if it begins inside it; the whole
/// gesture then stays with the board, including the system's momentum,
/// and nothing else (a mouse wheel, a gesture begun elsewhere, or momentum
/// left over from one) is ever taken from the surrounding panel.
struct SessionMapInputRouter: Equatable {
    enum Decision: Equatable {
        /// Leave the event to the panel.
        case pass
        /// Consume the event and apply its finger movement.
        case direct
        /// Consume the event; it carries the system's coasting movement.
        case momentum
    }

    private(set) var ownsScroll = false
    private(set) var ownsRotation = false

    /// `precise` is `hasPreciseScrollingDeltas`; `inside` means the event
    /// lies in the visible part of an enabled board.
    mutating func scroll(precise: Bool, phase: NSEvent.Phase, momentum: NSEvent.Phase, inside: Bool) -> Decision {
        guard precise else {
            ownsScroll = false
            return .pass
        }
        if !phase.isEmpty {
            if phase.contains(.mayBegin) || phase.contains(.began) {
                ownsScroll = inside
            }
            guard ownsScroll else { return .pass }
            // Keep ownership after `ended`: the momentum follows.
            if phase.contains(.cancelled) { ownsScroll = false }
            return .direct
        }
        if !momentum.isEmpty {
            guard ownsScroll else { return .pass }
            if momentum.contains(.ended) || momentum.contains(.cancelled) { ownsScroll = false }
            return .momentum
        }
        // Precise devices without phases (legacy) keep scrolling the panel.
        ownsScroll = false
        return .pass
    }

    /// `inside` also requires the 3D orbit to be available.
    mutating func rotate(phase: NSEvent.Phase, inside: Bool) -> Decision {
        if phase.contains(.began) || phase.contains(.mayBegin) { ownsRotation = inside }
        guard !phase.isEmpty, ownsRotation else { return .pass }
        if phase.contains(.ended) || phase.contains(.cancelled) { ownsRotation = false }
        return .direct
    }

    /// Any click, hiding, disabling or replacing the board ends ownership.
    mutating func reset() {
        ownsScroll = false
        ownsRotation = false
    }
}

/// A transparent, non-hit-testing anchor behind a board. While the board is
/// visible it routes the trackpad's two-finger slide and twist that begin
/// inside the board's visible area. The monitor is app-local, filters to the
/// anchor's own window, never sees key events and is removed with the view.
struct SessionMapTrackpadAnchor: NSViewRepresentable {
    struct Actions {
        /// Delta in panel points, in the direction content should move.
        var pan: (CGSize, _ momentum: Bool) -> Void = { _, _ in }
        /// Radians; positive turns the near side to the right.
        var rotate: (CGFloat) -> Void = { _ in }
    }

    var enabled: Bool
    var orbit: Bool
    var actions: Actions

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.coordinator = context.coordinator
        context.coordinator.view = view
        context.coordinator.update(enabled: enabled, orbit: orbit, actions: actions)
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        context.coordinator.update(enabled: enabled, orbit: orbit, actions: actions)
    }

    static func dismantleNSView(_ view: AnchorView, coordinator: Coordinator) {
        coordinator.teardown()
        view.coordinator = nil
    }

    final class AnchorView: NSView {
        weak var coordinator: Coordinator?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var acceptsFirstResponder: Bool { false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.windowChanged()
        }

        override func viewDidHide() {
            super.viewDidHide()
            coordinator?.release()
        }
    }

    final class Coordinator {
        weak var view: AnchorView?
        private var monitor: Any?
        private var router = SessionMapInputRouter()
        private var enabled = false
        private var orbit = false
        private var actions = Actions()

        func update(enabled: Bool, orbit: Bool, actions: Actions) {
            self.actions = actions
            if !orbit, self.orbit { router.reset() }
            self.orbit = orbit
            guard enabled != self.enabled else { return }
            self.enabled = enabled
            if !enabled { release() }
            windowChanged()
        }

        func windowChanged() {
            if enabled, view?.window != nil { install() } else { teardown() }
        }

        /// Ends any gesture in progress without moving the map further.
        func release() {
            router.reset()
        }

        func teardown() {
            release()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.scrollWheel, .rotate, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                guard let self else { return event }
                return self.handle(event) ? nil : event
            }
        }

        /// True when the event was used by this board.
        private func handle(_ event: NSEvent) -> Bool {
            guard let view, let window = view.window, event.window === window else { return false }
            switch event.type {
            case .scrollWheel:
                let decision = router.scroll(
                    precise: event.hasPreciseScrollingDeltas, phase: event.phase,
                    momentum: event.momentumPhase, inside: contains(event, in: view)
                )
                guard decision != .pass else { return false }
                // `scrollingDelta` already follows the user's scroll direction
                // setting, exactly as the panel's own scrolling does.
                let delta = CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY)
                if delta != .zero { actions.pan(delta, decision == .momentum) }
                return true
            case .rotate:
                guard router.rotate(phase: event.phase, inside: orbit && contains(event, in: view)) != .pass else {
                    return false
                }
                // AppKit reports counter-clockwise twists as positive degrees.
                let angle = -CGFloat(event.rotation) * .pi / 180
                if angle != 0, angle.isFinite { actions.rotate(angle) }
                return true
            default:
                release()
                return false
            }
        }

        private func contains(_ event: NSEvent, in view: NSView) -> Bool {
            guard enabled, !view.isHiddenOrHasHiddenAncestor, view.window?.isVisible == true else { return false }
            let point = view.convert(event.locationInWindow, from: nil)
            return view.visibleRect.contains(point)
        }
    }
}
