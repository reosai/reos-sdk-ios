import UIKit
import WebKit

/// The SDK's state machine. Everything here runs on one private serial queue;
/// UI goes through `PresentationCoordinator` on the main thread. Public calls
/// enter through `Reos`, which never blocks the caller.
final class ReosCore {
    /// Refresh a token with less than this left before a call needs it.
    static let tokenRefreshMargin: TimeInterval = 300
    static let maxQueuedEvents = 100
    static let flushAtCount = 20
    static let maxBatch = 50

    static let shared = ReosCore(dependencies: .live())

    struct Timing {
        var initDelayAfterConfigure: TimeInterval = 1
        var initRetryDelay: TimeInterval = 5
        var flushDelay: TimeInterval = 5
        var feedbackInitWait: TimeInterval = 10
        var foregroundEventAfter: TimeInterval = 300
        var helloTimeout: TimeInterval = 20
    }

    struct Dependencies {
        var session: URLSession
        var uploadSession: URLSession
        var storage: Storage
        var now: () -> Date
        var timing: Timing
        var lifecycle: AppLifecycle
        /// Read on the main thread.
        var staticInfo: () -> StaticDeviceInfo
        /// Behavior capture's uploads; made only when an init asks for capture.
        var behaviorSession: () -> URLSession = { BehaviorAPI.makeSession() }
        /// Tests drive capture's inputs themselves.
        var behaviorStartsEngine = true

        static func live() -> Dependencies {
            Dependencies(
                session: APIClient.makeSession(),
                uploadSession: ScreenshotUploader.makeSession(),
                storage: .live(),
                now: Date.init,
                timing: Timing(),
                lifecycle: SystemLifecycle(),
                staticInfo: StaticDeviceInfo.current
            )
        }
    }

    private struct Setup {
        let key: String
        let options: ReosOptions
        let origin: EnvironmentOrigin
        let api: APIClient
        let configuredAt: Date
    }

    private enum LaunchInit { case waitingForActive, scheduled, started }

    private struct PendingEvent {
        let event: TrackEvent
        let generation: Int
    }

    let queue = DispatchQueue(label: "ai.reos.sdk.core")
    let coordinator: PresentationCoordinator
    private let deps: Dependencies
    private let ops = SerialOperationQueue()

    // Read from any thread.
    private let tokenMirror = Locked<TokenSnapshot?>(nil)
    private let localeOverride = Locked<Locale?>(nil)
    private let promptsPaused = Locked(false)

    // Queue-confined state.
    private var setup: Setup?
    private var stopped = false
    private var serverDisabled = false
    private var generation = 0
    private var token: TokenSnapshot?
    private var staticInfo: StaticDeviceInfo?
    private var launchInit = LaunchInit.waitingForActive
    private var launchInitFinished = false
    private var initWaiters: [() -> Void] = []
    private var lastInitAt: Date?
    /// How the last `init` failed, if it did.
    private var lastInitFailure: APIFailure?
    /// The token last refused with `invalid_token`, until a token-bearing
    /// call succeeds again.
    private var refusedToken: String?
    private var refreshAfter: TimeInterval = 3600
    private var feedback: FeedbackConfig?
    private var trackEvents: [String]?
    private var sentIdentity: StoredIdentity?
    private var events: [PendingEvent] = []
    private var flushTimer: DispatchWorkItem?
    private var flushInFlight = false
    private var rateLimitedUntil: Date?
    private var backgroundedAt: Date?
    /// Callers waiting on the one queued refresh `init` (coalesced).
    private var refreshWaiters: [(Bool) -> Void] = []
    private var refreshPending: Int?
    private var refreshCounter = 0
    /// Session replay and heatmaps; created by the first init that asks.
    private var behavior: BehaviorCapture?
    /// `Reos.setConsent(capture:)`, for the process (memory only).
    private var captureConsent: Bool?
    private var screenName: ScreenClaim?

    init(dependencies: Dependencies) {
        deps = dependencies
        coordinator = PresentationCoordinator(uploadSession: dependencies.uploadSession, helloTimeout: dependencies.timing.helloTimeout)
        coordinator.core = self
    }

    private var now: Date { deps.now() }

    // MARK: - Public entry points (any thread, return at once)

    func configure(publishableKey key: String, options: ReosOptions) {
        queue.async { self.configureOnQueue(key: key, options: options) }
    }

    func identify(userId: String, traits: Props, userHash: String?) {
        guard Validation.isUserId(userId) else {
            Log.debug("identify ignored: userId must be 1 to 256 characters")
            return
        }
        queue.async { self.identifyOnQueue(userId: userId, traits: traits, userHash: userHash) }
    }

    func reset() {
        queue.async { self.resetOnQueue() }
    }

