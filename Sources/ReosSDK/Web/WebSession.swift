import AVFoundation
import UIKit
import WebKit

/// The session token as the main thread sees it.
struct TokenSnapshot: Equatable {
    let token: String
    let expiresAt: Date
    /// It arrived already inside the refresh margin by this device's clock (a
    /// clock running ahead of the server's). Every replacement would look the
    /// same, so it is never refreshed ahead of time and is used until a
    /// `token_expired`.
    var arrivedInsideMargin = false

    func isUsable(at now: Date) -> Bool { arrivedInsideMargin || expiresAt > now }

    func needsRefreshAhead(at now: Date) -> Bool {
        !arrivedInsideMargin && expiresAt.timeIntervalSince(now) < ReosCore.tokenRefreshMargin
    }
}

/// What a session needs from the rest of the SDK. Main thread.
protocol WebSessionHost: AnyObject {
    func sessionCurrentToken() -> TokenSnapshot?
    /// Enqueues a refresh `init` and calls back once it finished (nil: failed).
    func sessionRefreshToken(completion: @escaping (TokenSnapshot?) -> Void)
    func sessionContext(window: UIWindow?) -> NativeContext
    func sessionCapabilities() -> [String]
    func sessionDidShow(_ session: WebSession)
    func sessionDidClose(_ session: WebSession, end: SessionEnd, shownForMs: Int?)
    func sessionReported(_ session: WebSession, type: String, studyId: String?)
    /// `startAppRecording` / `stopAppRecording`: the recorder outlives
    /// the session, so the host owns it.
    func sessionStartRecording(_ session: WebSession, params: [String: Any], reply: @escaping BridgeReply)
    func sessionStopRecording(_ session: WebSession, params: [String: Any], reply: @escaping BridgeReply)
    /// `close` began: a running recording stops first.
    func sessionWillClose(_ session: WebSession)
    /// The page changed its presentation (the pill's task line follows it).
    func sessionPresentationDidChange(_ session: WebSession)
    /// `ReosOptions.wrapper`, for `hello`.
    func sessionWrapper() -> ReosWrapper?
    /// What the app set with `Reos.setLook`, for `hello` and `lookChanged`.
    func sessionLook() -> [String: Any]?
    /// How to draw around a page that has not said so itself.
    func sessionFrame() -> NativeFrame
    /// The page said how (`setFrame`).
    func sessionDrew(_ frame: NativeFrame)
}

extension WebSessionHost {
    func sessionWrapper() -> ReosWrapper? { nil }
    func sessionLook() -> [String: Any]? { nil }
    func sessionFrame() -> NativeFrame { .own }
    func sessionDrew(_: NativeFrame) {}
}

enum LaunchSource: String {
    case feedback, shake, present

    var publicSource: ReosSource {
        switch self {
        case .feedback: return .feedback
        case .shake: return .shake
        case .present: return .present
        }
    }
}

/// How a session ended.
enum SessionEnd: Equatable {
    /// `close` from the page, with its reason.
    case page(reason: String)
    case userSwipe
    case host
    /// The page never came up (load error, no `hello` in time, content process gone).
    case loadFailed
}

struct WebSessionConfig {
    let url: URL
    let style: PresentationStyle
    let source: LaunchSource
    let presentId: String?
    let screenshot: Screenshot?
    let origin: EnvironmentOrigin
    let inspectable: Bool
    /// Prompts appear once the page said `hello`; feedback appears at once
    /// with a spinner, because the user asked for it.
    let revealOnHello: Bool
    let helloTimeout: TimeInterval
    /// A page slower than this to say `hello` gets a native close button.
    var closeButtonDelay: TimeInterval = 3

    var info: ReosPresentationInfo { ReosPresentationInfo(id: presentId, source: source.publicSource) }
}

/// One presentation: a fresh `WKWebView`, its bridge and its container,
/// destroyed on close. Main thread only.
final class WebSession: NSObject {
    let config: WebSessionConfig
    let bridge: Bridge
    weak var host: WebSessionHost?

