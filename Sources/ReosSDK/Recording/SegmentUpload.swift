import Foundation

/// One multipart upload to the recording uploader: the whole recording, or
/// one segment of a segmented one. Adapted from
/// the Reos recorder app's upload engine without its cross-process journal:
/// the SDK uploads in its own process and never resumes after a relaunch.
///
/// Fragments arrive from the encoder as `Data`, go to disk at once (at most a
/// part's worth of bytes is ever in memory: the part being copied), and leave
/// as exact 5 MiB parts through `PartChunker`. Strictly sequential per part:
/// `sign_part`, PUT, `record_part`; never past a failed `record_part`, never
/// `abort`.
final class SegmentUpload {
    enum Outcome: Equatable {
        /// `complete` accepted (200 or 202).
        case completed
        /// `close_segment` accepted; the recording waits for the next segment.
        case segmentClosed(nextSegmentIndex: Int?)
        /// The server finalized while we still worked. Safe only when
        /// `status.isRecordingSafe` and nothing was unsent.
        case finalizedByServer(ServerSessionStatus, unsentBytes: Int)
        case failed(UploaderError)
    }

    /// The segment this upload opened (nil: the single upload). Set by `run`,
    /// and corrected when the server names another one.
    private(set) var segmentIndex: Int?
    private let directory: URL
    private let fragmentsDirectory: URL
    private let partsDirectory: URL
    private let transport: UploaderTransport
    private let webcamCaptured: Bool
    private let pollInterval: TimeInterval
    private let sleeper: (TimeInterval) async -> Void
    private let now: () -> Date

    private var chunker: PartChunker
    private var pendingPart: PendingPart?
    private var consecutiveAuthFailures = 0
    private var failingSince: Date?
    // Tail checkpoints, when the server keeps them.
    private var serverKeepsTails = false
    private var tailSlot = TailSlots.start()
    private var lastCheckpointAt = Date.distantPast
    private var checkpointed: (partNumber: Int, bytes: Int)?

    /// Shared with the encoder's delegate queue and the recorder.
    private let shared = Locked(Shared())
    private struct Shared {
        var newFragments: [PartChunker.Fragment] = []
        var fragmentCount = 0
        var bytesWritten = 0
        var bytesOnDisk = 0
        var closed: (durationMs: Int, reason: CompleteReason, endsRecording: Bool)?
        var serverFinalized: ServerSessionStatus?
        var writeFailed = false
        /// Captured bytes that will never be sent (a fragment not stored, or
        /// a part not assembled).
        var dropped = false
    }

    private struct PendingPart {
        let partNumber: Int
        let byteCount: Int
        var fileName: String { String(format: "%05d.part", partNumber) }
    }

    /// Called once, after `initiate` succeeded.
    var onInitiated: (() -> Void)?
    /// Awaited before `complete` (not `close_segment`): the recording's
    /// heartbeat stops first, so none follows the end.
    var beforeComplete: (() async -> Void)?
    /// An earlier segment of the recording dropped bytes (set by the
    /// uploader; earlier segments have finished when this one completes).
    var earlierSegmentDropped: (() -> Bool)?

    init(
        directory: URL,
        transport: UploaderTransport,
        webcamCaptured: Bool,
        partSize: Int = RecordingConfig.partSize,
        pollInterval: TimeInterval = 0.25,
        now: @escaping () -> Date = Date.init,
        sleeper: @escaping (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }
    ) {
        self.directory = directory
        fragmentsDirectory = directory.appendingPathComponent("fragments", isDirectory: true)
        partsDirectory = directory.appendingPathComponent("parts", isDirectory: true)
        self.transport = transport
        self.webcamCaptured = webcamCaptured
        self.pollInterval = pollInterval
        self.now = now
        self.sleeper = sleeper
        chunker = PartChunker(partSize: partSize)
        try? FileManager.default.createDirectory(at: fragmentsDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: partsDirectory, withIntermediateDirectories: true)
    }

    // MARK: - From the capture side (any thread)

    /// One encoder fragment, in order. False when it could not be stored: the
    /// stream now has a hole, so the caller must stop capturing.
    @discardableResult
    func append(fragment data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let index: Int? = shared.write { state in
            guard state.closed == nil, !state.writeFailed else { return nil }
            defer { state.fragmentCount += 1 }
            return state.fragmentCount
        }
        guard let index else { return false }
        let name = String(format: "%06d.m4s", index)
        do {
            try data.write(to: fragmentsDirectory.appendingPathComponent(name), options: .atomic)
        } catch {
            // This fragment, and every one after it, is lost: also during a
            // stop or pause flush, where the recorder no longer stops.
            shared.write {
                $0.writeFailed = true
                $0.dropped = true
            }
            return false
        }
        shared.write {
            $0.newFragments.append(PartChunker.Fragment(name: name, byteCount: data.count))
            $0.bytesWritten += data.count
            $0.bytesOnDisk += data.count
        }
        return true
    }