    func track(_ name: String, properties: Props) {
        guard Validation.isEventName(name) else {
            Log.debug("track ignored: invalid event name (letters, digits, _ . : - only, up to 64; $ is reserved)")
            return
        }
        queue.async { self.enqueueEvent(name, properties: properties) }
    }

    func showFeedback(source: LaunchSource = .feedback) {
        queue.async { self.showFeedbackOnQueue(source: source) }
    }

    func setLocale(_ locale: Locale?) {
        localeOverride.write { $0 = locale }
    }

    func setLook(_ look: ReosLook?) {
        DispatchQueue.main.async { self.coordinator.setLook(look) }
    }

    func setPromptsPaused(_ paused: Bool) {
        promptsPaused.write { $0 = paused }
    }

    func setCaptureConsent(_ granted: Bool) {
        queue.async {
            self.captureConsent = granted
            self.behavior?.setConsent(granted)
        }
    }

    func screen(_ name: String, untilReplaced: Bool = false) {
        guard ScreenKey.key(name) != nil else {
            Log.debug("screen ignored: the name is empty")
            return
        }
        // Bound to the controller visible now, not when capture starts.
        let claim = ScreenClaim(name: name, untilReplaced: untilReplaced)
        claim.bind()
        queue.async {
            self.screenName = claim
            self.behavior?.screenNamed(claim)
        }
    }

    var arePromptsPaused: Bool { promptsPaused.read { $0 } }
    var currentLocaleOverride: Locale? { localeOverride.read { $0 } }

    /// The token as the main thread sees it (no queue hop).
    var currentToken: TokenSnapshot? { tokenMirror.read { $0 } }

    /// Turns the SDK off for the rest of the process after an internal error
    /// Logs once.
    func fail(_ reason: String) {
        queue.async { self.stop(reason, level: .error) }
    }

    // MARK: - Configure

    private func configureOnQueue(key: String, options: ReosOptions) {
        if let setup {
            if setup.key != key { Log.warning("Reos.configure called again with another key; the first call wins") }
            return
        }
        guard !stopped else { return }
        Log.level = options.logLevel
        guard Validation.isPublishableKey(key) else {
            stop("the publishable key is malformed (expected reos_pk_eu_… or reos_pk_us_…); Reos is off", level: .warning)
            return
        }
        guard let origin = EnvironmentOrigin.resolve(options.environment) else {
            stop("the custom environment must be https, or http on localhost or a private address; Reos is off", level: .warning)
            return
        }
        if origin.isDebugOrigin {
            Log.warning("Reos is using a custom environment (\(origin.url.absoluteString)); do not ship this build")
        }
        let api = APIClient(
            baseURL: origin.apiBase,
            session: deps.session,
            callbackQueue: queue,
            sdkHeader: SDKInfo.headerValue(wrapper: options.wrapper)
        )
        setup = Setup(key: key, options: options, origin: origin, api: api, configuredAt: now)

        let lifecycle = deps.lifecycle
        let readInfo = deps.staticInfo
        DispatchQueue.main.async {
            let info = readInfo()
            self.coordinator.configure(origin: origin, options: options, staticInfo: info)
            lifecycle.start(
                onActive: { [weak self] in self?.appDidBecomeActive() },
                onBackground: { [weak self] in self?.appDidEnterBackground() }
            )
            let active = lifecycle.isActive
            self.queue.async {
                self.staticInfo = info
                if active { self.handleActive() }
            }
        }
    }

    // MARK: - Lifecycle

    /// Main thread.
    private func appDidBecomeActive() {
        coordinator.appStateChanged(active: true)
        queue.async { self.handleActive() }
    }

    /// Main thread.
    private func appDidEnterBackground() {
        coordinator.appStateChanged(active: false)
        let end = deps.lifecycle.beginBackgroundTask(name: "ai.reos.sdk.flush")
        queue.async {
            self.backgroundedAt = self.now
            self.flush(completion: end)
        }
    }

    private func handleActive() {
        guard let setup, staticInfo != nil, !stopped else { return }
        switch launchInit {
        case .waitingForActive:
            // `init` runs after the app first became active and at least 1 s
            // after configure, so it never competes with the host's launch.
            launchInit = .scheduled
            let delay = max(0, setup.configuredAt.addingTimeInterval(deps.timing.initDelayAfterConfigure).timeIntervalSince(now))
            queue.asyncAfter(deadline: .now() + delay) { self.startLaunchInit() }
        case .scheduled:
            break
        case .started:
            guard let backgroundedAt else { return }
            self.backgroundedAt = nil
            let away = now.timeIntervalSince(backgroundedAt)
            if away >= deps.timing.foregroundEventAfter {
                enqueueEvent("$app_foreground", properties: [:], reserved: true)
            }
            if serverDisabled {
                // A disabled channel is asked again once its cooldown is over.
                if disabledCooldownOver { enqueueInit(.foreground) }
            } else if token == nil {
                // No session since an init failed (launch, refresh or after
                // reset): one init per foreground, never a loop, and none
                // while an identity operation (an init among them) runs.
                if ops.isIdle { enqueueInit(.foreground) }
            } else if let lastInitAt, now.timeIntervalSince(lastInitAt) >= refreshAfter {
                enqueueInit(.foreground)
            }
        }
    }

