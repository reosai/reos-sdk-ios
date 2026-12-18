import UIKit
import WebKit
import XCTest
@testable import ReosSDK

final class SerialOperationQueueTests: XCTestCase {
    func testRunsInOrderOneAtATime() {
        let queue = SerialOperationQueue()
        var log: [String] = []
        var finishFirst: (() -> Void)?
        queue.enqueue { done in
            log.append("1 start")
            finishFirst = { log.append("1 end"); done() }
        }
        queue.enqueue { done in log.append("2"); done() }
        XCTAssertEqual(log, ["1 start"], "2 waits for 1")
        finishFirst?()
        XCTAssertEqual(log, ["1 start", "1 end", "2"])
        XCTAssertTrue(queue.isIdle)
    }

    func testCancelAllDropsQueuedAndCancelsTheRunningRequest() {
        let queue = SerialOperationQueue()
        var cancelled = false
        var finish: (() -> Void)?
        var ran: [Int] = []
        queue.enqueue { done in
            queue.track(RequestHandle { cancelled = true })
            finish = done
        }
        queue.enqueue { done in ran.append(2); done() }
        queue.cancelAll()
        XCTAssertTrue(cancelled)
        queue.enqueue { done in ran.append(3); done() }
        XCTAssertEqual(ran, [], "the running one still finishes first")
        finish?()
        finish?() // a second done is ignored
        XCTAssertEqual(ran, [3])
    }
}

final class ShakeDetectorTests: XCTestCase {
    func testThreeJoltsWithinASecondAreAShake() {
        var shakes = 0
        let detector = ShakeDetector { shakes += 1 }
        XCTAssertFalse(detector.sample(magnitude: 1.0, at: 0))
        XCTAssertFalse(detector.sample(magnitude: 2.5, at: 0.1))
        XCTAssertFalse(detector.sample(magnitude: 2.6, at: 0.3))
        XCTAssertTrue(detector.sample(magnitude: 2.8, at: 0.5))
        XCTAssertEqual(shakes, 1)
    }

    func testSpreadOutJoltsAndTheCooldownDoNotFire() {
        var shakes = 0
        let detector = ShakeDetector { shakes += 1 }
        detector.sample(magnitude: 3, at: 0)
        detector.sample(magnitude: 3, at: 1.2)
        detector.sample(magnitude: 3, at: 2.4)
        XCTAssertEqual(shakes, 0, "more than a second apart")
        detector.sample(magnitude: 3, at: 10)
        detector.sample(magnitude: 3, at: 10.1)
        detector.sample(magnitude: 3, at: 10.2)
        XCTAssertEqual(shakes, 1)
        detector.sample(magnitude: 3, at: 10.4)
        detector.sample(magnitude: 3, at: 10.5)
        detector.sample(magnitude: 3, at: 10.6)
        XCTAssertEqual(shakes, 1, "cooldown")
    }
}

final class PresentationParsingTests: XCTestCase {
    private let base = PresentationRequest.initial(.sheet)

    func testParsesEveryField() throws {
        let result = WebSession.parsePresentation([
            "style": "hidden", "height": 200, "dismissible": false, "backgroundColor": "#0A0B0C",
            "pill": ["label": "Back to the task", "accessibilityLabel": "Return to the task"],
        ], current: base)
        let request = try result.get()
        XCTAssertEqual(request.style, .hidden)
        XCTAssertEqual(request.height, 200)
        XCTAssertFalse(request.dismissible)
        XCTAssertEqual(request.pill, PillContent(label: "Back to the task", accessibilityLabel: "Return to the task"))
        XCTAssertNotNil(request.backgroundColor)
    }

    func testKeepsTheLabelsAPageGaveUntilAnotherDoes() throws {
        let first = try WebSession.parsePresentation([
            "style": "fullscreen", "labels": ["close": "Schließen", "failed": "", "retry": 3],
        ], current: base).get()
        XCTAssertEqual(first.labels.close, "Schließen")
        XCTAssertEqual(first.labels.failed, PageLabels().failed, "an empty label is none")
        XCTAssertEqual(first.labels.retry, PageLabels().retry)
        let later = try WebSession.parsePresentation(["style": "hidden"], current: first).get()
        XCTAssertEqual(later.labels, first.labels)
    }

    func testAColorEndsWithItsStyle() throws {
        let card = try WebSession.parsePresentation(
            ["style": "overlay", "backgroundColor": "#17142e"], current: .initial(.overlay)
        ).get()
        let taller = try WebSession.parsePresentation(["style": "overlay", "height": 300], current: card).get()
        XCTAssertEqual(taller.backgroundColor, card.backgroundColor)
        let study = try WebSession.parsePresentation(["style": "fullscreen"], current: taller).get()
        XCTAssertNil(study.backgroundColor, "the card's color is not the study page's")
    }

