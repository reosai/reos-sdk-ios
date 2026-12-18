import XCTest
@testable import ReosSDK

/// Clip start, chunks, finish, consent, refusals and heatmap views against
/// stubbed `/api/sdk/v1/behavior/*`. The engine is not started: the tests feed its inputs.
final class BehaviorCaptureTests: XCTestCase {
    private var capture: BehaviorCapture!
    private var uuidCounter = 0

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset { _ in (.failure(.notConnectedToInternet), 0) }
    }

    override func tearDown() {
        capture = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeCapture(
        optionWait: Bool = false,
        refreshed: String? = "tok2",
        refresh: ((@escaping (String?) -> Void) -> Void)? = nil,
        queue: DispatchQueue = DispatchQueue(label: "ai.reos.sdk.behavior.tests"),
        startsEngine: Bool = false
    ) -> BehaviorCapture {
        let api = BehaviorAPI(
            baseURL: URL(string: "https://www.reos.ai/api/sdk/v1")!,
            session: StubURLProtocol.session(),
            sdkHeader: "ios/0.1.0",
            callbackQueue: queue
        )
        let capture = BehaviorCapture(environment: BehaviorCapture.Environment(
            queue: queue,
            api: api,
            sessionToken: { "tok" },
            refreshToken: refresh ?? { $0(refreshed) },
            optionWait: optionWait,
            beginBackgroundTask: { _ in {} },
            random: { 0 },
            uuid: { UUID().uuidString.lowercased() },
            retryDelays: [0.05, 0.05],
            finishDelays: [0.05, 0.05],
            startsEngine: startsEngine
        ))
        self.capture = capture
        return capture
    }

    private func rule(_ id: String, screen: String, before: Int = 15, after: Int = 15) -> ReplayRule {
        ReplayRule(id: id, kind: .record, trigger: .pageView(UrlRule(match: .exact, value: screen)), beforeSeconds: before, afterSeconds: after)
    }

    private func section(
        rules: [ReplayRule]? = nil,
        heatmap: HeatmapConfig? = nil,
        wait: Bool = false,
        masking: MaskingConfig = .default
    ) -> CaptureSection {
        var frames = FrameSettings()
        frames.chunkSeconds = 1
        let replay = rules.map { ReplayConfig(ticket: "reos_bt_eu_ticket", rules: $0, masking: masking, bufferSeconds: 15, frames: frames) }
        return CaptureSection(waitForConsent: wait, config: CaptureConfig(replay: replay, heatmap: heatmap))
    }

    private func grant(after: Int) -> [String: Any] {
        ["clipId": "11111111-2222-4333-8444-555555555555", "uploadToken": "reos_bu_eu_up", "maxChunks": 120, "maxChunkBytes": 524_288, "afterSeconds": after]
    }

    private func route(_ routes: [(String, (StubURLProtocol.Recorded) -> StubURLProtocol.Reply)]) {
        StubURLProtocol.setHandler { request in
            for (suffix, reply) in routes where request.path.contains(suffix) {
                return (reply(request), 0)
            }
            return (.json(404, ["error": ["code": "not_found", "message": "x"]]), 0)
        }
    }

    private func feedScreen(_ name: String) {
        capture.receive(.screen(name: name, key: ScreenKey.key(name)!, ts: CaptureClock.now()))
    }

    private func feedFrames(_ count: Int) {
        let jpeg = BehaviorWireTests.fakeJpeg()
        for i in 0 ..< count {
            capture.receive(.frame(EncodedFrame(ts: CaptureClock.now() - Int64(count - i) * 200, width: 360, height: 780, jpeg: jpeg, wireframe: false)))
        }
    }

    private func startRunning(_ section: CaptureSection) {
        capture.apply(section)
        waitUntil { self.capture.debugState.running }
        capture.receive(.event(.viewport(ts: CaptureClock.now(), w: 390, h: 844)))
    }

    private func chunkHeader(_ body: Data) -> [String: Any] {
        let length = Int(body[4]) << 24 | Int(body[5]) << 16 | Int(body[6]) << 8 | Int(body[7])
        return (try? JSONSerialization.jsonObject(with: body.subdata(in: 8 ..< 8 + length)) as? [String: Any]) ?? [:]
    }

    // MARK: - Replay

    func testAPageViewRuleRecordsAClipFromTheBufferToTheEndOfItsWindow() throws {
        route([
            ("/behavior/clips/", { request in
                request.path.hasSuffix("/finish") ? .json(202, [:]) : .raw(204, Data())
            }),
            ("/behavior/clips", { _ in .json(200, self.grant(after: 1)) }),
        ])
        _ = makeCapture()
        startRunning(section(rules: [rule("rule-1", screen: "Checkout")]))
        feedScreen("Home")
        feedFrames(3)
        feedScreen("Checkout")
        feedFrames(1)
        waitUntil(6) { !StubURLProtocol.requests("/finish").isEmpty }

        let start = try XCTUnwrap(StubURLProtocol.requests("/behavior/clips").first)
        XCTAssertEqual(start.method, "POST")
        XCTAssertEqual(start.headers["Authorization"], "Bearer tok")
        XCTAssertEqual(start.json["ticket"] as? String, "reos_bt_eu_ticket")
        XCTAssertEqual(start.json["ruleId"] as? String, "rule-1")
        XCTAssertEqual(start.json["pageKey"] as? String, "app/Checkout")
        XCTAssertEqual((start.json["trigger"] as? [String: Any])?["type"] as? String, "page_view")

        let chunks = StubURLProtocol.requests.filter { $0.path.contains("/chunks/") }
        XCTAssertFalse(chunks.isEmpty)
        let first = try XCTUnwrap(chunks.first)
        XCTAssertEqual(first.method, "PUT")
        XCTAssertTrue(first.path.hasSuffix("/chunks/0"))
        XCTAssertEqual(first.headers["Authorization"], "Bearer reos_bu_eu_up")
        XCTAssertEqual(first.headers["Content-Type"], "application/vnd.reos.frames")
        XCTAssertEqual(first.headers["X-Reos-Encoding"], "frames")
        XCTAssertEqual(Array(first.body.prefix(4)), [0x52, 0x42, 0x46, 0x31])
        let header = chunkHeader(first.body)
        XCTAssertEqual(header["seq"] as? Int, 0)
        let events = header["events"] as? [[String: Any]] ?? []
        XCTAssertEqual(events.first?["type"] as? String, "viewport")
        XCTAssertEqual(events.dropFirst().first?["type"] as? String, "screen")
        XCTAssertTrue(events.contains { $0["type"] as? String == "trigger" && $0["ruleId"] as? String == "rule-1" })
        // The buffered frames before the trigger are in the clip.
        let frames = chunks.flatMap { (chunkHeader($0.body)["frames"] as? [[String: Any]]) ?? [] }
        XCTAssertGreaterThanOrEqual(frames.count, 4)

        let finish = try XCTUnwrap(StubURLProtocol.requests("/finish").first)
        XCTAssertEqual(finish.headers["Authorization"], "Bearer reos_bu_eu_up")
        XCTAssertEqual(finish.json["endedBy"] as? String, "window")
        XCTAssertEqual(finish.json["chunks"] as? Int, chunks.count)
        // A rule fires once per app session.
        feedScreen("Home")
        feedScreen("Checkout")
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/behavior/clips").filter { $0.path.hasSuffix("/clips") }.count, 1)
    }

    func testWaitForConsentHoldsCaptureUntilTheAppGivesIt() {
        _ = makeCapture()
        capture.apply(section(rules: [rule("r", screen: "Checkout")], wait: true))
        settle(0.1)
        XCTAssertFalse(capture.debugState.running)
        capture.setConsent(true)
        waitUntil { self.capture.debugState.running }
        capture.setConsent(false)
        waitUntil { !self.capture.debugState.running }

        // The app's own option holds it too, whatever the channel says.
        _ = makeCapture(optionWait: true)
        capture.apply(section(rules: [rule("r", screen: "Checkout")], wait: false))
        settle(0.1)
        XCTAssertFalse(capture.debugState.running)
        capture.setConsent(true)
        waitUntil { self.capture.debugState.running }
    }

    /// A wrapper names B while consent starts the engine: the start read A
    /// from the queue, so B must reach the engine after it, never before.
    func testAScreenNamedWhileCaptureStartsIsTheOneTheEngineKeeps() {
        let queue = DispatchQueue(label: "ai.reos.sdk.behavior.tests.engine")
        _ = makeCapture(optionWait: true, queue: queue, startsEngine: true)
        capture.apply(section(rules: [rule("r", screen: "Checkout")]))
        capture.screenNamed(ScreenClaim(name: "Home", untilReplaced: true))
        settle(0.1)
        XCTAssertNil(capture.engineForTests)

        // Hold the queue so the start's block and the new name queue up behind it.
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        capture.setConsent(true)
        capture.screenNamed(ScreenClaim(name: "Checkout", untilReplaced: true))
        gate.signal()
        waitUntil { self.capture.engineForTests?.running == true }
        settle(0.1)
        XCTAssertEqual(capture.engineForTests?.appScreenNameForTests, "Checkout")

        capture.setConsent(false)
        waitUntil { self.capture.engineForTests?.running == false }
    }

    func testWithdrawnConsentDiscardsTheClipInFlight() throws {
        route([
            ("/behavior/clips/", { request in
                request.path.hasSuffix("/finish") ? .json(202, [:]) : .raw(204, Data())
            }),
            ("/behavior/clips", { _ in .json(200, self.grant(after: 60)) }),
        ])
        _ = makeCapture()
        startRunning(section(rules: [rule("r", screen: "Checkout")]))
        feedScreen("Checkout")
        feedFrames(2)
        waitUntil(4) { !StubURLProtocol.requests.filter { $0.path.contains("/chunks/") }.isEmpty }
        capture.setConsent(false)
        waitUntil { !StubURLProtocol.requests("/finish").isEmpty }
        let finish = try XCTUnwrap(StubURLProtocol.requests("/finish").first)
        XCTAssertEqual(finish.json["endedBy"] as? String, "consent")
        XCTAssertFalse(capture.debugState.running)
    }

    func testAGrantLandingAfterConsentWentIsDiscarded() throws {
        StubURLProtocol.setHandler { request in
            if request.path.hasSuffix("/behavior/clips") { return (.json(200, self.grant(after: 60)), 0.3) }
            return (.json(202, [:]), 0)
        }
        _ = makeCapture()
        startRunning(section(rules: [rule("r", screen: "Checkout")]))
        feedScreen("Checkout")
        settle(0.05)
        capture.setConsent(false)
        waitUntil { !StubURLProtocol.requests("/finish").isEmpty }
        XCTAssertEqual(StubURLProtocol.requests("/finish").first?.json["endedBy"] as? String, "consent")
        XCTAssertTrue(StubURLProtocol.requests.filter { $0.path.contains("/chunks/") }.isEmpty)
    }

    func testRefusalsStopFurtherClipsForTheSession() {
        route([("/behavior/clips", { _ in .json(200, ["refused": "device_limit"]) })])
        _ = makeCapture()
        startRunning(section(rules: [rule("a", screen: "Checkout"), rule("b", screen: "Cart")]))
        feedScreen("Checkout")
        waitUntil { StubURLProtocol.requests("/behavior/clips").count == 1 }
        feedScreen("Cart")
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/behavior/clips").count, 1)
    }

    func testAnUnansweredStartLeavesTheRuleFree() {
        StubURLProtocol.setHandler { _ in (.failure(.notConnectedToInternet), 0) }
        _ = makeCapture()
        startRunning(section(rules: [rule("a", screen: "Checkout")]))
        feedScreen("Checkout")
        waitUntil { StubURLProtocol.requests("/behavior/clips").count == 1 }
        settle(0.1)
        feedScreen("Home")
        feedScreen("Checkout")
        waitUntil { StubURLProtocol.requests("/behavior/clips").count == 2 }
    }

    func testARejectedChunkEndsTheClipWithError() throws {
        route([
            ("/finish", { _ in .json(202, [:]) }),
            ("/chunks/", { _ in .json(422, ["error": ["code": "validation_failed", "message": "x"]]) }),
            ("/behavior/clips", { _ in .json(200, self.grant(after: 60)) }),
        ])
        _ = makeCapture()
        startRunning(section(rules: [rule("a", screen: "Checkout")]))
        feedScreen("Checkout")
        feedFrames(2)
        waitUntil(4) { !StubURLProtocol.requests("/finish").isEmpty }
        let finish = try XCTUnwrap(StubURLProtocol.requests("/finish").first)
        XCTAssertEqual(finish.json["endedBy"] as? String, "error")
        XCTAssertEqual(finish.json["chunks"] as? Int, 0)
    }

    func testDisabledStopsCaptureWithoutAFinish() {
        route([("/behavior/clips", { _ in .json(200, ["disabled": true]) })])
        _ = makeCapture()
        startRunning(section(rules: [rule("a", screen: "Checkout")]))
        feedScreen("Checkout")
        waitUntil { !self.capture.debugState.running }
        settle(0.2)
        XCTAssertTrue(StubURLProtocol.requests("/finish").isEmpty)
    }

    func testBackgroundEndsTheClipWithPagehide() throws {
        route([
            ("/behavior/clips/", { request in
                request.path.hasSuffix("/finish") ? .json(202, [:]) : .raw(204, Data())
            }),
            ("/behavior/clips", { _ in .json(200, self.grant(after: 120)) }),
        ])
        _ = makeCapture()
        startRunning(section(rules: [rule("a", screen: "Checkout")]))
        feedScreen("Checkout")
        feedFrames(2)
        waitUntil { self.capture.debugState.replay == "recording" }
        capture.receive(.event(.appState(ts: CaptureClock.now(), background: true)))
        waitUntil(3) { !StubURLProtocol.requests("/finish").isEmpty }
        XCTAssertEqual(StubURLProtocol.requests("/finish").first?.json["endedBy"] as? String, "pagehide")
        let chunks = StubURLProtocol.requests.filter { $0.path.contains("/chunks/") }
        XCTAssertEqual(StubURLProtocol.requests("/finish").first?.json["chunks"] as? Int, chunks.count)
        let lastEvents = chunks.flatMap { (chunkHeader($0.body)["events"] as? [[String: Any]]) ?? [] }
        XCTAssertTrue(lastEvents.contains { $0["type"] as? String == "app_state" && $0["state"] as? String == "background" })
    }

    func testAnEventRuleStartsOnTrack() {
        route([("/behavior/clips", { _ in .json(200, ["refused": "rule_full"]) })])
        _ = makeCapture()
        let eventRule = ReplayRule(id: "e", kind: .record, trigger: .event("checkout_failed"), beforeSeconds: 0, afterSeconds: 15)
        startRunning(section(rules: [eventRule]))
        feedScreen("Checkout")
        capture.tracked("something_else")
        settle(0.1)
        XCTAssertTrue(StubURLProtocol.requests("/behavior/clips").isEmpty)
        capture.tracked("checkout_failed")
        waitUntil { StubURLProtocol.requests("/behavior/clips").count == 1 }
        XCTAssertEqual((StubURLProtocol.requests("/behavior/clips").first?.json["trigger"] as? [String: Any])?["type"] as? String, "event")
    }

    func testARageSignalStartsASignalRule() {
        route([("/behavior/clips", { _ in .json(200, ["refused": "rule_full"]) })])
        _ = makeCapture()
        let signalRule = ReplayRule(id: "s", kind: .record, trigger: .signal(.rageClick, nil), beforeSeconds: 15, afterSeconds: 15)
        startRunning(section(rules: [signalRule]))
        feedScreen("Checkout")
        let t = CaptureClock.now()
        for i in 0 ..< 3 {
            capture.receive(.tap(.tap(ts: t + Int64(i) * 200, x: 100, y: 100, target: nil, long: false), viewport: CGSize(width: 390, height: 844)))
        }
        waitUntil { StubURLProtocol.requests("/behavior/clips").count == 1 }
        let trigger = StubURLProtocol.requests("/behavior/clips").first?.json["trigger"] as? [String: Any]
        XCTAssertEqual(trigger?["type"] as? String, "signal")
        XCTAssertEqual(trigger?["signal"] as? String, "rage_click")
    }

    // MARK: - Heatmaps

    func testHeatmapViewsGoOutOnTheNextScreen() throws {
        var answer: [String: Any] = [:]
        StubURLProtocol.setHandler { _ in (.json(202, answer), 0) }
        _ = makeCapture()
        let heatmap = HeatmapConfig(
            heatmaps: [.init(id: "aaaaaaaa-1111-4222-8333-444444444444", url: UrlRule(match: .contains, value: "home"), sample: 1)],
            segmentTraits: ["plan"],
            newVisitor: true,
            snapshot: nil
        )
        startRunning(section(heatmap: heatmap))
        capture.setTraits(["plan": "pro", "email": "a@b.co"])
        feedScreen("Home")
        var target = NativeTarget(type: .button)
        target.path = "Home>buy"
        target.interactive = true
        target.frame = .init(x: 100, y: 200, w: 100, h: 40)
        capture.receive(.tap(.tap(ts: CaptureClock.now(), x: 150, y: 210, target: target, long: false), viewport: CGSize(width: 390, height: 844)))
        capture.receive(.tap(.tap(ts: CaptureClock.now(), x: 5, y: 5, target: nil, long: false), viewport: CGSize(width: 390, height: 844)))
        feedScreen("Settings")
        waitUntil { !StubURLProtocol.requests("/behavior/heatmap").isEmpty }
        let request = try XCTUnwrap(StubURLProtocol.requests("/behavior/heatmap").first)
        XCTAssertEqual(request.headers["Authorization"], "Bearer tok")
        XCTAssertNotNil(UUID(uuidString: request.json["batchId"] as? String ?? ""))
        let view = try XCTUnwrap((request.json["views"] as? [[String: Any]])?.first)
        XCTAssertEqual(view["pageKey"] as? String, "app/Home")
        XCTAssertEqual(view["device"] as? String, "mobile")
        XCTAssertEqual(view["viewport"] as? [String: Int], ["w": 390, "h": 844])
        XCTAssertEqual(view["maxScrollPct"] as? Int, 100)
        XCTAssertEqual(view["newVisitor"] as? Bool, true)
        XCTAssertEqual(view["segment"] as? [String: String], ["plan": "pro"])
        let clicks = try XCTUnwrap(view["clicks"] as? [[String: Any]])
        XCTAssertEqual(clicks.count, 2)
        XCTAssertEqual(clicks[0]["sel"] as? String, "Home>buy")
        XCTAssertEqual(clicks[0]["ox"] as? Double, 0.5)
        XCTAssertEqual(clicks[0]["oy"] as? Double, 0.25)
        XCTAssertEqual(clicks[1]["sel"] as? String, "*")

        // `capped`: nothing more until the next init.
        answer = ["capped": true]
        feedScreen("Home")
        feedScreen("Settings")
        waitUntil { StubURLProtocol.requests("/behavior/heatmap").count == 2 }
        feedScreen("Home")
        feedScreen("Settings")
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/behavior/heatmap").count, 2)
    }

    func testAFailedHeatmapSetIsSentAgainWithItsBatchId() throws {
        var fail = true
        StubURLProtocol.setHandler { _ in fail ? (.failure(.timedOut), 0) : (.json(202, [:]), 0) }
        _ = makeCapture()
        let heatmap = HeatmapConfig(heatmaps: [.init(id: "aaaaaaaa-1111-4222-8333-444444444444", url: UrlRule(match: .contains, value: ""), sample: 1)], segmentTraits: [], newVisitor: false, snapshot: nil)
        startRunning(section(heatmap: heatmap))
        feedScreen("Home")
        feedScreen("Settings")
        waitUntil { StubURLProtocol.requests("/behavior/heatmap").count == 1 }
        settle(0.1)
        fail = false
        feedScreen("Home")
        waitUntil { StubURLProtocol.requests("/behavior/heatmap").count >= 3 }
        let ids = StubURLProtocol.requests("/behavior/heatmap").map { $0.json["batchId"] as? String }
        guard ids.count >= 3 else { return }
        XCTAssertEqual(ids[0], ids[1], "the failed set goes again unchanged")
        XCTAssertNotEqual(ids[1], ids[2])
    }
}

