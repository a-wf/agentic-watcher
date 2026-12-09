import AppKit
import Combine
import QuartzCore

// Only event type and the injected mouse position are needed by sendEvent.
struct NSEvent {
    enum Kind {
        case leftMouseDown, leftMouseDragged, leftMouseUp
        case rightMouseDown, rightMouseDragged, rightMouseUp
        case otherMouseDown, otherMouseDragged, otherMouseUp, scrollWheel, other
    }
    var type: Kind
    static var mouseLocation: NSPoint { .zero }
    static var pressedMouseButtons: Int { 0 }
}

// The XCTest source harness appends the production router, surface methods,
// and WebKit delegate methods. The doubles supply inputs and record outputs only.
@MainActor
final class Pet3DPanel {
    // Production press state is inserted here.
    struct Content { let bounds = CGRect(x: 0, y: 0, width: 240, height: 200) }
    let contentView: Content? = Content()
    let frame = CGRect(x: 20, y: 30, width: 240, height: 200)
    let isVisible = true
    var alphaValue: CGFloat = 0
    var ignoresMouseEvents = true
    var eventMouse = NSPoint.zero
    var isPressActive: Bool { press != nil }
    func setFrameOrigin(_ origin: NSPoint) {}
    fileprivate func recordUnhandledEvent(_ event: NSEvent) {}
}

@MainActor
final class Pet3DWebHost {
    enum Command: Equatable { case setActive, setHeld, poke, setReducedMotion }
    var isReady = true
    private(set) var activity: [Bool] = []
    private(set) var reactions: [Command] = []
    private(set) var holds: [Bool] = []
    let transport = HeadlessPet3DWebHost()
    func call(_ command: Command, _ value: Bool? = nil) {
        if command == .setActive, let value { activity.append(value) }
        else { reactions.append(command) }
        if command == .setHeld, let value { holds.append(value) }
    }

    func send(_ dispatch: Pet3DBridgeGate.Dispatch, completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        transport.isReady = isReady
        return transport.send(dispatch, completion: completion)
    }
}

@MainActor
final class HeadlessPet3DSurface {
    struct Delegate {
        let ready: (Int) -> Void
        func surfaceDidBecomeReady(generation: Int) { ready(generation) }
    }

    let panel = Pet3DPanel()
    let host = Pet3DWebHost()
    let router = Pet3DPointerRouter()
    let generation = 23
    var delegate: Delegate?
    var active = false
    var pageActive: Bool?
    var screenPlacement: Pet3DScreenPlacement? { nil }
    var revealed = false
    var finished = false
    var failure: Pet3DFailure?
    var reducedMotion = false
    var probeTimer: Timer?
    static let probeDelay = 0.35
    func probeTransparency() { preconditionFailure("No snapshot scheduled in pointer-only probe") }
    fileprivate var bridge = Pet3DBridgeGate()
    fileprivate var bridgeTimer: Timer?
    func fail(_ failure: Pet3DFailure) { self.failure = failure }
}

@MainActor
protocol Pet3DPanelInteraction: AnyObject {
    func panelShouldAcceptPress(at screenPoint: NSPoint) -> Bool
    func panelDragBegan()
    func panelPressEnded(dragged: Bool, cancelled: Bool)
    func panelClampedOrigin(_ proposed: NSPoint, pointer: NSPoint) -> NSPoint
}

extension HeadlessPet3DSurface: Pet3DPanelInteraction {
    func panelClampedOrigin(_ proposed: NSPoint, pointer: NSPoint) -> NSPoint { proposed }
}

// These callback values are normally created by WebKit. No WebKit view,
// networking or framework-private object construction is needed.
private var bridgeClock: CFTimeInterval?
private func CACurrentMediaTime() -> CFTimeInterval { bridgeClock ?? QuartzCore.CACurrentMediaTime() }
private func bridgeWallClock() -> TimeInterval { 1_800_000_000 + (bridgeClock ?? 0) }

