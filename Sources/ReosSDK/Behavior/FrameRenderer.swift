import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Draws one masked frame of the app: `UIWindow.drawHierarchy(in:afterScreenUpdates: false)` of the
/// app's windows on the main thread, never ReplayKit, so there is no prompt
/// and no indicator. Every masked region is painted an opaque box in the
/// same drawing pass, before the image exists outside this function; under
/// `strict` the frame is a wireframe drawn from the view tree and no pixel
/// of the app is read at all. JPEG encoding runs off the main thread on the
/// already masked image.
enum FrameRenderer {
    static let maskColor = UIColor(white: 0.5, alpha: 1)
    static let wireBackground = UIColor(white: 0.97, alpha: 1)
    static let wireBox = UIColor(white: 0.82, alpha: 1)
    static let wireText = UIColor(white: 0.72, alpha: 1)
    static let wireImage = UIColor(white: 0.88, alpha: 1)

    struct Rendered {
        let image: CGImage
        let width: Int
        let height: Int
        let wireframe: Bool
        /// The canvas in points (the viewport).
        let points: CGSize
        let signature: Int
        /// Main-thread time spent, seconds.
        let cost: CFTimeInterval
    }

    /// The pixel size of a frame for a canvas of `points`: short side
    /// `shortSide`, long side ≤ `longMax`, short side ≥ 120; nil when the
    /// window cannot make one within those limits.
    static func pixelSize(points: CGSize, shortSide: Int, longMax: Int = 1280, shortMin: Int = 120) -> (Int, Int)? {
        guard points.width >= 1, points.height >= 1 else { return nil }
        let short = min(points.width, points.height)
        let long = max(points.width, points.height)
        var scale = CGFloat(shortSide) / short
        if long * scale > CGFloat(longMax) { scale = CGFloat(longMax) / long }
        let w = Int((points.width * scale).rounded(.down))
        let h = Int((points.height * scale).rounded(.down))
        guard min(w, h) >= shortMin, max(w, h) <= longMax else { return nil }
        return (w, h)
    }

