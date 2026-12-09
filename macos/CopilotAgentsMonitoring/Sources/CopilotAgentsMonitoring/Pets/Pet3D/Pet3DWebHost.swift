import AppKit
import QuartzCore
import WebKit

// WebKit hosting of the experimental 3D pet: one non-persistent WKWebView
// that loads only the app's allowlisted `pet3d://app/` resources from
// memory. Public WebKit API only (no private keys, SPI or diagnostics).

/// Serves the verified in-memory payload (documented WKURLSchemeHandler).
/// Responses are delivered synchronously inside `start`, so nothing is
/// outstanding when WebKit stops a task.
final class Pet3DSchemeHandler: NSObject, WKURLSchemeHandler {
    private let payload: Pet3DResourcePayload

    init(payload: Pet3DResourcePayload) {
        self.payload = payload
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        switch Pet3DScheme.response(for: task.request, payload: payload) {
        case .success(let (response, data)):
            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        case .failure:
            task.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNoPermissionsToReadFile))
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

/// The page never receives input: the panel handles clicks and drags
/// natively, so this view is invisible to hit testing and has no menu.
final class Pet3DWebView: WKWebView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { false }
    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        menu.removeAllItems()
        super.willOpenMenu(menu, with: event)
    }
}

/// Weak bridge so the user content controller never retains the host.
private final class Pet3DWeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

@MainActor
protocol Pet3DWebHostDelegate: AnyObject {
    func webHost(_ host: Pet3DWebHost, didReceive message: Pet3DMessage)
    func webHost(_ host: Pet3DWebHost, didFail failure: Pet3DFailure)
    /// A main-frame message from the app origin failed validation.
    func webHostDidRejectMessage(_ host: Pet3DWebHost)
}

/// Native → page commands (fixed names; arguments passed structurally).
enum Pet3DPageCommand: String {
    case setActive
    case setReducedMotion
    case setHeld
    case poke
    case dispose
}

