import UIKit
import WebKit

/// Reads the app's view tree for passive capture. Main thread only.
///
/// One walk per frame finds what the preset paints out, the boxes of a
/// wireframe and a signature of the visible tree (to tell a redraw from an
/// idle screen); the same helpers describe a tapped view and name the
/// visible screen.
enum ViewInspector {
    /// A walk stops here (huge trees: the rest of the frame is painted over,
    /// never left unmasked).
    static let maxViews = 4000

    enum WireKind { case box, text, image }

    struct WireItem {
        let rect: CGRect
        let kind: WireKind
    }

    struct Walk {
        /// Canvas points (the scene's window space), to paint out.
        var masks: [CGRect] = []
        var wire: [WireItem] = []
        var signature: Int = 0
        /// The walk hit `maxViews`: everything not walked is painted over.
        var truncated = false
        /// Where a wrapper's own content (Flutter) is drawn.
        var visited = 0
        /// Views looked at in something transparent.
        var transparent = 0
    }

    // MARK: - Masks and wireframe

    /// Walks the windows (bottom to top) once. `offset` maps a window's
    /// coordinates into the canvas (its frame's origin).
    static func walk(windows: [UIWindow], masking: MaskingConfig, wireframe: Bool, keyboard: CGRect?) -> Walk {
        var walk = Walk()
        var hasher = Hasher()
        for window in windows {
            let ownWindow = window is PresentationWindow
            visit(window, window: window, masking: masking, wireframe: wireframe, ownWindow: ownWindow, walk: &walk, hasher: &hasher)
        }
        for window in windows {
            let trail = MaskTracker.shared.trail(in: window) + MaskTracker.replay.trail(in: window)
            walk.masks += trail.map { $0.offsetBy(dx: window.frame.minX, dy: window.frame.minY) }
        }
        // The keyboard is drawn by another process and never lands in a
        // capture; its frame is painted out anyway.
        if let keyboard, !keyboard.isEmpty { walk.masks.append(keyboard) }
        walk.signature = hasher.finalize()
        return walk
    }

    /// Only the signature, for the dead-click watch between frames. Inside
    /// `quiet` (the view under the finger) only text, images, frames and
    /// the selected / enabled state count: its own highlight is not the app
    /// answering a tap.
    static func signature(windows: [UIWindow], quiet: UIView? = nil) -> Int {
        var walk = Walk()
        var hasher = Hasher()
        for window in windows {
            visit(window, window: window, masking: nil, wireframe: false, ownWindow: window is PresentationWindow, quiet: quiet, walk: &walk, hasher: &hasher)
        }
        return hasher.finalize()
    }

    private static func visit(
        _ view: UIView,
        window: UIWindow,
        masking: MaskingConfig?,
        wireframe: Bool,
        ownWindow: Bool,
        quiet: UIView? = nil,
        inQuiet: Bool = false,
        walk: inout Walk,
        hasher: inout Hasher
    ) {
        if !DrawnView.isDrawn(view) {
            if let masking, !view.isHidden { followMasked(in: view, window: window, masking: masking, ownWindow: ownWindow, walk: &walk) }
            return
        }
        walk.visited += 1
        if walk.visited > maxViews {
            if !walk.truncated, masking != nil {
                // Nothing past this point was looked at: paint all of it.
                walk.truncated = true
                walk.masks.append(window.frame)
            }
            return
        }
        let quietHere = inQuiet || (quiet != nil && view === quiet)
        hash(view, into: &hasher, quiet: quietHere)
        guard let masking else {
            for subview in view.subviews {
                visit(subview, window: window, masking: nil, wireframe: false, ownWindow: ownWindow, quiet: quiet, inQuiet: quietHere, walk: &walk, hasher: &hasher)
            }
            return
        }
        if shouldMask(view, masking: masking, ownWindow: ownWindow) {
            walk.masks.append(contentsOf: canvasRects(of: view, in: window))
            MaskTracker.replay.follow(view)
            // A masked view hides its subtree; its redraws still count.
            hashSubtree(view, into: &hasher, budget: 200)
            return
        }
        if wireframe, let item = wireItem(view, window: window) { walk.wire.append(item) }
        for subview in view.subviews {
            visit(subview, window: window, masking: masking, wireframe: wireframe, ownWindow: ownWindow, walk: &walk, hasher: &hasher)
        }
    }

