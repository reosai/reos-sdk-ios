import CoreMedia
import QuartzCore
import ReplayKit

/// Captured buffers to masked, encoded fragments, for one segment.
///
/// A video frame is paced (30 fps, 15 when hot), copied out of the capture
/// buffer at the encode size, and held until T + 200 ms (plus a little
/// slack), when every main-thread mask sample that can describe it exists.
/// It is then painted with the union of those samples, or over entirely when
/// they cannot be trusted, and only then encoded: nothing unmasked reaches
/// the encoder. Microphone buffers take the same delay so the tracks stay in
/// step.
final class FramePipeline {
    typealias SampleSource = (_ from: CFTimeInterval, _ to: CFTimeInterval) -> [MaskSample]

    private let queue = DispatchQueue(label: "ai.reos.sdk.recording.frames")
    private let encoder: FragmentEncoder
    private let samples: SampleSource
    private let wrapper: (CFTimeInterval) -> WrapperPlan
    private let clock: () -> CFTimeInterval
    private let expectsAudio: Bool
    private let scaler = FrameScaler()
    private let input = Locked(InputState())
    private var timer: DispatchSourceTimer?

    private struct InputState {
        var fps = RecordingConfig.maxFPS
        var nextAccept: CFTimeInterval = -.infinity
        var accepting = true
        var orientation: CGImagePropertyOrientation?
        var firstArrival: CFTimeInterval?
        var sawAudio = false
        var timeBase: TimeBase?
    }

    /// How a buffer's presentation time maps to host time.
    private enum TimeBase { case presentation, arrival }

    // Queue-confined.
    private struct PendingFrame {
        let time: CFTimeInterval
        let frame: ScaledFrame
    }

    private struct PendingAudio {
        let time: CFTimeInterval
        let sample: CMSampleBuffer
    }

    private var pending: [PendingFrame] = []
    private var pendingAudio: [PendingAudio] = []
    private var origin: CFTimeInterval?
    private var finishing: (() -> Void)?
    private var stats = Stats()

    struct Stats: Equatable {
        var framesIn = 0
        var framesEncoded = 0
        var framesMasked = 0
        var framesPaintedWhole = 0
        var framesDropped = 0
    }

    /// The encoder refused to start or failed: the caller stops capture.
    var onFailure: (() -> Void)?

    /// Every encoded fragment, in order (the encoder's delegate queue). Set
    /// before `start`.
    var onFragment: ((Data) -> Void)? {
        get { encoder.onFragment }
        set { encoder.onFragment = newValue }
    }

    init(
        encoder: FragmentEncoder,
        expectsAudio: Bool,
        samples: @escaping SampleSource,
        wrapper: @escaping (CFTimeInterval) -> WrapperPlan = { _ in .rects([]) },
        clock: @escaping () -> CFTimeInterval = CACurrentMediaTime
    ) {
        self.encoder = encoder
        self.expectsAudio = expectsAudio
        self.samples = samples
        self.wrapper = wrapper
        self.clock = clock
    }

