import UIKit

/// Session replay and heatmap capture. Created by `ReosCore` only when an `init` answer carries a
/// `capture` section, so an app whose channel has none (flag off, test key,
/// no live rule or heatmap, not picked) runs none of this.
///
/// State lives on one serial queue; the main-thread work (drawing frames,
/// watching touches and screens) is `CaptureEngine`. Capture runs while the
/// latest `init` has a section and consent allows it: with the channel's
/// `waitForConsent` or the app's `captureConsent: .wait`, until
/// `Reos.setConsent(capture: true)`; `setConsent(capture: false)` stops it
/// and discards what it has, whatever the channel says.
final class BehaviorCapture {
    struct Environment {
        /// Every state change and every API answer runs here.
        var queue: DispatchQueue
        var api: BehaviorAPI
        /// The current session token (any thread).
        var sessionToken: () -> String?
        /// One refresh `init`, then the new token or nil. Completion on any queue.
        var refreshToken: (@escaping (String?) -> Void) -> Void
        /// The app asked to wait for consent (`ReosOptions.captureConsent`).
        var optionWait: Bool
        var beginBackgroundTask: (String) -> () -> Void
        var random: () -> Double = { Double.random(in: 0 ..< 1) }
        var uuid: () -> String = { UUID().uuidString.lowercased() }
        var now: () -> Int64 = CaptureClock.now
        var retryDelays: [TimeInterval] = [2, 4]
        var finishDelays: [TimeInterval] = [2, 4, 8, 16, 32]
        /// Tests drive the engine's inputs themselves.
        var startsEngine = true
    }

    let queue: DispatchQueue
    private let env: Environment

    // Queue-confined.
    private var section: CaptureSection?
    private var consent: Bool?
    private var traits: Props = [:]
    private var replay: ReplayRecorder?
    private var retiring: [ReplayRecorder] = []
    private var heatmaps: HeatmapCollector?
    private var detector: SignalDetector<HeatmapCollector.TapRef?>!
    private var running = false
    private var off = false
    private var screen: (name: String, key: String)?
    private var viewport: (w: Double, h: Double)?
    private var backdropTries: [String: Int] = [:]
    private var backdropsOff = false
    private var backgroundedAt: Int64?
    private var endBackgroundTask: (() -> Void)?
    /// Fired rules and refusals of this app session, across recorders.
    private var replaySession = ReplaySession()
    /// What the engine draws and reports under: moves when masking
    /// changes, capture stops, or what was captured is discarded, so a
    /// frame drawn (or a label read) before that is never taken after it.
    private(set) var generation = 0
    private var policy: Policy?

    private struct Policy: Equatable {
        let masking: MaskingConfig
        let backdropMasking: MaskingConfig?
    }

    // Main thread.
    private var engine: CaptureEngine?

    /// A new app session starts when the app comes back after this long.
    static let sessionGapMs: Int64 = 30 * 60_000

    init(environment: Environment) {
        env = environment
        queue = environment.queue
        detector = SignalDetector { [weak self] hit in self?.signal(hit) }
    }

    // MARK: - From the core (any thread)

    /// The `capture` section of the latest `init`, or nil when it had none.
    func apply(_ new: CaptureSection?) {
        queue.async { self.applyOnQueue(new) }
    }

    func setConsent(_ granted: Bool) {
        queue.async {
            let withdrawn = !granted && self.consent != false
            self.consent = granted
            if withdrawn { self.discardAll() }
            self.update()
        }
    }

    /// `Reos.reset()`: a clip in flight is discarded, nothing is kept;
    /// capture starts again from the next `init` (the new device's), with
    /// new recorders and a new app session: the old device's refusals and
    /// fired rules are not the new one's.
    func reset() {
        queue.async {
            self.discardAll()
            self.replay.map(self.retire)
            self.replay = nil
            self.heatmaps = nil
            self.replaySession = ReplaySession()
            self.section = nil
            self.update()
        }
    }

    /// The server or the SDK turned itself off: stop, no `finish`.
    func shutDown() {
        queue.async { self.disable() }
    }

