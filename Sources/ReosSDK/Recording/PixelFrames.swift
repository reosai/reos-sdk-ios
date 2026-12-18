import Accelerate
import CoreGraphics
import CoreVideo

/// Pixel formats a recorded frame may come in: what ReplayKit hands an app
/// (bi-planar 4:2:0, full or video range) and BGRA. Anything else is
/// dropped, never encoded unmasked.
enum FramePixelFormat {
    case yuvFullRange
    case yuvVideoRange
    case bgra

    init?(_ type: OSType) {
        switch type {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: self = .yuvFullRange
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: self = .yuvVideoRange
        case kCVPixelFormatType_32BGRA: self = .bgra
        default: return nil
        }
    }

    var osType: OSType {
        switch self {
        case .yuvFullRange: return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case .yuvVideoRange: return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case .bgra: return kCVPixelFormatType_32BGRA
        }
    }

    /// #808080 in this format: luma for 4:2:0 (chroma is neutral 128).
    var maskLuma: UInt8 { self == .yuvVideoRange ? 126 : 128 }
    var blackLuma: UInt8 { self == .yuvVideoRange ? 16 : 0 }
}

/// A frame copied out of the capture buffer, scaled to the encode size, and
/// where in it the captured screen landed (a letterbox when the source
/// changed shape mid-recording).
struct ScaledFrame {
    let buffer: CVPixelBuffer
    let format: FramePixelFormat
    /// Pixels of `buffer` that hold the source image.
    let content: CGRect
    /// The source's size in pixels.
    let sourceSize: CGSize
}

/// Copies each captured frame into a buffer of our own at most
/// `maxLongEdge` long, so the capture's buffer is released at once and a
/// frame waiting for its masks costs about a megabyte, not five.
/// The output size is fixed by the first frame (the writer's track size is
/// fixed). One caller at a time.
final class FrameScaler {
    private(set) var outputSize: CGSize?
    private var format: FramePixelFormat?
    private var pool: CVPixelBufferPool?
    private let maxLongEdge: Int

    init(maxLongEdge: Int = RecordingConfig.maxLongEdge) {
        self.maxLongEdge = maxLongEdge
    }

    /// Long edge capped, aspect kept, never upscaled, both edges even.
    static func encodeSize(width: Int, height: Int, maxLongEdge: Int) -> (Int, Int) {
        guard width > 0, height > 0 else { return (2, 2) }
        let longest = max(width, height)
        let scale = longest > maxLongEdge ? Double(maxLongEdge) / Double(longest) : 1
        func even(_ value: Double) -> Int { max(2, Int(value.rounded()) & ~1) }
        return (even(Double(width) * scale), even(Double(height) * scale))
    }

    /// nil when the frame cannot be copied (unknown format, no memory); the
    /// caller drops it.
    func scale(_ source: CVPixelBuffer) -> ScaledFrame? {
        guard let sourceFormat = FramePixelFormat(CVPixelBufferGetPixelFormatType(source)) else { return nil }
        let sourceWidth = CVPixelBufferGetWidth(source)
        let sourceHeight = CVPixelBufferGetHeight(source)
        guard sourceWidth >= 2, sourceHeight >= 2 else { return nil }
        if pool == nil {
            let (width, height) = Self.encodeSize(width: sourceWidth, height: sourceHeight, maxLongEdge: maxLongEdge)
            guard let made = Self.makePool(width: width, height: height, format: sourceFormat) else { return nil }
            pool = made
            format = sourceFormat
            outputSize = CGSize(width: width, height: height)
        }
        // A later frame in another format than the first cannot share the
        // track: drop it.
        guard let pool, let format, format == sourceFormat, let outputSize else { return nil }
        var made: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let output = made else { return nil }

        let content = Self.fitRect(source: CGSize(width: sourceWidth, height: sourceHeight), into: outputSize)
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        let letterboxed = content.size != outputSize
        if letterboxed { PixelPaint.fillLocked(output, format: format, rect: nil, luma: format.blackLuma, rgb: (0, 0, 0)) }
        let ok: Bool
        switch format {
        case .bgra:
            ok = Self.scalePlane(source, plane: nil, into: output, content: content, bytesPerPixel: 4) { src, dst in
                vImageScale_ARGB8888(src, dst, nil, vImage_Flags(kvImageNoFlags))
            }
        case .yuvFullRange, .yuvVideoRange:
            let luma = Self.scalePlane(source, plane: 0, into: output, content: content, bytesPerPixel: 1) { src, dst in
                vImageScale_Planar8(src, dst, nil, vImage_Flags(kvImageNoFlags))
            }
            let chroma = Self.scalePlane(source, plane: 1, into: output, content: content, bytesPerPixel: 2) { src, dst in
                vImageScale_CbCr8(src, dst, nil, vImage_Flags(kvImageNoFlags))
            }
            ok = luma && chroma
        }
        guard ok else { return nil }
        return ScaledFrame(buffer: output, format: format, content: content, sourceSize: CGSize(width: sourceWidth, height: sourceHeight))
    }

    /// The largest rect of `source`'s aspect inside `size`, centred, on even
    /// pixels (chroma is half resolution).
    static func fitRect(source: CGSize, into size: CGSize) -> CGRect {
        let scale = min(size.width / source.width, size.height / source.height)
        var width = (source.width * scale).rounded(.down)
        var height = (source.height * scale).rounded(.down)
        width -= width.truncatingRemainder(dividingBy: 2)
        height -= height.truncatingRemainder(dividingBy: 2)
        if abs(width - size.width) <= 2 { width = size.width }
        if abs(height - size.height) <= 2 { height = size.height }
        var x = ((size.width - width) / 2).rounded(.down)
        var y = ((size.height - height) / 2).rounded(.down)
        x -= x.truncatingRemainder(dividingBy: 2)
        y -= y.truncatingRemainder(dividingBy: 2)
        return CGRect(x: x, y: y, width: max(2, width), height: max(2, height))
    }

