import UIKit

/// Main-thread side of the SDK: at most one `WebSession` at a time, the
/// feedback screenshot, shake, and the host delegate callbacks.
final class PresentationCoordinator {
    weak var core: ReosCore?

    private let uploadSession: URLSession
    private let helloTimeout: TimeInterval
    private var origin: EnvironmentOrigin?
    private var options = ReosOptions()
    private var staticInfo: StaticDeviceInfo?
    private var session: WebSession?
    /// Generation of the identity the current session was opened under.
    private var sessionGeneration = 0
    private var serverShake = false
    private var appActive = true
    /// Created the first time shake is wanted, so a host without it never
    /// touches Core Motion.
    private var shake: ShakeDetector?
    /// The recording whose capture runs (at most one), and the session that
    /// started it.
    private var recorder: AppRecorder?
    private var recorderOwner: WebSession? { recorder.flatMap { owners[$0.id]?.session } }
    /// Recordings whose capture ended and whose upload still runs.
    private var uploading: [String: AppRecorder] = [:]
    /// The page each recording reports to, while it is open.
    private var owners: [String: WeakSession] = [:]
    /// Recordings whose upload settled (the last few): a later
    /// `stopAppRecording` for one resolves, as for any ended capture.
    private var endedRecordings: [String] = []
    /// Built on the first recording.
    private lazy var recordingUploadSession = HTTPUploaderTransport.makeSession()
    /// Tests replace it.
    var recorderEnvironment: (() -> RecorderEnvironment)?
    /// Leftovers of an earlier process are removed before the first
    /// recording: the SDK never resumes an upload after a relaunch.
    private var purgedLeftovers = false
    /// A feedback screenshot waiting for its masks; the ticket is bumped by
    /// `closeAll`, so a reset or shutdown meanwhile presents nothing.
    private var feedbackPending = false
    private var feedbackTicket = 0

    /// `Reos.setLook`.
    private(set) var look: AppLook?
    /// The channel's, as the last `init` gave them.
    /// How the last page of this look drew itself, and the channel's look.
    private var frames = FrameCache()

    init(uploadSession: URLSession, helloTimeout: TimeInterval) {
        self.uploadSession = uploadSession
        self.helloTimeout = helloTimeout
    }

    var isPresenting: Bool { session != nil }
    var isRecording: Bool { recorder != nil }
    var currentSession: WebSession? { session }

    func configure(origin: EnvironmentOrigin, options: ReosOptions, staticInfo: StaticDeviceInfo) {
        self.origin = origin
        self.options = options
        self.staticInfo = staticInfo
    }

    // MARK: - Presenting

    /// `showFeedback()` or a shake: screenshot first, then the sheet.
    func presentFeedback(url: URL, style: PresentationStyle, source: LaunchSource, generation: Int) {
        guard let origin, session == nil, recorder == nil, !feedbackPending else {
            Log.debug("showFeedback ignored: something is already presented or recording")
            return
        }
        let config = WebSessionConfig(
            url: url, style: style, source: source, presentId: nil, screenshot: nil,
            origin: origin, inspectable: options.logLevel == .debug, revealOnHello: false, helloTimeout: helloTimeout
        )
        if source == .shake, Reos.delegate?.reosShouldPresent(config.info) == false { return }
        // Taken before anything of ours is on screen; the sheet would be in it.
        // The masks may arrive a moment later: a wrapper's, or those of a
        // view that fades in.
        let present: (Screenshot?) -> Void = { [weak self] screenshot in
            guard let self else { return }
            let withShot = WebSessionConfig(
                url: url, style: style, source: source, presentId: nil, screenshot: screenshot,
                origin: origin, inspectable: config.inspectable, revealOnHello: false, helloTimeout: self.helloTimeout
            )
            self.start(withShot, generation: generation)
        }
        guard let window = PresentationController.hostWindow() else { return present(nil) }
        feedbackPending = true
        feedbackTicket += 1
        let ticket = feedbackTicket
        let done: (Screenshot?) -> Void = { [weak self] screenshot in
            guard let self, self.feedbackTicket == ticket else { return }
            self.feedbackPending = false
            guard self.session == nil, self.recorder == nil else { return }
            present(screenshot)
        }
        if ExternalMaskHub.shared.contentOnScreen() {
            ScreenshotCapture.captureWithWrapper(window: window, completion: done)
        } else {
            ScreenshotCapture.capture(window: window, completion: done)
        }
    }

