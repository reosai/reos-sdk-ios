import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Watches the touches of one app window without taking part in them: a gesture recognizer that
/// never recognizes, never cancels, delays or blocks a touch, and runs
/// alongside every other recognizer. No method swizzling.
///
/// A touch that goes up within 10 pt of where it went down is a tap (at the
/// up point); held 500 ms or more it is a long press (at the down point).
/// A touch that moves further starts a scroll watch of the scroll view
/// under it.
final class TouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    static let slop: CGFloat = 10
    static let longPress: CFTimeInterval = 0.5

    struct Tap {
        let point: CGPoint
        let view: UIView?
        let long: Bool
    }

    var onTap: ((Tap, UIWindow) -> Void)?
    var onTouchDown: ((UIView?, UIWindow) -> Void)?
    var onTouchesEnded: (() -> Void)?

    private struct Track {
        let start: CGPoint
        let startedAt: CFTimeInterval
        let view: UIView?
        var moved: Bool
    }

    private var tracks: [ObjectIdentifier: Track] = [:]

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let window = view as? UIWindow else { return }
        for touch in touches {
            let point = touch.location(in: window)
            tracks[ObjectIdentifier(touch)] = Track(start: point, startedAt: touch.timestamp, view: touch.view, moved: false)
            onTouchDown?(touch.view, window)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let window = view as? UIWindow else { return }
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard var track = tracks[id], !track.moved else { continue }
            let p = touch.location(in: window)
            if hypot(p.x - track.start.x, p.y - track.start.y) > Self.slop {
                track.moved = true
                tracks[id] = track
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let window = view as? UIWindow else { return finish() }
        for touch in touches {
            guard let track = tracks.removeValue(forKey: ObjectIdentifier(touch)), !track.moved else { continue }
            let up = touch.location(in: window)
            guard hypot(up.x - track.start.x, up.y - track.start.y) <= Self.slop else { continue }
            let long = touch.timestamp - track.startedAt >= Self.longPress
            onTap?(Tap(point: long ? track.start : up, view: track.view, long: long), window)
        }
        if tracks.isEmpty { finish() }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        for touch in touches { tracks.removeValue(forKey: ObjectIdentifier(touch)) }
        if tracks.isEmpty { finish() }
    }

    override func reset() {
        super.reset()
        tracks.removeAll()
    }

    private func finish() {
        onTouchesEnded?()
        // Never recognized: the touches belong to the app's own handlers.
        if state == .possible { state = .failed }
    }

    override func canPrevent(_: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by _: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_: UIGestureRecognizer, shouldReceive _: UITouch) -> Bool { true }
}
