import QuartzCore
import UIKit
import WebKit

/// Where masked content was on screen at one moment.
/// Rects are in the screen's fixed (portrait-up) coordinate space, points.
struct MaskSample: Equatable {
    /// Host time (`CACurrentMediaTime`) the rects were read at.
    let time: CFTimeInterval
    let rects: [CGRect]
    /// False when a provider threw or ran past its budget, or a masked view
    /// that is gone may still show: every frame whose
    /// window holds this sample is painted over.
    let complete: Bool
    /// When the secure-field walk whose fields this sample includes ran.
    let walkTime: CFTimeInterval
    /// The fixed screen size the rects are relative to.
    let screenSize: CGSize
    /// A wrapper's own content (Flutter) was on screen: its reports apply to
    /// every frame whose window holds this sample.
    var wrapperOnScreen = false
}

/// What to paint on one frame.
enum MaskPlan: Equatable {
    /// Paint these (fixed-space points; may be empty).
    case rects([CGRect])
    /// Paint the whole frame.
    case wholeFrame(Reason)

    enum Reason: Equatable {
        /// No main-thread sample after T + lead: the main thread stalled.
        case stalled
        /// The last walk is older than T + lead.
        case staleWalk
        /// A provider failed in the window.
        case incomplete
        /// The frame's geometry does not match the screen.
        case geometry
        /// A wrapper's reports cannot vouch for the frame.
        case wrapper(WrapperPlan.Reason)
    }
}

/// The delayed, fail-closed masking decision, kept pure for tests: a frame at T
/// is masked with the union of every sample in [T - 100 ms, T + 200 ms], and
/// painted over whole when the main thread produced no sample after
/// T + 100 ms, the last walk is older than T + 100 ms, or any sample in the
/// window is incomplete. When a sample of the window saw a wrapper's content
/// on screen (Flutter), the wrapper's own plan for T joins: its rects are
/// added, and a frame it cannot vouch for is painted over.
enum MaskPlanner {
    static func plan(
        frameTime t: CFTimeInterval,
        samples: [MaskSample],
        wrapper: (CFTimeInterval) -> WrapperPlan = { _ in .rects([]) },
        lead: CFTimeInterval = RecordingConfig.maskLead,
        lag: CFTimeInterval = RecordingConfig.maskLag
    ) -> MaskPlan {
        let window = samples.filter { $0.time >= t - lead && $0.time <= t + lag }
        guard window.contains(where: { $0.time > t + lead }) else { return .wholeFrame(.stalled) }
        guard window.allSatisfy(\.complete) else { return .wholeFrame(.incomplete) }
        guard let lastWalk = window.map(\.walkTime).max(), lastWalk >= t + lead else { return .wholeFrame(.staleWalk) }
        var rects = window.flatMap(\.rects)
        if window.contains(where: \.wrapperOnScreen) {
            switch wrapper(t) {
            case let .wholeFrame(reason): return .wholeFrame(.wrapper(reason))
            case let .rects(extra): rects.append(contentsOf: extra)
            }
        }
        return .rects(rects)
    }

    /// Maps fixed-space rects onto a frame: `sourceSize` is the captured
    /// image's pixels, `content` where it sits in the encoded buffer. nil
    /// when the frame does not have the screen's shape (the mapping would be
    /// a guess, so the caller paints the whole frame).
    static func pixelRects(_ rects: [CGRect], screenSize: CGSize, sourceSize: CGSize, content: CGRect) -> [CGRect]? {
        guard screenSize.width > 0, screenSize.height > 0, sourceSize.width > 0, sourceSize.height > 0 else { return nil }
        let screenAspect = screenSize.width / screenSize.height
        let sourceAspect = sourceSize.width / sourceSize.height
        guard abs(screenAspect - sourceAspect) / screenAspect < 0.02 else { return nil }
        let sx = content.width / screenSize.width
        let sy = content.height / screenSize.height
        let outset = RecordingConfig.maskOutsetPixels
        return rects.map { rect in
            CGRect(
                x: content.minX + rect.minX * sx,
                y: content.minY + rect.minY * sy,
                width: rect.width * sx,
                height: rect.height * sy
            ).insetBy(dx: -outset, dy: -outset)
        }
    }
}

