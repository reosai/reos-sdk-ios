import XCTest
@testable import ReosSDK

final class ValidationTests: XCTestCase {
    func testPublishableKey() {
        let hex = String(repeating: "0123456789abcdef", count: 4)
        XCTAssertTrue(Validation.isPublishableKey("reos_pk_eu_\(hex)"))
        XCTAssertTrue(Validation.isPublishableKey("reos_pk_us_\(hex)"))
        XCTAssertFalse(Validation.isPublishableKey("reos_pk_ap_\(hex)"))
        XCTAssertFalse(Validation.isPublishableKey("reos_pk_eu_\(hex.uppercased())"))
        XCTAssertFalse(Validation.isPublishableKey("reos_pk_eu_\(hex.dropLast())"))
        XCTAssertFalse(Validation.isPublishableKey("reos_is_\(hex)"))
        XCTAssertFalse(Validation.isPublishableKey(""))
    }

    func testEventNames() {
        XCTAssertTrue(Validation.isEventName("checkout_done"))
        XCTAssertTrue(Validation.isEventName("screen:Home.v2-a"))
        XCTAssertFalse(Validation.isEventName("$app_foreground"), "reserved for the SDK")
        XCTAssertTrue(Validation.isEventName("$app_foreground", allowReserved: true))
        XCTAssertFalse(Validation.isEventName(""))
        XCTAssertFalse(Validation.isEventName(String(repeating: "a", count: 65)))
        XCTAssertFalse(Validation.isEventName("has space"))
        XCTAssertFalse(Validation.isEventName("ümlaut"))
    }

    func testSanitizeDropsInvalidKeysAndValues() {
        let props: Props = [
            "ok": "fine",
            "bad key": "x",
            "long": .string(String(repeating: "x", count: 257)),
            "nan": .double(.nan),
            "n": 3,
        ]
        XCTAssertEqual(Validation.sanitize(props, limits: .eventProperties), ["ok": "fine", "n": 3])
        XCTAssertNil(Validation.sanitize(["bad key": 1], limits: .eventProperties))
    }

    func testSanitizeCapsKeyCountAndBytes() {
        var many: Props = [:]
        for i in 0 ..< 30 { many[String(format: "k%02d", i)] = .int(i) }
        let kept = Validation.sanitize(many, limits: .eventProperties)
        XCTAssertEqual(kept?.count, 20)
        XCTAssertEqual(kept?["k00"], 0)
        XCTAssertNil(kept?["k25"])

        var big: Props = [:]
        for i in 0 ..< 10 { big["k\(i)"] = .string(String(repeating: "x", count: 250)) }
        XCTAssertNil(Validation.sanitize(big, limits: .eventProperties), "over 2 KB serialised")
        XCTAssertEqual(Validation.sanitize(big, limits: .traits)?.count, 10)
    }

    func testDeviceIdShape() {
        XCTAssertTrue(Storage.isDeviceId(UUID().uuidString.lowercased()))
        XCTAssertFalse(Storage.isDeviceId(UUID().uuidString.uppercased()))
        XCTAssertFalse(Storage.isDeviceId("not-a-uuid"))
    }
}

final class EnvironmentOriginTests: XCTestCase {
    func testFixedEnvironments() {
        XCTAssertEqual(EnvironmentOrigin.resolve(.production)?.url.absoluteString, "https://www.reos.ai")
        XCTAssertEqual(EnvironmentOrigin.resolve(.staging)?.url.absoluteString, "https://staging.reoslab.com")
        XCTAssertEqual(EnvironmentOrigin.production.apiBase.absoluteString, "https://www.reos.ai/api/sdk/v1")
    }

    func testCustomOrigins() {
        func origin(_ s: String) -> EnvironmentOrigin? { EnvironmentOrigin.custom(URL(string: s)!) }
        XCTAssertEqual(origin("https://dev.example.com/some/path")?.url.absoluteString, "https://dev.example.com")
        XCTAssertEqual(origin("https://dev.example.com:443")?.port, nil)
        XCTAssertEqual(origin("http://localhost:3000")?.url.absoluteString, "http://localhost:3000")
        XCTAssertNotNil(origin("http://127.0.0.1:3000"))
        XCTAssertNotNil(origin("http://10.0.2.2:3000"))
        XCTAssertNotNil(origin("http://192.168.1.20:3000"))
        XCTAssertNotNil(origin("http://172.20.0.5"))
        XCTAssertNil(origin("http://172.32.0.5"), "outside 172.16/12")
        XCTAssertNil(origin("http://example.com"), "http only for local hosts")
        XCTAssertNil(origin("http://192.168.1"), "not an IPv4 address")
        XCTAssertNil(origin("ftp://localhost"))
        XCTAssertNil(origin("reos://app"))
    }

