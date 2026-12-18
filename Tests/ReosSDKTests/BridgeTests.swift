import WebKit
import XCTest
@testable import ReosSDK

/// Bridge v1 in a real WKWebView, with a local fixture page loaded under a
/// custom origin.
final class BridgeTests: XCTestCase {
    private let origin = EnvironmentOrigin.custom(URL(string: "https://fixture.reos.test")!)!
    private var webView: WKWebView!
    private var bridge: Bridge!
    private var loader: LoadWaiter!

    private static let page = """
    <!doctype html><html><head><meta charset="utf-8"></head><body>
    <script>
      window.received = [];
      window.ReosNative = { _receive: function (e) { window.received.push(e) } };
      window.frameReplies = [];
      window.addEventListener('message', function (m) { window.frameReplies.push(m.data) });
    </script>
    </body></html>
    """

    /// A step's bound once WebKit is warm. Generous: a wait ends as soon as
    /// its condition holds, so only a failing test pays for it.
    private static let stepTimeout: TimeInterval = 20

    /// The first WebContent process on a freshly booted simulator takes over
    /// a minute to start on GitHub's macOS runners (2026-12-03: the first six
    /// tests timed out, every later one passed). Start it once, here, with
    /// its own bound, so no test measures the cold start.
    override class func setUp() {
        super.setUp()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<p>warm</p>", baseURL: URL(string: "https://fixture.reos.test/warm"))
        let deadline = Date().addingTimeInterval(240)
        while !waiter.finished, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        var evaluated = false
        webView.callAsyncJavaScript("return 1", arguments: [:], in: nil, in: .page) { _ in evaluated = true }
        while !evaluated, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        webView.navigationDelegate = nil
    }

