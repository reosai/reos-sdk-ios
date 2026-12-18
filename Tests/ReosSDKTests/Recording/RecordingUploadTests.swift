import Foundation
import XCTest
@testable import ReosSDK

/// The native upload against a scripted uploader DO:
/// op order, exact part sizes, the bytes that land, retries, segments, the
/// heartbeat, and the failure taxonomy (ported from the mobile recorder's
/// `UploaderProtocolTests`).
final class RecordingUploadTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("upload-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private let noSleep: (TimeInterval) async -> Void = { _ in await Task.yield() }

    private func bytes(_ count: Int, seed: Int) -> Data {
        Data((0 ..< count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed) })
    }

    private func run(_ segment: SegmentUpload, index: Int? = nil) -> SegmentUpload.Outcome {
        var outcome: SegmentUpload.Outcome?
        let done = expectation(description: "run")
        Task {
            outcome = await segment.run(segmentIndex: index)
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        return outcome ?? .failed(.transport("timeout"))
    }

    // MARK: - One upload

    func testUploadsExactPartsInOrderThenCompletes() {
        let transport = FakeUploaderTransport(partSize: 1000)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: true, partSize: 1000, pollInterval: 0.01, sleeper: noSleep)
        var stream = Data()
        for index in 0 ..< 13 {
            let fragment = bytes(150 + index * 37, seed: index)
            stream.append(fragment)
            XCTAssertTrue(segment.append(fragment: fragment))
        }
        segment.close(durationMs: 4200, reason: .userStop, endsRecording: true)
        XCTAssertEqual(run(segment), .completed)

        XCTAssertEqual(transport.uploaded(), stream, "the parts are the stream, byte for byte")
        let sizes = transport.partSizes()
        XCTAssertTrue(sizes.dropLast().allSatisfy { $0 == 1000 }, "\(sizes)")
        XCTAssertLessThanOrEqual(sizes.last ?? 0, 1000)
        // initiate, then sign/put/record per part strictly in sequence, then complete.
        let names = transport.names
        XCTAssertEqual(names.first, "initiate")
        XCTAssertEqual(names.last, "complete")
        let partOps = names.dropFirst().dropLast()
        XCTAssertEqual(Array(partOps), Array(repeating: ["sign_part", "put", "record_part"], count: sizes.count).flatMap { $0 })
        XCTAssertEqual(transport.calls.filter { $0.name == "record_part" }.map(\.partNumber), Array(1 ... sizes.count).map { Optional($0) })
        XCTAssertEqual(transport.completes.first?.0, 4200)
        XCTAssertEqual(transport.completes.first?.1, .userStop)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "nothing left on disk")
    }

    func testTheRealPartSizeIsFiveMiB() {
        XCTAssertEqual(RecordingConfig.partSize, 5 * 1024 * 1024)
        let transport = FakeUploaderTransport(partSize: RecordingConfig.partSize)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, pollInterval: 0.01, sleeper: noSleep)
        for index in 0 ..< 12 { segment.append(fragment: bytes(1024 * 1024 + 7, seed: index)) }
        segment.close(durationMs: 1, reason: .userStop, endsRecording: true)
        XCTAssertEqual(run(segment), .completed)
        XCTAssertEqual(transport.partSizes(), [5 * 1024 * 1024, 5 * 1024 * 1024, 2 * 1024 * 1024 + 84])
    }

    func testTransientFailuresAreRetriedWithoutDuplicatingParts() {
        let transport = FakeUploaderTransport(partSize: 100)
        transport.fail("sign_part", with: .http(status: 503, code: nil, serverStatus: nil), times: 2)
        transport.fail("put", with: .transport("offline"), times: 1)
        transport.fail("record_part", with: .http(status: 429, code: nil, serverStatus: nil), times: 1)
        transport.fail("complete", with: .transport("offline"), times: 1)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        let stream = bytes(350, seed: 3)
        segment.append(fragment: stream)
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        XCTAssertEqual(run(segment), .completed)
        XCTAssertEqual(transport.uploaded(), stream)
        XCTAssertEqual(transport.partSizes(), [100, 100, 100, 50])
    }

    func testAConflictIsNotRetriedAndNothingIsAborted() {
        let transport = FakeUploaderTransport(partSize: 100)
        transport.fail("sign_part", with: .http(status: 409, code: "owned_by_other_client", serverStatus: nil), times: 10)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        segment.append(fragment: bytes(250, seed: 1))
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        guard case .failed = run(segment) else { return XCTFail("expected a failure") }
        XCTAssertEqual(transport.names.filter { $0 == "sign_part" }.count, 1)
        XCTAssertFalse(transport.names.contains("abort"))
    }

    func testRepeatedAuthFailuresGiveUp() {
        let transport = FakeUploaderTransport(partSize: 100)
        transport.fail("sign_part", with: .http(status: 403, code: nil, serverStatus: nil), times: 50)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        segment.append(fragment: bytes(150, seed: 1))
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        guard case .failed = run(segment) else { return XCTFail("expected a failure") }
        XCTAssertEqual(transport.names.filter { $0 == "sign_part" }.count, RecordingConfig.maxAuthFailures)
    }

    func testAServerThatFinalizedEndsTheUpload() {
        let transport = FakeUploaderTransport(partSize: 100)
        transport.fail("record_part", with: .http(status: 409, code: "finalized", serverStatus: .processing), times: 1)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        segment.append(fragment: bytes(250, seed: 1))
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        guard case let .finalizedByServer(status, unsent) = run(segment) else { return XCTFail("expected finalized") }
        XCTAssertEqual(status, .processing)
        XCTAssertGreaterThan(unsent, 0)
        XCTAssertEqual(RecordingUploader.result(of: .finalizedByServer(status, unsentBytes: unsent)), .uploadedPartially, "saved, shorter than captured")
        XCTAssertEqual(RecordingUploader.result(of: .finalizedByServer(.completed, unsentBytes: 0)), .uploaded)
        XCTAssertEqual(RecordingUploader.result(of: .finalizedByServer(.failed, unsentBytes: 0)), .failed)
    }

    func testAStaleWriterOnCompleteMeansEveryByteLanded() {
        let transport = FakeUploaderTransport(partSize: 100)
        transport.fail("complete", with: .http(status: 409, code: "stale_writer", serverStatus: nil), times: 1)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        segment.append(fragment: bytes(150, seed: 1))
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        XCTAssertEqual(run(segment), .completed)
    }

    func testTheUnsentTailIsCheckpointedToASlotOfItsOwn() {
        let transport = FakeUploaderTransport(partSize: 100)
        transport.keepTails()
        let clock = Locked(Date(timeIntervalSince1970: 1000))
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100,
                                    pollInterval: 0.01, now: { clock.read { $0 } }, sleeper: noSleep)
        let a = bytes(130, seed: 1)
        segment.append(fragment: a)
        var outcome: SegmentUpload.Outcome?
        let done = expectation(description: "run")
        Task {
            outcome = await segment.run(segmentIndex: nil)
            done.fulfill()
        }
        // Part 1 goes out; 30 bytes wait. Nothing is due before 30 s.
        spin(until: { transport.names.contains("record_part") }, timeout: 5)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(transport.tails.isEmpty)
        clock.write { $0 += 31 }
        spin(until: { !transport.tails.isEmpty }, timeout: 5)
        let tail = transport.tails[0]
        XCTAssertTrue((TailSlots.first ... TailSlots.last).contains(tail.slot))
        XCTAssertEqual(tail.tailOf, 2, "the start of the next part")
        XCTAssertEqual(tail.data, a.suffix(30))
        // Unchanged tail: no second checkpoint.
        clock.write { $0 += 31 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(transport.tails.count, 1)
        // A failed checkpoint is not a failed upload.
        segment.append(fragment: bytes(20, seed: 2))
        transport.fail("put", with: .transport("offline"), times: 1)
        clock.write { $0 += 31 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        wait(for: [done], timeout: 10)
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(transport.uploaded(), a + bytes(20, seed: 2), "the parts are still the stream")
        XCTAssertEqual(transport.partSizes(), [100, 50])
    }

    func testNoCheckpointsWhenTheServerDoesNotKeepThem() {
        let transport = FakeUploaderTransport(partSize: 100)
        let clock = Locked(Date(timeIntervalSince1970: 1000))
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100,
                                    pollInterval: 0.01, now: { clock.read { $0 } }, sleeper: noSleep)
        segment.append(fragment: bytes(30, seed: 1))
        let done = expectation(description: "run")
        Task {
            _ = await segment.run(segmentIndex: nil)
            done.fulfill()
        }
        spin(until: { transport.names.contains("initiate") }, timeout: 5)
        clock.write { $0 += 120 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        wait(for: [done], timeout: 10)
        XCTAssertTrue(transport.tails.isEmpty)
        XCTAssertEqual(transport.calls.filter { $0.name == "sign_part" }.map(\.partNumber), [1])
    }

    func testTheServersPartSizeWins() {
        let transport = FakeUploaderTransport(partSize: 64)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        segment.append(fragment: bytes(200, seed: 1))
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        XCTAssertEqual(run(segment), .completed)
        XCTAssertEqual(transport.partSizes(), [64, 64, 64, 8])
    }

    /// A part that cannot be assembled (a fragment unreadable, storage
    /// full) never crashes the host and never sends a short or later part:
    /// capture is told to stop, and once it closed the stream the upload
    /// ends with what landed, as stopped by the system.
    func testAPartThatCannotBeAssembledEndsWithWhatLanded() throws {
        let transport = FakeUploaderTransport(partSize: 100)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        segment.append(fragment: bytes(60, seed: 1))
        segment.append(fragment: bytes(80, seed: 2))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("fragments/000001.m4s"))
        var outcome: SegmentUpload.Outcome?
        let done = expectation(description: "run")
        Task {
            outcome = await segment.run(segmentIndex: nil)
            done.fulfill()
        }
        spin(until: { segment.didFailToWrite }, timeout: 5)
        XCTAssertTrue(segment.didDropBytes)
        XCTAssertFalse(segment.append(fragment: bytes(10, seed: 3)), "capture must stop")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(transport.names.contains("complete"), "not while capture still runs")
        // The recorder's guard stops capture and closes the stream.
        segment.close(durationMs: 2500, reason: .userStop, endsRecording: true)
        wait(for: [done], timeout: 10)
        XCTAssertEqual(outcome, .completed)
        XCTAssertFalse(transport.names.contains("sign_part"))
        XCTAssertEqual(transport.completes.first?.0, 2500, "the real duration")
        XCTAssertEqual(transport.completes.first?.1, .shareStopped)
    }

    func testATailThatCannotBeAssembledKeepsTheWholeParts() throws {
        let transport = FakeUploaderTransport(partSize: 100)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        let a = bytes(120, seed: 1)
        segment.append(fragment: a)
        segment.append(fragment: bytes(30, seed: 2))
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("fragments/000001.m4s"))
        XCTAssertEqual(run(segment), .completed)
        XCTAssertEqual(transport.partSizes(), [100])
        XCTAssertEqual(transport.uploaded(), a.prefix(100))
        XCTAssertEqual(transport.completes.first?.0, 10)
        XCTAssertEqual(transport.completes.first?.1, .shareStopped, "not a normal stop: the tail was dropped")
        XCTAssertTrue(segment.didDropBytes)
    }

    /// A fragment that cannot be stored during the stop's flush: the bytes
    /// before it upload, and the recording ends as stopped by the system.
    func testAFragmentLostInTheFinalFlushEndsAsStoppedByTheSystem() throws {
        let transport = FakeUploaderTransport(partSize: 100)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        let a = bytes(50, seed: 1)
        segment.append(fragment: a)
        // Storage gone: the fragments directory cannot take another file.
        let fragments = directory.appendingPathComponent("fragments")
        try FileManager.default.removeItem(at: fragments)
        try Data().write(to: fragments)
        XCTAssertFalse(segment.append(fragment: bytes(20, seed: 2)))
        try FileManager.default.removeItem(at: fragments)
        try FileManager.default.createDirectory(at: fragments, withIntermediateDirectories: true)
        try a.write(to: fragments.appendingPathComponent("000000.m4s"))
        segment.close(durationMs: 900, reason: .userStop, endsRecording: true)
        XCTAssertEqual(run(segment), .completed)
        XCTAssertEqual(transport.uploaded(), a)
        XCTAssertEqual(transport.completes.first?.1, .shareStopped)
        XCTAssertTrue(segment.didDropBytes)
    }

    /// The recording then reports itself as saved but shorter than captured.
    func testDroppedBytesMakeTheRecordingPartial() throws {
        let transport = FakeUploaderTransport(partSize: 100)
        let uploader = RecordingUploader(transport: transport, directory: directory, segmented: false, heartbeatInterval: 60, sleeper: noSleep, segmentPollInterval: 0.01)
        let segment = uploader.beginSegment(webcamCaptured: false)
        segment.append(fragment: bytes(120, seed: 1))
        segment.append(fragment: bytes(30, seed: 2))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("seg-0/fragments/000001.m4s"))
        var result: RecordingUploader.Result?
        let done = expectation(description: "finish")
        uploader.finish(durationMs: 10, reason: .userStop, current: segment) {
            result = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(result, .uploadedPartially)
    }

    func testAppendAfterCloseIsRefused() {
        let segment = SegmentUpload(directory: directory, transport: FakeUploaderTransport(partSize: 100), webcamCaptured: false, partSize: 100)
        segment.close(durationMs: 1, reason: .userStop, endsRecording: true)
        XCTAssertFalse(segment.append(fragment: bytes(10, seed: 0)))
    }

    // MARK: - Segments (background and back)

    func testSegmentsCloseAndTheNextOpensAtTheServersIndex() {
        let transport = FakeUploaderTransport(partSize: 100)
        let uploader = RecordingUploader(transport: transport, directory: directory, segmented: true, heartbeatInterval: 60, sleeper: noSleep, segmentPollInterval: 0.01)
        let first = uploader.beginSegment(webcamCaptured: false)
        let a = bytes(230, seed: 1)
        first.append(fragment: a)
        uploader.closeSegment(first, durationMs: 1000, reason: .pageLeft)

        let second = uploader.beginSegment(webcamCaptured: false)
        let b = bytes(120, seed: 2)
        second.append(fragment: b)
        var result: RecordingUploader.Result?
        uploader.finish(durationMs: 500, reason: .userStop, current: second) { result = $0 }
        let deadline = Date().addingTimeInterval(20)
        while result == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }

        XCTAssertEqual(result, .uploaded)
        XCTAssertEqual(transport.calls.filter { $0.name == "initiate" }.map(\.segmentIndex), [0, 1])
        XCTAssertEqual(transport.uploaded(segment: 0), a)
        XCTAssertEqual(transport.uploaded(segment: 1), b)
        let names = transport.names
        let close = names.firstIndex(of: "close_segment") ?? .max
        let secondInitiate = names.lastIndex(of: "initiate") ?? -1
        XCTAssertLessThan(close, secondInitiate, "segment 1 opens only after segment 0 closed")
        XCTAssertEqual(names.last, "complete")
    }

    func testASegmentMismatchRealignsToTheServersIndex() {
        let transport = FakeUploaderTransport(partSize: 100)
        transport.expectSegment(3)
        let segment = SegmentUpload(directory: directory, transport: transport, webcamCaptured: false, partSize: 100, pollInterval: 0.01, sleeper: noSleep)
        segment.append(fragment: bytes(50, seed: 1))
        segment.close(durationMs: 10, reason: .userStop, endsRecording: true)
        XCTAssertEqual(run(segment, index: 1), .completed)
        XCTAssertEqual(transport.calls.filter { $0.name == "initiate" }.map(\.segmentIndex), [1, 3])
        XCTAssertEqual(segment.segmentIndex, 3)
    }

    func testStoppingBetweenSegmentsCompletesTheClosedOnes() {
        let transport = FakeUploaderTransport(partSize: 100)
        let uploader = RecordingUploader(transport: transport, directory: directory, segmented: true, heartbeatInterval: 60, sleeper: noSleep, segmentPollInterval: 0.01)
        let first = uploader.beginSegment(webcamCaptured: false)
        first.append(fragment: bytes(150, seed: 1))
        uploader.closeSegment(first, durationMs: 1000, reason: .pageLeft)
        var result: RecordingUploader.Result?
        uploader.finish(durationMs: 0, reason: .userStop, current: nil) { result = $0 }
        let deadline = Date().addingTimeInterval(20)
        while result == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(result, .uploaded)
        XCTAssertEqual(Array(transport.names.suffix(2)), ["close_segment", "complete"])
    }

    /// Bytes lost in an earlier segment's pause flush: the final `complete`
    /// says stopped by the system, whether the stop comes while paused or
    /// in a later segment that lost nothing itself.
    func testBytesLostInAnEarlierSegmentEndTheRecordingAsStoppedByTheSystem() throws {
        for resumed in [false, true] {
            let transport = FakeUploaderTransport(partSize: 100)
            let root = directory.appendingPathComponent(resumed ? "resumed" : "paused")
            let uploader = RecordingUploader(transport: transport, directory: root, segmented: true, heartbeatInterval: 60, sleeper: noSleep, segmentPollInterval: 0.01)
            let first = uploader.beginSegment(webcamCaptured: false)
            first.append(fragment: bytes(120, seed: 1))
            first.append(fragment: bytes(30, seed: 2))
            try FileManager.default.removeItem(at: root.appendingPathComponent("seg-0/fragments/000001.m4s"))
            uploader.closeSegment(first, durationMs: 1000, reason: .pageLeft)
            var current: SegmentUpload?
            if resumed {
                current = uploader.beginSegment(webcamCaptured: false)
                current?.append(fragment: bytes(40, seed: 3))
            }
            var result: RecordingUploader.Result?
            uploader.finish(durationMs: 500, reason: .userStop, current: current) { result = $0 }
            let deadline = Date().addingTimeInterval(20)
            while result == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertEqual(result, .uploadedPartially, "resumed: \(resumed)")
            XCTAssertEqual(transport.names.last, "complete")
            XCTAssertEqual(transport.completes.last?.1, .shareStopped, "resumed: \(resumed)")
        }
    }

    // MARK: - Heartbeat

    func testHeartbeatRunsFromInitiateUntilComplete() {
        let transport = FakeUploaderTransport(partSize: 100)
        let uploader = RecordingUploader(transport: transport, directory: directory, segmented: false, heartbeatInterval: 0.1, segmentPollInterval: 0.01)
        let segment = uploader.beginSegment(webcamCaptured: false)
        segment.append(fragment: bytes(150, seed: 1))
        RunLoop.main.run(until: Date().addingTimeInterval(0.75))
        let beats = transport.heartbeatCount
        XCTAssertGreaterThanOrEqual(beats, 4, "every interval while recording")
        XCTAssertLessThanOrEqual(beats, 9)
        var result: RecordingUploader.Result?
        uploader.finish(durationMs: 750, reason: .userStop, current: segment) { result = $0 }
        let deadline = Date().addingTimeInterval(10)
        while result == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(result, .uploaded)
        let atEnd = transport.heartbeatCount
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(transport.heartbeatCount, atEnd, "no heartbeat after complete: it would keep a dead session alive")
        XCTAssertEqual(transport.calls.filter { $0.name == "heartbeat" }.first.map { _ in true }, true)
    }

    func testAHeartbeatThatSeesTheServerFinalizeStopsTheRecording() {
        let transport = FakeUploaderTransport(partSize: 100)
        transport.finalizeOnHeartbeat(.processing)
        let uploader = RecordingUploader(transport: transport, directory: directory, segmented: false, heartbeatInterval: 0.05, segmentPollInterval: 0.01)
        var finalized: ServerSessionStatus?
        uploader.onServerFinalized = { finalized = $0 }
        _ = uploader.beginSegment(webcamCaptured: false)
        let deadline = Date().addingTimeInterval(5)
        while finalized == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(finalized, .processing)
    }

    // MARK: - Wire shapes and error taxonomy

    func testOpBodies() throws {
        let initiate = UploaderOp.initiate(segmentIndex: nil, webcamCaptured: true).body(startedAtMs: 1234)
        XCTAssertEqual(initiate["op"] as? String, "initiate")
        XCTAssertEqual(initiate["mimeType"] as? String, "video/mp4", "the DO names the object recording.mp4 from it")
        XCTAssertEqual(initiate["startedAtMs"] as? Int64, 1234)
        XCTAssertEqual(initiate["strictFence"] as? Bool, true)
        XCTAssertEqual(initiate["webcamCaptured"] as? Bool, true)
        XCTAssertNil(initiate["segmentIndex"])
        XCTAssertEqual(UploaderOp.initiate(segmentIndex: 2, webcamCaptured: false).body(startedAtMs: 0)["segmentIndex"] as? Int, 2)
        XCTAssertEqual(UploaderOp.recordPart(partNumber: 3, etag: "\"e\"").body(startedAtMs: 0)["etag"] as? String, "\"e\"", "verbatim, quotes kept")
        let tail = UploaderOp.recordTail(slot: 5010, etag: "e", tailOf: 4).body(startedAtMs: 0)
        XCTAssertEqual(tail["op"] as? String, "record_part")
        XCTAssertEqual(tail["partNumber"] as? Int, 5010)
        XCTAssertEqual(tail["tail"] as? Bool, true)
        XCTAssertEqual(tail["tailOf"] as? Int, 4)
        XCTAssertEqual(TailSlots.next(TailSlots.last), TailSlots.first)
        let complete = UploaderOp.complete(durationMs: 60000, reason: .pageLeft).body(startedAtMs: 0)
        XCTAssertEqual(complete["reason"] as? String, "page_left")
        XCTAssertEqual(complete["durationMs"] as? Int, 60000)
        XCTAssertEqual(UploaderOp.heartbeat.body(startedAtMs: 0).keys.sorted(), ["op"])
        let ops: [UploaderOp] = [
            .initiate(segmentIndex: 1, webcamCaptured: false), .signPart(partNumber: 1), .recordPart(partNumber: 1, etag: "e"),
            .heartbeat, .complete(durationMs: 1, reason: .userStop), .closeSegment(durationMs: 1, reason: .pageLeft), .status, .clientLeaving,
        ]
        XCTAssertEqual(ops.map(\.name), ["initiate", "sign_part", "record_part", "heartbeat", "complete", "close_segment", "status", "client_leaving"])
        for op in ops {
            XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: op.body(startedAtMs: 1)), op.name)
        }
    }

    func testResultsDecodeLeniently() throws {
        let decode = { (json: String) in try JSONDecoder().decode(UploaderResult.self, from: Data(json.utf8)) }
        XCTAssertEqual(try decode(#"{"uploadId":"u","partSize":5242880,"nextPartNumber":3}"#).nextPartNumber, 3)
        XCTAssertNil(try decode(#"{"status":"some_new_state","ok":true}"#).status, "an unknown status is not a failure")
        XCTAssertEqual(try decode(#"{"status":"between_segments","nextSegmentIndex":2}"#).nextSegmentIndex, 2)
    }

    func testErrorTaxonomy() {
        XCTAssertTrue(UploaderError.transport("x").isRetryable)
        XCTAssertTrue(UploaderError.http(status: 503, code: nil, serverStatus: nil).isRetryable)
        XCTAssertTrue(UploaderError.http(status: 429, code: nil, serverStatus: nil).isRetryable)
        XCTAssertTrue(UploaderError.http(status: 403, code: nil, serverStatus: nil).isRetryable, "counted by the caller")
        XCTAssertFalse(UploaderError.http(status: 403, code: "processing_restricted", serverStatus: nil).isRetryable)
        XCTAssertFalse(UploaderError.http(status: 409, code: "owned_by_other_client", serverStatus: nil).isRetryable)
        XCTAssertFalse(UploaderError.http(status: 400, code: nil, serverStatus: nil).isRetryable)
        XCTAssertTrue(UploaderError.http(status: 409, code: "segment_mismatch", serverStatus: nil).isSegmentMismatch)
        XCTAssertEqual(UploaderError.http(status: 410, code: nil, serverStatus: nil).finalizedStatus, .completed)
        XCTAssertEqual(UploaderError.http(status: 409, code: nil, serverStatus: .failed).finalizedStatus, .failed)
        XCTAssertFalse(ServerSessionStatus.failed.isRecordingSafe)
        XCTAssertNil(UploaderError.http(status: 409, code: nil, serverStatus: .betweenSegments).finalizedStatus)
    }

    func testBackoffIsBoundedWithFullJitter() {
        XCTAssertEqual(RetryBackoff.delay(attempt: 0), 0)
        XCTAssertEqual(RetryBackoff.delay(attempt: 1) { 1 }, 1)
        XCTAssertEqual(RetryBackoff.delay(attempt: 4) { 1 }, 8)
        XCTAssertEqual(RetryBackoff.delay(attempt: 30) { 1 }, 30)
        XCTAssertEqual(RetryBackoff.delay(attempt: 30) { 0 }, 0)
    }

    // MARK: - Over HTTP

    func testTheHTTPTransportAuthenticatesEveryOpAndReadsTheETag() throws {
        StubURLProtocol.reset { request in
            if request.method == "PUT" {
                return (.raw(200, Data(), headers: ["ETag": "\"abc\""]), 0)
            }
            switch request.json["op"] as? String {
            case "sign_part": return (.json(200, ["url": "https://r2.example/put/1"]), 0)
            case "complete": return (.raw(202, Data()), 0)
            case "heartbeat": return (.json(409, ["error": "finalized", "status": "processing"]), 0)
            default: return (.json(200, ["uploadId": "u", "partSize": 5_242_880, "nextPartNumber": 1]), 0)
            }
        }
        let transport = HTTPUploaderTransport(
            uploaderURL: URL(string: "https://www.reos.ai/api/recordings/s-1/uploader")!,
            joinToken: "join-secret", clientInstanceId: "client-1", startedAtMs: 77,
            session: HTTPUploaderTransport.makeSession(protocolClasses: [StubURLProtocol.self]),
            sdkHeader: SDKInfo.headerValue(wrapper: ReosWrapper(name: "react-native", version: "0.1.0"))
        )
        let file = directory.appendingPathComponent("part")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: file)

        let done = expectation(description: "ops")
        var etag: String?
        var completeResult: UploaderResult?
        var heartbeatError: UploaderError?
        Task {
            _ = try? await transport.perform(.initiate(segmentIndex: nil, webcamCaptured: false))
            let signed = try? await transport.perform(.signPart(partNumber: 1))
            etag = try? await transport.putPart(fileURL: file, to: signed?.url ?? URL(string: "https://r2.example/x")!)
            completeResult = try? await transport.perform(.complete(durationMs: 1, reason: .userStop))
            do { _ = try await transport.perform(.heartbeat) } catch { heartbeatError = error as? UploaderError }
            done.fulfill()
        }
        wait(for: [done], timeout: 10)

        XCTAssertEqual(etag, "\"abc\"")
        XCTAssertNotNil(completeResult, "a 202 with no body is success")
        XCTAssertEqual(heartbeatError?.finalizedStatus, .processing)
        let posts = StubURLProtocol.requests.filter { $0.method == "POST" }
        XCTAssertEqual(posts.count, 4)
        for post in posts {
            XCTAssertEqual(post.path, "/api/recordings/s-1/uploader")
            XCTAssertEqual(post.headers["x-usability-join-token"], "join-secret")
            XCTAssertEqual(post.json["clientInstanceId"] as? String, "client-1", "every op carries the fence id")
            XCTAssertEqual(post.headers["X-Reos-Sdk"], "ios/\(SDKInfo.version) react-native/0.1.0", "the wrapper rides along")
            XCTAssertNil(post.headers["Cookie"])
        }
        let put = try XCTUnwrap(StubURLProtocol.requests.first { $0.method == "PUT" })
        XCTAssertNil(put.headers["x-usability-join-token"], "the presigned PUT carries no credential")
    }

    // MARK: - Never abort

    /// `abort` deletes every landed part. No source file may send it.
    func testNoSourceFileSendsAbort() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ReosSDK")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 20, "found the sources")
        for file in files {
            let text = try String(contentsOf: file)
            XCTAssertFalse(text.contains("\"abort\""), "\(file.lastPathComponent) names the abort op")
            XCTAssertFalse(text.contains("case abort"), "\(file.lastPathComponent) declares an abort op")
        }
    }
}