    private func startLaunchInit() {
        guard launchInit == .scheduled, !stopped else { return }
        launchInit = .started
        if let until = deps.storage.disabledUntil, until > now {
            serverDisabled = true
            Log.debug("Reos is off for this app until \(WireDate.format(until)); not calling init")
            finishLaunchInit()
            return
        }
        enqueueInit(.launch) { [weak self] _ in self?.finishLaunchInit() }
    }

    private func finishLaunchInit() {
        guard !launchInitFinished else { return }
        launchInitFinished = true
        let waiters = initWaiters
        initWaiters.removeAll()
        waiters.forEach { $0() }
    }

    // MARK: - init

    private func enqueueInit(_ reason: InitReason, completion: ((Bool) -> Void)? = nil) {
        let gen = generation
        ops.enqueue { [weak self] done in
            guard let self else { return done() }
            self.performInit(reason, generation: gen, attempt: 0) { ok in
                completion?(ok)
                done()
            }
        }
    }

    /// One `init`, with its single retry after 5 s on a network error or 5xx.
    /// Runs inside an identity-queue operation.
    private func performInit(_ reason: InitReason, generation gen: Int, attempt: Int, completion: @escaping (Bool) -> Void) {
        guard gen == generation, !stopped, let setup, let info = staticInfo else { return completion(false) }
        // Queued before the channel went silent (or retrying into it): no
        // request until its cooldown is over.
        if serverDisabled, !disabledCooldownOver { return completion(false) }
        let identity = deps.storage.identity
        let request = InitRequest(
            deviceId: deps.storage.deviceId,
            reason: reason,
            platform: SDKInfo.platform,
            sdkVersion: SDKInfo.version,
            bridgeVersion: SDKInfo.bridgeVersion,
            wrapper: setup.options.wrapper.map { InitRequest.Wrapper(name: $0.name, version: $0.version) },
            capabilities: info.capabilities,
            app: info.app,
            device: info.initDevice,
            locale: DeviceContext.localeTag(currentLocaleOverride),
            timezone: TimeZone.current.identifier,
            user: identity?.payload
        )
        let handle = setup.api.post("init", bearer: setup.key, body: request, as: InitResponse.self) { [weak self] result in
            guard let self else { return completion(false) }
            guard gen == self.generation, !self.stopped else { return completion(false) }
            switch result {
            case let .success(.disabled(recheck)):
                self.lastInitFailure = nil
                self.applyDisabled(recheckAfterSeconds: recheck)
                completion(false)
            case let .success(.enabled(response)):
                self.lastInitFailure = nil
                self.applyInit(response, reason: reason, sentUser: identity, generation: gen)
                completion(true)
            case let .failure(failure):
                if failure.isTransient, attempt == 0 {
                    self.queue.asyncAfter(deadline: .now() + self.deps.timing.initRetryDelay) {
                        self.performInit(reason, generation: gen, attempt: 1, completion: completion)
                    }
                    return
                }
                self.lastInitFailure = failure
                self.handleFailure(failure, during: "init")
                completion(false)
            }
        }
        ops.track(handle)
    }

    private func applyInit(_ response: EnabledInit, reason: InitReason, sentUser: StoredIdentity?, generation gen: Int) {
        serverDisabled = false
        deps.storage.disabledUntil = nil
        lastInitAt = now
        refreshAfter = max(60, response.refreshAfterSeconds)
        feedback = response.feedback
        trackEvents = response.trackEvents
        if let sentUser { sentIdentity = sentUser }
        logWarnings(response.warnings)
        setToken(TokenSnapshot(token: response.token, expiresAt: response.tokenExpiresAt))
        let shake = (response.feedback?.enabled ?? false) && (response.feedback?.shake ?? false)
        let frames = response.frames
        DispatchQueue.main.async {
            self.coordinator.setServerShake(shake)
            self.coordinator.setChannelFrames(frames)
        }
        if reason != .refresh, let present = response.present {
            handlePresent(present, generation: gen)
        }
        applyCapture(response.capture)
    }

    // MARK: - Behavior capture

    /// Every init carries the section or not; nothing is created until one does.
    private func applyCapture(_ section: CaptureSection?) {
        guard let setup else { return }
        if let section {
            let capture = behavior ?? makeBehavior(setup)
            behavior = capture
            capture.apply(section)
        } else {
            behavior?.apply(nil)
        }
    }