final class WKWebView {
    struct Call {
        let source: String
        let arguments: [String: Any]
        let mainFrame: Bool
        let world: World
        let completion: (Result<Any, Error>) -> Void
    }
    enum World { case page }
    private(set) var requests: [URLRequest] = []
    private(set) var calls: [Call] = []
    func load(_ request: URLRequest) { requests.append(request) }
    func callAsyncJavaScript(
        _ source: String, arguments: [String: Any], in frame: Any?, in world: World,
        completionHandler: @escaping (Result<Any, Error>) -> Void
    ) {
        calls.append(Call(source: source, arguments: arguments, mainFrame: frame == nil, world: world, completion: completionHandler))
    }
}

struct WKFrameInfo {
    struct Origin { let `protocol`: String; let host: String; let port: Int }
    let isMainFrame: Bool
    let securityOrigin: Origin
}

struct WKNavigationAction {
    let targetFrame: WKFrameInfo?
    let request: URLRequest
    let shouldPerformDownload: Bool
}

struct WKNavigationResponse {
    let isForMainFrame: Bool
    let canShowMIMEType: Bool
    let response: URLResponse
}

enum WKNavigationActionPolicy { case allow, cancel }
enum WKNavigationResponsePolicy { case allow, cancel }
struct WKUserScript {
    enum InjectionTime { case atDocumentStart }
    let source: String
    let injectionTime: InjectionTime
    let forMainFrameOnly: Bool
}

final class WKUserContentController {
    private(set) var scripts: [WKUserScript] = []
    func addUserScript(_ script: WKUserScript) { scripts.append(script) }
}

struct PreviewWebConfiguration {
    let userContentController = WKUserContentController()
}

struct WKScriptMessage {
    let name: String
    let webView: WKWebView?
    let frameInfo: WKFrameInfo
    let body: Any
}

@MainActor
final class HeadlessPet3DWebHost {
    struct Delegate {
        var receive: (Pet3DMessage) -> Void
        var reject: () -> Void
        func webHost(_ host: HeadlessPet3DWebHost, didReceive message: Pet3DMessage) { receive(message) }
        func webHostDidRejectMessage(_ host: HeadlessPet3DWebHost) { reject() }
    }

    static let messageName = "pet3d"
    let webView = WKWebView()
    var delegate: Delegate?
    var isReady = false
    private var torn = false
    private var failed = false
    private var navigationAllowance = 0
    func fail(_ failure: Pet3DFailure) { failed = true }
}

// Only the coordinator's lifecycle state is stubbed; the source harness
// appends its actual reaction forwarding methods and the full director.
@MainActor
final class Pet3DCoordinator {
    var isShutDown = false
    var state = Pet3DState.shown
    var isActive: Bool { state == .shown }
    var generation: Int { surface?.generation ?? 0 }
    var surface: HeadlessPet3DSurface? = HeadlessPet3DSurface()
}

@MainActor
private final class KeyboardPoll: Pet3DCancellable {
    private var action: (@MainActor () -> Void)?

    init(_ action: @escaping @MainActor () -> Void) { self.action = action }
    func cancel() { action = nil }
    func fire() {
        let callback = action
        action = nil
        callback?()
    }
}

/// No watcher snapshots are emitted in the keyboard check. Stand-ins avoid
/// linking CAMCore in the standalone source harness; keyboard handling,
/// arbitration, command delivery and expiry all run production code.
struct PetExpressionSnapshot {}
struct Pet3DWatcherSettings {
    static let standard = Self()
}
struct Pet3DWatcherReducer {
    mutating func rebaseline(_ snapshot: PetExpressionSnapshot?, settings: Pet3DWatcherSettings) {}
    mutating func absorb(_ snapshot: PetExpressionSnapshot, settings: Pet3DWatcherSettings) {
        preconditionFailure("No watcher input in the keyboard check")
    }
    mutating func cue(for snapshot: PetExpressionSnapshot, settings: Pet3DWatcherSettings, now: Date) -> Pet3DCue? {
        preconditionFailure("No watcher input in the keyboard check")
    }
    static func pose(snapshot: PetExpressionSnapshot?, settings: Pet3DWatcherSettings, now: Date)
        -> (pose: Pet3DPose, recheckAt: Date?) {
        precondition(snapshot == nil, "No watcher input in the keyboard check")
        return (.neutral, nil)
    }
}