extension BehaviorCaptureTests {
    // MARK: - Lifetimes (review round 1)

    private var startRequests: [StubURLProtocol.Recorded] {
        StubURLProtocol.requests.filter { $0.path.hasSuffix("/behavior/clips") }
    }

    func testAHeatmapRefreshThatLandsAfterConsentWentSendsNothing() {
        StubURLProtocol.setHandler { _ in (.json(401, ["error": ["code": "token_expired", "message": "x"]]), 0) }
        var pending: ((String?) -> Void)?
        _ = makeCapture(refresh: { completion in pending = completion })
        let heatmap = HeatmapConfig(heatmaps: [.init(id: "aaaaaaaa-1111-4222-8333-444444444444", url: UrlRule(match: .contains, value: ""), sample: 1)], segmentTraits: [], newVisitor: false, snapshot: nil)
        startRunning(section(heatmap: heatmap))
        feedScreen("Home")
        feedScreen("Settings")
        waitUntil { pending != nil }
        capture.setConsent(false)
        waitUntil { !self.capture.debugState.running }
        StubURLProtocol.setHandler { _ in (.json(202, [:]), 0) }
        capture.queue.sync { pending?("tok2") }
        settle(0.3)
        XCTAssertEqual(StubURLProtocol.requests("/behavior/heatmap").count, 1)
    }

