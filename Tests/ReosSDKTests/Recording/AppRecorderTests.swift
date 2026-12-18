import ReplayKit
import XCTest
@testable import ReosSDK

/// A capture source that delivers white 400x800 frames at 30 fps from a
/// background queue, timed on the host clock as ReplayKit's are.
final class FakeCaptureSource: CaptureSource {
    var isAvailable = true
    var isRecordingElsewhere = false
    var startError: CaptureStartError?
    var onInterrupted: (() -> Void)?
    private(set) var starts = 0
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "fake-capture")

    func start(microphone _: Bool, handler: @escaping (CMSampleBuffer, RPSampleBufferType) -> Void, completion: @escaping (CaptureStartError?) -> Void) {
        starts += 1
        if let startError {
            DispatchQueue.main.async { completion(startError) }
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        timer.setEventHandler {
            handler(TestFrames.sample(TestFrames.buffer(width: 400, height: 800), at: CACurrentMediaTime()), .video)
        }
        timer.resume()
        self.timer = timer
        DispatchQueue.main.async { completion(nil) }
    }

    func stop(completion: @escaping () -> Void) {
        timer?.cancel()
        timer = nil
        queue.async { DispatchQueue.main.async(execute: completion) }
    }

    func interrupt() {
        timer?.cancel()
        timer = nil
        onInterrupted?()
    }
}

/// The recorder end to end with a fake source and a scripted uploader DO:
/// state events, exact bridge errors, segments over the background, guards.
final class AppRecorderTests: XCTestCase, AppRecorderDelegate {
    private var events: [RecordingStateEvent] = []
    private var endedCapture = 0
    private var finished = 0
    private var directory: URL!
    private var source: FakeCaptureSource!
    private var transport: FakeUploaderTransport!
    private var permissions: [PermissionKind: String] = [:]
    private var background = false
    private var free: Int64? = 10_000_000_000
    private var thermal = ProcessInfo.ThermalState.nominal
    private var wallClock = Date()
    private var maxPaused: TimeInterval = RecordingConfig.maxPausedSeconds
    /// Background tasks begun and not yet ended.
    private var backgroundTasks = 0
    private var backgroundTasksBegun = 0

