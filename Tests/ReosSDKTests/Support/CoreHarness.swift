import Foundation
import UIKit
import XCTest
@testable import ReosSDK

final class FakeLifecycle: AppLifecycle {
    var isActive = true
    private(set) var onActive: (() -> Void)?
    private(set) var onBackground: (() -> Void)?

    func start(onActive: @escaping () -> Void, onBackground: @escaping () -> Void) {
        self.onActive = onActive
        self.onBackground = onBackground
    }

    func beginBackgroundTask(name _: String) -> () -> Void { {} }
}

/// A clock the test moves.
final class TestClock {
    private let value = Locked(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { value.read { $0 } }
    func advance(_ seconds: TimeInterval) { value.write { $0 = $0.addingTimeInterval(seconds) } }
}

enum Fixtures {
    static let key = "reos_pk_eu_" + String(repeating: "ab", count: 32)
    static let staticInfo = StaticDeviceInfo(
        app: InitRequest.App(id: "ai.reos.tests", version: "1.2.3", build: "45"),
        model: "iPhone16,1",
        osName: "iOS",
        osVersion: "18.0",
        deviceType: "phone",
        capabilities: ["presentation.sheet", "screenshot"]
    )

    static func token(_ n: Int = 1) -> String { "reos_st_eu_aaa.bbb.t\(n)" }

    static func initBody(
        token: String = Fixtures.token(),
        expiresIn: TimeInterval = 3600,
        now: Date = Date(),
        trackEvents: [String] = ["*"],
        feedbackEnabled: Bool = true,
        present: [String: Any]? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [
            "enabled": true,
            "token": token,
            "tokenExpiresAt": WireDate.format(now.addingTimeInterval(expiresIn)),
            "refreshAfterSeconds": 3600,
            "user": NSNull(),
            "feedback": [
                "enabled": feedbackEnabled,
                "url": "https://www.reos.ai/sdk/v1/feedback?embed=sdk",
                "presentation": "sheet",
                "shake": false,
                "minBridge": 1,
            ],
            "studies": ["minBridge": 1],
            "trackEvents": trackEvents,
        ]
        if let present { body["present"] = present }
        return body
    }

    static func identifyBody(token: String, verified: Bool = false, now: Date = Date()) -> [String: Any] {
        ["token": token, "tokenExpiresAt": WireDate.format(now.addingTimeInterval(3600)), "user": ["verified": verified]]
    }

    static func errorBody(_ code: String) -> [String: Any] {
        ["error": ["code": code, "message": code]]
    }
}

/// A core with stubbed network, a private UserDefaults suite and short timers.
final class CoreHarness {
    let core: ReosCore
    let lifecycle = FakeLifecycle()
    let defaults: UserDefaults
    let storage: Storage
    let suiteName: String

    init(suiteName: String = "ai.reos.sdk.tests.\(UUID().uuidString)", timing: ReosCore.Timing? = nil, now: (() -> Date)? = nil) {
        self.suiteName = suiteName
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        storage = Storage(defaults: defaults)
        var t = ReosCore.Timing()
        t.initDelayAfterConfigure = 0.05
        t.initRetryDelay = 0.1
        t.flushDelay = 0.2
        t.feedbackInitWait = 0.3
        t.helloTimeout = 2
        core = ReosCore(dependencies: ReosCore.Dependencies(
            session: StubURLProtocol.session(),
            uploadSession: StubURLProtocol.session(),
            storage: storage,
            now: now ?? Date.init,
            timing: timing ?? t,
            lifecycle: lifecycle,
            staticInfo: { Fixtures.staticInfo },
            behaviorSession: { StubURLProtocol.session() },
            behaviorStartsEngine: false
        ))
    }

    func configure(environment: ReosEnvironment = .production, wrapper: ReosWrapper? = nil, captureConsent: ReosCaptureConsent = .notRequired) {
        core.configure(
            publishableKey: Fixtures.key,
            options: ReosOptions(environment: environment, shakeToReport: false, logLevel: .debug, wrapper: wrapper, captureConsent: captureConsent)
        )
    }

    func destroy() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

extension XCTestCase {
    /// Spins the main run loop until `condition` holds or `timeout` passes.
    func waitUntil(_ timeout: TimeInterval = 3, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("condition not met within \(timeout) s", file: file, line: line)
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    /// Spins the main run loop for `seconds` (to prove something does NOT happen).
    func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }
}

/// The SDK side of a `WebSession`, scripted by the test. Main thread.
final class FakeSessionHost: WebSessionHost {
    var token: TokenSnapshot? = TokenSnapshot(token: "t", expiresAt: Date().addingTimeInterval(3600))
    var refreshed: TokenSnapshot?
    var refreshDelay: TimeInterval = 0
    private(set) var refreshCalls = 0
    private(set) var closes: [SessionEnd] = []

    func sessionCurrentToken() -> TokenSnapshot? { token }

    func sessionRefreshToken(completion: @escaping (TokenSnapshot?) -> Void) {
        refreshCalls += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + refreshDelay) { [self] in
            if let refreshed { token = refreshed }
            completion(refreshed)
        }
    }

    func sessionContext(window: UIWindow?) -> NativeContext {
        DeviceContext.current(staticInfo: Fixtures.staticInfo, localeOverride: nil, window: window)
    }

    func sessionCapabilities() -> [String] { [] }
    func sessionDidShow(_: WebSession) {}
    func sessionDidClose(_: WebSession, end: SessionEnd, shownForMs _: Int?) { closes.append(end) }
    func sessionReported(_: WebSession, type _: String, studyId _: String?) {}

    /// Recording answers as a host without a recorder would.
    var startRecording: ((WebSession, [String: Any], @escaping BridgeReply) -> Void)?
    private(set) var willCloseCalls = 0
    func sessionStartRecording(_ session: WebSession, params: [String: Any], reply: @escaping BridgeReply) {
        if let startRecording { return startRecording(session, params, reply) }
        reply(.failure(BridgeError(.unavailable, "No recorder.")))
    }

    func sessionStopRecording(_: WebSession, params _: [String: Any], reply: @escaping BridgeReply) {
        reply(.failure(BridgeError(.invalidParams, "No recording with that id.")))
    }

    func sessionWillClose(_: WebSession) { willCloseCalls += 1 }
    func sessionPresentationDidChange(_: WebSession) {}

    var look: [String: Any]?
    private(set) var drew: [NativeFrame] = []
    func sessionLook() -> [String: Any]? { look }
    func sessionDrew(_ frame: NativeFrame) { drew.append(frame) }
}
