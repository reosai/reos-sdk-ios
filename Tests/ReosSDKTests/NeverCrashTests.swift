import XCTest
@testable import ReosSDK

/// Every public call, in any order, with the network off or answering
/// garbage, must return at once and never crash the host.
final class NeverCrashTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset { _ in (.failure(.notConnectedToInternet), 0) }
    }

    func testPublicAPIBeforeConfigureAndWithAMalformedKey() {
        // The shared instance: a malformed key turns it off without a request.
        Reos.identify(userId: "u", traits: ["a": 1], userHash: nil)
        Reos.track("before_configure")
        Reos.showFeedback()
        Reos.setLocale(Locale(identifier: "de_DE"))
        Reos.setPromptsPaused(true)
        Reos.setPromptsPaused(false)
        Reos.reset()
        Reos.configure(publishableKey: "not-a-key")
        Reos.configure(publishableKey: Fixtures.key) // first call wins
        Reos.identify(userId: "", traits: [:])
        Reos.identify(userId: String(repeating: "x", count: 10_000))
        Reos.track("", properties: ["": .double(.nan)])
        Reos.track(String(repeating: "e", count: 1000))
        Reos.track("ok", properties: ["inf": .double(.infinity), "s": .string(String(repeating: "x", count: 100_000))])
        Reos.showFeedback()
        Reos.setLocale(nil)
        Reos.reset()
        Reos.delegate = nil
        settle(0.2)
        XCTAssertTrue(ReosCore.shared.debugState.stopped)
    }

    func testEveryCallWithTheNetworkOff() {
        let h = CoreHarness()
        defer { h.destroy() }
        exercise(h)
        XCTAssertFalse(h.core.debugState.stopped, "offline is not an error: the SDK stays quiet and tries next time")
        XCTAssertNil(h.core.debugState.token)
    }

    func testEveryCallWithGarbageResponses() {
        let garbage: [StubURLProtocol.Reply] = [
            .raw(200, Data([0xFF, 0x00, 0x13, 0x37])),
            .raw(200, Data("<html>Cloudflare Access</html>".utf8)),
            .raw(200, Data()),
            .json(200, ["enabled": "yes"]),
            .json(200, ["enabled": true, "token": 42, "tokenExpiresAt": []]),
            .json(200, ["enabled": true, "token": "t", "tokenExpiresAt": WireDate.format(Date().addingTimeInterval(3600)),
                        "trackEvents": "all", "feedback": ["url": 5], "present": ["id": "x", "url": "javascript:alert(1)", "presentation": "sheet", "expiresAt": "soon"]]),
            .json(200, [1, 2, 3]),
            .raw(200, Data(String(repeating: "[", count: 100_000).utf8)),
            .raw(200, Data(repeating: 0x20, count: APIClient.maxResponseBytes + 10)),
            .json(500, ["error": "not an object"]),
            .json(401, ["error": ["code": 7]]),
            .raw(302, Data(), headers: ["Location": "https://example.com"]),
        ]
        for reply in garbage {
            StubURLProtocol.reset { _ in (reply, 0) }
            let h = CoreHarness()
            exercise(h)
            h.destroy()
        }
    }

    private func exercise(_ h: CoreHarness) {
        let core = h.core
        core.identify(userId: "u", traits: ["plan": "pro"], userHash: "h")
        h.configure()
        core.track("a", properties: ["n": 1])
        core.showFeedback()
        settle(0.15)
        core.identify(userId: "v", traits: [:], userHash: nil)
        for i in 0 ..< 30 { core.track("e\(i)", properties: [:]) }
        core.refreshTokenForPage { _ in }
        h.lifecycle.onBackground?()
        h.lifecycle.onActive?()
        core.reset()
        core.showFeedback()
        settle(0.5)
        // Still answering.
        _ = core.debugState
    }
}