    override func setUp() {
        super.setUp()
        events = []
        endedCapture = 0
        finished = 0
        background = false
        free = 10_000_000_000
        thermal = .nominal
        backgroundTasks = 0
        backgroundTasksBegun = 0
        maxPaused = RecordingConfig.maxPausedSeconds
        permissions = [.microphone: "granted", .camera: "granted"]
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rec-\(UUID().uuidString)", isDirectory: true)
        source = FakeCaptureSource()
        transport = FakeUploaderTransport(partSize: 64 * 1024)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func environment() -> RecorderEnvironment {
        RecorderEnvironment(
            makeSource: { [unowned self] in self.source },
            makeTransport: { [unowned self] _, _, _ in self.transport },
            directory: directory,
            freeBytes: { [unowned self] in self.free },
            thermalState: { [unowned self] in self.thermal },
            permission: { [unowned self] kind, completion in
                let status = self.permissions[kind] ?? "granted"
                DispatchQueue.main.async { completion(status) }
            },
            makeCamera: { nil },
            beginBackgroundTask: { [unowned self] _ in
                self.backgroundTasks += 1
                self.backgroundTasksBegun += 1
                var ended = false
                return { [unowned self] in
                    guard !ended else { return }
                    ended = true
                    self.backgroundTasks -= 1
                }
            },
            maskSampler: { MaskSampler(windows: { [] }) },
            isInBackground: { [unowned self] in self.background },
            showsHUD: false,
            heartbeatInterval: 60,
            maxPausedSeconds: maxPaused,
            now: { [unowned self] in self.wallClock }
        )
    }

    private func request(microphone: Bool = false, camera: Bool = false, maxSeconds: Int = 600, resume: Bool = false) -> RecordingRequest {
        RecordingRequest(
            sessionId: "s-1", joinToken: "j", uploaderURL: URL(string: "https://www.reos.ai/api/recordings/s-1/uploader")!,
            microphone: microphone, camera: camera, maxSeconds: maxSeconds, resumeAfterBackground: resume,
            collapse: true, stopLabel: "Stop", recordingLabel: "Recording"
        )
    }

    private func start(_ recorder: AppRecorder) -> Result<Void, BridgeError>? {
        recorder.delegate = self
        var result: Result<Void, BridgeError>?
        recorder.start { result = $0 }
        spin(until: { result != nil }, timeout: 5)
        return result
    }

    private var states: [String] { events.map(\.state) }

    func recorder(_: AppRecorder, didChange event: RecordingStateEvent) { events.append(event) }
    func recorderDidEndCapture(_: AppRecorder) { endedCapture += 1 }
    func recorderTaskTapped(_: AppRecorder) {}
    func recorderDidFinish(_: AppRecorder) { finished += 1 }

    // MARK: - The happy path

    func testRecordsStopsAndUploads() throws {
        let recorder = AppRecorder(request: request(), environment: environment())
        guard case .success = try XCTUnwrap(start(recorder)) else { return XCTFail("did not start") }
        XCTAssertEqual(states, ["starting", "recording"])
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        var stopped = false
        recorder.stop(.userStop) { stopped = true }
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertTrue(stopped)
        XCTAssertEqual(states, ["starting", "recording", "stopping", "uploading", "uploaded"])
        XCTAssertEqual(events.last?.reason, "user_stop")
        XCTAssertEqual(Set(events.map(\.recordingId)), [recorder.id])
        XCTAssertEqual(endedCapture, 1)
        XCTAssertGreaterThan(events.last?.elapsedMs ?? 0, 1000)

        let names = transport.names
        XCTAssertEqual(names.first, "initiate")
        XCTAssertEqual(names.last, "complete")
        XCTAssertEqual(transport.calls.first?.segmentIndex, nil, "a recording that may not resume is the single upload")
        // What landed is one playable file.
        let url = try TestMedia.write(transport.uploaded())
        XCTAssertGreaterThan(TestMedia.videoFrameCount(url), 20)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(recorder.id).path))
    }

    // MARK: - Start errors

    func testUnavailableBusyAndStorageErrors() {
        source.isAvailable = false
        XCTAssertEqual(errorCode(AppRecorder(request: request(), environment: environment())), .unavailable)
        source.isAvailable = true
        source.isRecordingElsewhere = true
        XCTAssertEqual(errorCode(AppRecorder(request: request(), environment: environment())), .busy)
        source.isRecordingElsewhere = false
        free = 50_000_000
        XCTAssertEqual(errorCode(AppRecorder(request: request(), environment: environment())), .unavailable)
        free = nil
        thermal = .critical
        XCTAssertEqual(errorCode(AppRecorder(request: request(), environment: environment())), .unavailable)
        // Each refusal ended its recorder, so its holder frees the slot.
        XCTAssertEqual(endedCapture, 4)
        XCTAssertEqual(finished, 4)
        XCTAssertTrue(events.isEmpty, "nothing started, nothing to report")
    }

    func testDeclinedAlertAndDeniedMicrophone() {
        source.startError = .declined
        XCTAssertEqual(errorCode(AppRecorder(request: request(), environment: environment())), .permissionDenied)
        source.startError = .failed("x")
        XCTAssertEqual(errorCode(AppRecorder(request: request(), environment: environment())), .unavailable)
        source.startError = nil
        permissions[.microphone] = "denied"
        XCTAssertEqual(errorCode(AppRecorder(request: request(microphone: true), environment: environment())), .permissionDenied)
        permissions[.microphone] = "unavailable"
        XCTAssertEqual(errorCode(AppRecorder(request: request(microphone: true), environment: environment())), .unavailable)
        XCTAssertEqual(source.starts, 2, "no capture without the microphone it asked for")
    }

    func testAStopDuringStartCancels() {
        let recorder = AppRecorder(request: request(), environment: environment())
        recorder.delegate = self
        var result: Result<Void, BridgeError>?
        recorder.start { result = $0 }
        recorder.stop(.userStop)
        spin(until: { result != nil }, timeout: 5)
        guard case let .failure(error)? = result else { return XCTFail("expected cancelled") }
        XCTAssertEqual(error.code, .cancelled)
        XCTAssertEqual(finished, 1)
    }

    func testAStartAfterStartIsBusy() throws {
        let recorder = AppRecorder(request: request(), environment: environment())
        _ = start(recorder)
        var second: Result<Void, BridgeError>?
        recorder.start { second = $0 }
        guard case let .failure(error)? = second else { return XCTFail("expected busy") }
        XCTAssertEqual(error.code, .busy)
        recorder.stop(.userStop)
        spin(until: { self.finished == 1 }, timeout: 15)
    }

    /// `stopAppRecording` for an id whose upload already settled resolves;
    /// an id never issued is `invalid_params`.
    func testTheCoordinatorResolvesAStopForAnEndedRecording() {
        let coordinator = PresentationCoordinator(uploadSession: StubURLProtocol.session(), helloTimeout: 20)
        let host = FakeSessionHost()
        let origin = EnvironmentOrigin.custom(URL(string: "https://fixture.reos.test")!)!
        let session = WebSession(
            config: WebSessionConfig(
                url: URL(string: "https://fixture.reos.test/sdk/v1/feedback")!, style: .sheet, source: .feedback,
                presentId: nil, screenshot: nil, origin: origin, inspectable: false, revealOnHello: false, helloTimeout: 20
            ),
            host: host,
            uploadSession: StubURLProtocol.session()
        )
        let recorder = AppRecorder(request: request(), environment: environment())
        coordinator.recorderDidFinish(recorder)
        func stop(_ id: String) -> Result<[String: Any], BridgeError>? {
            var answer: Result<[String: Any], BridgeError>?
            coordinator.sessionStopRecording(session, params: ["recordingId": id]) { answer = $0 }
            return answer
        }
        guard case .success? = stop(recorder.id) else { return XCTFail("an ended recording's stop must resolve") }
        guard case let .failure(error)? = stop("never-issued") else { return XCTFail("an unknown id must fail") }
        XCTAssertEqual(error.code, .invalidParams)
    }

    private func errorCode(_ recorder: AppRecorder) -> BridgeErrorCode? {
        guard case let .failure(error)? = start(recorder) else { return nil }
        return error.code
    }

    // MARK: - Background

    func testFeedbackRecordingEndsInTheBackground() {
        let recorder = AppRecorder(request: request(resume: false), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        background = true
        recorder.didEnterBackground()
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(states, ["starting", "recording", "stopping", "uploading", "uploaded"])
        XCTAssertEqual(events[2].reason, "background")
        XCTAssertEqual(transport.completes.first?.1, .pageLeft)
    }

    func testUsabilityRecordingPausesAndResumesAsANewSegment() throws {
        let recorder = AppRecorder(request: request(resume: true), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        background = true
        recorder.didEnterBackground()
        XCTAssertEqual(states.last, "paused")
        XCTAssertEqual(events.last?.reason, "background")
        spin(until: { self.transport.names.contains("close_segment") }, timeout: 10)

        background = false
        recorder.didBecomeActive()
        spin(until: { self.states.last == "recording" }, timeout: 5)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        recorder.stop(.userStop)
        spin(until: { self.finished == 1 }, timeout: 15)

        XCTAssertEqual(states, ["starting", "recording", "paused", "recording", "stopping", "uploading", "uploaded"])
        XCTAssertEqual(transport.calls.filter { $0.name == "initiate" }.map(\.segmentIndex), [0, 1])
        for index in [0, 1] {
            let url = try TestMedia.write(transport.uploaded(segment: index))
            XCTAssertGreaterThan(TestMedia.videoFrameCount(url), 5, "segment \(index) is its own playable file")
        }
        XCTAssertEqual(source.starts, 2)
        XCTAssertEqual(endedCapture, 1)
    }

    func testAReturnBeforeTheSegmentClosedStillResumes() {
        let recorder = AppRecorder(request: request(resume: true), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        background = true
        recorder.didEnterBackground()
        background = false
        recorder.didBecomeActive()
        spin(until: { self.states.last == "recording" && self.states.count == 4 }, timeout: 10)
        recorder.stop(.userStop)
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(states, ["starting", "recording", "paused", "recording", "stopping", "uploading", "uploaded"])
    }

    func testAReturnAfterThirtyMinutesCompletesInsteadOfResuming() {
        let recorder = AppRecorder(request: request(resume: true), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        background = true
        recorder.didEnterBackground()
        spin(until: { self.transport.names.contains("close_segment") }, timeout: 10)
        wallClock += 31 * 60
        background = false
        recorder.didBecomeActive()
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(states.suffix(3), ["stopping", "uploading", "uploaded"])
        XCTAssertEqual(events.first { $0.state == "stopping" }?.reason, "background")
        XCTAssertEqual(transport.completes.last?.1, .pageLeft)
        XCTAssertEqual(source.starts, 1, "no new segment")
    }

    /// Stopped in the foreground, backgrounded while the last part and
    /// `complete` are still out: a background task keeps the app running
    /// until the upload settles.
    func testABackgroundWhileUploadingHoldsABackgroundTaskUntilItSettles() {
        let recorder = AppRecorder(request: request(), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        transport.hold("complete")
        recorder.stop(.userStop)
        spin(until: { self.states.last == "uploading" }, timeout: 10)
        background = true
        recorder.didEnterBackground()
        XCTAssertEqual(backgroundTasks, 1)
        transport.release("complete")
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(backgroundTasks, 0)
        XCTAssertEqual(states.last, "uploaded")
    }

    func testBackToTheForegroundReleasesTheBackgroundTask() {
        let recorder = AppRecorder(request: request(), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        transport.hold("complete")
        recorder.stop(.userStop)
        spin(until: { self.states.last == "uploading" }, timeout: 10)
        recorder.didEnterBackground()
        recorder.didBecomeActive()
        XCTAssertEqual(backgroundTasks, 0)
        recorder.didEnterBackground()
        XCTAssertEqual(backgroundTasks, 1, "a second background holds a fresh one")
        XCTAssertEqual(backgroundTasksBegun, 2)
        transport.release("complete")
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(backgroundTasks, 0)
    }

    /// A first pause's upload ending must not release the task a second
    /// pause holds while its own segment is still closing.
    func testAnEarlierPauseDoesNotReleaseALaterPausesTask() {
        let recorder = AppRecorder(request: request(resume: true), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        // The first segment's close is still out when the app returns and
        // leaves again.
        transport.hold("close_segment")
        background = true
        recorder.didEnterBackground()
        spin(until: { self.transport.isWaiting("close_segment") }, timeout: 10)
        background = false
        recorder.didBecomeActive()
        spin(until: { self.states.last == "recording" && self.states.count == 4 }, timeout: 10)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        background = true
        recorder.didEnterBackground()
        XCTAssertEqual(backgroundTasks, 1)
        // The first close lands; the second segment has not even initiated.
        transport.hold("initiate")
        transport.release("close_segment")
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        XCTAssertEqual(backgroundTasks, 1, "the second segment still has to upload")
        transport.release("initiate")
        spin(until: { self.backgroundTasks == 0 }, timeout: 10)
        XCTAssertEqual(transport.names.filter { $0 == "close_segment" }.count, 2)
        recorder.stop(.userStop)
        spin(until: { self.finished == 1 }, timeout: 15)
    }

    /// Back and gone again before the paused segment's encoder finished:
    /// it stays paused (no new segment in the background) and its close
    /// keeps a background task until it settles.
    func testReturningAndLeavingWhileTheSegmentClosesKeepsTheTask() {
        let recorder = AppRecorder(request: request(resume: true), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        transport.hold("close_segment")
        background = true
        recorder.didEnterBackground()
        // The encoder is still finishing: the return waits for it.
        background = false
        recorder.didBecomeActive()
        XCTAssertEqual(backgroundTasks, 0)
        background = true
        recorder.didEnterBackground()
        XCTAssertEqual(backgroundTasks, 1)
        spin(until: { self.transport.isWaiting("close_segment") }, timeout: 10)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(recorder.phase, .paused)
        XCTAssertEqual(source.starts, 1, "no segment starts in the background")
        XCTAssertEqual(backgroundTasks, 1, "the close is still out")
        transport.release("close_segment")
        spin(until: { self.backgroundTasks == 0 }, timeout: 10)
        recorder.stop(.userStop)
        spin(until: { self.finished == 1 }, timeout: 15)
    }

    /// A background during a resume keeps the first pause's clock: the
    /// limit fires after what is left of it, not a fresh 30 minutes.
    func testAResumeIntoTheBackgroundKeepsTheRemainingPauseLimit() {
        maxPaused = 3
        let recorder = AppRecorder(request: request(resume: true), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        background = true
        recorder.didEnterBackground()
        spin(until: { self.transport.names.contains("close_segment") }, timeout: 10)
        wallClock += 2.5
        recorder.didBecomeActive()
        spin(until: { recorder.phase == .paused }, timeout: 5)
        let resumedAt = Date()
        spin(until: { self.states.contains("stopping") }, timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(resumedAt), 1.5, "fired after the remaining 0.5 s")
        XCTAssertEqual(events.first { $0.state == "stopping" }?.reason, "background")
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(transport.completes.last?.1, .pageLeft)
    }

    /// Backgrounded again while the next segment starts: it pauses again
    /// (reason background), it does not stop.
    func testABackgroundWhileResumingPausesAgain() {
        let recorder = AppRecorder(request: request(resume: true), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        background = true
        recorder.didEnterBackground()
        spin(until: { self.transport.names.contains("close_segment") }, timeout: 10)
        // The source answers on the next main-loop turn; the app is back in
        // the background by then.
        recorder.didBecomeActive()
        XCTAssertEqual(recorder.phase, .starting)
        recorder.didEnterBackground()
        spin(until: { recorder.phase == .paused }, timeout: 5)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(recorder.phase, .paused)
        XCTAssertEqual(states, ["starting", "recording", "paused"])
        spin(until: { self.backgroundTasks == 0 }, timeout: 5)
        background = false
        recorder.didBecomeActive()
        spin(until: { self.states.last == "recording" && self.states.count == 4 }, timeout: 10)
        recorder.stop(.userStop)
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(states.suffix(3), ["stopping", "uploading", "uploaded"])
    }

    func testAStopWhilePausedCompletesTheClosedSegments() {
        let recorder = AppRecorder(request: request(resume: true), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        background = true
        recorder.didEnterBackground()
        recorder.stop(.userStop)
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(states.suffix(3), ["stopping", "uploading", "uploaded"])
        XCTAssertEqual(transport.names.suffix(2), ["close_segment", "complete"])
    }

    // MARK: - Guards

    func testMaxDurationStops() {
        let recorder = AppRecorder(request: request(maxSeconds: 1), environment: environment())
        _ = start(recorder)
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(events.first { $0.state == "stopping" }?.reason, "max_duration")
        XCTAssertEqual(states.last, "uploaded")
    }

    func testLowStorageAndHeatStop() {
        let recorder = AppRecorder(request: request(), environment: environment())
        _ = start(recorder)
        free = 10_000_000
        recorder.checkGuards()
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(events.first { $0.state == "stopping" }?.reason, "system_stopped")
    }

    func testASystemInterruptionStops() {
        let recorder = AppRecorder(request: request(), environment: environment())
        _ = start(recorder)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        source.interrupt()
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(events.first { $0.state == "stopping" }?.reason, "system_stopped")
        XCTAssertEqual(states.last, "uploaded")
    }

    func testAnUploadThatFailsReportsFailed() {
        transport.fail("initiate", with: .http(status: 409, code: "owned_by_other_client", serverStatus: nil), times: 5)
        let recorder = AppRecorder(request: request(), environment: environment())
        _ = start(recorder)
        spin(until: { self.finished == 1 }, timeout: 15)
        XCTAssertEqual(states.last, "failed")
        XCTAssertEqual(events.last?.reason, "upload_failed")
    }

    // MARK: - Params

    func testParamsAreValidated() {
        let origin = EnvironmentOrigin.production
        var params: [String: Any] = [
            "target": ["sessionId": "s-1", "joinToken": "tok", "uploaderUrl": "https://www.reos.ai/api/recordings/s-1/uploader"],
            "microphone": true, "camera": false, "maxSeconds": 99999, "resumeAfterBackground": true, "collapse": true,
            "labels": ["stop": "Stop", "recording": "Recording"],
        ]
        guard case let .success(parsed) = RecordingRequest.parse(params, origin: origin) else { return XCTFail("valid params refused") }
        XCTAssertEqual(parsed.maxSeconds, 3600, "clamped")
        XCTAssertTrue(parsed.microphone)

        for url in [
            "https://evil.example/api/recordings/s-1/uploader",
            "https://www.reos.ai/api/recordings/other/uploader",
            "http://www.reos.ai/api/recordings/s-1/uploader",
            "https://user:pw@www.reos.ai/api/recordings/s-1/uploader",
        ] {
            params["target"] = ["sessionId": "s-1", "joinToken": "tok", "uploaderUrl": url]
            guard case let .failure(error) = RecordingRequest.parse(params, origin: origin) else { return XCTFail("\(url) accepted") }
            XCTAssertEqual(error.code, .invalidParams)
        }
        for url in ["https://www.reos.ai/us/api/recordings/s-1/uploader", "https://www.reos.ai/api/recordings/s-1/uploader?region=us"] {
            params["target"] = ["sessionId": "s-1", "joinToken": "tok", "uploaderUrl": url]
            guard case .success = RecordingRequest.parse(params, origin: origin) else { return XCTFail("\(url) refused") }
        }
        params["labels"] = ["stop": " "]
        guard case .failure = RecordingRequest.parse(params, origin: origin) else { return XCTFail("labels required") }
        XCTAssertFalse(RecordingRequest.isSessionId("../x"))
        XCTAssertTrue(RecordingRequest.isSessionId("0f8a7c2e-1b2c-4d5e-8f90-123456789abc"))
    }
}