    func testARefusedStartIsNotRetriedOnceConsentWent() {
        var pending: ((String?) -> Void)?
        StubURLProtocol.setHandler { _ in (.json(401, ["error": ["code": "invalid_token", "message": "x"]]), 0) }
        _ = makeCapture(refresh: { completion in pending = completion })
        startRunning(section(rules: [rule("a", screen: "Checkout")]))
        feedScreen("Checkout")
        waitUntil { pending != nil }
        capture.setConsent(false)
        StubURLProtocol.setHandler { _ in (.json(200, self.grant(after: 60)), 0) }
        capture.queue.sync { pending?("tok2") }
        settle(0.3)
        XCTAssertEqual(startRequests.count, 1)
        XCTAssertTrue(StubURLProtocol.requests("/finish").isEmpty, "no clip was ever granted")
    }

    func testANewConfigWhileConsentIsWithdrawnStartsNothing() {
        route([("/behavior/clips", { _ in .json(200, ["refused": "rule_full"]) })])
        _ = makeCapture()
        startRunning(section(rules: [rule("a", screen: "Home")]))
        feedScreen("Checkout")
        capture.setConsent(false)
        waitUntil { !self.capture.debugState.running }
        // Different masking: a new recorder, seeded with the last screen.
        capture.apply(section(rules: [rule("b", screen: "Checkout")], masking: MaskingConfig(preset: .basic, maskIdentifiers: [], blockIdentifiers: [])))
        settle(0.3)
        XCTAssertTrue(startRequests.isEmpty)
    }

