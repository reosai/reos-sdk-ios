import QuartzCore
import ReplayKit
import UIKit

/// `recordingState`.
struct RecordingStateEvent: Equatable {
    let recordingId: String
    let sessionId: String
    let state: String
    let elapsedMs: Int
    let reason: String?

    var bridgeData: [String: Any] {
        var data: [String: Any] = ["recordingId": recordingId, "sessionId": sessionId, "state": state, "elapsedMs": elapsedMs]
        if let reason { data["reason"] = reason }
        return data
    }
}

/// Why a recording stopped (`recordingState.reason`).
enum RecordingStopReason: String {
    case userStop = "user_stop"
    case maxDuration = "max_duration"
    case background
    case systemStopped = "system_stopped"
    case permissionDenied = "permission_denied"
    case uploadFailed = "upload_failed"

    /// The uploader's `complete` reason for it.
    var completeReason: CompleteReason {
        switch self {
        case .userStop, .maxDuration: return .userStop
        case .background: return .pageLeft
        case .systemStopped, .permissionDenied, .uploadFailed: return .shareStopped
        }
    }
}

protocol AppRecorderDelegate: AnyObject {
    func recorder(_ recorder: AppRecorder, didChange event: RecordingStateEvent)
    /// Capture ended for good (the upload may go on): the page may show again.
    func recorderDidEndCapture(_ recorder: AppRecorder)
    func recorderTaskTapped(_ recorder: AppRecorder)
    /// Upload settled; the recorder can be released.
    func recorderDidFinish(_ recorder: AppRecorder)
}

/// What the recorder reaches outside itself; replaced in tests.
struct RecorderEnvironment {
    var makeSource: () -> CaptureSource
    var makeTransport: (_ request: RecordingRequest, _ clientInstanceId: String, _ startedAtMs: Int64) -> UploaderTransport
    var directory: URL
    var freeBytes: () -> Int64?
    var thermalState: () -> ProcessInfo.ThermalState
    var permission: (_ kind: PermissionKind, _ completion: @escaping (String) -> Void) -> Void
    var makeCamera: () -> CameraCapture?
    var beginBackgroundTask: (String) -> () -> Void
    var maskSampler: () -> MaskSampler
    var isInBackground: () -> Bool
    var showsHUD: Bool
    var heartbeatInterval: TimeInterval = RecordingConfig.heartbeatInterval
    /// How long a segmented recording may stay paused (the server's wait).
    var maxPausedSeconds: TimeInterval = RecordingConfig.maxPausedSeconds
    /// Wall clock: a paused recording's age counts the time the app was
    /// suspended.
    var now: () -> Date = Date.init

    /// `sdkHeader`: `X-Reos-Sdk` for the uploader, the wrapper included.
    static func live(uploadSession: URLSession, sdkHeader: String) -> RecorderEnvironment {
        RecorderEnvironment(
            makeSource: {
                #if targetEnvironment(simulator)
                return SimulatorWindowSource()
                #else
                return ReplayKitCaptureSource()
                #endif
            },
            makeTransport: { request, id, startedAtMs in
                HTTPUploaderTransport(uploaderURL: request.uploaderURL, joinToken: request.joinToken, clientInstanceId: id, startedAtMs: startedAtMs, session: uploadSession,
                                      sdkHeader: sdkHeader)
            },
            directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ai.reos.sdk/recordings", isDirectory: true),
            freeBytes: {
                let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                return values?.volumeAvailableCapacityForImportantUsage
            },
            thermalState: { ProcessInfo.processInfo.thermalState },
            permission: { kind, completion in Permissions.request(kind, prompt: true, completion: completion) },
            makeCamera: { CameraCapture() },
            beginBackgroundTask: { name in SystemLifecycle().beginBackgroundTask(name: name) },
            maskSampler: { MaskSampler() },
            isInBackground: { UIApplication.shared.applicationState == .background },
            showsHUD: true
        )
    }
}