    /// Set by `start`, and by tests, which have no scene to start in.
    var webView: WKWebView?
    let container = WebContainerView()
    private var presentation: PresentationController
    private var screenshot: Screenshot?
    private(set) var shownAt: Date?
    private(set) var isClosed = false
    private var helloTimer: DispatchWorkItem?
    private var closeButtonTimer: DispatchWorkItem?
    /// The main-frame navigation that has not committed yet.
    private var provisional: WKNavigation?
    private var awaitsCommit = false
    /// The last main-frame page asked for, for a retry.
    private var pageURL: URL?
    /// The error is on screen instead of the page.
    private(set) var isBroken = false
    /// Main-frame documents committed so far.
    private var documentCount = 0
    private var contextTimer: DispatchWorkItem?
    private var lastPermissionStatus: [PermissionKind: String] = [:]
    private let uploadSession: URLSession
    /// The presentation before a recording collapsed it, to restore after.
    private var requestBeforeRecording: PresentationRequest?

    init(config: WebSessionConfig, host: WebSessionHost, uploadSession: URLSession) {
        self.config = config
        self.host = host
        self.uploadSession = uploadSession
        bridge = Bridge(origin: config.origin)
        screenshot = config.screenshot
        let frame = host.sessionFrame()
        presentation = PresentationController(content: container, initialStyle: config.style, look: frame)
        super.init()
        container.look = frame
        presentation.delegate = self
        container.onClose = { [weak self] in self?.nativeCloseTapped() }
        container.onRetry = { [weak self] in self?.retry() }
        registerMethods()
    }

    var info: ReosPresentationInfo { config.info }
    var isShown: Bool { shownAt != nil }
    var style: PresentationStyle { presentation.style }
    /// The page's pill while hidden (the task line of a recording).
    var hiddenPill: PillContent? { presentation.style == .hidden ? presentation.request.pill : nil }

    /// Builds the web view, loads the page and, unless it waits for `hello`,
    /// shows the container. False when there is no scene to show it on.
    func start() -> Bool {
        let webView = WebViewFactory.make(bridge: bridge, inspectable: config.inspectable)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        bridge.webView = webView
        self.webView = webView
        container.setWebView(webView)
        for kind in [PermissionKind.camera, .microphone] {
            lastPermissionStatus[kind] = Permissions.status(kind)
        }

        if !config.revealOnHello {
            guard presentation.show(animated: true) else {
                tearDown()
                return false
            }
        } else if PresentationController.foregroundScene() == nil {
            tearDown()
            return false
        }
        webView.load(URLRequest(url: config.url))
        armHelloTimer()
        return true
    }

