import AVFoundation
import UIKit
import XCTest
@testable import ReosSDK

/// Masking for recordings: rects painted into each pixel buffer before it
/// is encoded, and a frame whose masks cannot be trusted painted over whole.
/// Never an unmasked frame.
final class RecordingMaskingTests: XCTestCase {
    // MARK: - Painting buffers

    func testPaintsBGRARectsGreyAndLeavesTheRestAlone() {
        let buffer = TestFrames.buffer(width: 100, height: 200)
        XCTAssertTrue(PixelPaint.paint(buffer, format: .bgra, rects: [CGRect(x: 10, y: 20, width: 30, height: 40)]))
        let inside = TestFrames.bgra(buffer, x: 25, y: 40)
        XCTAssertEqual([inside.b, inside.g, inside.r], [128, 128, 128])
        let outside = TestFrames.bgra(buffer, x: 80, y: 150)
        XCTAssertEqual([outside.b, outside.g, outside.r], [255, 255, 255])
        // Edges round outwards to whole (even) pixels: the rect is covered.
        let corner = TestFrames.bgra(buffer, x: 10, y: 20)
        XCTAssertEqual(corner.r, 128)
        let farCorner = TestFrames.bgra(buffer, x: 39, y: 59)
        XCTAssertEqual(farCorner.r, 128)
    }

    func testPaintsBothPlanesOfYUVFrames() {
        for format in [FramePixelFormat.yuvFullRange, .yuvVideoRange] {
            let buffer = TestFrames.buffer(width: 100, height: 200, format: format)
            // Fractional rects (scaled from points) are covered entirely.
            XCTAssertTrue(PixelPaint.paint(buffer, format: format, rects: [CGRect(x: 10.5, y: 21.3, width: 30.2, height: 39.9)]))
            let inside = TestFrames.yuv(buffer, x: 11, y: 22)
            XCTAssertEqual(inside.y, format.maskLuma, "\(format)")
            XCTAssertEqual(inside.cb, 128)
            XCTAssertEqual(inside.cr, 128)
            let edge = TestFrames.yuv(buffer, x: 40, y: 60)
            XCTAssertEqual(edge.y, format.maskLuma, "the far edge rounds out")
            let outside = TestFrames.yuv(buffer, x: 80, y: 150)
            XCTAssertNotEqual(outside.y, format.maskLuma)
        }
    }

    func testWholeFramePaintCoversEveryPixel() {
        for format in [FramePixelFormat.bgra, .yuvFullRange] {
            let buffer = TestFrames.buffer(width: 64, height: 128, format: format)
            XCTAssertTrue(PixelPaint.paint(buffer, format: format, rects: nil))
            for (x, y) in [(0, 0), (63, 127), (31, 64), (63, 0)] {
                if format == .bgra {
                    XCTAssertEqual(TestFrames.bgra(buffer, x: x, y: y).g, 128)
                } else {
                    XCTAssertEqual(TestFrames.yuv(buffer, x: x, y: y).y, 128)
                }
            }
        }
    }

    func testRectsOutsideTheFrameAreClippedNotFatal() {
        let buffer = TestFrames.buffer(width: 64, height: 64)
        XCTAssertTrue(PixelPaint.paint(buffer, format: .bgra, rects: [CGRect(x: -50, y: -50, width: 70, height: 70), CGRect(x: 500, y: 500, width: 10, height: 10)]))
        XCTAssertEqual(TestFrames.bgra(buffer, x: 0, y: 0).g, 128)
        XCTAssertEqual(TestFrames.bgra(buffer, x: 40, y: 40).g, 255)
    }

    // MARK: - Scaling

    func testScalesToTheEncodeSizeInBothFormats() throws {
        for format in [FramePixelFormat.bgra, .yuvFullRange] {
            let scaler = FrameScaler()
            let frame = try XCTUnwrap(scaler.scale(TestFrames.buffer(width: 1290, height: 2796, format: format)))
            XCTAssertEqual(CVPixelBufferGetWidth(frame.buffer), 590)
            XCTAssertEqual(CVPixelBufferGetHeight(frame.buffer), 1280)
            XCTAssertEqual(frame.content, CGRect(x: 0, y: 0, width: 590, height: 1280))
            XCTAssertEqual(frame.sourceSize, CGSize(width: 1290, height: 2796))
            XCTAssertEqual(frame.format, format)
        }
    }

