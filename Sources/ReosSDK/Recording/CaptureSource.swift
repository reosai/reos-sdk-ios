import ReplayKit
import UIKit

/// Where recorded buffers come from. ReplayKit on a device; the recorder
/// only sees this protocol, so tests and the simulator feed it otherwise.
protocol CaptureSource: AnyObject {
    /// ReplayKit can record right now (false during AirPlay mirroring, or
    /// when restricted).
    var isAvailable: Bool { get }
    /// Someone else in the app is recording with ReplayKit.
    var isRecordingElsewhere: Bool { get }
    /// Starts delivering buffers to `handler` (any thread). `completion` on
    /// the main thread: nil, or why it did not start.
    func start(microphone: Bool, handler: @escaping (CMSampleBuffer, RPSampleBufferType) -> Void, completion: @escaping (CaptureStartError?) -> Void)
    /// `completion` on the main thread once no more buffers arrive.
    func stop(completion: @escaping () -> Void)
    /// The system stopped capture on its own (main thread).
    var onInterrupted: (() -> Void)? { get set }
}

enum CaptureStartError: Error, Equatable {
    /// The user refused the system recording alert.
    case declined
    /// ReplayKit refused for another reason.
    case failed(String)
}

/// `RPScreenRecorder.startCapture`: this app's own windows only, after one
/// system alert, video and microphone as sample buffers.
final class ReplayKitCaptureSource: NSObject, CaptureSource, RPScreenRecorderDelegate {
    private var recorder: RPScreenRecorder { RPScreenRecorder.shared() }
    private var capturing = false
    private var watchdog: Timer?
    var onInterrupted: (() -> Void)?

    var isAvailable: Bool { recorder.isAvailable }
    var isRecordingElsewhere: Bool { recorder.isRecording && !capturing }

    func start(microphone: Bool, handler: @escaping (CMSampleBuffer, RPSampleBufferType) -> Void, completion: @escaping (CaptureStartError?) -> Void) {
        recorder.isMicrophoneEnabled = microphone
        recorder.isCameraEnabled = false
        recorder.delegate = self
        recorder.startCapture(handler: { sample, type, error in
            guard error == nil, CMSampleBufferDataIsReady(sample) else { return }
            handler(sample, type)
        }, completionHandler: { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let error else {
                    self.capturing = true
                    self.armWatchdog()
                    return completion(nil)
                }
                let code = (error as NSError).code
                if (error as NSError).domain == RPRecordingErrorDomain, code == RPRecordingErrorCode.userDeclined.rawValue {
                    completion(.declined)
                } else {
                    completion(.failed("ReplayKit error \(code)"))
                }
            }
        })
    }

    func stop(completion: @escaping () -> Void) {
        watchdog?.invalidate()
        watchdog = nil
        guard capturing else { return completion() }
        capturing = false
        recorder.stopCapture { _ in
            DispatchQueue.main.async(execute: completion)
        }
    }

    /// ReplayKit reports few interruptions to a capture client; the recorder
    /// ceasing to record while the app is active is how one shows.
    private func armWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.capturing, UIApplication.shared.applicationState == .active, !self.recorder.isRecording else { return }
            self.interrupted()
        }
    }

    private func interrupted() {
        guard capturing else { return }
        capturing = false
        watchdog?.invalidate()
        watchdog = nil
        onInterrupted?()
    }

    func screenRecorderDidChangeAvailability(_ screenRecorder: RPScreenRecorder) {
        DispatchQueue.main.async {
            if !screenRecorder.isAvailable { self.interrupted() }
        }
    }

    func screenRecorder(_: RPScreenRecorder, didStopRecordingWith _: RPPreviewViewController?, error _: Error?) {
        DispatchQueue.main.async { self.interrupted() }
    }
}

#if targetEnvironment(simulator)
/// ReplayKit starts on the simulator but delivers no frames (checked on
/// Xcode 27.2, iOS 27 simulators). So that the rest of the pipeline can run
/// there (masking, encoding, upload, the example app's record demo), the
/// simulator records snapshots of the app's windows instead, at 15 fps,
/// without audio. Compiled for the simulator only; a device build has none
/// of it.
final class SimulatorWindowSource: CaptureSource {
    private var timer: Timer?
    private var pool: CVPixelBufferPool?
    private var handler: ((CMSampleBuffer, RPSampleBufferType) -> Void)?
    private let queue = DispatchQueue(label: "ai.reos.sdk.recording.simulator")
    var onInterrupted: (() -> Void)?

    var isAvailable: Bool { true }
    var isRecordingElsewhere: Bool { false }

    func start(microphone _: Bool, handler: @escaping (CMSampleBuffer, RPSampleBufferType) -> Void, completion: @escaping (CaptureStartError?) -> Void) {
        self.handler = handler
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.tick() }
        DispatchQueue.main.async { completion(nil) }
    }

    func stop(completion: @escaping () -> Void) {
        timer?.invalidate()
        timer = nil
        // Buffers already handed to the queue go out before the stop lands.
        queue.async { DispatchQueue.main.async(execute: completion) }
        handler = nil
    }

    private func tick() {
        guard let handler, let screen = MaskSampler.appWindows().first?.screen else { return }
        let bounds = screen.fixedCoordinateSpace.bounds
        let scale = screen.scale
        let width = Int(bounds.width * scale), height = Int(bounds.height * scale)
        let time = CACurrentMediaTime()
        guard let buffer = makeBuffer(width: width, height: height) else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        let drawn: Bool = {
            guard let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            context.setFillColor(UIColor.black.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            UIGraphicsPushContext(context)
            for window in MaskSampler.appWindows().sorted(by: { $0.windowLevel < $1.windowLevel }) {
                let frame = window.convert(window.bounds, to: screen.fixedCoordinateSpace)
                window.drawHierarchy(in: frame, afterScreenUpdates: false)
            }
            UIGraphicsPopContext()
            return true
        }()
        CVPixelBufferUnlockBaseAddress(buffer, [])
        // A wrapper's masks hold for what the screen showed up to the capture
        // slack after `time`; a slower snapshot (Flutter's Metal view takes
        // ~90 ms in the simulator) may show a later frame, so it is dropped.
        if CACurrentMediaTime() - time > WrapperMaskTimeline.captureSlack, ExternalMaskHub.shared.contentOnScreen() {
            Log.once("recording.simulator-slow", .debug, "recording: a snapshot took longer than the wrapper's masks allow; it was dropped")
            return
        }
        guard drawn, let sample = Self.sample(buffer, at: time) else { return }
        queue.async { handler(sample, .video) }
    }

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }

    static func sample(_ buffer: CVPixelBuffer, at time: CFTimeInterval) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 15),
            presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 1_000_000_000),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample
    }
}
#endif