/// One app-window recording, from `startAppRecording` until its upload
/// settles. Main thread only.
///
/// Phases: starting (permissions, the system alert) → recording ⇄ paused
/// (background, segmented recordings only) → stopping → uploading →
/// uploaded | failed. Never crashes the host: every failure ends in a
/// `failed` or a stop, and nothing unmasked is ever encoded.
final class AppRecorder {
    enum Phase: Equatable { case idle, starting, recording, paused, stopping, uploading, finished }

    let id = UUID().uuidString.lowercased()
    let request: RecordingRequest
    weak var delegate: AppRecorderDelegate?
    private(set) var phase = Phase.idle

    private let environment: RecorderEnvironment
    private let clientInstanceId = UUID().uuidString.lowercased()
    private var source: CaptureSource?
    private var uploader: RecordingUploader?
    private var segment: SegmentUpload?
    private var pipeline: FramePipeline?
    private let sink = Locked<FramePipeline?>(nil)
    private var sampler: MaskSampler?
    private var camera: CameraCapture?
    private let hud = RecordingHUD()
    /// The look the pill is drawn in.
    var frame = NativeFrame.own
    private var task: PillContent?
    private var observers: [NSObjectProtocol] = []
    private var guardTimer: Timer?
    private var cancelRequested = false
    /// The reason of a stop asked for while capture was (re)starting.
    private var pendingStopReason: RecordingStopReason?
    private var stopReason: RecordingStopReason?
    private var stopWaiters: [() -> Void] = []
    private var endBackgroundTask: (() -> Void)?
    /// Counts pauses, so a paused segment's upload ending does not release
    /// the background task a later pause holds.
    private var pauseGeneration = 0
    private var pausedAt: Date?
    private var pauseLimit: Timer?
    /// Back in the foreground before the paused segment finished closing.
    private var resumeWhenClosed = false

    // Elapsed capture time across segments.
    private var accumulated: CFTimeInterval = 0
    private var segmentStartedAt: CFTimeInterval?

    init(request: RecordingRequest, environment: RecorderEnvironment) {
        self.request = request
        self.environment = environment
        hud.delegate = self
    }

    var isCapturing: Bool {
        switch phase {
        case .starting, .recording, .paused, .stopping: return true
        case .idle, .uploading, .finished: return false
        }
    }

    var elapsedMs: Int {
        Int(((accumulated + (segmentStartedAt.map { CACurrentMediaTime() - $0 } ?? 0)) * 1000).rounded())
    }

    // MARK: - Start

    /// Checks, asks for what is needed, starts capture. `completion` once
    /// capture runs, or with the bridge error that stopped it.
    func start(completion: @escaping (Result<Void, BridgeError>) -> Void) {
        guard phase == .idle else { return completion(.failure(BridgeError(.busy, "This recording already started."))) }
        let source = environment.makeSource()
        // Refused before it began: the delegate still hears it ended, so
        // whoever holds this recorder frees its slot.
        guard source.isAvailable else {
            return abortStart(BridgeError(.unavailable, "Screen recording is not available right now."), completion)
        }
        guard !source.isRecordingElsewhere else {
            return abortStart(BridgeError(.busy, "The app is already recording its screen."), completion)
        }
        guard environment.thermalState() != .critical else {
            return abortStart(BridgeError(.unavailable, "The device is too hot to record."), completion)
        }
        if let free = environment.freeBytes(), free < RecordingConfig.minFreeBytesToStart {
            return abortStart(BridgeError(.unavailable, "Not enough free storage to record."), completion)
        }
        self.source = source
        phase = .starting
        emit("starting")

        requestPermissions { [weak self] error in
            guard let self else { return }
            if let error { return self.abortStart(error, completion) }
            if self.cancelRequested { return self.abortStart(BridgeError(.cancelled, "The recording was stopped before it began."), completion) }
            if self.request.camera {
                guard let camera = self.environment.makeCamera(), camera.configure() else {
                    return self.abortStart(BridgeError(.unavailable, "The front camera is not available."), completion)
                }
                camera.start()
                self.camera = camera
            }
            self.startCapture { error in
                if let error { return self.abortStart(error, completion) }
                completion(.success(()))
            }
        }
    }