    /// The app's windows that make a frame, bottom to top: the foreground
    /// scene's visible windows. The SDK's own window is included (its web
    /// content is painted out).
    static func captureWindows() -> [UIWindow] {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return [] }
        return scene.windows
            .filter { !$0.isHidden && $0.alpha > 0.01 && $0.bounds.width >= 1 && $0.bounds.height >= 1 }
            .sorted { $0.windowLevel < $1.windowLevel }
    }

    /// The canvas: the scene's screen bounds in points, in its current
    /// interface orientation.
    static func canvas(for windows: [UIWindow]) -> CGSize? {
        guard let first = windows.first else { return nil }
        let size = first.windowScene?.coordinateSpace.bounds.size ?? first.screen.bounds.size
        return size.width >= 1 && size.height >= 1 ? size : nil
    }

    /// Main thread. `render`, masked also where a view turns out to have been
    /// fading in (`MaskTracker.settle`); completes at once without one.
    static func capture(
        windows: [UIWindow],
        masking: MaskingConfig,
        shortSide: Int,
        longMax: Int = 1280,
        keyboard: CGRect?,
        completion: @escaping (Rendered?) -> Void
    ) {
        guard let rendered = render(windows: windows, masking: masking, shortSide: shortSide, longMax: longMax, keyboard: keyboard) else {
            return completion(nil)
        }
        let doubts = rendered.wireframe ? [] : MaskTracker.shared.doubts(in: windows) + MaskTracker.replay.doubts(in: windows)
        MaskTracker.settle(doubts) { late in
            completion(CaptureEngine.paint(late.map { $0.rect.offsetBy(dx: $0.window.frame.minX, dy: $0.window.frame.minY) }, over: rendered))
        }
    }

    /// Main thread. One masked frame, or nil when there is nothing to draw.
    static func render(
        windows: [UIWindow],
        masking: MaskingConfig,
        shortSide: Int,
        longMax: Int = 1280,
        keyboard: CGRect?,
        extraMasks: [CGRect] = []
    ) -> Rendered? {
        guard Thread.isMainThread else { return nil }
        let started = CACurrentMediaTime()
        guard let points = canvas(for: windows), let (w, h) = pixelSize(points: points, shortSide: shortSide, longMax: longMax) else { return nil }
        let wireframe = masking.preset == .strict
        // A picture of a masked view that is gone may be anywhere: no frame
        // now, the player holds the one before. A wireframe draws no picture.
        if !wireframe, [MaskTracker.shared, .replay].contains(where: { $0.state() != .none }) { return nil }
        let walk = ViewInspector.walk(windows: windows, masking: masking, wireframe: wireframe, keyboard: keyboard)
        let sx = CGFloat(w) / points.width
        let sy = CGFloat(h) / points.height
        let pixels = CGRect(x: 0, y: 0, width: w, height: h)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(bounds: pixels, format: format).image { context in
            let cg = context.cgContext
            if wireframe {
                drawWireframe(walk.wire, in: cg, canvas: pixels, sx: sx, sy: sy)
            } else {
                UIColor.white.setFill()
                cg.fill(pixels)
                for window in windows {
                    let rect = CGRect(x: window.frame.minX * sx, y: window.frame.minY * sy, width: window.bounds.width * sx, height: window.bounds.height * sy)
                    if !window.drawHierarchy(in: rect, afterScreenUpdates: false) {
                        cg.saveGState()
                        cg.translateBy(x: rect.minX, y: rect.minY)
                        cg.scaleBy(x: sx, y: sy)
                        window.layer.render(in: cg)
                        cg.restoreGState()
                    }
                }
            }
            maskColor.setFill()
            for rect in walk.masks + extraMasks {
                // Outset by a pixel so anti-aliased edges cannot leak.
                let r = CGRect(x: rect.minX * sx, y: rect.minY * sy, width: rect.width * sx, height: rect.height * sy)
                cg.fill(r.insetBy(dx: -1, dy: -1).integral)
            }
        }
        guard let cgImage = image.cgImage, cgImage.width == w, cgImage.height == h else { return nil }
        return Rendered(
            image: cgImage,
            width: w,
            height: h,
            wireframe: wireframe,
            points: points,
            signature: walk.signature,
            cost: CACurrentMediaTime() - started
        )
    }

    private static func drawWireframe(_ items: [ViewInspector.WireItem], in cg: CGContext, canvas: CGRect, sx: CGFloat, sy: CGFloat) {
        wireBackground.setFill()
        cg.fill(canvas)
        cg.setLineWidth(1)
        for item in items {
            let r = CGRect(x: item.rect.minX * sx, y: item.rect.minY * sy, width: item.rect.width * sx, height: item.rect.height * sy).integral
            guard r.width >= 1, r.height >= 1 else { continue }
            switch item.kind {
            case .box:
                wireBox.setStroke()
                cg.stroke(r.insetBy(dx: 0.5, dy: 0.5))
            case .image:
                wireImage.setFill()
                cg.fill(r)
            case .text:
                // A grey bar where the text sits, never the text.
                let barHeight = max(2, min(r.height * 0.6, 10 * sy))
                wireText.setFill()
                cg.fill(CGRect(x: r.minX, y: r.midY - barHeight / 2, width: max(2, r.width * 0.8), height: barHeight))
            }
        }
    }

    /// Any thread. A baseline JPEG of `image` at `quality`, encoded again
    /// lower while over `maxBytes`; nil when it never fits (the frame is
    /// skipped, never sent over the limit).
    static func jpeg(_ image: CGImage, quality: Double, maxBytes: Int) -> Data? {
        var q = quality
        for _ in 0 ..< 3 {
            guard let data = encodeJPEG(image, quality: q) else { return nil }
            if data.count <= maxBytes { return data }
            q *= 0.6
        }
        return nil
    }

    static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
