import AppKit
import QuartzCore
import WebKit

/// What the coordinator needs from the one on-screen 3D window (a real
/// panel in the app, a fake in headless checks). A surface belongs to one
/// generation; `close()` is final and idempotent.
@MainActor
protocol Pet3DSurface: AnyObject {
    func start()
    /// Shown, on screen and awake: animate and route input. Otherwise the
    /// page is paused, polling stops and the panel is click-through.
    func setActive(_ active: Bool)
    func setReducedMotion(_ reduced: Bool)
    /// Whether the window server reports the panel visible (occlusion).
    var isVisibleOnScreen: Bool { get }
    /// Current panel origin (kept by the coordinator for this session).
    var currentOrigin: CGPoint? { get }
    /// Live screen rectangle and actual display while revealed (proximity).
    var screenPlacement: Pet3DScreenPlacement? { get }
    /// Typed reaction command for this surface's `generation` (coalesced,
    /// revisioned, never waited on; dropped for any other generation). A
    /// stalled bridge call fails the surface with `.pageError`.
    func send(_ command: Pet3DBridgeCommand, generation: Int)
    func close()
}

extension Pet3DSurface {
    var screenPlacement: Pet3DScreenPlacement? { nil }
    func send(_ command: Pet3DBridgeCommand, generation: Int) {}
}

@MainActor
protocol Pet3DSurfaceDelegate: AnyObject {
    /// The page is ready and its transparent background was confirmed; the
    /// panel has just been revealed.
    func surfaceDidBecomeReady(generation: Int)
    func surfaceDidFail(generation: Int, failure: Pet3DFailure)
    func surfaceVisibilityChanged(generation: Int, visible: Bool)
    /// A pointer press on the pet began (true) or ended/cancelled (false).
    func surfaceManualInput(generation: Int, began: Bool)
}

extension Pet3DSurfaceDelegate {
    func surfaceManualInput(generation: Int, began: Bool) {}
}

struct Pet3DSurfaceRequest {
    let generation: Int
    let payload: Pet3DResourcePayload
    /// Last origin this session, if any (clamped to a display again).
    let origin: CGPoint?
    let reducedMotion: Bool
    let species: Pet3DSpecies

    init(generation: Int, payload: Pet3DResourcePayload, origin: CGPoint?, reducedMotion: Bool, species: Pet3DSpecies = .cat) {
        self.generation = generation
        self.payload = payload
        self.origin = origin
        self.reducedMotion = reducedMotion
        self.species = species
    }
}

/// Production surface: one transparent, non-activating, never-key panel
/// hosting the locked-down web view. Ordered in at alpha 0 (and
/// click-through) while loading; revealed only after the page is ready AND a
/// snapshot confirmed its background is transparent.
@MainActor
final class Pet3DWindowSurface: NSObject, Pet3DSurface, Pet3DWebHostDelegate, Pet3DPanelInteraction {
    /// Delay after `ready` before the snapshot, so the first frames are drawn.
    static let probeDelay: TimeInterval = 0.35

    private let generation: Int
    private weak var delegate: Pet3DSurfaceDelegate?
    private let panel: Pet3DPanel
    private let host: Pet3DWebHost
    private let router = Pet3DPointerRouter()
    private var reducedMotion: Bool
    private var active = false
    /// Last activity actually delivered to the page; nil until the first
    /// delivery (the page itself starts running so it can render the
    /// transparency check).
    private var pageActive: Bool?
    private var revealed = false
    private var finished = false
    private var probeTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// Reaction commands: per-channel coalescing and revisions.
    private var bridge = Pet3DBridgeGate()
    private var bridgeTimer: Timer?

    /// Fails without a display, or when the web view cannot be configured.
    static func make(request: Pet3DSurfaceRequest, delegate: Pet3DSurfaceDelegate) -> Result<Pet3DSurface, Pet3DFailure> {
        let displays = NSScreen.screens.map { (frame: $0.frame, visibleFrame: $0.visibleFrame) }
        // A species change makes a new surface at the remembered bottom-left
        // origin, clamped again for this species' panel size.
        let size = Pet3DPlacement.panelSize(for: request.species)
        let origin: CGPoint
        if let saved = request.origin,
           let visible = Pet3DPlacement.visibleFrame(for: CGRect(origin: saved, size: size), displays: displays) {
            origin = Pet3DPlacement.clampedOrigin(saved, size: size, visibleFrame: visible)
        } else if let visible = NSScreen.main?.visibleFrame ?? displays.first?.visibleFrame {
            origin = Pet3DPlacement.defaultOrigin(size: size, visibleFrame: visible)
        } else {
            return .failure(.noDisplay)
        }
        guard let host = Pet3DWebHost(
            frame: NSRect(origin: .zero, size: size), payload: request.payload, species: request.species
        ) else {
            return .failure(.renderingUnavailable)
        }
        return .success(Pet3DWindowSurface(
            request: request, delegate: delegate, host: host, frame: NSRect(origin: origin, size: size)
        ))
    }