    func testMatchesTreatsDefaultPortsAsEqual() {
        let prod = EnvironmentOrigin.production
        XCTAssertTrue(prod.matches(scheme: "https", host: "www.reos.ai", port: 0))
        XCTAssertTrue(prod.matches(scheme: "HTTPS", host: "WWW.reos.ai", port: 443))
        XCTAssertFalse(prod.matches(scheme: "https", host: "www.reos.ai", port: 8443))
        XCTAssertFalse(prod.matches(scheme: "http", host: "www.reos.ai", port: 0))
        XCTAssertFalse(prod.matches(scheme: "https", host: "evil.reos.ai.example", port: 0))
        let local = EnvironmentOrigin.custom(URL(string: "http://127.0.0.1:8080")!)!
        XCTAssertTrue(local.contains(URL(string: "http://127.0.0.1:8080/sdk/v1/feedback?embed=sdk")))
        XCTAssertFalse(local.contains(URL(string: "http://127.0.0.1:8081/")))
    }
}

final class NavigationPolicyTests: XCTestCase {
    private let origin = EnvironmentOrigin.production

    private func decide(_ url: String, main: Bool = true, gesture: Bool = false) -> NavigationDecision {
        NavigationPolicy.decide(url: URL(string: url), isMainFrame: main, userGesture: gesture, origin: origin)
    }

    func testMainFrameOnOurOriginLoads() {
        XCTAssertEqual(decide("https://www.reos.ai/sdk/v1/feedback?embed=sdk"), .allow)
        XCTAssertEqual(decide("https://www.reos.ai/survey/invite/abc?embed=sdk", gesture: true), .allow)
    }

    func testOtherOriginsOpenOutsideOnlyFromATap() {
        let url = URL(string: "https://example.com/terms")!
        XCTAssertEqual(decide("https://example.com/terms", gesture: true), .openExternally(url))
        XCTAssertEqual(decide("https://example.com/terms", gesture: false), .cancel)
        XCTAssertEqual(decide("http://www.reos.ai/", gesture: false), .cancel, "wrong scheme is another origin")
        XCTAssertEqual(decide("mailto:hi@reos.ai", gesture: true), .openExternally(URL(string: "mailto:hi@reos.ai")!))
        XCTAssertEqual(decide("tel:+4930123", gesture: true), .openExternally(URL(string: "tel:+4930123")!))
    }

    func testDangerousSchemesNeverLoad() {
        for url in ["javascript:alert(1)", "file:///etc/hosts", "data:text/html,hi", "blob:https://www.reos.ai/x", "myapp://open", "about:blank"] {
            XCTAssertEqual(decide(url, gesture: true), .cancel, url)
        }
    }

    func testSubframes() {
        XCTAssertEqual(decide("https://js.stripe.com/v3", main: false), .allow)
        XCTAssertEqual(decide("about:blank", main: false), .allow)
        XCTAssertEqual(decide("about:srcdoc", main: false), .allow)
        XCTAssertEqual(decide("http://insecure.example.com", main: false), .cancel)
        XCTAssertEqual(decide("javascript:void(0)", main: false), .cancel)
    }

    func testOpenExternalURLAllowList() {
        XCTAssertTrue(NavigationPolicy.isExternalURLAllowed(URL(string: "https://example.com")!))
        XCTAssertTrue(NavigationPolicy.isExternalURLAllowed(URL(string: "mailto:a@b.c")!))
        XCTAssertTrue(NavigationPolicy.isExternalURLAllowed(URL(string: "tel:123")!))
        XCTAssertFalse(NavigationPolicy.isExternalURLAllowed(URL(string: "http://example.com")!))
        XCTAssertFalse(NavigationPolicy.isExternalURLAllowed(URL(string: "app-settings:")!))
        XCTAssertFalse(NavigationPolicy.isExternalURLAllowed(URL(string: "sms:123")!))
    }
}