    /// No fragment follows. `endsRecording` false closes only this segment.
    func close(durationMs: Int, reason: CompleteReason, endsRecording: Bool) {
        shared.write { if $0.closed == nil { $0.closed = (durationMs, reason, endsRecording) } }
    }

    /// The heartbeat saw the server finalize.
    func noteServerFinalized(_ status: ServerSessionStatus) {
        shared.write { $0.serverFinalized = status }
    }

    /// Bytes captured that are still on this device.
    var bytesOnDisk: Int { shared.read { $0.bytesOnDisk } }
    var bytesWritten: Int { shared.read { $0.bytesWritten } }
    var didFailToWrite: Bool { shared.read { $0.writeFailed } }
    /// Some captured bytes were not uploaded: the recording is shorter than
    /// what was captured.
    var didDropBytes: Bool { shared.read { $0.dropped } }

    // MARK: - Run

    /// Uploads until the stream is closed and finished. `segmentIndex` nil is
    /// the single upload; set, it opens that segment.
    func run(segmentIndex: Int?) async -> Outcome {
        self.segmentIndex = segmentIndex
        defer { try? FileManager.default.removeItem(at: directory) }
        if let outcome = await initiate() { return outcome }
        lastCheckpointAt = now()
        onInitiated?()

        while true {
            if let status = shared.read({ $0.serverFinalized }) {
                return .finalizedByServer(status, unsentBytes: unsentBytes)
            }
            ingest()
            while let part = nextPart() {
                if let outcome = await upload(part) { return outcome }
            }
            let closed = shared.read { $0.closed }
            if assemblyFailed {
                // No part may follow the one that failed. The recorder's
                // guard sees `didFailToWrite` and stops capture, which
                // closes the stream; then what landed is finished.
                if let closed { return await finishAfterAssemblyFailure(closed) }
                await sleeper(pollInterval)
                continue
            }
            if let closed, shared.read({ $0.newFragments.isEmpty }) {
                if let tail = chunker.finalPart() {
                    guard let part = materialise(tail) else {
                        noteAssemblyFailure()
                        return await finishAfterAssemblyFailure(closed)
                    }
                    pendingPart = part
                    if let outcome = await upload(part) { return outcome }
                }
                // A recording missing its tail ends as stopped by the system.
                let shortened = didDropBytes || earlierSegmentDropped?() == true
                let reason = closed.endsRecording && shortened ? .shareStopped : closed.reason
                return await finish(durationMs: closed.durationMs, reason: reason, endsRecording: closed.endsRecording)
            }
            // A fragment that could not be stored (`writeFailed`) leaves the
            // bytes before it whole: the recorder stops, and they upload as
            // usual.
            if closed == nil, let outcome = await checkpointTailIfDue() { return outcome }
            await sleeper(pollInterval)
        }
    }

    // MARK: - initiate

    private func initiate() async -> Outcome? {
        var realigned = 0
        while true {
            if let status = shared.read({ $0.serverFinalized }) {
                return .finalizedByServer(status, unsentBytes: unsentBytes)
            }
            do {
                let result = try await transport.perform(.initiate(segmentIndex: segmentIndex, webcamCaptured: webcamCaptured))
                guard result.uploadId != nil else { return .failed(.badResponse("initiate returned no uploadId")) }
                if let size = result.partSize, size > 0, size != chunker.partSize {
                    chunker = PartChunker(partSize: size)
                }
                if let next = result.nextPartNumber { chunker.rewind(toPartNumber: next) }
                serverKeepsTails = result.tailCheckpoints == true
                resetFailures()
                return nil
            } catch let error as UploaderError {
                if let status = error.finalizedStatus {
                    return .finalizedByServer(status, unsentBytes: unsentBytes)
                }
                // The segment index the server wants differs from ours (a
                // segment with no part was dropped and did not use its index).
                if error.isSegmentMismatch, segmentIndex != nil, realigned < 3 {
                    realigned += 1
                    if case let .http(_, _, _, next) = error, let next {
                        segmentIndex = next
                        continue
                    }
                    if let status = try? await transport.perform(.status), let next = status.nextSegmentIndex {
                        segmentIndex = next
                        continue
                    }
                }
                if let outcome = await backOff(after: error) { return outcome }
            } catch {
                if let outcome = await backOff(after: .transport(error.localizedDescription)) { return outcome }
            }
        }
    }