    /// What would be masked in a view that is transparent, and may be about to
    /// fade in: only the tracker can tell (`MaskTracker.trail`).
    private static func followMasked(in view: UIView, window: UIWindow, masking: MaskingConfig, ownWindow: Bool, walk: inout Walk) {
        walk.transparent += 1
        if walk.transparent > maxViews {
            if !walk.truncated {
                walk.truncated = true
                walk.masks.append(window.frame)
            }
            return
        }
        if shouldMask(view, masking: masking, ownWindow: ownWindow) { return MaskTracker.replay.follow(view) }
        for subview in view.subviews where !subview.isHidden {
            followMasked(in: subview, window: window, masking: masking, ownWindow: ownWindow, walk: &walk)
        }
    }

    /// The masking table: what every preset paints out, plus editable fields
    /// (`basic` and up) and web views (`moderate` and up). Under `strict`
    /// everything is a wireframe anyway, and these are painted solid on it.
    static func shouldMask(_ view: UIView, masking: MaskingConfig, ownWindow: Bool) -> Bool {
        if view.reosMasked { return true }
        if let id = view.accessibilityIdentifier, !id.isEmpty, masking.hiddenIdentifiers.contains(id) { return true }
        if isSensitiveInput(view) { return true }
        if view is WKWebView {
            // The SDK's own pages hold what a participant typed: always out.
            if ownWindow || masking.preset != .basic { return true }
        }
        if isEditableText(view) { return true }
        if isSystemDialog(view) { return true }
        return false
    }

