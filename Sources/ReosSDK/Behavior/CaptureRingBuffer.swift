import Foundation

/// The before-window: masked
/// frames and events of the last `seconds`, in memory only, at most
/// `maxBytes`; over it the oldest frames go. Nothing here touches disk, and
/// a frame is only ever added already masked and encoded.
struct CaptureRingBuffer {
    /// What one event is counted as, against `maxBytes`.
    static let eventCost = 160
    static let maxEvents = 6000

    private(set) var frames: [EncodedFrame] = []
    private(set) var events: [NativeEvent] = []
    private(set) var bytes = 0
    var seconds: Int
    var maxBytes: Int

    init(seconds: Int, maxBytes: Int) {
        self.seconds = seconds
        self.maxBytes = maxBytes
    }

    var isKeeping: Bool { seconds > 0 && maxBytes > 0 }

    mutating func add(_ frame: EncodedFrame, now: Int64) {
        guard isKeeping else { return }
        frames.append(frame)
        bytes += frame.jpeg.count
        trim(now: now)
    }

    mutating func add(_ event: NativeEvent, now: Int64) {
        guard isKeeping else { return }
        events.append(event)
        bytes += Self.eventCost
        trim(now: now)
    }

    /// Drops what is older than the window, then the oldest frames (and
    /// events) while over the byte cap.
    mutating func trim(now: Int64) {
        let horizon = now - Int64(seconds) * 1000
        if let keep = frames.firstIndex(where: { $0.ts >= horizon }) {
            dropFrames(keep)
        } else {
            dropFrames(frames.count)
        }
        if let keep = events.firstIndex(where: { $0.ts >= horizon }) {
            dropEvents(keep)
        } else {
            dropEvents(events.count)
        }
        while bytes > maxBytes, !frames.isEmpty {
            dropFrames(1)
        }
        if events.count > Self.maxEvents { dropEvents(events.count - Self.maxEvents) }
        while bytes > maxBytes, !events.isEmpty {
            dropEvents(1)
        }
    }

    /// Hands out everything from `from` on and empties the buffer.
    mutating func take(from: Int64) -> (frames: [EncodedFrame], events: [NativeEvent]) {
        let taken = (frames.filter { $0.ts >= from }, events.filter { $0.ts >= from })
        clear()
        return taken
    }

    mutating func clear() {
        frames.removeAll()
        events.removeAll()
        bytes = 0
    }

    private mutating func dropFrames(_ count: Int) {
        guard count > 0 else { return }
        bytes -= frames.prefix(count).reduce(0) { $0 + $1.jpeg.count }
        frames.removeFirst(count)
    }

    private mutating func dropEvents(_ count: Int) {
        guard count > 0 else { return }
        bytes -= count * Self.eventCost
        events.removeFirst(count)
    }
}
