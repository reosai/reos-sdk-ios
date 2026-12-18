import Foundation

/// Every upload of one recording: its segments in order, and the heartbeat
/// that runs from the first `initiate` until `complete` returns.
///
/// A recording that may resume after the background is segmented
/// (`segmentIndex` 0 at start, `close_segment` on background, the next index
/// on foreground); one that may not is the single upload. Segments upload one
/// after the other: the next `initiate` waits for the previous
/// `close_segment`, while its capture already writes to disk.
final class RecordingUploader {
    enum Result: Equatable {
        case uploaded
        /// Saved, but shorter than captured: the server finalized before
        /// every byte arrived, or a segment could not send every captured
        /// byte (`uploaded` with reason `system_stopped`).
        case uploadedPartially
        case failed
    }

    let segmented: Bool
    private let transport: UploaderTransport
    private let directory: URL
    private let heartbeatInterval: TimeInterval
    private let sleeper: (TimeInterval) async -> Void
    private let heartbeatSleeper: (TimeInterval) async -> Void
    private let segmentPollInterval: TimeInterval

    private let state = Locked(State())
    private struct State {
        var segmentCount = 0
        var nextSegmentIndex: Int? = 0
        var current: SegmentUpload?
        var chain: Task<SegmentUpload.Outcome?, Never>?
        var heartbeat: Task<Void, Never>?
        var ended = false
        var serverFinalized: ServerSessionStatus?
        /// A segment could not send every captured byte.
        var dropped = false
    }

    /// The server finalized the recording on its own (heartbeat, or an op's
    /// answer): capture must stop. Any thread.
    var onServerFinalized: ((ServerSessionStatus) -> Void)?
    /// A segment's upload ended badly while the recording went on (any thread).
    var onSegmentFailed: (() -> Void)?