    func setTraits(_ new: Props?) {
        queue.async { self.traits = new ?? [:] }
    }

    func identified() {
        queue.async {
            guard self.running else { return }
            self.replay?.add(.identify(ts: self.env.now()))
        }
    }

    func tracked(_ name: String) {
        queue.async {
            guard self.running else { return }
            self.replay?.tracked(name, ts: self.env.now())
        }
    }

    /// Any thread: `Reos.screen(name)`, already bound to its controller.
    /// Through the queue, so it is ordered against `update()`: a start that
    /// read an older claim hands it to the engine before this one does.
    func screenNamed(_ claim: ScreenClaim) {
        queue.async {
            self.pendingScreenName = claim
            DispatchQueue.main.async { self.engine?.setScreenName(claim) }
        }
    }

    /// Kept so an engine started later still knows the app's screen name
    /// (it names only the controller it was given for).
    private var pendingScreenName: ScreenClaim?

    // MARK: - State

    /// Capture is on and consent allows it (queue).
    private var capturing: Bool { !off && section != nil && !holding }

    private var holding: Bool {
        if consent == false { return true }
        guard let section else { return true }
        let wait = section.waitForConsent || env.optionWait
        return wait && consent != true
    }

    private func applyOnQueue(_ new: CaptureSection?) {
        off = false
        guard let new else {
            // Capture gone from init (flag off, capped, rules ended).
            replay.map(retire)
            replay = nil
            heatmaps?.close(at: env.now(), traits: traits)
            heatmaps = nil
            section = nil
            return update()
        }
        section = new
        if let config = new.config.replay {
            if let current = replay, current.canTake(config) {
                current.replaceRules(config)
            } else {
                replay.map(retire)
                replay = makeRecorder(config)
            }
        } else {
            replay.map(retire)
            replay = nil
        }
        if let config = new.config.heatmap {
            if let current = heatmaps, !current.stopped {
                current.replaceConfig(config)
            } else {
                heatmaps = makeCollector(config)
                // A new collector opens its visit at the next screen change.
                if let screen, running { heatmaps?.screen(key: screen.key, ts: env.now(), viewport: viewport, traits: traits) }
            }
        } else {
            heatmaps?.close(at: env.now(), traits: traits)
            heatmaps = nil
        }
        backdropsOff = false
        update()
    }

    private func makeRecorder(_ config: ReplayConfig) -> ReplayRecorder {
        let recorder = ReplayRecorder(config: config, env: ReplayRecorder.Environment(
            api: env.api,
            queue: queue,
            sessionToken: env.sessionToken,
            refreshToken: refreshOnQueue,
            disabled: { [weak self] in self?.disable() },
            phaseChanged: { [weak self] in self?.update() },
            mayStart: { [weak self] in self?.capturing ?? false },
            session: replaySession,
            now: env.now,
            retryDelays: env.retryDelays,
            finishDelays: env.finishDelays
        ))
        if let viewport { recorder.add(.viewport(ts: env.now(), w: viewport.w, h: viewport.h)) }
        if let screen { recorder.screenChanged(name: screen.name, key: screen.key, ts: env.now()) }
        return recorder
    }

    private func makeCollector(_ config: HeatmapConfig) -> HeatmapCollector {
        HeatmapCollector(config: config, env: HeatmapCollector.Environment(
            api: env.api,
            sessionToken: env.sessionToken,
            refreshToken: refreshOnQueue,
            disabled: { [weak self] in self?.disable() },
            random: env.random,
            uuid: env.uuid
        ))
    }

    private func refreshOnQueue(_ completion: @escaping (String?) -> Void) {
        env.refreshToken { [weak self] token in self?.queue.async { completion(token) } }
    }

    /// Lets a replaced recorder finish its clip on its own.
    private func retire(_ recorder: ReplayRecorder) {
        recorder.retire()
        if recorder.isBusy { retiring.append(recorder) }
    }

