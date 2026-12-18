import SwiftUI
import UIKit
import XCTest
@testable import ReosSDK

/// Masking in screenshots: marked views, secure text
/// fields and the SwiftUI modifier are painted #808080 before encoding;
/// hidden views are not masked; everything else is untouched.
final class MaskingTests: XCTestCase {
    private var window: UIWindow!
    private var root: UIViewController!

    override func setUp() {
        super.setUp()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 400))
        root = UIViewController()
        root.view.backgroundColor = .white
        window.rootViewController = root
        window.isHidden = false
    }

    override func tearDown() {
        window.isHidden = true
        window = nil
        root = nil
        super.tearDown()
    }

    @discardableResult
    private func addView(_ frame: CGRect, color: UIColor, to parent: UIView? = nil) -> UIView {
        let view = UIView(frame: frame)
        view.backgroundColor = color
        (parent ?? root.view).addSubview(view)
        return view
    }

    func testCollectsMarkedViewsAndSecureFieldsInWindowCoordinates() {
        let container = addView(CGRect(x: 20, y: 20, width: 100, height: 100), color: .white)
        let marked = addView(CGRect(x: 10, y: 10, width: 30, height: 30), color: .blue, to: container)
        marked.reosMasked = true
        addView(CGRect(x: 0, y: 0, width: 10, height: 10), color: .green, to: marked).reosMasked = true // inside a masked view
        let field = UITextField(frame: CGRect(x: 10, y: 200, width: 150, height: 30))
        field.isSecureTextEntry = true
        root.view.addSubview(field)
        let plainField = UITextField(frame: CGRect(x: 10, y: 250, width: 150, height: 30))
        root.view.addSubview(plainField)

        let rects = Set(MaskCollector.rects(in: window).map { NSCoder.string(for: $0) })
        XCTAssertTrue(rects.contains(NSCoder.string(for: CGRect(x: 30, y: 30, width: 30, height: 30))))
        XCTAssertTrue(rects.contains(NSCoder.string(for: CGRect(x: 10, y: 200, width: 150, height: 30))))
        XCTAssertFalse(rects.contains(NSCoder.string(for: CGRect(x: 10, y: 250, width: 150, height: 30))))
    }

    func testHiddenAndUnmarkedViewsAreNotMasked() {
        let hidden = addView(CGRect(x: 0, y: 0, width: 50, height: 50), color: .blue)
        hidden.reosMasked = true
        hidden.isHidden = true
        let transparent = addView(CGRect(x: 60, y: 0, width: 50, height: 50), color: .blue)
        transparent.reosMasked = true
        transparent.alpha = 0
        let parentHidden = addView(CGRect(x: 120, y: 0, width: 50, height: 50), color: .blue)
        parentHidden.isHidden = true
        addView(CGRect(x: 0, y: 0, width: 10, height: 10), color: .blue, to: parentHidden).reosMasked = true
        let unmarked = addView(CGRect(x: 0, y: 100, width: 50, height: 50), color: .blue)
        unmarked.reosMasked = true
        unmarked.reosMasked = false
        let otherWindow = UIWindow(frame: window.frame)
        let elsewhere = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        elsewhere.reosMasked = true
        otherWindow.addSubview(elsewhere)
        settle()

        XCTAssertEqual(MaskCollector.rects(in: window), [])
    }

    func testScreenshotPaintsMasksAndLeavesTheRest() throws {
        addView(CGRect(x: 10, y: 10, width: 60, height: 60), color: .red)
        let marked = addView(CGRect(x: 10, y: 90, width: 60, height: 60), color: .blue)
        marked.reosMasked = true
        addView(CGRect(x: 10, y: 10, width: 20, height: 20), color: .green, to: marked)
        let field = UITextField(frame: CGRect(x: 10, y: 170, width: 150, height: 40))
        field.isSecureTextEntry = true
        field.backgroundColor = .black
        field.text = "hunter2"
        root.view.addSubview(field)
        let hosting = UIHostingController(rootView: Color(red: 0.5, green: 0, blue: 0.5).frame(width: 60, height: 60).reosMasked())
        hosting.view.frame = CGRect(x: 100, y: 90, width: 60, height: 60)
        hosting.view.backgroundColor = .clear
        root.addChild(hosting)
        root.view.addSubview(hosting.view)
        hosting.didMove(toParent: root)
        window.layoutIfNeeded()
        hosting.view.layoutIfNeeded()

        let shot = try XCTUnwrap(screenshot(window))
        let image = try XCTUnwrap(DecodedImage(jpeg: shot.jpeg))
        let scale = Double(shot.width) / 200
        func at(_ x: Double, _ y: Double) -> (Int, Int, Int) { image.rgb(x: Int(x * scale), y: Int(y * scale)) }

        assertColor(at(40, 40), (255, 0, 0), "unmasked view keeps its pixels")
        assertColor(at(40, 120), (128, 128, 128), "marked view is grey")
        assertColor(at(20, 100), (128, 128, 128), "its children too")
        assertColor(at(80, 190), (128, 128, 128), "secure field is grey")
        assertColor(at(130, 120), (128, 128, 128), "SwiftUI .reosMasked() is grey")
        assertColor(at(180, 380), (255, 255, 255), "background untouched")
        XCTAssertEqual(shot.height, Int((400 * scale).rounded()))
    }

    func testScreenshotLongestEdgeIsCappedAt1920Pixels() throws {
        let wide = UIWindow(frame: CGRect(x: 0, y: 0, width: 2400, height: 1200))
        wide.rootViewController = UIViewController()
        wide.isHidden = false
        let shot = try XCTUnwrap(screenshot(wide))
        XCTAssertEqual(shot.width, 1920)
        XCTAssertEqual(shot.height, 960)
        XCTAssertTrue(shot.dataURL.hasPrefix("data:image/jpeg;base64,"))
        XCTAssertLessThanOrEqual(shot.jpeg.count, ScreenshotCapture.maxBytes)
        wide.isHidden = true
    }

    // MARK: - While the app animates

    func testAViewThatFadesOutKeepsItsMask() {
        let view = addView(CGRect(x: 20, y: 40, width: 60, height: 30), color: .blue)
        view.reosMasked = true
        let parent = addView(CGRect(x: 20, y: 140, width: 100, height: 100), color: .white)
        addView(CGRect(x: 5, y: 5, width: 40, height: 20), color: .blue, to: parent).reosMasked = true
        settle()
        UIView.animate(withDuration: 1) { view.alpha = 0; parent.alpha = 0 }
        settle()
        let rects = MaskCollector.rects(in: window)
        XCTAssertTrue(rects.contains(CGRect(x: 20, y: 40, width: 60, height: 30)), "\(rects)")
        XCTAssertTrue(rects.contains(CGRect(x: 25, y: 145, width: 40, height: 20)), "in a parent that fades: \(rects)")
        waitUntil(5) { MaskCollector.rects(in: self.window).isEmpty }
    }

    func testAViewThatMovesIsMaskedWhereItIsShown() {
        let view = addView(CGRect(x: 0, y: 40, width: 40, height: 30), color: .blue)
        view.reosMasked = true
        settle()
        UIView.animate(withDuration: 2, delay: 0, options: .curveLinear) { view.frame.origin.x = 160 }
        settle()
        let rect = MaskCollector.rects(in: window).first ?? .null
        XCTAssertLessThan(rect.minX, 80, "where it is now")
        XCTAssertEqual(rect.maxX, 200, accuracy: 0.5, "and where it goes")
        waitUntil(5) { MaskCollector.rects(in: self.window) == [CGRect(x: 160, y: 40, width: 40, height: 30)] }
    }

    /// The screen may be a frame behind the views, or ahead of them.
    func testAMovingViewIsMaskedWhereItWasAndWhereItIsHeading() {
        var now: CFTimeInterval = 100
        let tracker = MaskTracker(clock: { now })
        func passes(_ count: Int) {
            for _ in 0 ..< count { CATransaction.flush(); now += 0.016; tracker.passEnded() }
        }
        let view = addView(CGRect(x: 60, y: 40, width: 40, height: 30), color: .blue)
        tracker.follow(view)
        passes(10)
        XCTAssertEqual(tracker.trail(in: window), [], "it stands still")
        view.frame.origin.x = 40
        passes(1)
        let trail = tracker.trail(in: window)
        XCTAssertEqual(trail.count, 1)
        XCTAssertTrue(trail.first?.contains(CGRect(x: 0, y: 40, width: 100, height: 30)) == true, "\(trail)")
        // Taken out: still its last place, also after the main thread hung.
        view.removeFromSuperview()
        now += 1
        XCTAssertEqual(tracker.trail(in: window).count, 1)
        passes(1)
        XCTAssertEqual(tracker.trail(in: window).count, 1)
        passes(10)
        XCTAssertEqual(tracker.trail(in: window), [])
    }

    func testAViewThatGrowsIntoPlaceIsMaskedAtItsFullSize() {
        let tracker = MaskTracker()
        let view = addView(CGRect(x: 60, y: 40, width: 80, height: 30), color: .blue)
        view.transform = CGAffineTransform(scaleX: 0.01, y: 0.01)
        tracker.follow(view)
        CATransaction.flush()
        tracker.passEnded()
        let trail = tracker.trail(in: window)
        XCTAssertTrue(trail.first?.contains(CGRect(x: 60, y: 40, width: 80, height: 30)) == true, "\(trail)")
    }

    /// UIKit shows a picture of the old content: the view is hidden, gone
    /// from the window, or no longer exists.
    func testTheWholeWindowIsMaskedWhileAPictureOfAMaskedViewMayShow() {
        let changes: [(String, (UIView) -> Void)] = [
            ("hidden", { $0.isHidden = true }),
            ("removed", { $0.removeFromSuperview() }),
        ]
        for (name, change) in changes {
            autoreleasepool {
                let view = addView(CGRect(x: 20, y: 40, width: 60, height: 30), color: .blue)
                view.reosMasked = true
                settle()
                UIView.transition(with: root.view, duration: 0.5, options: .transitionCrossDissolve) { change(view) }
            }
            settle()
            XCTAssertEqual(MaskCollector.rects(in: window), [window.bounds], name)
            waitUntil(5) { MaskCollector.rects(in: self.window).isEmpty }
            // Forgotten: the next animation is none of its business.
            let other = addView(CGRect(x: 0, y: 300, width: 40, height: 30), color: .green)
            settle()
            UIView.animate(withDuration: 0.3) { other.frame.origin.x = 100 }
            settle()
            XCTAssertEqual(MaskCollector.rects(in: window), [], name)
            waitUntil(5) { other.layer.animationKeys() == nil }
        }
    }

    func testAMaskedViewThatLeavesWithoutAnAnimationHidesNothing() {
        let spinner = addView(CGRect(x: 0, y: 300, width: 40, height: 30), color: .green)
        let turn = CABasicAnimation(keyPath: "transform.rotation")
        turn.toValue = CGFloat.pi
        turn.duration = 1
        turn.repeatCount = .infinity
        spinner.layer.add(turn, forKey: "spin")
        let view = addView(CGRect(x: 20, y: 40, width: 60, height: 30), color: .blue)
        view.reosMasked = true
        settle()
        view.removeFromSuperview()
        XCTAssertEqual(MaskTracker.shared.state(), .leaving, "the screen has not been told")
        settle()
        XCTAssertEqual(MaskTracker.shared.state(), .none, "a spinner shows no old content")
        waitUntil(1) { MaskCollector.rects(in: self.window).isEmpty }
    }

    /// A tab that was left keeps its views; what the app animates from then
    /// on has nothing to do with them.
    func testAMaskedViewThatLeftAWhileAgoHidesNothing() {
        let view = addView(CGRect(x: 20, y: 40, width: 60, height: 30), color: .blue)
        view.reosMasked = true
        settle()
        view.removeFromSuperview()
        for _ in 0 ..< 5 { settle() }
        animateForAMinute()
        XCTAssertEqual(MaskCollector.rects(in: window), [])
        settle()
        XCTAssertEqual(MaskCollector.rects(in: window), [])
    }

    func testAnAppThatKeepsAnimatingGetsItsFramesBack() {
        var now: CFTimeInterval = 100
        let tracker = MaskTracker(clock: { now })
        let view = addView(CGRect(x: 20, y: 40, width: 60, height: 30), color: .blue)
        tracker.follow(view)
        animateForAMinute()
        tracker.passEnded()
        XCTAssertEqual(tracker.state(), .none, "the view is there")
        view.removeFromSuperview()
        XCTAssertEqual(tracker.state(), .shown)
        tracker.passEnded()
        now += MaskTracker.longest - 0.1
        tracker.passEnded()
        XCTAssertEqual(tracker.state(), .shown)
        now += 0.2
        XCTAssertEqual(tracker.state(), .none)
        tracker.passEnded()
        now += 1
        XCTAssertEqual(tracker.state(), .none, "and does not start again")
    }

    func testAMaskedViewThatWasScrolledAwayOrUnmarkedHidesNothing() {
        let tracker = MaskTracker()
        let below = addView(CGRect(x: 20, y: 900, width: 60, height: 30), color: .blue)
        let unmarked = addView(CGRect(x: 20, y: 40, width: 60, height: 30), color: .blue)
        tracker.follow(below)
        tracker.follow(unmarked)
        animateForAMinute()
        tracker.passEnded()
        below.removeFromSuperview()
        tracker.forget(unmarked)
        unmarked.removeFromSuperview()
        XCTAssertEqual(tracker.state(), .none)
    }

    /// Past the budget an animation cannot be ruled out.
    func testAWindowWithTooManyLayersToLookAtCountsAsAnimating() {
        let tracker = MaskTracker()
        let view = addView(CGRect(x: 20, y: 40, width: 60, height: 30), color: .blue)
        tracker.follow(view)
        let crowd = addView(CGRect(x: 0, y: 200, width: 100, height: 100), color: .white)
        for _ in 0 ..< MaskTracker.maxLayers { crowd.layer.addSublayer(CALayer()) }
        animateForAMinute() // Comes last, past the budget.
        tracker.passEnded()
        view.removeFromSuperview()
        XCTAssertEqual(tracker.state(), .shown)
    }

    // MARK: - Views that may be fading in

    /// SwiftUI shows the first moment of a fade before its views say so. A
    /// password field is found by looking, also in something transparent.
    func testACaptureIsMaskedWhereATransparentViewAppearsAMomentLater() throws {
        let container = addView(CGRect(x: 10, y: 10, width: 180, height: 200), color: .white)
        container.alpha = 0
        addView(CGRect(x: 10, y: 30, width: 60, height: 30), color: .blue, to: container).reosMasked = true
        let secure = UITextField(frame: CGRect(x: 10, y: 100, width: 60, height: 30))
        secure.isSecureTextEntry = true
        container.addSubview(secure)
        settle()
        let places = [CGRect(x: 12, y: 32, width: 76, height: 46), CGRect(x: 12, y: 102, width: 76, height: 46)]

        for appears in [true, false] {
            container.alpha = 0
            settle()
            var shot: Screenshot?, frame: FrameRenderer.Rendered?
            ScreenshotCapture.capture(window: window) { shot = $0 }
            FrameRenderer.capture(
                windows: [window], masking: MaskingConfig(preset: .basic, maskIdentifiers: [], blockIdentifiers: []), shortSide: 200, keyboard: nil
            ) { frame = $0 }
            XCTAssertNil(shot, "it waits")
            XCTAssertNil(frame, "it waits")
            if appears { container.alpha = 1 }
            waitUntil(5) { shot != nil && frame != nil }
            let drawn = try XCTUnwrap(frame)
            let jpeg = try XCTUnwrap(UIImage(cgImage: drawn.image).jpegData(compressionQuality: 1))
            for (jpeg, points) in try [(XCTUnwrap(shot).jpeg, window.bounds.width), (jpeg, drawn.points.width)] {
                let image = try XCTUnwrap(DecodedImage(jpeg: jpeg))
                let scale = Double(image.width) / Double(points)
                for place in places {
                    assertColor(
                        image.rgb(x: Int(place.midX * scale), y: Int(place.midY * scale)),
                        appears ? (128, 128, 128) : (255, 255, 255), "appears \(appears), \(place)"
                    )
                }
            }
        }
    }

    /// Nobody can tell any more whether the screen showed it.
    func testACaptureIsMaskedWhereATransparentViewWentAwayMeanwhile() throws {
        let container = addView(CGRect(x: 10, y: 10, width: 180, height: 200), color: .white)
        addView(CGRect(x: 10, y: 30, width: 60, height: 30), color: .blue, to: container).reosMasked = true
        container.alpha = 0
        settle()
        var shot: Screenshot?
        ScreenshotCapture.capture(window: window) { shot = $0 }
        XCTAssertNil(shot, "it waits")
        container.removeFromSuperview()
        waitUntil(5) { shot != nil }
        let jpeg = try XCTUnwrap(shot)
        let image = try XCTUnwrap(DecodedImage(jpeg: jpeg.jpeg))
        let scale = Double(jpeg.width) / 200
        assertColor(image.rgb(x: Int(50 * scale), y: Int(55 * scale)), (128, 128, 128), "where it was")
        assertColor(image.rgb(x: Int(50 * scale), y: Int(150 * scale)), (255, 255, 255), "the rest stays")
    }

    func testACaptureDoesNotWaitForHiddenViews() {
        let view = addView(CGRect(x: 20, y: 40, width: 60, height: 30), color: .blue)
        view.reosMasked = true
        view.isHidden = true
        settle()
        var shot: Screenshot?
        ScreenshotCapture.capture(window: window) { shot = $0 }
        XCTAssertNotNil(shot, "at once")
    }

    func testTooManyTransparentViewsToLookAtMaskTheWindow() {
        func masks() -> [CGRect] {
            ViewInspector.walk(
                windows: [window], masking: MaskingConfig(preset: .basic, maskIdentifiers: [], blockIdentifiers: []), wireframe: false, keyboard: nil
            ).masks
        }
        let container = addView(CGRect(x: 0, y: 0, width: 100, height: 100), color: .white)
        container.alpha = 0
        for _ in 0 ..< ViewInspector.maxViews - 1 { container.addSubview(UIView()) }
        XCTAssertFalse(masks().contains(window.frame))
        container.addSubview(UIView())
        XCTAssertTrue(masks().contains(window.frame))
    }

    /// What Core Animation answers at some angles of a 3D flip.
    func testAViewThatCannotBePlacedMasksTheWindow() {
        let place = CGRect(x: 1, y: 2, width: 3, height: 4)
        XCTAssertEqual(DrawnView.told(place, in: window), place)
        for rect in [CGRect.infinite, .null, CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10), CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 10)] {
            XCTAssertEqual(DrawnView.told(rect, in: window), window.bounds)
        }
    }

    private func screenshot(_ window: UIWindow) -> Screenshot? {
        var shot: Screenshot?, done = false
        ScreenshotCapture.capture(window: window) { shot = $0; done = true }
        waitUntil(5) { done }
        return shot
    }

    /// Replay frames mask more (text fields, alerts): those hide only them.
    func testAReplayFrameIsSkippedWhileAPictureOfAFieldMayShow() {
        let masking = MaskingConfig(preset: .basic, maskIdentifiers: [], blockIdentifiers: [])
        func frame() -> FrameRenderer.Rendered? {
            FrameRenderer.render(windows: [window], masking: masking, shortSide: 200, keyboard: nil)
        }
        let field = UITextField(frame: CGRect(x: 10, y: 200, width: 150, height: 30))
        root.view.addSubview(field)
        settle()
        XCTAssertNotNil(frame())
        settle()
        UIView.transition(with: root.view, duration: 0.5, options: .transitionCrossDissolve) { field.removeFromSuperview() }
        XCTAssertNil(frame(), "at once")
        settle()
        XCTAssertNil(frame())
        XCTAssertEqual(MaskCollector.rects(in: window), [], "a screenshot shows a plain field anyway")
        waitUntil(5) { frame() != nil }
    }

    /// The app takes a masked view out and asks for feedback in one go: the
    /// screen still shows the view, and nothing is left to mask.
    func testAScreenshotRightAfterAMaskedViewWasTakenOutDoesNotShowIt() throws {
        let changes: [(String, (UIView) -> Void)] = [
            ("removed", { $0.removeFromSuperview() }),
            ("hidden", { $0.isHidden = true }),
            ("moved", { $0.frame.origin.y = 300 }),
        ]
        for (name, change) in changes {
            let view = addView(CGRect(x: 20, y: 40, width: 60, height: 30), color: .red)
            view.reosMasked = true
            settle()
            change(view)
            let shot = try XCTUnwrap(screenshot(window))
            let image = try XCTUnwrap(DecodedImage(jpeg: shot.jpeg))
            let scale = Double(shot.width) / 200
            for y in [55.0, 315.0] {
                let (red, green, _) = image.rgb(x: Int(50 * scale), y: Int(y * scale))
                XCTAssertLessThan(red - green, 40, "\(name): red at \(y)")
            }
            view.removeFromSuperview()
            settle()
        }
    }

    private func animateForAMinute() {
        let moving = addView(CGRect(x: 0, y: 300, width: 40, height: 30), color: .green)
        UIView.animate(withDuration: 50) { moving.frame.origin.x = 100 }
    }

    /// Long enough for Core Animation to have started what was asked for.
    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.25)) }

    func testMarkingOffTheMainThreadLandsOnTheMainThread() {
        let view = addView(CGRect(x: 0, y: 0, width: 20, height: 20), color: .blue)
        let done = expectation(description: "background mark")
        DispatchQueue.global().async {
            view.reosMasked = true
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        waitUntil { !MaskCollector.rects(in: self.window).isEmpty }
    }

    private func assertColor(_ actual: (Int, Int, Int), _ expected: (Int, Int, Int), _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let tolerance = 16
        let ok = abs(actual.0 - expected.0) <= tolerance && abs(actual.1 - expected.1) <= tolerance && abs(actual.2 - expected.2) <= tolerance
        XCTAssertTrue(ok, "\(message): got \(actual), expected \(expected)", file: file, line: line)
    }
}

/// A JPEG decoded to RGBA8 for pixel checks.
struct DecodedImage {
    let width: Int
    let height: Int
    private let bytes: [UInt8]

    init?(jpeg: Data) {
        guard let cg = UIImage(data: jpeg)?.cgImage else { return nil }
        width = cg.width
        height = cg.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        guard drawn else { return nil }
        bytes = buffer
    }

    /// Top-left origin.
    func rgb(x: Int, y: Int) -> (Int, Int, Int) {
        let cx = min(max(x, 0), width - 1)
        let cy = min(max(y, 0), height - 1)
        let i = (cy * width + cx) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }
}