    /// Every document must arrive in time once it is asked for, and say
    /// `hello` in time once it arrived, not only the first: either way a
    /// fullscreen session would have no way out. Until `hello` the page has no
    /// close button of its own, so a slow one gets ours, counted from when it
    /// was asked for.
    private func armHelloTimer() {
        helloTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed else { return }
            Log.warning("the Reos page did not answer in time")
            let previousStands = self.awaitsCommit && self.bridge.helloDone
            if previousStands, !self.coversTheApp {
                // It must not arrive later and replace the page that stays.
                self.awaitsCommit = false
                self.provisional = nil
                self.webView?.stopLoading()
            }
            self.pageBroke(previousStands: previousStands)
        }
        helloTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + config.helloTimeout, execute: timer)
        armCloseButtonTimer()
    }

    private func armCloseButtonTimer() {
        guard closeButtonTimer == nil else { return }
        let closeButton = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed else { return }
            // Hidden or a card by now: armed again once it covers the app.
            guard self.coversTheApp else { return self.closeButtonTimer = nil }
            self.container.showCloseButton(label: self.presentation.request.labels.close)
        }
        closeButtonTimer = closeButton
        DispatchQueue.main.asyncAfter(deadline: .now() + config.closeButtonDelay, execute: closeButton)
    }

    /// A page still on its way may cover the app only now.
    private func coverChanged() {
        if helloTimer != nil, coversTheApp { armCloseButtonTimer() }
    }

    private func cancelPageTimers() {
        helloTimer?.cancel()
        helloTimer = nil
        closeButtonTimer?.cancel()
        closeButtonTimer = nil
    }

    /// The next page did not come; the one before it goes on, and is what a
    /// later retry loads.
    private func keepPreviousPage() {
        // Not `url`, which is the stopped one's until WebKit has caught up.
        if let url = webView?.backForwardList.currentItem?.url { pageURL = url }
        pageIsBack()
    }

    /// The page works (again): it has its own close button.
    private func pageIsBack() {
        cancelPageTimers()
        isBroken = false
        container.clearRescue()
    }

    private var coversTheApp: Bool { (isShown || presentation.isShowing) && style.isModal }

    /// The page did not load, or went away. One the user is looking at says
    /// so, with a way to try again and a way out; the rest just end, unless
    /// the page before it is still there (`previousStands`): a card, or the
    /// hidden page of a running recording, goes on with that one.
    private func pageBroke(previousStands: Bool = false) {
        guard !isClosed else { return }
        cancelPageTimers()
        guard coversTheApp else {
            if previousStands { keepPreviousPage() } else { close(failure, animated: true) }
            return
        }
        isBroken = true
        // Nothing is left to stop a recording the page started.
        host?.sessionWillClose(self)
        container.showProblem(presentation.request.labels, on: style)
    }

    private func nativeCloseTapped() {
        close(isBroken ? failure : .userSwipe, animated: true)
    }

    private func retry() {
        guard !isClosed, let webView else { return }
        pageIsBack()
        container.setLoading(true)
        armHelloTimer()
        webView.load(URLRequest(url: pageURL ?? config.url))
    }

    /// How a page that broke ends: never shown, or closed with an error.
    private var failure: SessionEnd { isShown ? .page(reason: "error") : .loadFailed }

    /// Dismisses, then destroys the web view and tells the host. Idempotent.
    func close(_ end: SessionEnd, animated: Bool) {
        guard !isClosed else { return }
        host?.sessionWillClose(self)
        isClosed = true
        cancelPageTimers()
        contextTimer?.cancel()
        let shownForMs = shownAt.map { Int(Date().timeIntervalSince($0) * 1000) }
        presentation.dismiss(animated: animated) { [weak self] in
            guard let self else { return }
            self.tearDown()
            self.host?.sessionDidClose(self, end: end, shownForMs: shownForMs)
        }
    }

    private func tearDown() {
        if let webView {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Bridge.handlerName, contentWorld: .page)
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.removeFromSuperview()
        }
        webView = nil
        bridge.webView = nil
        screenshot = nil
    }

    // MARK: - Events from the SDK

    func send(event: String, data: [String: Any]) {
        guard !isClosed else { return }
        bridge.send(event: event, data: data)
    }

    /// An empty look: the app took its own back.
    func lookChanged() {
        guard bridge.helloDone else { return }
        send(event: "lookChanged", data: host?.sessionLook() ?? ["look": [String: Any]()])
    }

    func tokenChanged(_ token: TokenSnapshot) {
        send(event: "tokenChanged", data: ["token": token.token, "tokenExpiresAt": WireDate.format(token.expiresAt)])
    }

    func appStateChanged(active: Bool) {
        send(event: "appState", data: ["state": active ? "active" : "background"])
        guard active else { return }
        // Back from Settings, say: tell the page what changed.
        for kind in [PermissionKind.camera, .microphone] {
            let status = Permissions.status(kind)
            if status != lastPermissionStatus[kind], status != "unavailable" {
                send(event: "permissionResult", data: ["kind": kind.rawValue, "status": status])
            }
            lastPermissionStatus[kind] = status
        }
    }

    // MARK: - Recording

    /// `collapse: true`: hidden, the page kept running, while recording.
    func collapseForRecording() {
        guard !isClosed, presentation.style != .hidden else { return }
        requestBeforeRecording = presentation.request
        var hidden = presentation.request
        hidden.style = .hidden
        let style = presentation.apply(hidden, animated: true)
        presentationChanged(style: style, height: nil)
    }

    /// The recording stopped: the page shows again as before, unless it
    /// chose another style meanwhile.
    func restoreAfterRecording() {
        presentation.setPillSuppressed(false)
        guard !isClosed, let previous = requestBeforeRecording else { return }
        requestBeforeRecording = nil
        guard presentation.style == .hidden else { return }
        var restored = previous
        restored.pill = presentation.request.pill
        let style = presentation.apply(restored, animated: true)
        coverChanged()
        presentationChanged(style: style, height: nil)
    }

    func setRecordingPillSuppressed(_ suppressed: Bool) {
        presentation.setPillSuppressed(suppressed)
    }

    // MARK: - Shown

    private func helloSucceeded() {
        guard !isClosed else { return }
        pageIsBack()
        guard !isShown else { return }
        if config.revealOnHello, !presentation.isShowing {
            guard presentation.show(animated: true) else {
                close(.loadFailed, animated: false)
                return
            }
        }
        container.setLoading(false)
        shownAt = Date()
        host?.sessionDidShow(self)
    }

    // MARK: - Bridge methods

    private func registerMethods() {
        bridge.register("hello", BridgeMethod { [weak self] params, reply in
            guard let self else { return reply(.failure(BridgeError(.internal, "Closed."))) }
            guard let version = params.number("pageBridgeVersion"), version >= 1 else {
                return reply(.failure(BridgeError(.invalidParams, "pageBridgeVersion must be a number ≥ 1.")))
            }
            guard let host = self.host else { return reply(.failure(BridgeError(.internal, "Closed."))) }
            Log.debug("bridge: hello from \(params.string("page") ?? "?")")
            let document = self.documentCount
            let answer: (TokenSnapshot?) -> Void = { [weak self] token in
                guard let self, !self.isClosed else { return reply(.failure(BridgeError(.internal, "Closed."))) }
                guard let token else { return reply(.failure(BridgeError(.unavailable, "No session token."))) }
                reply(.success(self.helloResult(token: token)))
                // A reply for a document that is gone opens nothing.
                if document == self.documentCount { self.helloSucceeded() }
            }
            if let current = host.sessionCurrentToken(), current.isUsable(at: Date()) {
                if current.needsRefreshAhead(at: Date()) {
                    // Answer now; the refreshed token follows as tokenChanged.
                    host.sessionRefreshToken { _ in }
                }
                answer(current)
            } else {
                // Expired or none (feedback opened before its refresh came
                // back): wait for one, with the hello deadline paused (the
                // refresh is bounded by its own timeouts), then re-armed if
                // this document still has not said hello.
                self.helloTimer?.cancel()
                self.helloTimer = nil
                host.sessionRefreshToken { [weak self] token in
                    answer(token)
                    // Per document: a shown session's later page that failed
                    // its hello must still time out, or it covers the app.
                    guard let self, !self.isClosed, !self.bridge.helloDone, document == self.documentCount else { return }
                    self.armHelloTimer()
                }
            }
        })

        bridge.register("close", BridgeMethod { [weak self] params, reply in
            guard let reason = params.string("reason"), ["completed", "dismissed", "declined", "error"].contains(reason) else {
                return reply(.failure(BridgeError(.invalidParams, "reason must be completed, dismissed, declined or error.")))
            }
            reply(.success([:]))
            self?.close(.page(reason: reason), animated: true)
        })

        bridge.register("setPresentation", BridgeMethod { [weak self] params, reply in
            guard let self else { return reply(.failure(BridgeError(.internal, "Closed."))) }
            switch Self.parsePresentation(params, current: self.presentation.request) {
            case let .failure(error):
                reply(.failure(error))
            case let .success(request):
                let style = self.presentation.apply(request, animated: true)
                self.coverChanged()
                // The page chose its own style during a recording: no restore.
                if self.requestBeforeRecording != nil, style != .hidden { self.requestBeforeRecording = nil }
                reply(.success(["style": style.rawValue]))
                self.host?.sessionPresentationDidChange(self)
            }
        })

        bridge.register("setFrame", BridgeMethod { [weak self] params, reply in
            guard let self else { return reply(.failure(BridgeError(.internal, "Closed."))) }
            guard let frame = NativeFrame.parse(params) else {
                return reply(.failure(BridgeError(.invalidParams, "The colors must be #RRGGBB.")))
            }
            self.container.look = frame
            self.presentation.restyle(frame)
            self.host?.sessionDrew(frame)
            reply(.success([:]))
        })

        bridge.register("getContext", BridgeMethod { [weak self] _, reply in
            guard let self, let host = self.host else { return reply(.failure(BridgeError(.internal, "Closed."))) }
            reply(.success(BridgeJSON.object(host.sessionContext(window: PresentationController.hostWindow()))))
        })

        bridge.register("getToken", BridgeMethod { [weak self] params, reply in
            guard let host = self?.host else { return reply(.failure(BridgeError(.internal, "Closed."))) }
            let deliver: (TokenSnapshot?) -> Void = { token in
                guard let token else { return reply(.failure(BridgeError(.unavailable, "No session token."))) }
                reply(.success(["token": token.token, "tokenExpiresAt": WireDate.format(token.expiresAt)]))
            }
            if params.bool("forceRefresh") == true {
                host.sessionRefreshToken(completion: deliver)
                return
            }
            let current = host.sessionCurrentToken()
            if let current, current.needsRefreshAhead(at: Date()) {
                // Answer now; the refreshed token follows as tokenChanged.
                host.sessionRefreshToken { _ in }
            }
            deliver(current.flatMap { $0.isUsable(at: Date()) ? $0 : nil })
        })

        bridge.register("report", BridgeMethod { [weak self] params, reply in
            // Every type is acked, one this SDK does not know too: pages add
            // report types with a web deploy. Only the ones the
            // coordinator knows raise a host callback.
            guard let type = params.string("type"), !type.isEmpty else {
                return reply(.failure(BridgeError(.invalidParams, "Missing report type.")))
            }
            reply(.success([:]))
            guard let self else { return }
            self.host?.sessionReported(self, type: type, studyId: params.string("studyId"))
        })

        bridge.register("captureScreenshot", BridgeMethod { [weak self] _, reply in
            guard let shot = self?.screenshot else {
                return reply(.failure(BridgeError(.noScreenshot, "No screenshot for this presentation.")))
            }
            reply(.success([
                "dataUrl": shot.dataURL,
                "width": shot.width,
                "height": shot.height,
                "capturedAt": WireDate.format(shot.capturedAt),
            ]))
        })

        bridge.register("uploadScreenshot", BridgeMethod { [weak self] params, reply in
            guard let self else { return reply(.failure(BridgeError(.internal, "Closed."))) }
            guard let shot = self.screenshot else {
                return reply(.failure(BridgeError(.noScreenshot, "No screenshot for this presentation.")))
            }
            switch ScreenshotUploader.request(params: params) {
            case let .failure(error):
                reply(.failure(error))
            case let .success(request):
                ScreenshotUploader.upload(shot, request: request, session: self.uploadSession) { result in
                    DispatchQueue.main.async { reply(result) }
                }
            }
        })

        bridge.register("requestPermission", BridgeMethod { [weak self] params, reply in
            guard let raw = params.string("kind"), let kind = PermissionKind(rawValue: raw) else {
                return reply(.failure(BridgeError(.invalidParams, "kind must be camera or microphone.")))
            }
            Permissions.request(kind, prompt: params.bool("prompt") ?? false) { status in
                self?.lastPermissionStatus[kind] = status
                reply(.success(["status": status]))
            }
        })

        bridge.register("startAppRecording", BridgeMethod { [weak self] params, reply in
            guard let self, let host = self.host, !self.isClosed else { return reply(.failure(BridgeError(.internal, "Closed."))) }
            host.sessionStartRecording(self, params: params, reply: reply)
        })

        bridge.register("stopAppRecording", BridgeMethod { [weak self] params, reply in
            guard let self, let host = self.host else { return reply(.failure(BridgeError(.internal, "Closed."))) }
            host.sessionStopRecording(self, params: params, reply: reply)
        })

        bridge.register("openExternalURL", BridgeMethod { params, reply in
            guard let raw = params.string("url"), let url = URL(string: raw), NavigationPolicy.isExternalURLAllowed(url) else {
                return reply(.failure(BridgeError(.invalidParams, "Only https, mailto and tel URLs open externally.")))
            }
            UIApplication.shared.open(url, options: [:]) { opened in
                reply(.success(["opened": opened]))
            }
        })

        bridge.register("haptic", BridgeMethod { params, reply in
            guard let style = params.string("style"), Haptics.play(style) else {
                return reply(.failure(BridgeError(.invalidParams, "Unknown haptic style.")))
            }
            reply(.success([:]))
        })
    }

    private func helloResult(token: TokenSnapshot) -> [String: Any] {
        var presentationInfo: [String: Any] = ["style": presentation.style.rawValue]
        if presentation.style == .overlay, let window = presentation.window {
            presentationInfo["height"] = Double(PresentationController.overlayHeight(
                requested: presentation.request.height, screenHeight: window.bounds.height
            ))
        }
        var launch: [String: Any] = ["source": config.source.rawValue, "hasScreenshot": screenshot != nil]
        if let id = config.presentId { launch["presentId"] = id }
        let context = host?.sessionContext(window: PresentationController.hostWindow())
        var result: [String: Any] = [
            "platform": SDKInfo.platform,
            "sdkVersion": SDKInfo.version,
            "bridgeVersion": SDKInfo.bridgeVersion,
            "capabilities": host?.sessionCapabilities() ?? [],
            "token": token.token,
            "tokenExpiresAt": WireDate.format(token.expiresAt),
            "presentation": presentationInfo,
            "context": context.map { BridgeJSON.object($0) } ?? [:],
            "launch": launch,
        ]
        if let wrapper = host?.sessionWrapper() {
            result["wrapper"] = ["name": wrapper.name, "version": wrapper.version]
        }
        for (key, value) in host?.sessionLook() ?? [:] { result[key] = value }
        return result
    }

    static func parsePresentation(_ params: [String: Any], current: PresentationRequest) -> Result<PresentationRequest, BridgeError> {
        guard let raw = params.string("style") else {
            return .failure(BridgeError(.invalidParams, "style is required."))
        }
        guard let style = PresentationStyle(rawValue: raw) else {
            return .failure(BridgeError(.unavailable, "Unsupported style \(raw)."))
        }
        var next = current
        // A color is for the style it came with: the prompt card's is not
        // what a full-screen study stands on.
        if style != current.style { next.backgroundColor = nil }
        next.style = style
        if params["height"] != nil {
            guard let height = params.number("height"), height > 0 else {
                return .failure(BridgeError(.invalidParams, "height must be a positive number."))
            }
            next.height = height
        }
        if let dismissible = params.bool("dismissible") { next.dismissible = dismissible }
        if let hex = params.string("backgroundColor") {
            guard let color = UIColor(reosHex: hex) else {
                return .failure(BridgeError(.invalidParams, "backgroundColor must be #RRGGBB."))
            }
            next.backgroundColor = color
        }
        if let pill = params.object("pill") {
            guard let label = pill.string("label"), !label.isEmpty else {
                return .failure(BridgeError(.invalidParams, "pill.label is required."))
            }
            next.pill = PillContent(label: String(label.prefix(80)), accessibilityLabel: pill.string("accessibilityLabel"))
        } else if style != .hidden {
            next.pill = nil
        }
        if let labels = params.object("labels") { next.labels.take(labels) }
        return .success(next)
    }
}