    func testADeadTapWindowOpenAtWithdrawalStartsNothing() {
        route([("/behavior/clips", { _ in .json(200, ["refused": "rule_full"]) })])
        _ = makeCapture()
        let deadRule = ReplayRule(id: "d", kind: .record, trigger: .signal(.deadClick, nil), beforeSeconds: 15, afterSeconds: 15)
        startRunning(section(rules: [deadRule]))
        feedScreen("Checkout")
        var target = NativeTarget(type: .button)
        target.interactive = true
        capture.receive(.tap(.tap(ts: CaptureClock.now(), x: 10, y: 10, target: target, long: false), viewport: CGSize(width: 390, height: 844)))
        capture.setConsent(false)
        settle(1.4)
        XCTAssertTrue(startRequests.isEmpty)
    }

    func testFramesFromBeforeAMaskingChangeAreDropped() {
        _ = makeCapture()
        startRunning(section(rules: [rule("a", screen: "Nowhere")], masking: MaskingConfig(preset: .basic, maskIdentifiers: [], blockIdentifiers: [])))
        let before = capture.generationForTests
        // The same policy again keeps the generation.
        capture.apply(section(rules: [rule("a", screen: "Nowhere")], masking: MaskingConfig(preset: .basic, maskIdentifiers: [], blockIdentifiers: [])))
        XCTAssertEqual(capture.generationForTests, before)
        capture.apply(section(rules: [rule("a", screen: "Nowhere")], masking: MaskingConfig(preset: .strict, maskIdentifiers: [], blockIdentifiers: [])))
        XCTAssertNotEqual(capture.generationForTests, before)
        let base = capture.debugState.buffered
        let jpeg = BehaviorWireTests.fakeJpeg()
        capture.receive(.frame(EncodedFrame(ts: CaptureClock.now(), width: 360, height: 780, jpeg: jpeg, wireframe: false)), generation: before)
        XCTAssertEqual(capture.debugState.buffered, base, "a basic frame never lands in a strict buffer")
        capture.receive(.frame(EncodedFrame(ts: CaptureClock.now(), width: 360, height: 780, jpeg: jpeg, wireframe: true)), generation: capture.generationForTests)
        XCTAssertEqual(capture.debugState.buffered, base + 1)
    }

