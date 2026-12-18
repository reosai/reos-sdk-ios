import UIKit

/// What is on screen while the app animates, which the model values do not
/// say: a view that fades out has alpha 0 and one that
/// moves has its last position from the first frame on. Main thread.
enum DrawnView {
    /// Whether `view` itself is drawn, by its model or by the layer the
    /// screen shows. Says nothing about the views it is in.
    static func isDrawn(_ view: UIView) -> Bool {
        if !view.isHidden, view.alpha >= 0.01 { return true }
        guard let shown = view.layer.presentation() else { return false }
        return !(view.isHidden && shown.isHidden) && max(Float(view.alpha), shown.opacity) >= 0.01
    }

    /// Drawn, in a window, and so is everything it is in.
    static func isOnScreen(_ view: UIView) -> Bool {
        guard view.window != nil else { return false }
        var current: UIView? = view
        while let v = current {
            if !isDrawn(v) { return false }
            current = v.superview
        }
        return true
    }

    /// Hidden itself or with a view it is in, whatever the alpha.
    static func isHidden(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let v = current {
            if v.isHidden { return true }
            current = v.superview
        }
        return false
    }

    /// Where `view` is drawn, in `window`. While it moves this spans from
    /// where it is shown to where it ends, so a capture a moment earlier or
    /// later is covered too.
    static func rect(of view: UIView, in window: UIWindow) -> CGRect {
        let model = told(view.convert(view.bounds, to: window), in: window)
        let shown = shownRect(of: view, in: window)
        return model.isNull || model.isEmpty ? shown : model.union(shown)
    }

    /// Where the screen shows it at this moment.
    static func shownRect(of view: UIView, in window: UIWindow) -> CGRect {
        if let layer = view.layer.presentation() {
            return told(layer.convert(layer.bounds, to: window.layer.presentation() ?? window.layer), in: window)
        }
        return told(view.convert(view.bounds, to: window), in: window)
    }

    /// Core Animation cannot place a view at some angles of a 3D flip and
    /// answers with an infinite rect, which paints nothing: that is anywhere.
    static func told(_ rect: CGRect, in window: UIWindow) -> CGRect {
        let sides = [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height]
        return rect.isNull || sides.contains { !(abs($0) < 1_000_000) } ? window.bounds : rect
    }
}

/// Follows masked views from one run loop pass to the next, right after the
/// screen was told what changed, for what the views do not say at the moment
/// of a capture. Main thread.
///
/// - The screen may be a frame behind the views, or (SwiftUI) ahead of them:
///   `trail` is where they were a moment ago and where they are heading.
/// - UIKit fades or flips a picture of the old content (`UIView.transition`),
///   and an app may move a snapshot: the view is hidden, in no window, or no
///   longer exists, and nothing says where its picture is. One that went away
///   is remembered while an animation runs (`state`).
final class MaskTracker {
    /// Views masked in every capture.
    static let shared = MaskTracker()
    /// What only replay frames and heatmap backdrops mask (text fields,
    /// alerts, web views): no reason to hide a recording.
    static let replay = MaskTracker()

    enum State {
        /// What the views say, with their trail, is what the screen shows.
        case none
        /// A masked view went away in this very pass, not animated: the
        /// screen still shows it until the pass ends.
        case leaving
        /// A picture of one may be anywhere on screen.
        case shown
    }

    /// How long the screen may be behind, on the screen's clock (`shownFor`).
    static let linger: CFTimeInterval = 0.1
    /// The most one pass counts for on that clock: a main thread that was
    /// blocked has not shown anything new meanwhile.
    private static let longestPass: CFTimeInterval = 1.0 / 30
    /// An app that never stops animating does not lose its frames for good.
    static let longest: CFTimeInterval = 5
    static let maxLayers = 5000

    private final class Trace {
        weak var view: UIView?
        weak var window: UIWindow?
        /// Drawn within its window when the last pass ended. One that was
        /// scrolled out of it is in no picture.
        var onScreen = false
        /// Where it was drawn when the last passes ended, newest last.
        var rects: [(time: CFTimeInterval, rect: CGRect)] = []
        // On the screen's clock:
        var changedAt: CFTimeInterval = 0
        var leftAt: CFTimeInterval?
        init(_ view: UIView) { self.view = view }
    }