    private func makeBehavior(_ setup: Setup) -> BehaviorCapture {
        let captureQueue = DispatchQueue(label: "ai.reos.sdk.behavior")
        let api = BehaviorAPI(
            baseURL: setup.origin.apiBase,
            session: deps.behaviorSession(),
            sdkHeader: SDKInfo.headerValue(wrapper: setup.options.wrapper),
            callbackQueue: captureQueue
        )
        let now = deps.now
        let lifecycle = deps.lifecycle
        let capture = BehaviorCapture(environment: BehaviorCapture.Environment(
            queue: captureQueue,
            api: api,
            sessionToken: { [weak self] in
                guard let token = self?.currentToken, token.isUsable(at: now()) else { return nil }
                return token.token
            },
            refreshToken: { [weak self] completion in
                guard let self else { return completion(nil) }
                self.queue.async { [weak self] in
                    self?.requestRefresh { [weak self] ok in completion(ok ? self?.token?.token : nil) }
                }
            },
            optionWait: setup.options.captureConsent == .wait,
            beginBackgroundTask: { name in lifecycle.beginBackgroundTask(name: name) },
            startsEngine: deps.behaviorStartsEngine
        ))
        capture.setTraits(deps.storage.identity?.traits)
        if let captureConsent { capture.setConsent(captureConsent) }
        if let screenName { capture.screenNamed(screenName) }
        return capture
    }

    /// For tests.
    var behaviorForTests: BehaviorCapture? { queue.sync { behavior } }

    /// True when no persisted cooldown holds the SDK back any more.
    private var disabledCooldownOver: Bool {
        guard let until = deps.storage.disabledUntil else { return true }
        return until <= now
    }

    private func applyDisabled(recheckAfterSeconds: Double) {
        let seconds = min(max(recheckAfterSeconds, 60), 7 * 86400)
        deps.storage.disabledUntil = now.addingTimeInterval(seconds)
        goSilent()
    }

    /// Org flag off or channel paused: no requests, no UI.
    private func goSilent() {
        if !serverDisabled { Log.debug("Reos is turned off for this app") }
        serverDisabled = true
        setToken(nil)
        behavior?.shutDown()
        // The session after the cooldown starts a new chain of tokens.
        refusedToken = nil
        dropQueuedEvents()
        DispatchQueue.main.async {
            self.coordinator.setServerShake(false)
            self.coordinator.closeAll(.host)
        }
    }

    private func logWarnings(_ warnings: [String]) {
        if warnings.contains("user_hash_invalid") {
            Log.once("user_hash_invalid", .warning, "userHash did not verify; the user is treated as unverified")
        }
        if warnings.contains("sdk_deprecated") {
            Log.once("sdk_deprecated", .warning, "this Reos SDK version is deprecated; please update")
        }
        if warnings.contains("traits_truncated") {
            Log.debug("some traits were dropped by the server")
        }
    }

    /// Client behaviour for errors that are not retried here.
    private func handleFailure(_ failure: APIFailure, during call: String) {
        switch (failure.status, failure.code) {
        case (401, "invalid_key"):
            stop("the publishable key was refused; Reos is off for this launch", level: .warning)
        case (426, _):
            stop("this Reos SDK version is no longer supported; please update", level: .warning)
        case (403, "disabled"):
            // Mid-session: no recheck time comes with it; use init's.
            applyDisabled(recheckAfterSeconds: InitResponse.defaultRecheckSeconds)
        case (429, _):
            Log.debug("\(call): rate limited")
        case (nil, _):
            if failure != .cancelled { Log.debug("\(call): failed (\(failure))") }
        default:
            Log.debug("\(call): failed with \(failure.status ?? 0) \(failure.code ?? "")")
        }
    }

    private func setToken(_ new: TokenSnapshot?) {
        var snapshot = new
        if let new { snapshot?.arrivedInsideMargin = new.expiresAt.timeIntervalSince(now) <= Self.tokenRefreshMargin }
        token = snapshot
        tokenMirror.write { $0 = snapshot }
        guard let snapshot else { return }
        DispatchQueue.main.async { self.coordinator.tokenChanged(snapshot) }
        if !events.isEmpty { scheduleFlush(after: 0) }
    }

    private var hasUsableToken: Bool {
        token?.isUsable(at: now) ?? false
    }

    /// Usable, and no refresh due ahead of time.
    private var hasFreshToken: Bool {
        guard let token else { return false }
        return token.isUsable(at: now) && !token.needsRefreshAhead(at: now)
    }

    /// Inside an identity-queue operation: refreshes inline when the token has
    /// less than the margin left.
    private func withFreshToken(generation gen: Int, _ body: @escaping (Bool) -> Void) {
        if hasFreshToken { return body(true) }
        performInit(.refresh, generation: gen, attempt: 0, completion: body)
    }