@main
enum Pet3DInteractionChecks {
    @MainActor
    static func main() throws {
        if CommandLine.arguments.count == 3 {
            let species = try require(Pet3DSpecies(rawValue: CommandLine.arguments[1]))
            try selectionScriptAndMeshPointerRoute(species, fixture: CommandLine.arguments[2])
            print("PASS pet3d-native-picker: surface request reached production JS; mesh hit, gap and outside routed")
            return
        }
        invalidationRejectsNewPressAndRetainsAcceptedPress()
        try firstInactiveRevealPausesPageBeforeReady()
        try opaqueOrMissingSnapshotKeepsPanelHidden()
        print("PASS pet3d-interaction: invalidation, press release, and initial page pause")
        print("PASS pet3d-transparency: opaque, unsampleable, and missing snapshots fail closed")
        try navigationAllowsOnlyOneAppMainFrameLoad()
        messageGatesRequireAppOriginMainFrameAndSender()
        print("PASS pet3d-webhost: navigation and message-origin policies")
        speciesInjectionIsFixedAndMainFrameOnly()
        pressReactionsOnlySendHopForCompletedActiveClick()
        print("PASS pet3d-day3: fixed document-start species and native click/hold commands")
        reactionBridgeDispatchesLatestWithoutWaitingForWebKit()
        reactionBridgeTimeoutReportsPageErrorWithoutReleasingWork()
        print("PASS pet3d-day4: bounded structured dispatch, transport deadline, coalescing, timeout retirement and late ack")
        keyboardPayloadIsIndependentOfKeyDownTime()
        print("PASS pet3d-keyboard: identical native WebKit payloads from distinct inferred key-down times")
    }

    @MainActor
    private static func keyboardPayloadIsIndependentOfKeyDownTime() {
        // Each run samples twice at the same uptime and dispatches with the
        // same clocks and revision history. Only the inferred event time differs.
        func capture(elapsedAtSecondSample: Double) -> WKWebView.Call {
            let coordinator = Pet3DCoordinator()
            guard let surface = coordinator.surface else { preconditionFailure("Expected headless surface") }
            surface.revealed = true
            let web = surface.host.transport.webView
            var elapsed = 20.0
            var samples: [Double] = []
            var poll: KeyboardPoll?
            bridgeClock = 100
            let director = Pet3DReactionDirector(inputs: .init(
                snapshots: Empty<PetExpressionSnapshot, Never>(completeImmediately: false).eraseToAnyPublisher(),
                settings: { .standard },
                settingsChanges: Empty<Void, Never>(completeImmediately: false).eraseToAnyPublisher(),
                peer: { nil }, peerChanges: Empty<Void, Never>(completeImmediately: false).eraseToAnyPublisher(),
                keyboardSource: {
                    samples.append(elapsed)
                    return elapsed
                },
                now: { Date(timeIntervalSince1970: bridgeWallClock()) }, uptime: { CACurrentMediaTime() },
                schedule: { delay, action in
                    precondition(delay == 1, "Only the keyboard poll should be scheduled")
                    let timer = KeyboardPoll(action)
                    poll = timer
                    return timer
                }
            ), host: coordinator)
            defer {
                director.shutdown()
                bridgeClock = nil
            }
            director.activityChanged(active: true, generation: surface.generation, reducedMotion: false)
            director.setKeyboardEnabled(true)
            let initial = web.calls
            precondition(!initial.isEmpty)
            for call in initial { call.completion(.success(true)) }
            guard let timer = poll else { preconditionFailure("Expected the keyboard poll") }
            bridgeClock = 101
            elapsed = elapsedAtSecondSample
            timer.fire()
            precondition(samples == [20, elapsedAtSecondSample], "Both synthetic samples must reach the director")
            precondition(web.calls.count == initial.count + 1, "A sample must produce exactly one transport call")
            precondition(web.requests.isEmpty, "The keyboard path must not initiate a WebKit load")
            return web.calls[initial.count]
        }

        let early = capture(elapsedAtSecondSample: 0.683)
        let late = capture(elapsedAtSecondSample: 0.137)
        precondition(early.source == late.source, "Never interpolate keyboard data into script source")
        let expectedScript = """
        const api = window.pet3dNative; if (!api || typeof api[fn] !== 'function') { return false; } return api[fn](a, b, rev, exp) === true;
        """
        precondition(early.source == expectedScript, "Only the fixed reaction script may cross")
        precondition(early.mainFrame && late.mainFrame && early.world == .page && late.world == .page)
        let earlyArgs = early.arguments as NSDictionary
        let lateArgs = late.arguments as NSDictionary
        precondition(earlyArgs.isEqual(lateArgs), "Compare the complete payload, including all timing and revision fields")
        precondition(Set(early.arguments.keys) == ["fn", "a", "b", "rev", "exp"], "No raw key, text, or elapsed field")
        precondition(early.arguments["fn"] as? String == "setActivityPulse" && early.arguments["a"] as? Bool == true)
        precondition((799...800).contains(early.arguments["b"] as? Int ?? -1), "Bounded remaining life only")
        precondition(early.arguments["exp"] as? Int == 1_800_000_101_800, "Expiry is based on submit time, not key-down time")
        precondition((early.arguments["rev"] as? Int ?? 0) > 0)
    }