    private let clock: () -> CFTimeInterval
    private var traces: [Trace] = []
    private var observer: CFRunLoopObserver?
    /// A pass is on its way that looks again.
    private var wakes = false
    private var lastPass: CFTimeInterval?
    /// The screen's clock: the time passes took, long ones cut short.
    private var shownFor: CFTimeInterval = 0
    /// When the last one went away; nil once no picture of it can be left.
    private var goneAt: CFTimeInterval?
    private var animated = false
    private var quietSince: CFTimeInterval = 0

    init(clock: @escaping () -> CFTimeInterval = CACurrentMediaTime) {
        self.clock = clock
    }

    deinit {
        if let observer { CFRunLoopObserverInvalidate(observer) }
    }

    /// A masked view: marked, or a field a capture found.
    func follow(_ view: UIView) {
        guard !traces.contains(where: { $0.view === view }) else { return }
        traces.append(Trace(view))
        guard observer == nil else { return }
        // After Core Animation's own observer (2 000 000), which commits.
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity([.beforeWaiting, .exit]).rawValue, true, .max
        ) { [weak self] _, _ in self?.passEnded() }
        self.observer = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// No longer masked: what is shown of it may be seen.
    func forget(_ view: UIView) { traces.removeAll { $0.view === view } }

    /// What a capture taken now has to expect.
    func state() -> State {
        if traces.contains(where: { $0.onScreen && !Self.isDrawn($0) }) { return animates() ? .shown : .leaving }
        guard let goneAt, clock() - goneAt <= Self.longest else { return .none }
        return animated || animates() ? .shown : .none
    }

    /// Where the followed views may be drawn in `window` besides where they
    /// are now; nothing for one that stands still.
    func trail(in window: UIWindow) -> [CGRect] {
        let now = clock()
        var trail: [CGRect] = []
        for trace in traces {
            guard trace.window === window, let last = trace.rects.last else { continue }
            if let leftAt = trace.leftAt, shownFor - leftAt > Self.linger { continue }
            let view = trace.view.flatMap { $0.window === window ? $0 : nil }
            let current = view.map { DrawnView.shownRect(of: $0, in: window) } ?? last.rect
            let left = trace.leftAt != nil || !Self.isDrawn(trace)
            guard left || shownFor - trace.changedAt <= Self.linger || !Self.same(last.rect, current) else { continue }
            let places = trace.rects + [(now, current)]
            var all = places.reduce(current) { $0.union($1.rect) }
            // On from here as fast as it has moved, each edge on its own.
            for (from, to) in zip(places, places.dropFirst()) where to.time > from.time {
                let steps = min(6, CGFloat((now - from.time + Self.linger / 2) / (to.time - from.time)))
                let minX = current.minX + steps * min(0, to.rect.minX - from.rect.minX), minY = current.minY + steps * min(0, to.rect.minY - from.rect.minY)
                let maxX = current.maxX + steps * max(0, to.rect.maxX - from.rect.maxX), maxY = current.maxY + steps * max(0, to.rect.maxY - from.rect.maxY)
                all = all.union(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
            }
            // One that grows into place (a SwiftUI scale) starts from nothing.
            if let size = view?.bounds.size {
                all = all.union(CGRect(x: current.midX - size.width / 2, y: current.midY - size.height / 2, width: size.width, height: size.height))
            }
            trail.append(all.insetBy(dx: -8, dy: -8))
        }
        return trail
    }

    // MARK: - Views that may be fading in

    /// A masked view that is transparent as far as the main thread knows.
    /// SwiftUI starts a fade on a thread of its own, so the screen may show
    /// it already; its views say so a frame later.
    struct Doubt {
        weak var view: UIView?
        weak var window: UIWindow?
        let rect: CGRect
    }

    /// To ask for right after a capture.
    func doubts(in windows: [UIWindow]) -> [Doubt] {
        traces.compactMap { trace in
            guard let view = trace.view, let window = view.window, windows.contains(where: { $0 === window }),
                  !DrawnView.isOnScreen(view), !DrawnView.isHidden(view) else { return nil }
            return Doubt(view: view, window: window, rect: DrawnView.rect(of: view, in: window))
        }
    }

    /// Where a capture has to be masked after all: the doubts that came true
    /// within the next ~100 ms. At once when there are none.
    static func settle(_ doubts: [Doubt], completion: @escaping ([(window: UIWindow, rect: CGRect)]) -> Void) {
        guard !doubts.isEmpty else { return completion([]) }
        var shown: [Int: (window: UIWindow, rect: CGRect)] = [:]
        func look(_ times: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + linger / 6) {
                for (i, doubt) in doubts.enumerated() where shown[i] == nil {
                    guard let window = doubt.window else { continue }
                    if let view = doubt.view, view.window === window {
                        if DrawnView.isOnScreen(view) { shown[i] = (window, doubt.rect.union(DrawnView.rect(of: view, in: window)).insetBy(dx: -8, dy: -8)) }
                    } else {
                        shown[i] = (window, doubt.rect.insetBy(dx: -8, dy: -8)) // Gone: nobody can tell any more.
                    }
                }
                if times > 1, shown.count < doubts.count { look(times - 1) } else { completion(Array(shown.values)) }
            }
        }
        look(6)
    }

