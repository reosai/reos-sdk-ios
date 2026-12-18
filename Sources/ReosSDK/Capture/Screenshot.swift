import UIKit

/// A masked JPEG of the app as it was before the SDK opened anything.
struct Screenshot {
    let jpeg: Data
    /// Pixels.
    let width: Int
    let height: Int
    let capturedAt: Date

    var dataURL: String { "data:image/jpeg;base64,\(jpeg.base64EncodedString())" }
}

/// Takes the feedback screenshot (`captureScreenshot`): masks are collected
/// on the main thread in the same run-loop turn as
/// the snapshot and painted before encoding, so nothing unmasked leaves the
/// device. JPEG, longest edge at most 1920 px, quality 0.8, re-encoded at 0.6
/// when over 1.5 MB.
enum ScreenshotCapture {
    static let maskColor = UIColor(red: 128 / 255, green: 128 / 255, blue: 128 / 255, alpha: 1)
    static let maxEdgePixels: CGFloat = 1920
    static let maxBytes = 1_500_000

    /// Main thread; nil when there is nothing to capture. Completes at once
    /// unless a masked view may be fading in (`MaskTracker.settle`).
    static func capture(window: UIWindow, now: Date = Date(), completion: @escaping (Screenshot?) -> Void) {
        let bounds = window.bounds
        guard Thread.isMainThread, bounds.width >= 1, bounds.height >= 1, let image = render(window: window, bounds: bounds) else {
            return completion(nil)
        }
        settle(image, window: window, bounds: bounds) { completion($0.flatMap { encode($0, capturedAt: now) }) }
    }

    /// Right after `render`.
    private static func settle(_ image: UIImage, window: UIWindow, bounds: CGRect, completion: @escaping (UIImage?) -> Void) {
        MaskTracker.settle(MaskTracker.shared.doubts(in: [window])) { late in
            completion(paint(late.map(\.rect), over: image, bounds: bounds))
        }
    }

    /// Draws the window, then paints the masks over it, from before and after
    /// it was drawn: the app may be animating, or may have changed a moment
    /// ago what the screen does not show yet.
    /// The canvas is a whole number of pixels on both edges, so no partly
    /// covered column or row is left at the border.
    static func render(window: UIWindow, bounds: CGRect) -> UIImage? {
        // A masked view the app has just taken out is still on screen, with
        // nothing left to mask: draw the screen that comes next.
        let leaving = MaskTracker.shared.state() == .leaving
        let before = MaskCollector.rects(in: window)
        let screenScale = window.screen.scale
        let longest = max(bounds.width, bounds.height)
        let scale = max(0.1, min(screenScale, maxEdgePixels / longest))
        let pixelWidth = max(1, (bounds.width * scale).rounded(.down))
        let pixelHeight = max(1, (bounds.height * scale).rounded(.down))
        let sx = pixelWidth / bounds.width
        let sy = pixelHeight / bounds.height

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let canvas = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        let renderer = UIGraphicsImageRenderer(bounds: canvas, format: format)
        return renderer.image { context in
            UIColor.white.setFill()
            context.fill(canvas)
            // drawHierarchy captures what is on screen (visual effects, web
            // and map content); it fails for a window that is not on screen,
            // and layer rendering is the fallback.
            if !window.drawHierarchy(in: canvas, afterScreenUpdates: leaving) {
                context.cgContext.saveGState()
                context.cgContext.scaleBy(x: sx, y: sy)
                window.layer.render(in: context.cgContext)
                context.cgContext.restoreGState()
            }
            maskColor.setFill()
            for rect in before + MaskCollector.rects(in: window) {
                let pixels = CGRect(x: rect.minX * sx, y: rect.minY * sy, width: rect.width * sx, height: rect.height * sy)
                // Outset by a pixel so anti-aliased edges cannot leak.
                context.fill(pixels.insetBy(dx: -1, dy: -1).integral)
            }
        }
    }