    func testAStaleTapKeepsItsMomentButNotItsLabel() {
        var target = NativeTarget(type: .button)
        target.label = "Pay 4242"
        target.path = "Checkout>pay"
        let stale = CaptureInput.tap(.tap(ts: 1, x: 1, y: 1, target: target, long: false), viewport: .zero).stale
        guard case let .tap(event, _)? = stale, case let .tap(_, _, _, kept, _) = event else { return XCTFail() }
        XCTAssertNil(kept?.label)
        XCTAssertEqual(kept?.path, "Checkout>pay")
        XCTAssertNil(CaptureInput.frame(EncodedFrame(ts: 1, width: 1, height: 1, jpeg: Data(), wireframe: false)).stale)
    }

    func testResetForgetsTheOldDevicesRefusal() {
        route([("/behavior/clips", { _ in .json(200, ["refused": "device_limit"]) })])
        _ = makeCapture()
        let replay = section(rules: [rule("a", screen: "Checkout"), rule("b", screen: "Cart")])
        startRunning(replay)
        feedScreen("Checkout")
        waitUntil { self.startRequests.count == 1 }
        capture.reset()
        startRunning(replay)
        feedScreen("Cart")
        waitUntil { self.startRequests.count == 2 }
    }

    func testARebuiltRecorderKeepsTheSessionsFiredRules() {
        route([("/behavior/clips", { _ in .json(200, ["refused": "rule_full"]) })])
        _ = makeCapture()
        startRunning(section(rules: [rule("a", screen: "Checkout")]))
        feedScreen("Checkout")
        waitUntil { self.startRequests.count == 1 }
        capture.apply(section(rules: [rule("a", screen: "Checkout")], masking: MaskingConfig(preset: .basic, maskIdentifiers: [], blockIdentifiers: [])))
        feedScreen("Home")
        feedScreen("Checkout")
        settle(0.3)
        XCTAssertEqual(startRequests.count, 1)
    }