// MARK: - Presentation events

extension WebSession: PresentationControllerDelegate {
    func presentationUserDismissed() {
        close(.userSwipe, animated: false)
    }

    func presentationDismissAttempted() {
        send(event: "dismissRequested", data: ["source": "swipe"])
    }

    func presentationChanged(style: PresentationStyle, height: Double?) {
        var data: [String: Any] = ["style": style.rawValue]
        if let height { data["height"] = height }
        send(event: "presentationChanged", data: data)
    }

    func presentationPillTapped() {
        send(event: "pillTapped", data: [:])
    }

    func presentationContextChanged() {
        contextTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, let host = self.host else { return }
            self.send(event: "contextChanged", data: BridgeJSON.object(host.sessionContext(window: PresentationController.hostWindow())))
        }
        contextTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: timer)
    }
}

// MARK: - Navigation

extension WebSession: WKNavigationDelegate {
    func webView(
        _: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if action.shouldPerformDownload {
            decisionHandler(.cancel)
            return
        }
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        let gesture = action.navigationType == .linkActivated || action.navigationType == .formSubmitted
        switch NavigationPolicy.decide(url: action.request.url, isMainFrame: isMainFrame, userGesture: gesture, origin: config.origin) {
        case .allow:
            if isMainFrame { pageURL = action.request.url }
            decisionHandler(.allow)
        case .cancel:
            Log.debug("navigation cancelled: \(action.request.url?.scheme ?? "no scheme") URL outside the Reos origin")
            decisionHandler(.cancel)
        case let .openExternally(url):
            decisionHandler(.cancel)
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    func webView(
        _: WKWebView,
        decidePolicyFor response: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard response.canShowMIMEType else {
            decisionHandler(.cancel)
            return
        }
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 500 {
            Log.warning("the Reos page answered \(http.statusCode)")
            decisionHandler(.cancel)
            awaitsCommit = false
            pageBroke(previousStands: bridge.helloDone)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        provisional = navigation
        awaitsCommit = true
        cancelPageTimers()
        armHelloTimer()
    }

    func webView(_: WKWebView, didCommit _: WKNavigation!) {
        provisional = nil
        awaitsCommit = false
        documentCount += 1
        bridge.documentDidChange()
        armHelloTimer()
    }

    func webView(_: WKWebView, didFinish _: WKNavigation!) {
        container.setLoading(false)
    }

    func webView(_: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // Not one another navigation replaced, nor one that already failed.
        guard navigation === provisional, !isBroken else { return }
        provisional = nil
        awaitsCommit = false
        guard !Self.isBenignNavigationError(error) else {
            // Cancelled: the page that was there stays, if it was up.
            if bridge.helloDone { keepPreviousPage() }
            return
        }
        Log.warning("the Reos page failed to load")
        pageBroke(previousStands: bridge.helloDone)
    }

    func webViewWebContentProcessDidTerminate(_: WKWebView) {
        Log.warning("the Reos page's web content process ended")
        pageBroke()
    }

    static func isBenignNavigationError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return true }
        // WebKitErrorFrameLoadInterruptedByPolicyChange: our own policy cancel.
        return nsError.domain == "WebKitErrorDomain" && nsError.code == 102
    }
}

// MARK: - UI delegate

extension WebSession: WKUIDelegate {
    /// `window.open` / `target=_blank`: handled as a main-frame navigation,
    /// never a second web view.
    func webView(
        _ webView: WKWebView,
        createWebViewWith _: WKWebViewConfiguration,
        for action: WKNavigationAction,
        windowFeatures _: WKWindowFeatures
    ) -> WKWebView? {
        let gesture = action.navigationType == .linkActivated || action.navigationType == .formSubmitted
        switch NavigationPolicy.decide(url: action.request.url, isMainFrame: true, userGesture: gesture, origin: config.origin) {
        case .allow:
            // Our own origin: load it here, through the navigation policy again.
            webView.load(action.request)
        case let .openExternally(url):
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        case .cancel:
            break
        }
        return nil
    }