    /// Scales one plane (nil: the only plane) of `source` into the `content`
    /// region of `output`'s same plane. Both are locked by the caller.
    private static func scalePlane(
        _ source: CVPixelBuffer,
        plane: Int?,
        into output: CVPixelBuffer,
        content: CGRect,
        bytesPerPixel: Int,
        _ scale: (UnsafePointer<vImage_Buffer>, UnsafePointer<vImage_Buffer>) -> vImage_Error
    ) -> Bool {
        let divisor = (plane ?? 0) == 1 ? 2 : 1
        guard let srcBase = plane.map({ CVPixelBufferGetBaseAddressOfPlane(source, $0) }) ?? CVPixelBufferGetBaseAddress(source),
              let dstBase = plane.map({ CVPixelBufferGetBaseAddressOfPlane(output, $0) }) ?? CVPixelBufferGetBaseAddress(output)
        else { return false }
        let srcWidth = plane.map { CVPixelBufferGetWidthOfPlane(source, $0) } ?? CVPixelBufferGetWidth(source)
        let srcHeight = plane.map { CVPixelBufferGetHeightOfPlane(source, $0) } ?? CVPixelBufferGetHeight(source)
        let srcRow = plane.map { CVPixelBufferGetBytesPerRowOfPlane(source, $0) } ?? CVPixelBufferGetBytesPerRow(source)
        let dstRow = plane.map { CVPixelBufferGetBytesPerRowOfPlane(output, $0) } ?? CVPixelBufferGetBytesPerRow(output)
        let x = Int(content.minX) / divisor
        let y = Int(content.minY) / divisor
        let width = max(1, Int(content.width) / divisor)
        let height = max(1, Int(content.height) / divisor)
        var src = vImage_Buffer(data: srcBase, height: vImagePixelCount(srcHeight), width: vImagePixelCount(srcWidth), rowBytes: srcRow)
        var dst = vImage_Buffer(
            data: dstBase.advanced(by: y * dstRow + x * bytesPerPixel),
            height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: dstRow
        )
        return scale(&src, &dst) == kvImageNoError
    }

    private static func makePool(width: Int, height: Int, format: FramePixelFormat) -> CVPixelBufferPool? {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: format.osType,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var pool: CVPixelBufferPool?
        let poolAttributes = [kCVPixelBufferPoolMinimumBufferCountKey as String: 4] as CFDictionary
        guard CVPixelBufferPoolCreate(nil, poolAttributes, attributes as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
        return pool
    }
}

/// Paints solid #808080 into a frame before it is encoded.
enum PixelPaint {
    /// `rects` in the buffer's pixels; nil paints the whole frame. False when
    /// the buffer could not be painted, so the frame must be dropped.
    @discardableResult
    static func paint(_ buffer: CVPixelBuffer, format: FramePixelFormat, rects: [CGRect]?) -> Bool {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let color = RecordingConfig.maskColor
        guard let rects else {
            return fillLocked(buffer, format: format, rect: nil, luma: format.maskLuma, rgb: color)
        }
        for rect in rects {
            guard fillLocked(buffer, format: format, rect: rect, luma: format.maskLuma, rgb: color) else { return false }
        }
        return true
    }

    /// Fills `rect` (nil: everything), grown to whole even pixels and clipped
    /// to the buffer. The buffer is locked by the caller.
    @discardableResult
    static func fillLocked(_ buffer: CVPixelBuffer, format: FramePixelFormat, rect: CGRect?, luma: UInt8, rgb: (r: UInt8, g: UInt8, b: UInt8)) -> Bool {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let area = (rect ?? CGRect(x: 0, y: 0, width: width, height: height))
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !area.isNull, !area.isEmpty else { return true }
        // Even edges, rounded outward, so the half-resolution chroma covers
        // every luma pixel it touches.
        let x0 = Int(area.minX.rounded(.down)) & ~1
        let y0 = Int(area.minY.rounded(.down)) & ~1
        let x1 = min(width, (Int(area.maxX.rounded(.up)) + 1) & ~1)
        let y1 = min(height, (Int(area.maxY.rounded(.up)) + 1) & ~1)
        guard x1 > x0, y1 > y0 else { return true }

        switch format {
        case .bgra:
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
            let row = CVPixelBufferGetBytesPerRow(buffer)
            var pixel: UInt32 = UInt32(rgb.b) | UInt32(rgb.g) << 8 | UInt32(rgb.r) << 16 | 0xFF00_0000
            for y in y0 ..< y1 {
                memset_pattern4(base.advanced(by: y * row + x0 * 4), &pixel, (x1 - x0) * 4)
            }
        case .yuvFullRange, .yuvVideoRange:
            guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)
            else { return false }
            let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let chromaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let chromaWidth = CVPixelBufferGetWidthOfPlane(buffer, 1)
            let chromaHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
            for y in y0 ..< y1 {
                memset(lumaBase.advanced(by: y * lumaRow + x0), Int32(luma), x1 - x0)
            }
            let cx0 = x0 / 2, cy0 = y0 / 2
            let cx1 = min(chromaWidth, (x1 + 1) / 2), cy1 = min(chromaHeight, (y1 + 1) / 2)
            if cx1 > cx0 {
                for y in cy0 ..< cy1 {
                    // Neutral chroma: Cb = Cr = 128.
                    memset(chromaBase.advanced(by: y * chromaRow + cx0 * 2), 128, (cx1 - cx0) * 2)
                }
            }
        }
        return true
    }
}
