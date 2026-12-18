import XCTest
@testable import ReosSDK

/// Screen keys, URL rules, the frames container and its golden bytes, the
/// capture config, text masking, the ring buffer and the signal detector.
final class BehaviorWireTests: XCTestCase {
    // MARK: - Screen keys (the server's vectors)

    func testScreenKeyVectors() {
        let vectors: [(String, String)] = [
            ("Checkout", "app/Checkout"),
            ("  Product detail  ", "app/Product_detail"),
            ("CheckoutActivity/PaymentFragment", "app/CheckoutActivity/PaymentFragment"),
            ("orders/8812/items", "app/orders/*/items"),
            ("order/3f2a1b9c-1111-4222-8333-444455556666", "app/order/*"),
            ("user/0123456789abcdef", "app/user/*"),
            ("a/averyveryveryverylongsegmentname", "app/a/*"),
            ("Search?q=shoes#top", "app/Searchq=shoestop"),
            ("/Settings/", "app/Settings"),
            ("Tab\tBar\u{0007}", "app/Tab_Bar"),
        ]
        for (raw, key) in vectors {
            XCTAssertEqual(ScreenKey.key(raw), key, raw)
            XCTAssertTrue(ScreenKey.isKey(key), key)
        }
    }

    // MARK: - Backdrop screen header

    func testAnAsciiScreenKeyGoesAsItIs() {
        XCTAssertEqual(BehaviorAPI.screenHeaders("app/Checkout"), ["X-Reos-Screen": "app/Checkout"])
        XCTAssertEqual(BehaviorAPI.screenHeaders("app/orders/*_(new)"), ["X-Reos-Screen": "app/orders/*_(new)"])
    }

    /// The vector of the Android SDK's `aScreenKeyBeyondAsciiGoesPercentEncoded`.
    func testAScreenKeyBeyondAsciiGoesPercentEncoded() {
        XCTAssertEqual(
            BehaviorAPI.screenHeaders("app/設定 x%"),
            ["X-Reos-Screen": "app%2F%E8%A8%AD%E5%AE%9A%20x%25", "X-Reos-Screen-Encoding": "uri"]
        )
        // A `%` alone is ASCII but would read as an escape on the server.
        XCTAssertEqual(BehaviorAPI.screenHeaders("app/100%")["X-Reos-Screen-Encoding"], "uri")
    }