    /// `getUserMedia`: granted to the main frame on the Reos origin only, and
    /// only when the OS permission is already granted, so the user never sees
    /// a second prompt. The page asks with `requestPermission` first.
    @available(iOS 15.0, *)
    func webView(
        _: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(Self.mediaDecision(
            isMainFrame: frame.isMainFrame,
            originMatches: config.origin.matches(scheme: origin.protocol, host: origin.host, port: origin.port),
            type: type,
            status: { Permissions.status($0) }
        ))
    }

    @available(iOS 15.0, *)
    static func mediaDecision(
        isMainFrame: Bool,
        originMatches: Bool,
        type: WKMediaCaptureType,
        status: (PermissionKind) -> String
    ) -> WKPermissionDecision {
        guard isMainFrame, originMatches else { return .deny }
        let kinds: [PermissionKind]
        switch type {
        case .camera: kinds = [.camera]
        case .microphone: kinds = [.microphone]
        case .cameraAndMicrophone: kinds = [.camera, .microphone]
        @unknown default: return .deny
        }
        return kinds.allSatisfy { status($0) == "granted" } ? .grant : .deny
    }
}

// MARK: - Pieces

enum WebViewFactory {
    /// Settings: JavaScript on, default persistent website data store,
    /// inline media without a gesture, no link previews or data detectors.
    static func make(bridge: Bridge, inspectable: Bool) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: Bridge.handlerName)
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.applicationNameForUserAgent = SDKInfo.userAgentApplicationName
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.dataDetectorTypes = []
        configuration.upgradeKnownHostsToHTTPS = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        if #available(iOS 16.4, *) {
            webView.isInspectable = inspectable
        }
        return webView
    }
}