    func testATokenRefusalRefreshesOnceThenRetriesWithTheNewToken() throws {
        var refreshes = 0
        StubURLProtocol.setHandler { _ in (.json(401, ["error": ["code": "token_expired", "message": "x"]]), 0) }
        _ = makeCapture(refresh: { completion in refreshes += 1; completion("tok2") })
        startRunning(section(rules: [rule("a", screen: "Checkout")]))
        feedScreen("Checkout")
        waitUntil { self.startRequests.count == 2 }
        settle(0.3)
        XCTAssertEqual(startRequests.count, 2)
        XCTAssertEqual(startRequests.map { $0.headers["Authorization"] }, ["Bearer tok", "Bearer tok2"])
        XCTAssertEqual(capture.queue.sync { refreshes }, 1)
    }

    // MARK: - Round 2

    func testAGrantLandingAfterResetIsDiscardedNotRecorded() {
        StubURLProtocol.setHandler { request in
            if request.path.hasSuffix("/behavior/clips") { return (.json(200, self.grant(after: 60)), 0.3) }
            return (.json(202, [:]), 0)
        }
        _ = makeCapture()
        startRunning(section(rules: [rule("r", screen: "Checkout")]))
        feedScreen("Checkout")
        feedFrames(2)
        waitUntil { self.startRequests.count == 1 }
        capture.reset()
        waitUntil { !StubURLProtocol.requests("/finish").isEmpty }
        settle(0.2)
        XCTAssertEqual(StubURLProtocol.requests("/finish").first?.json["endedBy"] as? String, "consent")
        XCTAssertTrue(StubURLProtocol.requests.filter { $0.path.contains("/chunks/") }.isEmpty)
    }

