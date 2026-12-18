import QuartzCore
import UIKit

/// Content the view hierarchy cannot see: a cross-platform wrapper that
/// renders into one native view (Flutter), which cannot
/// answer synchronously. For the Reos wrappers only; import
/// with `@_spi(ReosWrapper) import ReosSDK`. May change in any release.
@_spi(ReosWrapper)
public protocol ReosExternalMaskSource: AnyObject {
    /// Main thread. True while a recording or a screenshot needs reports:
    /// from then on the wrapper calls `ReosExternalMasks.report` for every
    /// frame whose masks change and at least every 50 ms, until false.
    func reosExternalMasksArmed(_ armed: Bool)
    /// Main thread. Whether the wrapper's content is on screen now.
    func reosExternalContentOnScreen() -> Bool
    /// Main thread. How the content's pixels (the reports' rects) map onto
    /// the screen's fixed coordinate space (points) where it is drawn now;
    /// nil when that cannot be told (not on screen, mid-animation). The SDK
    /// asks at arming, after every report and with every mask sample; a
    /// frame around a change, or a nil, is painted over.
    func reosExternalContentTransform() -> CGAffineTransform?
}

/// The wrapper's side of the external mask seam. Reports are in the clock of
/// `nowMicros()` (`CACurrentMediaTime`, microseconds) and in the content's
/// own pixels; `reosExternalContentTransform()` places them on the screen.
@_spi(ReosWrapper)
public enum ReosExternalMasks {
    /// Main thread. One source at a time; a second replaces the first.
    public static func attach(_ source: ReosExternalMaskSource) {
        ExternalMaskHub.shared.attach(source)
    }

    /// Main thread.
    public static func detach(_ source: ReosExternalMaskSource) {
        ExternalMaskHub.shared.detach(source)
    }

    /// The clock every report is in.
    public static func nowMicros() -> Int64 {
        Int64((CACurrentMediaTime() * 1_000_000).rounded(.down))
    }

    /// Main thread. For `reosExternalContentTransform`: the map from
    /// `view`'s pixels (its bounds at its `contentScaleFactor`) to the
    /// screen's fixed coordinate space. nil when the view is in no window or
    /// is empty, or mid-animation: its presentation layers then draw it
    /// elsewhere than its model says, so there is no one place to vouch for.
    public static func contentTransform(of view: UIView) -> CGAffineTransform? {
        guard let window = view.window else { return nil }
        let fixed = window.screen.fixedCoordinateSpace
        let model = transform(scale: view.contentScaleFactor, bounds: view.bounds) { point in
            window.convert(view.convert(point, to: window), to: fixed)
        }
        if let layer = view.layer.presentation() {
            let windowLayer = window.layer.presentation() ?? window.layer
            let drawn = transform(scale: view.contentScaleFactor, bounds: layer.bounds) { point in
                window.convert(layer.convert(point, to: windowLayer), to: fixed)
            }
            guard let model, let drawn, close(model, drawn) else { return nil }
        }
        return model
    }

    /// The affine map from a view's pixels to a space, from where three of
    /// its corners land (`place`); nil for an empty or non-finite one.
    static func transform(scale: CGFloat, bounds: CGRect, place: (CGPoint) -> CGPoint) -> CGAffineTransform? {
        guard scale > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let width = bounds.width * scale
        let height = bounds.height * scale
        let origin = place(CGPoint(x: bounds.minX, y: bounds.minY))
        let right = place(CGPoint(x: bounds.maxX, y: bounds.minY))
        let down = place(CGPoint(x: bounds.minX, y: bounds.maxY))
        let t = CGAffineTransform(
            a: (right.x - origin.x) / width, b: (right.y - origin.y) / width,
            c: (down.x - origin.x) / height, d: (down.y - origin.y) / height,
            tx: origin.x, ty: origin.y
        )
        return [t.a, t.b, t.c, t.d, t.tx, t.ty].allSatisfy(\.isFinite) ? t : nil
    }

    /// Whether two placements agree within half a point.
    static func close(_ a: CGAffineTransform, _ b: CGAffineTransform) -> Bool {
        abs(a.tx - b.tx) < 0.5 && abs(a.ty - b.ty) < 0.5
            && abs(a.a - b.a) < 0.001 && abs(a.b - b.b) < 0.001 && abs(a.c - b.c) < 0.001 && abs(a.d - b.d) < 0.001
    }