/// Owns one WKWebView: lockdown configuration, the single allowed
/// navigation, validated main-frame messages, structured native → page
/// calls and explicit teardown. Any failure is reported once.
@MainActor
final class Pet3DWebHost: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    static let messageName = "pet3d"

    /// Forwards load/script/CSP errors that happen before or outside the
    /// module (e.g. a failed import). Injected natively, so CSP does not apply.
    private static let errorForwarder = """
    (function () {
      var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pet3d;
      if (!h) { return; }
      var sent = 0;
      function send(m) { if (sent >= 4) { return; } sent += 1; try { h.postMessage(m); } catch (_) {} }
      window.addEventListener('error', function () { send({ type: 'error' }); }, true);
      window.addEventListener('unhandledrejection', function () { send({ type: 'error' }); });
      document.addEventListener('securitypolicyviolation', function () { send({ type: 'csp' }); });
    })();
    """

    let webView: Pet3DWebView
    weak var delegate: Pet3DWebHostDelegate?
    private(set) var isReady = false
    private var torn = false
    private var failed = false
    /// Exactly one main-frame navigation (the start URL) is ever allowed.
    private var navigationAllowance = 0

    /// Nil if the scheme cannot be registered (never raises).
    init?(frame: NSRect, payload: Pet3DResourcePayload, species: Pet3DSpecies = .cat) {
        guard !WKWebView.handlesURLScheme(Pet3DScheme.scheme) else { return nil }
        let configuration = WKWebViewConfiguration()
        // Ephemeral: no cookies, storage or caches persisted.
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.suppressesIncrementalRendering = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Safe Browsing lookups could use the network; nothing here needs them.
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.preferences.isTextInteractionEnabled = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.setURLSchemeHandler(Pet3DSchemeHandler(payload: payload), forURLScheme: Pet3DScheme.scheme)
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.errorForwarder, injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        // Only the fixed enum token is interpolated, never text or page input.
        configuration.userContentController.addUserScript(WKUserScript(
            source: "Object.defineProperty(window, 'pet3dSpecies', { value: '\(species.rawValue)' });",
            injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))

        webView = Pet3DWebView(frame: frame, configuration: configuration)
        webView.allowsMagnification = false
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.setAccessibilityElement(false)
        webView.underPageBackgroundColor = .clear
        // Public API alone leaves WKWebView's opaque background. Like Tauri's
        // `macOSPrivateApi` (used by KuroCat), turn off the undocumented
        // `drawsBackground` via KVC, guarded so a missing selector cannot
        // raise NSUnknownKeyException. The result is still checked from a
        // snapshot before the window is revealed (see Pet3DWindowSurface).
        if webView.responds(to: NSSelectorFromString("_setDrawsBackground:"))
            || webView.responds(to: NSSelectorFromString("setDrawsBackground:")) {
            webView.setValue(false, forKey: "drawsBackground")
        }
        super.init()

        configuration.userContentController.add(Pet3DWeakMessageHandler(self), name: Self.messageName)
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    func load() {
        guard !torn, !failed else { return }
        guard let url = Pet3DScheme.startURL else { return fail(.pageError) }
        isReady = false
        navigationAllowance = 1
        webView.load(URLRequest(url: url))
    }

    /// Calls `window.pet3dNative[command](argument)` with structured
    /// arguments (no string interpolation into script source).
    func call(_ command: Pet3DPageCommand, _ argument: Bool? = nil) {
        guard isReady, !torn else { return }
        webView.callAsyncJavaScript(
            "const api = window.pet3dNative; if (api && typeof api[fn] === 'function') { api[fn](arg); }",
            arguments: ["fn": command.rawValue, "arg": argument ?? false], in: nil, in: .page,
            completionHandler: nil
        )
    }

    /// Typed reaction command (`Pet3DBridgeCommand`): a fixed function name,
    /// fixed enum tokens, a boolean, the revision and, for a timed command,
    /// its remaining life and absolute deadline computed at this actual send
    /// (`Pet3DBridgeGate.Dispatch.arguments`), passed structurally (no string
    /// interpolation into script source; nothing else crosses, no new page →
    /// native message type). Never waited on: `completion` reports whether
    /// the page applied it (false on any error). Returns false, without
    /// calling `completion`, when not ready or when a timed command's
    /// deadline has already passed (it is dropped, never sent late).
    @discardableResult
    func send(_ dispatch: Pet3DBridgeGate.Dispatch, completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        guard isReady, !torn, !failed,
              let arguments = dispatch.arguments(now: CACurrentMediaTime(), wallClock: Date().timeIntervalSince1970)
        else { return false }
        webView.callAsyncJavaScript(
            "const api = window.pet3dNative; if (!api || typeof api[fn] !== 'function') { return false; } return api[fn](a, b, rev, exp) === true;",
            arguments: arguments, in: nil, in: .page
        ) { result in
            let applied: Bool
            if case .success(let value) = result, let flag = value as? Bool { applied = flag } else { applied = false }
            MainActor.assumeIsolated { completion(applied) }
        }
        return true
    }

    /// Explicit teardown; safe to call more than once. Releases handlers
    /// and delegates; the web content process ends with the view.
    func teardown() {
        guard !torn else { return }
        if isReady {
            webView.callAsyncJavaScript(
                "if (window.pet3dNative) { window.pet3dNative.dispose(); }",
                arguments: [:], in: nil, in: .page, completionHandler: nil
            )
        }
        torn = true
        isReady = false
        navigationAllowance = 0
        webView.stopLoading()
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.messageName)
        controller.removeAllUserScripts()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    private func fail(_ failure: Pet3DFailure) {
        guard !torn, !failed else { return }
        failed = true
        isReady = false
        delegate?.webHost(self, didFail: failure)
    }

    // MARK: WKScriptMessageHandler

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !torn, !failed, message.name == Self.messageName, message.webView === webView,
              message.frameInfo.isMainFrame
        else { return }
        let origin = message.frameInfo.securityOrigin
        guard origin.protocol == Pet3DScheme.scheme, origin.host == Pet3DScheme.host, origin.port == 0 else { return }
        // Malformed messages are dropped and reported, so the last valid
        // geometry is cleared at once (fail closed: click-through).
        guard case .success(let parsed) = Pet3DMessageParser.parse(message.body, now: CACurrentMediaTime()) else {
            delegate?.webHostDidRejectMessage(self)
            return
        }
        if case .ready = parsed { isReady = true }
        delegate?.webHost(self, didReceive: parsed)
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = !torn && !failed && navigationAction.targetFrame?.isMainFrame == true
            && !navigationAction.shouldPerformDownload && navigationAllowance > 0
            && navigationAction.request.url.map(Pet3DScheme.isStartURL) == true
        if allowed { navigationAllowance -= 1 }
        // Subframes, popups, downloads, reloads and any other navigation are refused.
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        let allowed = !torn && navigationResponse.isForMainFrame && navigationResponse.canShowMIMEType
            && navigationResponse.response.url.map(Pet3DScheme.isStartURL) == true
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail(.pageError)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail(.pageError)
    }

    /// No automatic reload: the failure is reported and the user may retry.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail(.contentProcessEnded)
    }

    // MARK: WKUIDelegate

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }
}
