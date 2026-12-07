import AppKit
import QuartzCore

// The XCTest source harness appends the production router, surface methods,
// and WebKit delegate methods. The doubles supply inputs and record outputs only.
@MainActor
final class Pet3DPanel {
    struct Content { let bounds = CGRect(x: 0, y: 0, width: 240, height: 200) }
    let contentView: Content? = Content()
    let frame = CGRect(x: 20, y: 30, width: 240, height: 200)
    let isVisible = true
    var alphaValue: CGFloat = 0
    var ignoresMouseEvents = true
    var isPressActive = false
    private(set) var cancellations = 0

    func cancelPress() {
        if isPressActive { cancellations += 1 }
        isPressActive = false
    }
}

@MainActor
final class Pet3DWebHost {
    enum Command: Equatable { case setActive, setHeld, poke }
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
    var revealed = false
    var finished = false
    var failure: Pet3DFailure?
    fileprivate var bridge = Pet3DBridgeGate()
    fileprivate var bridgeTimer: Timer?
    func fail(_ failure: Pet3DFailure) { self.failure = failure }
}

// These callback values are normally created by WebKit. No WebKit view,
// networking or framework-private object construction is needed.
private var bridgeClock: CFTimeInterval?
private func CACurrentMediaTime() -> CFTimeInterval { bridgeClock ?? QuartzCore.CACurrentMediaTime() }

final class WKWebView {
    struct Call {
        let source: String
        let arguments: [String: Any]
        let completion: (Result<Any, Error>) -> Void
    }
    enum World { case page }
    private(set) var requests: [URLRequest] = []
    private(set) var calls: [Call] = []
    func load(_ request: URLRequest) { requests.append(request) }
    func callAsyncJavaScript(
        _ source: String, arguments: [String: Any], in _: Any?, in _: World,
        completionHandler: @escaping (Result<Any, Error>) -> Void
    ) {
        calls.append(Call(source: source, arguments: arguments, completion: completionHandler))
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

@main
enum Pet3DInteractionChecks {
    @MainActor
    static func main() throws {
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
        precondition(pulse.arguments["b"] as? Int == 0 && pulse.arguments["exp"] as? Int == 0)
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

        let timed = Pet3DBridgeGate.Dispatch(command: .playCue(.look), revision: 5, expiresAt: 102)
        bridgeClock = 102
        let didSend = surface.host.transport.send(timed) { _ in preconditionFailure("Not dispatched") }
        precondition(!didSend, "WebHost must re-check the deadline at actual send")
        precondition(web.calls.count == 4, "No expired command reaches JS")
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

        for deliveredMouseUp in [true, false] {
            panel.isPressActive = true // Models an already accepted press/drag in Pet3DPanel.
            buttons = 1
            surface.webHostDidRejectMessage(surface.host)
            assert(router.geometry == nil && router.decide(screenPoint: hit) == .noGeometry)
            assert(router.capturing && !panel.ignoresMouseEvents, "The existing drag must stay latched")
            router.tick()
            assert(router.capturing && panel.isPressActive)

            if deliveredMouseUp { panel.isPressActive = false }
            buttons = 0
            router.tick()
            assert(!panel.isPressActive && !router.capturing && panel.ignoresMouseEvents,
                   "Mouse-up or an observed release must restore click-through without geometry")
            assert(panel.cancellations == (deliveredMouseUp ? 0 : 1))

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
        let tokens = ["cat", "dog", "dragon", "wolf", "tiger", "spider"]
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