    func testALaterFrameOfAnotherShapeIsLetterboxedAndAnotherFormatDropped() throws {
        let scaler = FrameScaler()
        _ = try XCTUnwrap(scaler.scale(TestFrames.buffer(width: 1290, height: 2796)))
        let rotated = try XCTUnwrap(scaler.scale(TestFrames.buffer(width: 2796, height: 1290)))
        XCTAssertEqual(CVPixelBufferGetWidth(rotated.buffer), 590, "the track keeps its size")
        XCTAssertLessThan(rotated.content.height, 1280)
        XCTAssertEqual(rotated.content.width, 590)
        XCTAssertNil(scaler.scale(TestFrames.buffer(width: 1290, height: 2796, format: .yuvFullRange)))
    }

    // MARK: - Planning (the masking rule)

    private func sample(_ time: Double, _ rects: [CGRect] = [], complete: Bool = true, walk: Double? = nil) -> MaskSample {
        MaskSample(time: time, rects: rects, complete: complete, walkTime: walk ?? time, screenSize: CGSize(width: 400, height: 800))
    }

    /// One sample every 16 ms around T = 10.
    private func steady(_ rects: (Double) -> [CGRect] = { _ in [] }) -> [MaskSample] {
        stride(from: 9.7, through: 10.25, by: 0.016).map { sample($0, rects($0)) }
    }

    func testAViewThatAppearsJustAfterTheFrameIsMasked() {
        let field = CGRect(x: 10, y: 10, width: 100, height: 40)
        // Drawn into the frame before the main thread saw it: the later
        // samples (up to T + 200 ms) cover it.
        let plan = MaskPlanner.plan(frameTime: 10, samples: steady { $0 > 10.12 ? [field] : [] })
        guard case let .rects(rects) = plan else { return XCTFail("expected rects") }
        XCTAssertTrue(rects.contains(field))
    }

    func testAMovingViewIsMaskedAlongItsPath() {
        // x = 1000 px/s: at 300 when the frame was taken.
        let plan = MaskPlanner.plan(frameTime: 10, samples: steady { [CGRect(x: ($0 - 9.7) * 1000, y: 0, width: 20, height: 20)] })
        guard case let .rects(rects) = plan else { return XCTFail("expected rects") }
        let xs = rects.map(\.minX)
        XCTAssertLessThanOrEqual(xs.min() ?? .infinity, 210, "where it was 100 ms before")
        XCTAssertGreaterThanOrEqual(xs.max() ?? 0, 480, "where it is 200 ms after")
    }

    func testAMainThreadStallPaintsTheWholeFrame() {
        // No sample after T + 100 ms: the main thread was blocked.
        let samples = steady().filter { $0.time <= 10.09 }
        XCTAssertEqual(MaskPlanner.plan(frameTime: 10, samples: samples), .wholeFrame(.stalled))
        XCTAssertEqual(MaskPlanner.plan(frameTime: 10, samples: []), .wholeFrame(.stalled))
    }

    func testAStaleWalkPaintsTheWholeFrame() {
        let samples = steady().map { sample($0.time, walk: 9.5) }
        XCTAssertEqual(MaskPlanner.plan(frameTime: 10, samples: samples), .wholeFrame(.staleWalk))
    }

    func testAnIncompleteSamplePaintsTheWholeFrame() {
        var samples = steady()
        samples[20] = sample(samples[20].time, complete: false)
        XCTAssertEqual(MaskPlanner.plan(frameTime: 10, samples: samples), .wholeFrame(.incomplete))
        // Outside the window it does not matter.
        var early = steady()
        early[0] = sample(early[0].time, complete: false)
        XCTAssertEqual(MaskPlanner.plan(frameTime: 10, samples: early), .rects([]))
    }

    func testRectsMapOntoTheFrameOrRefuseAForeignShape() {
        let mapped = MaskPlanner.pixelRects(
            [CGRect(x: 100, y: 200, width: 50, height: 10)],
            screenSize: CGSize(width: 400, height: 800), sourceSize: CGSize(width: 1200, height: 2400),
            content: CGRect(x: 0, y: 0, width: 600, height: 1200)
        )
        let outset = RecordingConfig.maskOutsetPixels
        XCTAssertEqual(mapped, [CGRect(x: 150 - outset, y: 300 - outset, width: 75 + 2 * outset, height: 15 + 2 * outset)])
        XCTAssertNil(MaskPlanner.pixelRects([CGRect(x: 0, y: 0, width: 1, height: 1)], screenSize: CGSize(width: 400, height: 800),
                                            sourceSize: CGSize(width: 2400, height: 1200), content: CGRect(x: 0, y: 0, width: 600, height: 300)),
                     "a landscape frame of a portrait screen cannot be mapped by guessing")
    }

