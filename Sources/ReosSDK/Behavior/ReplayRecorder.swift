import Foundation

/// The replay half of capture: the ring buffer before a trigger, the rules, one clip at a
/// time, its chunks and its finish. Confined to `BehaviorCapture.queue`.
///
/// A rule fires at most once per app session. A trigger while a clip is
/// starting or recording leaves its rule free for later. The clip starts at
/// the trigger minus the rule's before-window (what the buffer holds of
/// it), records until the server's `afterSeconds` after the trigger (never
/// past 600 s), and ends early when the app goes to the background
/// (`pagehide`: what is buffered goes at once, then `finish`), on a limit,
/// or on an error. Withdrawn consent and `reset` discard it (`consent`).
/// What lasts an app session across recorders: the rules that fired and a
/// refusal that ends clips for the session. A new app session (30 min in
/// the background) clears it; `reset` starts a new one (a new device).
final class ReplaySession {
    var fired: Set<String> = []
    var blocked = false

    func clear() {
        fired.removeAll()
        blocked = false
    }
}

final class ReplayRecorder {
    struct Environment {
        let api: BehaviorAPI
        let queue: DispatchQueue
        /// The session token now, or nil.
        let sessionToken: () -> String?
        /// A fresh session token from a refresh `init`, or nil.
        let refreshToken: (@escaping (String?) -> Void) -> Void
        /// The server turned capture off (`{ disabled: true }`).
        let disabled: () -> Void
        /// The phase changed (frames wanted or not).
        let phaseChanged: () -> Void
        /// Capture is on and consent allows it now: checked before every
        /// start request, the first and a retry after a token refresh.
        let mayStart: () -> Bool
        /// Fired rules and refusals of this app session, shared by every
        /// recorder of it (a new config builds a new recorder).
        let session: ReplaySession
        let now: () -> Int64
        /// Seconds; tests shorten them.
        var retryDelays: [TimeInterval] = [2, 4]
        var finishDelays: [TimeInterval] = [2, 4, 8, 16, 32]
    }

    enum EndReason: String {
        case window, pagehide, consent, limit, error
    }

    private final class Starting {
        let rule: ReplayRule
        let triggerTs: Int64
        let windowStart: Int64
        let screenName: String
        var endOnGrant: EndReason?

        init(rule: ReplayRule, triggerTs: Int64, windowStart: Int64, screenName: String) {
            self.rule = rule
            self.triggerTs = triggerTs
            self.windowStart = windowStart
            self.screenName = screenName
        }
    }

    private final class Clip {
        let grant: ClipGrant
        let startTs: Int64
        let endAt: Int64
        var frames: [EncodedFrame] = []
        var events: [NativeEvent] = []
        var lastTs: Int64
        var frameCount = 0
        var queue: [ChunkPlanner.Piece] = []
        var nextSeq = 0
        var uploading = false
        var attempts = 0
        var ended: EndReason?
        var finishing = false
        var chunkTimer: DispatchWorkItem?
        var endTimer: DispatchWorkItem?

        init(grant: ClipGrant, startTs: Int64, endAt: Int64) {
            self.grant = grant
            self.startTs = startTs
            self.endAt = endAt
            lastTs = startTs
        }
    }

    private(set) var config: ReplayConfig
    private var env: Environment
    private var buffer: CaptureRingBuffer
    /// The server turned capture off for this recorder (`halt`).
    private var halted = false
    private var starting: Starting?
    private var clip: Clip?
    private(set) var viewport: (w: Double, h: Double)?
    private(set) var screen: (name: String, key: String)?

    init(config: ReplayConfig, env: Environment) {
        self.config = config
        self.env = env
        buffer = CaptureRingBuffer(seconds: config.bufferSeconds, maxBytes: config.frames.bufferBytes)
    }

    /// Frames are drawn while the buffer keeps them or a clip wants them.
    var wantsFrames: Bool {
        buffer.isKeeping || starting != nil || (clip != nil && clip?.ended == nil)
    }

    /// A clip is still being started, uploaded or finished.
    var isBusy: Bool { starting != nil || clip != nil }

    var debugState: (buffered: Int, phase: String, nextSeq: Int) {
        (buffer.frames.count + buffer.events.count, clip != nil ? "recording" : starting != nil ? "starting" : "idle", clip?.nextSeq ?? 0)
    }

    /// Same masking, window and frame settings: new rules and ticket only.
    func canTake(_ new: ReplayConfig) -> Bool {
        new.masking == config.masking && new.bufferSeconds == config.bufferSeconds && new.frames == config.frames
    }