    /// Queues one refresh `init`; callers arriving while it waits share it.
    /// `recheck` lets it run while disabled once the cooldown is over.
    private func requestRefresh(recheck: Bool = false, completion: ((Bool) -> Void)? = nil) {
        guard setup != nil, !stopped, !serverDisabled || (recheck && disabledCooldownOver) else {
            completion?(false)
            return
        }
        if let completion { refreshWaiters.append(completion) }
        guard refreshPending == nil else { return }
        refreshCounter += 1
        let id = refreshCounter
        refreshPending = id
        enqueueInit(.refresh) { [weak self] ok in
            guard let self, self.refreshPending == id else { return }
            self.finishRefresh(ok)
        }
    }

    private func finishRefresh(_ ok: Bool) {
        refreshPending = nil
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        waiters.forEach { $0(ok) }
    }

    /// For the page's `getToken({forceRefresh})`. Completion on the main thread.
    func refreshTokenForPage(completion: @escaping (TokenSnapshot?) -> Void) {
        queue.async {
            self.requestRefresh { [weak self] ok in
                let snapshot = ok ? self?.token : nil
                DispatchQueue.main.async { completion(snapshot) }
            }
        }
    }

    // MARK: - identify

    private func identifyOnQueue(userId: String, traits: Props, userHash: String?) {
        guard !stopped else { return }
        let given = traits.isEmpty ? nil : Validation.sanitize(traits, limits: .traits)
        let previous = deps.storage.identity
        // Traits replace the stored set when given; otherwise the server keeps
        // what it has for this user.
        let kept = given ?? (previous?.userId == userId ? previous?.traits : nil)
        let identity = StoredIdentity(userId: userId, userHash: userHash, traits: kept)
        deps.storage.identity = identity
        behavior?.setTraits(kept)
        if previous?.userId != userId { behavior?.identified() }
        // Before configure, or while disabled: stored; the next init carries it.
        guard setup != nil else { return }
        let gen = generation
        let body = IdentifyRequest(userId: userId, userHash: userHash, traits: given)
        ops.enqueue { [weak self] done in
            guard let self else { return done() }
            self.performIdentify(identity, body: body, generation: gen, attempt: 0, done: done)
        }
    }

    private func performIdentify(_ identity: StoredIdentity, body: IdentifyRequest, generation gen: Int, attempt: Int, done: @escaping () -> Void) {
        guard gen == generation, !stopped, !serverDisabled, let setup else { return done() }
        // Compared when it runs, not when queued.
        if sentIdentity == identity { return done() }
        // No session yet (init failed or pending): the next init carries it.
        guard token != nil else { return done() }
        withFreshToken(generation: gen) { [weak self] fresh in
            guard let self else { return done() }
            guard fresh, gen == self.generation, let token = self.token else {
                self.sentIdentity = nil
                return done()
            }
            let handle = setup.api.post("identify", bearer: token.token, body: body, as: IdentifyResponse.self) { [weak self] result in
                guard let self else { return done() }
                guard gen == self.generation, !self.stopped else { return done() }
                switch result {
                case let .success(response):
                    self.refusedToken = nil
                    self.sentIdentity = identity
                    self.logWarnings(response.warnings)
                    self.setToken(TokenSnapshot(token: response.token, expiresAt: response.tokenExpiresAt))
                    done()
                case let .failure(failure):
                    // The server may have applied it: the next identify sends again.
                    self.sentIdentity = nil
                    // No refresh can replace the token meanwhile (same queue),
                    // but a 403 `disabled` elsewhere may have dropped it; the
                    // refusal then records nothing (`refusalOfReplacement`).
                    let tokenError = failure.status == 401 && (failure.code == "token_expired" || failure.code == "invalid_token")
                    if failure.status == 401, failure.code == "invalid_token", self.refusalOfReplacement(token.token) { return done() }
                    if attempt == 0, tokenError {
                        self.performInit(.refresh, generation: gen, attempt: 0) { ok in
                            // A reset in between cancelled it: not a refusal.
                            guard gen == self.generation else { return done() }
                            if !ok, failure.code == "invalid_token" { self.refreshAfterInvalidTokenFailed() }
                            guard ok else { return done() }
                            // The refresh init carried the stored identity. If a
                            // later identify replaced it, that one is what the server
                            // now has, and its own queued operation finds it sent:
                            // re-sending this older one would undo it.
                            guard self.deps.storage.identity == identity else { return done() }
                            self.performIdentify(identity, body: body, generation: gen, attempt: 1, done: done)
                        }
                        return
                    }
                    self.handleFailure(failure, during: "identify")
                    done()
                }
            }
            self.ops.track(handle)
        }
    }