    /// The screen has been told everything up to now.
    func passEnded() {
        let now = clock()
        shownFor += min(now - (lastPass ?? now), Self.longestPass)
        lastPass = now
        var settling = false
        for trace in traces {
            if let view = trace.view, let window = view.window, DrawnView.isOnScreen(view) {
                let rect = DrawnView.shownRect(of: view, in: window)
                if trace.leftAt != nil { trace.rects = [] }
                if trace.rects.last.map({ !Self.same($0.rect, rect) }) ?? true { trace.changedAt = shownFor }
                trace.rects = trace.rects.suffix(3) + [(now, rect)]
                trace.window = window
                trace.leftAt = nil
                trace.onScreen = DrawnView.rect(of: view, in: window).intersects(window.bounds)
                if shownFor - trace.changedAt <= Self.linger { settling = true }
            } else {
                if trace.onScreen {
                    goneAt = now
                    quietSince = shownFor
                }
                trace.onScreen = false
                let leftAt = trace.leftAt ?? shownFor
                trace.leftAt = leftAt
                if trace.window != nil, shownFor - leftAt <= Self.linger { settling = true }
            }
        }
        traces.removeAll { $0.view == nil && shownFor - ($0.leftAt ?? shownFor) > Self.linger }
        if let gone = goneAt {
            if animates() {
                animated = true
                quietSince = shownFor
            }
            if now - gone > Self.longest || shownFor - quietSince > Self.linger {
                goneAt = nil
                animated = false
            } else {
                settling = true
            }
        }
        // An idle app has no next pass.
        guard settling, !wakes else { return }
        wakes = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.longestPass) { [weak self] in self?.wakes = false }
    }

    private static func isDrawn(_ trace: Trace) -> Bool { trace.view.map(DrawnView.isOnScreen) ?? false }

    private static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5 && abs(a.maxX - b.maxX) < 0.5 && abs(a.maxY - b.maxY) < 0.5
    }

    /// Whether anything in the app's windows is being animated. One that
    /// repeats forever (a spinner) shows no old content.
    private func animates() -> Bool {
        var left = Self.maxLayers
        let windows = Set(MaskSampler.appWindows() + traces.compactMap(\.window))
        return windows.contains { !($0 is PresentationWindow) && Self.animates($0.layer, &left) }
    }

    private static func animates(_ layer: CALayer, _ left: inout Int) -> Bool {
        left -= 1
        guard left > 0 else { return true }
        for key in layer.animationKeys() ?? [] {
            guard let animation = layer.animation(forKey: key) else { continue }
            if animation.repeatCount < 1000, animation.repeatDuration < 60 { return true }
        }
        for sublayer in layer.sublayers ?? [] where animates(sublayer, &left) { return true }
        return false
    }
}
