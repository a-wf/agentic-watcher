import AppKit
import Combine
import SwiftUI

/// Menu-bar app. The collector runs in-process (no daemon, no IPC); the UI
/// renders snapshots only and never opens source files.
@main
struct CopilotAgentsMonitoringApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // AppKit owns the panel (status item + popover). The native Settings
        // window, when macOS shows it, is a localized Getting Started & Help
        // guide; it shares the observer setup controller and creates no second
        // model, collector or panel.
        Settings {
            GettingStartedHelpView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusController: StatusPopoverController?
    /// Optional pet; independent of `AppModel` and the collector.
    private var pets: PetController?
    /// Optional floating desktop pet (off by default); shares `pets`.
    private var floatingPet: FloatingPetCoordinator?
    /// Optional local-model pet accents (off by default).
    private var expressions: PetExpressionController?
    /// Memory-only pet activity log (Pets page, under Actions); gone at quit.
    private var activityLog: PetActivityLogStore?
    /// Optional experimental 3D pet window (session-only, off at launch).
    /// Independent of the 2D pets and the collector; outlives popover closes.
    private var pet3D: Pet3DCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar accessory: no Dock icon or automatic main window. A SwiftPM
        // executable has no Info.plist, so LSUIElement cannot be used here.
        NSApp.setActivationPolicy(.accessory)
        let model = AppModel()
        // `$snapshot` emits synchronously in the property's willSet, so this
        // sink logs a snapshot's live events before `model.snapshot` holds
        // it. This does not rely on Combine subscriber order: every pet
        // decision reads snapshots only later (the expression controller via
        // `receive(on: DispatchQueue.main)`, the desktop pet via
        // `objectWillChange` + `receive(on:)` or its main-actor ticks, the
        // header via SwiftUI `onChange`). A surface that ever recorded first
        // would get an unlinked entry, never a wrong link.
        let activityLog = PetActivityLogStore()
        activityLog.observeLiveEvents(from: model.$snapshot
            .map { $0?.petActivity.liveEvents ?? [] }
            .eraseToAnyPublisher())
        // Live slices too large to check are reported, never dropped silently.
        activityLog.observeNotices(from: model.$snapshot
            .map { $0?.petActivity.notices ?? [] }
            .eraseToAnyPublisher())
        self.activityLog = activityLog
        let pets = PetController()
        self.pets = pets
        // Shared by the header and desktop pets: their Idle lives never overlap.
        let idleLease = PetAmbientIdleLease()
        let floatingPet = FloatingPetCoordinator(
            pets: pets, activity: .model(model), activityLog: activityLog, idleLease: idleLease
        )
        self.floatingPet = floatingPet
        let expressions = PetExpressionController(
            inputs: .app(model: model, pets: pets, floatingPet: floatingPet, idleLease: idleLease),
            floatingContent: floatingPet.content,
            localModels: PetLocalModelCenter(), animationSink: floatingPet, activityLog: activityLog
        )
        self.expressions = expressions
        let pet3D = Pet3DCoordinator()
        // Read-only: the authoritative snapshot, the existing pet settings and
        // the desktop pet's frame/visibility. Nothing 2D waits on the 3D pet.
        pet3D.attachReactions(.app(model: model, floatingPet: floatingPet))
        self.pet3D = pet3D
        statusController = StatusPopoverController(
            model: model, pets: pets, floatingPet: floatingPet, expressions: expressions, activityLog: activityLog,
            idleLease: idleLease, pet3D: pet3D
        )
        // Packaged app only: places the bundled Copilot CLI observer files
        // once (off the main thread; never runs them or changes CLI settings).
        CopilotObserverDeploymentController.shared.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // The floating pet goes first (panel, clock, observers), so nothing
        // reacts to the pet shutdown below. Quit has already stopped the
        // collector (`AppModel.quit()`) before termination. Expression
        // accents go first of all (cancels any model request, stops a model
        // download and waits briefly for native model work to return). The
        // experimental 3D pet is independent: its window, web view, timers
        // and observers are released here too.
        expressions?.shutdown()
        pet3D?.shutdown()
        floatingPet?.shutdown()
        pets?.shutdown()
        statusController?.shutdown()
        statusController = nil
        activityLog?.shutdown()
    }
}

