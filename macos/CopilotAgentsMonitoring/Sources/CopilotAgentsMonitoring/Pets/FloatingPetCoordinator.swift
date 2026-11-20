import AppKit
import CAMCore
import Combine
import SwiftUI

/// The shared activity input: the same resolver and snapshot as the header
/// pet (`PetHeaderButton.presentation`), plus when that input changes.
struct FloatingPetActivitySource {
    var presentation: @MainActor (Date) -> PetActivityPresentation
    var changes: AnyPublisher<Void, Never>

    @MainActor
    static func model(_ model: AppModel) -> FloatingPetActivitySource {
        FloatingPetActivitySource(
            presentation: { [weak model] now in
                guard let model else {
                    return PetActivityResolver.resolve(frame: nil, generatedAt: nil, pollIntervalSeconds: 1, now: now)
                }
                return PetHeaderButton.presentation(model: model, now: now)
            },
            changes: model.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        )
    }
}

/// Display/pointer input (injectable; the system one reads `NSScreen`).
struct FloatingPetScreens {
    var displays: @MainActor () -> [FloatingPetDisplay]
    var mainDisplayID: @MainActor () -> CGDirectDisplayID?
    var pointer: @MainActor () -> CGPoint

    static var system: FloatingPetScreens {
        FloatingPetScreens(
            displays: { NSScreen.screens.map { FloatingPetDisplay(screen: $0) } },
            mainDisplayID: { NSScreen.main.flatMap { FloatingPetDisplay(screen: $0).id } },
            pointer: { NSEvent.mouseLocation }
        )
    }
}

extension FloatingPetDisplay {
    @MainActor
    init(screen: NSScreen) {
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        self.init(id: number?.uint32Value, frame: screen.frame, visibleFrame: screen.visibleFrame)
    }
}

/// Starts a repeating main-actor tick; cancelling the result stops it.
typealias FloatingPetTicker = @MainActor (_ interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) -> AnyCancellable

enum FloatingPetClock {
    /// Re-resolves time-dependent activity (stale data, 10-minute expiry)
    /// while shown. Frame animation is SwiftUI's own and stops with the view.
    static let tickInterval: TimeInterval = 5

    static var system: FloatingPetTicker {
        { interval, tick in
            Timer.publish(every: interval, tolerance: interval / 5, on: .main, in: .common)
                .autoconnect()
                .sink { _ in tick() }
        }
    }
}

/// The one on-screen surface (a panel in production, a fake in tests).
/// It exists only while the pet is shown; `close()` releases it entirely.
@MainActor
protocol FloatingPetSurface: AnyObject {
    func setFrame(_ frame: CGRect)
    func close()
}

typealias FloatingPetSurfaceFactory = @MainActor (_ frame: CGRect, _ content: FloatingPetContent) -> FloatingPetSurface

/// What the floating view renders. Set only by the coordinator, except
/// `isOccluded`, which the panel reports (animation pauses while hidden
/// behind other windows, on a sleeping display or a locked screen).
@MainActor
final class FloatingPetContent: ObservableObject {
    @Published fileprivate(set) var sheet: PetSpriteSheet?
    @Published fileprivate(set) var state: PetAnimationState = .idle
    @Published var isOccluded = false
}

/// Optional desktop mascot, off by default. While enabled and the selected
/// pet's sheet is decoded, one transparent, click-through, non-activating
/// panel shows the pet at the bottom-right of one display, above ordinary
/// app windows, whether the menu-bar popover is open or closed.
///
/// - Shares `PetController`'s selected sheet (it only adds a sheet demand;
///   no extra store reads beyond that sheet, no network) and the header's
///   activity resolver and sprite view.
/// - Display: the one under the pointer when enabled (else the main, then
///   the first one), retained while connected; re-placed on display
///   changes. Never dragged or moved otherwise.
/// - While enabled, the pet-state and screen-parameters observers stay
///   active even while the panel is hidden, so a reconnected or resized
///   display (or a newly loaded sheet) shows it again; both are cancelled
///   on disable/shutdown.
/// - While hidden (disabled, no sheet, no usable display) there is no
///   panel, hosting view, clock or activity observer.
/// - `shutdown()` (called before the pets/model shut down) stops everything;
///   later callbacks are ignored.
@MainActor
final class FloatingPetCoordinator: ObservableObject {
    @Published private(set) var isEnabled: Bool
    let content = FloatingPetContent()