    func testAGrantLandingAfterWithdrawalAndANewConfigIsDiscarded() {
        StubURLProtocol.setHandler { request in
            if request.path.hasSuffix("/behavior/clips") { return (.json(200, self.grant(after: 60)), 0.3) }
            return (.json(202, [:]), 0)
        }
        _ = makeCapture()
        startRunning(section(rules: [rule("r", screen: "Checkout")]))
        feedScreen("Checkout")
        waitUntil { self.startRequests.count == 1 }
        capture.setConsent(false)
        capture.apply(section(rules: [rule("r", screen: "Checkout")], masking: MaskingConfig(preset: .strict, maskIdentifiers: [], blockIdentifiers: [])))
        waitUntil { !StubURLProtocol.requests("/finish").isEmpty }
        settle(0.2)
        XCTAssertEqual(StubURLProtocol.requests("/finish").first?.json["endedBy"] as? String, "consent")
        XCTAssertTrue(StubURLProtocol.requests.filter { $0.path.contains("/chunks/") }.isEmpty)
    }

    func testAfterResetTheOldScreenStartsNothing() {
        route([("/behavior/clips", { _ in .json(200, ["refused": "device_limit"]) })])
        _ = makeCapture()
        let replay = section(rules: [rule("a", screen: "Checkout")])
        startRunning(replay)
        feedScreen("Checkout")
        waitUntil { self.startRequests.count == 1 }
        capture.reset()
        // The new device's init: the engine has not reported a screen yet.
        startRunning(replay)
        settle(0.3)
        XCTAssertEqual(startRequests.count, 1)
        feedScreen("Login")
        settle(0.2)
        XCTAssertEqual(startRequests.count, 1)
    }

    func testATapFromBeforeAStopIsNeverJudgedDead() {
        route([("/behavior/clips", { _ in .json(200, ["refused": "rule_full"]) })])
        _ = makeCapture()
        let deadRule = ReplayRule(id: "d", kind: .record, trigger: .signal(.deadClick, nil), beforeSeconds: 15, afterSeconds: 15)
        startRunning(section(rules: [deadRule]))
        feedScreen("Checkout")
        var target = NativeTarget(type: .button)
        target.interactive = true
        capture.receive(.tap(.tap(ts: CaptureClock.now(), x: 10, y: 10, target: target, long: false), viewport: CGSize(width: 390, height: 844)))
        capture.apply(nil)
        settle(1.3)
        startRunning(section(rules: [deadRule]))
        feedScreen("Checkout")
        settle(0.3)
        XCTAssertTrue(startRequests.isEmpty)
    }

