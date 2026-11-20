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

/// Production surface: one click-through, non-activating panel at the
/// floating level (above ordinary app windows; no promise over system UI
/// or full-screen spaces) on every normal desktop Space. It is created when
/// the pet is shown and fully released (hosting view, delegate, window) on
/// `close()`, which also stops the SwiftUI animation.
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
        panel.setAccessibilityElement(false)

        let hosting = NSHostingView(rootView: FloatingPetView(content: content))
        // The panel's size is fixed by placement; SwiftUI must not resize it.
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        hosting.setAccessibilityElement(false)
        panel.contentView = hosting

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

    func close() {
        guard let panel else { return }
        self.panel = nil
        panel.delegate = nil
        panel.orderOut(nil)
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

/// The shared sprite view at 96×104 pt. It animates unless Reduce Motion is
/// on (first frame of the row) or the panel is occluded. No hit testing.
struct FloatingPetView: View {
    @ObservedObject var content: FloatingPetContent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PetSpriteView(sheet: content.sheet, state: content.state, animate: !reduceMotion && !content.isOccluded)
            .frame(width: FloatingPetPlacement.size.width, height: FloatingPetPlacement.size.height)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