@MainActor
private final class PopoverPresentation: ObservableObject {
    @Published var isPinned = false
}

/// This wrapper observes pin changes without replacing the hosted PanelView,
/// so toggling pin does not create another UI tree or reset its local state.
private struct PopoverPanel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var presentation: PopoverPresentation
    let pets: PetController
    let floatingPet: FloatingPetCoordinator
    let expressions: PetExpressionController
    let activityLog: PetActivityLogStore
    let idleLease: PetAmbientIdleLease
    let queueBoard: PetQueueBoard
    let pet3D: Pet3DCoordinator
    let togglePin: () -> Void

    var body: some View {
        PanelView(model: model, isPinned: presentation.isPinned, togglePin: togglePin)
            .environmentObject(pets)
            .environmentObject(floatingPet)
            .environmentObject(expressions)
            // Unobserved: only the Pets page's log section observes it.
            .environment(\.petActivityLog, activityLog)
            // Unobserved: the header pet coordinates its Idle life with the desktop pet.
            .environment(\.petAmbientIdleLease, idleLease)
            // Unobserved: the header pet hands its scheduler state to the Pets page.
            .environment(\.petQueueBoard, queueBoard)
            // Unobserved here: only the Pets page's 3D section observes it.
            .environment(\.pet3DCoordinator, pet3D)
    }
}

@MainActor
private final class PopoverAnchorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Pure geometry seam for display resizing, rearrangement, and removal.
enum PopoverAnchorGeometry {
    static func adjustedRect(
        _ rect: NSRect,
        previousScreenFrame: NSRect,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        contentSize: NSSize,
        sameDisplay: Bool
    ) -> NSRect {
        var result = rect
        // Keep horizontal display-local placement, including on fallback, then
        // clamp enough room for the popup on the destination display.
        let halfWidth = min((contentSize.width + 24) / 2, visibleFrame.width / 2)
        let proposedCenterX = screenFrame.minX + rect.midX - previousScreenFrame.minX
        let centerX = min(max(proposedCenterX, visibleFrame.minX + halfWidth), visibleFrame.maxX - halfWidth)
        result.origin.x = centerX - rect.width / 2
        let maxY = min(visibleFrame.maxY, screenFrame.maxY - rect.height)
        let minY = min(maxY, visibleFrame.minY + contentSize.height + 24)
        // A menu anchor is top-relative, not bottom-relative. A different
        // display gets a fresh top anchor instead of an old global Y position.
        let proposedY = sameDisplay
            ? screenFrame.maxY - (previousScreenFrame.maxY - rect.minY)
            : maxY
        result.origin.y = min(max(proposedY, minY), maxY)
        return result
    }
}

@MainActor
private final class StatusPopoverController: NSObject, NSPopoverDelegate {
    private struct OpeningAnchor {
        var rect: NSRect
        var screenNumber: NSNumber?
        var screenFrame: NSRect
        var visibleFrame: NSRect

        init(rect: NSRect, screen: NSScreen) {
            self.rect = rect
            screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            screenFrame = screen.frame
            visibleFrame = screen.visibleFrame
        }
    }

    private let model: AppModel
    private let pets: PetController
    private let presentation = PopoverPresentation()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var labelUpdates: AnyCancellable?
    /// The status icon; the stacked daily-usage image is drawn from it.
    private var statusIcon: NSImage?
    /// Last stacked image and the inputs it was drawn for (redrawn only
    /// when the lines or the status bar thickness change).
    private var stackedImage: (lines: [String], height: CGFloat, image: NSImage)?
    private var escapeMonitor: Any?
    private var openingAnchor: OpeningAnchor?
    private var anchorPanel: PopoverAnchorPanel?
    private var isReanchoring = false