    @MainActor
    private static func reactionBridgeDispatchesLatestWithoutWaitingForWebKit() {
        let surface = HeadlessPet3DSurface()
        let web = surface.host.transport.webView
        let generation = surface.generation
        bridgeClock = 100
        defer { bridgeClock = nil }
        surface.send(.playCue(.perk), generation: generation)
        precondition(web.calls.isEmpty, "Unrevealed surface must not send")
        surface.revealed = true
        surface.send(.playCue(.perk), generation: generation - 1)
        precondition(web.calls.isEmpty, "Stale generation must not send")
        surface.send(.playCue(.perk), generation: generation)
        surface.send(.playCue(.waveBow), generation: generation)
        bridgeClock = 101.25
        surface.send(.playCue(.nod), generation: generation)
        surface.send(.setActivityPulse(true), generation: generation)
        precondition(web.calls.count == 2 && surface.hasBridgeTimeout, "Different lane runs while cue lane is stalled")
        let pulse = web.calls[1]
        precondition(Set(pulse.arguments.keys) == ["fn", "a", "b", "rev", "exp"])
        precondition(pulse.arguments["fn"] as? String == "setActivityPulse" && pulse.arguments["a"] as? Bool == true)
        precondition((799...800).contains(pulse.arguments["b"] as? Int ?? -1))
        precondition(pulse.arguments["exp"] as? Int == 1_800_000_102_050, "Only the fixed pulse expiry crosses")
        precondition(pulse.arguments["rev"] as? Int == 2)
        precondition(pulse.source == web.calls[0].source, "Fixed script source; only structured arguments vary")
        surface.panelDragBegan()
        surface.panelPressEnded(dragged: true, cancelled: false)
        precondition(surface.host.holds == [true, false], "Direct interaction cannot wait behind reaction ack")
        bridgeClock = 101.875
        web.calls[0].completion(.success(true))
        precondition(web.calls.map { $0.arguments["rev"] as? Int } == [1, 2, 3])
        precondition(web.calls[2].arguments["a"] as? String == "nod", "Dispatch newest only")
        let remaining = web.calls[2].arguments["b"] as? Int ?? -1
        precondition((574...575).contains(remaining), "Cue carries only its remaining life at dispatch")
        precondition((web.calls[2].arguments["exp"] as? Int ?? 0) > 0)
        surface.send(.playCue(nil), generation: generation)
        web.calls[0].completion(.success(true))
        precondition(web.calls.count == 3, "A stale acknowledgement cannot release the current revision")
        web.calls[2].completion(.success(true))
        precondition(web.calls.count == 4 && web.calls[3].arguments["a"] as? String == "none")
        web.calls[3].completion(.success(true))
        pulse.completion(.success(true))
        precondition(!surface.hasBridgeTimeout, "No timer remains once all calls are acknowledged")

        bridgeClock = 102
        for command in [Pet3DBridgeCommand.playCue(.look), .setActivityPulse(true)] {
            let timed = Pet3DBridgeGate.Dispatch(command: command, revision: 5, expiresAt: 102)
            let didSend = surface.host.transport.send(timed) { _ in preconditionFailure("Not dispatched") }
            precondition(!didSend, "WebHost must re-check the deadline at actual send for \(command)")
        }
        precondition(web.calls.count == 4, "No expired command reaches JS")
        precondition(web.requests.isEmpty, "Reaction dispatch does not initiate navigation or a request")
    }