/// The web view, a spinner until the page has drawn, and what keeps a page
/// that does not load from trapping the user: a close button, and an error in
/// its place.
final class WebContainerView: UIView {
    var onClose: (() -> Void)?
    var onRetry: (() -> Void)?

    private let spinner = UIActivityIndicatorView(style: .medium)
    var look = NativeFrame.own {
        didSet {
            if look.isOwn { return }
            spinner.color = look.accent ?? .systemGray
            closeButton?.tintColor = look.text
        }
    }
    private(set) var closeButton: UIButton?
    private(set) var problem: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.hidesWhenStopped = true
        addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        spinner.startAnimating()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    func setWebView(_ webView: WKWebView) {
        webView.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(webView, belowSubview: spinner)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    func setLoading(_ loading: Bool) {
        if loading { spinner.startAnimating() } else { spinner.stopAnimating() }
    }

    /// Where the pages put their own (`SdkCloseButton`), so it does not jump.
    func showCloseButton(label: String) {
        guard closeButton == nil else { return }
        let button = UIButton(type: .system)
        button.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)),
            for: .normal
        )
        button.tintColor = look.text
        button.accessibilityLabel = label
        button.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
            button.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
        closeButton = button
    }

    /// Covers the page with what happened, "Try again" and the close button.
    func showProblem(_ labels: PageLabels, on style: PresentationStyle) {
        guard problem == nil else { return }
        clearRescue()
        setLoading(false)
        let panel = UIView()
        panel.backgroundColor = look.background(style)
        panel.translatesAutoresizingMaskIntoConstraints = false

        let text = UILabel()
        text.text = labels.failed
        text.font = .preferredFont(forTextStyle: .body)
        text.adjustsFontForContentSizeCategory = true
        text.textColor = look.text
        text.textAlignment = .center
        text.numberOfLines = 0

        var config = UIButton.Configuration.filled()
        config.look(look)
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 24, bottom: 12, trailing: 24)
        config.title = labels.retry
        let retry = UIButton(configuration: config)
        retry.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [text, retry])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)
        addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: trailingAnchor),
            panel.topAnchor.constraint(equalTo: topAnchor),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -32),
        ])
        problem = panel
        showCloseButton(label: labels.close)
        subviews.first { $0 is WKWebView }?.accessibilityElementsHidden = true
        endEditing(true)
        UIAccessibility.post(notification: .screenChanged, argument: text)
    }

    func clearRescue() {
        closeButton?.removeFromSuperview()
        closeButton = nil
        problem?.removeFromSuperview()
        problem = nil
        subviews.first { $0 is WKWebView }?.accessibilityElementsHidden = false
    }
}