    /// Starts the decision timer.
    func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(15), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.drain() }
            self.timer = timer
            timer.resume()
        }
    }

    /// 30 fps normally, 15 when the device is hot.
    func setFrameRate(_ fps: Double) {
        input.write { $0.fps = fps }
    }

    var statistics: Stats { queue.sync { stats } }

    // MARK: - Input (capture thread)

    func ingest(video sample: CMSampleBuffer) {
        let arrival = clock()
        guard let image = CMSampleBufferGetImageBuffer(sample) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let admitted: CFTimeInterval? = input.write { state in
            guard state.accepting else { return nil }
            let base = Self.resolveBase(&state.timeBase, pts: pts, arrival: arrival)
            let time = base == .presentation ? CMTimeGetSeconds(pts) : arrival
            // A running deadline, not a gap since the last frame: from a
            // 60 Hz source a gap rule settles below the target rate.
            guard time >= state.nextAccept else { return nil }
            let interval = 1 / state.fps
            var next = state.nextAccept + interval
            if !next.isFinite || time > next { next = time + interval }
            state.nextAccept = next
            if state.orientation == nil {
                state.orientation = Self.orientation(of: sample)
                state.firstArrival = arrival
            }
            return time
        }
        guard let time = admitted else { return }
        guard let frame = scaler.scale(image) else {
            Log.once("recording.format", .warning, "recording: a captured frame could not be copied; it was dropped")
            queue.async { self.stats.framesDropped += 1 }
            return
        }
        queue.async {
            self.stats.framesIn += 1
            self.pending.append(PendingFrame(time: time, frame: frame))
            if self.pending.count > RecordingConfig.maxPendingFrames {
                self.pending.removeFirst(self.pending.count - RecordingConfig.maxPendingFrames)
                self.stats.framesDropped += 1
            }
        }
    }

    func ingest(audio sample: CMSampleBuffer) {
        let arrival = clock()
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isValid else { return }
        let time: CFTimeInterval? = input.write { state in
            guard state.accepting else { return nil }
            state.sawAudio = true
            let base = Self.resolveBase(&state.timeBase, pts: pts, arrival: arrival)
            return base == .presentation ? CMTimeGetSeconds(pts) : arrival
        }
        guard let time else { return }
        queue.async { self.pendingAudio.append(PendingAudio(time: time, sample: sample)) }
    }

    /// Presentation times on the host clock are used as they are; a source
    /// whose clock is elsewhere is timed by arrival (decided on the first
    /// buffer, so every buffer of a segment shares one base).
    private static func resolveBase(_ base: inout TimeBase?, pts: CMTime, arrival: CFTimeInterval) -> TimeBase {
        if let base { return base }
        let seconds = CMTimeGetSeconds(pts)
        let resolved: TimeBase = pts.isValid && seconds <= arrival + 0.05 && seconds >= arrival - 0.5 ? .presentation : .arrival
        if resolved == .arrival { Log.debug("recording: capture timestamps are not host time; timing frames by arrival") }
        base = resolved
        return resolved
    }

    static func orientation(of sample: CMSampleBuffer) -> CGImagePropertyOrientation {
        guard let raw = CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
              let value = CGImagePropertyOrientation(rawValue: raw.uint32Value)
        else { return .up }
        return value
    }

    // MARK: - Decisions (queue)

    private func drain() {
        let now = clock()
        let delay = RecordingConfig.maskLag + RecordingConfig.decisionSlack
        while let frame = pending.first, frame.time + delay <= now {
            if !encoder.isStarted {
                guard startEncoder(with: frame, now: now) else { break }
            }
            pending.removeFirst()
            encode(frame)
        }
        drainAudio(upTo: now - delay)
        if let done = finishing, pending.isEmpty {
            finishing = nil
            timer?.cancel()
            timer = nil
            drainAudio(upTo: .infinity)
            encoder.finish { done() }
        }
    }

    /// The writer starts at the first frame due, once it is known whether the
    /// microphone delivers (its track is fixed at start). False: not yet.
    private func startEncoder(with frame: PendingFrame, now: CFTimeInterval) -> Bool {
        let state = input.read { ($0.sawAudio, $0.firstArrival, $0.orientation) }
        if expectsAudio, !state.0, let first = state.1, now - first < RecordingConfig.micDiscoveryGrace, finishing == nil {
            return false
        }
        guard let size = scaler.outputSize else { return false }
        let transform = FragmentEncoder.transform(for: state.2 ?? .up)
        guard encoder.start(width: Int(size.width), height: Int(size.height), transform: transform) else {
            pending.removeAll()
            onFailure?()
            return false
        }
        origin = frame.time
        return true
    }

    private func encode(_ item: PendingFrame) {
        guard let origin else { return }
        let frame = item.frame
        let window = samples(item.time - RecordingConfig.maskLead, item.time + RecordingConfig.maskLag)
        var plan = MaskPlanner.plan(frameTime: item.time, samples: window, wrapper: wrapper)
        var pixelRects: [CGRect]?
        if case let .rects(rects) = plan {
            if rects.isEmpty {
                pixelRects = []
            } else if let screen = window.last?.screenSize,
                      let mapped = MaskPlanner.pixelRects(rects, screenSize: screen, sourceSize: frame.sourceSize, content: frame.content) {
                pixelRects = mapped
            } else {
                Log.once("recording.geometry", .warning, "recording: frames do not have the screen's shape; they are painted over")
                plan = .wholeFrame(.geometry)
            }
        }
        let painted: Bool
        switch plan {
        case .rects:
            let rects = pixelRects ?? []
            painted = rects.isEmpty || PixelPaint.paint(frame.buffer, format: frame.format, rects: rects)
            if !rects.isEmpty { stats.framesMasked += 1 }
        case .wholeFrame:
            painted = PixelPaint.paint(frame.buffer, format: frame.format, rects: nil)
            stats.framesPaintedWhole += 1
        }
        // A frame whose masks could not be painted is never encoded.
        guard painted else {
            stats.framesDropped += 1
            return
        }
        let time = CMTime(seconds: item.time - origin, preferredTimescale: 90000)
        if encoder.append(pixelBuffer: frame.buffer, at: time) {
            stats.framesEncoded += 1
        } else {
            stats.framesDropped += 1
            // While finishing the stream ends anyway; what was written stays.
            if finishing == nil, encoder.hasFailed { onFailure?() }
        }
    }

    private func drainAudio(upTo limit: CFTimeInterval) {
        while let audio = pendingAudio.first, audio.time <= limit {
            pendingAudio.removeFirst()
            guard let origin, encoder.isStarted else { continue }
            guard let retimed = Self.retimed(audio.sample, to: CMTime(seconds: audio.time - origin, preferredTimescale: 90000)) else { continue }
            encoder.append(audio: retimed)
        }
    }

    /// A shallow copy at a new presentation time (the audio data is shared).
    static func retimed(_ sample: CMSampleBuffer, to time: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &copy
        ) == noErr else { return nil }
        return copy
    }

    // MARK: - Finish

    /// Stops taking input, encodes every frame still waiting (each on its own
    /// schedule, so the mask sampler must run until `completion`), then
    /// finishes the stream. `dropPending`: the waiting frames (at most the
    /// last ~220 ms) are discarded instead, for the background, where the
    /// sampler pauses and the hardware encoder may not run. `completion` on
    /// the pipeline's queue.
    func finish(dropPending: Bool = false, completion: @escaping () -> Void) {
        input.write { $0.accepting = false }
        queue.async {
            if dropPending {
                self.stats.framesDropped += self.pending.count
                self.pending.removeAll()
                self.pendingAudio.removeAll()
            }
            if self.timer == nil {
                self.drainAudio(upTo: .infinity)
                self.encoder.finish(completion: completion)
                return
            }
            // Held by itself until the stream is finished: the recorder may
            // let go of a segment's pipeline as soon as it asked it to finish.
            self.finishing = { [self] in
                completion()
                _ = self
            }
        }
    }
}