    @MainActor
    private static func reactionBridgeTimeoutReportsPageErrorWithoutReleasingWork() {
        let surface = HeadlessPet3DSurface()
        let web = surface.host.transport.webView
        surface.revealed = true
        bridgeClock = 200
        defer { bridgeClock = nil }
        surface.send(.setPose(.work), generation: surface.generation)
        precondition(surface.hasBridgeTimeout, "Even an in-flight call without pending work is timed")
        surface.send(.setPose(.review), generation: surface.generation)
        surface.send(.setActivityPulse(true), generation: surface.generation)
        precondition(web.calls.count == 2)
        bridgeClock = 202
        surface.fireBridgeTimeout()
        precondition(surface.failure == .pageError && surface.bridge.isRetired && !surface.hasBridgeTimeout,
                     "Stall retires the surface and requests the page-error lifecycle")
        web.calls[0].completion(.success(true))
        web.calls[1].completion(.success(true))
        surface.send(.setPose(.idle), generation: surface.generation)
        surface.send(.playCue(.nod), generation: surface.generation)
        surface.setActive(true)
        surface.panelDragBegan()
        surface.panelPressEnded(dragged: true, cancelled: false)
        precondition(web.calls.count == 2 && surface.host.activity.isEmpty && surface.host.holds.isEmpty,
                     "Retired surface cannot use the old bridge even if callbacks now complete")
    }

    @MainActor
    private static func invalidationRejectsNewPressAndRetainsAcceptedPress() {
        let surface = HeadlessPet3DSurface()
        let (router, panel) = (surface.router, surface.panel)
        let hit = CGPoint(x: 54, y: 189)
        var buttons = 0
        surface.active = true
        panel.alphaValue = 1
        router.panel = panel
        router.mouseLocation = { hit }
        router.pressedButtons = { buttons }
        router.now = { 20.10 }
        let geometry = Pet3DHitGeometry(
            sequence: 1, viewSize: CGSize(width: 240, height: 200),
            circles: [.init(x: 34, y: 41, r: 8)], receivedAt: 20
        )
        router.geometry = geometry
        router.start()
        defer { router.stop() }
        panel.interaction = surface
        panel.eventMouse = hit
        assert(surface.panelShouldAcceptPress(at: hit) && router.capturing)

        surface.webHostDidRejectMessage(surface.host)
        assert(router.geometry == nil && router.decide(screenPoint: hit) == .noGeometry,
               "A malformed update must revoke even fresh geometry for the next press")
        assert(!surface.panelShouldAcceptPress(at: hit))
        assert(!router.capturing && panel.ignoresMouseEvents, "Click-through must not wait for a poll")
        buttons = 1 // Press began elsewhere while there was no usable geometry.
        router.geometry = geometry
        router.tick()
        assert(!router.capturing, "New geometry must not grab a press that started elsewhere")
        buttons = 0
        router.tick()
        assert(router.capturing, "A fresh hit with no buttons held should route again")

        var handledEnds = 0
        panel.pressObserver = { if !$0 { handledEnds += 1 } }
        for (index, deliveredMouseUp) in [true, false].enumerated() {
            panel.sendEvent(.init(type: .leftMouseDown))
            assert(panel.isPressActive, "Production mouse-down must latch the accepted hit")
            buttons = 1
            surface.webHostDidRejectMessage(surface.host)
            assert(router.geometry == nil && router.decide(screenPoint: hit) == .noGeometry)
            assert(router.capturing && !panel.ignoresMouseEvents, "The existing drag must stay latched")
            router.tick()
            assert(router.capturing && panel.isPressActive)

            if deliveredMouseUp { panel.sendEvent(.init(type: .leftMouseUp)) }
            buttons = 0
            router.tick()
            assert(!panel.isPressActive && !router.capturing && panel.ignoresMouseEvents,
                   "Mouse-up or an observed release must restore click-through without geometry")
            assert(handledEnds == index + 1, "Exactly one end for each delivered or observed mouse-up")
            assert(surface.host.reactions == [.poke], "Observed release cancels without another hop")

            router.geometry = geometry
            router.tick()
            assert(router.capturing)
        }
    }