    private func discardAll() {
        replay?.discard()
        retiring.forEach { $0.discard() }
        heatmaps?.discard()
        // Pending taps (a dead-click window still open) go with the rest.
        detector = SignalDetector { [weak self] hit in self?.signal(hit) }
        generation += 1
    }

    private func disable() {
        off = true
        replay?.halt()
        retiring.forEach { $0.halt() }
        retiring.removeAll()
        replay = nil
        heatmaps?.stop()
        heatmaps = nil
        section = nil
        update()
    }

    /// Starts, updates or stops the engine to match the state.
    private func update() {
        retiring.removeAll { !$0.isBusy }
        let active = capturing && (replay != nil || heatmaps != nil)
        var settings = EngineSettings()
        if active {
            if let replay, replay.wantsFrames { settings.frames = replay.config.frames }
            settings.masking = replay?.config.masking ?? section?.config.heatmap?.snapshot?.masking ?? .default
            if !backdropsOff, let heatmap = section?.config.heatmap, let snapshot = heatmap.snapshot,
               let rule = heatmap.heatmaps.first(where: { $0.id == snapshot.heatmapId })?.url
            {
                settings.backdrop = .init(rule: rule, device: snapshot.device, masking: snapshot.masking)
            }
        }
        let newPolicy = active ? Policy(masking: settings.masking, backdropMasking: settings.backdrop?.masking) : nil
        if newPolicy == nil || newPolicy != policy { generation += 1 }
        policy = newPolicy
        settings.generation = generation
        let wasRunning = running
        running = active
        if !active, wasRunning {
            heatmaps?.close(at: env.now(), traits: traits)
            // What was seen before the stop is not evidence after it: the
            // engine reports the screen again when it restarts, and a tap
            // whose dead-click window was open is never settled.
            screen = nil
            replay?.forgetScreen()
            retiring.forEach { $0.forgetScreen() }
            detector = SignalDetector { [weak self] hit in self?.signal(hit) }
        }
        guard env.startsEngine else { return }
        let screenName = pendingScreenName
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if active {
                let engine = self.engine ?? CaptureEngine { [weak self] input, generation in self?.receive(input, generation: generation) }
                engine.onBackground = { [weak self] in self?.beginBackgroundOnMain() }
                self.engine = engine
                engine.update(settings)
                if !engine.running {
                    if let screenName { engine.setScreenName(screenName) }
                    engine.start()
                }
            } else {
                self.engine?.stop()
            }
        }
    }

    // MARK: - Inputs (any thread → queue)

    /// `generation`: what the engine drew or read the input under; nil: now.
    func receive(_ input: CaptureInput, generation: Int? = nil) {
        queue.async { self.handle(input, generation: generation ?? self.generation) }
    }

    private func handle(_ input: CaptureInput, generation: Int) {
        guard running else {
            if case let .backdrop(_, key) = input { DispatchQueue.main.async { self.engine?.forgetBackdrop(key) } }
            return
        }
        // From before a masking change, a stop or a discard: a frame or a
        // backdrop goes; an event keeps its moment but not its labels.
        if generation != self.generation, case let .backdrop(_, key) = input {
            // Not uploaded: the screen may be drawn again.
            DispatchQueue.main.async { self.engine?.forgetBackdrop(key) }
        }
        let input = generation == self.generation ? input : input.stale
        guard let input else { return }
        switch input {
        case let .event(event):
            if event.isActivity { detector.activity(event.ts) }
            if case let .viewport(_, w, h) = event { viewport = (w, h) }
            replay?.add(event)
            if case let .appState(ts, background) = event { appState(background: background, ts: ts) }
        case let .screen(name, key, ts):
            detector.activity(ts)
            screen = (name, key)
            replay?.screenChanged(name: name, key: key, ts: ts)
            heatmaps?.screen(key: key, ts: ts, viewport: viewport, traits: traits)
        case let .tap(event, size):
            guard case let .tap(ts, x, y, target, _) = event else { return }
            if viewport == nil { viewport = (Double(size.width), Double(size.height)) }
            replay?.add(event)
            let ref = heatmaps?.tap(ts: ts, x: x, y: y, target: target)
            detector.click(t: ts, x: x, y: y, interactive: target?.interactive == true, ref: ref)
            if target?.interactive == true {
                // Settle the dead-click window once it is over.
                queue.asyncAfter(deadline: .now() + 1.05) { [weak self] in
                    guard let self, self.running else { return }
                    self.detector.tick(self.env.now())
                }
            }
        case let .frame(frame):
            replay?.add(frame)
        case let .backdrop(jpeg, key):
            uploadBackdrop(jpeg, screenKey: key)
        }
    }

    private func signal(_ hit: SignalDetector<HeatmapCollector.TapRef?>.Hit) {
        for ref in hit.signal == .rageClick ? hit.clicks : [hit.click] {
            if let ref { heatmaps?.flag(ref, hit.signal) }
        }
        replay?.signal(hit.signal, ts: hit.t)
    }

    private func appState(background: Bool, ts: Int64) {
        if background {
            backgroundedAt = ts
            detector.end(ts)
            heatmaps?.close(at: ts, traits: traits)
            replay?.background()
        } else {
            if let backgroundedAt, ts - backgroundedAt >= Self.sessionGapMs { replaySession.clear() }
            backgroundedAt = nil
            endBackground()
            if let screen { heatmaps?.screen(key: screen.key, ts: ts, viewport: viewport, traits: traits) }
        }
    }

    /// Main thread, as the app goes to the background (after the engine
    /// reported it): background time for the uploads `appState` started.
    private func beginBackgroundOnMain() {
        let end = env.beginBackgroundTask("ai.reos.sdk.capture")
        queue.async { [weak self] in
            guard let self else { return end() }
            self.endBackground()
            self.endBackgroundTask = end
            // Uploads that outlast this are cut off with the app.
            self.queue.asyncAfter(deadline: .now() + 25) { [weak self] in
                guard let self, self.backgroundedAt != nil else { return }
                self.endBackground()
            }
            self.waitForUploads()
        }
    }

    private func waitForUploads() {
        guard endBackgroundTask != nil else { return }
        let busy = (replay?.isBusy ?? false) || !retiring.filter(\.isBusy).isEmpty || !(heatmaps?.isIdle ?? true)
        if !busy { return endBackground() }
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitForUploads() }
    }

    private func endBackground() {
        let end = endBackgroundTask
        endBackgroundTask = nil
        end?()
    }

    // MARK: - Backdrops

    private func uploadBackdrop(_ jpeg: Data, screenKey: String) {
        guard !backdropsOff, let snapshot = section?.config.heatmap?.snapshot else { return }
        env.api.put(
            "behavior/snapshots",
            bearer: snapshot.ticket,
            body: jpeg,
            headers: BehaviorAPI.screenHeaders(screenKey).merging(["Content-Type": "image/jpeg", "X-Reos-Encoding": "jpeg"]) { $1 }
        ) { [weak self] answer in
            guard let self else { return }
            switch answer {
            case .ok:
                break // stored, or a fresh one is there already
            case .disabled:
                self.disable()
            case .failed, .rateLimited:
                // Taken again on a later visit, at most 3 times.
                let tries = (self.backdropTries[screenKey] ?? 0) + 1
                self.backdropTries[screenKey] = tries
                if tries < 3 { DispatchQueue.main.async { self.engine?.forgetBackdrop(screenKey) } }
            case .refused, .tokenRefused:
                // The heatmap is gone, the ticket expired or the screen is
                // not the heatmap's: no more until the next init's ticket.
                self.backdropsOff = true
                self.update()
            }
        }
    }

    // MARK: - Test support

    /// Never call it on `queue`.
    var debugState: (running: Bool, holding: Bool, replay: String, buffered: Int, heatmapVisits: Bool) {
        queue.sync {
            (running, holding, replay?.debugState.phase ?? "none", replay?.debugState.buffered ?? 0, heatmaps?.hasOpenVisits ?? false)
        }
    }

    var generationForTests: Int { queue.sync { generation } }

    /// Main thread.
    var engineForTests: CaptureEngine? { engine }
}