    private let pets: PetController
    private let activity: FloatingPetActivitySource
    private let defaults: UserDefaults
    private let screens: FloatingPetScreens
    private let notificationCenter: NotificationCenter
    private let makeSurface: FloatingPetSurfaceFactory
    private let ticker: FloatingPetTicker
    private let now: @MainActor () -> Date

    private var surface: FloatingPetSurface?
    private(set) var surfaceFrame: CGRect?
    private(set) var retainedDisplayID: CGDirectDisplayID?
    /// Choose by pointer on the next placement (set when enabled).
    private var choosesByPointer = false
    private var petChanges: AnyCancellable?
    /// Enabled-scoped (not shown-scoped): recovers after all displays were lost.
    private var screenChanges: AnyCancellable?
    private var shownObservers: [AnyCancellable] = []
    private(set) var isShutDown = false

    init(
        pets: PetController,
        activity: FloatingPetActivitySource,
        defaults: UserDefaults = .standard,
        screens: FloatingPetScreens = .system,
        notificationCenter: NotificationCenter = .default,
        makeSurface: @escaping FloatingPetSurfaceFactory = { FloatingPetWindowSurface(frame: $0, content: $1) },
        ticker: @escaping FloatingPetTicker = FloatingPetClock.system,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.pets = pets
        self.activity = activity
        self.defaults = defaults
        self.screens = screens
        self.notificationCenter = notificationCenter
        self.makeSurface = makeSurface
        self.ticker = ticker
        self.now = now
        isEnabled = FloatingPetPreference.loadEnabled(defaults: defaults)
        if isEnabled { activate() }
    }

    /// The panel is ordered in.
    var isShowing: Bool { surface != nil }

    /// Pet panel toggle; persists the choice.
    func setEnabled(_ value: Bool) {
        guard !isShutDown, value != isEnabled else { return }
        isEnabled = value
        FloatingPetPreference.saveEnabled(value, defaults: defaults)
        if value { activate() } else { deactivate() }
    }

    /// Idempotent; does not change the stored preference.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        deactivate()
    }

    // MARK: - Internals

    private func activate() {
        retainedDisplayID = nil
        choosesByPointer = true
        // objectWillChange precedes the mutation; read it on the next turn.
        petChanges = pets.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
        screenChanges = notificationCenter.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
        pets.setFloatingSheetDemand(true)
        update()
    }

    private func deactivate() {
        petChanges?.cancel()
        petChanges = nil
        screenChanges?.cancel()
        screenChanges = nil
        hide()
        retainedDisplayID = nil
        choosesByPointer = false
        pets.setFloatingSheetDemand(false)
    }

    /// Re-evaluates visibility and placement from current state.
    private func update() {
        guard !isShutDown, isEnabled else {
            hide()
            return
        }
        let available = pets.floatingSheet
        guard FloatingPetPolicy.isVisible(enabled: isEnabled, hasSheet: available != nil),
              let sheet = available, let target = placement() else {
            hide()
            return
        }
        if content.sheet?.image !== sheet.image { content.sheet = sheet }
        refreshActivity()
        if let surface {
            if target.frame != surfaceFrame {
                surfaceFrame = target.frame
                surface.setFrame(target.frame)
            }
        } else {
            surfaceFrame = target.frame
            surface = makeSurface(target.frame, content)
            startShownObservers()
        }
    }

    private func placement() -> FloatingPetTarget? {
        let pointer = choosesByPointer ? screens.pointer() : nil
        guard let target = FloatingPetPlacement.target(
            displays: screens.displays(), retained: retainedDisplayID,
            pointer: pointer, main: screens.mainDisplayID()
        ) else { return nil }
        retainedDisplayID = target.displayID
        choosesByPointer = false
        return target
    }

    private func refreshActivity() {
        guard !isShutDown else { return }
        let state = activity.presentation(now()).state
        if content.state != state { content.state = state }
    }

    private func startShownObservers() {
        shownObservers = [
            ticker(FloatingPetClock.tickInterval) { [weak self] in
                guard let self, self.surface != nil else { return }
                self.refreshActivity()
            },
            activity.changes
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, self.surface != nil else { return }
                    self.refreshActivity()
                }
        ]
    }

    private func hide() {
        let observers = shownObservers
        shownObservers = []
        observers.forEach { $0.cancel() }
        let current = surface
        surface = nil
        surfaceFrame = nil
        current?.close()
        content.sheet = nil
    }
}