    @MainActor
    private static func firstInactiveRevealPausesPageBeforeReady() throws {
        let surface = HeadlessPet3DSurface()
        var commandsAtReady: [Bool]?
        surface.delegate = .init { _ in commandsAtReady = surface.host.activity }
        defer { surface.delegate = nil; surface.router.stop() }
        surface.setActive(false)
        assert(surface.host.activity.isEmpty, "The page may run for the transparency probe")
        surface.completeProbe(try snapshot(side: 16))
        assert(surface.failure == nil && surface.panel.alphaValue == 1)
        assert(commandsAtReady == [false], "A newly revealed inactive page must receive pause before notifying readiness")
        assert(!surface.router.isRunning)
        surface.setActive(false)
        assert(surface.host.activity == [false], "Repeated inactive delivery should not resend pause")
        surface.setActive(true)
        assert(surface.host.activity == [false, true], "Activation should resume the page")
    }

    @MainActor
    private static func opaqueOrMissingSnapshotKeepsPanelHidden() throws {
        let cases: [(NSImage?, Pet3DFailure)] = [
            (try snapshot(side: 16, opaqueCorner: true), .transparencyUnavailable),
            (try snapshot(side: 4), .transparencyUnverified),
            (nil, .transparencyUnverified),
        ]
        for (image, failure) in cases {
            let surface = HeadlessPet3DSurface()
            var readyCalls = 0
            surface.delegate = .init { _ in readyCalls += 1 }
            surface.completeProbe(image)
            assert(surface.failure == failure, "Expected \(failure), got \(String(describing: surface.failure))")
            assert(!surface.revealed && surface.panel.alphaValue == 0 && surface.panel.ignoresMouseEvents,
                   "An opaque or unverifiable snapshot must never reveal the panel")
            assert(readyCalls == 0 && surface.host.activity.isEmpty && !surface.router.isRunning)
        }
    }