    init(
        model: AppModel, pets: PetController, floatingPet: FloatingPetCoordinator,
        expressions: PetExpressionController, activityLog: PetActivityLogStore,
        idleLease: PetAmbientIdleLease, pet3D: Pet3DCoordinator
    ) {
        self.model = model
        self.pets = pets
        super.init()

        popover.behavior = .transient
        popover.delegate = self
        popover.contentSize = NSSize(width: PanelView.contentWidth, height: PanelView.contentHeight)
        popover.contentViewController = NSHostingController(rootView:
            PopoverPanel(
                model: model, presentation: presentation, pets: pets, floatingPet: floatingPet,
                expressions: expressions, activityLog: activityLog, idleLease: idleLease,
                queueBoard: PetQueueBoard(), pet3D: pet3D
            ) { [weak self] in
                self?.togglePin()
            }
        )

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: nil)
            button.image?.isTemplate = true
            statusIcon = button.image
            button.target = self
            button.action = #selector(togglePopover)
        }
        updateMenuBarLabel()
        // objectWillChange precedes the mutation. Deliver on the next main-run-
        // loop turn to read the updated count, coverage, accounting frame
        // (including its rollover clear) and menu-bar display settings.
        labelUpdates = model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateMenuBarLabel() }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    private func updateMenuBarLabel() {
        guard let button = statusItem.button else { return }
        // Session count (default) or daily usage; icon-only hides either
        // visually while help/accessibility keep the chosen content.
        let label = model.menuBarPresentation(now: Date())
        if !model.iconOnly, let lines = label.lines {
            // Daily usage: tokens over cost beside the icon, in one image.
            let height = NSStatusBar.system.thickness
            let image: NSImage
            if let cached = stackedImage, cached.lines == lines, cached.height == height {
                image = cached.image
            } else {
                image = MenuBarStackedLabel.image(icon: statusIcon, lines: lines, height: height)
                stackedImage = (lines, height, image)
            }
            if button.image !== image { button.image = image }
            button.title = ""
            button.imagePosition = .imageOnly
        } else {
            stackedImage = nil
            if button.image !== statusIcon { button.image = statusIcon }
            button.title = model.iconOnly ? "" : label.title
            button.imagePosition = model.iconOnly ? .imageOnly : .imageLeading
        }
        button.toolTip = label.help
        button.setAccessibilityLabel(label.accessibility)
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem.button else { return }
        NSApp.activate(ignoringOtherApps: true)
        // Capture the actual opening button, not the mouse or the subsequently
        // active menu bar. Pinning later must still use this display/geometry.
        guard let window = button.window else { return }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard let screen = NSScreen.screens.first(where: {
            $0.frame.contains(NSPoint(x: rect.midX, y: rect.midY))
        }) ?? window.screen else { return }
        openingAnchor = OpeningAnchor(rect: rect, screen: screen)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func togglePin() {
        guard popover.isShown else { return }
        isReanchoring = true
        defer {
            isReanchoring = false
            // A synchronous close while changing the positioning view must
            // not tear down that view mid-operation. Still clean up a real
            // close if show did not leave the popover open.
            if !popover.isShown { resetClosedPresentation() }
        }
        if !presentation.isPinned, let panel = anchorPanel, let view = panel.contentView {
            // Reuse a retained fallback anchor if unpin happened while the
            // status button was unavailable.
            popover.behavior = .applicationDefined
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } else if !presentation.isPinned {
            guard let openingAnchor else { return }
            let panel = PopoverAnchorPanel(
                contentRect: openingAnchor.rect,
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
            panel.hidesOnDeactivate = false
            panel.isExcludedFromWindowsMenu = true
            panel.animationBehavior = .none
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            panel.setAccessibilityElement(false)
            let view = NSView(frame: NSRect(origin: .zero, size: openingAnchor.rect.size))
            view.setAccessibilityElement(false)
            panel.contentView = view
            anchorPanel = panel
            // Transparent but ordered in: show(relativeTo:) requires a visible
            // positioning view. This panel has no chrome, input, or key status.
            panel.orderFront(nil)
            popover.behavior = .applicationDefined
            // AppKit explicitly supports changing a shown popover's positioning
            // view with show(relativeTo:of:preferredEdge:). No close/rehosting.
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } else if let button = statusItem.button,
                  button.window?.isVisible == true,
                  !button.isHiddenOrHasHiddenAncestor,
                  button.visibleRect.intersects(button.bounds) {
            guard let window = button.window else { return }
            let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
            guard let screen = NSScreen.screens.first(where: {
                $0.frame.contains(NSPoint(x: rect.midX, y: rect.midY))
            }) ?? window.screen else { return }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            guard popover.isShown else { return }
            // Unpin may follow the status item to another display. A later
            // repin must use this actual opening, not the previous display.
            openingAnchor = OpeningAnchor(rect: rect, screen: screen)
            removeAnchorPanel()
        }
        guard popover.isShown else { return }
        presentation.isPinned.toggle()
        // Public AppKit dismissal behavior changes on the SAME shown popover.
        // Transient mode handles outside clicks and child popovers natively;
        // applicationDefined mode leaves dismissal to the icon or Escape.
        popover.behavior = presentation.isPinned ? .applicationDefined : .transient
        // If the status button is temporarily unavailable on unpin, keep the
        // transparent anchor until close; transient dismissal still applies.
    }

    @objc private func screenParametersDidChange(_ notification: Notification) {
        guard var anchor = openingAnchor else { return }
        isReanchoring = true
        defer {
            isReanchoring = false
            if !popover.isShown { resetClosedPresentation() }
        }
        let screens = NSScreen.screens
        guard let screen = screens.first(where: {
            anchor.screenNumber != nil &&
                $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber == anchor.screenNumber
        }) ?? screens.min(by: {
            distanceSquared(from: anchor.rect, to: $0.visibleFrame) <
                distanceSquared(from: anchor.rect, to: $1.visibleFrame)
        }) else {
            // No usable display: do not leave an unreachable pinned popover.
            popover.close()
            return
        }
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        guard number != anchor.screenNumber ||
                screen.frame != anchor.screenFrame ||
                screen.visibleFrame != anchor.visibleFrame else { return }

        // Retain the original display while present; on removal the nearest
        // remaining display receives a top-aligned, horizontally clamped anchor.
        anchor.rect = PopoverAnchorGeometry.adjustedRect(
            anchor.rect,
            previousScreenFrame: anchor.screenFrame,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            contentSize: popover.contentSize,
            sameDisplay: anchor.screenNumber != nil && number == anchor.screenNumber
        )
        openingAnchor = OpeningAnchor(rect: anchor.rect, screen: screen)
        if let anchorPanel, let view = anchorPanel.contentView {
            anchorPanel.setFrame(anchor.rect, display: false)
            if popover.isShown {
                popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
            }
        }
    }

    private func distanceSquared(from rect: NSRect, to bounds: NSRect) -> CGFloat {
        let dx = max(bounds.minX - rect.midX, 0, rect.midX - bounds.maxX)
        let dy = max(bounds.minY - rect.midY, 0, rect.midY - bounds.maxY)
        return dx * dx + dy * dy
    }

    private func removeAnchorPanel() {
        let panel = anchorPanel
        anchorPanel = nil
        panel?.close()
    }

    func popoverShouldDetach(_ popover: NSPopover) -> Bool {
        false
    }

    func popoverDidShow(_ notification: Notification) {
        // The pet animates only while the popover is shown.
        pets.setPopoverVisible(true)
        removeEscapeMonitor()
        // Local only: never observes another app's keyboard. A Tokens detail
        // popover has its own key window and gets Escape first, not its parent.
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  self.popover.isShown,
                  let window = self.popover.contentViewController?.view.window,
                  event.window === window,
                  NSApp.keyWindow === window,
                  window.childWindows?.contains(where: { $0.isVisible }) != true else { return event }
            self.popover.performClose(nil)
            return nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        // Ignore an intermediate reanchor notification (or a delayed one
        // after a successful show). Actual closes still take this cleanup path.
        guard !isReanchoring, !popover.isShown else { return }
        resetClosedPresentation()
    }

    private func resetClosedPresentation() {
        pets.setPopoverVisible(false)
        removeEscapeMonitor()
        removeAnchorPanel()
        openingAnchor = nil
        // Pin is scoped to one opening, not a stored preference.
        presentation.isPinned = false
        popover.behavior = .transient
    }

    private func removeEscapeMonitor() {
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
    }

    func shutdown() {
        pets.setPopoverVisible(false)
        popover.close()
        removeEscapeMonitor()
        removeAnchorPanel()
        openingAnchor = nil
        NotificationCenter.default.removeObserver(
            self,
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        labelUpdates?.cancel()
        labelUpdates = nil
        popover.delegate = nil
        popover.contentViewController = nil
        statusItem.button?.target = nil
        NSStatusBar.system.removeStatusItem(statusItem)
    }
}