enum ScreenshotUploader {
    /// Headers the page may not set: credentials and what the upload owns.
    static let strippedHeaders: Set<String> = ["host", "content-length", "content-type", "authorization", "proxy-authorization", "cookie"]

    /// The PUT for `uploadScreenshot({url, headers})`: https only,
    /// string headers only, credentials stripped.
    static func request(params: [String: Any]) -> Result<URLRequest, BridgeError> {
        guard let raw = params.string("url"), let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host != nil else {
            return .failure(BridgeError(.invalidParams, "url must be https."))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        if let given = params["headers"], !(given is NSNull) {
            guard let headers = given as? [String: Any] else {
                return .failure(BridgeError(.invalidParams, "headers must be an object."))
            }
            for (key, value) in headers {
                guard let value = value as? String else {
                    return .failure(BridgeError(.invalidParams, "headers must be strings."))
                }
                if !strippedHeaders.contains(key.lowercased()) { request.setValue(value, forHTTPHeaderField: key) }
            }
        }
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        return .success(request)
    }

    /// PUTs the held JPEG with a request from `request(params:)`.
    static func upload(
        _ shot: Screenshot,
        request: URLRequest,
        session: URLSession,
        completion: @escaping (Result<[String: Any], BridgeError>) -> Void
    ) {
        session.uploadTask(with: request, from: shot.jpeg) { _, response, error in
            guard error == nil, let http = response as? HTTPURLResponse else {
                completion(.failure(BridgeError(.internal, "Upload failed.")))
                return
            }
            guard (200 ..< 300).contains(http.statusCode) else {
                completion(.failure(BridgeError(.internal, "Upload failed with status \(http.statusCode).")))
                return
            }
            completion(.success(["bytes": shot.jpeg.count]))
        }.resume()
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }
}

enum Haptics {
    /// False for an unknown style.
    static func play(_ style: String) -> Bool {
        switch style {
        case "selection": UISelectionFeedbackGenerator().selectionChanged()
        case "light": UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case "medium": UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case "success": UINotificationFeedbackGenerator().notificationOccurred(.success)
        case "warning": UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case "error": UINotificationFeedbackGenerator().notificationOccurred(.error)
        default: return false
        }
        return true
    }
}

extension UIColor {
    /// `#RRGGBB` only.
    convenience init?(reosHex hex: String) {
        let digits = hex.dropFirst()
        guard hex.count == 7, hex.hasPrefix("#"), digits.allSatisfy(\.isHexDigit), let value = UInt32(digits, radix: 16) else {
            return nil
        }
        self.init(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}