    // MARK: - Sampling on the main thread

    private var window: UIWindow!

    override func setUp() {
        super.setUp()
        window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIViewController()
        window.isHidden = false
    }

    override func tearDown() {
        window.isHidden = true
        window = nil
        super.tearDown()
    }

    private func makeSampler(clock: @escaping () -> CFTimeInterval = CACurrentMediaTime) -> MaskSampler {
        MaskSampler(clock: clock, windows: { [weak self] in self?.window.map { [$0] } ?? [] }, registry: .shared)
    }

    func testSamplesMarkedViewsAndSecureFieldsInScreenSpace() {
        let marked = UIView(frame: CGRect(x: 20, y: 40, width: 60, height: 30))
        marked.reosMasked = true
        window.rootViewController!.view.addSubview(marked)
        let secure = UITextField(frame: CGRect(x: 10, y: 300, width: 200, height: 40))
        secure.isSecureTextEntry = true
        window.rootViewController!.view.addSubview(secure)
        defer { marked.reosMasked = false }

        let sampler = makeSampler()
        sampler.sample()
        let now = CACurrentMediaTime()
        let rects = sampler.samples(from: now - 1, to: now + 1).last?.rects ?? []
        XCTAssertTrue(rects.contains(CGRect(x: 20, y: 40, width: 60, height: 30)), "\(rects)")
        XCTAssertTrue(rects.contains(CGRect(x: 10, y: 300, width: 200, height: 40)), "\(rects)")
        XCTAssertEqual(sampler.samples(from: now - 1, to: now + 1).last?.complete, true)
    }

    func testASampleIsIncompleteWhileAPictureOfAMaskedViewMayShow() {
        let root = window.rootViewController!.view!
        let marked = UIView(frame: CGRect(x: 20, y: 40, width: 60, height: 30))
        marked.reosMasked = true
        root.addSubview(marked)
        defer { marked.reosMasked = false }
        let sampler = makeSampler()
        func complete() -> Bool? {
            sampler.sample()
            return sampler.samples(from: 0, to: .infinity).last?.complete
        }
        XCTAssertEqual(complete(), true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        UIView.transition(with: root, duration: 0.5, options: .transitionCrossDissolve) { marked.removeFromSuperview() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(complete(), false)
        waitUntil(5) { complete() == true }
    }

    /// Found while it is still transparent, so it is masked from the first
    /// sample that shows it, not only from the next walk on.
    func testAFieldThatFadesInIsMaskedBeforeTheNextWalk() {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        container.alpha = 0
        let secure = UITextField(frame: CGRect(x: 10, y: 30, width: 60, height: 30))
        secure.isSecureTextEntry = true
        container.addSubview(secure)
        window.rootViewController!.view.addSubview(container)
        var now: CFTimeInterval = 100
        let sampler = makeSampler(clock: { now })
        sampler.sample()
        XCTAssertEqual(lastRects(sampler), [])
        container.alpha = 1
        now += RecordingConfig.walkInterval / 2
        sampler.sample()
        XCTAssertEqual(lastRects(sampler), [secure.frame])
    }

    // MARK: - Keyboard

    func testOnlyAMaskedFocusMasksTheKeyboard() {
        let secure = UITextField()
        secure.isSecureTextEntry = true
        let container = UIView()
        container.reosMasked = true
        let inside = UITextField()
        container.addSubview(inside)
        defer { container.reosMasked = false }
        XCTAssertTrue(MaskSampler.isMaskedInput(secure))
        XCTAssertTrue(MaskSampler.isMaskedInput(inside), "an input inside a masked view")
        XCTAssertFalse(MaskSampler.isMaskedInput(UITextField()))
        XCTAssertFalse(MaskSampler.isMaskedInput(nil))
    }

    private func keyboardNote(from begin: CGRect?, to end: CGRect) -> Notification {
        var info: [AnyHashable: Any] = [
            UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: end),
            UIResponder.keyboardAnimationDurationUserInfoKey: NSNumber(value: 0),
        ]
        if let begin { info[UIResponder.keyboardFrameBeginUserInfoKey] = NSValue(cgRect: begin) }
        return Notification(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: info)
    }

    private func lastRects(_ sampler: MaskSampler) -> [CGRect] {
        sampler.samples(from: 0, to: .infinity).last?.rects ?? []
    }

    /// The keyboard frame (both ends while it moves, then the end frame) is
    /// in the mask while, and only while, the focused input is masked.
    func testTheKeyboardIsMaskedWhileAMaskedInputHasFocus() {
        var focus: UIView?
        let secure = UITextField(frame: CGRect(x: 10, y: 100, width: 200, height: 40))
        secure.isSecureTextEntry = true
        let plain = UITextField(frame: CGRect(x: 10, y: 200, width: 200, height: 40))
        window.rootViewController!.view.addSubview(secure)
        window.rootViewController!.view.addSubview(plain)
        var now: CFTimeInterval = 100
        let sampler = MaskSampler(clock: { now }, windows: { [weak self] in self?.window.map { [$0] } ?? [] }, registry: .shared, focused: { focus })
        sampler.start()
        defer { sampler.stop() }
        let bounds = window.bounds
        let hidden = CGRect(x: 0, y: bounds.height, width: bounds.width, height: 300)
        let shown = CGRect(x: 0, y: bounds.height - 300, width: bounds.width, height: 300)

        focus = secure
        NotificationCenter.default.post(keyboardNote(from: hidden, to: shown))
        now += 1
        sampler.sample()
        XCTAssertTrue(lastRects(sampler).contains(hidden.union(shown)), "both ends while it moves: \(lastRects(sampler))")
        // Settled: the end frame only.
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        now += 1
        sampler.sample()
        XCTAssertTrue(lastRects(sampler).contains(shown), "\(lastRects(sampler))")

        // A plain input: the keyboard is recorded (the secure field itself stays masked).
        focus = plain
        now += 1
        sampler.sample()
        XCTAssertFalse(lastRects(sampler).contains(shown), "\(lastRects(sampler))")
        XCTAssertTrue(lastRects(sampler).contains(CGRect(x: 10, y: 100, width: 200, height: 40)))

        // Nothing focused.
        focus = nil
        now += 1
        sampler.sample()
        XCTAssertFalse(lastRects(sampler).contains(shown))

        // Masked focus again, then the keyboard hides.
        focus = secure
        now += 1
        sampler.sample()
        XCTAssertTrue(lastRects(sampler).contains(shown))
        NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: nil)
        now += 1
        sampler.sample()
        XCTAssertFalse(lastRects(sampler).contains(shown))
    }

