import AVFoundation
import CoreMedia
import VideoToolbox
import XCTest
@testable import ReosSDK

/// The fMP4 stream, ported in spirit from the mobile
/// recorder's `FragmentWriterTests`: the ordered concatenation of fragments is
/// one playable file at the target size, the timeline starts at zero (the
/// probed duration bills), and a stream cut anywhere still demuxes up to its
/// last whole fragment (a killed app keeps what landed).
final class FragmentEncoderTests: XCTestCase {
    /// Feeds `seconds` of frames in real time (a synchronous push outruns the
    /// simulator's encoder and reads as a broken stream).
    private func encode(seconds: Double, width: Int = 590, height: Int = 1280, audio: Bool = false) -> (FragmentEncoder, FragmentSink) {
        let encoder = FragmentEncoder(includeAudio: audio)
        let sink = FragmentSink()
        encoder.onFragment = sink.append
        XCTAssertTrue(encoder.start(width: width, height: height, transform: .identity))
        let frames = Int(seconds * 30)
        var audioClock = 0.0
        for index in 0 ..< frames {
            let buffer = TestFrames.buffer(width: width, height: height, white: index % 2 == 0)
            let time = CMTime(value: CMTimeValue(index), timescale: 30)
            var appended = encoder.append(pixelBuffer: buffer, at: time)
            var waited = 0
            while !appended, waited < 40 {
                Thread.sleep(forTimeInterval: 0.005)
                waited += 1
                appended = encoder.append(pixelBuffer: buffer, at: time)
            }
            // A continuous 20 ms stream, kept up to the video.
            while audio, audioClock < Double(index + 1) / 30 {
                encoder.append(audio: TestFrames.audio(at: audioClock))
                audioClock += 0.02
            }
            Thread.sleep(forTimeInterval: 1.0 / 30)
        }
        let done = expectation(description: "finished")
        encoder.finish { done.fulfill() }
        wait(for: [done], timeout: 30)
        return (encoder, sink)
    }