    private static func snapshot(side: Int, opaqueCorner: Bool = false) throws -> NSImage {
        let size = CGSize(width: side, height: side)
        let context = try require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.clear(CGRect(origin: .zero, size: size))
        if opaqueCorner {
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 3, y: 3, width: 3, height: 3))
        }
        return NSImage(cgImage: try require(context.makeImage()), size: size)
    }

    @MainActor
    private static func navigationAllowsOnlyOneAppMainFrameLoad() throws {
        let host = HeadlessPet3DWebHost()
        let local = try require(URL(string: "pet3d://app/index.html"))
        let foreign = try require(URL(string: "pet3d://foreign/index.html"))
        let origin = WKFrameInfo.Origin(protocol: "pet3d", host: "app", port: 0)
        let main = WKFrameInfo(isMainFrame: true, securityOrigin: origin)
        let subframe = WKFrameInfo(isMainFrame: false, securityOrigin: origin)
        func action(_ url: URL, _ frame: WKFrameInfo?, download: Bool = false) -> [WKNavigationActionPolicy] {
            var decisions: [WKNavigationActionPolicy] = []
            host.webView(host.webView, decidePolicyFor: WKNavigationAction(
                targetFrame: frame, request: URLRequest(url: url), shouldPerformDownload: download
            )) { decisions.append($0) }
            return decisions
        }
        assert(action(local, main) == [.cancel], "An unrequested navigation is denied")
        host.load()
        assert(host.webView.requests.map(\.url) == [local])
        assert(action(foreign, main) == [.cancel], "Foreign origin must be denied even with navigation allowance")
        assert(action(local, subframe) == [.cancel], "Local subframe must be denied")
        assert(action(local, nil) == [.cancel], "A navigation with no target frame must be denied")
        assert(action(local, main, download: true) == [.cancel], "Local downloads must be denied")
        assert(action(local, main) == [.allow], "Rejected actions must not spend the single allowance")
        assert(action(local, main) == [.cancel], "Repeat navigation must be denied")

        func response(_ url: URL, main: Bool = true, displayable: Bool = true) -> [WKNavigationResponsePolicy] {
            var decisions: [WKNavigationResponsePolicy] = []
            let content = URLResponse(url: url, mimeType: "text/html", expectedContentLength: 0, textEncodingName: "utf-8")
            host.webView(host.webView, decidePolicyFor: WKNavigationResponse(
                isForMainFrame: main, canShowMIMEType: displayable, response: content
            )) { decisions.append($0) }
            return decisions
        }
        assert(response(local) == [.allow])
        assert(response(foreign) == [.cancel])
        assert(response(local, main: false) == [.cancel])
        assert(response(local, displayable: false) == [.cancel])
    }

    @MainActor
    private static func messageGatesRequireAppOriginMainFrameAndSender() {
        let host = HeadlessPet3DWebHost()
        var messages: [Pet3DMessage] = []
        var rejections = 0
        host.delegate = .init(receive: { messages.append($0) }, reject: { rejections += 1 })
        let ready: [String: Any] = ["type": "ready", "alpha": true, "w": 240, "h": 200, "colliders": 1]
        let malformed: [String: Any] = ["type": "hit", "seq": true]
        func deliver(
            _ body: Any, scheme: String = "pet3d", domain: String = "app", port: Int = 0,
            main: Bool = true, sender: WKWebView? = nil, name: String = "pet3d"
        ) {
            host.userContentController(WKUserContentController(), didReceive: WKScriptMessage(
                name: name, webView: sender ?? host.webView,
                frameInfo: WKFrameInfo(isMainFrame: main, securityOrigin: .init(protocol: scheme, host: domain, port: port)),
                body: body
            ))
        }
        deliver(ready, scheme: "https")
        deliver(ready, domain: "foreign")
        deliver(ready, port: 80)
        deliver(ready, main: false)
        deliver(ready, sender: WKWebView())
        deliver(ready, name: "other")
        deliver(malformed, domain: "foreign")
        assert(!host.isReady && messages.isEmpty && rejections == 0,
               "Untrusted senders must neither deliver nor invalidate geometry")

        deliver(ready)
        assert(host.isReady && messages == [.ready(.init(alpha: true, viewSize: CGSize(width: 240, height: 200), colliders: 1))])
        deliver(malformed)
        assert(messages.count == 1 && rejections == 1, "Only malformed messages from the trusted frame are reported")
    }

    @MainActor
    private static func speciesInjectionIsFixedAndMainFrameOnly() {
        let tokens = ["cat", "dog", "dragon", "wolf", "tiger", "spider", "owl"]
        assert(Set(Pet3DSpecies.allCases.map(\.rawValue)) == Set(tokens))
        for token in tokens {
            let host = HeadlessPet3DWebHost()
            let configuration = PreviewWebConfiguration()
            host.configureSpecies(Pet3DSpecies(rawValue: token)!, configuration: configuration)
            let scripts = configuration.userContentController.scripts
            assert(scripts.count == 1)
            assert(scripts[0].injectionTime == .atDocumentStart && scripts[0].forMainFrameOnly)
            assert(scripts[0].source == "Object.defineProperty(window, 'pet3dSpecies', { value: '\(token)' });")
        }
    }

    @MainActor
    private static func selectionScriptAndMeshPointerRoute(_ species: Pet3DSpecies, fixture: String) throws {
        func script(for species: Pet3DSpecies) throws -> String {
            let configuration = PreviewWebConfiguration()
            HeadlessPet3DWebHost().configureSpecies(species, configuration: configuration)
            let scripts = configuration.userContentController.scripts
            precondition(scripts.count == 1 && scripts[0].injectionTime == .atDocumentStart && scripts[0].forMainFrameOnly)
            return try require(scripts.first).source
        }
        let input = Pipe(), output = Pipe()
        let node = Process()
        node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        node.arguments = ["node", fixture]
        node.standardInput = input
        node.standardOutput = output
        let scripts = try JSONEncoder().encode([script(for: species), script(for: .spider)])
        try node.run()
        input.fileHandleForWriting.write(scripts)
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        node.waitUntilExit()
        if node.terminationStatus == 127 { exit(77) }
        precondition(node.terminationStatus == 0, "Node must execute the native script in the real renderer")
        let result = try require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        precondition(result["owl"] as? String == species.rawValue)

        let surface = HeadlessPet3DSurface(), host = surface.host.transport
        let (router, panel) = (surface.router, surface.panel)
        let screenSize = CGSize(width: 240, height: 200)
        let now: TimeInterval = 300
        bridgeClock = now
        defer { router.stop(); host.delegate = nil; bridgeClock = nil }
        surface.active = true
        panel.alphaValue = 1
        panel.interaction = surface
        router.panel = panel
        router.mouseLocation = { panel.eventMouse }
        router.pressedButtons = { 0 }
        router.now = { now }
        router.start()

        // Run the actual WebHost validator and surface message receiver before
        // polling; do not copy circles directly into the pointer router.
        host.isReady = true
        host.delegate = .init(receive: { surface.webHost(surface.host, didReceive: $0) },
                              reject: { preconditionFailure("The page's hit message must be accepted") })
        host.userContentController(WKUserContentController(), didReceive: WKScriptMessage(
            name: HeadlessPet3DWebHost.messageName, webView: host.webView,
            frameInfo: .init(isMainFrame: true, securityOrigin: .init(protocol: "pet3d", host: "app", port: 0)),
            body: try require(result["message"])
        ))
        precondition(router.geometry?.viewSize == screenSize && router.geometry?.circles.isEmpty == false)

        var pressChanges: [Bool] = []
        panel.pressObserver = { pressChanges.append($0) }
        let samples: [(String, Pet3DHitDecision)] = [("gap", .miss), ("outside", .outsideView), ("hit", .hit)]
        for (name, expected) in samples {
            let css = try require(result[name] as? [Double])
            precondition(css.count == 2)
            panel.eventMouse = CGPoint(x: panel.frame.minX + css[0], y: panel.frame.maxY - css[1])
            router.tick()
            precondition(router.decide(screenPoint: panel.eventMouse) == expected, "Incorrect router decision for \(name)")
            precondition(panel.ignoresMouseEvents == !expected.isHit)
            panel.sendEvent(.init(type: .leftMouseDown))
            precondition(panel.isPressActive == expected.isHit, "Incorrect event acceptance for \(name)")
            panel.sendEvent(.init(type: .leftMouseUp))
            precondition(!panel.isPressActive)
            precondition(surface.host.reactions == (expected.isHit ? [.poke] : []), "Only a real hit may poke")
        }
        precondition(pressChanges == [true, false], "Gap/outside must not notify manual input")
    }

    @MainActor
    private static func pressReactionsOnlySendHopForCompletedActiveClick() {
        let surface = HeadlessPet3DSurface()
        surface.panelPressEnded(dragged: false, cancelled: false)
        assert(surface.host.reactions.isEmpty, "Inactive press must not hop")

        surface.active = true
        surface.panelPressEnded(dragged: false, cancelled: true)
        assert(surface.host.reactions.isEmpty, "Cancelled press must not hop")
        surface.panelPressEnded(dragged: false, cancelled: false)
        assert(surface.host.reactions == [.poke])

        for cancelled in [false, true] {
            surface.panelDragBegan()
            surface.panelPressEnded(dragged: true, cancelled: cancelled)
        }
        assert(surface.host.reactions == [.poke, .setHeld, .setHeld, .setHeld, .setHeld])
        assert(surface.host.holds == [true, false, true, false], "Both ends of a drag clear the hold")
    }

    private enum Unavailable: Error { case bitmap }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw Unavailable.bitmap }
        return value
    }
}