    /// Secure, one-time-code and card fields.
    static func isSensitiveInput(_ view: UIView) -> Bool {
        guard let input = view as? UITextInputTraits else { return false }
        if input.isSecureTextEntry == true { return true }
        guard let type = input.textContentType ?? nil else { return false }
        var sensitive: [UITextContentType] = [.oneTimeCode, .password, .newPassword, .creditCardNumber]
        if #available(iOS 17.0, *) {
            sensitive += [.creditCardSecurityCode, .creditCardExpiration, .creditCardExpirationMonth, .creditCardExpirationYear, .creditCardName, .creditCardGivenName, .creditCardFamilyName, .creditCardMiddleName, .creditCardType]
        }
        return sensitive.contains(type)
    }

    static func isEditableText(_ view: UIView) -> Bool {
        if view is UITextField { return true }
        if let textView = view as? UITextView, textView.isEditable { return true }
        return false
    }

    /// Alerts, share sheets and out-of-process views drawn into the app's
    /// windows (Apple Pay, pickers, Safari view controller).
    static func isSystemDialog(_ view: UIView) -> Bool {
        if let controller = view.next as? UIViewController,
           controller is UIAlertController || controller is UIActivityViewController
        {
            return true
        }
        return NSStringFromClass(type(of: view)).contains("RemoteView")
    }

    /// Where `view` is drawn, in canvas points.
    static func canvasRects(of view: UIView, in window: UIWindow) -> [CGRect] {
        let origin = window.frame.origin
        return [DrawnView.rect(of: view, in: window).offsetBy(dx: origin.x, dy: origin.y)].filter { !$0.isNull && !$0.isEmpty && $0.minX.isFinite && $0.minY.isFinite }
    }

    private static func wireItem(_ view: UIView, window: UIWindow) -> WireItem? {
        guard view !== window else { return nil }
        let rect = view.convert(view.bounds, to: window).offsetBy(dx: window.frame.minX, dy: window.frame.minY)
        guard !rect.isEmpty, rect.minX.isFinite, rect.minY.isFinite else { return nil }
        if view is UILabel || view is UITextField || view is UITextView { return WireItem(rect: rect, kind: .text) }
        if let image = view as? UIImageView, image.image != nil { return WireItem(rect: rect, kind: .image) }
        if view is WKWebView { return WireItem(rect: rect, kind: .image) }
        if view is UIControl { return WireItem(rect: rect, kind: .box) }
        if let color = view.backgroundColor, color.cgColor.alpha > 0.05 { return WireItem(rect: rect, kind: .box) }
        if view.layer.borderWidth > 0 { return WireItem(rect: rect, kind: .box) }
        // A drawn leaf (SwiftUI text and shapes, custom drawing).
        if view.subviews.isEmpty, view.layer.contents != nil { return WireItem(rect: rect, kind: .image) }
        return nil
    }

    // MARK: - Signature

    /// What changes when the view tree redraws: identity, model frame,
    /// alpha, text, image, scroll offset and the layer's backing contents
    /// (a new one on every redraw of a drawn layer, SwiftUI's included).
    private static func hash(_ view: UIView, into hasher: inout Hasher, quiet: Bool = false) {
        hasher.combine(ObjectIdentifier(view))
        let f = view.frame
        hasher.combine(Int((f.minX * 2).rounded()))
        hasher.combine(Int((f.minY * 2).rounded()))
        hasher.combine(Int((f.width * 2).rounded()))
        hasher.combine(Int((f.height * 2).rounded()))
        if !quiet {
            hasher.combine(Int(view.alpha * 20))
            if let contents = view.layer.contents { hasher.combine(ObjectIdentifier(contents as AnyObject)) }
        }
        if let label = view as? UILabel { hasher.combine(label.text) }
        if let image = view as? UIImageView, let shown = image.image { hasher.combine(ObjectIdentifier(shown)) }
        if let scroll = view as? UIScrollView {
            hasher.combine(Int(scroll.contentOffset.x))
            hasher.combine(Int(scroll.contentOffset.y))
        }
        if let control = view as? UIControl {
            hasher.combine(control.isEnabled)
            hasher.combine(control.isSelected)
            if let toggle = control as? UISwitch { hasher.combine(toggle.isOn) }
        }
        if let field = view as? UITextField { hasher.combine(field.text?.count ?? 0) }
        if let text = view as? UITextView { hasher.combine(text.text?.count ?? 0) }
    }

    private static func hashSubtree(_ view: UIView, into hasher: inout Hasher, budget: Int) {
        var left = budget
        var stack = view.subviews
        while let next = stack.popLast(), left > 0 {
            left -= 1
            if next.isHidden || next.alpha < 0.01 { continue }
            hash(next, into: &hasher)
            stack.append(contentsOf: next.subviews)
        }
    }

    // MARK: - Targets

    /// Describes the view a touch landed on: the nearest meaningful
    /// ancestor (control, cell, tab, web view, a view with a tap handler)
    /// or the view itself.
    static func target(for hit: UIView?, in window: UIWindow, masking: MaskingConfig) -> NativeTarget? {
        guard let hit else { return nil }
        var chosen: (UIView, NativeTarget.Kind, Bool)?
        var depth = 0
        var current: UIView? = hit
        while let view = current, view !== window {
            if let kind = interactiveKind(view, depth: depth) {
                chosen = (view, kind, true)
                break
            }
            depth += 1
            current = view.superview
        }
        let (view, kind, interactive) = chosen ?? (hit, plainKind(hit), false)
        var target = NativeTarget(type: kind)
        if let id = view.accessibilityIdentifier, !id.isEmpty {
            target.id = ScreenKey.prefixUTF16(id, NativeTarget.idUnits)
        }
        if !isInsideMasked(view, masking: masking) {
            target.label = TextMask.label(label(of: view, kind: kind), preset: masking.preset, units: NativeTarget.labelUnits)
        }
        target.path = path(of: view, in: window)
        if interactive {
            target.interactive = true
            if let control = view as? UIControl, !control.isEnabled { target.disabled = true }
        }
        let frame = view.convert(view.bounds, to: window).offsetBy(dx: window.frame.minX, dy: window.frame.minY)
        if !frame.isNull, frame.minX.isFinite, frame.minY.isFinite {
            target.frame = NativeTarget.Frame(x: round1(frame.minX), y: round1(frame.minY), w: round1(frame.width), h: round1(frame.height))
        }
        return target
    }

    private static func interactiveKind(_ view: UIView, depth: Int) -> NativeTarget.Kind? {
        switch view {
        case is UISwitch: return .switch
        case is UISlider: return .slider
        case is UITextField: return .textField
        case let text as UITextView where text.isEditable: return .textField
        case is UISegmentedControl: return .button
        case is UIControl: return .button
        case is UITableViewCell, is UICollectionViewCell: return .cell
        case is WKWebView: return .webView
        default: break
        }
        let name = NSStringFromClass(type(of: view))
        if name.contains("TabBarButton") { return .tab }
        if name.contains("BarButton") { return .button }
        // A tap handler on the view or its parent (a handler higher up is
        // usually "tap anywhere to dismiss the keyboard").
        if depth <= 1, view.gestureRecognizers?.contains(where: { $0 is UITapGestureRecognizer && $0.isEnabled && !($0 is TouchObserver) }) == true {
            return .view
        }
        return nil
    }

    private static func plainKind(_ view: UIView) -> NativeTarget.Kind {
        switch view {
        case is UIImageView: return .image
        case is UILabel: return .text
        case let text as UITextView where !text.isEditable: return .text
        default: return .view
        }
    }

    /// Never a field's value: its accessibility label or placeholder.
    private static func label(of view: UIView, kind: NativeTarget.Kind) -> String? {
        if let field = view as? UITextField {
            return nonEmpty(field.accessibilityLabel) ?? nonEmpty(field.placeholder)
        }
        if view is UITextView { return nonEmpty(view.accessibilityLabel) }
        if let button = view as? UIButton {
            return nonEmpty(button.accessibilityLabel) ?? nonEmpty(button.currentTitle)
        }
        if let label = view as? UILabel { return nonEmpty(label.accessibilityLabel) ?? nonEmpty(label.text) }
        if kind == .switch || kind == .slider { return nonEmpty(view.accessibilityLabel) }
        return nonEmpty(view.accessibilityLabel)
    }

    /// Inside something the app or channel marked out (the label of a masked
    /// region is never sent).
    static func isInsideMasked(_ view: UIView, masking: MaskingConfig) -> Bool {
        var current: UIView? = view
        while let v = current {
            if v.reosMasked || isSensitiveInput(v) || isSystemDialog(v) { return true }
            if let id = v.accessibilityIdentifier, !id.isEmpty, masking.hiddenIdentifiers.contains(id) { return true }
            current = v.superview
        }
        return false
    }

    /// The identifier path from the screen root to `view`, `>`-joined, at
    /// most 6 steps and 300 characters (the heatmap selector). A step is the
    /// view's identifier, or its type with its index among siblings of that
    /// type; a step with an identifier names one view, so the path starts there.
    static func path(of view: UIView, in window: UIWindow) -> String? {
        var steps: [String] = []
        var current: UIView? = view
        while let v = current, v !== window, steps.count < 6 {
            if let id = v.accessibilityIdentifier, !id.isEmpty, !looksGenerated(id) {
                steps.append(clean(id))
                break
            }
            steps.append(typeStep(v))
            if v.next is UIViewController { break }
            current = v.superview
        }
        var joined = steps.reversed().joined(separator: ">")
        while joined.utf16.count > NativeTarget.pathUnits, steps.count > 1 {
            steps.removeLast()
            joined = steps.reversed().joined(separator: ">")
        }
        joined = ScreenKey.prefixUTF16(joined, NativeTarget.pathUnits)
        return joined.isEmpty ? nil : joined
    }

    private static func typeStep(_ view: UIView) -> String {
        let name = typeName(type(of: view))
        guard let siblings = view.superview?.subviews else { return name }
        let same = siblings.filter { type(of: $0) == type(of: view) }
        guard same.count > 1, let index = same.firstIndex(where: { $0 === view }) else { return name }
        return "\(name)[\(index)]"
    }

    /// A type's name without module or generic arguments.
    static func typeName(_ type: AnyClass) -> String {
        var name = String(describing: type)
        if let angle = name.firstIndex(of: "<") { name = String(name[..<angle]) }
        if let dot = name.lastIndex(of: ".") { name = String(name[name.index(after: dot)...]) }
        return clean(name)
    }

    /// No control characters, `>` or whitespace runs in a step.
    private static func clean(_ step: String) -> String {
        let collapsed = ScreenKey.collapseWhitespace(ScreenKey.trimJS(step), with: "_")
        return String(String.UnicodeScalarView(collapsed.unicodeScalars.filter { !ScreenKey.isControl($0) && $0 != ">" }))
    }

    /// An identifier that differs per instance (digits, long hex): not a
    /// stable selector.
    private static func looksGenerated(_ id: String) -> Bool {
        id.unicodeScalars.contains { $0.properties.numericType == .decimal } && id.utf16.count >= 8
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    static func round1(_ value: CGFloat) -> Double {
        (Double(value) * 10).rounded() / 10
    }

    // MARK: - Screens

    /// The visible view controller's type name, or nil when there is none.
    static func visibleScreen(in windows: [UIWindow]) -> (name: String, controller: UIViewController)? {
        let hosts = windows.filter { !($0 is PresentationWindow) && $0.rootViewController != nil && $0.windowLevel < .alert }
        guard let window = hosts.last(where: \.isKeyWindow) ?? hosts.last, var controller = window.rootViewController else { return nil }
        var guardCount = 0
        while guardCount < 32 {
            guardCount += 1
            if let presented = controller.presentedViewController, !presented.isBeingDismissed,
               !(presented is UIAlertController), !(presented is UIActivityViewController)
            {
                controller = presented
                continue
            }
            if let nav = controller as? UINavigationController, let top = nav.visibleViewController ?? nav.topViewController, top !== controller {
                controller = top
                continue
            }
            if let tabs = controller as? UITabBarController, let selected = tabs.selectedViewController {
                controller = selected
                continue
            }
            if let split = controller as? UISplitViewController, let last = split.viewControllers.last, last !== controller {
                controller = last
                continue
            }
            if let pages = controller as? UIPageViewController, let first = pages.viewControllers?.first {
                controller = first
                continue
            }
            break
        }
        return (typeName(type(of: controller)), controller)
    }
}