    /// A `present` instruction that survived the core's checks.
    func presentPrompt(id: String, url: URL, style: PresentationStyle, generation: Int) {
        guard let origin, let core else { return }
        let info = ReosPresentationInfo(id: id, source: .present)
        let drop: (AckReason) -> Void = { core.acknowledge(id, .dropped, reason: $0, generation: generation) }
        // The feedback sheet the person asked for comes first.
        guard session == nil, recorder == nil, !feedbackPending else { return drop(.busy) }
        guard appActive, PresentationController.foregroundScene() != nil else { return drop(.background) }
        guard !core.arePromptsPaused, Reos.delegate?.reosShouldPresent(info) != false else { return drop(.hostVetoed) }
        let config = WebSessionConfig(
            url: url, style: style, source: .present, presentId: id, screenshot: nil,
            origin: origin, inspectable: options.logLevel == .debug, revealOnHello: true, helloTimeout: helloTimeout
        )
        if !start(config, generation: generation) { drop(.background) }
    }

    @discardableResult
    private func start(_ config: WebSessionConfig, generation: Int) -> Bool {
        let session = WebSession(config: config, host: self, uploadSession: uploadSession)
        self.session = session
        sessionGeneration = generation
        updateShake()
        guard session.start() else {
            self.session = nil
            updateShake()
            Log.debug("nothing presented: no foreground scene")
            return false
        }
        return true
    }

    func closeAll(_ end: SessionEnd) {
        if feedbackPending {
            feedbackPending = false
            feedbackTicket += 1
        }
        session?.close(end, animated: true)
    }

    // MARK: - Events from the core

    func tokenChanged(_ token: TokenSnapshot) {
        session?.tokenChanged(token)
    }

    func appStateChanged(active: Bool) {
        appActive = active
        session?.appStateChanged(active: active)
        updateShake()
    }

    func setServerShake(_ enabled: Bool) {
        serverShake = enabled
        updateShake()
    }

    // MARK: - The look

    func setLook(_ next: ReosLook?) {
        let chosen = next.map { AppLook($0) }
        look = chosen
        frames.lookSet()
        session?.lookChanged()
        guard let chosen else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fonts = chosen.readFonts()
            guard fonts.body != nil || fonts.title != nil else { return }
            DispatchQueue.main.async {
                chosen.siteFont = fonts.body
                chosen.siteTitleFont = fonts.title
                guard let self, self.look === chosen else { return }
                self.session?.lookChanged()
            }
        }
    }

    func setChannelFrames(_ frames: NativeFrames?) {
        guard let frames else { return }
        self.frames.channelChanged(frames, pageOpen: session != nil)
    }

    private var isNight: Bool {
        PresentationController.hostWindow()?.traitCollection.userInterfaceStyle == .dark
    }

    // MARK: - Shake

    /// Accelerometer only while active, nothing presented, and shake on both
    /// in the app's options and on the channel.
    private func updateShake() {
        let wanted = options.shakeToReport && serverShake && appActive && session == nil && recorder == nil
        guard wanted else {
            shake?.stop()
            return
        }
        if shake == nil { shake = ShakeDetector { [weak self] in self?.shakeDetected() } }
        shake?.start()
    }

    private func shakeDetected() {
        core?.showFeedback(source: .shake)
    }
}

extension PresentationCoordinator: WebSessionHost {
    func sessionCurrentToken() -> TokenSnapshot? {
        core?.currentToken
    }