    func testASlowProviderMakesTheSampleIncomplete() {
        let sampler = makeSampler()
        sampler.setProvider("slow") {
            Thread.sleep(forTimeInterval: 0.02)
            return [CGRect(x: 0, y: 0, width: 10, height: 10)]
        }
        sampler.sample()
        let last = sampler.samples(from: 0, to: .infinity).last
        XCTAssertEqual(last?.complete, false, "a provider over its 4 ms budget cannot be trusted")
    }

    func testAThrowingProviderMakesTheSampleIncomplete() {
        struct Boom: Error {}
        let sampler = makeSampler()
        sampler.setProvider("throws") { throw Boom() }
        sampler.sample()
        XCTAssertEqual(sampler.samples(from: 0, to: .infinity).last?.complete, false)
        sampler.setProvider("throws", nil)
        sampler.setProvider("fast") { [CGRect(x: 1, y: 2, width: 3, height: 4)] }
        sampler.sample()
        let last = sampler.samples(from: 0, to: .infinity).last
        XCTAssertEqual(last?.complete, true)
        XCTAssertEqual(last?.rects, [CGRect(x: 1, y: 2, width: 3, height: 4)])
    }

    func testKeepsOnlyRecentHistory() {
        var now = 100.0
        let sampler = makeSampler { now }
        for _ in 0 ..< 400 {
            sampler.sample()
            now += 0.016
        }
        let all = sampler.samples(from: 0, to: .infinity)
        XCTAssertLessThanOrEqual((all.last?.time ?? 0) - (all.first?.time ?? 0), RecordingConfig.sampleHistory + 0.02)
    }

    // MARK: - The pipeline: nothing unmasked reaches the encoder