    private func requestPermissions(_ completion: @escaping (BridgeError?) -> Void) {
        var kinds: [PermissionKind] = []
        if request.microphone { kinds.append(.microphone) }
        if request.camera { kinds.append(.camera) }
        func next(_ remaining: [PermissionKind]) {
            guard let kind = remaining.first else { return completion(nil) }
            environment.permission(kind) { status in
                switch status {
                case "granted": next(Array(remaining.dropFirst()))
                case "unavailable": completion(BridgeError(.unavailable, "The app does not allow \(kind.rawValue) access."))
                default: completion(BridgeError(.permissionDenied, "\(kind == .camera ? "Camera" : "Microphone") access was denied."))
                }
            }
        }
        next(kinds)
    }

    private func abortStart(_ error: BridgeError, _ completion: (Result<Void, BridgeError>) -> Void) {
        camera?.stop()
        camera = nil
        source = nil
        phase = .finished
        removeObservers()
        releaseBackgroundTask()
        completion(.failure(error))
        delegate?.recorderDidEndCapture(self)
        delegate?.recorderDidFinish(self)
    }

    /// Starts ReplayKit and the segment that takes its frames. Used at start
    /// and again after the background.
    private func startCapture(_ completion: @escaping (BridgeError?) -> Void) {
        guard let source else { return completion(BridgeError(.internal, "No capture source.")) }
        let pipeline = makePipeline()
        sink.write { $0 = pipeline }
        source.onInterrupted = { [weak self] in self?.captureInterrupted() }
        source.start(microphone: request.microphone, handler: { [sink] sample, type in
            guard let pipeline = sink.read({ $0 }) else { return }
            switch type {
            case .video: pipeline.ingest(video: sample)
            case .audioMic: pipeline.ingest(audio: sample)
            default: break
            }
        }, completion: { [weak self] error in
            guard let self else { return }
            if let error {
                self.sink.write { $0 = nil }
                self.pipeline = nil
                return completion(error == .declined
                    ? BridgeError(.permissionDenied, "Screen recording was not allowed.")
                    : BridgeError(.unavailable, "Screen recording did not start."))
            }
            if self.cancelRequested || self.environment.isInBackground() {
                self.sink.write { $0 = nil }
                source.stop {}
                return completion(BridgeError(.cancelled, "The recording was stopped before it began."))
            }
            self.captureStarted(pipeline)
            completion(nil)
        })
    }

    private func makePipeline() -> FramePipeline {
        let sampler = self.sampler ?? environment.maskSampler()
        self.sampler = sampler
        let encoder = FragmentEncoder(includeAudio: request.microphone)
        let pipeline = FramePipeline(
            encoder: encoder,
            expectsAudio: request.microphone,
            samples: { [weak sampler] from, to in sampler?.samples(from: from, to: to) ?? [] },
            wrapper: { [weak sampler] t in sampler?.wrapperPlan(at: t) ?? .wholeFrame(.notReady) }
        )
        pipeline.onFailure = { [weak self] in
            DispatchQueue.main.async { self?.stop(.systemStopped) }
        }
        pipeline.setFrameRate(environment.thermalState() == .serious ? RecordingConfig.hotFPS : RecordingConfig.maxFPS)
        return pipeline
    }

