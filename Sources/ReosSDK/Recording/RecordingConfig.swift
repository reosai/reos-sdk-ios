import CoreGraphics
import Foundation

/// App-window recording constants.
enum RecordingConfig {
    // Upload.
    static let mimeType = "video/mp4"
    /// Trusted only until `initiate` answers with its own.
    static let partSize = 5 * 1024 * 1024
    static let heartbeatInterval: TimeInterval = 10
    /// Strictly below the server's 300 s heartbeat grace, so one slow part
    /// PUT cannot outlive it.
    static let uploadResourceTimeout: TimeInterval = 180
    static let copyChunkSize = 256 * 1024
    /// Consecutive 403s before an upload gives up.
    static let maxAuthFailures = 5
    /// How long an upload keeps retrying a network that is gone. Past the
    /// server's 5-minute grace it has finalized from the landed parts anyway.
    /// A checkpoint of the unsent tail this often (`TAIL_CHECKPOINT_MS`).
    static let tailCheckpointInterval: TimeInterval = 30
    /// The server keeps a segmented recording open this long between
    /// segments; paused longer, the recording completes instead.
    static let maxPausedSeconds: TimeInterval = 30 * 60
    static let maxRetryWindow: TimeInterval = 330

    // Encoding.
    static let maxLongEdge = 1280
    static let videoBitrate = 2_000_000
    static let maxFPS: Double = 30
    /// While the device is hot (`thermalState == .serious`).
    static let hotFPS: Double = 15
    static let keyframeSeconds: Double = 1
    static let fragmentSeconds: Double = 1
    static let audioSampleRate = 48000
    static let audioBitrate = 64000
    /// The writer's audio track is fixed at start: wait this long after the
    /// first frame for the microphone's first buffer.
    static let micDiscoveryGrace: CFTimeInterval = 1

    // Masking.
    static let maskColor: (r: UInt8, g: UInt8, b: UInt8) = (128, 128, 128)
    /// Union window around a frame at T: [T - lead, T + lag].
    static let maskLead: CFTimeInterval = 0.1
    static let maskLag: CFTimeInterval = 0.2
    /// A frame is decided this long after T + lag, so a sample stamped just
    /// before T + lag has been stored.
    static let decisionSlack: CFTimeInterval = 0.02
    /// The secure-field walk: at least 10 Hz, run often enough that one
    /// lands in every 100 ms window.
    static let walkInterval: CFTimeInterval = 0.05
    /// A mask provider slower than this makes its sample incomplete.
    static let providerBudget: CFTimeInterval = 0.004
    /// Samples kept for decisions.
    static let sampleHistory: CFTimeInterval = 2
    /// Mask rects grow by this many pixels on every side, so scaling and
    /// anti-aliasing cannot leave an edge.
    static let maskOutsetPixels: CGFloat = 2
    /// Frames waiting for their masks; more means the encoder stalled, and the
    /// oldest go.
    static let maxPendingFrames = 24

    // Guards.
    static let minFreeBytesToStart: Int64 = 200 * 1024 * 1024
    static let minFreeBytesWhileRecording: Int64 = 100 * 1024 * 1024
    /// Captured bytes not yet uploaded; past it the capture stops (the
    /// network cannot keep up, and the host's disk is not ours to fill).
    static let maxBacklogBytes = 300 * 1024 * 1024
    static let minSeconds = 1
    static let maxSeconds = 3600
}
