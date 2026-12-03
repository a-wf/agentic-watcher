import AppKit
import CAMCore
import SwiftUI

/// Transparent borderless panel that can never become key or main, so it
/// cannot take focus; the app stays a Dock-less accessory.
@MainActor
final class FloatingPetPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Production surface: one non-activating panel exactly the pet's size at
/// the floating level (above ordinary app windows; no promise over system
/// UI or full-screen spaces) on every normal desktop Space. It ignores all
/// mouse events except while the coordinator says the pointer is over an
/// opaque part of the sprite, so transparent pixels
/// and background pass clicks to the app underneath. It is created when the
/// pet is shown and fully released (hosting view, delegate, window) on
/// `close()`, which also stops the SwiftUI animation. No cursor changes.
@MainActor
final class FloatingPetWindowSurface: NSObject, FloatingPetSurface, NSWindowDelegate {
    private var panel: FloatingPetPanel?
    private weak var content: FloatingPetContent?

    init(frame: CGRect, content: FloatingPetContent) {
        self.content = content
        let panel = FloatingPetPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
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
        panel.setAccessibilityElement(false)

        let container = FloatingPetInteractionView(frame: NSRect(origin: .zero, size: frame.size))
        container.content = content
        container.autoresizingMask = [.width, .height]
        container.setAccessibilityElement(false)
        let hosting = NSHostingView(rootView: FloatingPetView(content: content))
        // The panel's size is fixed by placement; SwiftUI must not resize it.
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        hosting.setAccessibilityElement(false)
        container.addSubview(hosting)
        panel.contentView = container

        super.init()
        panel.delegate = self
        self.panel = panel
        panel.setFrame(frame, display: false)
        // An accessory app is usually inactive: order in without activating.
        panel.orderFrontRegardless()
    }

    func setFrame(_ frame: CGRect) {
        panel?.setFrame(frame, display: true)
    }

    /// Only toggles whether the window server delivers pointer events to
    /// this panel; it never activates the app or makes the panel key.
    func setCapturesPointer(_ captures: Bool) {
        guard let panel, panel.ignoresMouseEvents == captures else { return }
        panel.ignoresMouseEvents = !captures
    }

    func close() {
        guard let panel else { return }
        self.panel = nil
        panel.delegate = nil
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        (panel.contentView as? FloatingPetInteractionView)?.content = nil
        panel.contentView = nil
        panel.close()
        content?.isOccluded = false
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let panel else { return }
        let occluded = !panel.occlusionState.contains(.visible)
        if content?.isOccluded != occluded { content?.isOccluded = occluded }
    }
}

/// Receives the panel's pointer events (only delivered while the panel
/// captures the pointer) and forwards a press-drag-release on the sprite to
/// the coordinator in screen coordinates. Clicks without a drag do nothing;
/// there are no menus, popovers, cursor changes or activation.
@MainActor
final class FloatingPetInteractionView: NSView {
    weak var content: FloatingPetContent?
    private var tracking = false

    override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    /// The panel is never key: the first click must start the drag.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// One target for the whole panel (`point` is in the superview's
    /// coordinates); the SwiftUI view never hit-tests. Which pixels may
    /// receive events at all is decided by `setCapturesPointer`.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        // The event's own click count (AppKit's double-click time and
        // distance rules) goes along; the coordinator still checks the press
        // and release pixels, drags and the actual mouse-up.
        tracking = content?.interaction?.floatingPetDragBegan(
            at: NSEvent.mouseLocation, clickCount: event.clickCount
        ) ?? false
    }

    override func mouseDragged(with event: NSEvent) {
        guard tracking else { return }
        content?.interaction?.floatingPetDragMoved(to: NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        guard tracking else { return }
        tracking = false
        content?.interaction?.floatingPetDragEnded(at: NSEvent.mouseLocation)
    }

    // Secondary/other buttons are swallowed (no context menu) while
    // captured; the coordinator only notes a press on the sprite (it pauses
    // following and wandering until that button is up). The release may be
    // delivered elsewhere once the capture ends: the pointer probe then
    // notices the button is up.
    override func rightMouseDown(with event: NSEvent) {
        content?.interaction?.floatingPetButtonPressed(event.buttonNumber, at: NSEvent.mouseLocation)
    }

    override func otherMouseDown(with event: NSEvent) {
        content?.interaction?.floatingPetButtonPressed(event.buttonNumber, at: NSEvent.mouseLocation)
    }

    override func rightMouseUp(with event: NSEvent) {
        content?.interaction?.floatingPetButtonReleased(event.buttonNumber)
    }

    override func otherMouseUp(with event: NSEvent) {
        content?.interaction?.floatingPetButtonReleased(event.buttonNumber)
    }
    override func menu(for event: NSEvent) -> NSMenu? { nil }
}