    func replaceRules(_ new: ReplayConfig) {
        config = new
    }

    // MARK: - Inputs

    func add(_ event: NativeEvent) {
        switch event {
        case let .viewport(_, w, h): viewport = (w, h)
        default: break
        }
        if let clip, clip.ended == nil {
            clip.events.append(event)
            clip.lastTs = max(clip.lastTs, event.ts)
        } else {
            buffer.add(event, now: env.now())
        }
    }

    func add(_ frame: EncodedFrame) {
        if let clip, clip.ended == nil {
            clip.frames.append(frame)
            clip.frameCount += 1
            clip.lastTs = max(clip.lastTs, frame.ts)
            if clip.frameCount >= FramesContainer.clipMaxFrames { end(.limit) }
        } else {
            buffer.add(frame, now: env.now())
        }
    }

    func screenChanged(name: String, key: String, ts: Int64) {
        screen = (name, key)
        add(.screen(ts: ts, name: name))
        for rule in config.rules {
            if case let .pageView(url) = rule.trigger, url.matches(ScreenKey.target(key)) {
                trigger(rule, ts: ts, signal: nil)
            }
        }
    }

    func tracked(_ name: String, ts: Int64) {
        for rule in config.rules {
            if case let .event(wanted) = rule.trigger, wanted == name { trigger(rule, ts: ts, signal: nil) }
        }
    }

    func signal(_ signal: BehaviorSignal, ts: Int64) {
        guard let key = screen?.key else { return }
        for rule in config.rules {
            if case let .signal(wanted, url) = rule.trigger, wanted == signal, url?.matches(ScreenKey.target(key)) ?? true {
                trigger(rule, ts: ts, signal: signal)
            }
        }
    }

    /// Capture stopped: no rule fires on a screen from before the stop; the
    /// engine reports the visible one when it starts again.
    func forgetScreen() {
        screen = nil
    }

    /// The app went to the background: a clip ends now (`pagehide`).
    func background() {
        // Never over a discard already asked for (`consent`).
        if let starting, starting.endOnGrant == nil { starting.endOnGrant = .pagehide }
        end(.pagehide)
    }

    /// Consent withdrawn or `reset`: the buffer goes, a clip is discarded.
    func discard() {
        buffer.clear()
        if let starting { starting.endOnGrant = .consent }
        end(.consent)
    }

    /// New masking or window, or capture gone from `init`: a clip in flight
    /// ends with what it has, the buffer goes.
    func retire() {
        buffer.clear()
        if let starting, starting.endOnGrant == nil { starting.endOnGrant = .window }
        end(.window)
    }

    /// The server turned capture off: stop without a `finish`.
    func halt() {
        buffer.clear()
        starting = nil
        if let clip {
            clip.chunkTimer?.cancel()
            clip.endTimer?.cancel()
        }
        clip = nil
        halted = true
    }

    // MARK: - Start

    private func trigger(_ rule: ReplayRule, ts: Int64, signal: BehaviorSignal?) {
        // Attach rules link a survey answer or feedback, which the
        // in-app bridge does not report yet.
        guard rule.kind == .record, !halted, !env.session.blocked, starting == nil, clip == nil,
              !env.session.fired.contains(rule.id), let screen, env.mayStart()
        else { return }
        guard let token = env.sessionToken() else { return }
        env.session.fired.insert(rule.id)
        let windowStart = ts - Int64(rule.beforeSeconds) * 1000
        let pending = Starting(rule: rule, triggerTs: ts, windowStart: windowStart, screenName: screen.name)
        starting = pending
        add(.trigger(ts: ts, ruleId: rule.id, trigger: rule.trigger.wireType))
        env.phaseChanged()
        let body = ClipStartRequest(
            ticket: config.ticket,
            ruleId: rule.id,
            trigger: ClipStartRequest.Trigger(type: rule.trigger.wireType, at: WireDate.format(Date(timeIntervalSince1970: Double(ts) / 1000)), signal: signal?.rawValue),
            pageKey: screen.key
        )
        sendStart(body, pending: pending, token: token, retried: false)
    }