    init(
        transport: UploaderTransport,
        directory: URL,
        segmented: Bool,
        heartbeatInterval: TimeInterval = RecordingConfig.heartbeatInterval,
        sleeper: @escaping (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        segmentPollInterval: TimeInterval = 0.25,
        heartbeatSleeper: @escaping (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }
    ) {
        self.transport = transport
        self.directory = directory
        self.segmented = segmented
        self.heartbeatInterval = heartbeatInterval
        self.sleeper = sleeper
        self.heartbeatSleeper = heartbeatSleeper
        self.segmentPollInterval = segmentPollInterval
    }

    /// Starts the next segment's upload (the first one: the recording's) and
    /// returns it for the encoder to feed. Its `initiate` waits for the
    /// previous segment to close.
    func beginSegment(webcamCaptured: Bool) -> SegmentUpload {
        let number = state.write { state -> Int in
            defer { state.segmentCount += 1 }
            return state.segmentCount
        }
        let url = directory.appendingPathComponent("seg-\(number)", isDirectory: true)
        let segment = SegmentUpload(
            directory: url, transport: transport, webcamCaptured: webcamCaptured,
            pollInterval: segmentPollInterval, sleeper: sleeper
        )
        segment.onInitiated = { [weak self] in self?.startHeartbeat() }
        segment.beforeComplete = { [weak self] in await self?.stopHeartbeat() }
        segment.earlierSegmentDropped = { [weak self] in self?.state.read { $0.dropped } ?? false }
        state.write { state in
            let previous = state.chain
            state.current = segment
            state.chain = Task { [weak self] in
                let before = await previous?.value
                guard let self else { return nil }
                if let before, !Self.continues(before) {
                    // The recording ended under the previous segment; this one
                    // has nowhere to go.
                    return before
                }
                let index = self.segmented ? self.state.read { $0.nextSegmentIndex } : nil
                if self.segmented, index == nil {
                    // A previous close did not name the next index: ask.
                    let status = try? await self.transport.perform(.status)
                    self.state.write { $0.nextSegmentIndex = status?.nextSegmentIndex ?? 0 }
                }
                let outcome = await segment.run(segmentIndex: self.segmented ? self.state.read { $0.nextSegmentIndex } : nil)
                if segment.didDropBytes { self.state.write { $0.dropped = true } }
                self.handle(outcome)
                return outcome
            }
        }
        return segment
    }

    private static func continues(_ outcome: SegmentUpload.Outcome) -> Bool {
        if case .segmentClosed = outcome { return true }
        return false
    }

    private func handle(_ outcome: SegmentUpload.Outcome) {
        switch outcome {
        case let .segmentClosed(next):
            state.write { $0.nextSegmentIndex = next }
        case let .finalizedByServer(status, _):
            noteFinalized(status)
        case .failed:
            onSegmentFailed?()
        case .completed:
            break
        }
    }

    /// Ends the recording: the open segment closes with `complete`, or, when
    /// the recording waits between segments, `complete` is sent on its own.
    /// Calls back once the server answered (any thread).
    func finish(durationMs: Int, reason: CompleteReason, current segment: SegmentUpload?, completion: @escaping (Result) -> Void) {
        let chain = state.read { $0.chain }
        segment?.close(durationMs: durationMs, reason: reason, endsRecording: true)
        Task { [weak self] in
            let last = await chain?.value
            guard let self else { return completion(.failed) }
            var result = Self.result(of: last)
            if segment == nil, case .segmentClosed = last {
                // Between segments: finalize the closed ones (unfenced).
                await self.stopHeartbeat()
                // A recording missing bytes ends as stopped by the system.
                result = await self.completeBetweenSegments(reason: self.state.read { $0.dropped } ? .shareStopped : reason)
            }
            await self.stopHeartbeat()
            if result == .uploaded, self.state.read({ $0.dropped }) {
                // Saved, but shorter than captured.
                result = .uploadedPartially
            }
            completion(result)
        }
    }

    /// Closes the open segment (background), keeping the recording open.
    func closeSegment(_ segment: SegmentUpload, durationMs: Int, reason: CompleteReason) {
        segment.close(durationMs: durationMs, reason: reason, endsRecording: !segmented)
    }

    /// Waits for every upload so far (the background task's end).
    func waitForUploads(completion: @escaping () -> Void) {
        let chain = state.read { $0.chain }
        Task {
            _ = await chain?.value
            completion()
        }
    }

    static func result(of outcome: SegmentUpload.Outcome?) -> Result {
        switch outcome {
        case .completed?, .segmentClosed?:
            return .uploaded
        case let .finalizedByServer(status, unsent)?:
            guard status.isRecordingSafe else { return .failed }
            return unsent == 0 ? .uploaded : .uploadedPartially
        case .failed?, nil:
            return .failed
        }
    }

    private func completeBetweenSegments(reason: CompleteReason) async -> Result {
        for attempt in 1 ... 3 {
            do {
                _ = try await transport.perform(.complete(durationMs: 0, reason: reason))
                return .uploaded
            } catch let error as UploaderError {
                if let status = error.finalizedStatus { return status.isRecordingSafe ? .uploaded : .failed }
                if !error.isRetryable { return .failed }
            } catch {}
            await sleeper(RetryBackoff.delay(attempt: attempt))
        }
        // The closed segments landed; the server's idle watchdog finalizes them.
        return .uploaded
    }

    // MARK: - Heartbeat

    private func startHeartbeat() {
        state.write { state in
            guard state.heartbeat == nil, !state.ended else { return }
            state.heartbeat = Task { [weak self] in
                while true {
                    guard let interval = self?.heartbeatInterval else { return }
                    await self?.heartbeatSleeper(interval)
                    guard let self, !Task.isCancelled, !self.state.read({ $0.ended }) else { return }
                    do {
                        let result = try await self.transport.perform(.heartbeat)
                        if let status = result.status, status.isFinalized { self.noteFinalized(status) }
                    } catch let error as UploaderError {
                        if let status = error.finalizedStatus { self.noteFinalized(status) }
                        // Anything else: the next tick tries again.
                    } catch {}
                }
            }
        }
    }

    /// Stops decisively, waiting out a heartbeat in flight: the heartbeat is
    /// unfenced, and a stray one after `complete` would keep a dead session's
    /// watchdog from firing.
    private func stopHeartbeat() async {
        let task = endHeartbeat()
        await task?.value
    }

    private func endHeartbeat() -> Task<Void, Never>? {
        let task = state.write { state -> Task<Void, Never>? in
            state.ended = true
            defer { state.heartbeat = nil }
            return state.heartbeat
        }
        task?.cancel()
        return task
    }

    private func noteFinalized(_ status: ServerSessionStatus) {
        let first = state.write { state -> Bool in
            defer { state.serverFinalized = status }
            return state.serverFinalized == nil
        }
        state.read { $0.current }?.noteServerFinalized(status)
        _ = endHeartbeat()
        if first { onServerFinalized?(status) }
    }
}
