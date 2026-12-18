import Foundation

// The native clip's wire shapes, field for field with the server's.
// Optionals encode as absent keys, never null.

/// `NativeTarget`.
struct NativeTarget: Encodable, Equatable {
    enum Kind: String, Encodable {
        case button, link, textField = "text_field", `switch`, slider, tab, cell, image, text, webView = "web_view", view
    }

    struct Frame: Encodable, Equatable {
        let x: Double
        let y: Double
        let w: Double
        let h: Double
    }

    let type: Kind
    var id: String?
    var label: String?
    var path: String?
    var interactive: Bool?
    /// Only ever `true` on the wire.
    var disabled: Bool?
    var frame: Frame?

    static let idUnits = 100
    static let labelUnits = 60
    static let pathUnits = 300
}

/// `NativeClipEvent`: one encodable shape per type.
enum NativeEvent: Equatable {
    case viewport(ts: Int64, w: Double, h: Double)
    case screen(ts: Int64, name: String)
    case tap(ts: Int64, x: Double, y: Double, target: NativeTarget?, long: Bool)
    case scroll(ts: Int64, dy: Double, dx: Double?, target: NativeTarget?)
    case input(ts: Int64, target: NativeTarget?)
    case keyboard(ts: Int64, visible: Bool)
    case change(ts: Int64)
    case appState(ts: Int64, background: Bool)
    case error(ts: Int64, message: String, source: String?)
    case trigger(ts: Int64, ruleId: String, trigger: String)
    case identify(ts: Int64)

    var ts: Int64 {
        switch self {
        case let .viewport(ts, _, _), let .screen(ts, _), let .tap(ts, _, _, _, _), let .scroll(ts, _, _, _),
             let .input(ts, _), let .keyboard(ts, _), let .change(ts), let .appState(ts, _), let .error(ts, _, _),
             let .trigger(ts, _, _), let .identify(ts):
            return ts
        }
    }

    /// Counts as activity for a dead-click check.
    var isActivity: Bool {
        switch self {
        case .change, .screen, .scroll, .input, .keyboard: return true
        default: return false
        }
    }
}

extension NativeEvent: Encodable {
    private enum Key: String, CodingKey {
        case ts, type, w, h, name, x, y, target, long, dy, dx, visible, state, message, source, ruleId, trigger
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(ts, forKey: .ts)
        switch self {
        case let .viewport(_, w, h):
            try c.encode("viewport", forKey: .type)
            try c.encode(w, forKey: .w)
            try c.encode(h, forKey: .h)
        case let .screen(_, name):
            try c.encode("screen", forKey: .type)
            try c.encode(name, forKey: .name)
        case let .tap(_, x, y, target, long):
            try c.encode("tap", forKey: .type)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
            try c.encodeIfPresent(target, forKey: .target)
            if long { try c.encode(true, forKey: .long) }
        case let .scroll(_, dy, dx, target):
            try c.encode("scroll", forKey: .type)
            try c.encode(dy, forKey: .dy)
            try c.encodeIfPresent(dx, forKey: .dx)
            try c.encodeIfPresent(target, forKey: .target)
        case let .input(_, target):
            try c.encode("input", forKey: .type)
            try c.encodeIfPresent(target, forKey: .target)
        case let .keyboard(_, visible):
            try c.encode("keyboard", forKey: .type)
            try c.encode(visible, forKey: .visible)
        case .change:
            try c.encode("change", forKey: .type)
        case let .appState(_, background):
            try c.encode("app_state", forKey: .type)
            try c.encode(background ? "background" : "foreground", forKey: .state)
        case let .error(_, message, source):
            try c.encode("error", forKey: .type)
            try c.encode(message, forKey: .message)
            try c.encodeIfPresent(source, forKey: .source)
        case let .trigger(_, ruleId, trigger):
            try c.encode("trigger", forKey: .type)
            try c.encode(ruleId, forKey: .ruleId)
            try c.encode(trigger, forKey: .trigger)
        case .identify:
            try c.encode("identify", forKey: .type)
        }
    }
}

/// One encoded frame: masked JPEG bytes and the metadata the header lists.
struct EncodedFrame: Equatable {
    let ts: Int64
    /// Pixels, equal to the JPEG's SOF.
    let width: Int
    let height: Int
    let jpeg: Data
    let wireframe: Bool
}

/// `NativeFrameMeta`.
private struct FrameMeta: Encodable {
    let ts: Int64
    let w: Int
    let h: Int
    let bytes: Int
    let kind: String?
}