/// Reads masked rects on the main thread once per display frame, stamped
/// with host time, so a frame captured off the main thread can be masked
/// with the geometry around it:
///
/// - views marked `reosMasked` (the weak registry, no scan needed);
/// - secure text fields found by a hierarchy walk every 50 ms (at least the
///   10 Hz the contract asks, so one lands in every 100 ms window);
/// - the keyboard, while a masked field is being edited (ReplayKit captures it);
/// - synchronous providers (internal; no wrapper uses one), each held to 4 ms;
/// - whether a wrapper's own content (Flutter) is on screen, whose masks come
///   from its reports (`ExternalMaskHub`, armed while sampling runs).
///
/// Positions are where the screen shows a view, not only its model
/// (`DrawnView`), and a sample is incomplete while a picture of a masked view
/// that is gone may be on screen (`MaskTracker`).
final class MaskSampler {
    typealias Provider = () throws -> [CGRect]

    private let store = Locked(Store())
    private struct Store {
        var samples: [MaskSample] = []
    }

    // Main thread only.
    private var displayLink: CADisplayLink?
    private var walkedFields = NSHashTable<UIView>.weakObjects()
    private var lastWalk: CFTimeInterval = -.infinity
    private var maskedFocus = false
    private var keyboardRect: CGRect?
    private var keyboardObservers: [NSObjectProtocol] = []
    private var providers: [String: Provider] = [:]
    private let clock: () -> CFTimeInterval
    private let windows: () -> [UIWindow]
    private let registry: MaskRegistry
    private let focused: () -> UIView?
    private let external: ExternalMaskHub
    private let tracker: MaskTracker
    private var armed = false

    init(
        clock: @escaping () -> CFTimeInterval = CACurrentMediaTime,
        windows: @escaping () -> [UIWindow] = MaskSampler.appWindows,
        registry: MaskRegistry = .shared,
        focused: @escaping () -> UIView? = { UIResponder.reosCurrentFirstResponder() as? UIView },
        external: ExternalMaskHub = .shared,
        tracker: MaskTracker = .shared
    ) {
        self.clock = clock
        self.windows = windows
        self.registry = registry
        self.focused = focused
        self.external = external
        self.tracker = tracker
    }

    deinit {
        displayLink?.invalidate()
        keyboardObservers.forEach(NotificationCenter.default.removeObserver)
        if armed {
            let external = self.external
            DispatchQueue.main.async { external.disarm() }
        }
    }