    /// One message while armed (main thread). `sequence` counts from 0 after
    /// each arming, one per message. `stateSinceMicros`: when the first frame
    /// showing these rects began. `coveredThroughMicros`: every frame begun up
    /// to then has been reported. `uncertain`: a frame of this state could not
    /// be measured; frames that may show it are painted over.
    public static func report(
        sequence: Int64,
        stateSinceMicros: Int64,
        coveredThroughMicros: Int64,
        rects: [CGRect],
        uncertain: Bool
    ) {
        ExternalMaskHub.shared.report(
            sequence: sequence,
            since: CFTimeInterval(stateSinceMicros) / 1_000_000,
            covered: CFTimeInterval(coveredThroughMicros) / 1_000_000,
            rects: rects,
            uncertain: uncertain
        )
    }
}

/// What the wrapper's reports say about one captured frame.
enum WrapperPlan: Equatable {
    /// Paint these (fixed-space points; may be empty).
    case rects([CGRect])
    /// Paint the whole frame: the reports cannot vouch for it.
    case wholeFrame(Reason)

    enum Reason: Equatable {
        /// No report reaches back to T - lookback (just armed, or restarted
        /// after a lost message).
        case notReady
        /// The wrapper has not confirmed every frame up to T.
        case late
        /// A frame in the window could not be measured.
        case uncertain
        /// The wrapper's view moved on screen around the frame, or could not
        /// be placed.
        case moved
    }
}

/// The wrapper half of the masking rule, kept pure so every failure case is
/// unit-tested. A wrapper that renders its own content (Flutter) reports
/// mask states, not samples:
///
/// - a state is the set of masked rects of the frames the wrapper rendered
///   from `since` on, until the next state (frames with unchanged rects send
///   nothing);
/// - coverage C promises every frame the wrapper began at or before C is
///   described by a state already sent; it comes with every state and on a
///   heartbeat while armed.
///
/// A capture stamped T shows the screen at some moment up to T' (T plus the
/// capture slack, or the measured end of a screenshot's render): a wrapper
/// frame begun at or before T', and no earlier than T - lookback unless it
/// is the one in effect then (the wrapper's frames reach the screen within
/// the lookback). So it is masked with the union of the state in effect at
/// T - lookback and every state begun in (T - lookback, T'], and painted over
/// when coverage has not reached T' by the decision, the reports do not
/// reach back to T - lookback, or one of those states is uncertain. A sequence gap (a lost message) or a state
/// older than the last restarts the history at the message that revealed it:
/// an old state is never trusted across a hole.
///
/// Rects are in the wrapper's own pixels. Where its view sits on screen is
/// native and can change while the wrapper's rects do not (a native layout
/// or animation moves the view), so the SDK samples it itself (`observe`:
/// with every message, at arming and with every mask sample) and keeps runs
/// of equal samples. A frame is placed with the run that holds from
/// T - lookback through T'; when the placement changed in between, or could
/// not be read, the frame is painted over (`.moved`). Two equal samples in a
/// row mean the view stayed put between them.
struct WrapperMaskTimeline {
    struct State: Equatable {
        let since: CFTimeInterval
        let rects: [CGRect]
        let uncertain: Bool
    }

    /// `placement` (nil: could not be read) was sampled at `from`, at `to`
    /// and at every sample between.
    private struct Run {
        let from: CFTimeInterval
        var to: CFTimeInterval
        let placement: CGAffineTransform?
    }

    /// A wrapper frame reaches the screen within 250 ms of its start (a
    /// 60 Hz frame takes 16 to 50 ms; the rest is room for raster jank).
    static let lookback: CFTimeInterval = 0.25
    /// A capture stamped `t` may show the screen up to this much later: a
    /// synchronous `drawHierarchy` of every window takes a few milliseconds.
    static let captureSlack: CFTimeInterval = 0.05
    private static let retain: CFTimeInterval = 2

