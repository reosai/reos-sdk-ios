import XCTest
@testable import ReosSDK

/// init, identify, track, reset and presents against stubbed REST.
final class CoreTests: XCTestCase {
    private var harness: CoreHarness!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset { _ in (.failure(.notConnectedToInternet), 0) }
        harness = CoreHarness()
    }

    override func tearDown() {
        harness.destroy()
        harness = nil
        super.tearDown()
    }

    private var core: ReosCore { harness.core }

    /// Routes by the path's last component(s); unknown paths fail.
    private func route(_ routes: [String: (StubURLProtocol.Recorded) -> (StubURLProtocol.Reply, TimeInterval)]) {
        StubURLProtocol.setHandler { request in
            for (suffix, handler) in routes where request.path.hasSuffix(suffix) {
                return handler(request)
            }
            return (.json(404, Fixtures.errorBody("not_found")), 0)
        }
    }

    private func okInit(token: String = Fixtures.token(), trackEvents: [String] = ["*"], present: [String: Any]? = nil, delay: TimeInterval = 0)
        -> (StubURLProtocol.Recorded) -> (StubURLProtocol.Reply, TimeInterval)
    {
        { _ in (.json(200, Fixtures.initBody(token: token, trackEvents: trackEvents, present: present)), delay) }
    }

    /// Every init issues a new token (t1, t2, ...), as the server does.
    private func freshInit(delay: @escaping (Int) -> TimeInterval = { _ in 0 }) -> (StubURLProtocol.Recorded) -> (StubURLProtocol.Reply, TimeInterval) {
        let count = Locked(0)
        return { _ in
            count.write { $0 += 1 }
            let n = count.read { $0 }
            return (.json(200, Fixtures.initBody(token: Fixtures.token(n))), delay(n))
        }
    }

    // MARK: - init

    func testInitRunsAfterConfigureWithKeyHeadersAndBody() throws {
        route(["/init": okInit()])
        harness.configure()
        XCTAssertTrue(StubURLProtocol.requests.isEmpty, "configure does no I/O by itself")
        waitUntil { StubURLProtocol.requests("/init").count == 1 }

        let request = try XCTUnwrap(StubURLProtocol.requests("/init").first)
        XCTAssertEqual(request.path, "/api/sdk/v1/init")
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.headers["Authorization"], "Bearer \(Fixtures.key)")
        XCTAssertEqual(request.headers["X-Reos-Sdk"], "ios/\(SDKInfo.version)")
        XCTAssertEqual(request.headers["Content-Type"], "application/json")
        let body = request.json
        XCTAssertEqual(body["reason"] as? String, "launch")
        XCTAssertEqual(body["platform"] as? String, "ios")
        XCTAssertEqual(body["bridgeVersion"] as? Int, 1)
        XCTAssertEqual(body["deviceId"] as? String, harness.storage.deviceId)
        XCTAssertEqual(body["capabilities"] as? [String], Fixtures.staticInfo.capabilities)
        XCTAssertNil(body["user"])
        waitUntil { core.debugState.token == Fixtures.token() }
    }

    /// A wrapper appends itself to the header and names
    /// itself in `init`.
    func testWrapperIsSentInTheHeaderAndInit() throws {
        route(["/init": okInit()])
        harness.configure(wrapper: ReosWrapper(name: "react-native", version: "0.1.0"))
        waitUntil { StubURLProtocol.requests("/init").count == 1 }

        let request = try XCTUnwrap(StubURLProtocol.requests("/init").first)
        XCTAssertEqual(request.headers["X-Reos-Sdk"], "ios/\(SDKInfo.version) react-native/0.1.0")
        let wrapper = try XCTUnwrap(request.json["wrapper"] as? [String: Any])
        XCTAssertEqual(wrapper["name"] as? String, "react-native")
        XCTAssertEqual(wrapper["version"] as? String, "0.1.0")
    }

    func testInitWaitsForTheAppToBecomeActive() {
        route(["/init": okInit()])
        harness.lifecycle.isActive = false
        harness.configure()
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 0)
        harness.lifecycle.onActive?()
        waitUntil { StubURLProtocol.requests("/init").count == 1 }
    }

    func testInitRetriesOnceOnServerErrorThenGivesUp() {
        route(["/init": { _ in (.json(503, Fixtures.errorBody("internal_error")), 0) }])
        harness.configure()
        waitUntil { StubURLProtocol.requests("/init").count == 2 }
        settle(0.4)
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 2, "one retry, never more")
        XCTAssertFalse(core.debugState.stopped)
    }

    func testInvalidKeyTurnsTheSDKOffForTheProcess() {
        route(["/init": { _ in (.json(401, Fixtures.errorBody("invalid_key")), 0) }])
        harness.configure()
        waitUntil { core.debugState.stopped }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        core.track("checkout_done", properties: [:])
        settle(0.4)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testUnsupportedSDKTurnsOff() {
        route(["/init": { _ in (.json(426, Fixtures.errorBody("unsupported_sdk")), 0) }])
        harness.configure()
        waitUntil { core.debugState.stopped }
    }

    func testDisabledPersistsRecheckAndSkipsLaterLaunches() throws {
        route(["/init": { _ in (.json(200, ["enabled": false, "recheckAfterSeconds": 21600]), 0) }])
        harness.configure()
        waitUntil { core.debugState.serverDisabled }
        let until = try XCTUnwrap(harness.storage.disabledUntil)
        XCTAssertEqual(until.timeIntervalSinceNow, 21600, accuracy: 60)

        core.track("checkout_done", properties: [:])
        core.showFeedback()
        settle(0.4)
        XCTAssertEqual(StubURLProtocol.requests.count, 1, "silent while disabled")

        // The next launch, same device storage: no init before disabledUntil.
        let next = CoreHarness(suiteName: harness.suiteName)
        next.configure()
        settle(0.4)
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 1)
        XCTAssertTrue(next.core.debugState.serverDisabled)
    }

    func testMalformedKeyAndBadCustomEnvironmentNeverHitTheNetwork() {
        harness.core.configure(publishableKey: "pk_live_123", options: ReosOptions())
        let other = CoreHarness()
        other.core.configure(publishableKey: Fixtures.key, options: ReosOptions(environment: .custom(URL(string: "http://example.com")!)))
        settle(0.3)
        XCTAssertTrue(core.debugState.stopped)
        XCTAssertTrue(other.core.debugState.stopped)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        other.destroy()
    }

    func testCustomEnvironmentIsTheAPIBase() throws {
        route(["/init": okInit()])
        harness.configure(environment: .custom(URL(string: "http://127.0.0.1:8787/ignored")!))
        waitUntil { StubURLProtocol.requests("/init").count == 1 }
        XCTAssertEqual(StubURLProtocol.requests.first?.path, "/api/sdk/v1/init")
    }

    // MARK: - identify and the identity queue

    func testIdentifyBeforeConfigureIsCarriedByInitAndNotResent() throws {
        route(["/init": okInit(), "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "x")), 0) }])
        core.identify(userId: "user_42", traits: ["plan": "pro"], userHash: "abc")
        harness.configure()
        waitUntil { core.debugState.token != nil }
        let user = try XCTUnwrap(StubURLProtocol.requests("/init").first?.json["user"] as? [String: Any])
        XCTAssertEqual(user["userId"] as? String, "user_42")
        XCTAssertEqual(user["userHash"] as? String, "abc")
        XCTAssertEqual((user["traits"] as? [String: Any])?["plan"] as? String, "pro")

        // Same identity again (every launch calls identify): nothing to send.
        core.identify(userId: "user_42", traits: ["plan": "pro"], userHash: "abc")
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/identify").count, 0)
        XCTAssertEqual(core.debugState.sentUserId, "user_42")
    }

    func testIdentifyBeforeTheLaunchInitRidesOnIt() throws {
        route(["/init": okInit(), "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "x")), 0) }])
        harness.configure()
        core.identify(userId: "a", traits: [:], userHash: nil)
        core.identify(userId: "b", traits: [:], userHash: nil)
        waitUntil { core.debugState.token != nil }
        settle(0.2)
        XCTAssertEqual(StubURLProtocol.requests("/identify").count, 0, "no session yet: the init carries the latest identity")
        let user = try XCTUnwrap(StubURLProtocol.requests("/init").first?.json["user"] as? [String: Any])
        XCTAssertEqual(user["userId"] as? String, "b")
    }

    func testIdentityQueueKeepsOrderAndNeverOverlaps() {
        route([
            "/init": okInit(),
            "/identify": { r in (.json(200, Fixtures.identifyBody(token: "after-\(r.json["userId"] ?? "")")), 0.15) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "a", traits: [:], userHash: nil)
        core.identify(userId: "b", traits: [:], userHash: nil)
        core.identify(userId: "c", traits: [:], userHash: nil)
        waitUntil { core.debugState.token == "after-c" }
        let order = StubURLProtocol.requests.map { ($0.path as NSString).lastPathComponent }
        XCTAssertEqual(order, ["init", "identify", "identify", "identify"])
        XCTAssertEqual(StubURLProtocol.requests("/identify").map { $0.json["userId"] as? String }, ["a", "b", "c"])
        XCTAssertEqual(StubURLProtocol.identityQueueOverlaps, 0)
    }

    func testSentRecordIsSetOnlyOn200AndClearedOnFailure() {
        var identifyStatus = 500
        route([
            "/init": okInit(),
            "/identify": { _ in identifyStatus == 200
                ? (.json(200, Fixtures.identifyBody(token: "t2")), 0)
                : (.json(identifyStatus, Fixtures.errorBody("internal_error")), 0)
            },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }

        core.identify(userId: "u", traits: [:], userHash: nil)
        waitUntil { StubURLProtocol.requests("/identify").count == 1 }
        settle(0.1)
        XCTAssertNil(core.debugState.sentUserId)

        // Failed before: the same identify sends again.
        identifyStatus = 200
        core.identify(userId: "u", traits: [:], userHash: nil)
        waitUntil { core.debugState.sentUserId == "u" }
        XCTAssertEqual(StubURLProtocol.requests("/identify").count, 2)

        // Equal to the sent record: no request. A new userHash: sends.
        core.identify(userId: "u", traits: [:], userHash: nil)
        settle(0.2)
        XCTAssertEqual(StubURLProtocol.requests("/identify").count, 2)
        core.identify(userId: "u", traits: [:], userHash: "hash")
        waitUntil { StubURLProtocol.requests("/identify").count == 3 }
        XCTAssertEqual(StubURLProtocol.requests("/identify").last?.json["userHash"] as? String, "hash")
    }

    func testIdentifyWithoutTraitsKeepsStoredTraitsAndSendsNone() {
        route(["/init": okInit(), "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "t2")), 0) }])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "u", traits: ["plan": "pro"], userHash: nil)
        core.identify(userId: "u", traits: [:], userHash: "h")
        waitUntil { StubURLProtocol.requests("/identify").count == 2 }
        XCTAssertNotNil(StubURLProtocol.requests("/identify")[0].json["traits"])
        XCTAssertNil(StubURLProtocol.requests("/identify")[1].json["traits"], "absent: the server keeps them")
        XCTAssertEqual(harness.storage.identity?.traits, ["plan": "pro"])
    }

    func testResetDropsTokenAtOnceCancelsQueuedWorkAndIgnoresInFlight() throws {
        route([
            "/init": { r in
                let refresh = (r.json["reason"] as? String) == "refresh"
                return (.json(200, Fixtures.initBody(token: refresh ? "fresh" : Fixtures.token())), 0)
            },
            "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "stale")), 0.5) },
        ])
        core.identify(userId: "old", traits: [:], userHash: nil)
        harness.configure()
        waitUntil { core.debugState.token == Fixtures.token() }
        let deviceBefore = harness.storage.deviceId

        core.identify(userId: "x", traits: [:], userHash: nil) // in flight for 0.5 s
        waitUntil { StubURLProtocol.requests("/identify").count == 1 }
        core.identify(userId: "y", traits: [:], userHash: nil) // queued
        core.reset()
        XCTAssertNil(core.debugState.token, "dropped at once")
        XCTAssertNil(harness.storage.identity)
        XCTAssertNotEqual(harness.storage.deviceId, deviceBefore, "deviceId rotated")

        waitUntil { core.debugState.token == "fresh" }
        settle(0.7)
        XCTAssertEqual(core.debugState.token, "fresh", "the in-flight identify's reply is ignored")
        XCTAssertEqual(StubURLProtocol.requests("/identify").map { $0.json["userId"] as? String }, ["x"], "queued y cancelled")
        let refresh = try XCTUnwrap(StubURLProtocol.requests("/init").last?.json)
        XCTAssertEqual(refresh["reason"] as? String, "refresh")
        XCTAssertEqual(refresh["deviceId"] as? String, harness.storage.deviceId)
        XCTAssertNil(refresh["user"])
        XCTAssertNil(core.debugState.sentUserId)
    }

    func testRefreshInitQueuesBehindIdentify() {
        route([
            "/init": okInit(),
            "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "t2")), 0.3) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "u", traits: [:], userHash: nil)
        waitUntil { StubURLProtocol.requests("/identify").count == 1 }
        let refreshed = expectation(description: "refresh")
        core.refreshTokenForPage { token in
            XCTAssertNotNil(token)
            refreshed.fulfill()
        }
        wait(for: [refreshed], timeout: 3)
        let order = StubURLProtocol.requests.map { ($0.path as NSString).lastPathComponent }
        XCTAssertEqual(order, ["init", "identify", "init"])
        XCTAssertEqual(StubURLProtocol.requests("/init").last?.json["reason"] as? String, "refresh")
        XCTAssertEqual(StubURLProtocol.identityQueueOverlaps, 0)
    }

    func testIdentifyRefreshesAnExpiringTokenFirst() {
        let clock = TestClock()
        let h = CoreHarness(now: { clock.now })
        defer { h.destroy() }
        StubURLProtocol.setHandler { r in
            if r.path.hasSuffix("/init") { return (.json(200, Fixtures.initBody(token: "short", expiresIn: 3600, now: clock.now)), 0) }
            return (.json(200, Fixtures.identifyBody(token: "t2", now: clock.now)), 0)
        }
        h.configure()
        waitUntil { h.core.debugState.token == "short" }
        clock.advance(3600 - 60) // one minute left: inside the margin
        h.core.identify(userId: "u", traits: [:], userHash: nil)
        waitUntil { StubURLProtocol.requests("/identify").count == 1 }
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 2, "refreshed inline before identify")
    }

    func testIdentifyTokenExpiredRefreshesOnceAndRetriesOnce() {
        var identifyCalls = 0
        route([
            "/init": okInit(),
            "/identify": { _ in
                identifyCalls += 1
                return identifyCalls == 1
                    ? (.json(401, Fixtures.errorBody("token_expired")), 0)
                    : (.json(200, Fixtures.identifyBody(token: "t2")), 0)
            },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "u", traits: [:], userHash: nil)
        waitUntil { core.debugState.sentUserId == "u" }
        // The refresh init carries the persisted identity, so the server has
        // it and the retry has nothing left to send.
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 2)
        XCTAssertEqual((StubURLProtocol.requests("/init").last?.json["user"] as? [String: Any])?["userId"] as? String, "u")
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/identify").count, 1)
    }

    // MARK: - track

    func testTrackSendsOnlyListedEventsAfterTheFlushDelay() throws {
        route(["/init": okInit(trackEvents: ["checkout_done"]), "/track": { _ in (.json(200, ["accepted": 1]), 0) }])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("checkout_done", properties: ["total": 12.5, "bad key": 1])
        core.track("not_listed", properties: [:])
        settle(0.1)
        XCTAssertEqual(StubURLProtocol.requests("/track").count, 0, "waits for the flush delay")
        waitUntil { StubURLProtocol.requests("/track").count == 1 }
        let request = try XCTUnwrap(StubURLProtocol.requests("/track").first)
        XCTAssertEqual(request.headers["Authorization"], "Bearer \(Fixtures.token())")
        let events = try XCTUnwrap(request.json["events"] as? [[String: Any]])
        XCTAssertEqual(events.map { $0["name"] as? String }, ["checkout_done"])
        XCTAssertEqual(events.first?["properties"] as? [String: Double], ["total": 12.5])
        XCTAssertNotNil(events.first?["id"] as? String)
        XCTAssertNotNil(WireDate.parse(events.first?["timestamp"] as? String ?? ""))
    }

    func testTrackFlushesAtTwentyAndBatchesAtMostFifty() {
        var timing = ReosCore.Timing()
        timing.initDelayAfterConfigure = 0.05
        timing.flushDelay = 30
        let h = CoreHarness(timing: timing)
        defer { h.destroy() }
        route(["/init": okInit(), "/track": { _ in (.json(200, ["accepted": 20]), 0) }])
        h.configure()
        waitUntil { h.core.debugState.token != nil }
        for i in 0 ..< 20 { h.core.track("e\(i)", properties: [:]) }
        waitUntil { StubURLProtocol.requests("/track").count == 1 }
        XCTAssertEqual((StubURLProtocol.requests("/track").first?.json["events"] as? [Any])?.count, 20)
    }

    func testEventsWaitForInitAndKeepAtMostOneHundred() {
        route(["/init": { _ in (.json(400, Fixtures.errorBody("validation_failed")), 0) }])
        harness.configure()
        waitUntil { StubURLProtocol.requests("/init").count == 1 }
        for i in 0 ..< 150 { core.track("e\(i)", properties: [:]) }
        XCTAssertEqual(core.debugState.queuedEvents, 100)
        XCTAssertEqual(StubURLProtocol.requests("/track").count, 0)
    }

    func testRateLimitDropsTheBatchAndHonoursRetryAfter() {
        var status = 429
        route([
            "/init": okInit(),
            "/track": { _ in status == 429 ? (.json(429, ["error": "Too Many Requests"], headers: ["Retry-After": "1"]), 0) : (.json(200, ["accepted": 1]), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        waitUntil { StubURLProtocol.requests("/track").count == 1 }
        status = 200
        core.track("b", properties: [:])
        settle(0.5)
        XCTAssertEqual(StubURLProtocol.requests("/track").count, 1, "no retry storm inside Retry-After")
        waitUntil(3) { StubURLProtocol.requests("/track").count == 2 }
        let names = (StubURLProtocol.requests("/track").last?.json["events"] as? [[String: Any]])?.map { $0["name"] as? String }
        XCTAssertEqual(names, ["b"], "the rate-limited batch was dropped")
    }

    func testTrackTokenExpiredRefreshesAndRetriesOnce() {
        var trackCalls = 0
        route([
            "/init": okInit(),
            "/track": { _ in
                trackCalls += 1
                return trackCalls == 1 ? (.json(401, Fixtures.errorBody("token_expired")), 0) : (.json(200, ["accepted": 1]), 0)
            },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        waitUntil { StubURLProtocol.requests("/track").count == 2 }
        XCTAssertEqual(StubURLProtocol.requests("/init").last?.json["reason"] as? String, "refresh")
        settle(0.4)
        XCTAssertEqual(StubURLProtocol.requests("/track").count, 2, "retried once")
    }

    func testResetDiscardsUnsentEvents() {
        route(["/init": okInit(), "/track": { _ in (.json(200, ["accepted": 1]), 0) }])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        core.track("b", properties: [:])
        core.reset()
        settle(0.6)
        XCTAssertEqual(StubURLProtocol.requests("/track").count, 0)
    }

    func testTrackListUpdatesFromTheResponse() {
        route(["/init": okInit(trackEvents: ["a"]), "/track": { _ in (.json(200, ["accepted": 1, "trackEvents": ["b"]]), 0) }])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        waitUntil { core.debugState.trackEvents == ["b"] }
    }

    // MARK: - presents

    private func present(id: String = "imp-1", url: String = "https://www.reos.ai/sdk/v1/prompt/imp-1?embed=sdk", expiresIn: TimeInterval = 600) -> [String: Any] {
        ["id": id, "url": url, "presentation": "overlay", "delayMs": 0, "expiresAt": WireDate.format(Date().addingTimeInterval(expiresIn))]
    }

    func testAPresentThatCannotShowIsAckedDropped() throws {
        // No foreground scene in a unit-test process: the prompt cannot show.
        route(["/init": okInit(present: present()), "/present/ack": { _ in (.json(200, ["ok": true]), 0) }])
        harness.configure()
        waitUntil { StubURLProtocol.requests("/present/ack").count == 1 }
        let ack = try XCTUnwrap(StubURLProtocol.requests("/present/ack").first)
        XCTAssertEqual(ack.json as NSDictionary, ["id": "imp-1", "status": "dropped", "reason": "background"] as NSDictionary)
        XCTAssertEqual(ack.headers["Authorization"], "Bearer \(Fixtures.token())")
    }

    func testExpiredAndForeignPresentsAreDropped() {
        route([
            "/init": okInit(),
            "/track": { r in
                let name = (r.json["events"] as? [[String: Any]])?.first?["name"] as? String
                let p = name == "expired"
                    ? self.present(id: "old", expiresIn: -5)
                    : self.present(id: "foreign", url: "https://evil.example.com/x")
                return (.json(200, ["accepted": 1, "present": p]), 0)
            },
            "/present/ack": { _ in (.json(200, ["ok": true]), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("expired", properties: [:])
        waitUntil { StubURLProtocol.requests("/present/ack").count == 1 }
        core.track("foreign", properties: [:])
        waitUntil { StubURLProtocol.requests("/present/ack").count == 2 }
        let reasons = StubURLProtocol.requests("/present/ack").map { $0.json["reason"] as? String }
        XCTAssertEqual(reasons, ["expired", "unsupported"])
    }

    func testPausedPromptsAreAckedHostVetoed() {
        route(["/init": okInit(present: present()), "/present/ack": { _ in (.json(200, ["ok": true]), 0) }])
        core.setPromptsPaused(true)
        harness.configure()
        waitUntil { StubURLProtocol.requests("/present/ack").count == 1 }
        XCTAssertEqual(StubURLProtocol.requests("/present/ack").first?.json["reason"] as? String, "host_vetoed")
    }

    func testRefreshInitNeverPresents() {
        route(["/init": okInit(present: present()), "/present/ack": { _ in (.json(200, ["ok": true]), 0) }])
        harness.configure()
        waitUntil { StubURLProtocol.requests("/present/ack").count == 1 }
        let done = expectation(description: "refresh")
        core.refreshTokenForPage { _ in done.fulfill() }
        wait(for: [done], timeout: 3)
        settle(0.2)
        XCTAssertEqual(StubURLProtocol.requests("/present/ack").count, 1)
    }

    func testATrackReplyInFlightAtResetPresentsNothing() {
        route([
            "/init": okInit(),
            "/track": { _ in (.json(200, ["accepted": 1, "present": self.present()]), 0.4) },
            "/present/ack": { _ in (.json(200, ["ok": true]), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        waitUntil { StubURLProtocol.requests("/track").count == 1 }
        core.reset()
        settle(0.8)
        XCTAssertEqual(StubURLProtocol.requests("/present/ack").count, 0)
        XCTAssertFalse(core.coordinator.isPresenting)
    }

    // MARK: - lifecycle

    func testForegroundAfterRefreshAgeReinitsAndSendsAppForeground() {
        let clock = TestClock()
        let h = CoreHarness(now: { clock.now })
        defer { h.destroy() }
        route([
            "/init": { _ in (.json(200, Fixtures.initBody(now: clock.now, trackEvents: ["$app_foreground"])), 0) },
            "/track": { _ in (.json(200, ["accepted": 1]), 0) },
        ])
        h.configure()
        waitUntil { h.core.debugState.token != nil }
        h.lifecycle.onBackground?()
        settle(0.1)
        clock.advance(3700)
        h.lifecycle.onActive?()
        waitUntil { StubURLProtocol.requests("/init").count == 2 }
        XCTAssertEqual(StubURLProtocol.requests("/init").last?.json["reason"] as? String, "foreground")
        waitUntil { StubURLProtocol.requests("/track").count == 1 }
        let name = (StubURLProtocol.requests("/track").first?.json["events"] as? [[String: Any]])?.first?["name"] as? String
        XCTAssertEqual(name, "$app_foreground")
    }

    func testShortBackgroundDoesNothing() {
        route(["/init": okInit(trackEvents: ["$app_foreground"])])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        harness.lifecycle.onBackground?()
        harness.lifecycle.onActive?()
        settle(0.5)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testHostCannotSendReservedEvents() {
        route(["/init": okInit(), "/track": { _ in (.json(200, ["accepted": 1]), 0) }])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("$app_foreground", properties: [:])
        settle(0.4)
        XCTAssertEqual(StubURLProtocol.requests("/track").count, 0)
    }

    // MARK: - Recovery

    private func backgroundAndReturn(_ h: CoreHarness) {
        h.lifecycle.onBackground?()
        settle(0.05)
        h.lifecycle.onActive?()
    }

    func testAFailedLaunchInitRecoversOnTheNextForeground() {
        var up = false
        route(["/init": { _ in up ? (.json(200, Fixtures.initBody()), 0) : (.json(503, Fixtures.errorBody("internal_error")), 0) }])
        harness.configure()
        waitUntil { StubURLProtocol.requests("/init").count == 2 }
        settle(0.3)
        XCTAssertNil(core.debugState.token)
        up = true
        backgroundAndReturn(harness)
        waitUntil { core.debugState.token != nil }
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 3)
        XCTAssertEqual(StubURLProtocol.requests("/init").last?.json["reason"] as? String, "foreground")
    }

    func testFeedbackWithNoSessionAsksForOne() {
        var up = false
        route(["/init": { _ in up ? (.json(200, Fixtures.initBody()), 0) : (.json(503, Fixtures.errorBody("internal_error")), 0) }])
        harness.configure()
        waitUntil { StubURLProtocol.requests("/init").count == 2 }
        settle(0.3)
        up = true
        core.showFeedback()
        waitUntil { core.debugState.token != nil }
        XCTAssertEqual(StubURLProtocol.requests("/init").last?.json["reason"] as? String, "refresh")
    }

    func testFeedbackWithAStaleTokenRefreshesIt() {
        let clock = TestClock()
        let h = CoreHarness(now: { clock.now })
        defer { h.destroy() }
        let served = Locked(0)
        route(["/init": { _ in
            served.write { $0 += 1 }
            return (.json(200, Fixtures.initBody(token: Fixtures.token(served.read { $0 }), now: clock.now)), 0)
        }])
        h.configure()
        waitUntil { h.core.debugState.token != nil }
        let first = h.core.debugState.token
        clock.advance(3700)
        h.core.showFeedback()
        waitUntil { StubURLProtocol.requests("/init").count == 2 }
        XCTAssertEqual(StubURLProtocol.requests("/init").last?.json["reason"] as? String, "refresh")
        waitUntil { h.core.debugState.token != first }
    }

    func testADisabledChannelIsRecheckedOnForegroundOnceItsCooldownIsOver() {
        let clock = TestClock()
        let h = CoreHarness(now: { clock.now })
        defer { h.destroy() }
        var enabled = false
        route(["/init": { _ in enabled ? (.json(200, Fixtures.initBody(now: clock.now)), 0) : (.json(200, ["enabled": false, "recheckAfterSeconds": 600]), 0) }])
        h.configure()
        waitUntil { h.core.debugState.serverDisabled }
        backgroundAndReturn(h)
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 1, "inside the cooldown")
        enabled = true
        clock.advance(601)
        backgroundAndReturn(h)
        waitUntil { h.core.debugState.token != nil }
        XCTAssertFalse(h.core.debugState.serverDisabled)
        XCTAssertNil(h.storage.disabledUntil)
    }

    func testALaunchSkippedForACachedCooldownRechecksAfterIt() {
        let clock = TestClock()
        let h = CoreHarness(now: { clock.now })
        defer { h.destroy() }
        h.storage.disabledUntil = clock.now.addingTimeInterval(600)
        route(["/init": { _ in (.json(200, Fixtures.initBody(now: clock.now)), 0) }])
        h.configure()
        waitUntil { h.core.debugState.serverDisabled }
        settle(0.2)
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 0)
        clock.advance(601)
        backgroundAndReturn(h)
        waitUntil { h.core.debugState.token != nil }
        XCTAssertNil(h.storage.disabledUntil)
    }

    func testDisabledMidSessionWaitsOutTheDefaultCooldown() throws {
        route([
            "/init": okInit(),
            "/track": { _ in (.json(403, Fixtures.errorBody("disabled")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        waitUntil { core.debugState.serverDisabled }
        let until = try XCTUnwrap(harness.storage.disabledUntil)
        XCTAssertEqual(until.timeIntervalSinceNow, InitResponse.defaultRecheckSeconds, accuracy: 60)
        backgroundAndReturn(harness)
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 1)
    }

    func testOverlappingPageTokenRequestsShareOneRefresh() {
        route(["/init": okInit(delay: 0.2)])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        var results: [TokenSnapshot?] = []
        for _ in 0 ..< 3 { core.refreshTokenForPage { results.append($0) } }
        waitUntil { results.count == 3 }
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 2)
        XCTAssertTrue(results.allSatisfy { $0 != nil })
    }

    func testResetReleasesPageTokenWaiters() {
        route(["/init": okInit(delay: 0.3)])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        var results: [TokenSnapshot?] = []
        core.refreshTokenForPage { results.append($0) }
        core.reset()
        waitUntil { results.count == 1 }
        XCTAssertNil(results.first ?? nil, "the old session's refresh answers nothing")
    }

    func testResetClearsTheOldDevicesRateLimit() {
        var limited = true
        route([
            "/init": okInit(),
            "/track": { _ in limited ? (.json(429, Fixtures.errorBody("rate_limited"), headers: ["Retry-After": "3600"]), 0) : (.json(200, ["accepted": 1]), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        waitUntil { StubURLProtocol.requests("/track").count == 1 }
        limited = false
        core.reset()
        waitUntil { StubURLProtocol.requests("/init").count == 2 && core.debugState.token != nil }
        core.track("b", properties: [:])
        waitUntil { StubURLProtocol.requests("/track").count == 2 }
    }

    func testResetWhileAnInvalidTokenRefreshWaitsDoesNotTurnTheSDKOff() {
        var identifyGate = true
        route([
            "/init": okInit(),
            "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "after-identify")), identifyGate ? 0.4 : 0) },
            "/track": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        // The identify holds the identity queue, so the track's refresh waits behind it.
        core.identify(userId: "u1", traits: [:], userHash: nil)
        core.track("a", properties: [:])
        waitUntil { StubURLProtocol.requests("/track").count == 1 }
        identifyGate = false
        core.reset()
        settle(0.6)
        XCTAssertFalse(core.debugState.stopped, "a cancelled refresh is not a refusal")
        waitUntil { core.debugState.token != nil }
    }

    func testResetDuringAnIdentifyInvalidTokenRefreshDoesNotTurnTheSDKOff() {
        let inits = Locked(0)
        route([
            "/init": { _ in
                inits.write { $0 += 1 }
                // The identify's inline refresh (the second init) is slow.
                return (.json(200, Fixtures.initBody()), inits.read { $0 } == 2 ? 0.5 : 0)
            },
            "/identify": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        waitUntil { StubURLProtocol.requests("/init").count == 2 }
        core.reset()
        settle(0.7)
        XCTAssertFalse(core.debugState.stopped, "a cancelled refresh is not a refusal")
        waitUntil { core.debugState.token != nil }
    }

    func testAnInvalidTokenWhoseRefreshFailsOnTheNetworkKeepsTheSDKOn() {
        let inits = Locked(0)
        route([
            "/init": { _ in
                inits.write { $0 += 1 }
                return inits.read { $0 } == 1 ? (.json(200, Fixtures.initBody()), 0) : (.json(503, Fixtures.errorBody("internal_error")), 0)
            },
            "/track": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        waitUntil { StubURLProtocol.requests("/init").count == 3 }
        settle(0.3)
        XCTAssertFalse(core.debugState.stopped, "an outage is not a refusal")
    }

    func testAnInvalidTokenRefusedAgainAfterTheRefreshTurnsTheSDKOff() {
        route([
            "/init": freshInit(),
            "/track": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        waitUntil { core.debugState.stopped }
        XCTAssertEqual(StubURLProtocol.requests("/track").count, 2, "one retry after the refresh")
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 2)
    }

    func testARateLimitedRefreshAfterAnInvalidTokenKeepsTheSDKOn() {
        let inits = Locked(0)
        route([
            "/init": { _ in
                inits.write { $0 += 1 }
                return inits.read { $0 } == 1 ? (.json(200, Fixtures.initBody()), 0) : (.json(429, Fixtures.errorBody("rate_limited"), headers: ["Retry-After": "30"]), 0)
            },
            "/track": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        waitUntil { StubURLProtocol.requests("/init").count == 2 }
        settle(0.3)
        XCTAssertFalse(core.debugState.stopped, "a rate limit is not a refusal")
    }

    func testAnIdentifyInvalidTokenWhoseRefreshFailsOnTheNetworkKeepsTheSDKOn() {
        let inits = Locked(0)
        route([
            "/init": { _ in
                inits.write { $0 += 1 }
                return inits.read { $0 } == 1 ? (.json(200, Fixtures.initBody()), 0) : (.json(503, Fixtures.errorBody("internal_error")), 0)
            },
            "/identify": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        waitUntil { StubURLProtocol.requests("/init").count == 3 }
        settle(0.3)
        XCTAssertFalse(core.debugState.stopped)
        XCTAssertEqual(StubURLProtocol.requests("/identify").count, 1)
    }

    func testAnIdentifyInvalidTokenIsSettledByTheRefreshInit() {
        route([
            "/init": okInit(),
            "/identify": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        waitUntil { core.debugState.sentUserId == "u1" }
        settle(0.3)
        // The refresh init carried the identity: nothing left to resend.
        XCTAssertEqual(StubURLProtocol.requests("/identify").count, 1)
        XCTAssertEqual((StubURLProtocol.requests("/init").last?.json["user"] as? [String: Any])?["userId"] as? String, "u1")
        XCTAssertFalse(core.debugState.stopped)
    }

    func testASupersededIdentifyIsNotResentAfterTheRefresh() {
        let identifies = Locked(0)
        route([
            "/init": okInit(),
            "/identify": { _ in
                identifies.write { $0 += 1 }
                return (.json(401, Fixtures.errorBody("invalid_token")), identifies.read { $0 } == 1 ? 0.2 : 0)
            },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "a", traits: [:], userHash: nil)
        // B replaces the stored identity while A is in flight: the refresh
        // init carries B, and A is not sent again over it.
        core.identify(userId: "b", traits: [:], userHash: nil)
        waitUntil { StubURLProtocol.requests("/init").count == 2 && core.debugState.sentUserId == "b" }
        settle(0.4)
        XCTAssertEqual(StubURLProtocol.requests("/identify").map { $0.json["userId"] as? String }, ["a"])
        XCTAssertEqual((StubURLProtocol.requests("/init").last?.json["user"] as? [String: Any])?["userId"] as? String, "b")
        XCTAssertFalse(core.debugState.stopped)
    }

    func testASecondInvalidTokenOnAnotherCallBeforeAnySuccessTurnsTheSDKOff() {
        route([
            "/init": freshInit(),
            "/identify": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
            "/track": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        waitUntil { StubURLProtocol.requests("/init").count == 2 }
        settle(0.2)
        XCTAssertFalse(core.debugState.stopped, "one invalid_token: re-init")
        core.track("a", properties: [:])
        waitUntil { core.debugState.stopped }
        XCTAssertEqual(StubURLProtocol.requests("/track").count, 1)
    }

    func testASuccessInBetweenStartsTheInvalidTokenCountAfresh() {
        let tracks = Locked(0)
        route([
            "/init": okInit(),
            "/identify": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
            "/track": { _ in
                tracks.write { $0 += 1 }
                // a: 200; b: invalid_token, then 200 on its retry.
                return tracks.read { $0 } == 2 ? (.json(401, Fixtures.errorBody("invalid_token")), 0) : (.json(200, ["accepted": 1]), 0)
            },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        waitUntil { StubURLProtocol.requests("/init").count == 2 }
        core.track("a", properties: [:])
        waitUntil { StubURLProtocol.requests("/track").count == 1 }
        core.track("b", properties: [:])
        waitUntil { StubURLProtocol.requests("/track").count == 3 }
        settle(0.3)
        XCTAssertFalse(core.debugState.stopped, "the 200 in between started the count afresh")
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 3)
    }

    func testATokenArrivingInsideTheMarginIsNotRefreshedAhead() {
        route([
            "/init": { _ in (.json(200, Fixtures.initBody(expiresIn: 120)), 0) },
            "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "after")), 0) },
            "/track": { _ in (.json(200, ["accepted": 1]), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.track("a", properties: [:])
        core.identify(userId: "u1", traits: [:], userHash: nil)
        waitUntil { StubURLProtocol.requests("/track").count == 1 && core.debugState.sentUserId == "u1" }
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 1, "a clock ahead of the server's: every replacement would look the same")
    }

    // MARK: - Overlap, acks, silence, launch latch

    func testOverlappingRefusalsOfOneTokenCountOnce() {
        let identifies = Locked(0)
        let tracks = Locked(0)
        route([
            "/init": freshInit(),
            "/identify": { _ in
                identifies.write { $0 += 1 }
                // Both refusals are of t1 and overlap: track's refresh waits
                // behind this identify on the identity queue.
                return identifies.read { $0 } == 1
                    ? (.json(401, Fixtures.errorBody("invalid_token")), 0.6)
                    : (.json(200, Fixtures.identifyBody(token: "after-identify")), 0)
            },
            "/track": { _ in
                tracks.write { $0 += 1 }
                return tracks.read { $0 } == 1 ? (.json(401, Fixtures.errorBody("invalid_token")), 0) : (.json(200, ["accepted": 1]), 0)
            },
        ])
        harness.configure()
        waitUntil { core.debugState.token == Fixtures.token(1) }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        core.track("a", properties: [:])
        waitUntil(5) { core.debugState.sentUserId == "u1" }
        settle(0.3)
        XCTAssertFalse(core.debugState.stopped, "both refusals were of one token")
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 3, "launch, identify's refresh, track's refresh")
        XCTAssertEqual(StubURLProtocol.requests("/track").count, 2, "track retried once with the new token")
    }

    func testAnAckRefreshesAndRetriesOnceOnAnExpiredToken() {
        let acks = Locked(0)
        route([
            "/init": freshInit(),
            "/present/ack": { _ in
                acks.write { $0 += 1 }
                return acks.read { $0 } == 1 ? (.json(401, Fixtures.errorBody("token_expired")), 0) : (.json(200, ["ok": true]), 0)
            },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.currentGeneration { gen in self.core.acknowledge("imp-9", .closed, reason: .page, durationMs: 1200, generation: gen) }
        waitUntil { StubURLProtocol.requests("/present/ack").count == 2 }
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 2)
        let retried = StubURLProtocol.requests("/present/ack").last
        XCTAssertEqual(retried?.json["id"] as? String, "imp-9")
        XCTAssertEqual(retried?.json["durationMs"] as? Int, 1200)
        XCTAssertEqual(retried?.headers["Authorization"], "Bearer \(Fixtures.token(2))")
    }

    func testAnAckWhoseInvalidTokenRefreshIsRefusedTurnsTheSDKOff() {
        let inits = Locked(0)
        route([
            "/init": { _ in
                inits.write { $0 += 1 }
                return inits.read { $0 } == 1 ? (.json(200, Fixtures.initBody()), 0) : (.json(403, Fixtures.errorBody("forbidden")), 0)
            },
            "/present/ack": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.currentGeneration { gen in self.core.acknowledge("imp-9", .shown, reason: nil, generation: gen) }
        waitUntil { core.debugState.stopped }
        XCTAssertEqual(StubURLProtocol.requests("/present/ack").count, 1)
    }

    func testAQueuedRefreshStaysSilentOnceTheChannelWentDisabled() {
        route([
            "/init": okInit(),
            "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "after-identify")), 0.5) },
            "/track": { _ in (.json(403, Fixtures.errorBody("disabled")), 0) },
        ])
        harness.configure()
        waitUntil { core.debugState.token != nil }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        var answered = false
        core.refreshTokenForPage { _ in answered = true } // queued behind the identify
        core.track("a", properties: [:])
        waitUntil { core.debugState.serverDisabled }
        waitUntil { answered }
        settle(0.2)
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 1, "no init during the silent cooldown")
    }

    func testResetSettlesALaunchInitItCancelled() {
        route([
            "/init": freshInit(),
            "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "after-identify")), 0.5) },
        ])
        harness.lifecycle.isActive = false
        harness.configure()
        settle(0.1)
        // A session before the first active (a page refresh), then an identify
        // holding the queue when the launch init is queued behind it.
        var refreshed = false
        core.refreshTokenForPage { _ in refreshed = true }
        waitUntil { refreshed }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        settle(0.05)
        harness.lifecycle.onActive?()
        settle(0.15) // the launch init is scheduled 0.05 s after configure and now queued
        XCTAssertFalse(core.debugState.launchSettled)
        core.reset()
        waitUntil { core.debugState.token != nil && core.debugState.launchSettled }
    }

    func testARefusalOfATokenAlreadyReplacedRetriesWithTheCurrentOne() {
        let acks = Locked(0)
        let tracks = Locked(0)
        route([
            "/init": freshInit(),
            "/present/ack": { _ in
                acks.write { $0 += 1 }
                // Sent with t1 and held; refused only after track's refresh installed t2.
                return acks.read { $0 } == 1 ? (.json(401, Fixtures.errorBody("invalid_token")), 0.6) : (.json(200, ["ok": true]), 0)
            },
            "/track": { _ in
                tracks.write { $0 += 1 }
                return tracks.read { $0 } == 1 ? (.json(401, Fixtures.errorBody("invalid_token")), 0) : (.json(200, ["accepted": 1]), 0)
            },
        ])
        harness.configure()
        waitUntil { core.debugState.token == Fixtures.token(1) }
        core.currentGeneration { gen in self.core.acknowledge("imp-7", .shown, reason: nil, generation: gen) }
        core.track("a", properties: [:])
        waitUntil { core.debugState.token == Fixtures.token(2) }
        waitUntil(5) { StubURLProtocol.requests("/present/ack").count == 2 }
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/present/ack").last?.headers["Authorization"], "Bearer \(Fixtures.token(2))")
        XCTAssertEqual(StubURLProtocol.requests("/init").count, 2, "no second refresh for a token already replaced")
        XCTAssertFalse(core.debugState.stopped)
    }

    func testARefusalBeforeADisabledCooldownDoesNotCountAfterIt() {
        let clock = TestClock()
        let h = CoreHarness(now: { clock.now })
        defer { h.destroy() }
        let inits = Locked(0)
        let tracks = Locked(0)
        route([
            "/init": { _ in
                inits.write { $0 += 1 }
                switch inits.read({ $0 }) {
                case 2: return (.json(200, ["enabled": false, "recheckAfterSeconds": 600]), 0)
                default: return (.json(200, Fixtures.initBody(token: Fixtures.token(inits.read { $0 }), now: clock.now)), 0)
                }
            },
            "/track": { _ in
                tracks.write { $0 += 1 }
                // t1 refused; after the cooldown the new token's first call refused once, then fine.
                return tracks.read { $0 } <= 2 ? (.json(401, Fixtures.errorBody("invalid_token")), 0) : (.json(200, ["accepted": 1]), 0)
            },
        ])
        h.configure()
        waitUntil { h.core.debugState.token == Fixtures.token(1) }
        h.core.track("a", properties: [:])
        waitUntil { h.core.debugState.serverDisabled }
        clock.advance(601)
        backgroundAndReturn(h)
        waitUntil { h.core.debugState.token == Fixtures.token(3) }
        h.core.track("b", properties: [:])
        waitUntil(5) { StubURLProtocol.requests("/track").count == 3 }
        settle(0.3)
        XCTAssertFalse(h.core.debugState.stopped, "one refusal of the new chain: refresh and retry")
    }

    func testResetWhileSilentSettlesTheLaunchLatch() {
        route([
            "/init": freshInit(),
            "/identify": { _ in (.json(200, Fixtures.identifyBody(token: "after-identify")), 0.5) },
            "/track": { _ in (.json(403, Fixtures.errorBody("disabled")), 0) },
        ])
        harness.lifecycle.isActive = false
        harness.configure()
        settle(0.1)
        var refreshed = false
        core.refreshTokenForPage { _ in refreshed = true }
        waitUntil { refreshed }
        core.identify(userId: "u1", traits: [:], userHash: nil)
        core.track("a", properties: [:]) // answered 403 disabled while the identify runs
        settle(0.05)
        harness.lifecycle.onActive?()
        waitUntil { core.debugState.serverDisabled }
        XCTAssertFalse(core.debugState.launchSettled)
        core.reset()
        waitUntil { core.debugState.launchSettled }
    }

    func testAnIdentifyRefusalAfterAMidFlightDisableRecordsNothing() {
        let clock = TestClock()
        let h = CoreHarness(now: { clock.now })
        defer { h.destroy() }
        let inits = Locked(0)
        let tracks = Locked(0)
        route([
            "/init": { _ in
                inits.write { $0 += 1 }
                return (.json(200, Fixtures.initBody(token: Fixtures.token(inits.read { $0 }), now: clock.now)), 0)
            },
            // In flight with t1 while a track goes silent, then refused.
            "/identify": { _ in (.json(401, Fixtures.errorBody("invalid_token")), 0.5) },
            "/track": { _ in
                tracks.write { $0 += 1 }
                switch tracks.read({ $0 }) {
                case 1: return (.json(403, Fixtures.errorBody("disabled")), 0)
                case 2: return (.json(401, Fixtures.errorBody("invalid_token")), 0)
                default: return (.json(200, ["accepted": 1]), 0)
                }
            },
        ])
        h.configure()
        waitUntil { h.core.debugState.token == Fixtures.token(1) }
        h.core.identify(userId: "u1", traits: [:], userHash: nil)
        h.core.track("a", properties: [:])
        waitUntil { h.core.debugState.serverDisabled }
        settle(0.6) // the identify's refusal lands while silent
        clock.advance(InitResponse.defaultRecheckSeconds + 1)
        backgroundAndReturn(h)
        waitUntil { h.core.debugState.token == Fixtures.token(2) }
        h.core.track("b", properties: [:])
        waitUntil(5) { StubURLProtocol.requests("/track").count == 3 }
        settle(0.3)
        XCTAssertFalse(h.core.debugState.stopped, "one refusal of the new chain: refresh and retry")
    }
}