/// `NativeChunkHeader`.
private struct ChunkHeader: Encodable {
    let v = 1
    let seq: Int
    let activity: Bool?
    let frames: [FrameMeta]
    let events: [NativeEvent]
}

/// The frames container: "RBF1", the header length (uint32 big
/// endian), the header JSON, then the frames' JPEG bytes in header order.
enum FramesContainer {
    static let magic: [UInt8] = [0x52, 0x42, 0x46, 0x31]
    static let contentType = "application/vnd.reos.frames"
    static let encoding = "frames"
    static let headerMaxBytes = 65536
    static let maxChunkBytes = 524_288
    static let maxChunks = 120
    static let framesPerChunk = 40
    static let eventsPerChunk = 1000
    static let frameMaxBytes = 98304
    static let clipMaxFrames = 1200

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    /// The header's JSON alone (to size a chunk before building it).
    static func headerJSON(seq: Int, activity: Bool, frames: [EncodedFrame], events: [NativeEvent]) throws -> Data {
        let header = ChunkHeader(
            seq: seq,
            activity: activity ? true : nil,
            frames: frames.map { FrameMeta(ts: $0.ts, w: $0.width, h: $0.height, bytes: $0.jpeg.count, kind: $0.wireframe ? "wireframe" : nil) },
            events: events
        )
        return try encoder.encode(header)
    }

    static func encode(seq: Int, activity: Bool, frames: [EncodedFrame], events: [NativeEvent]) throws -> Data {
        let json = try headerJSON(seq: seq, activity: activity, frames: frames, events: events)
        var out = Data(capacity: 8 + json.count + frames.reduce(0) { $0 + $1.jpeg.count })
        out.append(contentsOf: magic)
        let length = UInt32(json.count)
        out.append(contentsOf: [UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
        out.append(json)
        for frame in frames { out.append(frame.jpeg) }
        return out
    }
}

/// Cuts a clip's frames and events into containers within the server's limits:
/// ≤ 40 frames, ≤ 1,000 events, a header ≤ 64 KiB, a body ≤ `maxBytes`.
/// Frames and events keep their order; each chunk holds the frames and
/// events up to the same moment, so a chunk never reaches back past
/// another's.
enum ChunkPlanner {
    struct Piece: Equatable {
        let frames: [EncodedFrame]
        let events: [NativeEvent]
    }

    static func split(frames: [EncodedFrame], events: [NativeEvent], maxBytes: Int = FramesContainer.maxChunkBytes) -> [Piece] {
        var pieces: [Piece] = []
        var fi = 0
        var ei = 0
        // Room for the header's fixed part, and per frame / per event.
        let budget = maxBytes - 1024
        while fi < frames.count || ei < events.count {
            var takeFrames: [EncodedFrame] = []
            var takeEvents: [NativeEvent] = []
            var bytes = 0
            var headerBytes = 64
            while fi < frames.count || ei < events.count {
                // Next item in time order; events first on a tie.
                let nextFrame = fi < frames.count ? frames[fi] : nil
                let nextEvent = ei < events.count ? events[ei] : nil
                let takeEvent: Bool
                if let e = nextEvent, let f = nextFrame { takeEvent = e.ts <= f.ts } else { takeEvent = nextEvent != nil }
                if takeEvent, let e = nextEvent {
                    let size = eventSize(e)
                    if takeEvents.count >= FramesContainer.eventsPerChunk || headerBytes + size > FramesContainer.headerMaxBytes - 1024 || bytes + size > budget {
                        if takeEvents.isEmpty && takeFrames.isEmpty { ei += 1; continue } // one event alone too big: dropped
                        break
                    }
                    takeEvents.append(e)
                    headerBytes += size
                    bytes += size
                    ei += 1
                } else if let f = nextFrame {
                    let size = f.jpeg.count + 80
                    if takeFrames.count >= FramesContainer.framesPerChunk || headerBytes + 80 > FramesContainer.headerMaxBytes - 1024 || bytes + size > budget {
                        if takeEvents.isEmpty && takeFrames.isEmpty { fi += 1; continue }
                        break
                    }
                    takeFrames.append(f)
                    headerBytes += 80
                    bytes += size
                    fi += 1
                }
            }
            if !takeFrames.isEmpty || !takeEvents.isEmpty {
                pieces.append(Piece(frames: takeFrames, events: takeEvents))
            }
        }
        return pieces
    }

    /// An event's JSON size, plus its comma.
    static func eventSize(_ event: NativeEvent) -> Int {
        ((try? FramesContainer.encoder.encode(event))?.count ?? 512) + 1
    }
}