    func testRejectsBadInput() {
        func code(_ params: [String: Any]) -> BridgeErrorCode? {
            if case let .failure(error) = WebSession.parsePresentation(params, current: base) { return error.code }
            return nil
        }
        XCTAssertEqual(code([:]), .invalidParams)
        XCTAssertEqual(code(["style": "popover"]), .unavailable)
        XCTAssertEqual(code(["style": "overlay", "height": -1]), .invalidParams)
        XCTAssertEqual(code(["style": "overlay", "height": "tall"]), .invalidParams)
        XCTAssertEqual(code(["style": "sheet", "backgroundColor": "red"]), .invalidParams)
        XCTAssertEqual(code(["style": "sheet", "backgroundColor": "#12345G"]), .invalidParams)
        XCTAssertEqual(code(["style": "hidden", "pill": ["label": ""]]), .invalidParams)
        XCTAssertNil(code(["style": "fullscreen", "dismissible": true]))
    }

    func testOverlayHeightIsClampedToHalfTheScreen() {
        XCTAssertEqual(PresentationController.overlayHeight(requested: 900, screenHeight: 800), 400)
        XCTAssertEqual(PresentationController.overlayHeight(requested: 120, screenHeight: 800), 120)
        XCTAssertEqual(PresentationController.overlayHeight(requested: nil, screenHeight: 800), 280)
        XCTAssertEqual(PresentationController.overlayHeight(requested: .infinity, screenHeight: 400), 200)
    }

    func testHexColours() {
        XCTAssertNotNil(UIColor(reosHex: "#FFFFFF"))
        XCTAssertNil(UIColor(reosHex: "#FFF"))
        XCTAssertNil(UIColor(reosHex: "FFFFFFF"))
        XCTAssertNil(UIColor(reosHex: "#+FFFFF"))
    }
}

final class MediaCaptureDecisionTests: XCTestCase {
    func testGrantsOnlyTheMainFrameOnOurOriginWithOSPermission() {
        let granted: (PermissionKind) -> String = { _ in "granted" }
        XCTAssertEqual(WebSession.mediaDecision(isMainFrame: true, originMatches: true, type: .microphone, status: granted), .grant)
        XCTAssertEqual(WebSession.mediaDecision(isMainFrame: false, originMatches: true, type: .microphone, status: granted), .deny)
        XCTAssertEqual(WebSession.mediaDecision(isMainFrame: true, originMatches: false, type: .camera, status: granted), .deny)
        let micOnly: (PermissionKind) -> String = { $0 == .microphone ? "granted" : "undetermined" }
        XCTAssertEqual(WebSession.mediaDecision(isMainFrame: true, originMatches: true, type: .cameraAndMicrophone, status: micOnly), .deny)
        XCTAssertEqual(WebSession.mediaDecision(isMainFrame: true, originMatches: true, type: .microphone, status: micOnly), .grant)
    }

    func testUndeclaredPermissionsAreUnavailable() {
        // A bundle without usage strings: asking would kill a real app.
        let bundle = Bundle(for: MediaCaptureDecisionTests.self)
        XCTAssertFalse(Permissions.isDeclared(.camera, bundle: bundle))
        XCTAssertEqual(Permissions.status(.camera, bundle: bundle), "unavailable")
        XCTAssertEqual(Permissions.status(.microphone, bundle: bundle), "unavailable")
        let capabilities = Capabilities.current(bundle: bundle)
        XCTAssertFalse(capabilities.contains("permission.microphone"))
        XCTAssertFalse(capabilities.contains("recording.microphone"), "an undeclared microphone is not recordable")
        XCTAssertFalse(capabilities.contains("recording.camera"))
        XCTAssertTrue(capabilities.contains("recording.screen"))
        XCTAssertTrue(capabilities.contains("screenshot"))
    }

    func testRecordingCapabilitiesDropWhileReplayKitIsUnavailable() {
        let list = ["screenshot", "recording.screen", "recording.microphone"]
        XCTAssertEqual(Capabilities.live(list, recordingAvailable: false), ["screenshot"])
        XCTAssertEqual(Capabilities.live(list, recordingAvailable: true), list)
    }
}

final class DeviceContextTests: XCTestCase {
    func testLocaleTagIsBCP47() {
        XCTAssertEqual(DeviceContext.localeTag(Locale(identifier: "de_DE")), "de-DE")
        XCTAssertTrue(["zh-Hant-TW", "zh-TW"].contains(DeviceContext.localeTag(Locale(identifier: "zh_Hant_TW"))))
        XCTAssertEqual(DeviceContext.localeTag(Locale(identifier: "en_US@calendar=gregorian")), "en-US")
    }