    /// Main thread. With a wrapper's content on screen (Flutter): its mask
    /// reports are armed first, the window is drawn once they reach back the
    /// lookback, and the wrapper's rects are painted once they cover the
    /// moment it was drawn. When they never do, there is no screenshot
    /// rather than an unmasked one. `completion` on the main thread.
    static func captureWithWrapper(
        window: UIWindow,
        external: ExternalMaskHub = .shared,
        now: Date = Date(),
        completion: @escaping (Screenshot?) -> Void
    ) {
        external.arm()
        let armedAt = CACurrentMediaTime()
        let finish: (Screenshot?) -> Void = { shot in
            external.disarm()
            completion(shot)
        }
        // The render shows the screen at some moment in [takenAt, renderedAt].
        func awaitCoverage(_ image: UIImage, bounds: CGRect, takenAt: CFTimeInterval, renderedAt: CFTimeInterval) {
            guard external.covers(takenAt, through: renderedAt) || CACurrentMediaTime() - renderedAt > coverTimeout else {
                DispatchQueue.main.asyncAfter(deadline: .now() + poll) {
                    awaitCoverage(image, bounds: bounds, takenAt: takenAt, renderedAt: renderedAt)
                }
                return
            }
            switch external.decide(frameTime: takenAt, through: renderedAt) {
            case let .wholeFrame(reason):
                Log.debug("no screenshot: the wrapper's masks could not be confirmed (\(reason))")
                finish(nil)
            case let .rects(rects):
                let fixed = window.screen.fixedCoordinateSpace
                let inWindow = rects.map { window.convert($0, from: fixed) }
                guard let painted = paint(inWindow, over: image, bounds: bounds) else { return finish(nil) }
                finish(encode(painted, capturedAt: now))
            }
        }
        func awaitHistory() {
            let t = CACurrentMediaTime()
            let bounds = window.bounds
            guard !window.isHidden, bounds.width >= 1, bounds.height >= 1 else {
                return finish(nil)
            }
            if external.reachesBack(t) {
                guard let image = render(window: window, bounds: bounds) else { return finish(nil) }
                let renderedAt = CACurrentMediaTime()
                return settle(image, window: window, bounds: bounds) { image in
                    guard let image else { return finish(nil) }
                    awaitCoverage(image, bounds: bounds, takenAt: t, renderedAt: renderedAt)
                }
            }
            guard t - armedAt <= readyTimeout else {
                Log.debug("no screenshot: the wrapper did not report its masks")
                return finish(nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + poll) { awaitHistory() }
        }
        awaitHistory()
    }

    static let poll: TimeInterval = 0.016
    /// How long the wrapper has to reach back the lookback after it is armed.
    static let readyTimeout: CFTimeInterval = 0.6
    /// The wrapper confirms a frame at T by T + 200 ms.
    static let coverTimeout: CFTimeInterval = 0.22

    /// Paints `rects` (window coordinates) over an image `render` drew.
    static func paint(_ rects: [CGRect], over image: UIImage, bounds: CGRect) -> UIImage? {
        guard !rects.isEmpty else { return image }
        let canvas = CGRect(origin: .zero, size: image.size)
        let sx = canvas.width / bounds.width
        let sy = canvas.height / bounds.height
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(bounds: canvas, format: format).image { context in
            image.draw(in: canvas)
            maskColor.setFill()
            for rect in rects {
                let pixels = CGRect(x: rect.minX * sx, y: rect.minY * sy, width: rect.width * sx, height: rect.height * sy)
                context.fill(pixels.insetBy(dx: -1, dy: -1).integral)
            }
        }
    }

    static func encode(_ image: UIImage, capturedAt: Date) -> Screenshot? {
        guard var data = image.jpegData(compressionQuality: 0.8) else { return nil }
        if data.count > maxBytes, let smaller = image.jpegData(compressionQuality: 0.6) {
            data = smaller
        }
        let width = Int((image.size.width * image.scale).rounded())
        let height = Int((image.size.height * image.scale).rounded())
        return Screenshot(jpeg: data, width: width, height: height, capturedAt: capturedAt)
    }
}