    private func sendStart(_ body: ClipStartRequest, pending: Starting, token: String, retried: Bool) {
        env.api.postJSON("behavior/clips", bearer: token, body: body) { [weak self] answer in
            guard let self, self.starting === pending else { return }
            switch answer {
            case let .ok(object):
                if let grant = ClipGrant.parse(object) {
                    self.begin(grant, pending: pending)
                } else if case let .string(refusal)? = object["refused"] {
                    self.refused(refusal, rule: pending.rule)
                } else {
                    self.startFailed(pending, keepRule: false)
                }
            case .disabled:
                self.starting = nil
                self.env.disabled()
            case .tokenRefused where !retried:
                // Refused, so no clip exists: one that was to end on its
                // grant (consent, background, new config) is not asked for again.
                guard pending.endOnGrant == nil, self.env.mayStart() else { return self.startFailed(pending, keepRule: false) }
                self.env.refreshToken { [weak self] fresh in
                    guard let self, self.starting === pending else { return }
                    guard let fresh, pending.endOnGrant == nil, self.env.mayStart() else { return self.startFailed(pending, keepRule: false) }
                    self.sendStart(body, pending: pending, token: fresh, retried: true)
                }
            case .failed, .rateLimited, .tokenRefused:
                // Not answered: the rule is free for its next trigger.
                self.startFailed(pending, keepRule: false)
            case .refused:
                self.startFailed(pending, keepRule: true)
            }
        }
    }

    private func refused(_ refusal: String, rule: ReplayRule) {
        starting = nil
        switch refusal {
        case "rule_full":
            break // the rule stays fired
        case "disabled":
            env.disabled()
            return
        default:
            // device_limit, capped, unpaid, not_picked: no more clips this session.
            env.session.blocked = true
        }
        env.phaseChanged()
    }

    private func startFailed(_ pending: Starting, keepRule: Bool) {
        if !keepRule { env.session.fired.remove(pending.rule.id) }
        starting = nil
        env.phaseChanged()
    }

    private func begin(_ grant: ClipGrant, pending: Starting) {
        starting = nil
        let taken = buffer.take(from: pending.windowStart)
        let earliest = ([pending.triggerTs] + taken.frames.map(\.ts) + taken.events.map(\.ts)).min() ?? pending.triggerTs
        let startTs = max(pending.windowStart, earliest)
        let endAt = min(pending.triggerTs + Int64(grant.afterSeconds) * 1000, startTs + 600_000)
        let clip = Clip(grant: grant, startTs: startTs, endAt: endAt)
        // A clip opens with the viewport and the screen.
        if let viewport { clip.events.append(.viewport(ts: startTs, w: viewport.w, h: viewport.h)) }
        clip.events.append(.screen(ts: startTs, name: pending.screenName))
        clip.events.append(contentsOf: taken.events.filter { if case .viewport = $0 { return false } else { return true } })
        clip.frames = taken.frames
        clip.frameCount = taken.frames.count
        clip.lastTs = max(startTs, (taken.frames.map(\.ts) + taken.events.map(\.ts)).max() ?? startTs)
        self.clip = clip
        env.phaseChanged()
        if let reason = pending.endOnGrant {
            end(reason)
            return
        }
        scheduleChunk(clip)
        let wait = max(0, Double(endAt - env.now()) / 1000)
        let timer = DispatchWorkItem { [weak self] in self?.end(.window) }
        clip.endTimer = timer
        env.queue.asyncAfter(deadline: .now() + wait, execute: timer)
    }

    // MARK: - Chunks

    private func scheduleChunk(_ clip: Clip) {
        let timer = DispatchWorkItem { [weak self, weak clip] in
            guard let self, let clip, self.clip === clip, clip.ended == nil else { return }
            self.cut(clip)
            self.scheduleChunk(clip)
        }
        clip.chunkTimer = timer
        env.queue.asyncAfter(deadline: .now() + config.frames.chunkSeconds, execute: timer)
    }

    /// Moves what is recorded into upload pieces.
    private func cut(_ clip: Clip) {
        guard !clip.frames.isEmpty || !clip.events.isEmpty else { return pump(clip) }
        let events = clip.events.sorted { $0.ts < $1.ts }
        let pieces = ChunkPlanner.split(frames: clip.frames, events: events, maxBytes: clip.grant.maxChunkBytes)
        clip.frames.removeAll()
        clip.events.removeAll()
        clip.queue.append(contentsOf: pieces)
        pump(clip)
    }