    // MARK: - Parts

    private func ingest() {
        let fresh: [PartChunker.Fragment] = shared.write { state in
            defer { state.newFragments.removeAll() }
            return state.newFragments
        }
        chunker.append(contentsOf: fresh)
    }

    private func nextPart() -> PendingPart? {
        if let pendingPart { return pendingPart }
        guard !assemblyFailed, let part = chunker.nextFullPart() else { return nil }
        guard let pending = materialise(part) else {
            noteAssemblyFailure()
            return nil
        }
        pendingPart = pending
        return pending
    }

    /// A part could not be assembled (storage): it was handed out, so no part
    /// may follow it. `append` refuses from now on, the recorder stops, and
    /// the upload ends with the parts that landed: a valid, shorter recording.
    private var assemblyFailed = false

    private func noteAssemblyFailure() {
        assemblyFailed = true
        shared.write {
            $0.writeFailed = true
            $0.dropped = true
        }
    }

    /// The recording ends as stopped by the system (`share_stopped`, its
    /// real duration); a background close stays a segment close.
    private func finishAfterAssemblyFailure(_ closed: (durationMs: Int, reason: CompleteReason, endsRecording: Bool)) async -> Outcome {
        await finish(
            durationMs: closed.durationMs,
            reason: closed.endsRecording ? .shareStopped : closed.reason,
            endsRecording: closed.endsRecording
        )
    }

    /// Copies a part's slices into one file of exactly its length, in blocks;
    /// nil (and no file) when that failed.
    private func materialise(_ part: PartChunker.Part) -> PendingPart? {
        let pending = PendingPart(partNumber: part.partNumber, byteCount: part.byteCount)
        let file = partsDirectory.appendingPathComponent(pending.fileName)
        do {
            try write(part.slices, to: file)
            return pending
        } catch {
            Log.warning("recording: a part could not be assembled")
            try? FileManager.default.removeItem(at: file)
            return nil
        }
    }

    /// Throwing file APIs only: the legacy `FileHandle` calls raise an
    /// Objective-C exception on an I/O error, which would end the host app.
    private func write(_ slices: [PartChunker.Slice], to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        for slice in slices {
            guard chunker.fragments.indices.contains(slice.fragmentIndex) else { throw CocoaError(.fileReadNoSuchFile) }
            let source = fragmentsDirectory.appendingPathComponent(chunker.fragments[slice.fragmentIndex].name)
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            try input.seek(toOffset: UInt64(slice.offset))
            var remaining = slice.length
            while remaining > 0 {
                guard let block = try input.read(upToCount: min(remaining, RecordingConfig.copyChunkSize)), !block.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try output.write(contentsOf: block)
                remaining -= block.count
            }
        }
    }

    // MARK: - Tail checkpoints

    /// Every 30 s while capture runs, the unsent tail (under a part) goes to a
    /// slot of its own and the server notes which part it starts, so a
    /// recording the app never finishes (killed, offline) loses at most
    /// ~30 s. Best effort: a failure changes nothing. An outcome only
    /// when the server ended the recording.
    private func checkpointTailIfDue() async -> Outcome? {
        guard serverKeepsTails, pendingPart == nil, now().timeIntervalSince(lastCheckpointAt) >= RecordingConfig.tailCheckpointInterval else {
            return nil
        }
        let bytes = chunker.pendingBytes
        let partNumber = chunker.nextPartNumber
        guard bytes > 0, bytes < chunker.partSize, partNumber < TailSlots.first else { return nil }
        if let checkpointed, checkpointed.partNumber == partNumber, checkpointed.bytes == bytes { return nil }
        lastCheckpointAt = now()
        let slot = tailSlot
        tailSlot = TailSlots.next(slot)
        let file = partsDirectory.appendingPathComponent("tail.part")
        defer { try? FileManager.default.removeItem(at: file) }
        // Best effort: a copy that fails skips this checkpoint.
        guard (try? write(chunker.pendingSlices(), to: file)) != nil else { return nil }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue
        guard size == bytes else { return nil }
        do {
            let signed = try await transport.perform(.signPart(partNumber: slot))
            guard let url = signed.url else { return nil }
            let etag = try await transport.putPart(fileURL: file, to: url)
            _ = try await transport.perform(.recordTail(slot: slot, etag: etag, tailOf: partNumber))
            checkpointed = (partNumber, bytes)
        } catch let error as UploaderError {
            if let status = error.finalizedStatus { return .finalizedByServer(status, unsentBytes: unsentBytes) }
            if error.code == "processing_restricted" { return .failed(error) }
        } catch {}
        return nil
    }