    override func setUp() {
        super.setUp()
        bridge = Bridge(origin: origin)
        bridge.register("hello", BridgeMethod { params, reply in
            guard params.number("pageBridgeVersion") != nil else {
                return reply(.failure(BridgeError(.invalidParams, "pageBridgeVersion")))
            }
            reply(.success(["bridgeVersion": 1, "flag": true]))
        })
        bridge.register("echo", BridgeMethod { params, reply in reply(.success(params)) })
        bridge.register("later", BridgeMethod { _, reply in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                reply(.success(["late": true]))
                reply(.success(["twice": true])) // must be swallowed
            }
        })
    }

    override func tearDown() {
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Bridge.handlerName, contentWorld: .page)
        webView = nil
        bridge = nil
        super.tearDown()
    }

    private func load(_ html: String = BridgeTests.page, base: String = "https://fixture.reos.test/sdk/v1/test") {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: Bridge.handlerName)
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        bridge.webView = webView
        loader = LoadWaiter()
        webView.navigationDelegate = loader
        webView.loadHTMLString(html, baseURL: URL(string: base))
        waitUntil(Self.stepTimeout) { loader.finished }
    }

    @discardableResult
    private func call(_ method: String, params: Any? = nil, id: String = "7", raw: Any? = nil) -> [String: Any] {
        var request: [String: Any] = ["v": 1, "id": id, "method": method]
        if let params { request["params"] = params }
        var reply: [String: Any] = [:]
        let done = expectation(description: method)
        webView.callAsyncJavaScript(
            "return await window.webkit.messageHandlers.reos.postMessage(req)",
            arguments: ["req": raw ?? request],
            in: nil,
            in: .page
        ) { result in
            if case let .success(value) = result { reply = value as? [String: Any] ?? [:] }
            done.fulfill()
        }
        wait(for: [done], timeout: Self.stepTimeout)
        return reply
    }

    private func js(_ script: String) -> Any? {
        var out: Any?
        let done = expectation(description: "js")
        webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
            out = try? result.get()
            done.fulfill()
        }
        wait(for: [done], timeout: Self.stepTimeout)
        return out
    }

    private func errorCode(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    // MARK: - Envelope and handshake

    func testHelloRepliesWithTheEnvelope() {
        load()
        let reply = call("hello", params: ["pageBridgeVersion": 1, "page": "test"])
        XCTAssertEqual(reply["v"] as? Int, 1)
        XCTAssertEqual(reply["id"] as? String, "7")
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual((reply["result"] as? [String: Any])?["flag"] as? Bool, true)
        // Booleans arrive as JS booleans, not numbers.
        let type = js("const r = await window.webkit.messageHandlers.reos.postMessage({v:1,id:'b',method:'hello',params:{pageBridgeVersion:1}}); return typeof r.ok + ',' + typeof r.result.flag")
        XCTAssertEqual(type as? String, "boolean,boolean")
    }

    func testMethodsBeforeHelloAnswerNotReady() {
        load()
        XCTAssertEqual(errorCode(call("echo", params: ["a": 1])), "not_ready")
        call("hello", params: ["pageBridgeVersion": 1])
        let echoed = call("echo", params: ["a": 1])
        XCTAssertEqual(echoed["ok"] as? Bool, true)
        XCTAssertEqual((echoed["result"] as? [String: Any])?["a"] as? Int, 1)
    }

    func testANewDocumentMustSayHelloAgain() {
        load()
        call("hello", params: ["pageBridgeVersion": 1])
        bridge.documentDidChange()
        XCTAssertEqual(errorCode(call("echo")), "not_ready")
    }

    func testFailedHelloDoesNotOpenTheBridge() {
        load()
        XCTAssertEqual(errorCode(call("hello", params: ["page": "no version"])), "invalid_params")
        XCTAssertEqual(errorCode(call("echo")), "not_ready")
    }

    func testUnknownMethodAndMalformedRequests() {
        load()
        call("hello", params: ["pageBridgeVersion": 1])
        XCTAssertEqual(errorCode(call("noSuchMethod", params: [:])), "unknown_method")
        XCTAssertEqual(errorCode(call("echo", raw: ["v": 2, "id": "1", "method": "echo"])), "invalid_params")
        XCTAssertEqual(errorCode(call("echo", raw: ["v": 1, "method": "echo"])), "invalid_params")
        XCTAssertEqual(errorCode(call("echo", raw: ["v": true, "id": "1", "method": "echo"])), "invalid_params")
        XCTAssertEqual(errorCode(call("echo", params: [1, 2])), "invalid_params")
        XCTAssertEqual(errorCode(call("echo", raw: "just a string")), "invalid_params")
        let nullParams = call("echo", raw: ["v": 1, "id": "n", "method": "echo", "params": NSNull()])
        XCTAssertEqual(nullParams["ok"] as? Bool, true)
    }

    func testAsyncReplyIsDeliveredOnce() {
        load()
        call("hello", params: ["pageBridgeVersion": 1])
        let reply = call("later")
        XCTAssertEqual((reply["result"] as? [String: Any])?["late"] as? Bool, true)
    }

    // MARK: - Frame and origin checks

    func testAnotherOriginIsRefused() {
        load(base: "https://evil.example.com/page")
        XCTAssertEqual(errorCode(call("hello", params: ["pageBridgeVersion": 1])), "forbidden")
    }

    func testSameSchemeHostOtherPortIsRefused() {
        load(base: "https://fixture.reos.test:8443/page")
        XCTAssertEqual(errorCode(call("hello", params: ["pageBridgeVersion": 1])), "forbidden")
    }

    func testIframesAreRefusedEvenOnOurOrigin() {
        let frameScript = """
        <script>
          window.webkit.messageHandlers.reos.postMessage({v:1,id:'f',method:'hello',params:{pageBridgeVersion:1}})
            .then(function (r) { parent.postMessage(JSON.stringify(r), '*') });
        </script>
        """
        let escaped = frameScript.replacingOccurrences(of: "\"", with: "&quot;")
        let html = BridgeTests.page.replacingOccurrences(
            of: "</body>",
            with: "<iframe srcdoc=\"\(escaped)\"></iframe><iframe sandbox=\"allow-scripts\" srcdoc=\"\(escaped)\"></iframe></body>"
        )
        load(html)
        waitUntil(Self.stepTimeout) { (self.js("return window.frameReplies.length") as? Int) == 2 }
        let replies = js("return window.frameReplies.map(function (s) { return JSON.parse(s).error.code }).join(',')") as? String
        XCTAssertEqual(replies, "forbidden,forbidden")
        // The main frame's own hello still works afterwards.
        XCTAssertEqual(call("hello", params: ["pageBridgeVersion": 1])["ok"] as? Bool, true)
    }

    // MARK: - Events

    func testEventsBufferUntilHelloThenFlushInOrder() {
        load()
        for i in 0 ..< 25 { bridge.send(event: "contextChanged", data: ["n": i]) }
        settle(0.2)
        XCTAssertEqual(js("return window.received.length") as? Int, 0, "nothing before hello")
        call("hello", params: ["pageBridgeVersion": 1])
        waitUntil(Self.stepTimeout) { (self.js("return window.received.length") as? Int) == 20 }
        XCTAssertEqual(js("return window.received[0].data.n") as? Int, 5, "keeps the last 20")
        XCTAssertEqual(js("return window.received[0].v + ':' + window.received[0].event") as? String, "1:contextChanged")

        bridge.send(event: "appState", data: ["state": "background"])
        waitUntil(Self.stepTimeout) { (self.js("return window.received.length") as? Int) == 21 }
        XCTAssertEqual(js("return window.received[20].data.state") as? String, "background")
    }

    func testEventsAreNotSentToAnotherOrigin() {
        load(base: "https://evil.example.com/page")
        bridge.documentDidChange()
        // Force the bridge open as if hello had passed, then check delivery is still refused.
        bridge.register("hello", BridgeMethod { _, reply in reply(.success([:])) })
        bridge.handle(body: ["v": 1, "id": "h", "method": "hello", "params": ["pageBridgeVersion": 1]], allowedFrame: true) { _, _ in }
        bridge.send(event: "appState", data: ["state": "active"])
        settle(0.3)
        XCTAssertEqual(js("return window.received.length") as? Int, 0)
    }
}

