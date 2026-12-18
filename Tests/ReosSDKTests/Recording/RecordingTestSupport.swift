import AVFoundation
import CoreMedia
import XCTest
@testable import ReosSDK

/// Synthetic frames and audio, standing in for ReplayKit, which delivers
/// nothing on the simulator.
enum TestFrames {
    /// A buffer of `format`, every pixel `fill` (BGRA) or the matching luma
    /// with neutral chroma (YUV).
    static func buffer(width: Int, height: Int, format: FramePixelFormat = .bgra, white: Bool = true) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        CVPixelBufferCreate(nil, width, height, format.osType, attributes as CFDictionary, &buffer)
        let pixel = buffer!
        CVPixelBufferLockBaseAddress(pixel, [])
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        switch format {
        case .bgra:
            let base = CVPixelBufferGetBaseAddress(pixel)!
            memset(base, white ? 255 : 0, CVPixelBufferGetBytesPerRow(pixel) * height)
        case .yuvFullRange, .yuvVideoRange:
            let luma: Int32 = white ? (format == .yuvVideoRange ? 235 : 255) : Int32(format.blackLuma)
            memset(CVPixelBufferGetBaseAddressOfPlane(pixel, 0)!, luma, CVPixelBufferGetBytesPerRowOfPlane(pixel, 0) * height)
            memset(CVPixelBufferGetBaseAddressOfPlane(pixel, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(pixel, 1) * CVPixelBufferGetHeightOfPlane(pixel, 1))
        }
        return pixel
    }