    private init(request: Pet3DSurfaceRequest, delegate: Pet3DSurfaceDelegate, host: Pet3DWebHost, frame: NSRect) {
        let size = frame.size
        self.generation = request.generation
        self.delegate = delegate
        self.host = host
        self.reducedMotion = request.reducedMotion
        panel = Pet3DPanel.make(frame: frame)
        super.init()

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizingMask = [.width, .height]
        container.setAccessibilityElement(false)
        host.webView.frame = container.bounds
        host.webView.autoresizingMask = [.width, .height]
        container.addSubview(host.webView)
        panel.contentView = container
        panel.interaction = self
        panel.pressObserver = { [weak self] began in self?.manualPressChanged(began) }
        host.delegate = self
        router.panel = panel

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.occlusionChanged() }
        })
        observers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reclampToDisplay() }
        })
    }

    // MARK: Pet3DSurface

    func start() {
        guard !finished else { return }
        // Invisible and click-through until revealed; ordered in so WebKit
        // renders the page for the transparency check. Never activates.
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        host.load()
    }

    func setActive(_ value: Bool) {
        let wanted = value && revealed && !finished
        if wanted != active {
            active = wanted
            if wanted {
                router.start()
            } else {
                router.stop()
                panel.cancelPress()
            }
        }
        // Also when `active` did not change: an initial inactive state must
        // still pause the page, which starts out running.
        syncPageActivity()
    }

    /// Tells the page to run or pause whenever its known state differs
    /// from `active` (including the unknown initial state).
    private func syncPageActivity() {
        // A retired bridge (stalled WebKit call) means no further page calls.
        guard !finished, revealed, host.isReady, !bridge.isRetired, pageActive != active else { return }
        pageActive = active
        host.call(.setActive, active)
    }

    func setReducedMotion(_ reduced: Bool) {
        reducedMotion = reduced
        guard !bridge.isRetired else { return }
        host.call(.setReducedMotion, reduced)
    }

    var isVisibleOnScreen: Bool { panel.occlusionState.contains(.visible) }

    var currentOrigin: CGPoint? { finished ? nil : panel.frame.origin }

    var screenPlacement: Pet3DScreenPlacement? {
        guard !finished, revealed, panel.isVisible else { return nil }
        return Pet3DScreenPlacement(frame: panel.frame, displayID: Pet3DDisplays.displayID(of: panel.screen))
    }

    func send(_ command: Pet3DBridgeCommand, generation: Int) {
        guard generation == self.generation, !finished, revealed, host.isReady, !bridge.isRetired else { return }
        if let dispatch = bridge.submit(command, now: CACurrentMediaTime()) { deliver(dispatch) }
        scheduleBridgeTimeout()
    }

    func close() {
        guard !finished else { return }
        finished = true
        active = false
        probeTimer?.invalidate()
        probeTimer = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        bridgeTimer?.invalidate()
        bridgeTimer = nil
        bridge.reset()
        panel.pressObserver = nil
        router.stop()
        panel.cancelPress()
        panel.interaction = nil
        host.delegate = nil
        panel.orderOut(nil)
        host.teardown()
        panel.contentView = nil
        panel.close()
    }

    // MARK: Pet3DWebHostDelegate

    func webHost(_ host: Pet3DWebHost, didReceive message: Pet3DMessage) {
        guard !finished else { return }
        switch message {
        case .ready(let info):
            guard !revealed, probeTimer == nil else { return }
            guard info.alpha else { return fail(.renderingUnavailable) }
            host.call(.setReducedMotion, reducedMotion)
            let timer = Timer(timeInterval: Self.probeDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.probeTransparency() }
            }
            RunLoop.main.add(timer, forMode: .common)
            probeTimer = timer
        case .hit(let geometry):
            if active { router.geometry = geometry }
        case .pageError:
            fail(.pageError)
        case .contextLost:
            fail(.renderingUnavailable)
        }
    }

    func webHost(_ host: Pet3DWebHost, didFail failure: Pet3DFailure) {
        fail(failure)
    }

    /// Fail closed: a malformed message (e.g. a bad `hit` update) drops the
    /// last valid silhouette at once instead of letting it route clicks
    /// until it goes stale.
    func webHostDidRejectMessage(_ host: Pet3DWebHost) {
        guard !finished else { return }
        router.invalidateGeometry()
    }

    // MARK: Transparency check (public API only)

    private func probeTransparency() {
        probeTimer = nil
        guard !finished, !revealed else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        host.webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            MainActor.assumeIsolated { self?.finishProbe(image) }
        }
    }

    private func finishProbe(_ image: NSImage?) {
        guard !finished, !revealed else { return }
        var rect = NSRect.zero
        let alphas = image?.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            .flatMap(Pet3DTransparencyProbe.alphas(of:)) ?? []
        switch Pet3DTransparencyProbe.verdict(alphas: alphas) {
        case .transparent:
            revealed = true
            // Paused (inactive) until the coordinator activates it, so a
            // reveal while covered, asleep or switched away never animates.
            syncPageActivity()
            panel.alphaValue = 1
            delegate?.surfaceDidBecomeReady(generation: generation)
        case .opaque:
            fail(.transparencyUnavailable)
        case .unknown:
            fail(.transparencyUnverified)
        }
    }

    // MARK: Pet3DPanelInteraction

    func panelShouldAcceptPress(at screenPoint: NSPoint) -> Bool {
        active && router.decide(screenPoint: screenPoint).isHit
    }

    func panelDragBegan() {
        guard !bridge.isRetired else { return }
        host.call(.setHeld, true)
    }

    func panelPressEnded(dragged: Bool, cancelled: Bool) {
        guard !bridge.isRetired else { return }
        if dragged {
            host.call(.setHeld, false)
        } else if !cancelled, active {
            host.call(.poke)
        }
    }

    func panelClampedOrigin(_ proposed: NSPoint, pointer: NSPoint) -> NSPoint {
        let displays = NSScreen.screens.map { (frame: $0.frame, visibleFrame: $0.visibleFrame) }
        guard let visible = displays.first(where: { $0.frame.contains(pointer) })?.visibleFrame
            ?? Pet3DPlacement.visibleFrame(for: panel.frame, displays: displays)
        else { return panel.frame.origin }
        return Pet3DPlacement.clampedOrigin(proposed, size: panel.frame.size, visibleFrame: visible)
    }

    // MARK: Private

    /// Manual input outranks every reaction cue (see `Pet3DReactionDirector`).
    private func manualPressChanged(_ began: Bool) {
        guard !finished else { return }
        delegate?.surfaceManualInput(generation: generation, began: began)
    }

    /// Fire-and-forget: a failed acknowledgement frees the channel at once;
    /// a missing one past `Pet3DBridgeGate.acknowledgementTimeout` retires
    /// the bridge and closes this surface (WebKit cannot cancel the call).
    private func deliver(_ dispatch: Pet3DBridgeGate.Dispatch) {
        let sent = host.send(dispatch) { [weak self] applied in
            self?.bridgeAcknowledged(dispatch, applied: applied)
        }
        if !sent { bridgeAcknowledged(dispatch, applied: false) }
    }

    private func bridgeAcknowledged(_ dispatch: Pet3DBridgeGate.Dispatch, applied: Bool) {
        guard !finished, !bridge.isRetired else { return }
        if let next = bridge.acknowledge(dispatch, applied: applied, now: CACurrentMediaTime()) { deliver(next) }
        scheduleBridgeTimeout()
    }

    /// One timer while any reaction call is outstanding (its timeout), or
    /// at once when the bridge just retired, so the failure is reported on
    /// its own main-loop turn, never inside a reaction or lifecycle call.
    private func scheduleBridgeTimeout() {
        bridgeTimer?.invalidate()
        bridgeTimer = nil
        guard !finished else { return }
        let delay: TimeInterval
        if bridge.isRetired {
            delay = 0
        } else if let timeout = bridge.nextExpiry {
            delay = max(0.05, timeout - CACurrentMediaTime())
        } else {
            return
        }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.bridgeTimedOut() }
        }
        RunLoop.main.add(timer, forMode: .common)
        bridgeTimer = timer
    }

    /// A stalled call cannot be cancelled: no further command may use this
    /// web view, so the surface fails closed (the coordinator closes it and
    /// ignores its late completions; only a retry makes a new web view).
    private func bridgeTimedOut() {
        bridgeTimer = nil
        guard !finished else { return }
        bridge.retireIfStalled(now: CACurrentMediaTime())
        guard bridge.isRetired else { return scheduleBridgeTimeout() }
        fail(.pageError)
    }

    private func occlusionChanged() {
        guard !finished, revealed else { return }
        delegate?.surfaceVisibilityChanged(generation: generation, visible: isVisibleOnScreen)
    }

    /// Display added, removed or rearranged: keep the whole panel on one.
    private func reclampToDisplay() {
        guard !finished else { return }
        let displays = NSScreen.screens.map { (frame: $0.frame, visibleFrame: $0.visibleFrame) }
        guard let visible = Pet3DPlacement.visibleFrame(for: panel.frame, displays: displays) else { return }
        let origin = Pet3DPlacement.clampedOrigin(panel.frame.origin, size: panel.frame.size, visibleFrame: visible)
        if origin != panel.frame.origin {
            panel.cancelPress()
            panel.setFrameOrigin(origin)
        }
    }

    /// Reported once; the coordinator then closes this surface. No reload.
    private func fail(_ failure: Pet3DFailure) {
        guard !finished else { return }
        router.forcePass()
        delegate?.surfaceDidFail(generation: generation, failure: failure)
    }
}