    /// nil when the part committed; an outcome when the upload ends.
    private func upload(_ part: PendingPart) async -> Outcome? {
        let fileURL = partsDirectory.appendingPathComponent(part.fileName)
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue
        guard size == part.byteCount else {
            // The copy failed (storage): sending a short part would corrupt
            // the file. What landed before it stays a valid recording.
            return .failed(.badResponse("could not assemble part \(part.partNumber)"))
        }
        while true {
            if let status = shared.read({ $0.serverFinalized }) {
                return .finalizedByServer(status, unsentBytes: unsentBytes)
            }
            do {
                let signed = try await transport.perform(.signPart(partNumber: part.partNumber))
                guard let url = signed.url else { throw UploaderError.badResponse("sign_part returned no url") }
                let etag = try await transport.putPart(fileURL: fileURL, to: url)
                let recorded = try await transport.perform(.recordPart(partNumber: part.partNumber, etag: etag))
                if let status = recorded.status, status.isFinalized {
                    return .finalizedByServer(status, unsentBytes: unsentBytes)
                }
                resetFailures()
                chunker.markRecorded(byteCount: part.byteCount)
                pendingPart = nil
                try? FileManager.default.removeItem(at: fileURL)
                reclaimFragments()
                return nil
            } catch let error as UploaderError {
                if let status = error.finalizedStatus {
                    return .finalizedByServer(status, unsentBytes: unsentBytes)
                }
                if let outcome = await backOff(after: error) { return outcome }
            } catch {
                if let outcome = await backOff(after: .transport(error.localizedDescription)) { return outcome }
            }
        }
    }

    private func reclaimFragments() {
        let count = chunker.reclaimableFragmentCount()
        guard count > 0 else { return }
        var freed = 0
        for fragment in chunker.fragments.prefix(count) {
            try? FileManager.default.removeItem(at: fragmentsDirectory.appendingPathComponent(fragment.name))
            freed += fragment.byteCount
        }
        chunker.dropLeadingFragments(count)
        shared.write { $0.bytesOnDisk -= freed }
    }

    // MARK: - complete / close_segment

    private func finish(durationMs: Int, reason: CompleteReason, endsRecording: Bool) async -> Outcome {
        let closesSegment = segmentIndex != nil && !endsRecording
        if !closesSegment { await beforeComplete?() }
        var attempts = 0
        while true {
            do {
                if closesSegment {
                    let result = try await transport.perform(.closeSegment(durationMs: durationMs, reason: reason))
                    if let status = result.status, status.isFinalized {
                        return .finalizedByServer(status, unsentBytes: 0)
                    }
                    return .segmentClosed(nextSegmentIndex: result.nextSegmentIndex)
                }
                // 200 or 202 (no body): accepted, never retried.
                _ = try await transport.perform(.complete(durationMs: durationMs, reason: reason))
                return .completed
            } catch let error as UploaderError {
                if let status = error.finalizedStatus {
                    return .finalizedByServer(status, unsentBytes: 0)
                }
                // A newer segment is open: ours is closed and every byte landed.
                if error.isStaleWriter { return closesSegment ? .segmentClosed(nextSegmentIndex: nil) : .completed }
                attempts += 1
                if !closesSegment, attempts >= 3 {
                    // Every part landed: the server's watchdog finalizes from
                    // them, so the recording is safe either way.
                    return .completed
                }
                if let outcome = await backOff(after: error) { return outcome }
            } catch {
                if let outcome = await backOff(after: .transport(error.localizedDescription)) { return outcome }
            }
        }
    }

    // MARK: - Failures

    /// Sleeps before the next attempt, or ends the upload: a refusal that
    /// will not change, five 403s in a row, or a network gone longer than the
    /// server waits.
    private func backOff(after error: UploaderError) async -> Outcome? {
        guard error.isRetryable else { return .failed(error) }
        if error.httpStatus == 403 {
            consecutiveAuthFailures += 1
            if consecutiveAuthFailures >= RecordingConfig.maxAuthFailures { return .failed(error) }
        }
        let start = failingSince ?? now()
        failingSince = start
        if now().timeIntervalSince(start) > RecordingConfig.maxRetryWindow { return .failed(error) }
        attempt += 1
        await sleeper(RetryBackoff.delay(attempt: attempt))
        return nil
    }

    private var attempt = 0

    private func resetFailures() {
        consecutiveAuthFailures = 0
        failingSince = nil
        attempt = 0
    }

    private var unsentBytes: Int {
        (pendingPart?.byteCount ?? 0) + chunker.pendingBytes + shared.read { $0.newFragments.reduce(0) { $0 + $1.byteCount } }
    }
}