    static func sample(_ buffer: CVPixelBuffer, at seconds: Double) -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample!
    }

    /// 20 ms of a 440 Hz tone, 48 kHz mono 16-bit, at `seconds`.
    static func audio(at seconds: Double) -> CMSampleBuffer {
        let frames = 960
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        var samples = [Int16](repeating: 0, count: frames)
        for index in 0 ..< frames {
            samples[index] = Int16(8000 * sin(2 * Double.pi * 440 * (seconds + Double(index) / 48000)))
        }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: frames * 2, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: frames * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        samples.withUnsafeBytes { raw in
            _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: frames * 2)
        }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: frames,
            presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 48000), packetDescriptions: nil, sampleBufferOut: &sample
        )
        return sample!
    }

    /// BGRA value at (x, y) of a BGRA buffer.
    static func bgra(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (b: UInt8, g: UInt8, r: UInt8) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBaseAddress(buffer)!.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
        return (row[x * 4], row[x * 4 + 1], row[x * 4 + 2])
    }

    /// Luma and (Cb, Cr) at (x, y) of a bi-planar buffer.
    static func yuv(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (y: UInt8, cb: UInt8, cr: UInt8) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.advanced(by: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.advanced(by: (y / 2) * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        return (luma[x], chroma[(x / 2) * 2], chroma[(x / 2) * 2 + 1])
    }
}

/// fMP4 on disk and back.
enum TestMedia {
    static func write(_ data: Data, name: String = UUID().uuidString) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(name).mp4")
        try data.write(to: url)
        return url
    }

    /// Runs async AVFoundation loading from a synchronous test (the tests
    /// also wait on expectations, which async tests cannot on iOS 15).
    static func blocking<T>(_ body: @escaping () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        let box = Locked<Result<T, Error>?>(nil)
        Task.detached {
            let result: Result<T, Error>
            do { result = .success(try await body()) } catch { result = .failure(error) }
            box.write { $0 = result }
            semaphore.signal()
        }
        semaphore.wait()
        return try box.read { $0! }.get()
    }

    static func tracks(_ url: URL, _ type: AVMediaType) -> [AVAssetTrack] {
        (try? blocking { try await AVURLAsset(url: url).loadTracks(withMediaType: type) }) ?? []
    }

    static func duration(_ url: URL) -> Double {
        (try? blocking { CMTimeGetSeconds(try await AVURLAsset(url: url).load(.duration)) }) ?? 0
    }

    static func naturalSize(_ track: AVAssetTrack) -> CGSize {
        (try? blocking { try await track.load(.naturalSize) }) ?? .zero
    }

    static func formatDescription(_ track: AVAssetTrack) -> CMFormatDescription? {
        (try? blocking { try await track.load(.formatDescriptions) })?.first
    }

    /// Every decoded video frame as BGRA, in order.
    static func decodeFrames(_ url: URL) throws -> [CVPixelBuffer] {
        let asset = AVURLAsset(url: url)
        guard let track = (try? blocking { try await asset.loadTracks(withMediaType: .video) })?.first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var frames: [CVPixelBuffer] = []
        while let sample = output.copyNextSampleBuffer() {
            if let image = CMSampleBufferGetImageBuffer(sample) { frames.append(image) }
        }
        return frames
    }

    static func videoFrameCount(_ url: URL) -> Int {
        let asset = AVURLAsset(url: url)
        guard let track = (try? blocking { try await asset.loadTracks(withMediaType: .video) })?.first,
              let reader = try? AVAssetReader(asset: asset) else { return 0 }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            count += CMSampleBufferGetNumSamples(sample)
        }
        return count
    }

    /// Top-level boxes: (type, offset, size); stops at the first box that
    /// does not fit (a truncated tail).
    static func topLevelBoxes(_ data: Data) -> (boxes: [(type: String, offset: Int, size: Int)], complete: Bool) {
        var boxes: [(String, Int, Int)] = []
        var cursor = 0
        while cursor + 8 <= data.count {
            let size = Int(be32(data, cursor))
            let type = String(decoding: data[cursor + 4 ..< cursor + 8], as: UTF8.self)
            guard size >= 8, cursor + size <= data.count else { return (boxes, false) }
            boxes.append((type, cursor, size))
            cursor += size
        }
        return (boxes, cursor == data.count)
    }

    static func be32(_ data: Data, _ offset: Int) -> UInt32 {
        data[offset ..< offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    /// The first `moof/traf/tfdt` baseMediaDecodeTime (mobile FragmentWriterTests).
    static func firstBaseMediaDecodeTime(in data: Data) -> UInt64? {
        func walk(_ start: Int, _ end: Int, wanted: [String]) -> Int? {
            var cursor = start
            while cursor + 8 <= end {
                let size = Int(be32(data, cursor))
                let type = String(decoding: data[cursor + 4 ..< cursor + 8], as: UTF8.self)
                let box = size == 0 ? end - cursor : size
                guard box >= 8, cursor + box <= end else { return nil }
                if type == wanted[0] {
                    if wanted.count == 1 { return cursor + 8 }
                    if let inner = walk(cursor + 8, cursor + box, wanted: Array(wanted.dropFirst())) { return inner }
                }
                cursor += box
            }
            return nil
        }
        guard let payload = walk(0, data.count, wanted: ["moof", "traf", "tfdt"]), payload + 12 <= data.count else { return nil }
        if data[payload] == 1 {
            return (UInt64(be32(data, payload + 4)) << 32) | UInt64(be32(data, payload + 8))
        }
        return UInt64(be32(data, payload + 4))
    }
}

/// Collects an encoder's fragments.
final class FragmentSink {
    private let fragments = Locked<[Data]>([])
    var all: [Data] { fragments.read { $0 } }
    var joined: Data { all.reduce(into: Data()) { $0.append($1) } }
    func append(_ data: Data) { fragments.write { $0.append(data) } }
}

/// A scripted uploader DO: answers ops in memory, keeps every part's bytes,
/// and can be told to fail an op a number of times.
final class FakeUploaderTransport: UploaderTransport {
    struct Call: Equatable {
        let name: String
        let partNumber: Int?
        let segmentIndex: Int?
    }

    private let state = Locked(State())
    private struct State {
        var calls: [Call] = []
        var parts: [Int: Data] = [:]
        var partsBySegment: [Int: [Int: Data]] = [:]
        var segment: Int?
        var partSize = 0
        var failures: [String: [UploaderError]] = [:]
        var finalizedOnHeartbeat: ServerSessionStatus?
        var expectedSegment: Int?
        var nextSegmentIndex = 0
        var heartbeatTimes: [Date] = []
        var completeBodies: [(Int, CompleteReason)] = []
        var keepsTails = false
        var tails: [(slot: Int, tailOf: Int, data: Data)] = []
        var held: Set<String> = []
        var waiting: Set<String> = []
    }

    init(partSize: Int) {
        state.write { $0.partSize = partSize }
    }

    var calls: [Call] { state.read { $0.calls } }
    var names: [String] { calls.map(\.name) }
    var heartbeatCount: Int { state.read { $0.heartbeatTimes.count } }
    var completes: [(Int, CompleteReason)] { state.read { $0.completeBodies } }
    var tails: [(slot: Int, tailOf: Int, data: Data)] { state.read { $0.tails } }

    /// `initiate` answers `tailCheckpoints: true`.
    func keepTails() { state.write { $0.keepsTails = true } }

    /// Bytes of a segment's parts, in part order.
    func uploaded(segment: Int? = nil) -> Data {
        state.read { s in
            let parts = segment.map { s.partsBySegment[$0] ?? [:] } ?? s.parts
            return parts.keys.sorted().reduce(into: Data()) { $0.append(parts[$1]!) }
        }
    }

    func partSizes(segment: Int? = nil) -> [Int] {
        state.read { s in
            let parts = segment.map { s.partsBySegment[$0] ?? [:] } ?? s.parts
            return parts.keys.sorted().map { parts[$0]!.count }
        }
    }

    /// The next `count` attempts of `op` throw `error`.
    func fail(_ op: String, with error: UploaderError, times count: Int = 1) {
        state.write { $0.failures[op, default: []] += Array(repeating: error, count: count) }
    }

    func finalizeOnHeartbeat(_ status: ServerSessionStatus) {
        state.write { $0.finalizedOnHeartbeat = status }
    }

    /// The server expects this index on the next segmented `initiate`.
    func expectSegment(_ index: Int) {
        state.write { $0.expectedSegment = index; $0.nextSegmentIndex = index }
    }

    /// `op` waits until `release(op)`.
    func hold(_ op: String) { state.write { _ = $0.held.insert(op) } }
    func release(_ op: String) { state.write { _ = $0.held.remove(op) } }
    /// A held `op` was called and waits.
    func isWaiting(_ op: String) -> Bool { state.read { $0.waiting.contains(op) } }

    func perform(_ op: UploaderOp) async throws -> UploaderResult {
        while state.read({ $0.held.contains(op.name) }) {
            state.write { _ = $0.waiting.insert(op.name) }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        state.write { _ = $0.waiting.remove(op.name) }
        return try state.write { s -> Result<UploaderResult, Error> in Result {
            var segmentIndex: Int?
            if case let .initiate(index, _) = op { segmentIndex = index }
            var partNumber: Int?
            switch op {
            case let .signPart(number), let .recordPart(number, _), let .recordTail(number, _, _): partNumber = number
            default: break
            }
            s.calls.append(Call(name: op.name, partNumber: partNumber, segmentIndex: segmentIndex))
            if var queue = s.failures[op.name], !queue.isEmpty {
                let error = queue.removeFirst()
                s.failures[op.name] = queue
                throw error
            }
            var result = UploaderResult()
            switch op {
            case let .initiate(index, _):
                if let index, let expected = s.expectedSegment, index != expected {
                    throw UploaderError.http(status: 409, code: "segment_mismatch", serverStatus: nil, nextSegmentIndex: expected)
                }
                s.segment = index
                s.expectedSegment = nil
                result.uploadId = "u"
                result.partSize = s.partSize
                result.nextPartNumber = 1
                result.tailCheckpoints = s.keepsTails ? true : nil
            case let .signPart(number):
                result.url = URL(string: "https://r2.test/part/\(s.segment.map(String.init) ?? "single")/\(number)")
            case .recordPart:
                result.ok = true
            case let .recordTail(slot, _, tailOf):
                // A checkpoint is not a part of the stream.
                let data = s.parts.removeValue(forKey: slot) ?? Data()
                s.tails.append((slot, tailOf, data))
                result.ok = true
            case .heartbeat:
                s.heartbeatTimes.append(Date())
                if let status = s.finalizedOnHeartbeat { result.status = status }
            case let .complete(duration, reason):
                s.completeBodies.append((duration, reason))
            case .closeSegment:
                s.nextSegmentIndex = (s.segment ?? 0) + 1
                result.nextSegmentIndex = s.nextSegmentIndex
            case .status:
                result.nextSegmentIndex = s.nextSegmentIndex
                result.status = .betweenSegments
            case .clientLeaving:
                break
            }
            return result
        } }.get()
    }

    func putPart(fileURL: URL, to url: URL) async throws -> String {
        let data = try Data(contentsOf: fileURL)
        let number = Int(url.lastPathComponent)!
        let key = url.deletingLastPathComponent().lastPathComponent
        try state.write { s -> Result<Void, Error> in Result {
            s.calls.append(Call(name: "put", partNumber: number, segmentIndex: nil))
            if var queue = s.failures["put"], !queue.isEmpty {
                let error = queue.removeFirst()
                s.failures["put"] = queue
                throw error
            }
            if key == "single" { s.parts[number] = data } else { s.partsBySegment[Int(key)!, default: [:]][number] = data }
        } }.get()
        return "\"etag-\(number)\""
    }
}

extension XCTestCase {
    /// Spins the main run loop until `condition` (main-thread callbacks run).
    func spin(until condition: () -> Bool, timeout: TimeInterval, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("condition not met within \(timeout) s", file: file, line: line)
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}