final class LoadWaiter: NSObject, WKNavigationDelegate {
    private(set) var finished = false
    func webView(_: WKWebView, didFinish _: WKNavigation!) { finished = true }
}

/// `window.open` / `target=_blank` (handled as a main-frame
/// navigation), through the session's UI delegate and a real web view.
final class PopupNavigationTests: XCTestCase {
    private final class Action: WKNavigationAction {
        let stubRequest: URLRequest
        let stubType: WKNavigationType
        init(_ url: String, _ type: WKNavigationType) {
            stubRequest = URLRequest(url: URL(string: url)!)
            stubType = type
            super.init()
        }
        override var request: URLRequest { stubRequest }
        override var navigationType: WKNavigationType { stubType }
    }

    /// Records what the web view was asked to load, and loads nothing.
    private final class Recorder: NSObject, WKNavigationDelegate {
        var urls: [String] = []
        func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            urls.append(action.request.url?.absoluteString ?? "")
            decisionHandler(.cancel)
        }
    }

    func testOurOriginLoadsInTheSameWebViewAndNothingElseDoes() {
        let origin = EnvironmentOrigin.custom(URL(string: "https://fixture.reos.test")!)!
        let host = FakeSessionHost()
        let session = WebSession(
            config: WebSessionConfig(
                url: URL(string: "https://fixture.reos.test/sdk/v1/prompt/p")!, style: .fullscreen, source: .present,
                presentId: "p", screenshot: nil, origin: origin, inspectable: false, revealOnHello: true, helloTimeout: 20
            ),
            host: host,
            uploadSession: StubURLProtocol.session()
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let recorder = Recorder()
        webView.navigationDelegate = recorder

        func open(_ url: String, _ type: WKNavigationType) -> WKWebView? {
            session.webView(webView, createWebViewWith: WKWebViewConfiguration(), for: Action(url, type), windowFeatures: WKWindowFeatures())
        }
        XCTAssertNil(open("https://fixture.reos.test/sdk/v1/help", .other), "never a second web view")
        waitUntil(20) { recorder.urls == ["https://fixture.reos.test/sdk/v1/help"] }
        XCTAssertNil(open("javascript:alert(1)", .other))
        XCTAssertNil(open("https://example.com/", .other), "another site without a gesture: cancelled")
        settle(0.3)
        XCTAssertEqual(recorder.urls, ["https://fixture.reos.test/sdk/v1/help"])
    }
}

