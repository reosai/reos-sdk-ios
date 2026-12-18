import XCTest
@testable import ReosSDK

/// Request and response coding against the JSON the server sends and reads.
final class WireCodingTests: XCTestCase {
    private func json<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try APIClient.encoder.encode(value)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testInitRequestUsesContractKeysAndOmitsAbsentOptionals() throws {
        let request = InitRequest(
            deviceId: "0f8fad5b-d9cb-469f-a165-70867728950e",
            reason: .launch,
            platform: "ios",
            sdkVersion: "0.1.0",
            bridgeVersion: 1,
            wrapper: nil,
            capabilities: ["presentation.sheet", "screenshot"],
            app: InitRequest.App(id: "com.example", version: "1.0", build: "7"),
            device: InitRequest.Device(model: "iPhone16,1", osVersion: "18.1", type: "phone"),
            locale: "de-DE",
            timezone: "Europe/Berlin",
            user: nil
        )
        let object = try json(request)
        XCTAssertEqual(Set(object.keys), [
            "deviceId", "reason", "platform", "sdkVersion", "bridgeVersion", "capabilities", "app", "device", "locale", "timezone",
        ])
        XCTAssertEqual(object["reason"] as? String, "launch")
        XCTAssertEqual(object["bridgeVersion"] as? Int, 1)
        XCTAssertEqual((object["app"] as? [String: String])?["build"], "7")
        XCTAssertEqual((object["device"] as? [String: String])?["type"], "phone")
        XCTAssertNil(object["wrapper"], "absent, never null")
        XCTAssertNil(object["user"])
    }

    func testInitRequestUserCarriesTraitsAsScalars() throws {
        let user = UserPayload(userId: "user_42", userHash: nil, traits: ["plan": "pro", "seats": 3, "ratio": 0.5, "beta": true, "gone": nil])
        let object = try json(user)
        XCTAssertNil(object["userHash"])
        let traits = try XCTUnwrap(object["traits"] as? [String: Any])
        XCTAssertEqual(traits["plan"] as? String, "pro")
        XCTAssertEqual(traits["seats"] as? Int, 3)
        XCTAssertEqual(traits["ratio"] as? Double, 0.5)
        XCTAssertEqual(traits["beta"] as? Bool, true)
        XCTAssertTrue(traits["gone"] is NSNull)
    }

    func testInitResponseEnabled() throws {
        let body = """
        {"enabled":true,"token":"reos_st_eu_a.b.c","tokenExpiresAt":"2026-12-03T10:15:30.123Z","refreshAfterSeconds":1800,
         "user":{"verified":true},"warnings":["user_hash_invalid","something_new"],
         "feedback":{"enabled":true,"url":"https://www.reos.ai/sdk/v1/feedback?embed=sdk","presentation":"sheet","shake":true,"minBridge":1},
         "studies":{"minBridge":1},"trackEvents":["checkout_done"],
         "present":{"id":"imp-1","url":"https://www.reos.ai/sdk/v1/prompt/imp-1?embed=sdk","presentation":"overlay","delayMs":500,"expiresAt":"2026-12-03T10:20:00.000Z"},
         "unknownField":{"ignored":true}}
        """
        let response = try JSONDecoder().decode(InitResponse.self, from: Data(body.utf8))
        guard case let .enabled(e) = response else { return XCTFail("expected enabled") }
        XCTAssertEqual(e.token, "reos_st_eu_a.b.c")
        XCTAssertEqual(e.tokenExpiresAt, WireDate.parse("2026-12-03T10:15:30.123Z"))
        XCTAssertEqual(e.refreshAfterSeconds, 1800)
        XCTAssertEqual(e.user, VerifiedUser(verified: true))
        XCTAssertEqual(e.warnings, ["user_hash_invalid", "something_new"])
        XCTAssertEqual(e.feedback?.shake, true)
        XCTAssertEqual(e.trackEvents, ["checkout_done"])
        XCTAssertEqual(e.present, PresentInstruction(
            id: "imp-1", url: "https://www.reos.ai/sdk/v1/prompt/imp-1?embed=sdk", presentation: "overlay",
            delayMs: 500, expiresAt: "2026-12-03T10:20:00.000Z"
        ))
    }