    private func captureStarted(_ pipeline: FramePipeline) {
        if uploader == nil {
            let startedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            let uploader = RecordingUploader(
                transport: environment.makeTransport(request, clientInstanceId, startedAtMs),
                directory: environment.directory.appendingPathComponent(id, isDirectory: true),
                segmented: request.resumeAfterBackground,
                heartbeatInterval: environment.heartbeatInterval
            )
            uploader.onServerFinalized = { [weak self] _ in
                DispatchQueue.main.async { self?.stop(.systemStopped) }
            }
            uploader.onSegmentFailed = { [weak self] in
                DispatchQueue.main.async { self?.stop(.uploadFailed) }
            }
            self.uploader = uploader
            observeApp()
        }
        guard let uploader else { return }
        let segment = uploader.beginSegment(webcamCaptured: camera != nil)
        pipeline.onFragment = { [weak self] fragment in
            if !segment.append(fragment: fragment) {
                DispatchQueue.main.async { self?.stop(.systemStopped) }
            }
        }
        self.segment = segment
        self.pipeline = pipeline
        sampler?.start()
        pipeline.start()
        segmentStartedAt = CACurrentMediaTime()
        phase = .recording
        if environment.showsHUD {
            hud.style(frame)
            hud.show(content: hudContent, camera: camera)
            hud.setRunning(true)
        }
        armGuards()
        emit("recording")
    }

    // MARK: - Stop

    /// Stops capture (`completion` once it stopped) and uploads what was
    /// recorded. Idempotent; a stop while starting cancels the start.
    func stop(_ reason: RecordingStopReason, completion: (() -> Void)? = nil) {
        switch phase {
        case .idle, .finished, .uploading:
            completion?()
        case .starting:
            cancelRequested = true
            pendingStopReason = pendingStopReason ?? reason
            completion?()
        case .stopping:
            if let completion { stopWaiters.append(completion) }
        case .recording, .paused:
            let wasPaused = phase == .paused
            phase = .stopping
            stopReason = reason
            if let completion { stopWaiters.append(completion) }
            guardTimer?.invalidate()
            guardTimer = nil
            emit("stopping", reason: reason.rawValue)
            if wasPaused {
                captureStopped(segmentEnded: true)
            } else {
                endSegment(reason: reason.completeReason, endsRecording: true) { [weak self] in
                    self?.captureStopped(segmentEnded: true)
                }
            }
        }
    }

    /// Stops the source, lets the pipeline encode what is still waiting for
    /// its masks, then closes the segment's stream.
    private func endSegment(reason: CompleteReason, endsRecording: Bool, completion: @escaping () -> Void) {
        let pipeline = self.pipeline
        let segment = self.segment
        let durationMs = segmentStartedAt.map { Int(((CACurrentMediaTime() - $0) * 1000).rounded()) } ?? 0
        if let started = segmentStartedAt { accumulated += CACurrentMediaTime() - started }
        segmentStartedAt = nil
        hud.setRunning(false)
        let finish = { [weak self] in
            guard let self else { return }
            self.sink.write { $0 = nil }
            self.resolveStopWaiters()
            guard let pipeline else {
                if let segment, endsRecording { self.finishUpload(segment: segment, durationMs: durationMs, reason: reason) }
                return completion()
            }
            pipeline.finish(dropPending: environment.isInBackground()) {
                DispatchQueue.main.async {
                    if let segment {
                        if endsRecording {
                            self.finishUpload(segment: segment, durationMs: durationMs, reason: reason)
                        } else {
                            self.uploader?.closeSegment(segment, durationMs: durationMs, reason: reason)
                        }
                    }
                    completion()
                }
            }
        }
        if let source { source.stop(completion: finish) } else { finish() }
    }

    private func captureStopped(segmentEnded _: Bool) {
        pauseLimit?.invalidate()
        pauseLimit = nil
        sampler?.stop()
        camera?.stop()
        camera = nil
        hud.hide()
        pipeline = nil
        segment = nil
        source = nil
        resolveStopWaiters()
        // The observers stay until the upload settles: a background then
        // still needs a background task for the last part and `complete`.
        delegate?.recorderDidEndCapture(self)
        if phase == .stopping, uploader != nil, finalResultPending == false {
            // Stopped while paused: nothing open, the closed segments finish.
            finishUpload(segment: nil, durationMs: 0, reason: (stopReason ?? .userStop).completeReason)
        }
    }