    /// Records a 401 `invalid_token` for `used`, the current token.
    /// Overlapping refusals of one token count once. True, and Reos off for
    /// the process, when the refused token is the replacement a refresh
    /// issued after an earlier refusal, with no success in between.
    private func refusalOfReplacement(_ used: String) -> Bool {
        // Only a refusal of the current token says anything about it; with
        // none (silent) or another one, there is nothing to record.
        guard used == token?.token else { return false }
        if let refused = refusedToken, refused != used {
            stop("the session was refused twice; Reos is off for this launch", level: .warning)
            return true
        }
        refusedToken = used
        return false
    }

    /// For a token-bearing call refused with 401 `token_expired` or
    /// `invalid_token` for `used`: one shared refresh, then `retry` once with
    /// the new token. A token a refresh already replaced just retries.
    private func recoverToken(after failure: APIFailure, used: String, generation gen: Int, retried: Bool, retry: @escaping () -> Void) {
        let invalid = failure.code == "invalid_token"
        if used != token?.token {
            if !retried { retry() }
            return
        }
        if invalid, refusalOfReplacement(used) { return }
        guard !retried else { return }
        requestRefresh { [weak self] ok in
            // A reset in between released this waiter: not a refusal.
            guard let self, gen == self.generation else { return }
            if !ok, invalid { self.refreshAfterInvalidTokenFailed() }
            guard ok else { return }
            retry()
        }
    }

    /// The refresh after an `invalid_token` did not succeed. Off for the
    /// process only when the server refused it (401 or 403); anything else
    /// (network, 5xx, 429, a malformed reply, a cancel) just drops the call,
    /// and the next flush or foreground tries again. A disabled channel is
    /// already silent.
    private func refreshAfterInvalidTokenFailed() {
        guard !stopped, !serverDisabled else { return }
        guard let failure = lastInitFailure, let status = failure.status, status == 401 || status == 403 else {
            Log.debug("refresh after invalid_token failed (\(lastInitFailure.map { "\($0)" } ?? "no answer")); dropping the call")
            return
        }
        stop("the session was refused twice; Reos is off for this launch", level: .warning)
    }

    // MARK: - reset

    private func resetOnQueue() {
        // Acts at once, never queued. Capture discards what it holds
        // and starts again from the new device's init.
        behavior?.reset()
        behavior?.setTraits(nil)
        generation += 1
        ops.cancelAll()
        // The cancelled refresh never completes: release its waiters (each
        // rechecks the generation and gives up).
        finishRefresh(false)
        setToken(nil)
        dropQueuedEvents()
        // Retry-After and a pending invalid_token were for the old device.
        rateLimitedUntil = nil
        refusedToken = nil
        deps.storage.identity = nil
        sentIdentity = nil
        deps.storage.rotateDeviceId()
        let origin = setup?.origin
        DispatchQueue.main.async {
            self.coordinator.closeAll(.host)
            if let origin { WebsiteData.clear(for: origin) }
        }
        guard setup != nil, !stopped, !serverDisabled, launchInit == .started else {
            // The cancelled operations may include the launch init, and no
            // init replaces it: nothing is left to wait for.
            if launchInit == .started { finishLaunchInit() }
            return
        }
        // The cancelled operations may include the launch init: this one
        // settles what callers wait on in its place.
        enqueueInit(.refresh) { [weak self] _ in self?.finishLaunchInit() }
    }

    // MARK: - track

    private func enqueueEvent(_ name: String, properties: Props, reserved: Bool = false) {
        guard setup != nil else {
            Log.debug("track ignored: call Reos.configure first")
            return
        }
        guard !stopped, !serverDisabled else { return }
        // A replay rule may start on any app event, listed or not.
        if !reserved { behavior?.tracked(name) }
        if let list = trackEvents, !Self.isListed(name, in: list) {
            if !reserved { Log.debug("not sent: no in-app study uses the event \(name)") }
            return
        }
        let props = properties.isEmpty ? nil : Validation.sanitize(properties, limits: .eventProperties)
        let event = TrackEvent(id: UUID().uuidString.lowercased(), name: name, properties: props, timestamp: WireDate.format(now))
        events.append(PendingEvent(event: event, generation: generation))
        if events.count > Self.maxQueuedEvents { events.removeFirst(events.count - Self.maxQueuedEvents) }
        if events.count >= Self.flushAtCount {
            flush()
        } else if flushTimer == nil {
            scheduleFlush(after: deps.timing.flushDelay)
        }
    }

    static func isListed(_ name: String, in list: [String]) -> Bool {
        list.contains("*") || list.contains(name)
    }

    private func dropQueuedEvents() {
        events.removeAll()
        flushTimer?.cancel()
        flushTimer = nil
    }