    private(set) var states: [State] = []
    private var runs: [Run] = []
    private var coverage: CFTimeInterval = -.infinity
    private var knownFrom: CFTimeInterval?
    private var lastSequence: Int64?
    let lookback: CFTimeInterval
    let captureSlack: CFTimeInterval

    init(lookback: CFTimeInterval = WrapperMaskTimeline.lookback, captureSlack: CFTimeInterval = WrapperMaskTimeline.captureSlack) {
        self.lookback = lookback
        self.captureSlack = captureSlack
    }

    /// Restarts: nothing is known until the next message and placement sample.
    mutating func reset() {
        restartMessages()
        runs.removeAll()
    }

    /// A hole in the messages: their history restarts. The SDK's own
    /// placement samples stand.
    private mutating func restartMessages() {
        states.removeAll()
        coverage = -.infinity
        knownFrom = nil
        lastSequence = nil
    }

    /// Runs of equal placement samples kept (for tests: they stay bounded).
    var placementRuns: Int { runs.count }

    /// The wrapper's view mapped its pixels with `placement` at `at` (nil:
    /// it could not be placed).
    mutating func observe(at: CFTimeInterval, placement: CGAffineTransform?) {
        if let last = runs.last {
            if at < last.to { return } // Out of order: a sample is only trusted forwards.
            if last.placement == placement { // A nil run never places a frame, merged or not.
                runs[runs.count - 1].to = at
            } else {
                runs.append(Run(from: at, to: at, placement: placement))
            }
        } else {
            runs.append(Run(from: at, to: at, placement: placement))
        }
        prune()
    }

    mutating func receive(sequence: Int64, since: CFTimeInterval, covered: CFTimeInterval, rects: [CGRect], uncertain: Bool) {
        if let previous = lastSequence, sequence != previous + 1 {
            restartMessages()
        } else if let last = states.last, since < last.since {
            restartMessages()
        }
        lastSequence = sequence
        if knownFrom == nil { knownFrom = since }
        if states.last.map({ since > $0.since }) ?? true {
            states.append(State(since: since, rects: rects, uncertain: uncertain))
        }
        coverage = max(coverage, covered)
        prune()
    }

    /// Keeps two seconds behind coverage, and the state and placement in
    /// effect at the cut.
    private mutating func prune() {
        let cutoff = coverage - Self.retain
        while states.count > 1, states[1].since <= cutoff {
            states.removeFirst()
        }
        while runs.count > 1, runs[1].from <= cutoff {
            runs.removeFirst()
        }
        if let from = knownFrom, let first = states.first, from < first.since { knownFrom = first.since }
    }

    /// Whether a frame captured at `t` can be decided once coverage reaches it.
    func reachesBack(_ t: CFTimeInterval) -> Bool {
        guard let knownFrom, let placedFrom = runs.first?.from else { return false }
        return t - lookback >= max(knownFrom, placedFrom)
    }

    /// Whether every wrapper frame a capture stamped `t` may show has been
    /// reported, and the view placed since: up to `through` when the
    /// capture's end is known (a screenshot), else up to `t` plus the
    /// capture slack.
    func covers(_ t: CFTimeInterval, through: CFTimeInterval? = nil) -> Bool {
        let end = max(through ?? t, t + captureSlack)
        return coverage >= end && (runs.last?.to ?? -.infinity) >= end
    }

    func decide(frameTime t: CFTimeInterval, through: CFTimeInterval? = nil) -> WrapperPlan {
        guard reachesBack(t) else { return .wholeFrame(.notReady) }
        guard covers(t, through: through) else { return .wholeFrame(.late) }
        let start = t - lookback
        let end = max(through ?? t, t + captureSlack)
        // One placement sampled at or before T - lookback and at or after T',
        // unchanged in between.
        guard let placement = runs.first(where: { $0.from <= start && $0.to >= end })?.placement else {
            return .wholeFrame(.moved)
        }
        let first = states.lastIndex(where: { $0.since <= start }) ?? 0
        var rects: [CGRect] = []
        for state in states[first...] {
            if state.since > end { break }
            if state.uncertain { return .wholeFrame(.uncertain) }
            // A rect's image under the transform is covered by its bounding
            // box, even for a rotation.
            rects.append(contentsOf: state.rects.map { $0.applying(placement) })
        }
        return .rects(rects)
    }
}