    private func pump(_ clip: Clip) {
        guard !clip.uploading else { return }
        if clip.nextSeq >= clip.grant.maxChunks, !clip.queue.isEmpty {
            clip.queue.removeAll()
            if clip.ended == nil { end(.limit) }
        }
        guard let piece = clip.queue.first else {
            if clip.ended != nil { sendFinish(clip, attempt: 0) }
            return
        }
        let seq = clip.nextSeq
        guard let body = try? FramesContainer.encode(seq: seq, activity: true, frames: piece.frames, events: piece.events) else {
            clip.queue.removeFirst()
            return pump(clip)
        }
        clip.uploading = true
        env.api.put(
            "behavior/clips/\(clip.grant.clipId)/chunks/\(seq)",
            bearer: clip.grant.uploadToken,
            body: body,
            headers: ["Content-Type": FramesContainer.contentType, "X-Reos-Encoding": FramesContainer.encoding]
        ) { [weak self] answer in
            guard let self else { return }
            clip.uploading = false
            // Discarded or failed meanwhile: its queue is gone, only the finish is left.
            guard !clip.queue.isEmpty, clip.ended != .consent, clip.ended != .error else {
                if case .ok = answer { clip.nextSeq += 1 }
                clip.queue.removeAll()
                return self.pump(clip)
            }
            switch answer {
            case .ok:
                clip.queue.removeFirst()
                clip.nextSeq += 1
                clip.attempts = 0
                self.pump(clip)
            case .disabled:
                self.dropClip(clip)
                self.env.disabled()
            case .refused(413, _) where piece.frames.count > 1 || piece.events.count > 1:
                // Fewer frames per chunk.
                let frames = piece.frames
                let events = piece.events
                let halfF = frames.count / 2
                let halfE = events.count / 2
                let first = ChunkPlanner.Piece(frames: Array(frames.prefix(halfF)), events: Array(events.prefix(halfE)))
                let second = ChunkPlanner.Piece(frames: Array(frames.dropFirst(halfF)), events: Array(events.dropFirst(halfE)))
                clip.queue.replaceSubrange(0 ..< 1, with: [first, second].filter { !$0.frames.isEmpty || !$0.events.isEmpty })
                self.pump(clip)
            case .failed, .rateLimited:
                let delays = self.env.retryDelays
                guard clip.attempts < delays.count else { return self.failClip(clip) }
                var delay = delays[clip.attempts]
                if case let .rateLimited(after) = answer { delay = max(delay, after) }
                clip.attempts += 1
                clip.uploading = true
                self.env.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    clip.uploading = false
                    self?.pump(clip)
                }
            case .refused, .tokenRefused:
                // 422 and the rest: the clip ends with the chunks before it.
                self.failClip(clip)
            }
        }
    }

    private func failClip(_ clip: Clip) {
        clip.queue.removeAll()
        clip.frames.removeAll()
        clip.events.removeAll()
        if clip.ended == nil || clip.ended == .window || clip.ended == .pagehide || clip.ended == .limit {
            clip.ended = .error
        }
        clip.chunkTimer?.cancel()
        clip.endTimer?.cancel()
        env.phaseChanged()
        pump(clip)
    }

    // MARK: - End

    private func end(_ reason: EndReason) {
        guard let clip else { return }
        if let ended = clip.ended {
            // A discard overrides an end still uploading.
            guard reason == .consent, ended != .consent else { return }
        }
        clip.ended = reason
        clip.chunkTimer?.cancel()
        clip.endTimer?.cancel()
        env.phaseChanged()
        if reason == .consent || reason == .error {
            clip.queue.removeAll()
            clip.frames.removeAll()
            clip.events.removeAll()
            if !clip.uploading { sendFinish(clip, attempt: 0) }
            return
        }
        cut(clip)
    }

    private func sendFinish(_ clip: Clip, attempt: Int) {
        guard self.clip === clip, !clip.finishing || attempt > 0, let reason = clip.ended else { return }
        clip.finishing = true
        let body = ClipFinishRequest(chunks: clip.nextSeq, durationMs: max(0, clip.lastTs - clip.startTs), endedBy: reason.rawValue)
        env.api.postJSON("behavior/clips/\(clip.grant.clipId)/finish", bearer: clip.grant.uploadToken, body: body) { [weak self] answer in
            guard let self, self.clip === clip else { return }
            // A discard arriving while a plain finish was on its way.
            if clip.ended != reason { return self.sendFinish(clip, attempt: 1) }
            switch answer {
            case .failed, .rateLimited:
                let delays = reason == .consent ? self.env.finishDelays : self.env.retryDelays
                if attempt < delays.count {
                    self.env.queue.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
                        guard let self, self.clip === clip else { return }
                        self.sendFinish(clip, attempt: attempt + 1)
                    }
                    return
                }
                self.dropClip(clip)
            default:
                // Done, or refused: the server's sweep finalizes what it has.
                self.dropClip(clip)
            }
        }
    }

    private func dropClip(_ clip: Clip) {
        clip.chunkTimer?.cancel()
        clip.endTimer?.cancel()
        if self.clip === clip { self.clip = nil }
        env.phaseChanged()
    }
}
