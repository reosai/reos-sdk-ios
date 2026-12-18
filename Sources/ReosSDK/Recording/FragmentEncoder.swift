import AVFoundation
import CoreMedia
import UniformTypeIdentifiers

/// Encodes masked frames and microphone audio into one fragmented-MP4 byte
/// stream (H.264 + AAC), handed out fragment by fragment
/// through `AVAssetWriterDelegate`. `[init][frag 1][frag 2]...` concatenated
/// is the recording, and every prefix of it demuxes, so a killed app leaves a
/// playable recording up to its last landed part.
///
/// Adapted from the Reos recorder app's broadcast extension: the same fMP4
/// profile, zero-based timeline and
/// lock discipline, without the App Group files, pacing or telemetry (the
/// pipeline paces and masks before frames get here), at the SDK's H.264
/// targets instead of HEVC.
///
/// Every call is serialised by `lock`: `AVAssetWriterInput` raises an
/// Objective-C exception, which Swift cannot catch, for an append after
/// `markAsFinished` or while not ready, and that would take the host app down.
final class FragmentEncoder: NSObject, AVAssetWriterDelegate {
    private let lock = NSLock()
    private let includeAudio: Bool
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var finished = false
    private var failed = false
    private var lastVideoTime: CMTime = .invalid
    private var firstVideoTime: CMTime = .invalid

    /// Every fragment, in order, on the writer's delegate queue. The first is
    /// the initialization segment.
    var onFragment: ((Data) -> Void)?

    /// `includeAudio`: the writer gets an AAC track (its inputs are fixed at
    /// start).
    init(includeAudio: Bool) {
        self.includeAudio = includeAudio
        super.init()
    }

    var isStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return writer != nil
    }

    /// The writer failed: what is already out is a valid, shorter recording.
    var hasFailed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failed || writer?.status == .failed
    }

    /// Media seconds written so far.
    var duration: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        guard lastVideoTime.isValid else { return 0 }
        return max(0, CMTimeGetSeconds(lastVideoTime))
    }

    static func videoSettings(width: Int, height: Int) -> [String: Any] {
        [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: RecordingConfig.videoBitrate,
                AVVideoExpectedSourceFrameRateKey: Int(RecordingConfig.maxFPS),
                AVVideoMaxKeyFrameIntervalKey: Int(RecordingConfig.maxFPS * RecordingConfig.keyframeSeconds),
                AVVideoMaxKeyFrameIntervalDurationKey: RecordingConfig.keyframeSeconds,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ]
    }

    static let audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: RecordingConfig.audioSampleRate,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: RecordingConfig.audioBitrate,
    ]

    /// Starts the writer for frames of `width` x `height`, shown rotated by
    /// `transform`. False when the writer refused (the caller stops).
    func start(width: Int, height: Int, transform: CGAffineTransform) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard writer == nil, !finished else { return writer != nil }
        let newWriter = AVAssetWriter(contentType: UTType.mpeg4Movie)
        newWriter.outputFileTypeProfile = .mpeg4AppleHLS
        newWriter.preferredOutputSegmentInterval = CMTime(seconds: RecordingConfig.fragmentSeconds, preferredTimescale: 600)
        // Zero, and every timestamp zero-based: a host-clock origin makes the
        // file read as hours long, and the probed duration drives billing.
        newWriter.initialSegmentStartTime = .zero
        newWriter.shouldOptimizeForNetworkUse = false
        newWriter.delegate = self

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: Self.videoSettings(width: width, height: height))
        video.expectsMediaDataInRealTime = true
        video.transform = transform
        guard newWriter.canAdd(video) else { return fail("cannot add a \(width)x\(height) video track") }
        newWriter.add(video)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)

        var audio: AVAssetWriterInput?
        if includeAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.audioSettings)
            input.expectsMediaDataInRealTime = true
            if newWriter.canAdd(input) {
                newWriter.add(input)
                audio = input
            }
        }
        guard newWriter.startWriting() else {
            return fail("the writer did not start: \(newWriter.error?.localizedDescription ?? "unknown")")
        }
        newWriter.startSession(atSourceTime: .zero)
        writer = newWriter
        videoInput = video
        self.adaptor = adaptor
        audioInput = audio
        return true
    }

    /// Must hold `lock`.
    private func fail(_ message: String) -> Bool {
        failed = true
        Log.warning("recording: \(message)")
        return false
    }

    /// Appends one masked frame at `time` (zero-based). False when it was not
    /// written (encoder busy, or behind the last frame).
    @discardableResult
    func append(pixelBuffer: CVPixelBuffer, at time: CMTime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, let writer, writer.status == .writing, let input = videoInput, let adaptor else { return false }
        guard input.isReadyForMoreMediaData else { return false }
        if lastVideoTime.isValid, CMTimeCompare(time, lastVideoTime) <= 0 { return false }
        guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
            if writer.status == .failed { failed = true }
            return false
        }
        if !firstVideoTime.isValid { firstVideoTime = time }
        lastVideoTime = time
        return true
    }

    /// Appends one microphone buffer, already retimed to the zero-based
    /// timeline. Audio before the first frame is dropped.
    @discardableResult
    func append(audio sample: CMSampleBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, let writer, writer.status == .writing, let input = audioInput, firstVideoTime.isValid else { return false }
        guard CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), .zero) >= 0, input.isReadyForMoreMediaData else { return false }
        return input.append(sample)
    }

    /// Ends the stream: the last fragments are delivered before `completion`
    /// (any thread). Idempotent.
    func finish(completion: @escaping () -> Void) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return completion()
        }
        finished = true
        let writer = self.writer
        let video = videoInput
        let audio = audioInput
        let end = lastVideoTime
        videoInput = nil
        audioInput = nil
        adaptor = nil
        if let writer, writer.status == .writing {
            video?.markAsFinished()
            audio?.markAsFinished()
            if end.isValid { writer.endSession(atSourceTime: end) }
        }
        lock.unlock()
        guard let writer, writer.status == .writing else { return completion() }
        writer.finishWriting { completion() }
    }

    // MARK: - AVAssetWriterDelegate

    // Only this variant: with it implemented, the writer never calls the one
    // without a report, so no fragment can arrive twice.
    func assetWriter(_: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType _: AVAssetSegmentType, segmentReport _: AVAssetSegmentReport?) {
        onFragment?(segmentData)
    }

    /// The writer transform for ReplayKit's orientation attachment (it does
    /// not rotate frames itself).
    static func transform(for orientation: CGImagePropertyOrientation) -> CGAffineTransform {
        switch orientation {
        case .down: return CGAffineTransform(rotationAngle: .pi)
        case .left: return CGAffineTransform(rotationAngle: .pi / 2)
        case .right: return CGAffineTransform(rotationAngle: -.pi / 2)
        default: return .identity
        }
    }
}