    func sessionRefreshToken(completion: @escaping (TokenSnapshot?) -> Void) {
        guard let core else { return completion(nil) }
        core.refreshTokenForPage(completion: completion)
    }

    func sessionContext(window: UIWindow?) -> NativeContext {
        DeviceContext.current(
            staticInfo: staticInfo ?? StaticDeviceInfo.current(),
            localeOverride: core?.currentLocaleOverride,
            window: window
        )
    }

    func sessionCapabilities() -> [String] {
        Capabilities.live(staticInfo?.capabilities ?? Capabilities.current())
    }

    func sessionWrapper() -> ReosWrapper? {
        options.wrapper
    }

    func sessionLook() -> [String: Any]? {
        look?.message
    }

    func sessionFrame() -> NativeFrame {
        frames.frame(look: look, night: isNight)
    }

    func sessionDrew(_ frame: NativeFrame) {
        frames.drew(frame, night: isNight)
        recorder?.restyle(frame)
    }

    func sessionDidShow(_ session: WebSession) {
        guard session === self.session else { return }
        if let id = session.config.presentId {
            core?.acknowledge(id, .shown, reason: nil, generation: sessionGeneration)
        }
        Reos.delegate?.reosDidPresent(session.info)
    }

    func sessionDidClose(_ session: WebSession, end: SessionEnd, shownForMs: Int?) {
        guard session === self.session else { return }
        self.session = nil
        frames.pageClosed()
        updateShake()
        if let id = session.config.presentId {
            if session.isShown {
                core?.acknowledge(id, .closed, reason: end.ackReason, durationMs: shownForMs, generation: sessionGeneration)
            } else {
                core?.acknowledge(id, .dropped, reason: end == .host ? .hostVetoed : .loadFailed, generation: sessionGeneration)
            }
        }
        if session.isShown {
            Reos.delegate?.reosDidDismiss(session.info, reason: end.dismissReason)
        }
    }

    func sessionReported(_ session: WebSession, type: String, studyId: String?) {
        guard session === self.session else { return }
        switch type {
        case "feedback_submitted":
            Reos.delegate?.reosDidSubmitFeedback()
        case "study_completed":
            if let studyId { Reos.delegate?.reosDidCompleteStudy(studyId: studyId) }
        default:
            break
        }
    }
}

// MARK: - App recording

extension PresentationCoordinator {
    func sessionStartRecording(_ session: WebSession, params: [String: Any], reply: @escaping BridgeReply) {
        guard let origin else { return reply(.failure(BridgeError(.internal, "Not configured."))) }
        guard Capabilities.live(sessionCapabilities()).contains("recording.screen") else {
            return reply(.failure(BridgeError(.unavailable, "Screen recording is not available on this device.")))
        }
        let request: RecordingRequest
        switch RecordingRequest.parse(params, origin: origin) {
        case let .failure(error): return reply(.failure(error))
        case let .success(parsed): request = parsed
        }
        guard recorder == nil else { return reply(.failure(BridgeError(.busy, "A recording is already running."))) }
        let capabilities = sessionCapabilities()
        if request.microphone, !capabilities.contains("recording.microphone") {
            return reply(.failure(BridgeError(.unavailable, "The app does not allow microphone access.")))
        }
        if request.camera, !capabilities.contains("recording.camera") {
            return reply(.failure(BridgeError(.unavailable, "The app does not allow camera access.")))
        }
        // Started from a tap on a page the user can see.
        guard session === self.session, session.isShown, session.style != .hidden, appActive else {
            return reply(.failure(BridgeError(.unavailable, "The page must be on screen to start a recording.")))
        }
        let environment = recorderEnvironment?() ?? RecorderEnvironment.live(
            uploadSession: recordingUploadSession,
            sdkHeader: SDKInfo.headerValue(wrapper: options.wrapper)
        )
        if !purgedLeftovers {
            purgedLeftovers = true
            try? FileManager.default.removeItem(at: environment.directory)
        }
        let recorder = AppRecorder(request: request, environment: environment)
        recorder.delegate = self
        recorder.frame = sessionFrame()
        self.recorder = recorder
        owners[recorder.id] = WeakSession(session)
        updateShake()
        recorder.start { [weak self, weak session] result in
            switch result {
            case let .failure(error):
                // Free the slot here, whatever refused the start. This runs
                // before `abortStart`'s delegate callbacks, so
                // `recorderDidEndCapture` then sees no active recorder.
                if let self, self.recorder === recorder {
                    self.recorder = nil
                    self.owners[recorder.id] = nil
                    self.updateShake()
                }
                reply(.failure(error))
            case .success:
                if let session, session === self?.owners[recorder.id]?.session {
                    session.setRecordingPillSuppressed(true)
                    if request.collapse { session.collapseForRecording() }
                    recorder.setTask(session.hiddenPill)
                }
                reply(.success(["recordingId": recorder.id]))
            }
        }
    }