    private func scheduleFlush(after delay: TimeInterval) {
        flushTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            self?.flushTimer = nil
            self?.flush()
        }
        flushTimer = timer
        queue.asyncAfter(deadline: .now() + delay, execute: timer)
    }

    /// Sends up to 50 queued events. Events wait while there is no token or
    /// no event list yet; an expiring token is refreshed in the background.
    private func flush(completion: (() -> Void)? = nil) {
        flushTimer?.cancel()
        flushTimer = nil
        guard let setup, !stopped, !serverDisabled, !flushInFlight, !events.isEmpty, let list = trackEvents else {
            completion?()
            return
        }
        events.removeAll { !Self.isListed($0.event.name, in: list) || $0.generation != generation }
        guard !events.isEmpty else {
            completion?()
            return
        }
        if let until = rateLimitedUntil, until > now {
            scheduleFlush(after: until.timeIntervalSince(now))
            completion?()
            return
        }
        guard hasUsableToken, let token else {
            requestRefresh()
            completion?()
            return
        }
        if token.needsRefreshAhead(at: now) { requestRefresh() }

        let batch = Array(events.prefix(Self.maxBatch))
        events.removeFirst(batch.count)
        send(batch, token: token, setup: setup, retried: false, completion: completion)
    }

    private func send(_ batch: [PendingEvent], token: TokenSnapshot, setup: Setup, retried: Bool, completion: (() -> Void)?) {
        let gen = generation
        flushInFlight = true
        setup.api.post("track", bearer: token.token, body: TrackRequest(events: batch.map(\.event)), as: TrackResponse.self) { [weak self] result in
            guard let self else { return }
            self.flushInFlight = false
            defer {
                if !self.events.isEmpty, self.flushTimer == nil { self.scheduleFlush(after: self.deps.timing.flushDelay) }
                completion?()
            }
            // A reply to an older identity presents nothing.
            guard gen == self.generation, !self.stopped else { return }
            switch result {
            case let .success(response):
                self.refusedToken = nil
                if let list = response.trackEvents { self.trackEvents = list }
                if let present = response.present { self.handlePresent(present, generation: gen) }
            case let .failure(failure):
                switch (failure.status, failure.code) {
                case (401, "token_expired"), (401, "invalid_token"):
                    self.recoverToken(after: failure, used: token.token, generation: gen, retried: retried) { [weak self] in
                        guard let self, let token = self.token, let setup = self.setup else { return }
                        self.send(batch, token: token, setup: setup, retried: true, completion: nil)
                    }
                case (429, _):
                    // Drop the batch; wait out Retry-After before the next.
                    self.rateLimitedUntil = self.now.addingTimeInterval(failure.retryAfterValue ?? 60)
                default:
                    self.handleFailure(failure, during: "track")
                }
            }
        }
    }

    // MARK: - Presents

    private func handlePresent(_ present: PresentInstruction, generation gen: Int) {
        guard let setup else { return }
        guard let url = URL(string: present.url), setup.origin.contains(url),
              let presentation = Presentation(rawValue: present.presentation),
              let expiresAt = WireDate.parse(present.expiresAt)
        else {
            Log.debug("present dropped: unsupported instruction")
            acknowledge(present.id, .dropped, reason: .unsupported, generation: gen)
            return
        }
        guard expiresAt > now else {
            acknowledge(present.id, .dropped, reason: .expired, generation: gen)
            return
        }
        let delay = Double(min(max(present.delayMs, 0), 10000)) / 1000
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, gen == self.generation, !self.stopped, !self.serverDisabled else { return }
            guard expiresAt > self.now else {
                return self.acknowledge(present.id, .dropped, reason: .expired, generation: gen)
            }
            guard !self.arePromptsPaused else {
                return self.acknowledge(present.id, .dropped, reason: .hostVetoed, generation: gen)
            }
            DispatchQueue.main.async {
                self.coordinator.presentPrompt(id: present.id, url: url, style: PresentationStyle(presentation), generation: gen)
            }
        }
    }

    /// `POST /present/ack`. Fire and forget, with the one refresh and one
    /// retry on a token error; skipped once the identity changed.
    func acknowledge(_ id: String, _ status: AckStatus, reason: AckReason?, durationMs: Int? = nil, generation gen: Int) {
        let body = PresentAckRequest(id: id, status: status, reason: reason, durationMs: durationMs)
        queue.async { self.sendAck(body, generation: gen, retried: false) }
    }

    private func sendAck(_ body: PresentAckRequest, generation gen: Int, retried: Bool) {
        guard gen == generation, let setup, !stopped, !serverDisabled, let token else { return }
        setup.api.post("present/ack", bearer: token.token, body: body, as: IgnoredResponse.self) { [weak self] result in
            guard let self, gen == self.generation, !self.stopped else { return }
            switch result {
            case .success:
                self.refusedToken = nil
            case let .failure(failure) where failure.status == 401 && (failure.code == "token_expired" || failure.code == "invalid_token"):
                self.recoverToken(after: failure, used: token.token, generation: gen, retried: retried) { [weak self] in
                    self?.sendAck(body, generation: gen, retried: true)
                }
            case let .failure(failure):
                self.handleFailure(failure, during: "present/ack")
            }
        }
    }

    /// The generation the coordinator stamps on a presentation.
    func currentGeneration(_ body: @escaping (Int) -> Void) {
        queue.async { body(self.generation) }
    }

    // MARK: - Feedback

    private func showFeedbackOnQueue(source: LaunchSource) {
        guard setup != nil else {
            Log.debug("showFeedback ignored: call Reos.configure first")
            return
        }
        guard !stopped else { return }
        guard launchInitFinished else {
            // Before init finished: wait up to 10 s.
            var fired = false
            let proceed = { [weak self] in
                guard let self, !fired else { return }
                fired = true
                self.presentFeedbackIfAvailable(source: source)
            }
            initWaiters.append(proceed)
            queue.asyncAfter(deadline: .now() + deps.timing.feedbackInitWait, execute: proceed)
            return
        }
        presentFeedbackIfAvailable(source: source)
    }

    private func presentFeedbackIfAvailable(source: LaunchSource, refreshed: Bool = false) {
        guard let setup, !stopped else { return }
        // No session yet (every init failed), or a disabled channel whose
        // cooldown is over: nothing says where feedback lives, so one init
        // first, then try once more.
        let needsSession = serverDisabled ? disabledCooldownOver : lastInitAt == nil
        if needsSession, !refreshed {
            let gen = generation
            requestRefresh(recheck: true) { [weak self] _ in
                guard let self, gen == self.generation else { return }
                self.presentFeedbackIfAvailable(source: source, refreshed: true)
            }
            return
        }
        guard !serverDisabled else {
            Log.debug("showFeedback: Reos is off for this app")
            return
        }
        guard let feedback, feedback.enabled else {
            Log.debug("showFeedback: feedback is off for this app")
            return
        }
        guard feedback.minBridge <= SDKInfo.bridgeVersion else {
            Log.debug("showFeedback: this SDK is too old for the feedback page; please update")
            return
        }
        guard let url = URL(string: feedback.url), setup.origin.contains(url) else {
            Log.debug("showFeedback: the feedback page is not on the Reos origin")
            return
        }
        // The sheet opens at once either way (the user asked for it); with a
        // token near its end the refresh runs meanwhile, and the page's
        // `hello` waits for it if the token already expired.
        if !hasFreshToken { requestRefresh() }
        let style = PresentationStyle(Presentation(rawValue: feedback.presentation) ?? .sheet)
        let gen = generation
        DispatchQueue.main.async {
            self.coordinator.presentFeedback(url: url, style: style, source: source, generation: gen)
        }
    }

    // MARK: - Off for the process

    private func stop(_ reason: String, level: ReosLogLevel) {
        guard !stopped else { return }
        stopped = true
        Log.once("stopped", level, "Reos: \(reason)")
        behavior?.shutDown()
        generation += 1
        ops.cancelAll()
        setToken(nil)
        dropQueuedEvents()
        DispatchQueue.main.async {
            self.coordinator.setServerShake(false)
            self.coordinator.closeAll(.host)
        }
    }

    // MARK: - Test support

    /// A snapshot for tests. Never call it on the core queue.
    var debugState: (stopped: Bool, serverDisabled: Bool, token: String?, trackEvents: [String]?, queuedEvents: Int, sentUserId: String?, launchSettled: Bool) {
        queue.sync { (stopped, serverDisabled, token?.token, trackEvents, events.count, sentIdentity?.userId, launchInitFinished) }
    }
}