    /// Runs white 400x800 frames through the pipeline in real time with
    /// `samples` as the main thread's view, and decodes what came out.
    private func record(seconds: Double, samples: @escaping FramePipeline.SampleSource) throws -> (frames: [CVPixelBuffer], stats: FramePipeline.Stats) {
        let encoder = FragmentEncoder(includeAudio: false)
        let sink = FragmentSink()
        let pipeline = FramePipeline(encoder: encoder, expectsAudio: false, samples: samples)
        pipeline.onFragment = sink.append
        pipeline.start()
        let end = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < end {
            pipeline.ingest(video: TestFrames.sample(TestFrames.buffer(width: 400, height: 800), at: CACurrentMediaTime()))
            Thread.sleep(forTimeInterval: 1.0 / 30)
        }
        let done = expectation(description: "finished")
        pipeline.finish { done.fulfill() }
        wait(for: [done], timeout: 10)
        let stats = pipeline.statistics
        return (try TestMedia.decodeFrames(TestMedia.write(sink.joined)), stats)
    }

    private func samples(rects: [CGRect]) -> FramePipeline.SampleSource {
        { from, to in
            // A main thread sampling every 16 ms up to now.
            let now = CACurrentMediaTime()
            return stride(from: from, through: min(to, now), by: 0.016).map {
                MaskSample(time: $0, rects: rects, complete: true, walkTime: $0, screenSize: CGSize(width: 400, height: 800))
            }
        }
    }

    func testEveryEncodedFrameCarriesTheMask() throws {
        let field = CGRect(x: 100, y: 200, width: 200, height: 100)
        let (frames, stats) = try record(seconds: 1.5, samples: samples(rects: [field]))
        XCTAssertGreaterThan(frames.count, 20)
        XCTAssertEqual(stats.framesPaintedWhole, 0)
        XCTAssertEqual(stats.framesMasked, stats.framesEncoded)
        for frame in frames {
            // The encoded frame is the 400x800 source as is (under 1280).
            let inside = TestFrames.bgra(frame, x: 200, y: 250)
            XCTAssertEqual(Int(inside.g), 128, accuracy: 12, "masked area")
            let outside = TestFrames.bgra(frame, x: 50, y: 600)
            XCTAssertGreaterThan(outside.g, 200, "the rest is the screen")
        }
    }

    func testAStalledMainThreadPaintsEveryFrameOver() throws {
        // The sampler stopped (main thread blocked): no sample after T + 100.
        let (frames, stats) = try record(seconds: 1, samples: { _, _ in [] })
        XCTAssertGreaterThan(frames.count, 10)
        XCTAssertEqual(stats.framesPaintedWhole, stats.framesEncoded)
        for frame in frames {
            for (x, y) in [(10, 10), (200, 400), (390, 790)] {
                XCTAssertEqual(Int(TestFrames.bgra(frame, x: x, y: y).g), 128, accuracy: 12)
            }
        }
    }

    func testFramesOfAnotherShapeThanTheScreenArePaintedOver() throws {
        let field = CGRect(x: 10, y: 10, width: 20, height: 20)
        let source: FramePipeline.SampleSource = { from, to in
            let now = CACurrentMediaTime()
            return stride(from: from, through: min(to, now), by: 0.016).map {
                // A landscape screen; the frames are portrait.
                MaskSample(time: $0, rects: [field], complete: true, walkTime: $0, screenSize: CGSize(width: 800, height: 400))
            }
        }
        let (frames, stats) = try record(seconds: 1, samples: source)
        XCTAssertGreaterThan(frames.count, 5)
        XCTAssertEqual(stats.framesPaintedWhole, stats.framesEncoded)
    }

    func testFramesWaitForTheSamplesAfterThem() throws {
        // A field that shows up only in samples 150 ms after each frame must
        // still be in that frame: decisions wait until T + 200 ms.
        let field = CGRect(x: 100, y: 200, width: 200, height: 100)
        let source: FramePipeline.SampleSource = { from, to in
            let now = CACurrentMediaTime()
            let frameTime = from + RecordingConfig.maskLead
            return stride(from: from, through: min(to, now), by: 0.016).map { time in
                let late = time >= frameTime + 0.15
                return MaskSample(time: time, rects: late ? [field] : [], complete: true, walkTime: time, screenSize: CGSize(width: 400, height: 800))
            }
        }
        let (frames, _) = try record(seconds: 1, samples: source)
        XCTAssertGreaterThan(frames.count, 5)
        for frame in frames {
            XCTAssertEqual(Int(TestFrames.bgra(frame, x: 200, y: 250).g), 128, accuracy: 12)
        }
    }
}