    func sessionStopRecording(_: WebSession, params: [String: Any], reply: @escaping BridgeReply) {
        guard let id = params.string("recordingId"), !id.isEmpty else {
            return reply(.failure(BridgeError(.invalidParams, "recordingId is required.")))
        }
        if let recorder, recorder.id == id {
            recorder.stop(.userStop) { reply(.success([:])) }
        } else if uploading[id] != nil || endedRecordings.contains(id) {
            // Capture already ended (the upload may still run, or be done).
            reply(.success([:]))
        } else {
            reply(.failure(BridgeError(.invalidParams, "No recording with that id.")))
        }
    }

    func sessionWillClose(_ session: WebSession) {
        // Stopped first; the upload goes on after the page is gone.
        if session === recorderOwner { recorder?.stop(.userStop) }
    }

    func sessionPresentationDidChange(_ session: WebSession) {
        guard session === recorderOwner else { return }
        recorder?.setTask(session.hiddenPill)
    }

}

/// A session held weakly, in a dictionary.
struct WeakSession {
    weak var session: WebSession?
    init(_ session: WebSession) { self.session = session }
}

extension PresentationCoordinator: AppRecorderDelegate {
    func recorder(_ recorder: AppRecorder, didChange event: RecordingStateEvent) {
        guard let owner = owners[recorder.id]?.session, owner === session else { return }
        owner.send(event: "recordingState", data: event.bridgeData)
    }

    func recorderDidEndCapture(_ recorder: AppRecorder) {
        guard recorder === self.recorder else { return }
        let owner = recorderOwner
        self.recorder = nil
        if recorder.phase == .finished {
            owners[recorder.id] = nil
        } else {
            uploading[recorder.id] = recorder
        }
        if let owner, owner === session { owner.restoreAfterRecording() }
        updateShake()
    }

    func recorderTaskTapped(_ recorder: AppRecorder) {
        guard recorder === self.recorder, let owner = recorderOwner, owner === session else { return }
        owner.send(event: "pillTapped", data: [:])
    }

    func recorderDidFinish(_ recorder: AppRecorder) {
        uploading[recorder.id] = nil
        endedRecordings.append(recorder.id)
        if endedRecordings.count > 32 { endedRecordings.removeFirst(endedRecordings.count - 32) }
        if recorder !== self.recorder { owners[recorder.id] = nil }
    }
}

extension SessionEnd {
    var ackReason: AckReason {
        switch self {
        case let .page(reason): return reason == "error" ? .error : .page
        case .userSwipe: return .userSwipe
        case .host: return .host
        case .loadFailed: return .error
        }
    }

    var dismissReason: ReosDismissReason {
        switch self {
        case let .page(reason): return reason == "error" ? .error : .page
        case .userSwipe: return .userSwipe
        case .host: return .host
        case .loadFailed: return .error
        }
    }
}