/// A session's own lifecycle without a scene: its bridge and navigation
/// delegate driven directly (presentation needs a scene; the hosted
/// end-to-end test covers that part).
final class WebSessionLifecycleTests: XCTestCase {
    private let origin = EnvironmentOrigin.custom(URL(string: "https://fixture.reos.test")!)!

    private func makeSession(
        host: FakeSessionHost, style: PresentationStyle = .sheet, helloTimeout: TimeInterval = 20, closeButtonDelay: TimeInterval = 3
    ) -> WebSession {
        WebSession(
            config: WebSessionConfig(
                url: URL(string: "https://fixture.reos.test/sdk/v1/feedback")!, style: style, source: .feedback,
                presentId: nil, screenshot: nil, origin: origin, inspectable: false, revealOnHello: false, helloTimeout: helloTimeout,
                closeButtonDelay: closeButtonDelay
            ),
            host: host,
            uploadSession: StubURLProtocol.session()
        )
    }

    private func hello(_ session: WebSession) -> () -> [String: Any]? {
        var reply: [String: Any]?
        session.bridge.handle(
            body: ["v": 1, "id": "h", "method": "hello", "params": ["pageBridgeVersion": 1]],
            allowedFrame: true
        ) { value, _ in reply = value as? [String: Any] }
        return { reply }
    }

    private let webView = WKWebView(frame: .zero)

    /// The error in place of the page, and its way out.
    private func assertProblemThenClose(_ session: WebSession, _ host: FakeSessionHost, line: UInt = #line) {
        waitUntil(5) { session.container.problem != nil }
        XCTAssertTrue(host.closes.isEmpty, "the user reads it first", line: line)
        XCTAssertEqual(host.willCloseCalls, 1, "a recording has nothing left to stop it", line: line)
        session.container.closeButton?.sendActions(for: .touchUpInside)
        waitUntil(5) { !host.closes.isEmpty }
        XCTAssertEqual(host.closes, [.page(reason: "error")], line: line)
    }

    private func fail(_ session: WebSession, _ code: Int) {
        session.webView(webView, didFailProvisionalNavigation: nil, withError: NSError(domain: NSURLErrorDomain, code: code))
    }