    /// Main thread.
    func start() {
        guard displayLink == nil else { return }
        if !armed {
            armed = true
            external.arm()
        }
        let link = CADisplayLink(target: DisplayLinkTarget(self), selector: #selector(DisplayLinkTarget.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
        let center = NotificationCenter.default
        keyboardObservers.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            self?.keyboardWillChange(note)
        })
        keyboardObservers.append(center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
            self?.keyboardRect = nil
        })
        sample()
    }

    /// Main thread.
    func stop() {
        if armed {
            armed = false
            external.disarm()
        }
        displayLink?.invalidate()
        displayLink = nil
        keyboardObservers.forEach(NotificationCenter.default.removeObserver)
        keyboardObservers.removeAll()
    }

    /// Main thread. Internal: wrappers that report rects synchronously.
    func setProvider(_ id: String, _ provider: Provider?) {
        providers[id] = provider
    }

    /// Any thread: the wrapper's plan for a frame captured at `t`.
    func wrapperPlan(at t: CFTimeInterval) -> WrapperPlan {
        external.decide(frameTime: t)
    }

    /// Any thread: samples from `start` on (the last couple of seconds).
    func samples(from: CFTimeInterval, to: CFTimeInterval) -> [MaskSample] {
        store.read { $0.samples.filter { $0.time >= from && $0.time <= to } }
    }

    // MARK: - Sampling (main thread)

    /// One sample: called on every display frame, and by tests.
    func sample() {
        let now = clock()
        let windows = self.windows()
        if now - lastWalk >= RecordingConfig.walkInterval {
            walk(windows)
            lastWalk = now
        }
        let screen = windows.first?.screen ?? UIScreen.main
        let fixed = screen.fixedCoordinateSpace
        var rects: [CGRect] = []

        for view in registry.markedViews {
            guard let window = view.window, DrawnView.isOnScreen(view) else { continue }
            rects.append(window.convert(DrawnView.rect(of: view, in: window), to: fixed))
        }
        for field in walkedFields.allObjects {
            guard let window = field.window, DrawnView.isOnScreen(field) else { continue }
            rects.append(window.convert(DrawnView.rect(of: field, in: window), to: fixed))
        }
        if maskedFocus, let keyboardRect {
            rects.append(screen.coordinateSpace.convert(keyboardRect, to: fixed))
        }

        // Last, so it knows every masked view of this moment.
        var complete = tracker.state() != .shown
        for (_, provider) in providers {
            let started = CACurrentMediaTime()
            do {
                let provided = try provider()
                if CACurrentMediaTime() - started > RecordingConfig.providerBudget {
                    complete = false
                } else {
                    rects.append(contentsOf: provided)
                }
            } catch {
                complete = false
            }
        }

        let bounds = fixed.bounds
        external.observePlacement()
        let sample = MaskSample(
            time: now,
            rects: rects.filter { !$0.isNull && !$0.isEmpty && $0.intersects(bounds) },
            complete: complete,
            walkTime: lastWalk,
            screenSize: bounds.size,
            wrapperOnScreen: external.contentOnScreen()
        )
        store.write { store in
            store.samples.append(sample)
            let horizon = now - RecordingConfig.sampleHistory
            if let first = store.samples.firstIndex(where: { $0.time >= horizon }), first > 0 {
                store.samples.removeFirst(first)
            }
        }
    }

    /// Finds secure text inputs in every window, and whether the focused
    /// input is one to keep out of the recording (its keyboard is then
    /// masked too).
    private func walk(_ windows: [UIWindow]) {
        let found = NSHashTable<UIView>.weakObjects()
        for window in windows where !window.isHidden {
            Self.collectSecureInputs(in: window, into: found)
        }
        walkedFields = found
        found.allObjects.forEach(tracker.follow)
        maskedFocus = Self.isMaskedInput(focused())
    }

    private static func collectSecureInputs(in view: UIView, into found: NSHashTable<UIView>) {
        // Also in what is transparent: it may fade in before the next walk,
        // and a sample takes only what is drawn.
        if view.isHidden, !DrawnView.isDrawn(view) { return }
        // Host web views are not inspected: a page with secrets is
        // marked as a whole.
        if view is WKWebView { return }
        if let input = view as? UITextInputTraits, input.isSecureTextEntry == true {
            found.add(view)
            return
        }
        for subview in view.subviews {
            collectSecureInputs(in: subview, into: found)
        }
    }

    static func isMaskedInput(_ view: UIView?) -> Bool {
        guard let view else { return false }
        if let input = view as? UITextInputTraits, input.isSecureTextEntry == true { return true }
        var current: UIView? = view
        while let candidate = current {
            if candidate.reosMasked { return true }
            current = candidate.superview
        }
        return false
    }

    private func keyboardWillChange(_ note: Notification) {
        let begin = (note.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey] as? NSValue)?.cgRectValue
        let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        // Both ends while it moves; settled to the end frame afterwards.
        switch (begin, end) {
        case let (begin?, end?): keyboardRect = begin.union(end)
        case let (nil, end?): keyboardRect = end
        default: break
        }
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.3) { [weak self] in
            guard let self, let end else { return }
            let screenBounds = (self.windows().first?.screen ?? UIScreen.main).bounds
            self.keyboardRect = end.intersects(screenBounds) ? end : nil
        }
    }

    /// The app's visible windows on its foreground scenes, ours included.
    static func appWindows() -> [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState != .background && $0.activationState != .unattached }
            .flatMap(\.windows)
            .filter { !$0.isHidden }
    }
}

/// Breaks the display link's strong reference to its target.
private final class DisplayLinkTarget {
    weak var sampler: MaskSampler?

    init(_ sampler: MaskSampler) { self.sampler = sampler }

    @objc func tick() { sampler?.sample() }
}

extension UIResponder {
    private static weak var reosFoundFirstResponder: UIResponder?

    /// The first responder, by asking it to identify itself. Main thread.
    static func reosCurrentFirstResponder() -> UIResponder? {
        reosFoundFirstResponder = nil
        UIApplication.shared.sendAction(#selector(reosCaptureFirstResponder(_:)), to: nil, from: nil, for: nil)
        return reosFoundFirstResponder
    }

    @objc private func reosCaptureFirstResponder(_: Any?) {
        UIResponder.reosFoundFirstResponder = self
    }
}