    func testContextShape() throws {
        let context = DeviceContext.current(staticInfo: Fixtures.staticInfo, localeOverride: Locale(identifier: "fr_FR"), window: nil)
        let object = BridgeJSON.object(context)
        XCTAssertEqual(Set(object.keys), [
            "locale", "preferredLanguages", "timezone", "app", "os", "device", "screen", "safeArea", "colorScheme", "reduceMotion",
            "sdkVersion", "bridgeVersion",
        ])
        XCTAssertEqual(object["locale"] as? String, "fr-FR")
        XCTAssertEqual((object["os"] as? [String: Any])?["name"] as? String, "iOS")
        XCTAssertEqual(object["bridgeVersion"] as? Int, 1)
    }
}

final class WebsiteDataTests: XCTestCase {
    func testMatchesTheHostAndItsParentDomainsOnly() {
        XCTAssertTrue(WebsiteData.isOurs(recordName: "reos.ai", host: "www.reos.ai"))
        XCTAssertTrue(WebsiteData.isOurs(recordName: "www.reos.ai", host: "www.reos.ai"))
        XCTAssertTrue(WebsiteData.isOurs(recordName: "reoslab.com", host: "staging.reoslab.com"))
        XCTAssertTrue(WebsiteData.isOurs(recordName: "localhost", host: "localhost"))
        XCTAssertTrue(WebsiteData.isOurs(recordName: "192.168.1.20", host: "192.168.1.20"))
        XCTAssertFalse(WebsiteData.isOurs(recordName: "evilreos.ai", host: "www.reos.ai"))
        XCTAssertFalse(WebsiteData.isOurs(recordName: "ai", host: "www.reos.ai"), "never a bare top-level domain")
        XCTAssertFalse(WebsiteData.isOurs(recordName: "example.com", host: "www.reos.ai"))
        XCTAssertFalse(WebsiteData.isOurs(recordName: "0.1", host: "127.0.0.1"))
        XCTAssertFalse(WebsiteData.isOurs(recordName: "reos.ai", host: "reos.ai.evil.com"))
    }
}

final class ScreenshotUploadTests: XCTestCase {
    private func error(_ params: [String: Any]) -> BridgeErrorCode? {
        if case let .failure(error) = ScreenshotUploader.request(params: params) { return error.code }
        return nil
    }

    func testRejectsNonHTTPSAndNonStringHeaders() {
        XCTAssertEqual(error([:]), .invalidParams)
        XCTAssertEqual(error(["url": "http://uploads.example.com/x"]), .invalidParams)
        XCTAssertEqual(error(["url": "https:///nohost"]), .invalidParams)
        XCTAssertEqual(error(["url": "https://uploads.example.com/x", "headers": ["x-amz-acl": 1]]), .invalidParams)
        XCTAssertEqual(error(["url": "https://uploads.example.com/x", "headers": "x"]), .invalidParams)
        XCTAssertNil(error(["url": "https://uploads.example.com/x", "headers": NSNull()]))
    }

    func testStripsCredentialsAndKeepsTheRest() throws {
        let request = try ScreenshotUploader.request(params: [
            "url": "https://uploads.example.com/shot?sig=abc",
            "headers": [
                "Authorization": "Bearer secret", "Cookie": "a=b", "Proxy-Authorization": "x", "Host": "evil.example.com",
                "Content-Length": "1", "Content-Type": "text/html", "x-amz-meta-id": "fb-1",
            ],
        ]).get()
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.absoluteString, "https://uploads.example.com/shot?sig=abc")
        XCTAssertEqual(request.allHTTPHeaderFields, ["x-amz-meta-id": "fb-1", "Content-Type": "image/jpeg"])
    }

    func testUploadsTheJPEGAndReportsStatus() throws {
        StubURLProtocol.reset { request in
            request.method == "PUT" ? (.raw(200, Data()), 0) : (.raw(500, Data()), 0)
        }
        let shot = Screenshot(jpeg: Data(repeating: 0xFF, count: 1234), width: 10, height: 20, capturedAt: Date())
        let request = try ScreenshotUploader.request(params: ["url": "https://uploads.example.com/shot", "headers": ["x-amz-meta-id": "fb-1"]]).get()
        var result: Result<[String: Any], BridgeError>?
        ScreenshotUploader.upload(shot, request: request, session: StubURLProtocol.session()) { result = $0 }
        waitUntil { result != nil }
        XCTAssertEqual((try? result?.get())?["bytes"] as? Int, 1234)
        let sent = try XCTUnwrap(StubURLProtocol.requests("/shot").first)
        XCTAssertEqual(sent.headers["Content-Type"], "image/jpeg")
        XCTAssertEqual(sent.headers["x-amz-meta-id"], "fb-1")
        XCTAssertNil(sent.headers["Authorization"])

        StubURLProtocol.reset { _ in (.raw(403, Data()), 0) }
        result = nil
        ScreenshotUploader.upload(shot, request: request, session: StubURLProtocol.session()) { result = $0 }
        waitUntil { result != nil }
        if case .success = result { XCTFail("a 403 is a failure") }
    }
}