    func testANavigationThatNeverCommitsEndsInAnError() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .fullscreen, helloTimeout: 0.3)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webView(webView, didStartProvisionalNavigation: nil)
        assertProblemThenClose(session, host)
    }

    func testANavigationThatFailsEndsInAnError() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .fullscreen)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webView(webView, didStartProvisionalNavigation: nil)
        fail(session, NSURLErrorNotConnectedToInternet)
        assertProblemThenClose(session, host)
    }

    func testAContentProcessThatDiedEndsInAnError() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .fullscreen)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webViewWebContentProcessDidTerminate(webView)
        assertProblemThenClose(session, host)
    }

    func testACancelledNavigationLeavesThePageThatIsThere() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .fullscreen, helloTimeout: 0.3, closeButtonDelay: 0.1)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webView(webView, didStartProvisionalNavigation: nil)
        waitUntil(5) { session.container.closeButton != nil }
        fail(session, NSURLErrorCancelled)
        XCTAssertNil(session.container.closeButton)
        settle(0.5)
        XCTAssertNil(session.container.problem)
        XCTAssertTrue(host.closes.isEmpty)
    }

    func testASlowPageGetsACloseButtonUntilItSaysHello() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .fullscreen, closeButtonDelay: 0.1)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        settle(0.3)
        XCTAssertNil(session.container.closeButton, "the page that answered has its own")
        session.webView(webView, didCommit: nil)
        waitUntil(5) { session.container.closeButton != nil }
        _ = hello(session)
        XCTAssertNil(session.container.closeButton)

        session.webView(webView, didCommit: nil)
        waitUntil(5) { session.container.closeButton != nil }
        session.container.closeButton?.sendActions(for: .touchUpInside)
        waitUntil(5) { !host.closes.isEmpty }
        XCTAssertEqual(host.closes, [.userSwipe], "left, not failed")
    }

    func testAPageThatAnswersAfterTheErrorTakesItAway() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .fullscreen, helloTimeout: 0.2)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webView(webView, didCommit: nil)
        waitUntil(5) { session.container.problem != nil }
        _ = hello(session)
        XCTAssertNil(session.container.problem)
        XCTAssertNil(session.container.closeButton)
        settle(0.4)
        XCTAssertNil(session.container.problem)
    }

    /// The page of a running recording is hidden: one link that does not load
    /// must not end it.
    func testAHiddenPageStaysWhenItsNextOneDoesNotLoad() {
        for code in [NSURLErrorNotConnectedToInternet, nil] {
            let host = FakeSessionHost()
            let session = makeSession(host: host, style: .hidden, helloTimeout: 0.3)
            session.webView(webView, didCommit: nil)
            _ = hello(session)
            session.webView(webView, didStartProvisionalNavigation: nil)
            if let code { fail(session, code) }
            settle(0.6)
            XCTAssertTrue(host.closes.isEmpty, "\(String(describing: code))")
            XCTAssertEqual(host.willCloseCalls, 0)
            XCTAssertNil(session.container.problem)
        }
    }

    /// Or it would arrive after all and replace the page that was kept.
    func testAPageThatTimedOutWhileHiddenIsNoLongerLoaded() {
        final class StopCounter: WKWebView {
            var stops = 0
            override func stopLoading() { stops += 1 }
        }
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .hidden, helloTimeout: 0.3)
        let loading = StopCounter(frame: .zero)
        session.webView = loading
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webView(webView, didStartProvisionalNavigation: nil)
        XCTAssertEqual(loading.stops, 0)
        waitUntil(5) { loading.stops == 1 }

        // Cancelled by the page itself, which may be on its way elsewhere.
        session.webView(webView, didStartProvisionalNavigation: nil)
        fail(session, NSURLErrorCancelled)
        settle(0.6)
        XCTAssertEqual(loading.stops, 1)
        XCTAssertTrue(host.closes.isEmpty)
    }

    func testAFailureOfAReplacedNavigationIsNotTheCurrentOnes() throws {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .fullscreen)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        let first = try XCTUnwrap(webView.loadHTMLString("a", baseURL: nil))
        let second = try XCTUnwrap(webView.loadHTMLString("b", baseURL: nil))
        XCTAssertFalse(first === second)
        session.webView(webView, didStartProvisionalNavigation: first)
        session.webView(webView, didStartProvisionalNavigation: second)
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        session.webView(webView, didFailProvisionalNavigation: first, withError: offline)
        XCTAssertNil(session.container.problem)
        XCTAssertTrue(host.closes.isEmpty)
        session.webView(webView, didFailProvisionalNavigation: second, withError: offline)
        XCTAssertNotNil(session.container.problem)
    }

    func testTheCloseButtonIsNotPutOffByASlowCommit() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .fullscreen, closeButtonDelay: 0.6)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webView(webView, didStartProvisionalNavigation: nil)
        settle(0.4)
        session.webView(webView, didCommit: nil)
        settle(0.4)
        XCTAssertNotNil(session.container.closeButton, "counted from when the page was asked for")
    }

    func testASlowPageHiddenMeanwhileGetsItsCloseButtonWhenItIsBack() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .fullscreen, closeButtonDelay: 0.2)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webView(webView, didStartProvisionalNavigation: nil)
        session.collapseForRecording()
        settle(0.5)
        XCTAssertNil(session.container.closeButton, "nobody sees it")
        session.restoreAfterRecording()
        waitUntil(5) { session.container.closeButton != nil }
    }

    func testACardThatTurnsFullscreenWhileItsNextPageIsSlowGetsACloseButton() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .overlay, closeButtonDelay: 0.1)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webView(webView, didStartProvisionalNavigation: nil)
        settle(0.3)
        XCTAssertNil(session.container.closeButton, "a card covers nothing")
        session.bridge.handle(
            body: ["v": 1, "id": "p", "method": "setPresentation", "params": ["style": "fullscreen"]],
            allowedFrame: true
        ) { _, _ in }
        waitUntil(5) { session.container.closeButton != nil }
    }

    func testHelloCarriesTheAppsLookAndSetFrameIsTakenOrRefusedWhole() {
        let host = FakeSessionHost()
        host.look = ["look": ["brand": "#2f5d43"], "siteFont": ["of": "Moon"]]
        let session = makeSession(host: host, style: .fullscreen)
        session.webView(webView, didCommit: nil)
        let result = hello(session)()?["result"] as? [String: Any]
        XCTAssertEqual((result?["look"] as? [String: Any])?["brand"] as? String, "#2f5d43")
        XCTAssertEqual((result?["siteFont"] as? [String: Any])?["of"] as? String, "Moon")

        func setFrame(_ surface: String) -> Bool? {
            let params: [String: Any] = [
                "surface": surface, "page": "#eeeeee", "text": "#111111", "button": "#2f5d43", "buttonText": "#ffffff",
                "recording": "#ff3b30", "accent": "#2f5d43", "line": "#dddddd", "buttonRadius": 4, "dim": 0.4,
            ]
            var ok: Bool?
            session.bridge.handle(body: ["v": 1, "id": "f", "method": "setFrame", "params": params], allowedFrame: true) { value, _ in
                ok = (value as? [String: Any])?["ok"] as? Bool
            }
            return ok
        }
        XCTAssertEqual(setFrame("red"), false)
        XCTAssertTrue(host.drew.isEmpty)
        XCTAssertEqual(setFrame("#fff8ec"), true)
        XCTAssertEqual(host.drew.first?.surface, UIColor(reosHex: "#fff8ec"))
        XCTAssertEqual(session.container.look, host.drew.first)
    }

    func testAnOverlayWhosePageBreaksJustGoes() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, style: .overlay, helloTimeout: 0.2)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        session.webView(webView, didCommit: nil)
        waitUntil(5) { !host.closes.isEmpty }
        XCTAssertEqual(host.closes, [.page(reason: "error")])
    }

    func testALaterDocumentThatNeverSaysHelloEndsInAnError() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, helloTimeout: 0.3)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        XCTAssertTrue(session.isShown)
        settle(0.5)
        XCTAssertTrue(host.closes.isEmpty, "the first document said hello")

        session.webView(webView, didCommit: nil) // a same-origin page without the bridge
        assertProblemThenClose(session, host)
    }

    func testHelloWaitsForARefreshWhenTheTokenExpired() {
        let host = FakeSessionHost()
        host.token = TokenSnapshot(token: "old", expiresAt: Date().addingTimeInterval(-10))
        host.refreshed = TokenSnapshot(token: "new", expiresAt: Date().addingTimeInterval(3600))
        host.refreshDelay = 0.2
        let session = makeSession(host: host)
        session.webView(webView, didCommit: nil)
        let reply = hello(session)
        XCTAssertNil(reply())
        XCTAssertFalse(session.isShown)
        waitUntil(5) { reply() != nil }
        XCTAssertEqual((reply()?["result"] as? [String: Any])?["token"] as? String, "new")
        XCTAssertTrue(session.isShown)
        XCTAssertEqual(host.refreshCalls, 1)
    }

    func testAHelloAnsweredAfterTheDocumentChangedOpensNothing() {
        let host = FakeSessionHost()
        host.token = nil
        host.refreshed = TokenSnapshot(token: "new", expiresAt: Date().addingTimeInterval(3600))
        host.refreshDelay = 0.2
        let session = makeSession(host: host)
        session.webView(webView, didCommit: nil)
        let reply = hello(session)
        session.webView(webView, didCommit: nil)
        waitUntil(5) { reply() != nil }
        settle(0.1)
        XCTAssertFalse(session.isShown, "the new document has not said hello")
        XCTAssertFalse(session.bridge.helloDone)
    }

    func testATokenNearItsEndIsAnsweredAtOnceAndRefreshedMeanwhile() {
        let host = FakeSessionHost()
        host.token = TokenSnapshot(token: "current", expiresAt: Date().addingTimeInterval(60))
        host.refreshed = TokenSnapshot(token: "new", expiresAt: Date().addingTimeInterval(3600))
        host.refreshDelay = 0.3
        let session = makeSession(host: host)
        session.webView(webView, didCommit: nil)
        let reply = hello(session)
        XCTAssertEqual((reply()?["result"] as? [String: Any])?["token"] as? String, "current")
        XCTAssertTrue(session.isShown)
        XCTAssertEqual(host.refreshCalls, 1)
    }

    func testTheHelloDeadlineIsPausedWhileHelloWaitsForARefresh() {
        let host = FakeSessionHost()
        host.token = nil
        host.refreshed = TokenSnapshot(token: "new", expiresAt: Date().addingTimeInterval(3600))
        host.refreshDelay = 0.6
        let session = makeSession(host: host, helloTimeout: 0.2)
        session.webView(webView, didCommit: nil)
        let reply = hello(session)
        waitUntil(5) { reply() != nil }
        XCTAssertTrue(session.isShown)
        XCTAssertTrue(host.closes.isEmpty, "the refresh outlasted the deadline, which waited")
    }

    func testAShownSessionsLaterDocumentWhoseHelloRefreshFailsStillTimesOut() {
        let host = FakeSessionHost()
        let session = makeSession(host: host, helloTimeout: 0.3)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        XCTAssertTrue(session.isShown)

        // Outage: the token expired and its refresh fails.
        host.token = TokenSnapshot(token: "old", expiresAt: Date().addingTimeInterval(-10))
        host.refreshed = nil
        session.webView(webView, didCommit: nil)
        let reply = hello(session)
        waitUntil(5) { reply() != nil }
        XCTAssertEqual((reply()?["error"] as? [String: Any])?["code"] as? String, "unavailable")
        assertProblemThenClose(session, host)
    }

    func testRecordingMethodsGoToTheHost() {
        let host = FakeSessionHost() // held: the session keeps its host weakly
        var started: [String: Any]?
        host.startRecording = { _, params, reply in
            started = params
            reply(.success(["recordingId": "rec-1"]))
        }
        let session = makeSession(host: host)
        session.webView(webView, didCommit: nil)
        _ = hello(session)
        var reply: [String: Any]?
        session.bridge.handle(body: ["v": 1, "id": "r", "method": "startAppRecording", "params": ["camera": false]], allowedFrame: true) { value, _ in
            reply = value as? [String: Any]
        }
        XCTAssertEqual(started?["camera"] as? Bool, false)
        XCTAssertEqual((reply?["result"] as? [String: Any])?["recordingId"] as? String, "rec-1")
        session.bridge.handle(body: ["v": 1, "id": "s", "method": "stopAppRecording", "params": ["recordingId": "x"]], allowedFrame: true) { value, _ in
            reply = value as? [String: Any]
        }
        XCTAssertEqual((reply?["error"] as? [String: Any])?["code"] as? String, "invalid_params")
        session.close(.page(reason: "done"), animated: false)
        XCTAssertEqual(host.willCloseCalls, 1, "a running recording stops before the page goes")
    }
}