extension APIFailure {
    var retryAfterValue: TimeInterval? {
        if case let .http(_, _, retryAfter) = self { return retryAfter }
        return nil
    }
}

extension PresentationStyle {
    init(_ presentation: Presentation) {
        switch presentation {
        case .sheet: self = .sheet
        case .fullscreen: self = .fullscreen
        case .overlay: self = .overlay
        }
    }
}

enum WebsiteData {
    /// Clears our origin's cookies and storage (`reset()`). Main thread.
    static func clear(for origin: EnvironmentOrigin) {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { records in
            let ours = records.filter { isOurs(recordName: $0.displayName, host: origin.host) }
            guard !ours.isEmpty else { return }
            store.removeData(ofTypes: types, for: ours) {}
        }
    }

    /// Whether a website-data record (named by its registrable domain, or
    /// the host itself for localhost and IP addresses) holds our origin's
    /// data: the host itself or a parent domain, never a look-alike or a
    /// bare top-level domain.
    static func isOurs(recordName: String, host: String) -> Bool {
        let name = recordName.lowercased()
        let host = host.lowercased()
        if name == host { return true }
        let isAddress = host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
        guard !isAddress, name.contains("."), !name.hasPrefix(".") else { return false }
        return host.hasSuffix("." + name)
    }
}