    /// A non-ASCII screen name, keyed, sent through URLSession and read back
    /// the way the server reads it (`screenHeader`: `decodeURIComponent`).
    func testANonAsciiScreenNameRoundTrips() throws {
        let key = try XCTUnwrap(ScreenKey.key("Einstellungen/Übersicht 設定 ✓"))
        StubURLProtocol.reset { _ in (.json(202, [String: Any]()), 0) }
        let api = BehaviorAPI(
            baseURL: URL(string: "https://example.test/api/sdk/v1")!,
            session: BehaviorAPI.makeSession(protocolClasses: [StubURLProtocol.self]),
            sdkHeader: "ios/test",
            callbackQueue: DispatchQueue(label: "test")
        )
        let done = expectation(description: "answered")
        api.put("behavior/snapshots", bearer: "t", body: Data([0xFF, 0xD8]), headers: BehaviorAPI.screenHeaders(key)) { _ in
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        let sent = try XCTUnwrap(StubURLProtocol.requests("/behavior/snapshots").first)
        let value = try XCTUnwrap(sent.headers["X-Reos-Screen"])
        XCTAssertTrue(value.unicodeScalars.allSatisfy { $0.isASCII }, value)
        XCTAssertEqual(sent.headers["X-Reos-Screen-Encoding"], "uri")
        XCTAssertEqual(value.removingPercentEncoding, key)
    }

    func testScreenKeyEmptyAndCapped() {
        XCTAssertNil(ScreenKey.key("   "))
        XCTAssertNil(ScreenKey.key("///"))
        let long = ScreenKey.key(String(repeating: "ab/", count: 100))
        XCTAssertNotNil(long)
        XCTAssertLessThanOrEqual(long!.utf16.count, 204)
        XCTAssertFalse(long!.hasSuffix("/"))
        XCTAssertTrue(ScreenKey.isKey(long!))
    }

    func testScreenNameIsIdempotentAndRefusesForeignKeys() {
        for raw in ["x y/z", "orders/1/a b", "Ünïcødé Screen", "a\u{00A0}b\u{2028}c"] {
            let name = ScreenKey.name(raw)
            XCTAssertEqual(ScreenKey.name(name), name, raw)
        }
        XCTAssertFalse(ScreenKey.isKey("example.com/checkout"))
        XCTAssertFalse(ScreenKey.isKey("app/"))
        XCTAssertFalse(ScreenKey.isKey("app/has space"))
        XCTAssertFalse(ScreenKey.isKey("app/orders/8812"))
    }

    func testJavaScriptWhitespaceOnly() {
        // U+0085 is whitespace to Swift but not to JavaScript's \s.
        XCTAssertEqual(ScreenKey.key("a\u{0085}b"), "app/a\u{0085}b")
        XCTAssertEqual(ScreenKey.key("a\u{3000}b"), "app/a_b")
        XCTAssertEqual(ScreenKey.key("\u{FEFF}Home\u{FEFF}"), "app/Home")
    }

    func testRulesMatchTheScreenName() {
        let target = ScreenKey.target("app/Checkout")
        XCTAssertEqual(ScreenKey.nameOfKey("app/Checkout"), "Checkout")
        XCTAssertTrue(UrlRule(match: .exact, value: "checkout").matches(target))
        XCTAssertTrue(UrlRule(match: .startsWith, value: "/Check").matches(target))
        XCTAssertTrue(UrlRule(match: .startsWith, value: "Check").matches(target))
        XCTAssertFalse(UrlRule(match: .contains, value: "app/").matches(target))
        XCTAssertTrue(UrlRule(match: .contains, value: "").matches(target), "as indexOf")
        XCTAssertTrue(UrlRule(match: .regex, value: "^check").matches(target))
        XCTAssertFalse(UrlRule(match: .regex, value: "(").matches(target))
    }

    // MARK: - Container

    static let t0: Int64 = 1_796_983_200_000

    /// The server tests' `fakeJpeg(360, 780, 32)`.
    static func fakeJpeg(width: Int = 360, height: Int = 780, pad: Int = 32) -> Data {
        var bytes: [UInt8] = [0xFF, 0xD8]
        bytes += [0xFF, 0xC0, 0x00, 0x11, 0x08, UInt8(height >> 8 & 0xFF), UInt8(height & 0xFF), UInt8(width >> 8 & 0xFF), UInt8(width & 0xFF),
                  0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01]
        bytes += [0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00]
        bytes += [UInt8](repeating: 0x11, count: pad)
        bytes += [0xFF, 0xD9]
        return Data(bytes)
    }

    /// The shared logical chunk both SDKs encode (agreed with sdk/android).
    static func fixtureChunk() throws -> Data {
        let t0 = Self.t0
        let jpeg = fakeJpeg()
        let frames = [
            EncodedFrame(ts: t0, width: 360, height: 780, jpeg: jpeg, wireframe: false),
            EncodedFrame(ts: t0 + 500, width: 360, height: 780, jpeg: jpeg, wireframe: true),
        ]
        var pay = NativeTarget(type: .button)
        pay.id = "pay"
        pay.label = "Pay"
        pay.path = "Checkout>pay"
        pay.interactive = true
        pay.frame = .init(x: 80, y: 180, w: 120, h: 44)
        var email = NativeTarget(type: .textField)
        email.label = "Email"
        let events: [NativeEvent] = [
            .viewport(ts: t0, w: 390, h: 844),
            .screen(ts: t0, name: "Checkout"),
            .tap(ts: t0 + 400, x: 100.5, y: 200, target: pay, long: false),
            .scroll(ts: t0 + 450, dy: 120, dx: -8, target: nil),
            .input(ts: t0 + 460, target: email),
            .keyboard(ts: t0 + 470, visible: true),
            .change(ts: t0 + 480),
            .appState(ts: t0 + 490, background: true),
            .error(ts: t0 + 495, message: "Card ••••", source: "Checkout"),
            .trigger(ts: t0 + 496, ruleId: "3f2a1b9c-1111-4222-8333-444455556666", trigger: "page_view"),
            .identify(ts: t0 + 497),
            .tap(ts: t0 + 498, x: 10, y: 20, target: nil, long: true),
        ]
        return try FramesContainer.encode(seq: 3, activity: true, frames: frames, events: events)
    }

    func testContainerMatchesTheGoldenBytes() throws {
        let encoded = try Self.fixtureChunk()
        guard let url = Bundle.module.url(forResource: "frames-chunk-v1", withExtension: "rbf1", subdirectory: "Fixtures"),
              let golden = try? Data(contentsOf: url)
        else {
            return XCTFail("missing Fixtures/frames-chunk-v1.rbf1; encoded: \(encoded.base64EncodedString())")
        }
        XCTAssertEqual(encoded, golden, "encoded: \(encoded.base64EncodedString())")
    }

    func testContainerLayout() throws {
        let data = try Self.fixtureChunk()
        XCTAssertEqual(Array(data.prefix(4)), [0x52, 0x42, 0x46, 0x31])
        let length = Int(data[4]) << 24 | Int(data[5]) << 16 | Int(data[6]) << 8 | Int(data[7])
        let header = try XCTUnwrap(JSONSerialization.jsonObject(with: data.subdata(in: 8 ..< 8 + length)) as? [String: Any])
        XCTAssertEqual(header["v"] as? Int, 1)
        XCTAssertEqual(header["seq"] as? Int, 3)
        XCTAssertEqual(header["activity"] as? Bool, true)
        let frames = try XCTUnwrap(header["frames"] as? [[String: Any]])
        XCTAssertEqual(frames.count, 2)
        XCTAssertNil(frames[0]["kind"])
        XCTAssertEqual(frames[1]["kind"] as? String, "wireframe")
        XCTAssertEqual(frames[0]["bytes"] as? Int, Self.fakeJpeg().count)
        let events = try XCTUnwrap(header["events"] as? [[String: Any]])
        XCTAssertEqual(events.count, 12)
        // Absent optionals are absent keys, never null.
        XCTAssertNil(events[3]["target"])
        XCTAssertNil(events[2]["long"])
        XCTAssertEqual(events[11]["long"] as? Bool, true)
        XCTAssertEqual(data.count, 8 + length + 2 * Self.fakeJpeg().count)
        XCTAssertEqual(data.suffix(2), Data([0xFF, 0xD9]))
    }

    func testPlannerKeepsEveryChunkWithinTheLimits() {
        let jpeg = Self.fakeJpeg(pad: 20000)
        let frames = (0 ..< 100).map { EncodedFrame(ts: Self.t0 + Int64($0) * 100, width: 360, height: 780, jpeg: jpeg, wireframe: false) }
        let events = (0 ..< 2500).map { NativeEvent.change(ts: Self.t0 + Int64($0) * 4) }
        let pieces = ChunkPlanner.split(frames: frames, events: events)
        XCTAssertEqual(pieces.flatMap(\.frames).count, 100)
        XCTAssertEqual(pieces.flatMap(\.events).count, 2500)
        for (seq, piece) in pieces.enumerated() {
            XCTAssertLessThanOrEqual(piece.frames.count, 40)
            XCTAssertLessThanOrEqual(piece.events.count, 1000)
            let body = try? FramesContainer.encode(seq: seq, activity: true, frames: piece.frames, events: piece.events)
            XCTAssertLessThanOrEqual(body?.count ?? .max, 524_288)
            XCTAssertEqual(piece.frames.map(\.ts), piece.frames.map(\.ts).sorted())
        }
        // Time order across chunks: nothing in a chunk is older than the last one's newest frame.
        for (a, b) in zip(pieces, pieces.dropFirst()) {
            let lastA = (a.frames.map(\.ts) + a.events.map(\.ts)).max() ?? 0
            let firstB = (b.frames.map(\.ts) + b.events.map(\.ts)).min() ?? .max
            XCTAssertLessThanOrEqual(lastA, firstB)
        }
    }

    // MARK: - Config

    func testParsesAnAppCaptureSection() throws {
        let raw: [String: Any] = [
            "v": 1, "enabled": true, "waitForConsent": true,
            "config": [
                "v": 1,
                "replay": [
                    "ticket": "reos_bt_eu_x.y",
                    "rules": [
                        ["id": "r1", "kind": "record", "trigger": ["type": "page_view", "url": ["match": "exact", "value": "Checkout"]], "beforeSeconds": 30, "afterSeconds": 60],
                        ["id": "r2", "kind": "record", "trigger": ["type": "teleport"], "beforeSeconds": 0, "afterSeconds": 15],
                        ["id": "r3", "kind": "record", "trigger": ["type": "signal", "signal": "rage_click"], "beforeSeconds": 15, "afterSeconds": 15],
                    ],
                    "masking": ["preset": "strict", "maskSelectors": ["card"], "blockSelectors": ["avatar"]],
                    "bufferSeconds": 30,
                    "frames": ["shortSide": 360, "quality": 0.6, "idleFps": 1, "activeFps": 2, "chunkSeconds": 5, "bufferBytes": 8_388_608],
                ],
                "heatmap": [
                    "heatmaps": [["id": "h1", "url": ["match": "contains", "value": "home"], "sample": 0.5]],
                    "segmentTraits": ["plan"],
                    "newVisitor": true,
                    "snapshot": ["heatmapId": "h1", "pageKey": "app", "device": "mobile", "ticket": "reos_bt_eu_s.t", "masking": ["preset": "moderate", "maskSelectors": [], "blockSelectors": []]],
                ],
            ],
        ]
        let section = try XCTUnwrap(CaptureSection.parse(raw))
        XCTAssertTrue(section.waitForConsent)
        let replay = try XCTUnwrap(section.config.replay)
        XCTAssertEqual(replay.rules.map(\.id), ["r1", "r3"])
        XCTAssertEqual(replay.masking.preset, .strict)
        XCTAssertEqual(replay.masking.hiddenIdentifiers, ["card", "avatar"])
        XCTAssertEqual(replay.bufferSeconds, 30)
        XCTAssertEqual(replay.frames.activeFps, 2)
        let heatmap = try XCTUnwrap(section.config.heatmap)
        XCTAssertEqual(heatmap.snapshot?.device, "mobile")
        XCTAssertTrue(heatmap.newVisitor)
    }

    func testRecordsNothingForAnUnknownVersionOrAReplayWithoutFrames() {
        let replay: [String: Any] = [
            "ticket": "t", "bufferSeconds": 0, "masking": ["preset": "basic"],
            "rules": [["id": "r1", "kind": "record", "trigger": ["type": "event", "name": "buy"], "beforeSeconds": 0, "afterSeconds": 15]],
        ]
        XCTAssertNil(CaptureSection.parse(["v": 1, "enabled": true, "config": ["v": 2, "replay": replay]]))
        XCTAssertNil(CaptureSection.parse(["v": 1, "enabled": true, "config": ["v": 1, "replay": replay]]))
        XCTAssertNil(CaptureSection.parse(nil))
        // A malformed masking reads as moderate, never as less.
        XCTAssertEqual(MaskingConfig.parse(["preset": "none"]).preset, .moderate)
    }

    func testInitResponseCarriesTheSection() throws {
        let body: [String: Any] = [
            "enabled": true, "token": "reos_st_eu_a.b", "tokenExpiresAt": "2026-12-11T11:00:00.000Z",
            "capture": ["v": 1, "enabled": true, "waitForConsent": false, "config": ["v": 1, "heatmap": ["heatmaps": [["id": "h", "url": ["match": "contains", "value": ""], "sample": 1]], "segmentTraits": []]]],
        ]
        let decoded = try JSONDecoder().decode(InitResponse.self, from: JSONSerialization.data(withJSONObject: body))
        guard case let .enabled(enabled) = decoded else { return XCTFail() }
        XCTAssertNotNil(enabled.capture?.config.heatmap)
        var without = body
        without["capture"] = nil
        let plain = try JSONDecoder().decode(InitResponse.self, from: JSONSerialization.data(withJSONObject: without))
        guard case let .enabled(plainInit) = plain else { return XCTFail() }
        XCTAssertNil(plainInit.capture)
    }

    // MARK: - Text, buffer, signals

    func testLabelsAreMaskedPerPreset() {
        XCTAssertEqual(TextMask.label("Card 4242", preset: .moderate, units: 60), "Card ••••")
        XCTAssertEqual(TextMask.label("Mail ann@example.com now", preset: .moderate, units: 60), "Mail •••@••• now")
        XCTAssertEqual(TextMask.label("Card 4242", preset: .basic, units: 60), "Card 4242")
        XCTAssertNil(TextMask.label("Pay", preset: .strict, units: 60))
        XCTAssertEqual(TextMask.label("a\n\tb\u{0007}", preset: .basic, units: 60), "a b")
        XCTAssertNil(TextMask.label("   ", preset: .basic, units: 60))
        XCTAssertEqual(TextMask.label(String(repeating: "x", count: 80), preset: .basic, units: 60)?.count, 60)
    }

    func testRingBufferKeepsTheWindowWithinItsBytes() {
        var buffer = CaptureRingBuffer(seconds: 10, maxBytes: 1000)
        let jpeg = Data(repeating: 1, count: 300)
        for i in 0 ..< 10 {
            buffer.add(EncodedFrame(ts: Int64(i) * 1000, width: 360, height: 780, jpeg: jpeg, wireframe: false), now: Int64(i) * 1000)
        }
        XCTAssertLessThanOrEqual(buffer.bytes, 1000)
        XCTAssertEqual(buffer.frames.map(\.ts), [7000, 8000, 9000])
        buffer.add(.change(ts: 20000), now: 20000)
        XCTAssertTrue(buffer.frames.isEmpty, "frames older than the window go")
        let taken = buffer.take(from: 15000)
        XCTAssertEqual(taken.events, [.change(ts: 20000)])
        XCTAssertEqual(buffer.bytes, 0)

        var none = CaptureRingBuffer(seconds: 0, maxBytes: 1000)
        none.add(.change(ts: 1), now: 1)
        XCTAssertTrue(none.events.isEmpty)
    }

    func testSignalDetector() {
        var hits: [(BehaviorSignal, Int)] = []
        let detector = SignalDetector<Int> { hits.append(($0.signal, $0.click)) }
        // Rage: 3 taps within 1 s and 40 pt.
        detector.click(t: 0, x: 10, y: 10, interactive: false, ref: 1)
        detector.click(t: 300, x: 20, y: 15, interactive: false, ref: 2)
        detector.click(t: 600, x: 15, y: 30, interactive: false, ref: 3)
        XCTAssertEqual(hits.map(\.0), [.rageClick])
        // Dead: an interactive tap with no activity for 1 s.
        hits.removeAll()
        detector.click(t: 5000, x: 200, y: 200, interactive: true, ref: 4)
        detector.tick(5999)
        XCTAssertTrue(hits.isEmpty)
        detector.tick(6000)
        XCTAssertEqual(hits.map(\.0), [.deadClick])
        // Activity in the window answers it.
        hits.removeAll()
        detector.click(t: 9000, x: 200, y: 200, interactive: true, ref: 5)
        detector.activity(9500)
        detector.tick(11000)
        XCTAssertTrue(hits.isEmpty)
        // Error after a tap.
        detector.click(t: 20000, x: 1, y: 1, interactive: false, ref: 6)
        detector.error(20500)
        XCTAssertEqual(hits.map(\.0), [.errorClick])
        // The stream ends before the window: not dead.
        hits.removeAll()
        detector.click(t: 30000, x: 1, y: 1, interactive: true, ref: 7)
        detector.end(30500)
        detector.tick(40000)
        XCTAssertTrue(hits.isEmpty)
    }

    func testPixelSizes() {
        XCTAssertTrue(FrameRenderer.pixelSize(points: CGSize(width: 390, height: 844), shortSide: 360)! == (360, 779))
        XCTAssertTrue(FrameRenderer.pixelSize(points: CGSize(width: 1024, height: 1366), shortSide: 360)! == (360, 480))
        // Too elongated to keep the short side and the long-side cap.
        XCTAssertNil(FrameRenderer.pixelSize(points: CGSize(width: 100, height: 2000), shortSide: 360))
        XCTAssertNil(FrameRenderer.pixelSize(points: .zero, shortSide: 360))
    }

    func testHeatmapSegmentsDropPersonalValues() {
        let traits: Props = ["plan": "pro", "email": "a@b.co", "phone": "+49 170 1234567", "seats": 4, "beta": true, "other": "x"]
        let segment = HeatmapCollector.segment(traits, allowed: ["plan", "email", "phone", "seats", "beta"])
        XCTAssertEqual(segment, ["plan": "pro", "seats": 4, "beta": true])
    }
}