    private var finalResultPending = false

    private func finishUpload(segment: SegmentUpload?, durationMs: Int, reason: CompleteReason) {
        guard let uploader, !finalResultPending else { return }
        finalResultPending = true
        phase = .uploading
        emit("uploading", reason: stopReason?.rawValue)
        uploader.finish(durationMs: durationMs, reason: reason, current: segment) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.phase = .finished
                switch result {
                case .uploaded: self.emit("uploaded", reason: self.stopReason?.rawValue)
                case .uploadedPartially: self.emit("uploaded", reason: RecordingStopReason.systemStopped.rawValue)
                case .failed: self.emit("failed", reason: RecordingStopReason.uploadFailed.rawValue)
                }
                self.removeObservers()
                self.releaseBackgroundTask()
                try? FileManager.default.removeItem(at: self.environment.directory.appendingPathComponent(self.id, isDirectory: true))
                self.delegate?.recorderDidFinish(self)
            }
        }
    }

    private func resolveStopWaiters() {
        let waiters = stopWaiters
        stopWaiters.removeAll()
        waiters.forEach { $0() }
    }

    // MARK: - Background

    private func observeApp() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.didEnterBackground()
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.didBecomeActive()
        })
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.thermalStateChanged()
        })
        observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            self?.pipeline?.setFrameRate(RecordingConfig.hotFPS)
        })
    }

    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func holdBackgroundTask() {
        if endBackgroundTask == nil { endBackgroundTask = environment.beginBackgroundTask("ai.reos.sdk.recording") }
    }

    private func releaseBackgroundTask() {
        endBackgroundTask?()
        endBackgroundTask = nil
    }

    func didEnterBackground() {
        switch phase {
        case .stopping, .uploading:
            // The last part and `complete` still have to go out.
            return holdBackgroundTask()
        case .starting:
            // A segment resuming (the observers exist only once capture
            // ran): its start is cancelled and it pauses again.
            return holdBackgroundTask()
        case .paused:
            // Back and gone again before the paused segment closed: it stays
            // paused, and its close keeps a background task.
            resumeWhenClosed = false
            holdBackgroundTask()
            if pipeline == nil { releaseWhenUploaded() }
            return
        case .recording:
            break
        case .idle, .finished:
            return
        }
        holdBackgroundTask()
        guard request.resumeAfterBackground else {
            // Feedback: the background ends it, and the tail uploads inside
            // the background task.
            return stop(.background)
        }
        phase = .paused
        pauseGeneration += 1
        guardTimer?.invalidate()
        guardTimer = nil
        pausedAt = environment.now()
        armPauseLimit()
        emit("paused", reason: RecordingStopReason.background.rawValue)
        endSegment(reason: .pageLeft, endsRecording: false) { [weak self] in
            guard let self else { return }
            self.pipeline = nil
            self.segment = nil
            if self.resumeWhenClosed {
                self.resumeWhenClosed = false
                if !self.environment.isInBackground() { self.resume() }
            }
            self.releaseWhenUploaded()
        }
    }

    /// The server keeps the recording open 30 minutes between segments; an
    /// app still alive then completes rather than heartbeat it open.
    private func armPauseLimit() {
        pauseLimit?.invalidate()
        let elapsed = pausedAt.map { environment.now().timeIntervalSince($0) } ?? 0
        pauseLimit = Timer.scheduledTimer(withTimeInterval: max(0, environment.maxPausedSeconds - elapsed), repeats: false) { [weak self] _ in
            guard let self, self.phase == .paused else { return }
            self.stop(.background)
        }
    }

    /// Paused: the background task ends once the closed segment's upload
    /// has, unless the app paused again meanwhile.
    private func releaseWhenUploaded() {
        let generation = pauseGeneration
        uploader?.waitForUploads { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.phase == .paused, self.pauseGeneration == generation else { return }
                self.releaseBackgroundTask()
            }
        }
    }

    func didBecomeActive() {
        // In the foreground nothing needs one (this also drops a task the
        // system expired).
        releaseBackgroundTask()
        resume()
    }

    /// A paused segmented recording starts its next segment.
    private func resume() {
        guard phase == .paused else { return }
        guard pipeline == nil else {
            // The paused segment is still closing; resume once it has.
            resumeWhenClosed = true
            return
        }
        pauseLimit?.invalidate()
        pauseLimit = nil
        if let pausedAt, environment.now().timeIntervalSince(pausedAt) > environment.maxPausedSeconds {
            // Past the server's wait between segments: finish with what landed.
            return stop(.background)
        }
        // A new segment: ReplayKit may show its alert again.
        source = source ?? environment.makeSource()
        phase = .starting
        startCapture { [weak self] error in
            guard let self else { return }
            guard let error else {
                self.pausedAt = nil
                return
            }
            self.phase = .paused
            self.pauseGeneration += 1
            if self.pendingStopReason == nil, self.environment.isInBackground() {
                // Back in the background before capture ran: still paused,
                // and the server's 30 minutes still count from the first pause.
                self.armPauseLimit()
                self.releaseWhenUploaded()
                return
            }
            // Refused, failed or stopped meanwhile: the recording ends with
            // what it has.
            let reason = self.pendingStopReason ?? (error.code == .permissionDenied ? .permissionDenied : .systemStopped)
            self.stop(reason)
        }
    }

    // MARK: - Guards

    private func armGuards() {
        guardTimer?.invalidate()
        guardTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkGuards() }
    }

    func checkGuards() {
        guard phase == .recording else { return }
        if elapsedMs >= request.maxSeconds * 1000 { return stop(.maxDuration) }
        if let segment, segment.bytesOnDisk > RecordingConfig.maxBacklogBytes || segment.didFailToWrite {
            Log.warning("recording stopped: the upload cannot keep up or storage failed")
            return stop(.systemStopped)
        }
        if let free = environment.freeBytes(), free < RecordingConfig.minFreeBytesWhileRecording {
            Log.warning("recording stopped: the device is almost out of storage")
            return stop(.systemStopped)
        }
    }

    private func thermalStateChanged() {
        let state = environment.thermalState()
        if state == .critical, phase == .recording {
            Log.warning("recording stopped: the device is too hot")
            return stop(.systemStopped)
        }
        pipeline?.setFrameRate(state == .serious ? RecordingConfig.hotFPS : RecordingConfig.maxFPS)
    }

    private func captureInterrupted() {
        guard phase == .recording, !environment.isInBackground() else { return }
        source = nil
        stop(.systemStopped)
    }

    // MARK: - Events

    private var hudContent: RecordingHUDContent {
        RecordingHUDContent(recordingLabel: request.recordingLabel, stopLabel: request.stopLabel, task: task)
    }

    /// The page drew itself in another look: the pill follows.
    func restyle(_ frame: NativeFrame) {
        self.frame = frame
        if hud.isShowing { hud.style(frame) }
    }

    /// The page's task line while hidden (nil: none).
    func setTask(_ task: PillContent?) {
        guard task != self.task else { return }
        self.task = task
        if hud.isShowing { hud.update(hudContent) }
    }

    var hasTask: Bool { task != nil }

    private func emit(_ state: String, reason: String? = nil) {
        delegate?.recorder(self, didChange: RecordingStateEvent(
            recordingId: id, sessionId: request.sessionId, state: state, elapsedMs: elapsedMs, reason: reason
        ))
    }
}

extension AppRecorder: RecordingHUDDelegate {
    func hudStopTapped() { stop(.userStop) }

    /// With a page task line the page decides.
    func hudTaskTapped() { delegate?.recorderTaskTapped(self) }
}