    func testAnEventRightAfterARegrantWaitsForTheCurrentScreen() throws {
        route([("/behavior/clips", { _ in .json(200, ["refused": "rule_full"]) })])
        _ = makeCapture()
        let eventRule = ReplayRule(id: "e", kind: .record, trigger: .event("purchase"), beforeSeconds: 0, afterSeconds: 15)
        startRunning(section(rules: [eventRule]))
        feedScreen("Checkout")
        capture.setConsent(false)
        capture.setConsent(true)
        capture.tracked("purchase")
        settle(0.2)
        XCTAssertTrue(startRequests.isEmpty, "no start labelled with the screen from before the stop")
        feedScreen("Settings")
        capture.tracked("purchase")
        waitUntil { self.startRequests.count == 1 }
        XCTAssertEqual(try XCTUnwrap(startRequests.first).json["pageKey"] as? String, "app/Settings")
    }
}

/// `classify`.
final class BehaviorAPITests: XCTestCase {
    private func answer(_ status: Int, _ body: String?, headers: [String: String] = [:], error: Error? = nil) -> BehaviorAnswer {
        let response = HTTPURLResponse(url: URL(string: "https://www.reos.ai/x")!, statusCode: status, httpVersion: nil, headerFields: headers)
        return BehaviorAPI.classify(data: body.map { Data($0.utf8) }, response: response, error: error)
    }

    func testClassification() {
        XCTAssertEqual(answer(204, nil), .ok([:]))
        XCTAssertEqual(answer(202, "{}"), .ok([:]))
        XCTAssertEqual(answer(200, #"{"capped":true}"#), .ok(["capped": .bool(true)]))
        XCTAssertEqual(answer(200, #"{"disabled":true}"#), .disabled)
        XCTAssertEqual(answer(200, "<html>"), .failed, "a 200 that is not JSON is not an answer")
        XCTAssertEqual(answer(401, #"{"error":{"code":"invalid_token","message":"x"}}"#), .tokenRefused)
        XCTAssertEqual(answer(401, #"{"error":{"code":"token_expired","message":"x"}}"#), .tokenRefused)
        XCTAssertEqual(answer(401, #"{"error":{"code":"invalid_key","message":"x"}}"#), .refused(status: 401, code: "invalid_key"))
        XCTAssertEqual(answer(401, "nope"), .refused(status: 401, code: nil))
        XCTAssertEqual(answer(422, #"{"error":{"code":"validation_failed","message":"x"}}"#), .refused(status: 422, code: "validation_failed"))
        XCTAssertEqual(answer(413, nil), .refused(status: 413, code: nil))
        XCTAssertEqual(answer(500, nil), .failed)
        XCTAssertEqual(answer(200, nil, error: URLError(.timedOut)), .failed)
    }

    func testRetryAfterIsBounded() {
        XCTAssertEqual(answer(429, nil, headers: ["Retry-After": "30"]), .rateLimited(30))
        XCTAssertEqual(answer(429, nil, headers: ["Retry-After": " 5 "]), .rateLimited(5))
        XCTAssertEqual(answer(429, nil), .rateLimited(60))
        XCTAssertEqual(answer(429, nil, headers: ["Retry-After": "0"]), .rateLimited(1))
        XCTAssertEqual(answer(429, nil, headers: ["Retry-After": "999999"]), .rateLimited(3600))
        XCTAssertEqual(answer(429, nil, headers: ["Retry-After": "Wed, 21 Oct 2026 07:28:00 GMT"]), .rateLimited(60))
    }
}

/// The core creates capture only for an `init` that asks for it.
final class BehaviorCoreTests: XCTestCase {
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

    private static let captureSection: [String: Any] = [
        "v": 1, "enabled": true, "waitForConsent": false,
        "config": ["v": 1, "heatmap": ["heatmaps": [["id": "h", "url": ["match": "contains", "value": ""], "sample": 1]], "segmentTraits": []]],
    ]

    func testNoCaptureSectionCreatesNothing() {
        StubURLProtocol.setHandler { _ in (.json(200, Fixtures.initBody()), 0) }
        harness.configure()
        waitUntil { self.harness.core.debugState.token != nil }
        settle(0.1)
        XCTAssertNil(harness.core.behaviorForTests)
        XCTAssertTrue(StubURLProtocol.requests.allSatisfy { !$0.path.contains("/behavior/") })
    }

    func testACaptureSectionStartsCaptureAndConsentHoldsIt() {
        var body = Fixtures.initBody()
        body["capture"] = Self.captureSection
        StubURLProtocol.setHandler { _ in (.json(200, body), 0) }
        harness.configure(captureConsent: .wait)
        waitUntil { self.harness.core.behaviorForTests != nil }
        let capture = harness.core.behaviorForTests!
        settle(0.1)
        XCTAssertFalse(capture.debugState.running)
        harness.core.setCaptureConsent(true)
        waitUntil { capture.debugState.running }
        harness.core.reset()
        waitUntil { !capture.debugState.running || StubURLProtocol.requests("/init").count >= 2 }
    }
}