/// Shared calm rest/live cue renderer, filling the panel (aspect-fit).
/// Reduce Motion and occlusion suppress cues, their drawings and the drag
/// motion. A small text badge at the bottom names what is animating now
/// (Copilot · Live/Log, Pet, Mouse, You, Model; nothing at rest), drawn and
/// read by VoiceOver as text (never colour alone), never hit-tested. No SwiftUI hit testing; pointer handling and factual roaming
/// eligibility remain with AppKit (its mask undoes the same drag-motion
/// transform and never includes a drawing). Cues and drawings hide while
/// the pet is carried (an actual drag), not during a click.
struct FloatingPetView: View {
    @ObservedObject var content: FloatingPetContent
    /// Re-renders the origin badge text when the interface language
    /// changes (no pet state or animation is touched).
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            // Always the same wrapper (stable identity); with no motion its
            // schedule has a single entry and the transform is identity.
            let motion = reduceMotion || content.isOccluded ? nil : content.dragMotion
            let showsCues = !reduceMotion && !content.isOccluded && !content.isCarried
                && content.sheet != nil && !content.isHealthRow
            // The accent is evaluated on the paired pose's own timeline (its
            // start and end), so a Focus target and its pose switch together.
            TimelineView(.explicit(content.expressionDates)) { accentContext in
                TimelineView(FloatingPetDragMotionSchedule(motion: motion)) { context in
                    PetSpriteView(
                        sheet: content.sheet, state: content.state, animate: !reduceMotion && !content.isOccluded,
                        acknowledgment: content.isCarried ? nil : content.acknowledgment,
                        resuming: content.isCarried ? nil : content.resumingCue,
                        isHealth: content.isHealthRow
                    )
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .transformEffect(motion?.swiftUITransform(at: context.date) ?? .identity)
                }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    // Small drawings of the cue's established context (inside
                    // the panel; never hit-tested; none for rest or walks).
                    .overlay {
                        if showsCues {
                            FloatingPetGraffitiLayer(
                                cue: content.acknowledgment, mark: content.cueMark,
                                resuming: content.resumingCue, resumingMark: content.resumingMark,
                                base: content.stateMark
                            )
                            .frame(width: geometry.size.width, height: geometry.size.height)
                        }
                    }
                    // Optional local-model accent; never during a drag.
                    .modifier(PetExpressionAccent(
                        overlay: content.isDragging ? nil : content.expression(at: accentContext.date),
                        reduceMotion: reduceMotion,
                        symbolSize: max(10, geometry.size.width * 0.18), bobHeight: 3
                    ))
            }
            .accessibilityHidden(true)
            .overlay(alignment: .bottom) {
                // One user setting hides every origin badge (Copilot ·
                // Live/Log, Pet, Mouse, You, Model); the Pets page, its
                // activity history and VoiceOver still name the source.
                let badge = content.provenance.badge(showingOrigins: content.showsCopilotBadge)
                if content.sheet != nil, !content.isCarried, !badge.isEmpty {
                    PetProvenanceBadge(
                        text: L(badge),
                        accessibilityText: L("Desktop pet animation: {0}", LD(content.provenance.label)),
                        fontSize: max(7, min(11, geometry.size.width * 0.085))
                    )
                } else if content.sheet != nil, !content.isCarried, content.provenance != .none {
                    // Badges hidden: no visible text, but the source stays
                    // available to VoiceOver as before.
                    Color.clear
                        .frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityLabel(L("Desktop pet animation: {0}", LD(content.provenance.label)))
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Finite render schedule of the drag motion: one entry per
/// `frameInterval` from now until the motion's `endDate` (which ends with
/// the exact rest pose), then nothing — no frames while the pet rests, is
/// held still with a settled sway, or has no motion (single entry).
/// Low-frequency mode renders only the end.
struct FloatingPetDragMotionSchedule: TimelineSchedule {
    let motion: FloatingPetDragMotion?

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        guard let motion, motion.endDate > startDate else {
            return Entries(upcoming: startDate, end: startDate, interval: 0)
        }
        let interval = motion.configuration.frameInterval
        guard mode != .lowFrequency, interval.isFinite, interval > 0 else {
            return Entries(upcoming: motion.endDate, end: motion.endDate, interval: 0)
        }
        return Entries(upcoming: startDate, end: motion.endDate, interval: interval)
    }

    struct Entries: Sequence, IteratorProtocol {
        var upcoming: Date?
        let end: Date
        let interval: TimeInterval

        mutating func next() -> Date? {
            guard let current = upcoming else { return nil }
            if current >= end || interval <= 0 {
                upcoming = nil
            } else {
                let following = current.addingTimeInterval(interval)
                upcoming = following < end ? following : end
            }
            return current
        }
    }
}