    func testInitResponseUserNullAndMalformedPresentReadAsAbsent() throws {
        let body = """
        {"enabled":true,"token":"t","tokenExpiresAt":"2026-12-03T10:15:30Z","user":null,"trackEvents":[],
         "feedback":{"enabled":"yes"},"present":{"id":5}}
        """
        guard case let .enabled(e) = try JSONDecoder().decode(InitResponse.self, from: Data(body.utf8)) else {
            return XCTFail("expected enabled")
        }
        XCTAssertNil(e.user)
        XCTAssertNil(e.feedback)
        XCTAssertNil(e.present)
        XCTAssertEqual(e.refreshAfterSeconds, 3600)
        XCTAssertEqual(e.trackEvents, [])
    }

    func testInitResponseDisabled() throws {
        let response = try JSONDecoder().decode(InitResponse.self, from: Data(#"{"enabled":false,"recheckAfterSeconds":21600}"#.utf8))
        XCTAssertEqual(response, .disabled(recheckAfterSeconds: 21600))
    }

    func testInitResponseWithoutTokenIsInvalid() {
        XCTAssertThrowsError(try JSONDecoder().decode(InitResponse.self, from: Data(#"{"enabled":true}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(
            InitResponse.self, from: Data(#"{"enabled":true,"token":"t","tokenExpiresAt":"tomorrow"}"#.utf8)
        ))
    }

    func testTrackRequestAndResponse() throws {
        let request = TrackRequest(events: [TrackEvent(id: "e1", name: "checkout_done", properties: nil, timestamp: "2026-12-03T10:15:30.123Z")])
        let object = try json(request)
        let event = try XCTUnwrap((object["events"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(event.keys), ["id", "name", "timestamp"])

        let response = try JSONDecoder().decode(TrackResponse.self, from: Data(#"{"accepted":1,"trackEvents":["a"]}"#.utf8))
        XCTAssertEqual(response.accepted, 1)
        XCTAssertEqual(response.trackEvents, ["a"])
        XCTAssertNil(response.present)
    }

    func testPresentAckRequest() throws {
        let object = try json(PresentAckRequest(id: "imp-1", status: .dropped, reason: .hostVetoed, durationMs: nil))
        XCTAssertEqual(object as NSDictionary, ["id": "imp-1", "status": "dropped", "reason": "host_vetoed"] as NSDictionary)
        let closed = try json(PresentAckRequest(id: "imp-1", status: .closed, reason: .userSwipe, durationMs: 1200))
        XCTAssertEqual(closed["reason"] as? String, "user_swipe")
        XCTAssertEqual(closed["durationMs"] as? Int, 1200)
    }

    func testErrorEnvelopeAndRetryAfter() {
        let url = URL(string: "https://www.reos.ai/api/sdk/v1/track")!
        let response = HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "30"])
        let edgeBody = Data(#"{"error":"Too Many Requests"}"#.utf8)
        let result: Result<TrackResponse, APIFailure> = APIClient.decode(data: edgeBody, response: response, error: nil)
        XCTAssertEqual(result.failureValue, .http(status: 429, code: nil, retryAfter: 30))

        let invalid = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)
        let envelope = Data(#"{"error":{"code":"token_expired","message":"x"},"request_id":"r"}"#.utf8)
        let failed: Result<TrackResponse, APIFailure> = APIClient.decode(data: envelope, response: invalid, error: nil)
        XCTAssertEqual(failed.failureValue?.code, "token_expired")
        XCTAssertEqual(failed.failureValue?.status, 401)
    }

    func testWireDateHasMillisecondsAndParsesBothForms() {
        let date = Date(timeIntervalSince1970: 1_796_292_930.125)
        XCTAssertEqual(WireDate.format(date), "2026-12-03T10:15:30.125Z")
        XCTAssertNotNil(WireDate.parse("2026-12-03T10:15:30Z"))
        XCTAssertNil(WireDate.parse("2026-12-03"))
    }

    func testReosValueRoundTrips() throws {
        let values: [String: ReosValue] = ["s": "x", "i": 7, "d": 1.5, "b": false, "n": nil]
        let data = try APIClient.encoder.encode(values)
        XCTAssertEqual(try JSONDecoder().decode([String: ReosValue].self, from: data), values)
    }
}

extension Result {
    var failureValue: Failure? {
        if case let .failure(error) = self { return error }
        return nil
    }
}
