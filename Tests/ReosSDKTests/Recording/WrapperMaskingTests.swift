import CoreMedia
import CoreVideo
@testable @_spi(ReosWrapper) import ReosSDK
import XCTest

/// The wrapper half of masking (Flutter): rects of frames the wrapper rendered,
/// confirmed per frame. The cases covered here: a moving widget, a
/// static one on an idle and on an animating screen (neither may blank
/// frames), a delayed message and a lost message, each with no unmasked
/// pixel in any encoded frame.
final class WrapperMaskingTests: XCTestCase {
    private let field = CGRect(x: 10, y: 20, width: 100, height: 40)
    private let t: CFTimeInterval = 10_000

    /// Numbers messages as the Dart side does. Its view has sat at
    /// `placement` since long before; each message is received when it
    /// covers (the SDK samples the placement then, as the hub does). The rule
    /// cases are written for a 100 ms lookback and no capture slack; the
    /// simulation uses the defaults.
    private struct Wrapper {
        var timeline: WrapperMaskTimeline
        var placement: CGAffineTransform?
        var sequence: Int64 = 0

        init(_ timeline: WrapperMaskTimeline = WrapperMaskTimeline(lookback: 0.1, captureSlack: 0), placement: CGAffineTransform? = .identity) {
            self.timeline = timeline
            self.placement = placement
            self.timeline.observe(at: 0, placement: placement)
        }

        mutating func send(since: CFTimeInterval, covered: CFTimeInterval, _ rects: [CGRect], uncertain: Bool = false) {
            timeline.receive(sequence: sequence, since: since, covered: covered, rects: rects, uncertain: uncertain)
            timeline.observe(at: covered, placement: placement)
            sequence += 1
        }

        mutating func lose() { sequence += 1 }
    }

    // MARK: - The timeline

    func testAStaticWidgetOnAnIdleScreenRecordsNormally() {
        var wrapper = Wrapper()
        for at in stride(from: -0.4, through: 0.3, by: 0.05) {
            wrapper.send(since: t - 5, covered: t + at, [field])
        }
        for frame in [-0.2, -0.1, 0, 0.1] {
            XCTAssertEqual(wrapper.timeline.decide(frameTime: t + frame), .rects([field]))
        }
    }