    func testTheOrderedConcatenationIsOnePlayableFileAtTheTargetSize() throws {
        let (encoder, sink) = encode(seconds: 3.5)
        XCTAssertGreaterThanOrEqual(sink.all.count, 4, "an init segment and roughly one fragment per second")
        XCTAssertGreaterThan(encoder.duration, 3)
        let url = try TestMedia.write(sink.joined)
        let track = try XCTUnwrap(TestMedia.tracks(url, .video).first)
        XCTAssertEqual(TestMedia.naturalSize(track), CGSize(width: 590, height: 1280))
        XCTAssertEqual(TestMedia.duration(url), 3.5, accuracy: 0.6, "the whole recording, not the first fragment")
        let description = try XCTUnwrap(TestMedia.formatDescription(track))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), kCMVideoCodecType_H264)
    }

    func testAFragmentAloneIsNotAPlayableFile() throws {
        let (_, sink) = encode(seconds: 2.5)
        guard sink.all.count > 2 else { return XCTFail("expected an init segment and fragments") }
        let url = try TestMedia.write(sink.all[2])
        XCTAssertTrue(TestMedia.tracks(url, .video).isEmpty, "a media fragment has no moov")
    }

    /// `tfdt` on disk, the value ffprobe reads: a host-clock origin would make
    /// a 3 s recording probe as days.
    func testTheTimelineStartsAtZero() throws {
        let (_, sink) = encode(seconds: 2)
        let base = try XCTUnwrap(TestMedia.firstBaseMediaDecodeTime(in: sink.joined))
        XCTAssertLessThan(base, 600 * 60)
    }

    /// Every prefix of the stream demuxes: whole boxes up to the cut, and the
    /// frames of every whole fragment before it decode.
    func testAStreamCutAnywhereKeepsEveryWholeFragment() throws {
        let (_, sink) = encode(seconds: 4)
        let full = sink.joined
        let (boxes, complete) = TestMedia.topLevelBoxes(full)
        XCTAssertTrue(complete)
        XCTAssertEqual(boxes.first?.type, "ftyp")
        XCTAssertTrue(boxes.contains { $0.type == "moov" })
        let fragmentEnds = boxes.filter { $0.type == "mdat" }.map { $0.offset + $0.size }
        XCTAssertGreaterThanOrEqual(fragmentEnds.count, 3)

        var generator = SystemRandomNumberGenerator()
        let initEnd = boxes.first { $0.type == "moov" }.map { $0.offset + $0.size } ?? 0
        var cuts = (0 ..< 8).map { _ in Int.random(in: (initEnd + 1) ..< full.count, using: &generator) }
        cuts += fragmentEnds.dropLast()
        for cut in cuts {
            let prefix = full.prefix(cut)
            let parsed = TestMedia.topLevelBoxes(prefix)
            let wholeFragments = fragmentEnds.filter { $0 <= cut }.count
            XCTAssertEqual(parsed.boxes.filter { $0.type == "mdat" }.count, wholeFragments, "cut \(cut)")
            let url = try TestMedia.write(prefix)
            // The part of the file that is whole must decode; nothing may crash.
            let decoded = TestMedia.videoFrameCount(url)
            if wholeFragments > 0 {
                XCTAssertGreaterThan(decoded, 0, "cut \(cut): \(wholeFragments) whole fragments decoded no frame")
            }
        }
    }

    func testMicrophoneAudioIsAnAACTrack() throws {
        let (_, sink) = encode(seconds: 2, audio: true)
        let audio = try XCTUnwrap(TestMedia.tracks(try TestMedia.write(sink.joined), .audio).first, "no audio track")
        let description = try XCTUnwrap(TestMedia.formatDescription(audio))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), kAudioFormatMPEG4AAC)
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
        XCTAssertEqual(asbd.mSampleRate, 48000)
        XCTAssertEqual(asbd.mChannelsPerFrame, 1)
    }

    func testAppendIsRefusedBeforeStartAfterFinishAndOutOfOrder() {
        let encoder = FragmentEncoder(includeAudio: false)
        let buffer = TestFrames.buffer(width: 64, height: 64)
        XCTAssertFalse(encoder.append(pixelBuffer: buffer, at: .zero), "not started")
        XCTAssertTrue(encoder.start(width: 64, height: 64, transform: .identity))
        XCTAssertTrue(encoder.append(pixelBuffer: buffer, at: CMTime(value: 1, timescale: 30)))
        XCTAssertFalse(encoder.append(pixelBuffer: buffer, at: CMTime(value: 1, timescale: 30)), "not after the last frame")
        let done = expectation(description: "finished")
        encoder.finish { done.fulfill() }
        wait(for: [done], timeout: 10)
        // After markAsFinished AVFoundation raises an exception Swift cannot
        // catch: the guard is what keeps the host alive.
        XCTAssertFalse(encoder.append(pixelBuffer: buffer, at: CMTime(value: 5, timescale: 30)))
        XCTAssertFalse(encoder.append(audio: TestFrames.audio(at: 1)))
        let again = expectation(description: "idempotent")
        encoder.finish { again.fulfill() }
        wait(for: [again], timeout: 1)
    }

    /// AVFoundation logs an unknown compression key and carries on; the
    /// keyframe cadence is what lets fragments cut every second.
    func testCompressionPropertiesAreSupportedByTheH264Encoder() throws {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 590, height: 1280, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        guard status == noErr, let session else { throw XCTSkip("no H.264 encoder here (status \(status))") }
        defer { VTCompressionSessionInvalidate(session) }
        var supported: CFDictionary?
        guard VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &supported) == noErr,
              let keys = (supported as? [String: Any])?.keys
        else { throw XCTSkip("no supported property dictionary") }
        let names = Set(keys)
        XCTAssertTrue(names.contains("MaxKeyFrameInterval") || names.contains("MaxKeyFrameIntervalDuration"))
        for key in ["AverageBitRate", "AllowFrameReordering", "ProfileLevel", "ExpectedFrameRate"] {
            XCTAssertTrue(names.contains(key), key)
        }
    }

    // MARK: - Geometry

    func testEncodeSizeCapsTheLongEdgeKeepsAspectAndIsEven() {
        XCTAssertEqual(FrameScaler.encodeSize(width: 1290, height: 2796, maxLongEdge: 1280).0, 590)
        XCTAssertEqual(FrameScaler.encodeSize(width: 1290, height: 2796, maxLongEdge: 1280).1, 1280)
        XCTAssertEqual(FrameScaler.encodeSize(width: 2796, height: 1290, maxLongEdge: 1280).0, 1280)
        XCTAssertEqual(FrameScaler.encodeSize(width: 640, height: 480, maxLongEdge: 1280).0, 640, "never upscaled")
        for width in stride(from: 101, through: 3001, by: 97) {
            let (w, h) = FrameScaler.encodeSize(width: width, height: 2 * width + 1, maxLongEdge: 1280)
            XCTAssertEqual(w % 2, 0)
            XCTAssertEqual(h % 2, 0)
            XCTAssertLessThanOrEqual(max(w, h), 1280)
        }
    }

    func testOrientationTransforms() {
        XCTAssertEqual(FragmentEncoder.transform(for: .up), .identity)
        XCTAssertEqual(FragmentEncoder.transform(for: .down), CGAffineTransform(rotationAngle: .pi))
        XCTAssertEqual(FragmentEncoder.transform(for: .left), CGAffineTransform(rotationAngle: .pi / 2))
        XCTAssertEqual(FragmentEncoder.transform(for: .right), CGAffineTransform(rotationAngle: -.pi / 2))
    }
}
