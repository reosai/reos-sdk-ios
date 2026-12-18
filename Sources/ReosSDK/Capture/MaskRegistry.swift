import UIKit

/// Views marked `reosMasked`, held weakly. Marking registers at once, so no
/// hierarchy scan is needed to find them.
///
/// Main thread only: a mark set off the main thread hops to it.
final class MaskRegistry {
    static let shared = MaskRegistry()

    private let views = NSHashTable<UIView>.weakObjects()

    func set(_ view: UIView, masked: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                self.set(view, masked: view.reosMasked)
            }
            return
        }
        if masked { views.add(view) } else { views.remove(view) }
        guard self === MaskRegistry.shared else { return }
        if masked { MaskTracker.shared.follow(view) } else { MaskTracker.shared.forget(view) }
    }

    /// Marked views currently alive. Empty off the main thread: callers
    /// capture on the main thread only, and treat a non-main call as a bug
    /// that yields no capture at all.
    var markedViews: [UIView] {
        guard Thread.isMainThread else { return [] }
        return views.allObjects
    }
}

/// Collects the window-coordinate rects to paint over in a screenshot.
enum MaskCollector {
    /// Main thread. Marked views in `window`, plus every secure text field the
    /// walk finds, where the screen shows them. Views that are not drawn
    /// (hidden, alpha ~0, or under one) are skipped. The whole window while a
    /// picture of a masked view that is gone may be on screen.
    static func rects(in window: UIWindow, registry: MaskRegistry = .shared, tracker: MaskTracker = .shared) -> [CGRect] {
        var rects: [CGRect] = []
        for view in registry.markedViews where view.window === window && DrawnView.isOnScreen(view) {
            rects.append(DrawnView.rect(of: view, in: window))
        }
        collectSecureFields(in: window, window: window, tracker: tracker, into: &rects)
        if tracker.state() == .shown { return [window.bounds] }
        rects += tracker.trail(in: window)
        return rects.filter { !$0.isNull && !$0.isEmpty && $0.intersects(window.bounds) }
    }

    private static func collectSecureFields(in view: UIView, window: UIWindow, tracker: MaskTracker, drawn: Bool = true, into rects: inout [CGRect]) {
        // A field in something transparent may be about to fade in: only the
        // tracker can tell (`MaskTracker.trail`).
        let drawn = drawn && DrawnView.isDrawn(view)
        if !drawn, view.isHidden { return }
        if let field = view as? UITextField, field.isSecureTextEntry {
            if drawn { rects.append(DrawnView.rect(of: field, in: window)) }
            tracker.follow(field)
            return
        }
        // A marked view masks its whole frame, so its subtree adds nothing.
        if view.reosMasked, view !== window { return }
        for subview in view.subviews {
            collectSecureFields(in: subview, window: window, tracker: tracker, drawn: drawn, into: &rects)
        }
    }
}