/// The SDK side of the seam. Captures arm it (a recording for its length, a
/// screenshot for its moment); while armed the wrapper's reports feed a
/// `WrapperMaskTimeline` that recorded frames and screenshots consult
/// whenever the wrapper's content was on screen around them. The hub
/// samples where the wrapper's view sits (`reosExternalContentTransform`) at
/// arming, with every report and with every mask sample (`observePlacement`),
/// so a native move of the view under unchanged wrapper rects is seen.
/// `attach`, `detach`, `arm`, `disarm`, `report`, `observePlacement` and the
/// source calls run on the main thread; `decide` on any thread.
final class ExternalMaskHub {
    static let shared = ExternalMaskHub()

    private weak var source: ReosExternalMaskSource?
    private let clock: () -> CFTimeInterval

    init(clock: @escaping () -> CFTimeInterval = CACurrentMediaTime) {
        self.clock = clock
    }
    private struct Shared {
        var timeline = WrapperMaskTimeline()
        var armCount = 0
    }

    private let shared = Locked(Shared())

    var isAttached: Bool { source != nil }

    func attach(_ newSource: ReosExternalMaskSource) {
        if source === newSource { return }
        let armed = shared.write { state -> Bool in
            state.timeline.reset()
            return state.armCount > 0
        }
        if armed { source?.reosExternalMasksArmed(false) }
        source = newSource
        if armed { newSource.reosExternalMasksArmed(true) }
    }

    func detach(_ oldSource: ReosExternalMaskSource) {
        guard source === oldSource else { return }
        source = nil
        let armed = shared.write { state -> Bool in
            state.timeline.reset()
            return state.armCount > 0
        }
        if armed { oldSource.reosExternalMasksArmed(false) }
    }

    func arm() {
        let first = shared.write { state -> Bool in
            state.armCount += 1
            if state.armCount == 1 { state.timeline.reset() }
            return state.armCount == 1
        }
        if first { source?.reosExternalMasksArmed(true) }
        observePlacement()
    }

    func disarm() {
        let last = shared.write { state -> Bool in
            guard state.armCount > 0 else { return false }
            state.armCount -= 1
            if state.armCount == 0 { state.timeline.reset() }
            return state.armCount == 0
        }
        if last { source?.reosExternalMasksArmed(false) }
    }

    /// Main thread. Whether the wrapper's content is on screen now.
    func contentOnScreen() -> Bool {
        source?.reosExternalContentOnScreen() ?? false
    }

    func report(sequence: Int64, since: CFTimeInterval, covered: CFTimeInterval, rects: [CGRect], uncertain: Bool) {
        let valid = rects.filter { !$0.isNull && !$0.isInfinite && $0.width > 0 && $0.height > 0 }
        // A rect that is not finite is a broken report: trust nothing in it.
        let broken = rects.contains { $0.isNull || $0.isInfinite || !$0.minX.isFinite || !$0.minY.isFinite || !$0.width.isFinite || !$0.height.isFinite }
        shared.write { state in
            guard state.armCount > 0 else { return }
            state.timeline.receive(sequence: sequence, since: since, covered: covered, rects: valid, uncertain: uncertain || broken)
        }
        observePlacement()
    }

    /// Main thread. Samples where the wrapper's view is now (while armed,
    /// with a source: attaching restarts the history).
    func observePlacement() {
        guard let source else { return }
        let placement = source.reosExternalContentTransform()
        let valid = placement.flatMap { t in [t.a, t.b, t.c, t.d, t.tx, t.ty].allSatisfy(\.isFinite) ? t : nil }
        let at = clock()
        shared.write { state in
            guard state.armCount > 0 else { return }
            state.timeline.observe(at: at, placement: valid)
        }
    }

    func reachesBack(_ t: CFTimeInterval) -> Bool { shared.read { $0.timeline.reachesBack(t) } }

    func covers(_ t: CFTimeInterval, through: CFTimeInterval? = nil) -> Bool {
        shared.read { $0.timeline.covers(t, through: through) }
    }

    func decide(frameTime t: CFTimeInterval, through: CFTimeInterval? = nil) -> WrapperPlan {
        shared.read { $0.timeline.decide(frameTime: t, through: through) }
    }
}