/// `Reos.screen(name)`: the name and the view controller that was visible
/// when the app gave it. It names that controller only, so a name given
/// before capture started, or before a restart, never sticks to whatever
/// screen is visible later. Main thread after `bind`.
///
/// A wrapper's claim (`Reos.wrapperScreen`) names every controller until
/// the next one: React Native and Flutter navigate in JS or Dart, so their
/// controllers say nothing about the screen, and a name sent while a native
/// push is still on its way would otherwise bind to the screen being left.
final class ScreenClaim {
    let name: String
    private let untilReplaced: Bool
    private weak var controller: UIViewController?
    private var bound = false

    init(name: String, untilReplaced: Bool = false) {
        self.name = name
        self.untilReplaced = untilReplaced
    }

    /// Binds the claim to the visible controller now (main thread, or hops
    /// there at once). With none visible yet, the first one seen takes it.
    func bind() {
        let work = {
            guard let visible = ViewInspector.visibleScreen(in: FrameRenderer.captureWindows())?.controller else { return }
            self.controller = visible
            self.bound = true
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Main thread: whether the claim names `visible` (binding an unbound
    /// claim to it). False for good once its controller is gone.
    func names(_ visible: UIViewController) -> Bool {
        if untilReplaced { return true }
        if !bound {
            controller = visible
            bound = true
            return true
        }
        return controller === visible
    }
}