    func testAStaticWidgetOnAnAnimatingScreenRecordsNormally() {
        // Frames elsewhere on screen every 16 ms leave the masks unchanged: only coverage moves.
        var wrapper = Wrapper()
        for at in stride(from: -1.0, through: 0.3, by: 0.016) {
            wrapper.send(since: t - 1, covered: t + at, [field])
        }
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .rects([field]))
    }

    func testAMovingWidgetIsMaskedWhereverAFrameOnScreenMayShowIt() {
        var wrapper = Wrapper()
        let positions = (0 ... 40).map { CGRect(x: 10 + CGFloat($0) * 10, y: 20, width: 100, height: 40) }
        wrapper.send(since: t - 1, covered: t - 1, [positions[0]])
        for i in 1 ... 40 {
            let since = t + Double(-320 + i * 16) / 1000
            wrapper.send(since: since, covered: since, [positions[i]])
        }
        wrapper.send(since: t + 0.32, covered: t + 0.4, [positions[40]])
        guard case let .rects(rects) = wrapper.timeline.decide(frameTime: t) else { return XCTFail("expected rects") }
        let begun = (0 ... 40).filter { (-100 ... 0).contains(-320 + $0 * 16) }
        let inEffect = (0 ... 40).last { -320 + $0 * 16 <= -100 }!
        XCTAssertEqual(Set(rects.map(\.minX)), Set(([inEffect] + begun).map { positions[$0].minX }))
    }

    func testACaptureThatEndsLaterMayShowAFrameBegunAfterItsStamp() {
        var wrapper = Wrapper(WrapperMaskTimeline(lookback: 0.1, captureSlack: 0.05))
        let after = CGRect(x: 10, y: 220, width: 100, height: 40)
        wrapper.send(since: t - 1, covered: t, [field])
        wrapper.send(since: t + 0.03, covered: t + 0.2, [after])
        // Within the slack: both frames may be in it.
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .rects([field, after]))
        // A render that ended 150 ms later, coverage short of it: painted.
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t, through: t + 0.25), .wholeFrame(.late))
        wrapper.send(since: t + 0.21, covered: t + 0.3, [field])
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t, through: t + 0.25), .rects([field, after, field]))
    }

    func testADelayedMessagePaintsTheFramesItShouldHaveConfirmed() {
        var wrapper = Wrapper()
        wrapper.send(since: t - 1, covered: t - 0.05, [field])
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .wholeFrame(.late))
        wrapper.send(since: t - 1, covered: t + 0.3, [field])
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t + 0.1), .rects([field]))
    }

    func testALostMessageNeverLetsAnOldStateBeTrusted() {
        let moved = CGRect(x: 10, y: 400, width: 100, height: 40)
        var wrapper = Wrapper()
        wrapper.send(since: t - 1, covered: t - 0.2, [field])
        wrapper.lose()
        wrapper.send(since: t - 0.15, covered: t + 0.3, [moved])
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t - 0.1), .wholeFrame(.notReady))
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t - 0.06), .wholeFrame(.notReady))
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .rects([moved]))
    }

    func testNothingIsTrustedBeforeTheFirstReportOrWithinTheLookbackAfterIt() {
        var wrapper = Wrapper()
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .wholeFrame(.notReady))
        wrapper.send(since: t - 0.05, covered: t + 0.3, [field])
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .wholeFrame(.notReady))
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t + 0.06), .rects([field]))
    }

    func testAnUncertainStatePaintsEveryFrameThatMayShowIt() {
        var wrapper = Wrapper()
        wrapper.send(since: t - 1, covered: t - 1, [field])
        wrapper.send(since: t - 0.03, covered: t - 0.03, [], uncertain: true)
        wrapper.send(since: t + 0.05, covered: t + 0.5, [field])
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .wholeFrame(.uncertain))
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t + 0.151), .rects([field]))
    }

    func testANativeMoveOfTheViewUnderUnchangedRectsPaintsTheFramesAroundIt() {
        var wrapper = Wrapper()
        for at in stride(from: -1.0, through: 0.6, by: 0.05) {
            // The view moves down 300 pt between the samples at T and T + 50 ms; Dart's rects stay.
            if at > 0.01 { wrapper.placement = CGAffineTransform(translationX: 0, y: 300) }
            wrapper.send(since: t - 5, covered: t + at, [field])
        }
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t - 0.2), .rects([field]))
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .rects([field]))
        // The capture may end after the move, or the lookback reaches back before it.
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t, through: t + 0.02), .wholeFrame(.moved))
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t + 0.14), .wholeFrame(.moved))
        // Once the move is past the lookback, the rects follow the view.
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t + 0.16), .rects([field.offsetBy(dx: 0, dy: 300)]))
    }

    func testAViewThatCannotBePlacedPaintsEveryFrameAroundIt() {
        var wrapper = Wrapper()
        for at in stride(from: -1.0, through: 0.6, by: 0.05) {
            wrapper.placement = abs(at) < 0.01 ? nil : .identity
            wrapper.send(since: t - 5, covered: t + at, [field])
        }
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t - 0.2), .rects([field]))
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .wholeFrame(.moved))
        // Two samples of the same place either side of a nil are not one run.
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t + 0.1), .wholeFrame(.moved))
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t + 0.16), .rects([field]))
    }

    func testRectsInPixelsArePlacedWithTheTransformAndFramesWaitForASampleAfterTheEnd() {
        var timeline = WrapperMaskTimeline(lookback: 0.1, captureSlack: 0)
        // 3x pixels, the view 66 pt down; a quarter turn is covered by its bounding box.
        let scaled = CGAffineTransform(a: 1.0 / 3, b: 0, c: 0, d: 1.0 / 3, tx: 0, ty: 66)
        timeline.observe(at: t - 1, placement: scaled)
        timeline.receive(sequence: 0, since: t - 1, covered: t + 0.3, rects: [CGRect(x: 30, y: 60, width: 300, height: 120)], uncertain: false)
        XCTAssertFalse(timeline.covers(t))
        XCTAssertEqual(timeline.decide(frameTime: t), .wholeFrame(.late))
        timeline.observe(at: t + 0.01, placement: scaled)
        XCTAssertTrue(timeline.covers(t))
        guard case let .rects(rects) = timeline.decide(frameTime: t), let rect = rects.first else { return XCTFail("expected rects") }
        XCTAssertEqual(rect.minX, 10, accuracy: 0.001)
        XCTAssertEqual(rect.minY, 86, accuracy: 0.001)
        XCTAssertEqual(rect.width, 100, accuracy: 0.001)
        XCTAssertEqual(rect.height, 40, accuracy: 0.001)
        // A sample out of order is ignored: placement is only trusted forwards.
        timeline.observe(at: t - 0.5, placement: .identity)
        XCTAssertEqual(timeline.decide(frameTime: t), .rects(rects))

        var turned = WrapperMaskTimeline(lookback: 0.1, captureSlack: 0)
        turned.observe(at: t - 1, placement: CGAffineTransform(rotationAngle: .pi / 2))
        turned.receive(sequence: 0, since: t - 1, covered: t + 0.3, rects: [CGRect(x: 0, y: 0, width: 100, height: 40)], uncertain: false)
        turned.observe(at: t + 0.3, placement: CGAffineTransform(rotationAngle: .pi / 2))
        guard case let .rects(turnedRects) = turned.decide(frameTime: t), let box = turnedRects.first else { return XCTFail("expected rects") }
        XCTAssertEqual(box.width, 40, accuracy: 0.001)
        XCTAssertEqual(box.height, 100, accuracy: 0.001)
    }

    func testEqualPlacementSamplesMergeIntoOneRun() {
        var timeline = WrapperMaskTimeline()
        // No source and no report (a native-only recording samples nil every tick): one run.
        for tick in 0 ..< 1000 { timeline.observe(at: t + Double(tick) / 60, placement: nil) }
        XCTAssertEqual(timeline.placementRuns, 1)
        for tick in 1000 ..< 2000 { timeline.observe(at: t + Double(tick) / 60, placement: .identity) }
        XCTAssertEqual(timeline.placementRuns, 2)
    }

    func testTheContentTransformMapsAViewsPixelsToTheFixedSpace() throws {
        // Three of the corners give the map: 3x pixels, 66 pt down.
        let t = try XCTUnwrap(ReosExternalMasks.transform(scale: 3, bounds: CGRect(x: 0, y: 0, width: 100, height: 200)) {
            CGPoint(x: $0.x, y: $0.y + 66)
        })
        XCTAssertEqual(CGPoint(x: 300, y: 600).applying(t), CGPoint(x: 100, y: 266))
        XCTAssertNil(ReosExternalMasks.transform(scale: 3, bounds: .zero) { $0 })
        XCTAssertNil(ReosExternalMasks.transform(scale: 0, bounds: CGRect(x: 0, y: 0, width: 1, height: 1)) { $0 })
        XCTAssertNil(ReosExternalMasks.transform(scale: 1, bounds: CGRect(x: 0, y: 0, width: 1, height: 1)) { _ in CGPoint(x: CGFloat.nan, y: 0) })
        XCTAssertTrue(ReosExternalMasks.close(t, t.translatedBy(x: 0.3, y: 0)))
        XCTAssertFalse(ReosExternalMasks.close(t, t.translatedBy(x: 0, y: 2)))
        XCTAssertFalse(ReosExternalMasks.close(t, t.scaledBy(x: 1.01, y: 1)))

        // A real view in a window: where its pixels land on screen.
        let window = UIWindow(frame: UIScreen.main.bounds)
        let view = UIView(frame: CGRect(x: 20, y: 66, width: 200, height: 100))
        view.contentScaleFactor = 2
        let parent = UIView(frame: CGRect(x: 0, y: 10, width: 300, height: 300))
        parent.addSubview(view)
        XCTAssertNil(ReosExternalMasks.contentTransform(of: view), "in no window")
        window.addSubview(parent)
        let placed = try XCTUnwrap(ReosExternalMasks.contentTransform(of: view))
        let expected = window.convert(CGPoint(x: 120, y: 136), to: window.screen.fixedCoordinateSpace)
        let landed = CGPoint(x: 200, y: 120).applying(placed)
        XCTAssertEqual(landed.x, expected.x, accuracy: 0.001)
        XCTAssertEqual(landed.y, expected.y, accuracy: 0.001)
        // A native move of an ancestor changes the placement.
        parent.frame.origin.y = 300
        XCTAssertNotEqual(ReosExternalMasks.contentTransform(of: view), placed)
    }

    func testALostMessageKeepsThePlacementSamples() {
        var wrapper = Wrapper(placement: CGAffineTransform(translationX: 0, y: 40))
        wrapper.send(since: t - 1, covered: t - 0.2, [field])
        wrapper.lose()
        wrapper.send(since: t - 0.15, covered: t + 0.3, [field])
        XCTAssertEqual(wrapper.timeline.decide(frameTime: t), .rects([field.offsetBy(dx: 0, dy: 40)]))
    }

    /// A simulated Flutter screen: a widget that moves, rests and moves again,
    /// frames that reach the screen 0 to 240 ms after they begin (raster jank),
    /// captures that show the screen up to 40 ms after their stamp, messages
    /// delayed (in order) and some lost, decided 200 ms after capture. The
    /// native view also jumps now and then; a capture shows it where it was
    /// at the moment it shows, and the SDK samples its place with every
    /// message and every capture.
    func testNoFrameOfASimulatedScreenShowsTheWidgetUnmasked() {
        let t = self.t
        for seed in 0 ..< 20 {
            var random = SeededRandom(seed: UInt64(seed + 1))
            var frames: [(begin: Int, rect: CGRect)] = []
            var x: CGFloat = 0
            for at in stride(from: 0, to: 4000, by: 16) {
                let moving = at < 1000 || (2000 ..< 2600).contains(at)
                if moving || random.next(4) == 0 {
                    if moving { x += 7 }
                    frames.append((at, CGRect(x: x, y: 100, width: 100, height: 40)))
                }
            }
            var shownAt: [Int] = []
            for frame in frames { shownAt.append(max(shownAt.last ?? 0, frame.begin + random.next(241))) }
            struct Message { let sent: Int; let since: Int; let rect: CGRect; let covered: Int }
            var messages: [Message] = []
            var last: CGRect?
            var lastSince = 0
            var index = 0
            for clock in 0 ..< 4400 {
                while index < frames.count, frames[index].begin <= clock {
                    let frame = frames[index]
                    index += 1
                    if frame.rect != last {
                        last = frame.rect
                        lastSince = frame.begin
                        messages.append(Message(sent: frame.begin + 2, since: frame.begin, rect: frame.rect, covered: frame.begin + 2))
                    }
                }
                if clock % 50 == 0, let last { messages.append(Message(sent: clock, since: lastSince, rect: last, covered: clock)) }
            }
            // The native view's origin: (moment, offset) steps, a jump every 1.5 to 2.5 s, from
            // their own generator so the rest of the screen is the same with or without them.
            var moveRandom = SeededRandom(seed: UInt64(seed + 1_001))
            var moves: [(at: Int, offset: CGPoint)] = [(0, .zero)]
            var moveAt = 500 + moveRandom.next(1000)
            while moveAt < 4400 {
                moves.append((moveAt, CGPoint(x: moveRandom.next(40), y: moveRandom.next(400))))
                moveAt += 1500 + moveRandom.next(1000)
            }
            func offset(at ms: Int) -> CGPoint { moves.last { $0.at <= ms }!.offset }
            func placement(at ms: Int) -> CGAffineTransform {
                let o = offset(at: ms)
                return CGAffineTransform(translationX: o.x, y: o.y)
            }
            var delivered = 0
            let arrivals: [(at: Int, sequence: Int64, message: Message, lost: Bool)] = messages.enumerated().map { offset, message in
                // One message in twenty held 100 to 300 ms (a busy main thread), holding back those after it.
                delivered = max(delivered, message.sent + (random.next(20) == 0 ? 100 + random.next(200) : random.next(8)))
                return (delivered, Int64(offset), message, random.next(100) == 0)
            }
            var timeline = WrapperMaskTimeline()
            var masked = 0
            var moved = 0
            var painted = 0
            // Events in time order (stable: deliveries before captures and decisions at the same moment).
            var events: [(at: Int, order: Int, run: () -> Void)] = []
            for arrival in arrivals {
                events.append((arrival.at, 0, {
                    if !arrival.lost {
                        let m = arrival.message
                        timeline.receive(sequence: arrival.sequence, since: t + Double(m.since) / 1000, covered: t + Double(m.covered) / 1000, rects: [m.rect], uncertain: false)
                    }
                    timeline.observe(at: t + Double(arrival.at) / 1000, placement: placement(at: arrival.at))
                }))
            }
            for capture in stride(from: 120, to: 4000, by: 66) {
                let seen = capture + random.next(41)
                events.append((capture, 1, { timeline.observe(at: t + Double(capture) / 1000, placement: placement(at: capture)) }))
                events.append((capture + 200, 2, {
                    let visible = frames.indices.filter { shownAt[$0] <= seen }.max { frames[$0].begin < frames[$1].begin }
                    switch timeline.decide(frameTime: t + Double(capture) / 1000) {
                    case .wholeFrame(.moved):
                        moved += 1
                    case .wholeFrame:
                        painted += 1
                    case let .rects(rects):
                        masked += 1
                        if let visible {
                            let o = offset(at: seen)
                            let shown = frames[visible].rect.offsetBy(dx: o.x, dy: o.y)
                            XCTAssertTrue(rects.contains { $0.contains(shown) }, "seed \(seed): frame at \(capture) ms shows \(shown) outside \(rects)")
                        }
                    }
                }))
            }
            for event in events.enumerated().sorted(by: { ($0.element.at, $0.element.order, $0.offset) < ($1.element.at, $1.element.order, $1.offset) }) {
                event.element.run()
            }
            // Fail closed must not mean always closed: a move costs only the frames whose window
            // meets it (the lookback, a sample gap and the slack: at most 7 captures 66 ms apart),
            // and the frames the reports vouch for (masked, or painted for a move alone) outnumber the rest.
            XCTAssertLessThanOrEqual(moved, 7 * (moves.count - 1), "seed \(seed)")
            XCTAssertGreaterThan(masked + moved, painted, "seed \(seed): fail closed must not mean always closed")
        }
    }

    // MARK: - The planner

    private func samples(onScreen: Bool) -> [MaskSample] {
        stride(from: t - 0.3, through: t + 0.3, by: 0.016).map {
            var sample = MaskSample(time: $0, rects: [], complete: true, walkTime: $0, screenSize: CGSize(width: 400, height: 800))
            sample.wrapperOnScreen = onScreen
            return sample
        }
    }

    func testTheWrapperJoinsThePlanOnlyWhileItsContentIsOnScreen() {
        let rect = CGRect(x: 0, y: 500, width: 300, height: 60)
        XCTAssertEqual(MaskPlanner.plan(frameTime: t, samples: samples(onScreen: true), wrapper: { _ in .rects([rect]) }), .rects([rect]))
        XCTAssertEqual(MaskPlanner.plan(frameTime: t, samples: samples(onScreen: true), wrapper: { _ in .wholeFrame(.late) }), .wholeFrame(.wrapper(.late)))
        XCTAssertEqual(MaskPlanner.plan(frameTime: t, samples: samples(onScreen: false), wrapper: { _ in .wholeFrame(.late) }), .rects([]))
    }

    // MARK: - The hub

    private final class Source: ReosExternalMaskSource {
        var armed: [Bool] = []
        var onScreen = true
        var transform: CGAffineTransform? = .identity
        func reosExternalMasksArmed(_ armed: Bool) { self.armed.append(armed) }
        func reosExternalContentOnScreen() -> Bool { onScreen }
        func reosExternalContentTransform() -> CGAffineTransform? { transform }
    }

    /// A hub whose clock the test moves.
    private final class Clock {
        var now: CFTimeInterval = 0
    }

    private func hub(_ clock: Clock) -> ExternalMaskHub {
        ExternalMaskHub(clock: { clock.now })
    }

    func testCapturesArmTheSourceOnceAndReportsWhileDisarmedAreIgnored() {
        let clock = Clock()
        let hub = hub(clock)
        let source = Source()
        hub.attach(source)
        clock.now = t - 2
        hub.report(sequence: 0, since: t - 1, covered: t + 1, rects: [field], uncertain: false)
        hub.arm()
        hub.arm()
        XCTAssertEqual(hub.decide(frameTime: t), .wholeFrame(.notReady))
        clock.now = t + 1
        hub.report(sequence: 0, since: t - 1, covered: t + 1, rects: [field], uncertain: false)
        XCTAssertEqual(hub.decide(frameTime: t), .rects([field]))
        hub.disarm()
        hub.disarm()
        hub.disarm()
        XCTAssertEqual(source.armed, [true, false])
        hub.arm()
        XCTAssertEqual(hub.decide(frameTime: t), .wholeFrame(.notReady), "a new arming starts afresh")
        hub.detach(source)
        XCTAssertEqual(source.armed, [true, false, true, false])
    }

    func testTheHubPlacesTheRectsWhereTheSourceSaysTheViewIs() {
        let clock = Clock()
        let hub = hub(clock)
        let source = Source()
        source.transform = CGAffineTransform(translationX: 0, y: 66)
        hub.attach(source)
        clock.now = t - 2
        hub.arm()
        clock.now = t + 0.3
        hub.report(sequence: 0, since: t - 1, covered: t + 0.3, rects: [field], uncertain: false)
        XCTAssertEqual(hub.decide(frameTime: t), .rects([field.offsetBy(dx: 0, dy: 66)]))
        // The view moves; the next sample (with the next report) sees it.
        source.transform = .identity
        clock.now = t + 0.35
        hub.report(sequence: 1, since: t - 1, covered: t + 0.35, rects: [field], uncertain: false)
        // T + 0.26 ends (with the slack) after the last sample of the old place.
        XCTAssertEqual(hub.decide(frameTime: t + 0.26), .wholeFrame(.moved))
        // A source that cannot place its view, or places it at infinity, paints the frames over.
        for transform in [nil, CGAffineTransform(translationX: .infinity, y: 0)] {
            let other = self.hub(clock)
            let unplaced = Source()
            unplaced.transform = transform
            other.attach(unplaced)
            clock.now = t - 2
            other.arm()
            clock.now = t + 0.3
            other.report(sequence: 0, since: t - 1, covered: t + 0.3, rects: [field], uncertain: false)
            XCTAssertEqual(other.decide(frameTime: t), .wholeFrame(.moved))
            withExtendedLifetime(unplaced) {}
        }
    }

    func testANonFiniteRectMakesTheReportUncertain() {
        let clock = Clock()
        let hub = hub(clock)
        let source = Source() // The hub holds its source weakly.
        hub.attach(source)
        clock.now = t - 2
        hub.arm()
        clock.now = t + 1
        hub.report(sequence: 0, since: t - 1, covered: t + 1, rects: [CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10)], uncertain: false)
        XCTAssertEqual(hub.decide(frameTime: t), .wholeFrame(.uncertain))
        withExtendedLifetime(source) {}
    }

    // MARK: - The pipeline: no unmasked pixel reaches the encoder

    /// A white 400x800 screen with a black 60x40 "Flutter widget" drawn where
    /// the wrapper frame on screen at each capture put it. A simulated
    /// wrapper reports through a hub on its own thread; `script` shapes it.
    private struct Script {
        /// The widget's x for a wrapper frame begun at `ms` since the start, nil: no frame then.
        var position: (Int) -> CGFloat?
        /// Frames reach the screen this long after they begin.
        var displayDelayMs = 40
        /// Messages sent in this range are held until it ends (a stalled channel).
        var heldMs: Range<Int>?
        /// Messages with these sequence numbers are dropped.
        var lost: Set<Int64> = []
    }

    private func recordWrapper(seconds: Double, script: Script) throws -> (frames: [CVPixelBuffer], stats: FramePipeline.Stats) {
        // The first state is the screen as it already was (below), so the
        // arming sample of the view's place is dated a second back too.
        let backdated = Locked(true)
        let hub = ExternalMaskHub(clock: {
            backdated.write { first in
                defer { first = false }
                return CACurrentMediaTime() - (first ? 1 : 0)
            }
        })
        let source = Source() // The hub holds its source weakly: kept to the end below.
        hub.attach(source)
        hub.arm()
        let start = CACurrentMediaTime()
        let size = CGSize(width: 60, height: 40)
        // The wrapper: frames every 16 ms, a state when the position changes, a heartbeat every 50 ms.
        let shown = Locked<[(at: CFTimeInterval, x: CGFloat)]>([])
        let running = Locked(true)
        let wrapperThread = Thread {
            var sequence: Int64 = 0
            var lastX: CGFloat?
            var since = start
            var lastHeartbeat = -1.0
            var held: [() -> Void] = []
            func send(_ x: CGFloat, since: CFTimeInterval, covered: CFTimeInterval, now ms: Int) {
                let number = sequence
                sequence += 1
                let rect = CGRect(origin: CGPoint(x: x, y: 300), size: size)
                let message = { hub.report(sequence: number, since: since, covered: covered, rects: [rect], uncertain: false) }
                if script.lost.contains(number) { return }
                if let range = script.heldMs, range.contains(ms) { held.append(message); return }
                held.forEach { $0() }
                held.removeAll()
                message()
            }
            var frameMs = 0
            while running.read({ $0 }) {
                let now = CACurrentMediaTime()
                let ms = Int((now - start) * 1000)
                if ms >= frameMs {
                    if let x = script.position(frameMs) {
                        // The first state is the screen as it already was when the capture began.
                        let begun = frameMs == 0 ? start - 1 : start + Double(frameMs) / 1000
                        shown.write { $0.append((begun + Double(script.displayDelayMs) / 1000, x)) }
                        if x != lastX {
                            lastX = x
                            since = begun
                            send(x, since: begun, covered: CACurrentMediaTime(), now: ms)
                        }
                    }
                    frameMs += 16
                }
                if let x = lastX, now - lastHeartbeat >= 0.05 {
                    lastHeartbeat = now
                    send(x, since: since, covered: CACurrentMediaTime(), now: ms)
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        wrapperThread.start()

        let samples: FramePipeline.SampleSource = { from, to in
            let now = CACurrentMediaTime()
            return stride(from: from, through: min(to, now), by: 0.016).map {
                var sample = MaskSample(time: $0, rects: [], complete: true, walkTime: $0, screenSize: CGSize(width: 400, height: 800))
                sample.wrapperOnScreen = true
                return sample
            }
        }
        let encoder = FragmentEncoder(includeAudio: false)
        let sink = FragmentSink()
        let pipeline = FramePipeline(encoder: encoder, expectsAudio: false, samples: samples, wrapper: { hub.decide(frameTime: $0) })
        pipeline.onFragment = sink.append
        pipeline.start()
        let end = start + seconds
        while CACurrentMediaTime() < end {
            let now = CACurrentMediaTime()
            let buffer = TestFrames.buffer(width: 400, height: 800)
            if let x = shown.read({ $0.last { $0.at <= now }?.x }) {
                Self.fill(buffer, CGRect(origin: CGPoint(x: x, y: 300), size: size))
            }
            pipeline.ingest(video: TestFrames.sample(buffer, at: now))
            Thread.sleep(forTimeInterval: 1.0 / 30)
        }
        let done = expectation(description: "finished")
        pipeline.finish { done.fulfill() }
        wait(for: [done], timeout: 10)
        running.write { $0 = false }
        withExtendedLifetime(source) {}
        return (try TestMedia.decodeFrames(TestMedia.write(sink.joined)), pipeline.statistics)
    }

    private static func fill(_ buffer: CVPixelBuffer, _ rect: CGRect) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in Int(rect.minY) ..< Int(rect.maxY) {
            for x in max(0, Int(rect.minX)) ..< min(400, Int(rect.maxX)) {
                let pixel = base + y * stride + x * 4
                pixel[0] = 0; pixel[1] = 0; pixel[2] = 0
            }
        }
    }

    /// Pixels of the widget (black) that survived into a decoded frame.
    private static func darkPixels(_ buffer: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var dark = 0
        for y in 0 ..< CVPixelBufferGetHeight(buffer) {
            let row = base + y * stride
            for x in 0 ..< CVPixelBufferGetWidth(buffer) where row[x * 4 + 1] < 64 {
                dark += 1
            }
        }
        return dark
    }

    private func assertNoUnmaskedPixel(_ frames: [CVPixelBuffer], file: StaticString = #filePath, line: UInt = #line) {
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(Self.darkPixels(frame), 0, "frame \(index) shows the widget", file: file, line: line)
        }
    }

    func testAMovingWidgetNeverShowsInAnEncodedFrame() throws {
        let (frames, stats) = try recordWrapper(seconds: 1.6, script: Script(position: { ms in CGFloat(20 + ms / 16 * 5 % 300) }))
        XCTAssertGreaterThan(frames.count, 20)
        assertNoUnmaskedPixel(frames)
        XCTAssertGreaterThan(stats.framesMasked, stats.framesPaintedWhole)
    }

    func testAStaticWidgetOnAnIdleScreenIsMaskedWithoutBlankFrames() throws {
        // One frame at the start, then nothing: only heartbeats.
        let (frames, stats) = try recordWrapper(seconds: 1.2, script: Script(position: { ms in ms == 0 ? 120 : nil }))
        XCTAssertGreaterThan(frames.count, 15)
        assertNoUnmaskedPixel(frames)
        XCTAssertEqual(stats.framesPaintedWhole, 0)
    }

    func testAStaticWidgetOnAnAnimatingScreenIsMaskedWithoutBlankFrames() throws {
        // Frames every 16 ms (something else animates), the widget stays put.
        let (frames, stats) = try recordWrapper(seconds: 1.2, script: Script(position: { _ in 120 }))
        XCTAssertGreaterThan(frames.count, 15)
        assertNoUnmaskedPixel(frames)
        XCTAssertEqual(stats.framesPaintedWhole, 0)
    }

    func testADelayedMessagePaintsFramesInsteadOfTrustingOldRects() throws {
        // The widget moves while the channel holds every message for 400 ms.
        var script = Script(position: { ms in (500 ..< 900).contains(ms) ? CGFloat(20 + (ms - 500) / 16 * 8) : (ms < 500 ? 20 : 220) })
        script.heldMs = 450 ..< 850
        let (frames, stats) = try recordWrapper(seconds: 1.6, script: script)
        assertNoUnmaskedPixel(frames)
        XCTAssertGreaterThan(stats.framesPaintedWhole, 0)
        XCTAssertGreaterThan(stats.framesMasked, 0)
    }

    func testALostMessagePaintsFramesInsteadOfTrustingOldRects() throws {
        // The widget jumps once; the state message saying so is lost.
        var script = Script(position: { ms in ms < 600 ? 20 : 250 })
        // Message 0 is the first state; heartbeats follow every 50 ms, so the jump at 600 ms is about message 13.
        script.lost = Set(10 ... 16)
        let (frames, stats) = try recordWrapper(seconds: 1.4, script: script)
        assertNoUnmaskedPixel(frames)
        XCTAssertGreaterThan(stats.framesPaintedWhole, 0)
    }
}

/// xorshift, for repeatable simulations.
struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }

    mutating func next(_ bound: Int) -> Int {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Int(state % UInt64(bound))
    }
}
